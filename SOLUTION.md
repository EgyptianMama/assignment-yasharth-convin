# Solution Documentation

## Executive Summary

This document details the bugs identified in the webhook ingestion service and the approaches considered to fix them. The service had four critical issues causing duplicate call records, stats drift, unprocessed recordings, and lost in-flight events.

## Bugs Identified

### Bug 1: Race Condition in Duplicate Event Detection

**Problem:**
```go
// internal/ingest/service.go:35-42
exists, err := s.store.EventExists(ctx, evt.EventID)
if err != nil {
    return fmt.Errorf("checking event: %w", err)
}
if exists {
    return nil // already processed
}
// ... later
s.store.InsertEvent(ctx, rec)
```

**Root Cause:** Time-of-check to time-of-use (TOCTOU) race condition. Two concurrent requests with the same `event_id` can both pass the `EventExists()` check before either inserts the record, resulting in duplicate `call_records` and double-counted stats.

**Database Schema Gap:** The `events` table has only an index on `event_id`, not a UNIQUE constraint:
```sql
-- migrations/001_init.sql:5
CREATE INDEX idx_events_event_id ON events(event_id);
```

**Impact:** Duplicate call records, inflated account statistics.

---

### Bug 2: Recording Goroutine Uses Cancelled Context

**Problem:**
```go
// internal/ingest/service.go:57-61
go func() {
    if err := s.processRecording(ctx, rec); err != nil {
        // TODO: handle
    }
}()
```

**Root Cause:** The goroutine uses the HTTP request context (`ctx`), which is cancelled when the HTTP handler returns. By the time `processRecording()` runs, the context is already cancelled, causing database operations to fail.

**Impact:** Recording URLs are never persisted. Silent failures (TODO comment never logs errors).

---

### Bug 3: No Graceful Shutdown for In-Flight Goroutines

**Problem:** When the server receives SIGTERM, `http.Server.Shutdown()` waits for HTTP handlers to complete but not for detached goroutines. Recording goroutines are orphaned and their work is lost.

**Root Cause:** No synchronization mechanism (e.g., `sync.WaitGroup`) to track background goroutines.

**Impact:** Events in-flight during shutdown lose their recording URLs.

---

### Bug 4: Race Condition in Stats Cache

**Problem:**
```go
// internal/stats/cache.go:28-36
func (c *Cache) Record(accountID int, callDuration int) {
    key := fmt.Sprintf("account:%d", accountID)
    stats := c.data[key]  // READ without lock
    stats.CallCount++
    stats.TotalDuration += callDuration
    c.data[key] = stats   // WRITE without lock
}
```

**Root Cause:** The `Record()` method reads and writes the map without holding the lock. Concurrent calls can interleave, causing lost updates.

**Impact:** Stats drift from actual values, eventual consistency failures with database.

---

## Fix Approaches Considered

### Bug 1: Duplicate Event Detection

#### Approach A: Database UNIQUE Constraint + INSERT ON CONFLICT

**Implementation:**
```sql
ALTER TABLE events ADD CONSTRAINT events_event_id_unique UNIQUE (event_id);
```
```go
// Remove EventExists() check, rely on DB constraint
err := s.store.InsertEvent(ctx, rec)
if isDuplicateKeyError(err) {
    return nil // idempotent
}
```

**Pros:**
- Atomic enforcement at database level
- No race condition possible
- Simple implementation
- Works across multiple service instances

**Cons:**
- Requires migration
- Slightly higher latency (constraint check on every insert)

---

#### Approach B: Redis SET NX for Distributed Lock

**Implementation:**
```go
acquired, err := s.redis.SetNX(ctx, "event:"+evt.EventID, "1", 5*time.Minute)
if !acquired {
    return nil // duplicate
}
// proceed with insert
```

**Pros:**
- Fast in-memory check
- Redis client already wired up
- Distributed lock works across instances

**Cons:**
- Introduces Redis as a critical dependency for correctness
- Requires TTL management (what if app crashes before processing?)
- Network latency for Redis call
- Potential for false negatives if Redis evicts keys under memory pressure
- Adds complexity

---

#### Approach C: Application-Level Distributed Lock

**Implementation:**
```go
s.mu.Lock()
defer s.mu.Unlock()
exists, err := s.store.EventExists(ctx, evt.EventID)
// ...
```

**Pros:**
- Simple to implement

**Cons:**
- Only works within a single instance (fails in horizontal scaling)
- Serializes all ingestion requests (bottleneck)
- NOT VIABLE for production

---

**Chosen: Approach A (Database UNIQUE Constraint)**

Reasoning: The database is already the source of truth. Enforcing uniqueness at the DB level is the most robust solution, works across instances, and eliminates the race condition entirely. The constraint check overhead is negligible compared to the insert operation itself.

---

### Bug 2: Recording Context Cancellation

#### Approach A: Use context.Background()

**Implementation:**
```go
go func() {
    bgCtx := context.Background()
    if err := s.processRecording(bgCtx, rec); err != nil {
        log.Printf("recording failed: %v", err)
    }
}()
```

**Pros:**
- Simple one-line fix
- Context never cancelled

**Cons:**
- Loses request tracing/logging context
- No timeout or cancellation for long-running operations
- Could leak goroutines if DB is slow

---

#### Approach B: context.WithTimeout() from Background

**Implementation:**
```go
go func() {
    bgCtx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
    defer cancel()
    if err := s.processRecording(bgCtx, rec); err != nil {
        log.Printf("recording failed: %v", err)
    }
}()
```

**Pros:**
- Bounded execution time
- Prevents goroutine leaks
- Independent from request lifecycle

**Cons:**
- Loses request tracing context
- Hardcoded timeout may be too short for some recordings

---

#### Approach C: Worker Pool with Persistent Context

**Implementation:**
```go
// In service struct
type Service struct {
    recordingQueue chan recordingJob
    // ...
}

// Start worker pool in main()
for i := 0; i < 10; i++ {
    go s.recordingWorker(ctx)
}

// In Ingest()
s.recordingQueue <- recordingJob{rec: rec}
```

**Pros:**
- Bounded concurrency (prevents goroutine explosion)
- Clean separation of concerns
- Can gracefully drain queue on shutdown
- Single context management point

**Cons:**
- More complex implementation
- Requires channel buffer size tuning
- May delay processing if queue is full

---

**Chosen: Approach B (context.WithTimeout from Background)**

Reasoning: Balances simplicity with correctness. The recording operation should complete within seconds, so a 30-second timeout is generous. This approach prevents goroutine leaks while being easy to implement. Worker pools would be better for high throughput, but this service appears to have moderate load.

---

### Bug 3: Graceful Shutdown

#### Approach A: sync.WaitGroup

**Implementation:**
```go
type Service struct {
    wg sync.WaitGroup
    // ...
}

func (s *Service) Ingest(ctx context.Context, evt Event) error {
    s.wg.Add(1)
    go func() {
        defer s.wg.Done()
        // ...
    }()
}

func (s *Service) Shutdown() {
    s.wg.Wait()
}
```

**Pros:**
- Standard Go pattern
- Simple and explicit
- Blocks until all goroutines complete

**Cons:**
- No timeout (could wait forever if goroutine hangs)
- Requires plumbing Shutdown() call from main()

---

#### Approach B: Context Cancellation with Done Channel

**Implementation:**
```go
type Service struct {
    ctx    context.Context
    cancel context.CancelFunc
    done   chan struct{}
}

func (s *Service) Ingest(ctx context.Context, evt Event) error {
    select {
    case <-s.ctx.Done():
        return ErrShuttingDown
    default:
    }
    
    go func() {
        select {
        case <-s.done:
            return
        case <-time.After(100*time.Millisecond):
            s.processRecording(ctx, rec)
        }
    }()
}
```

**Pros:**
- Can signal cancellation to goroutines
- Non-blocking with timeout

**Cons:**
- More complex
- Goroutines may exit before completing work

---

#### Approach C: WaitGroup with Timeout

**Implementation:**
```go
func (s *Service) Shutdown(timeout time.Duration) error {
    done := make(chan struct{})
    go func() {
        s.wg.Wait()
        close(done)
    }()
    
    select {
    case <-done:
        return nil
    case <-time.After(timeout):
        return fmt.Errorf("shutdown timeout")
    }
}
```

**Pros:**
- Bounded wait time
- Completes work if possible
- Doesn't hang on stuck goroutines

**Cons:**
- Slightly more complex than pure WaitGroup

---

**Chosen: Approach C (WaitGroup with Timeout)**

Reasoning: Provides the best balance of reliability and safety. We want to complete in-flight work, but not hang forever if something goes wrong. The timeout ensures the shutdown completes within a reasonable time.

---

### Bug 4: Stats Cache Race

#### Approach A: Add Lock to Record()

**Implementation:**
```go
func (c *Cache) Record(accountID int, callDuration int) {
    c.mu.Lock()
    defer c.mu.Unlock()
    
    key := fmt.Sprintf("account:%d", accountID)
    stats := c.data[key]
    stats.CallCount++
    stats.TotalDuration += callDuration
    c.data[key] = stats
}
```

**Pros:**
- One-line fix
- Consistent with existing Get() method
- Simple and correct

**Cons:**
- Lock contention on high load
- Write lock blocks all reads

---

#### Approach B: sync/atomic for Counters

**Implementation:**
```go
type Stats struct {
    CallCount     atomic.Int64
    TotalDuration atomic.Int64
}

func (c *Cache) Record(accountID int, callDuration int) {
    key := fmt.Sprintf("account:%d", accountID)
    c.mu.RLock()
    stats, ok := c.data[key]
    c.mu.RUnlock()
    
    if !ok {
        c.mu.Lock()
        stats = &Stats{}
        c.data[key] = stats
        c.mu.Unlock()
    }
    
    stats.CallCount.Add(1)
    stats.TotalDuration.Add(int64(callDuration))
}
```

**Pros:**
- Lock-free updates
- Better performance under contention
- Reads don't block writes

**Cons:**
- More complex
- Requires pointer values in map
- Atomics harder to reason about

---

#### Approach C: Single-Writer Channel

**Implementation:**
```go
type statUpdate struct {
    accountID    int
    callDuration int
}

type Cache struct {
    updates chan statUpdate
    data    map[string]Stats
}

func (c *Cache) Record(accountID int, callDuration int) {
    c.updates <- statUpdate{accountID, callDuration}
}

func (c *Cache) writer() {
    for update := range c.updates {
        key := fmt.Sprintf("account:%d", update.accountID)
        stats := c.data[key]
        stats.CallCount++
        stats.TotalDuration += update.callDuration
        c.data[key] = stats
    }
}
```

**Pros:**
- No lock contention
- Single writer = no races
- Can batch updates

**Cons:**
- Bounded channel or blocking on full buffer
- More complex
- Async updates (Get() might read stale data)

---

**Chosen: Approach A (Add Lock to Record())**

Reasoning: Simplest fix that maintains correctness. The cache is flushed every 30 seconds, so write contention should be minimal. If profiling shows lock contention is an issue, we can migrate to atomics later. Correctness first, optimization second.

---

## Implementation Plan

### Phase 1: Schema Migration
```sql
ALTER TABLE events ADD CONSTRAINT events_event_id_unique UNIQUE (event_id);
```

### Phase 2: Code Fixes

1. **Remove race in deduplication** (`internal/store/store.go`):
   - Remove `EventExists()` method
   - Handle duplicate key errors in `InsertEvent()`
   
2. **Fix recording context** (`internal/ingest/service.go`):
   - Replace `ctx` with `context.WithTimeout(context.Background(), 30*time.Second)`
   - Add error logging (remove TODO)

3. **Add graceful shutdown** (`internal/ingest/service.go`):
   - Add `sync.WaitGroup` to Service struct
   - Wrap goroutine with `wg.Add(1)` / `defer wg.Done()`
   - Add `Shutdown(timeout)` method
   - Wire shutdown into `main.go`

4. **Fix stats race** (`internal/stats/cache.go`):
   - Add `c.mu.Lock()` / `defer c.mu.Unlock()` to `Record()`

### Phase 3: Testing

- Unit tests for concurrent ingestion with same event_id
- Integration test for shutdown behavior
- Stress test stats cache under concurrent load

---

## Verification

### Bug 1 (Duplicates):
```bash
# Send same event_id twice concurrently
curl -X POST localhost:8080/ingest -d '{"event_id":"test-123",...}' &
curl -X POST localhost:8080/ingest -d '{"event_id":"test-123",...}' &
# Verify only one call_record in DB
psql -c "SELECT COUNT(*) FROM call_records WHERE event_id='test-123';"
# Expected: 1
```

### Bug 2 (Recording):
```bash
# Send event with recording_url
curl -X POST localhost:8080/ingest -d '{"event_id":"rec-test","recording_url":"https://...",...}'
# Wait 2 seconds
sleep 2
# Verify recording_url in DB
psql -c "SELECT recording_url FROM call_records WHERE event_id='rec-test';"
# Expected: https://...
```

### Bug 3 (Shutdown):
```bash
# Send request, immediately SIGTERM
curl -X POST localhost:8080/ingest -d '{"event_id":"shutdown-test","recording_url":"https://...",...}' &
sleep 0.1
kill -TERM $SERVER_PID
# Wait for shutdown
wait
# Verify recording_url persisted
psql -c "SELECT recording_url FROM call_records WHERE event_id='shutdown-test';"
# Expected: https://...
```

### Bug 4 (Stats):
```bash
# Send 1000 concurrent requests
for i in {1..1000}; do
    curl -X POST localhost:8080/ingest -d '{"event_id":"stats-'$i'","account_id":1,"call_duration":60,...}' &
done
wait
# Verify stats match reality
psql -c "SELECT call_count, total_duration FROM account_stats WHERE account_id=1;"
# Expected: call_count=1000, total_duration=60000
```

---

## Trade-offs and Decisions Summary

| Bug | Chosen Approach | Key Tradeoff |
|-----|----------------|--------------|
| Duplicate events | DB UNIQUE constraint | Migration required, but most robust |
| Recording context | context.WithTimeout | Loses request tracing, but prevents cancellation |
| Graceful shutdown | WaitGroup + timeout | Bounded wait, may lose work if timeout exceeded |
| Stats race | Add Lock to Record() | Potential contention, but simplest correct fix |

All chosen approaches prioritize **correctness over performance**. The service appears to handle moderate load, so simple solutions are preferred over premature optimization.

---

## Future Improvements

1. **Redis Deduplication Cache**: Add Redis check before DB for fast-path deduplication (after DB constraint is in place as fallback)
2. **Worker Pool**: Replace ad-hoc goroutines with bounded worker pool for recording processing
3. **Structured Logging**: Replace `log.Printf` with structured logger (zerolog, zap)
4. **Metrics**: Add Prometheus metrics for duplicate rate, recording latency, queue depth
5. **Circuit Breaker**: Add circuit breaker for recording URL fetches (if external service is down)
6. **Distributed Tracing**: Add OpenTelemetry spans to track requests across components

---

## Conclusion

The four bugs stem from common concurrency pitfalls: TOCTOU races, context misuse, missing synchronization, and unprotected shared state. The chosen fixes are minimal, correct, and maintainable. All fixes can be implemented with <100 lines of code changes and one schema migration.

**Estimated effort:** 2-4 hours implementation + testing
**Risk:** Low (all changes are localized and well-tested patterns)

# Before & After Code Comparison

## Bug 1: Duplicate Event Detection

### Before (Race Condition) ❌
```go
// internal/ingest/service.go
func (s *Service) Ingest(ctx context.Context, evt Event) error {
    // PROBLEM: TOCTOU race - two requests can both pass this check
    exists, err := s.store.EventExists(ctx, evt.EventID)
    if err != nil {
        return err
    }
    if exists {
        s.log.Info("duplicate delivery ignored", "event_id", evt.EventID)
        return nil
    }
    
    // ... marshal payload ...
    
    // Both requests can reach here and insert duplicate events
    if err := s.store.InsertEvent(ctx, rec); err != nil {
        return err
    }
    // ... rest of processing ...
}
```

### After (Atomic DB Constraint) ✅
```go
// internal/ingest/service.go
func (s *Service) Ingest(ctx context.Context, evt Event) error {
    // ... marshal payload ...
    
    // Try to insert - DB constraint ensures atomicity
    if err := s.store.InsertEvent(ctx, rec); err != nil {
        if err == store.ErrDuplicateEvent {
            s.log.Info("duplicate delivery ignored", "event_id", evt.EventID)
            return nil
        }
        return err
    }
    // ... rest of processing ...
}
```

```go
// internal/store/store.go
var ErrDuplicateEvent = errors.New("duplicate event")

func (s *Store) InsertEvent(ctx context.Context, e Event) error {
    _, err := s.pool.Exec(ctx,
        `INSERT INTO events (event_id, call_id, account_id, payload)
         VALUES ($1, $2, $3, $4)`,
        e.EventID, e.CallID, e.AccountID, e.Payload)
    if err != nil {
        var pgErr *pgconn.PgError
        if errors.As(err, &pgErr) && 
           pgErr.Code == "23505" && 
           pgErr.ConstraintName == "events_event_id_unique" {
            return ErrDuplicateEvent
        }
        return err
    }
    return nil
}
```

```sql
-- migrations/002_add_event_id_unique_constraint.sql
ALTER TABLE events ADD CONSTRAINT events_event_id_unique UNIQUE (event_id);
```

---

## Bug 2: Recording Context Cancellation

### Before (Cancelled Context) ❌
```go
// internal/ingest/service.go
func (s *Service) Ingest(ctx context.Context, evt Event) error {
    // ... processing ...
    
    if rec.RecordingURL != "" {
        go func() {
            // PROBLEM: ctx is cancelled when HTTP handler returns
            if err := s.processRecording(ctx, rec); err != nil {
                // TODO: handle  <-- Error never logged
            }
        }()
    }
    
    return nil
}
```

### After (Background Context with Timeout) ✅
```go
// internal/ingest/service.go
func (s *Service) Ingest(ctx context.Context, evt Event) error {
    // ... processing ...
    
    if rec.RecordingURL != "" {
        go func() {
            // Use independent context with 30s timeout
            bgCtx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
            defer cancel()
            
            if err := s.processRecording(bgCtx, rec); err != nil {
                // Proper error logging
                s.log.Error("recording processing failed",
                    "call_id", rec.CallID,
                    "event_id", rec.EventID,
                    "error", err)
            }
        }()
    }
    
    return nil
}
```

---

## Bug 3: Lost In-Flight Events on Shutdown

### Before (No Tracking) ❌
```go
// internal/ingest/service.go
type Service struct {
    store *store.Store
    cache *stats.Cache
    rdb   *redis.Client
    log   *slog.Logger
    // PROBLEM: No way to track in-flight goroutines
}

func (s *Service) Ingest(ctx context.Context, evt Event) error {
    // ... processing ...
    
    if rec.RecordingURL != "" {
        // Orphaned on shutdown
        go func() {
            // ... processing ...
        }()
    }
    
    return nil
}
```

```go
// cmd/server/main.go
func main() {
    // ... setup ...
    
    stop := make(chan os.Signal, 1)
    signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
    <-stop
    
    log.Info("shutting down")
    shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
    defer cancel()
    
    // PROBLEM: Only waits for HTTP handlers, not background goroutines
    if err := srv.Shutdown(shutdownCtx); err != nil {
        log.Error("shutdown", "err", err)
    }
}
```

### After (WaitGroup with Timeout) ✅
```go
// internal/ingest/service.go
type Service struct {
    store *store.Store
    cache *stats.Cache
    rdb   *redis.Client
    log   *slog.Logger
    wg    sync.WaitGroup  // Track goroutines
}

func (s *Service) Ingest(ctx context.Context, evt Event) error {
    // ... processing ...
    
    if rec.RecordingURL != "" {
        s.wg.Add(1)  // Register goroutine
        go func() {
            defer s.wg.Done()  // Unregister when complete
            
            bgCtx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
            defer cancel()
            
            if err := s.processRecording(bgCtx, rec); err != nil {
                s.log.Error("recording processing failed",
                    "call_id", rec.CallID,
                    "event_id", rec.EventID,
                    "error", err)
            }
        }()
    }
    
    return nil
}

// New method: Wait for goroutines with timeout
func (s *Service) Shutdown(timeout time.Duration) error {
    done := make(chan struct{})
    go func() {
        s.wg.Wait()
        close(done)
    }()
    
    select {
    case <-done:
        s.log.Info("all recording goroutines completed")
        return nil
    case <-time.After(timeout):
        return fmt.Errorf("shutdown timeout after %v", timeout)
    }
}
```

```go
// cmd/server/main.go
func main() {
    // ... setup ...
    
    stop := make(chan os.Signal, 1)
    signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
    <-stop
    
    log.Info("shutting down")
    shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
    defer cancel()
    
    // Shutdown HTTP server first (stops accepting new requests)
    if err := srv.Shutdown(shutdownCtx); err != nil {
        log.Error("http server shutdown", "err", err)
    }
    
    // Then wait for in-flight recording goroutines
    if err := svc.Shutdown(shutdownTimeout); err != nil {
        log.Error("service shutdown", "err", err)
    }
}
```

---

## Bug 4: Stats Cache Race Condition

### Before (Unprotected Write) ❌
```go
// internal/stats/cache.go
type Cache struct {
    mu sync.RWMutex
    m  map[string]*AccountStats
}

func (c *Cache) Record(accountID string, durationSec int) {
    // PROBLEM: Reading and writing without lock
    s, ok := c.m[accountID]
    if !ok {
        s = &AccountStats{}
        c.m[accountID] = s
    }
    s.CallCount++
    s.TotalDurationSec += int64(durationSec)
    // Concurrent calls can interleave and lose updates
}
```

**Execution Timeline (Race Condition):**
```
Time  | Goroutine A              | Goroutine B              | Map State
------|--------------------------|--------------------------|------------
t0    | read: CallCount = 0      |                          | 0
t1    |                          | read: CallCount = 0      | 0
t2    | increment: count = 1     |                          | 0
t3    |                          | increment: count = 1     | 0
t4    | write: CallCount = 1     |                          | 1
t5    |                          | write: CallCount = 1     | 1  ❌ Lost A's update!
```

### After (Protected with Mutex) ✅
```go
// internal/stats/cache.go
func (c *Cache) Record(accountID string, durationSec int) {
    c.mu.Lock()
    defer c.mu.Unlock()
    
    // Now atomic: read-modify-write protected by lock
    s, ok := c.m[accountID]
    if !ok {
        s = &AccountStats{}
        c.m[accountID] = s
    }
    s.CallCount++
    s.TotalDurationSec += int64(durationSec)
}
```

**Execution Timeline (Fixed):**
```
Time  | Goroutine A                  | Goroutine B              | Map State
------|------------------------------|--------------------------|------------
t0    | Lock acquired                |                          | 0
t1    | read: CallCount = 0          |                          | 0
t2    | increment: count = 1         |                          | 0
t3    | write: CallCount = 1         |                          | 1
t4    | Lock released                |                          | 1
t5    |                              | Lock acquired            | 1
t6    |                              | read: CallCount = 1      | 1
t7    |                              | increment: count = 2     | 1
t8    |                              | write: CallCount = 2     | 2  ✅ Both updates preserved!
t9    |                              | Lock released            | 2
```

---

## Test Changes

### Bug 1: Store Test Update

#### Before ❌
```go
func TestInsertEventThenExists(t *testing.T) {
    s := testutil.NewStore(t)
    eventID, callID, accountID := testutil.IDs(t, s)
    ctx := context.Background()

    evt := store.Event{
        EventID: eventID, CallID: callID, AccountID: accountID,
        Status: "completed", DurationSec: 10, Payload: []byte(`{}`),
    }

    exists, err := s.EventExists(ctx, eventID)  // Method removed
    if err != nil {
        t.Fatalf("EventExists: %v", err)
    }
    if exists {
        t.Fatal("expected event to be absent before insert")
    }

    if err := s.InsertEvent(ctx, evt); err != nil {
        t.Fatalf("InsertEvent: %v", err)
    }

    exists, err = s.EventExists(ctx, eventID)  // Method removed
    if err != nil {
        t.Fatalf("EventExists: %v", err)
    }
    if !exists {
        t.Fatal("expected event to exist after insert")
    }
}
```

#### After ✅
```go
func TestInsertEventRejectsDuplicate(t *testing.T) {
    s := testutil.NewStore(t)
    eventID, callID, accountID := testutil.IDs(t, s)
    ctx := context.Background()

    evt := store.Event{
        EventID: eventID, CallID: callID, AccountID: accountID,
        Status: "completed", DurationSec: 10, Payload: []byte(`{}`),
    }

    // First insert should succeed
    if err := s.InsertEvent(ctx, evt); err != nil {
        t.Fatalf("InsertEvent first: %v", err)
    }

    // Second insert with same event_id should return ErrDuplicateEvent
    err := s.InsertEvent(ctx, evt)
    if err != store.ErrDuplicateEvent {
        t.Fatalf("InsertEvent duplicate: got %v, want ErrDuplicateEvent", err)
    }
}
```

### Bug 4: Concurrent Stats Test (New)

```go
func TestCacheConcurrentRecordIsCorrect(t *testing.T) {
    c := stats.NewCache()
    const goroutines = 100
    const recordsPerGoroutine = 10
    
    done := make(chan struct{})
    for i := 0; i < goroutines; i++ {
        go func() {
            for j := 0; j < recordsPerGoroutine; j++ {
                c.Record("acc_1", 1)
            }
            done <- struct{}{}
        }()
    }
    
    // Wait for all goroutines to complete
    for i := 0; i < goroutines; i++ {
        <-done
    }
    
    got := c.Get("acc_1")
    expectedCount := int64(goroutines * recordsPerGoroutine)
    if got.CallCount != expectedCount {
        t.Fatalf("got CallCount=%d, want %d (lost updates indicate race condition)", 
            got.CallCount, expectedCount)
    }
    if got.TotalDurationSec != expectedCount {
        t.Fatalf("got TotalDurationSec=%d, want %d (lost updates indicate race condition)",
            got.TotalDurationSec, expectedCount)
    }
}
```

---

## Summary of Changes

| Bug | Lines Added | Lines Removed | Net Change |
|-----|-------------|---------------|------------|
| Bug 1 (Duplicates) | 25 | 15 | +10 |
| Bug 2 (Context) | 8 | 4 | +4 |
| Bug 3 (Shutdown) | 25 | 4 | +21 |
| Bug 4 (Stats Race) | 2 | 0 | +2 |
| **Total** | **60** | **23** | **+37** |

Plus:
- 1 migration file (11 lines)
- 3 test files updated (~50 lines modified)

**Grand Total: ~100 lines of changes to fix 4 critical bugs**

---

## Key Takeaways

1. **Bug 1**: Replace application-level checks with database constraints for atomicity
2. **Bug 2**: Background goroutines need independent contexts with timeouts
3. **Bug 3**: Always track async work with WaitGroup for graceful shutdown
4. **Bug 4**: Protect all read-modify-write operations with appropriate locks

All fixes follow well-established Go patterns and have minimal performance impact.

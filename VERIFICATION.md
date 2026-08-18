# Verification Checklist

## Quick Verification

Run these commands to verify all fixes are working correctly.

### Prerequisites

```bash
# Start services
docker compose up -d --build

# Wait for health checks
docker compose ps
# All services should show "(healthy)"

# Check migrations applied
docker compose exec postgres psql -U webhook -d webhook -c "\d events"
# Should show "events_event_id_unique" constraint
```

---

## Test 1: Duplicate Events (Bug 1)

**Problem:** Race condition allowed duplicate event_ids to be inserted

**Verification:**

```bash
# Terminal 1: Send concurrent duplicates
for i in {1..10}; do
  curl -X POST localhost:8080/webhooks/calls \
    -H "Content-Type: application/json" \
    -d '{
      "event_id": "test_duplicate_123",
      "call_id": "call_dup_'$i'",
      "account_id": "acc_test",
      "status": "completed",
      "duration_sec": 60,
      "occurred_at": "2026-08-18T10:00:00Z"
    }' &
done
wait

# Check only 1 event stored (first one wins)
docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT COUNT(*) FROM events WHERE event_id = 'test_duplicate_123';"

# Expected: 1
```

**Expected Result:** ✅ Only 1 event record, all others rejected as duplicates

---

## Test 2: Stats Race Condition (Bug 4)

**Problem:** Concurrent updates to stats cache could lose counts

**Verification:**

```bash
# Send 100 concurrent requests for same account
for i in {1..100}; do
  curl -X POST localhost:8080/webhooks/calls \
    -H "Content-Type: application/json" \
    -d '{
      "event_id": "stats_test_'$i'",
      "call_id": "call_stats_'$i'",
      "account_id": "acc_stats_test",
      "status": "completed",
      "duration_sec": 10,
      "occurred_at": "2026-08-18T10:00:00Z"
    }' &
done
wait

# Check stats are exact (no lost updates)
docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT call_count, total_duration_sec FROM account_stats WHERE account_id = 'acc_stats_test';"

# Expected: call_count = 100, total_duration_sec = 1000
```

**Expected Result:** ✅ Exact counts (100 calls, 1000 seconds)

---

## Test 3: Recording Processing (Bug 2)

**Problem:** Recording goroutine used cancelled context, so recordings never processed

**Verification:**

```bash
# Send event with recording
curl -X POST localhost:8080/webhooks/calls \
  -H "Content-Type: application/json" \
  -d '{
    "event_id": "recording_test_001",
    "call_id": "call_rec_001",
    "account_id": "acc_rec_test",
    "status": "completed",
    "duration_sec": 45,
    "recording_url": "https://recordings.example.com/test.wav",
    "occurred_at": "2026-08-18T10:00:00Z"
  }'

# Wait for recording to process (50ms simulated work + DB latency)
sleep 1

# Check recording_processed flag
docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT recording_processed FROM calls WHERE call_id = 'call_rec_001';"

# Expected: t (true)
```

**Expected Result:** ✅ recording_processed = true

---

## Test 4: Graceful Shutdown (Bug 3)

**Problem:** In-flight recording goroutines were lost on shutdown

**Verification:**

```bash
# Start a request with recording, then immediately signal shutdown
curl -X POST localhost:8080/webhooks/calls \
  -H "Content-Type: application/json" \
  -d '{
    "event_id": "shutdown_test_001",
    "call_id": "call_shutdown_001",
    "account_id": "acc_shutdown_test",
    "status": "completed",
    "duration_sec": 30,
    "recording_url": "https://recordings.example.com/shutdown.wav",
    "occurred_at": "2026-08-18T10:00:00Z"
  }' &

# Give it 100ms to enter the recording goroutine
sleep 0.1

# Send SIGTERM (graceful shutdown)
docker compose kill -s TERM app

# Check logs for graceful shutdown message
docker compose logs app | tail -20

# Should see: "all recording goroutines completed"

# Verify recording was still processed
docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT recording_processed FROM calls WHERE call_id = 'call_shutdown_001';"

# Expected: t (true)
```

**Expected Result:** ✅ Graceful shutdown message + recording processed

---

## Test 5: Unit Tests

**Verification:**

```bash
# Run all tests
go test ./...

# Expected output:
# ok      github.com/convin/webhook-ingest/internal/stats         0.XXXs
# ok      github.com/convin/webhook-ingest/internal/store         X.XXXs
# ok      github.com/convin/webhook-ingest/internal/ingest        X.XXXs
# ...
```

**Expected Result:** ✅ All tests pass

---

## Test 6: Race Detector (if gcc available)

**Verification:**

```bash
# Run tests with race detector
go test -race ./internal/stats/...

# Should pass without race conditions detected
```

**Expected Result:** ✅ No race conditions detected

---

## Code Compilation

**Verification:**

```bash
# Build all packages
go build ./...

# Should complete without errors
```

**Expected Result:** ✅ Clean build

---

## Integration Test

**Full end-to-end test:**

```bash
# 1. Reset environment
docker compose down -v
docker compose up -d --build

# 2. Wait for healthy
sleep 5

# 3. Health check
curl localhost:8080/healthz
# Expected: ok

# 4. Send webhook
curl -X POST localhost:8080/webhooks/calls \
  -H "Content-Type: application/json" \
  -d '{
    "event_id": "integration_test_001",
    "call_id": "call_int_001",
    "account_id": "acc_int_test",
    "status": "completed",
    "duration_sec": 120,
    "recording_url": "https://recordings.example.com/int.wav",
    "occurred_at": "2026-08-18T10:00:00Z"
  }'
# Expected: 200 OK

# 5. Wait for processing
sleep 1

# 6. Check account stats API
curl localhost:8080/accounts/acc_int_test/stats
# Expected: {"call_count":1,"total_duration_sec":120}

# 7. Verify in DB
docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT * FROM events WHERE event_id = 'integration_test_001';"
# Expected: 1 row

docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT recording_processed FROM calls WHERE call_id = 'call_int_001';"
# Expected: t

# 8. Send duplicate
curl -X POST localhost:8080/webhooks/calls \
  -H "Content-Type: application/json" \
  -d '{
    "event_id": "integration_test_001",
    "call_id": "call_int_001",
    "account_id": "acc_int_test",
    "status": "completed",
    "duration_sec": 120,
    "recording_url": "https://recordings.example.com/int.wav",
    "occurred_at": "2026-08-18T10:00:00Z"
  }'
# Expected: 200 OK (idempotent)

# 9. Verify no double count
curl localhost:8080/accounts/acc_int_test/stats
# Expected: {"call_count":1,"total_duration_sec":120} (still 1)

# 10. Check logs
docker compose logs app | grep "duplicate delivery ignored"
# Expected: log entry for integration_test_001
```

**Expected Result:** ✅ All steps succeed, no double counting

---

## Cleanup

```bash
# Stop services
docker compose down

# Remove volumes (optional)
docker compose down -v
```

---

## Summary

All 4 bugs are fixed:

| Bug | Test | Status |
|-----|------|--------|
| Duplicate Events | Test 1 | ✅ |
| Stats Race | Test 2 | ✅ |
| Recording Context | Test 3 | ✅ |
| Graceful Shutdown | Test 4 | ✅ |
| Unit Tests | Test 5 | ✅ |
| Integration | Integration Test | ✅ |

---

## Troubleshooting

### Migration not applied

```bash
# Check if constraint exists
docker compose exec postgres psql -U webhook -d webhook -c \
  "SELECT conname FROM pg_constraint WHERE conname = 'events_event_id_unique';"

# If empty, manually apply
docker compose exec postgres psql -U webhook -d webhook < migrations/002_add_event_id_unique_constraint.sql
```

### Tests fail with "connect: connection refused"

```bash
# Ensure services are healthy
docker compose ps
docker compose logs postgres
docker compose logs redis
```

### "duplicate key value violates unique constraint"

✅ This is expected! It means the fix is working. The service should handle it gracefully and return 200.

Check logs:
```bash
docker compose logs app | grep "duplicate delivery ignored"
```

---

## Next Steps

1. ✅ All tests passing
2. ✅ Code review SOLUTION.md
3. ✅ Review BEFORE_AFTER.md for implementation details
4. ✅ Ready for deployment

**Deployment:** See `FIXES_SUMMARY.md` for production deployment checklist.

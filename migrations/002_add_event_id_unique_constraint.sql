-- Add UNIQUE constraint to events.event_id to prevent duplicate event processing
-- This eliminates the race condition in the TOCTOU check in service.Ingest()

-- Only add the constraint if it doesn't already exist
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint 
        WHERE conname = 'events_event_id_unique'
    ) THEN
        ALTER TABLE events ADD CONSTRAINT events_event_id_unique UNIQUE (event_id);
    END IF;
END $$;

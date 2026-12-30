-- Batch creation can leave a paid provider batch even when its creation reply is lost.
ALTER TABLE first_recap_request ADD COLUMN batch_create INTEGER NOT NULL DEFAULT 0 CHECK(batch_create IN (0,1));
ALTER TABLE first_recap_request ADD COLUMN batch_started_at INTEGER;
ALTER TABLE first_recap_request ADD COLUMN batch_checked_at INTEGER;

-- Processing-done wakes (processing/wake.py). The worker runs with no network and no APNs settings, so it records
-- a wake here, in the same transaction that ends the job; the API process, which has APNs, sends it and marks it
-- sent. One row per account: a burst of finished jobs is one silent push (the push itself collapses as
-- 'recap-feed'). `wanted` counts the wakes asked for; `sent` is the `wanted` value last sent or given up on, so a
-- wake is pending while wanted > sent. Ids, counts and times only; no token, no content.
CREATE TABLE processing_wake (
  account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
  wanted INTEGER NOT NULL CHECK (wanted >= 1), sent INTEGER NOT NULL DEFAULT 0 CHECK (sent <= wanted),
  queued_at INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_at INTEGER NOT NULL,
  sent_at INTEGER) STRICT;
CREATE INDEX processing_wake_due ON processing_wake(next_at) WHERE wanted > sent;

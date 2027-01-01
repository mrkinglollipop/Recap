-- Bind hosted Mac relay tasks to their owning processing job, account (hosted scope), segment and audio generation.
-- All four are NULL for an ordinary self-hosted relay task, which keeps its unowned workflow; existing rows are not
-- backfilled. A bound task is active only while that job is running on the same segment generation and has no pending
-- processing_forget tombstone. Hosted erasure purges its scope's rows through relay.purge_tasks().
ALTER TABLE stt_relay_task ADD COLUMN account_id TEXT;
ALTER TABLE stt_relay_task ADD COLUMN job_id TEXT;
ALTER TABLE stt_relay_task ADD COLUMN segment_uid TEXT;
ALTER TABLE stt_relay_task ADD COLUMN generation INTEGER;
CREATE INDEX stt_relay_task_owner ON stt_relay_task(account_id, segment_uid)
    WHERE account_id IS NOT NULL;

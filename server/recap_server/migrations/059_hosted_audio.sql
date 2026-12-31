-- Hosted audio pauses keep the job and audio intact; these columns carry the additive hosted_pause metadata.
ALTER TABLE processing_job ADD COLUMN hosted_pause_error TEXT;
ALTER TABLE processing_job ADD COLUMN hosted_pause_reset_at INTEGER;

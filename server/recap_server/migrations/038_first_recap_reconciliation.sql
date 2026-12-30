-- Terminal jobs remain idempotency records. A fresh phone input can reserve the same conversation again.
DROP INDEX first_recap_one_writer;
CREATE UNIQUE INDEX first_recap_one_writer ON first_recap_job(account_id, library_id, conversation_id)
  WHERE state IN ('queued','claimed','sending','uncertain','ready');
CREATE INDEX first_recap_input ON first_recap_job(account_id, library_id, conversation_id, input_sha256);

ALTER TABLE first_recap_job ADD COLUMN resolution TEXT CHECK (resolution IS NULL OR resolution='send_unconfirmed');
ALTER TABLE first_recap_event ADD COLUMN at INTEGER NOT NULL DEFAULT 0;
UPDATE first_recap_event AS e SET at=(SELECT j.created_at FROM first_recap_job j
                                    WHERE j.account_id=e.account_id AND j.job_id=e.job_id);
DELETE FROM first_recap_event WHERE seq NOT IN (SELECT MAX(seq) FROM first_recap_event GROUP BY account_id,job_id);
CREATE UNIQUE INDEX first_recap_event_latest ON first_recap_event(account_id,job_id);
CREATE INDEX first_recap_event_age ON first_recap_event(at);

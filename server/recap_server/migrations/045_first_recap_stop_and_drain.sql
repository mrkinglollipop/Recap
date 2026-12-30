-- Stop future sends without erasing a provider reply that has already been purchased.
ALTER TABLE first_recap_job ADD COLUMN stop_requested INTEGER NOT NULL DEFAULT 0 CHECK (stop_requested IN (0, 1));
ALTER TABLE first_recap_request ADD COLUMN approved_attempt INTEGER NOT NULL DEFAULT 0 CHECK (approved_attempt>=0);

DROP TRIGGER first_recap_retire_replies;
CREATE TRIGGER first_recap_retire_replies AFTER UPDATE OF state ON first_recap_job
WHEN new.state='applied' BEGIN
  DELETE FROM first_recap_reply WHERE account_id=new.account_id AND job_id=new.job_id;
END;

-- Each provider reply is committed before the worker can send the next part.
ALTER TABLE first_recap_job ADD COLUMN not_before INTEGER NOT NULL DEFAULT 0;

CREATE TABLE first_recap_reply (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  job_id TEXT NOT NULL,
  part INTEGER NOT NULL,
  result BLOB NOT NULL,
  PRIMARY KEY(account_id,job_id,part),
  FOREIGN KEY(account_id,job_id) REFERENCES first_recap_job(account_id,job_id) ON DELETE CASCADE
) STRICT;

CREATE TRIGGER first_recap_retire_replies AFTER UPDATE OF state ON first_recap_job
WHEN new.state IN ('applied','cancelled') BEGIN
  DELETE FROM first_recap_reply WHERE account_id=new.account_id AND job_id=new.job_id;
END;

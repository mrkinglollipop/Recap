-- Only references go into SQLite and its backups. Keys and prepared bodies are encrypted files.
ALTER TABLE first_recap_job ADD COLUMN request_parts INTEGER CHECK (request_parts BETWEEN 1 AND 64);

CREATE TABLE first_recap_request (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  job_id TEXT NOT NULL,
  part INTEGER NOT NULL CHECK (part BETWEEN 1 AND 64),
  file TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  uploaded_at INTEGER NOT NULL,
  PRIMARY KEY(account_id,job_id,part),
  FOREIGN KEY(account_id,job_id) REFERENCES first_recap_job(account_id,job_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX first_recap_request_file ON first_recap_request(account_id,file);

-- This also runs on Delete Account. Cleanup is recoverable if the API or worker stops after committing.
CREATE TRIGGER first_recap_purge_request AFTER DELETE ON first_recap_request
WHEN EXISTS(SELECT 1 FROM account WHERE id=old.account_id) BEGIN
  INSERT INTO processing_purge(id,account_id,location,path,queued_at)
    VALUES(lower(hex(randomblob(16))),old.account_id,'local',old.account_id || '/' || old.file,
           CAST(strftime('%s','now') AS INTEGER)*1000);
END;
CREATE TRIGGER first_recap_retire_requests AFTER UPDATE OF state ON first_recap_job
WHEN new.state IN ('ready','applied','cancelled') BEGIN
  DELETE FROM first_recap_request WHERE account_id=new.account_id AND job_id=new.job_id;
END;

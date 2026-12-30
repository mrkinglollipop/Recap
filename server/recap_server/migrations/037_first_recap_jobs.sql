-- The phone owns the conversation and its input revision. Jobs hold an immutable reference to that input.
-- Only a result is stored here, encrypted with the existing processing key. Provider material has no column.
CREATE TABLE first_recap_job (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  job_id TEXT NOT NULL,
  writer_session TEXT NOT NULL,
  writer_claimed_at INTEGER NOT NULL,
  library_id TEXT,
  conversation_id INTEGER,
  input_sha256 TEXT,
  state TEXT NOT NULL CHECK (state IN ('queued','claimed','sending','uncertain','ready','applied','cancelled')),
  lease_token TEXT,
  lease_until INTEGER,
  result BLOB,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, job_id),
  CHECK (state='cancelled' OR (library_id IS NOT NULL AND conversation_id IS NOT NULL AND input_sha256 IS NOT NULL)),
  CHECK ((state='ready') = (result IS NOT NULL)),
  CHECK ((state IN ('claimed','sending','uncertain')) = (lease_token IS NOT NULL AND lease_until IS NOT NULL))
) STRICT;

CREATE UNIQUE INDEX first_recap_one_writer ON first_recap_job(account_id, library_id, conversation_id)
  WHERE state IN ('queued','claimed','sending','uncertain','ready','applied');
CREATE INDEX first_recap_runnable ON first_recap_job(state, created_at, job_id);

CREATE TABLE first_recap_event (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  job_id TEXT NOT NULL,
  FOREIGN KEY (account_id, job_id) REFERENCES first_recap_job(account_id, job_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX first_recap_event_poll ON first_recap_event(account_id, seq);

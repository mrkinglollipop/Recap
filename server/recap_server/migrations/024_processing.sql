-- Cloud processing, stage 1 (docs/architecture/cloud-processing-contract.md, section 5.4): every server table the
-- stage-1 tracks use, in one migration so parallel tracks never race for a number (migrate.py refuses gaps).
-- Content (audio, results, voiceprints, manifests, private ranges) is sealed with the account's data key
-- (processing/keys.py); plain columns hold only ids, times, sizes and states, which queues, leases and deletion need.
-- Audio itself is never in SQLite: it lives in encrypted files under processing/<account_id>/ (processing/store.py).
-- Every table with account_id cascades from account, except processing_purge, which outlives the account like
-- file_purge (the files and remote objects it names must still be removed after the account row is gone).
CREATE TABLE processing_account_key (
  account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
  wrapped BLOB NOT NULL, key_version INTEGER NOT NULL DEFAULT 1, created_at INTEGER NOT NULL) STRICT;
CREATE TABLE processing_settings (
  account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
  mode TEXT NOT NULL CHECK (mode IN ('server_fallback','server_only','iphone')),
  library_id TEXT, updated_at INTEGER NOT NULL) STRICT;
CREATE TABLE processing_segment (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  segment_uid TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL CHECK (end_ms > start_ms),
  codec INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0, bytes INTEGER NOT NULL,
  sha256 TEXT NOT NULL, phone_sha256 TEXT NOT NULL, upload_id TEXT NOT NULL, chunk_count INTEGER NOT NULL,
  private BLOB NOT NULL, process INTEGER NOT NULL CHECK (process IN (0,1)),
  tier TEXT NOT NULL DEFAULT 'hot' CHECK (tier IN ('hot','moving','remote')), remote_at INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, segment_uid)) STRICT;
CREATE TABLE processing_upload (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  upload_id TEXT NOT NULL, segment_uid TEXT NOT NULL, manifest BLOB NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('receiving','complete','superseded','abandoned')),
  next_index INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, completed_at INTEGER,
  PRIMARY KEY (account_id, upload_id)) STRICT;
CREATE TABLE processing_chunk (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  segment_uid TEXT NOT NULL, generation INTEGER NOT NULL, idx INTEGER NOT NULL CHECK (idx >= 0),
  upload_id TEXT NOT NULL, file TEXT NOT NULL, cipher_bytes INTEGER NOT NULL, cipher_sha256 TEXT NOT NULL,
  location TEXT NOT NULL DEFAULT 'local' CHECK (location IN ('incoming','local','remote')),
  PRIMARY KEY (account_id, segment_uid, generation, idx)) STRICT;
CREATE TABLE processing_job (
  job_id TEXT PRIMARY KEY, account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  segment_uid TEXT NOT NULL, upload_id TEXT NOT NULL, generation INTEGER NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('process','improve')),
  state TEXT NOT NULL CHECK (state IN ('queued','running','retry_wait','done','failed','released','cancelled')),
  error TEXT, attempts_audio INTEGER NOT NULL DEFAULT 0, attempts_other INTEGER NOT NULL DEFAULT 0,
  not_before INTEGER NOT NULL DEFAULT 0, lease_expires_at INTEGER NOT NULL,
  heartbeat_at INTEGER, created_at INTEGER NOT NULL, started_at INTEGER, finished_at INTEGER) STRICT;
CREATE INDEX processing_job_runnable ON processing_job(state, account_id, not_before);
-- retry_wait: in Server only, a job past its five non-audio attempts waits there,
-- still open, so it counts as the segment's one open job of its kind.
CREATE UNIQUE INDEX processing_job_one_open ON processing_job(account_id, segment_uid, kind)
  WHERE state IN ('queued','running','retry_wait');
CREATE TABLE processing_job_event (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL, job_id TEXT NOT NULL, state TEXT NOT NULL, at INTEGER NOT NULL,
  PRIMARY KEY (account_id, seq)) STRICT;
CREATE TABLE processing_result (
  job_id TEXT PRIMARY KEY REFERENCES processing_job(job_id) ON DELETE CASCADE,
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  segment_uid TEXT NOT NULL, format INTEGER NOT NULL, body BLOB NOT NULL,
  created_at INTEGER NOT NULL, ack TEXT, ack_code TEXT, acked_at INTEGER) STRICT;
CREATE TABLE processing_forget (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  forget_id TEXT NOT NULL, segment_uid TEXT NOT NULL,
  start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL CHECK (end_ms > start_ms),
  whole INTEGER NOT NULL CHECK (whole IN (0,1)),
  state TEXT NOT NULL CHECK (state IN ('pending','done')), received_at INTEGER NOT NULL, done_at INTEGER,
  PRIMARY KEY (account_id, forget_id)) STRICT;
CREATE TABLE processing_voice_profile (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  profile_key TEXT NOT NULL, library_id TEXT NOT NULL, revision INTEGER NOT NULL,
  body BLOB NOT NULL, updated_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, profile_key)) STRICT;
CREATE TABLE processing_enrollment (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  enrollment_id TEXT NOT NULL, library_id TEXT NOT NULL, file TEXT NOT NULL, pcm_sha256 TEXT NOT NULL,
  location TEXT NOT NULL DEFAULT 'local' CHECK (location IN ('local','moving','remote')), created_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, enrollment_id)) STRICT;
CREATE TABLE processing_purge (
  id TEXT PRIMARY KEY, account_id TEXT NOT NULL,
  location TEXT NOT NULL CHECK (location IN ('local','remote')), path TEXT NOT NULL,
  queued_at INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, last_attempt_at INTEGER) STRICT;
CREATE TABLE processing_worker_state (
  one INTEGER PRIMARY KEY CHECK (one = 1), last_account TEXT, heartbeat_at INTEGER,
  paused_until INTEGER, consecutive_failures INTEGER NOT NULL DEFAULT 0) STRICT;
INSERT INTO processing_worker_state(one) VALUES (1);

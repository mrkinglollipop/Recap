-- SPEND1 (#800 item 1): a job's speech stage, saved the moment it answers. Cloud transcription is paid, and the voice
-- stage after it can fail (a model that will not load, a restart, a crash), which puts the job back in the queue. The
-- next run reuses this row instead of sending the same audio to the cloud again. `fingerprint` names the audio and the
-- forgotten and No cloud AI ranges the words were heard under; a different one is never reused. The body is sealed
-- with the account's key like `processing_result.body`. The row goes when its job ends (`queue._move`), when its
-- segment is forgotten (`forget`), and with its job or account (cascade).
CREATE TABLE processing_speech (
    job_id TEXT PRIMARY KEY REFERENCES processing_job(job_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    segment_uid TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    body BLOB NOT NULL,
    created_at INTEGER NOT NULL
) STRICT;
CREATE INDEX processing_speech_segment ON processing_speech(account_id, segment_uid);

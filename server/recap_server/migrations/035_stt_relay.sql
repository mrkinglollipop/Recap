-- STT relay: the voice worker leaves one row per speech span for an optional Mac relay. The relay pulls rows over
-- HTTPS without an inbound port and returns the words. `sealed` holds the audio sealed to the relay's public key.
-- `reply_key` is a public key whose private half is held only by the waiting worker, so the database and API hold
-- only ciphertext. The worker deletes its rows when a reply arrives or it falls back to the provider.
-- The API sweeps rows older than an hour. A task carries no account id.
CREATE TABLE stt_relay_task (
    task_id TEXT PRIMARY KEY,
    created_at INTEGER NOT NULL,
    seconds REAL NOT NULL,
    sealed BLOB NOT NULL,
    reply_key BLOB NOT NULL,
    claimed_at INTEGER,
    result BLOB,
    finished_at INTEGER
) STRICT;
CREATE INDEX stt_relay_task_waiting ON stt_relay_task(claimed_at, created_at);

-- When the relay Mac last asked for work and what it runs. The worker sends work only to a relay seen recently.
CREATE TABLE stt_relay_state (
    one INTEGER PRIMARY KEY CHECK (one = 1),
    seen_at INTEGER NOT NULL,
    model TEXT NOT NULL
) STRICT;

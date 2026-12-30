-- STT relay: a second relay Mac can take work when the first cannot. Each task is sealed to one relay's key and
-- only that relay may claim or answer it. `stt_relay_agent` replaces `stt_relay_state` with one row per relay:
-- when it last asked, what it runs and whether it can take work. An unavailable relay's spans move on at once.
-- Keep `stt_relay_state` for rollback to the single-relay code.
ALTER TABLE stt_relay_task ADD COLUMN agent TEXT NOT NULL DEFAULT 'm1';
CREATE TABLE stt_relay_agent (
    name TEXT PRIMARY KEY,
    seen_at INTEGER NOT NULL,
    model TEXT NOT NULL,
    ready INTEGER NOT NULL DEFAULT 1 CHECK (ready IN (0, 1))
) STRICT;
INSERT INTO stt_relay_agent(name, seen_at, model, ready) SELECT 'm1', seen_at, model, 1 FROM stt_relay_state;

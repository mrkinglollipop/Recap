-- SINCE1: when the server last received each mirrored conversation, and which ones left the mirror, so the connector
-- can answer "what changed since". Only IDs and server receipt times, never content. A row with deleted = 1 is a
-- tombstone: the conversation's mirror rows are gone and the tombstone itself is dropped after 30 days.
-- Rows for conversations mirrored before this migration appear on their next upload; until then their own
-- updated_at stands in.
CREATE TABLE mirror_changes (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    first_seen_at INTEGER NOT NULL,
    changed_at INTEGER NOT NULL,
    deleted INTEGER NOT NULL DEFAULT 0 CHECK (deleted IN (0, 1)),
    owner_deleted INTEGER NOT NULL DEFAULT 0 CHECK (owner_deleted IN (0, 1)),
    PRIMARY KEY (account_id, conversation_id)
) STRICT;
CREATE INDEX mirror_changes_by_time ON mirror_changes(account_id, changed_at);

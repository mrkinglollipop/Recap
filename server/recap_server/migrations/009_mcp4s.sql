-- Extend MCP7's same feed envelope to edits/deletes; the phone remains the source of truth.
-- Preserve existing IDs, outcomes, retry keys, and the AUTOINCREMENT high-water mark.
ALTER TABLE change_feed RENAME TO change_feed_mcp4_old;
CREATE TABLE change_feed (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN (
        'save_to_recap', 'import_transcript', 'import_audio',
        'update_recap', 'add_note', 'fix_transcript', 'create_follow_up',
        'update_follow_up', 'delete_follow_up', 'update_person', 'set_topics',
        'create_reminder', 'create_event', 'delete_conversation'
    )),
    payload TEXT NOT NULL CHECK (json_valid(payload)),
    created_at INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'applied', 'rejected')),
    reason TEXT,
    operation_id TEXT NOT NULL,
    UNIQUE (account_id, operation_id),
    CHECK ((state = 'rejected' AND reason IS NOT NULL AND length(trim(reason)) > 0)
        OR (state != 'rejected' AND reason IS NULL))
) STRICT;
INSERT INTO change_feed SELECT * FROM change_feed_mcp4_old;
UPDATE sqlite_sequence SET seq = max(seq, coalesce(
    (SELECT seq FROM sqlite_sequence WHERE name = 'change_feed_mcp4_old'), 0))
    WHERE name = 'change_feed';
DROP TABLE change_feed_mcp4_old;
CREATE INDEX change_feed_pending ON change_feed(account_id, state, id);

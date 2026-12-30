-- Claude additions wait here until the account's writer iPhone applies or rejects them.
CREATE TABLE change_feed (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('save_to_recap', 'import_transcript', 'import_audio')),
    payload TEXT NOT NULL CHECK (json_valid(payload)),
    created_at INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'applied', 'rejected')),
    reason TEXT,
    operation_id TEXT NOT NULL,
    UNIQUE (account_id, operation_id),
    CHECK ((state = 'rejected' AND reason IS NOT NULL AND length(trim(reason)) > 0)
        OR (state != 'rejected' AND reason IS NULL))
) STRICT;
CREATE INDEX change_feed_pending ON change_feed(account_id, state, id);

CREATE TABLE device_push_token (
    account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    session_id TEXT NOT NULL,
    token TEXT NOT NULL,
    environment TEXT NOT NULL CHECK (environment IN ('production', 'sandbox')),
    updated_at INTEGER NOT NULL,
    FOREIGN KEY (account_id, session_id) REFERENCES session(account_id, id) ON DELETE CASCADE
) STRICT;

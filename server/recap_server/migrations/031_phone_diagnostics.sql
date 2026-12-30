-- DIAG1: Send diagnostics. The phone's own switch (consent) and Claude's requests for a copy of the phone's database.
-- The copy itself lives sealed under data_dir/diagnostics/<request id>/, never in this database.
CREATE TABLE diagnostic_consent (
    account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
    updated_at INTEGER NOT NULL CHECK (updated_at >= 0)
) STRICT;
CREATE TABLE diagnostic_request (
    id INTEGER PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    state TEXT NOT NULL CHECK (state IN ('pending', 'uploading', 'ready', 'declined', 'expired')),
    reason TEXT CHECK (reason IS NULL OR length(reason) BETWEEN 1 AND 500),
    created_at INTEGER NOT NULL CHECK (created_at >= 0),
    bytes INTEGER CHECK (bytes IS NULL OR bytes > 0),
    sha256 TEXT CHECK (sha256 IS NULL OR length(sha256) = 64),
    chunks INTEGER CHECK (chunks IS NULL OR chunks > 0),
    next_index INTEGER NOT NULL DEFAULT 0 CHECK (next_index >= 0),
    started_at INTEGER,
    ready_at INTEGER,
    expires_at INTEGER NOT NULL
) STRICT;
CREATE INDEX diagnostic_request_account ON diagnostic_request(account_id, state, id);

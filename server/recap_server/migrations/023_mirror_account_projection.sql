CREATE TABLE mirror_account_projection (
    account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    updated_at INTEGER NOT NULL
) STRICT;

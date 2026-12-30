-- Invites are one-time, operator-issued, and contain no account identifier. Show the code only once.
CREATE TABLE hosted_invite (
    id TEXT PRIMARY KEY NOT NULL,
    code_hash TEXT NOT NULL UNIQUE CHECK (length(code_hash) = 64),
    expires_at INTEGER NOT NULL,
    redeemed_at INTEGER,
    revoked_at INTEGER
) STRICT;

CREATE TABLE hosted_enrollment (
    account_id TEXT PRIMARY KEY NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    enrolled_at INTEGER NOT NULL
) STRICT;

-- Explicit deletion remains cancellable for seven days. Losing all sign-in methods has its own thirty-day clock.
ALTER TABLE account ADD COLUMN no_method_since INTEGER;
CREATE INDEX account_deletion_due ON account(deletion_requested_at) WHERE deletion_requested_at IS NOT NULL;

-- Survives the account cascade: revocation happens after deletion commits, and retries until Apple returns 200.
CREATE TABLE apple_revoke (
    id TEXT PRIMARY KEY NOT NULL,
    sub TEXT NOT NULL,
    token_sealed BLOB NOT NULL,
    queued_at INTEGER NOT NULL,
    next_attempt_at INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0)
) STRICT;

-- Apple retries notifications. A previously delivered event must not end a newly authorized session.
CREATE TABLE apple_notification (
    jti TEXT PRIMARY KEY NOT NULL,
    received_at INTEGER NOT NULL
) STRICT;

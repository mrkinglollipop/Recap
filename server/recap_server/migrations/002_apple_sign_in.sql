-- Sign in with Apple (SV2, accounts-addendum.md 3.1 and 3.3). Two things, and nothing else:
--
-- 1. `apple_nonce`: the one-time nonce of 3.1, a copy of `passkey_challenge`. Only the SHA-256 of the raw nonce is
--    kept; the raw value is shown once, to the phone that asked. A sign-in nonce belongs to nobody yet. A proof nonce
--    belongs to the session that asked and goes with it. A nonce is live while now < `expires_at`, and is taken with
--    DELETE ... RETURNING, so only one request can ever spend it (nonces.py).
-- 2. 3.3's "an account has at most one Apple identity", held by the schema: `apple_identity_one_per_account` replaces
--    001's non-unique `apple_identity_account` (SV1 left the choice to SV2).
CREATE TABLE apple_nonce (
    nonce_hash TEXT PRIMARY KEY NOT NULL CHECK (length(nonce_hash) = 64 AND nonce_hash NOT GLOB '*[^0-9a-f]*'),
    purpose TEXT NOT NULL CHECK (purpose IN ('sign-in', 'proof')),
    session_id TEXT REFERENCES session(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL,
    CHECK ((purpose = 'sign-in') = (session_id IS NULL))
) STRICT;
CREATE INDEX apple_nonce_expires ON apple_nonce(expires_at);
CREATE INDEX apple_nonce_session ON apple_nonce(session_id) WHERE session_id IS NOT NULL;

CREATE UNIQUE INDEX apple_identity_one_per_account ON apple_identity(account_id);
DROP INDEX apple_identity_account;

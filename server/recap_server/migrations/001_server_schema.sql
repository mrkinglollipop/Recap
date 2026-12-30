-- The server's schema (accounts-addendum.md 2.1), plus `server` (the epoch) and `file_purge` (object files waiting to
-- be unlinked). SV1 uses `account` (rows made by the tests' helper; SV2 owns creation), `session`, `writer`, `object`,
-- `server` and `file_purge`. The other tables carry 2.1's columns and constraints; SV2 to SV4
-- add what they need in their own numbered migrations.
--
-- Every table is STRICT (SQLite 3.37 or later). Every time is integer milliseconds since 1970 UTC (R10). Account and
-- session ids are random UUID text (uuid4), never counters. Every row an account owns goes with it by
-- ON DELETE CASCADE, so SV4's deletion (addendum 3.7 step 4) is one statement in one transaction. Four tables are not
-- account-owned and have no foreign key to `account`: `server`, `rate_limit`, `deletion_log` (it must outlive the
-- account) and `file_purge` (a cascade would remove the purge rows before the files are unlinked).
--
-- The server never parses object bytes and holds no key, no PRF output and no plaintext (R124).

-- One row: the epoch, a random id made with the database and kept across restarts and migrations. A restored copy of
-- the file keeps the old one, so the restore runbook (SV5) runs `rotate-epoch`; phones that see a new epoch re-seed
-- (addendum 4.2).
CREATE TABLE server (
    one INTEGER PRIMARY KEY NOT NULL CHECK (one = 1),
    epoch TEXT NOT NULL CHECK (length(epoch) = 32 AND epoch NOT GLOB '*[^0-9a-f]*'),
    epoch_created_at INTEGER NOT NULL CHECK (epoch_created_at >= 0)
) STRICT;
INSERT INTO server(one, epoch, epoch_created_at)
VALUES (1, lower(hex(randomblob(16))), (SELECT now_ms FROM temp.migration_clock));

-- A person. The passkey user handle is 32 random bytes, made by SV4 the first time the account adds a passkey.
CREATE TABLE account (
    id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36 AND id NOT GLOB '*[^0-9a-f-]*'),
    created_at INTEGER NOT NULL CHECK (created_at >= 0),
    passkey_handle BLOB UNIQUE CHECK (passkey_handle IS NULL OR length(passkey_handle) = 32),
    deletion_requested_at INTEGER
) STRICT;

-- Sign in with Apple (SV2). The `sub` is stable per developer team. The refresh token is sealed under the server key
-- and used only to revoke (SV4).
CREATE TABLE apple_identity (
    sub TEXT PRIMARY KEY NOT NULL CHECK (length(sub) BETWEEN 1 AND 255),
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    linked_at INTEGER NOT NULL,
    refresh_token_sealed BLOB CHECK (refresh_token_sealed IS NULL OR length(refresh_token_sealed) BETWEEN 1 AND 4096),
    revoked_at INTEGER
) STRICT;
CREATE INDEX apple_identity_account ON apple_identity(account_id);

-- A signed-in phone. Only the token's SHA-256 is kept. The label is the model string ("iPhone 17 Pro Max"), never the
-- phone's own name. A session is live while `ended_at` is NULL and it was used in the last 90 days (sessions.py).
CREATE TABLE session (
    id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36 AND id NOT GLOB '*[^0-9a-f-]*'),
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) = 64 AND token_hash NOT GLOB '*[^0-9a-f]*'),
    device_label TEXT NOT NULL DEFAULT '' CHECK (length(device_label) <= 100),
    method TEXT NOT NULL CHECK (method IN ('apple', 'passkey')),
    created_at INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL,
    ended_at INTEGER,
    proved_at INTEGER,
    -- For `writer`'s two-column key: a writer can only name a session of its own account.
    UNIQUE (id, account_id)
) STRICT;
CREATE INDEX session_account ON session(account_id) WHERE ended_at IS NULL;

-- Passkeys (SV4): only what checking a signature needs and what the person sees.
CREATE TABLE passkey (
    id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36 AND id NOT GLOB '*[^0-9a-f-]*'),
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    credential_id BLOB NOT NULL UNIQUE CHECK (length(credential_id) BETWEEN 1 AND 1023),
    public_key BLOB NOT NULL CHECK (length(public_key) BETWEEN 1 AND 2048),
    sign_count INTEGER NOT NULL CHECK (sign_count >= 0),
    transports TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(transports) AND json_type(transports) = 'array'),
    name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 100),
    created_at INTEGER NOT NULL,
    last_used_at INTEGER
) STRICT;
CREATE INDEX passkey_account ON passkey(account_id);

-- One-time challenges, hash only. A sign-in challenge belongs to nobody yet; adding and proving belong to the
-- session that asked, and go with it.
CREATE TABLE passkey_challenge (
    challenge_hash TEXT PRIMARY KEY NOT NULL CHECK (length(challenge_hash) = 64 AND challenge_hash NOT GLOB '*[^0-9a-f]*'),
    purpose TEXT NOT NULL CHECK (purpose IN ('sign-in', 'add', 'proof')),
    session_id TEXT REFERENCES session(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL,
    CHECK ((purpose = 'sign-in') = (session_id IS NULL))
) STRICT;
CREATE INDEX passkey_challenge_expires ON passkey_challenge(expires_at);
CREATE INDEX passkey_challenge_session ON passkey_challenge(session_id) WHERE session_id IS NOT NULL;

-- The one session per account that may add and delete objects (addendum 0 item 8). Replaced on assign. SV1 has no
-- route that sets it: tests call writers.assign, SV2 calls it for a created account's first session, SV3 behind
-- fresh proof.
CREATE TABLE writer (
    account_id TEXT PRIMARY KEY NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    session_id TEXT NOT NULL,
    claimed_at INTEGER NOT NULL,
    FOREIGN KEY (session_id, account_id) REFERENCES session(id, account_id) ON DELETE CASCADE
) STRICT;
CREATE INDEX writer_session ON writer(session_id, account_id);

-- An object's metadata. The bytes are the file objects/<account id>/<aa>/<file> (storage.py), where `file` is 32 random
-- hex characters chosen by the PUT that wrote it and `aa` its first two. Every stored version has its own file, never
-- shared with another PUT or another version of the key, so a failed PUT only ever removes the file it made itself
-- (SV1 fix 2). `key` uses the
-- default binary collation, so LIST order and prefix tests are byte order. `sha256` is the server's own hash of the
-- bytes it fsynced. `key_id` is the registry key id the phone named, stored as given: the registry is empty until SV3,
-- so there is no foreign key to it (SV3 checks it in code). `id` is a rowid, not WITHOUT ROWID: ties between snapshots
-- stored in the same millisecond go by it (the lock, objects.py).
CREATE TABLE object (
    id INTEGER PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    key TEXT NOT NULL CHECK (length(key) BETWEEN 1 AND 200),
    size INTEGER NOT NULL CHECK (size >= 0),
    sha256 TEXT NOT NULL CHECK (length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'),
    key_id BLOB NOT NULL CHECK (length(key_id) = 16),
    stored_at INTEGER NOT NULL CHECK (stored_at >= 0),
    is_anchor INTEGER NOT NULL DEFAULT 0 CHECK (is_anchor IN (0, 1)),
    file TEXT NOT NULL UNIQUE CHECK (length(file) = 32 AND file NOT GLOB '*[^0-9a-f]*'),
    CHECK (is_anchor = 0 OR substr(key, 1, 3) = 'db/'),
    UNIQUE (account_id, key)
) STRICT;
-- At most one anchor per account per UTC day of `stored_at` (addendum 4.4), so two snapshot PUTs on one day can never
-- both be anchors, whatever the code above it does.
CREATE UNIQUE INDEX object_anchor_day ON object(account_id, stored_at / 86400000) WHERE is_anchor = 1;

-- What every phone is shown (addendum 3.3). Written by SV3 and SV4.
CREATE TABLE account_event (
    id INTEGER PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('passkey-added', 'passkey-removed', 'apple-linked', 'session-started',
                                       'session-ended', 'writer-claimed', 'deletion-requested', 'deletion-cancelled',
                                       'recovery-code-replaced')),
    at INTEGER NOT NULL,
    device_label TEXT NOT NULL DEFAULT '' CHECK (length(device_label) <= 100)
) STRICT;
CREATE INDEX account_event_account ON account_event(account_id, id);

-- The key registry (SV3), without a public key (Recap shares nothing): 16 random bytes per key,
-- never reused, and its RCA1 ordinal. Append-only; rows go only with the account.
CREATE TABLE key_registry (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    key_id BLOB NOT NULL CHECK (length(key_id) = 16),
    ordinal INTEGER NOT NULL CHECK (ordinal BETWEEN 1 AND 255),
    registered_at INTEGER NOT NULL,
    anchored_at INTEGER,
    superseded_at INTEGER,
    superseded_by BLOB CHECK (superseded_by IS NULL OR length(superseded_by) = 16),
    PRIMARY KEY (account_id, key_id),
    CHECK ((superseded_at IS NULL) = (superseded_by IS NULL)),
    CHECK (superseded_at IS NULL OR anchored_at IS NULL)
) STRICT;

-- The recovery code's state (SV3): a revision raised by every set-up or replacement, and the operation id of
-- the last one.
CREATE TABLE recovery_code (
    account_id TEXT PRIMARY KEY NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    revision INTEGER NOT NULL CHECK (revision >= 1),
    last_op_id TEXT NOT NULL CHECK (length(last_op_id) = 36 AND last_op_id NOT GLOB '*[^0-9a-f-]*'),
    changed_at INTEGER NOT NULL
) STRICT;

-- A key sealed on the phone under a recovery code (SV3): useless without the code, which the server never sees.
CREATE TABLE key_wrap (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    key_id BLOB NOT NULL,
    code_id BLOB NOT NULL CHECK (length(code_id) = 16),
    wrap BLOB NOT NULL CHECK (length(wrap) BETWEEN 28 AND 1024),
    revision INTEGER NOT NULL CHECK (revision >= 1),
    stored_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, key_id),
    FOREIGN KEY (account_id, key_id) REFERENCES key_registry(account_id, key_id) ON DELETE CASCADE
) STRICT;

-- Keyed hashes of network addresses, kept only for the window. Not account-owned. Nothing reads it in SV1.
CREATE TABLE rate_limit (
    scope TEXT NOT NULL CHECK (length(scope) BETWEEN 1 AND 40),
    key_hash TEXT NOT NULL CHECK (length(key_hash) = 64 AND key_hash NOT GLOB '*[^0-9a-f]*'),
    window_start INTEGER NOT NULL,
    attempts INTEGER NOT NULL CHECK (attempts >= 0),
    PRIMARY KEY (scope, key_hash, window_start)
) STRICT;

-- The random ids of accounts really deleted, kept 8 days, so a restored backup deletes them again before the service
-- opens (SV4). No foreign key on purpose: a row here must outlive its account. Written by an explicit
-- insert in the deletion, never by a trigger.
CREATE TABLE deletion_log (
    account_id TEXT PRIMARY KEY NOT NULL CHECK (length(account_id) = 36 AND account_id NOT GLOB '*[^0-9a-f-]*'),
    deleted_at INTEGER NOT NULL
) STRICT;
CREATE INDEX deletion_log_deleted ON deletion_log(deleted_at);

-- Object files to unlink after their row's delete committed (decision 9). It names the file only: the account id and
-- the row's random file name, never the key. No foreign key: a cascade from `account` would drop these rows before the
-- files go. A PUT that recreates the key writes a new file under a new name, so the purge never touches it; the purge
-- still unlinks only while no `object` row names the file. SV4's account deletion writes one row per object file in
-- its own transaction.
CREATE TABLE file_purge (
    id INTEGER PRIMARY KEY,
    account_id TEXT NOT NULL CHECK (length(account_id) = 36 AND account_id NOT GLOB '*[^0-9a-f-]*'),
    file TEXT NOT NULL CHECK (length(file) = 32 AND file NOT GLOB '*[^0-9a-f]*'),
    queued_at INTEGER NOT NULL
) STRICT;

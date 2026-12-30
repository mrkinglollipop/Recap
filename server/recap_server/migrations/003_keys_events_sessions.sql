-- SV3 (accounts-addendum 3.3, 3.5, 3.6 and R147): ordinals never reused, opaque key links,
-- account notices with their acting session and sign-in method, and per-phone acknowledgement.
CREATE UNIQUE INDEX key_registry_ordinal ON key_registry(account_id, ordinal);

CREATE TABLE key_link (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    older_key_id BLOB NOT NULL CHECK (length(older_key_id) = 16),
    newer_key_id BLOB NOT NULL CHECK (length(newer_key_id) = 16),
    link BLOB NOT NULL CHECK (length(link) BETWEEN 28 AND 1024),
    stored_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, older_key_id),
    CHECK (older_key_id <> newer_key_id),
    FOREIGN KEY (account_id, older_key_id) REFERENCES key_registry(account_id, key_id) ON DELETE CASCADE,
    FOREIGN KEY (account_id, newer_key_id) REFERENCES key_registry(account_id, key_id) ON DELETE CASCADE
) STRICT;

CREATE TABLE account_event_new (
    id INTEGER PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('passkey-added', 'passkey-removed', 'apple-linked', 'session-started',
                                       'session-ended', 'writer-claimed', 'deletion-requested', 'deletion-cancelled',
                                       'recovery-code-replaced', 'fresh-start')),
    at INTEGER NOT NULL,
    device_label TEXT NOT NULL DEFAULT '' CHECK (length(device_label) <= 100),
    method TEXT CHECK (method IS NULL OR method IN ('apple', 'passkey')),
    session_id TEXT REFERENCES session(id) ON DELETE CASCADE
) STRICT;
INSERT INTO account_event_new(id, account_id, kind, at, device_label)
    SELECT id, account_id, kind, at, device_label FROM account_event;
DROP TABLE account_event;
ALTER TABLE account_event_new RENAME TO account_event;
CREATE INDEX account_event_account ON account_event(account_id, id);

ALTER TABLE session ADD COLUMN events_seen INTEGER NOT NULL DEFAULT 0 CHECK (events_seen >= 0);

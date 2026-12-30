-- SHR1: family members and recaps shared between them.
--
-- An invite is a one-time code one account hands to another (by Messages). Only its SHA-256 is kept. Joining links the
-- two accounts as family. A link is stored once, with the lower account id first. Each side gives its own name.
CREATE TABLE family_invite (
    code_hash TEXT PRIMARY KEY NOT NULL CHECK (length(code_hash) = 64 AND code_hash NOT GLOB '*[^0-9a-f]*'),
    account_id TEXT NOT NULL UNIQUE REFERENCES account(id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 60),
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
) STRICT;

CREATE TABLE family_link (
    id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36 AND id NOT GLOB '*[^0-9a-f-]*'),
    account_a TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    name_a TEXT NOT NULL CHECK (length(name_a) BETWEEN 1 AND 60),
    account_b TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    name_b TEXT NOT NULL CHECK (length(name_b) BETWEEN 1 AND 60),
    created_at INTEGER NOT NULL,
    CHECK (account_a < account_b),
    UNIQUE (account_a, account_b)
) STRICT;
CREATE INDEX family_link_b ON family_link(account_b);

-- One recap shared by its owner with one family member. The document (the recap as the owner's phone lays it out) and
-- the optional transcript are encrypted JSON under the server's mirror key. Audio is read from the owner's mirror audio
-- when `audio` is 1. Removing the family link removes its shares.
CREATE TABLE recap_share (
    id TEXT PRIMARY KEY NOT NULL CHECK (length(id) = 36 AND id NOT GLOB '*[^0-9a-f-]*'),
    owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL CHECK (length(conversation_id) BETWEEN 1 AND 200),
    recipient_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    link_id TEXT NOT NULL REFERENCES family_link(id) ON DELETE CASCADE,
    document BLOB NOT NULL,
    transcript BLOB,
    audio INTEGER NOT NULL CHECK (audio IN (0, 1)),
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    CHECK (owner_id != recipient_id),
    UNIQUE (owner_id, conversation_id, recipient_id)
) STRICT;
CREATE INDEX recap_share_recipient ON recap_share(recipient_id, updated_at);
CREATE INDEX recap_share_link ON recap_share(link_id);

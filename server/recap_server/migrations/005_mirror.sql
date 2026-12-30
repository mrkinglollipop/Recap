-- The opt-in readable mirror, independent of the sealed object registry/files.
-- All content/times are encrypted JSON BLOBs. Account/id/idx linkage stays relational.
CREATE TABLE mirror_conversations (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    started_at BLOB NOT NULL,
    ended_at BLOB NOT NULL,
    title BLOB NOT NULL,
    gist BLOB NOT NULL,
    summary_sections BLOB NOT NULL,
    updated_at BLOB NOT NULL,
    PRIMARY KEY (account_id, id)
) STRICT;
CREATE TABLE mirror_transcript_lines (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    idx INTEGER NOT NULL,
    start_ms BLOB NOT NULL,
    end_ms BLOB NOT NULL,
    speaker BLOB NOT NULL,
    text BLOB NOT NULL,
    PRIMARY KEY (account_id, conversation_id, idx),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_conversations(account_id, id) ON DELETE CASCADE
) STRICT;
CREATE TABLE mirror_follow_ups (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    text BLOB NOT NULL,
    owner BLOB NOT NULL,
    person BLOB NOT NULL,
    due BLOB NOT NULL,
    status BLOB NOT NULL,
    PRIMARY KEY (account_id, id),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_conversations(account_id, id) ON DELETE CASCADE
) STRICT;
CREATE TABLE mirror_people (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    name BLOB NOT NULL,
    aliases BLOB NOT NULL,
    PRIMARY KEY (account_id, id)
) STRICT;
CREATE TABLE mirror_topics (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    name BLOB NOT NULL,
    PRIMARY KEY (account_id, id)
) STRICT;
CREATE TABLE mirror_conversation_people (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    person_id TEXT NOT NULL,
    PRIMARY KEY (account_id, conversation_id, person_id),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_conversations(account_id, id) ON DELETE CASCADE,
    FOREIGN KEY (account_id, person_id) REFERENCES mirror_people(account_id, id) ON DELETE CASCADE
) STRICT;
CREATE TABLE mirror_conversation_topics (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    topic_id TEXT NOT NULL,
    PRIMARY KEY (account_id, conversation_id, topic_id),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_conversations(account_id, id) ON DELETE CASCADE,
    FOREIGN KEY (account_id, topic_id) REFERENCES mirror_topics(account_id, id) ON DELETE CASCADE
) STRICT;
-- Deliberate exception: FTS5 holds searchable text in plaintext, not the sealed store.
CREATE VIRTUAL TABLE mirror_fts USING fts5(account_id UNINDEXED, conversation_id UNINDEXED, title, gist, summary, transcript);
CREATE TRIGGER mirror_conversation_delete AFTER DELETE ON mirror_conversations BEGIN
    DELETE FROM mirror_fts WHERE account_id = old.account_id AND conversation_id = old.id;
END;

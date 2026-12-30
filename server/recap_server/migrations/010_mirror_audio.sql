-- MCP6s: encrypted playable audio segments, separate from sealed objects/.
CREATE TABLE mirror_audio (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    upload_id TEXT NOT NULL,
    metadata BLOB NOT NULL,
    PRIMARY KEY (account_id, conversation_id),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_conversations(account_id, id) ON DELETE CASCADE
) STRICT;
CREATE TABLE mirror_audio_chunks (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    idx INTEGER NOT NULL CHECK (idx >= 0),
    bounds BLOB NOT NULL,
    data BLOB NOT NULL,
    PRIMARY KEY (account_id, conversation_id, idx),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_audio(account_id, conversation_id) ON DELETE CASCADE
) STRICT;

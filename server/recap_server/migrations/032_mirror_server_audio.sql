-- SRVAUD1: the server's own processing segments hold a mirrored conversation's audio, so get_audio plays from them
-- without the phone decoding, re-encoding and re-uploading that audio (mirror_audio).
-- One sealed JSON descriptor per conversation: {start_ms, end_ms, segments, forgotten}.
-- It goes with its conversation and its account.
CREATE TABLE mirror_server_audio (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    descriptor BLOB NOT NULL,
    PRIMARY KEY (account_id, conversation_id),
    FOREIGN KEY (account_id, conversation_id) REFERENCES mirror_conversations(account_id, id) ON DELETE CASCADE
) STRICT;

-- The phone confirms this conversation is eligible for semantic search.
-- NULL is the pre-semantic mirror format and denies eligibility until the phone refreshes the document.
ALTER TABLE mirror_conversations ADD COLUMN semantic_search_allowed BLOB;

-- Embeddings are sealed with the mirror account cipher. A changed or deleted
-- line loses its vector with the same transaction as the source row.
CREATE TABLE mirror_semantic_vectors (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    line_idx INTEGER NOT NULL,
    model TEXT NOT NULL,
    body BLOB NOT NULL,
    saved_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, conversation_id, line_idx),
    FOREIGN KEY (account_id, conversation_id, line_idx)
        REFERENCES mirror_transcript_lines(account_id, conversation_id, idx) ON DELETE CASCADE
) STRICT;
CREATE INDEX mirror_semantic_vectors_saved ON mirror_semantic_vectors(account_id, saved_at);

CREATE TABLE semantic_vector_usage (
    account_id TEXT PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    count INTEGER NOT NULL CHECK (count >= 0)
) STRICT;
CREATE TRIGGER semantic_vector_created AFTER INSERT ON mirror_semantic_vectors
BEGIN
    INSERT INTO semantic_vector_usage(account_id, count) VALUES (new.account_id, 1)
    ON CONFLICT(account_id) DO UPDATE SET count = count + 1;
END;
CREATE TRIGGER semantic_vector_removed AFTER DELETE ON mirror_semantic_vectors
BEGIN
    UPDATE semantic_vector_usage SET count = count - 1 WHERE account_id = old.account_id;
END;

-- Processing Forget can precede an updated mirror. Invalidate every previously
-- indexed line in the account, including legacy lines with ambiguous clocks.
CREATE TRIGGER processing_forget_withdraw_semantic AFTER INSERT ON processing_forget
WHEN substr(new.segment_uid, 1, 11) != 'enrollment:'
BEGIN
    DELETE FROM mirror_semantic_vectors WHERE account_id = new.account_id;
END;

-- Footnote conversations: list recent conversations and read one selected transcript.
-- Its own switch, separate from voice_access and claim_access, off for every connection until switched on by name.
ALTER TABLE oauth_connection ADD COLUMN conversation_access INTEGER NOT NULL DEFAULT 0 CHECK(conversation_access IN (0,1));

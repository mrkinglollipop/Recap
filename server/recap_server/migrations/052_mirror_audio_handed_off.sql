-- Hunt 3 SYNC-2: a phone-made copy of a conversation's audio that the phone stopped tracking when it handed the
-- conversation to the server's own recording (SRVAUD1). The phone forgets its copy at handoff without a DELETE, so
-- a later Forget or Include Audio off never reaches it. Claude may play such a copy only while the conversation's
-- document still carries a descriptor (server_audio.py); family shares read mirror_audio as before. A new phone
-- upload replaces the row and starts at 0. Copies whose descriptor is still stored are marked now; those whose
-- descriptor was already removed before this migration cannot be told apart and stay unmarked.
ALTER TABLE mirror_audio ADD COLUMN handed_off INTEGER NOT NULL DEFAULT 0 CHECK (handed_off IN (0, 1));
UPDATE mirror_audio SET handed_off = 1 WHERE EXISTS (
    SELECT 1 FROM mirror_server_audio s
    WHERE s.account_id = mirror_audio.account_id AND s.conversation_id = mirror_audio.conversation_id);

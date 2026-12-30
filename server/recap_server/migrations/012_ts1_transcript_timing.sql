-- Conversation display metadata only; transcript offsets remain unchanged. NULL retains legacy offsets until a phone refresh supplies timing provenance.
ALTER TABLE mirror_conversations ADD COLUMN transcript_timing BLOB;

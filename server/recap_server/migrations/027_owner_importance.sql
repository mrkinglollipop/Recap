-- IMP1: the owner's own importance mark on a conversation ("matters" or "noise"). NULL is unmarked, and is also
-- every document mirrored before the phone sent marks. Its marks are recap-eval's growing answer key for signal.
ALTER TABLE mirror_conversations ADD COLUMN owner_signal BLOB;

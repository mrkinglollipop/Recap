-- CALU3: the phone calendar's meeting linked to a conversation (title, times, invitees, place), encrypted like
-- every other mirrored value. NULL is no linked meeting, and is also every document mirrored before the phone sent it.
ALTER TABLE mirror_conversations ADD COLUMN calendar BLOB;

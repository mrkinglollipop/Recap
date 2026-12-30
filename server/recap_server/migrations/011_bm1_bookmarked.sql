-- Nullable encrypted JSON for old mirrors; absent values read as false.
ALTER TABLE mirror_conversations ADD COLUMN bookmarked BLOB;

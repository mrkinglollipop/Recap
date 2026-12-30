-- Mirror audio in the bucket (mirror_audio_bucket.py). A moved chunk keeps its row and bounds; `data` is
-- emptied and `object` names its copy in the processing audio bucket, `object_sha256` the sha256 of what was uploaded.
ALTER TABLE mirror_audio_chunks ADD COLUMN object TEXT;
ALTER TABLE mirror_audio_chunks ADD COLUMN object_sha256 TEXT;
CREATE UNIQUE INDEX mirror_audio_chunks_object ON mirror_audio_chunks(object) WHERE object IS NOT NULL;

-- Objects to delete from the bucket. No account reference: Delete Account removes the account row, and its objects
-- must still go. `not_before` holds a move's own entry back while its upload runs; `claimed` is 0, or the
-- random token of the purge pass deleting it (so one pass never clears another's claim).
CREATE TABLE mirror_audio_purge (
    object TEXT PRIMARY KEY,
    not_before INTEGER NOT NULL,
    claimed INTEGER NOT NULL DEFAULT 0
) STRICT;

-- Every way a moved chunk goes (its conversation removed, its audio replaced or Forgotten, Delete Account: all through
-- the cascades) queues its object for deletion.
CREATE TRIGGER mirror_audio_chunks_purge AFTER DELETE ON mirror_audio_chunks WHEN old.object IS NOT NULL BEGIN
    INSERT OR REPLACE INTO mirror_audio_purge(object, not_before, claimed) VALUES (old.object, 0, 0);
END;
CREATE TRIGGER mirror_audio_chunks_purge_changed AFTER UPDATE OF object ON mirror_audio_chunks
WHEN old.object IS NOT NULL AND (new.object IS NULL OR new.object != old.object) BEGIN
    INSERT OR REPLACE INTO mirror_audio_purge(object, not_before, claimed) VALUES (old.object, 0, 0);
END;

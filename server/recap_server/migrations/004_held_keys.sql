-- R153: restored/moved keys retain their original ordinals, but do not count as ordinary live candidates.
ALTER TABLE key_registry ADD COLUMN held INTEGER NOT NULL DEFAULT 0 CHECK (held IN (0, 1));

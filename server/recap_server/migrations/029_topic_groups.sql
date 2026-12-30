-- TGRP1: the parent group the owner filed a topic under (Family, Cars...), encrypted like every other mirrored value.
-- NULL is ungrouped, and is also every topic mirrored before the phone sent it.
ALTER TABLE mirror_topics ADD COLUMN group_name BLOB;

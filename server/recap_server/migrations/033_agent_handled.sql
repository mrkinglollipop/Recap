-- AGT1: what a commitment records about where it came from, and the marker an agent leaves on one it has dealt with.
-- Follow-up source (encrypted like every mirrored value). NULL is every commitment mirrored before the phone sent it.
ALTER TABLE mirror_follow_ups ADD COLUMN quote BLOB;
ALTER TABLE mirror_follow_ups ADD COLUMN start_ms BLOB;
ALTER TABLE mirror_follow_ups ADD COLUMN direction BLOB;
-- Handled markers: an agent's own dedupe note ("I already made this reminder"), so two agents or two runs do not
-- suggest the same thing twice. Recap keeps no task state and the app never reads this table. The agent's note is
-- encrypted; the row keeps only the item's mirror ID (a commitment ID or a key-detail ID) and when it was marked.
CREATE TABLE mirror_handled (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('follow_up', 'key_detail')),
    item_id TEXT NOT NULL,
    handled_at INTEGER NOT NULL,
    note BLOB,
    PRIMARY KEY (account_id, kind, item_id)
) STRICT;

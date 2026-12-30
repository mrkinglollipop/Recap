-- PRF1 slice 5: people and pet profiles in the mirror. One document per person or pet the phone projects: its name,
-- aliases and kind, and each current detail with the conversation lines it came from. Values are encrypted JSON BLOBs
-- like the other mirror tables. A detail's sources name mirrored conversations; reads show only the sources whose
-- conversation is still in the mirror, and withdraw a detail left with none.
CREATE TABLE mirror_profiles (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    name BLOB NOT NULL,
    aliases BLOB NOT NULL,
    kind BLOB NOT NULL,
    updated_at BLOB NOT NULL,
    PRIMARY KEY (account_id, id)
) STRICT;
CREATE TABLE mirror_profile_facts (
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    person_id TEXT NOT NULL,
    field BLOB NOT NULL,
    value BLOB NOT NULL,
    unit BLOB NOT NULL,
    author BLOB NOT NULL,
    observed_on BLOB NOT NULL,
    first_seen BLOB NOT NULL,
    last_seen BLOB NOT NULL,
    revision BLOB NOT NULL,
    sources BLOB NOT NULL,
    earlier_sources BLOB NOT NULL,
    PRIMARY KEY (account_id, id),
    FOREIGN KEY (account_id, person_id) REFERENCES mirror_profiles(account_id, id) ON DELETE CASCADE
) STRICT;
CREATE INDEX mirror_profile_facts_person ON mirror_profile_facts(account_id, person_id);

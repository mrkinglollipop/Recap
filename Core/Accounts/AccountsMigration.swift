import GRDB

extension RecapDatabase {
    /// Snapshot content, enumerated so new tables require an explicit schema-test decision.
    static let accountSnapshotTables: Set<String> = [
        "segment", "transcript_chunk", "bookmark", "outside_import", "conversation", "summary", "item", "item_source",
        "item_input", "person", "thread", "run", "job", "job_input", "conversation_person", "conversation_thread",
        "conversation_join", "conversation_separation", "conversation_adjustment", "owner_action", "handoff", "handoff_source", "rollup_input",
        "place", "place_fix", "place_visit", "forgotten_range", "setting", "profile",
        "ask_thread", "ask_exchange", "ask_exchange_source", "ask_exchange_input", "ask_attachment", "ask_action",
        "made_item", "made_item_source", "made_item_input", "collection", "collection_item", "recap_version",
        "transcript_correction", "rule", "color_tag_name", "conversation_color", "collection_color"
    ]
    /// Created after accounts-and-stores; org1-collections installs their sequence triggers.
    static let collectionsTables: Set<String> = ["collection", "collection_item"]
    /// Organize part 1: tag names, a conversation's colour tags and a folder's colour. Created after accounts-and-stores;
    /// org2-color-tags installs their sequence triggers, so a tag edit schedules a snapshot like a folder edit does.
    static let colorTagTables: Set<String> = ["color_tag_name", "conversation_color", "collection_color"]
    /// RV1: created after accounts-and-stores; rv2-recap-version-snapshot-seq installs its sequence triggers.
    static let recapVersionTables: Set<String> = ["recap_version"]
    /// RUL2: created after accounts-and-stores; rule2-backed-up-rules installs its sequence triggers.
    static let ruleTables: Set<String> = ["rule"]
    /// PT1a: tables made after `accounts-and-stores`; their sequence triggers come from the `people-topics-edit` migration.
    static let peopleTopicsTables: [String] = ["entity_block", "topic_membership"]
    static func migrateAccountsAndStores(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE profile ADD COLUMN account_id TEXT;
            ALTER TABLE profile ADD COLUMN account_key_id TEXT;
            ALTER TABLE profile ADD COLUMN audio_store TEXT CHECK(audio_store IS NULL OR audio_store IN ('icloud','r2','none'));
            ALTER TABLE profile ADD COLUMN icloud_user_hash TEXT;
            ALTER TABLE profile ADD COLUMN audio_change_token BLOB;
            ALTER TABLE profile ADD COLUMN late_audio_scan_until INTEGER;
            ALTER TABLE profile ADD COLUMN server_epoch TEXT;
            ALTER TABLE profile ADD COLUMN writer_lost_at INTEGER;
            ALTER TABLE profile ADD COLUMN wrap_revision INTEGER;
            ALTER TABLE profile ADD COLUMN recode_prompt_at INTEGER;
            ALTER TABLE profile ADD COLUMN events_seen INTEGER;
            ALTER TABLE profile ADD COLUMN snapshot_seq INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE profile ADD COLUMN snapshot_due_at INTEGER;
            ALTER TABLE archive_object ADD COLUMN store TEXT CHECK(store IS NULL OR store IN ('linode','icloud','r2'));
            ALTER TABLE archive_object ADD COLUMN transport_id TEXT;
            ALTER TABLE archive_delete ADD COLUMN store TEXT;
            CREATE TABLE change_seq(id INTEGER PRIMARY KEY CHECK(id=1), value INTEGER NOT NULL);
            INSERT INTO change_seq VALUES(1,1);
            CREATE TABLE setting(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            UPDATE archive_object SET store=CASE kind WHEN 'audio' THEN 'r2' ELSE 'linode' END WHERE store IS NULL;
            UPDATE archive_delete SET store='linode' WHERE store IS NULL;
            """)
        for table in accountSnapshotTables where table != "conversation_adjustment" && table != "transcript_correction"
            && !collectionsTables.contains(table) && !recapVersionTables.contains(table) && !ruleTables.contains(table)
            && !colorTagTables.contains(table) {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                let condition = table == "profile" && action == "UPDATE" ? """
                    WHEN old.display_name IS NOT new.display_name OR old.color IS NOT new.color
                    OR old.local_audio_days IS NOT new.local_audio_days OR old.upload_on_cellular IS NOT new.upload_on_cellular
                    OR old.audio_store IS NOT new.audio_store
                    """ : ""
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) \(condition) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }
}

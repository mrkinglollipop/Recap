import GRDB

/// Migrations for the phone's hosted audio upload and forget ledgers.
enum HostedAudioMigration {
    static let migration = "srv3-hosted-audio"
    static let uploadConflictMigration = "srv4-hosted-upload-conflicts"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE server_processing ADD COLUMN hosted_origin TEXT;
            ALTER TABLE server_processing ADD COLUMN hosted_account TEXT;
            ALTER TABLE server_processing ADD COLUMN hosted_pause_reset INTEGER;
            CREATE TABLE hosted_audio_copy (
                origin TEXT NOT NULL, account TEXT NOT NULL, segment_uid TEXT NOT NULL,
                PRIMARY KEY (origin,account,segment_uid)
            );
            CREATE TABLE hosted_audio_forget (
                origin TEXT NOT NULL, account TEXT NOT NULL, forget_id TEXT NOT NULL,
                segment_uid TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
                pending INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (origin,account,forget_id)
            );
            CREATE TRIGGER hosted_audio_forget_insert AFTER INSERT ON forgotten_range BEGIN
                INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
                SELECT h.origin,h.account,'hosted-'||s.uid||'-'||new.start_time||'-'||new.end_time,
                       s.uid,new.start_time,new.end_time
                  FROM segment s JOIN hosted_audio_copy h ON h.segment_uid=s.uid WHERE s.id=new.segment_id;
            END;
            CREATE TRIGGER hosted_audio_forget_hull AFTER UPDATE OF start_time,end_time ON forgotten_range
              WHEN new.start_time IS NOT old.start_time OR new.end_time IS NOT old.end_time BEGIN
                INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
                SELECT h.origin,h.account,'hosted-'||s.uid||'-'||new.start_time||'-'||new.end_time,
                       s.uid,new.start_time,new.end_time
                  FROM segment s JOIN hosted_audio_copy h ON h.segment_uid=s.uid WHERE s.id=new.segment_id;
            END;
            """)
    }

    static func migrateUploadConflicts(_ db: Database) throws {
        // Earlier development builds may already have the additive column.
        guard try !db.columns(in: "server_processing").contains(where: { $0.name == "hosted_upload_conflicts" }) else { return }
        try db.execute(sql: "ALTER TABLE server_processing ADD COLUMN hosted_upload_conflicts INTEGER NOT NULL DEFAULT 0")
    }
}

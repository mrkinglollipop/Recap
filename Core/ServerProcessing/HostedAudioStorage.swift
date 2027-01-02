import Foundation
import GRDB

/// Device-local metadata only. An upload may have reached the server even if the phone never got a reply.
/// Keep its destination independently of the segment row, which a Forget or restore may remove.
enum HostedAudioStorage {
    static let migration = "srv3-hosted-audio"
    static let uploadConflictMigration = "srv4-hosted-upload-conflicts"

    struct Destination: Equatable {
        let origin: String
        let account: String
        init(_ membership: HostedCloudMembership) {
            origin = membership.origin.absoluteString
            account = membership.session.accountID
        }
        var key: String { origin + "|" + account }
    }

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

    static func permits(_ db: Database, segment: Int64, joinedAt: Int64, fileEnd: Int64? = nil) throws -> Bool {
        guard try !ServerProcessingMode.onDeviceOnly(db),
              let row = try Row.fetchOne(db, sql: """
                SELECT CAST(round(start_time*1000) AS INTEGER) AS start,
                       CAST(round(end_time*1000) AS INTEGER) AS end
                FROM segment WHERE id=? AND import_id IS NULL AND kind='audio' AND audio_path IS NOT NULL
                """, arguments: [segment]),
              (row["start"] as Int64) > joinedAt else { return false }
        let start: Int64 = row["start"]
        let end = max(start, fileEnd ?? (row["end"] as Int64?) ?? start)
        if try RuleProcessingIntervals.policy(db, start: start, end: end).isKeptPrivate { return false }
        // As in Ask, the span of a conversation merged into a private conversation is private too.
        if try Bool.fetchOne(db, sql: """
            WITH RECURSIVE kept(id) AS (
                SELECT c.id FROM conversation c WHERE \(RuleProcessingIntervals.privateConversationSQL)
                UNION SELECT c.id FROM conversation c JOIN kept k ON c.merged_into=k.id WHERE c.state='merged'
            )
            SELECT EXISTS(SELECT 1 FROM conversation c JOIN kept k ON k.id=c.id
                          WHERE c.import_id IS NULL AND c.start_time<=? AND c.end_time>=?)
            """, arguments: [end, start]) == true { return false }
        // A file can begin mid-conversation after a rotation. Do not send any part of a conversation
        // that began before joining, or any file touched by a Forget.
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=?)
               AND NOT EXISTS(SELECT 1 FROM conversation WHERE import_id IS NULL AND start_time<=? AND end_time>=?)
            """, arguments: [segment, joinedAt, start]) == true
    }

    static func claim(_ db: Database, membership: HostedCloudMembership, now: Int64) throws {
        guard membership.offers(.audio, at: now), try !ServerProcessingMode.onDeviceOnly(db) else { return }
        let ids = try Int64.fetchAll(db, sql: """
            SELECT s.id FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
            WHERE s.import_id IS NULL AND s.kind='audio' AND s.audio_path IS NOT NULL
              AND round(s.start_time*1000)>?
              AND p.sealed=0 AND p.frame_count=0 AND p.consumed_through_ms IS NULL AND p.draft_failures=0
              AND NOT EXISTS(SELECT 1 FROM server_processing sp WHERE sp.segment_id=s.id)
              AND NOT EXISTS(SELECT 1 FROM transcript_run r WHERE r.segment_id=s.id)
              AND NOT EXISTS(SELECT 1 FROM transcript_chunk c WHERE c.segment_id=s.id)
            ORDER BY s.start_time,s.id
            """, arguments: [membership.joinedAt])
        let target = Destination(membership)
        for id in ids where try permits(db, segment: id, joinedAt: membership.joinedAt) {
            try db.execute(sql: """
                INSERT INTO server_processing(segment_id,state,updated_at,hosted_origin,hosted_account,closed_at)
                VALUES(?,'waiting',?,?,?,?)
                """, arguments: [id, now, target.origin, target.account, now])
        }
    }

    static func rememberUpload(_ db: Database, target: Destination, uid: String) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO hosted_audio_copy VALUES(?,?,?)",
                       arguments: [target.origin, target.account, uid])
    }

    /// Snapshots may predate the copy, a pending Forget, or both. Carry both independently of
    /// the segment row (including when the old phone already removed the segment).
    struct RestoreRecords: Sendable {
        let copies: [(origin: String, account: String, uid: String)]
        let forgets: [(origin: String, account: String, id: String, uid: String, start: Int64, end: Int64, pending: Int)]
        let pendingJournal: [String]

        init(_ source: Database) throws {
            copies = try source.tableExists("hosted_audio_copy")
                ? Row.fetchAll(source, sql: "SELECT origin,account,segment_uid FROM hosted_audio_copy").map {
                    (origin: $0["origin"], account: $0["account"], uid: $0["segment_uid"])
                } : []
            forgets = try source.tableExists("hosted_audio_forget")
                ? Row.fetchAll(source, sql: "SELECT origin,account,forget_id,segment_uid,start_ms,end_ms,pending FROM hosted_audio_forget").map {
                    (origin: $0["origin"], account: $0["account"], id: $0["forget_id"], uid: $0["segment_uid"],
                     start: $0["start_ms"], end: $0["end_ms"], pending: $0["pending"])
                } : []
            pendingJournal = try source.tableExists("owner_action") ? HostedAudioStorage.pendingJournal(in: source) : []
        }
    }

    static func carryForRestore(_ records: RestoreRecords?, to destination: Database) throws {
        for copy in records?.copies ?? [] {
            try destination.execute(sql: "INSERT OR IGNORE INTO hosted_audio_copy VALUES(?,?,?)",
                                    arguments: [copy.origin, copy.account, copy.uid])
        }
        for forget in records?.forgets ?? [] {
            let arguments: StatementArguments = [forget.origin, forget.account, forget.id, forget.uid,
                                                 forget.start, forget.end, forget.pending]
            try destination.execute(sql: """
                INSERT INTO hosted_audio_forget VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(origin,account,forget_id) DO UPDATE SET pending=max(pending,excluded.pending)
                """, arguments: arguments)
        }
        guard try Bool.fetchOne(destination, sql: "SELECT EXISTS(SELECT 1 FROM hosted_audio_copy)") == true else { return }
        // A journal applied during staging could not enqueue a Forget for a copy missing from
        // that snapshot. Rebuild those obligations now, with the very same IDs as the live trigger.
        try destination.execute(sql: """
            INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
            SELECT h.origin,h.account,'hosted-'||s.uid||'-'||f.start_time||'-'||f.end_time,
                   s.uid,f.start_time,f.end_time
              FROM hosted_audio_copy h JOIN segment s ON s.uid=h.segment_uid JOIN forgotten_range f ON f.segment_id=s.id
            """)
        // A staged Forget can also be waiting for a recording missing from the snapshot. The
        // known hosted copy still needs that Forget even if no local segment ever comes back.
        let journal = try pendingJournal(in: destination) + (records?.pendingJournal ?? [])
        for payload in journal {
            for range in OwnerJournal.ranges(payload) where range.end > range.start {
                try destination.execute(sql: """
                    INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
                    SELECT origin,account,?,segment_uid,?,? FROM hosted_audio_copy WHERE segment_uid=?
                    """, arguments: ["hosted-\(range.segmentUID)-\(range.start)-\(range.end)", range.start, range.end, range.segmentUID])
            }
        }
    }

    private static func pendingJournal(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT payload FROM owner_action WHERE kind='forget' AND replayed_at IS NULL")
    }

    static func hasRestoreObligations(_ db: Database) throws -> Bool {
        for table in ["hosted_audio_copy", "hosted_audio_forget"] where try db.tableExists(table) {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table))") == true { return true }
        }
        return false
    }

    static func owesForget(_ db: Database, target: Destination) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM hosted_audio_forget WHERE origin=? AND account=? AND recap_accepts_forget_uid(segment_uid))
            """,
                          arguments: [target.origin, target.account]) == true
    }

    static func sendForgets(_ database: RecapDatabase, target: Destination, api: ServerProcessingAPI) async throws {
        let batch = try await database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT forget_id,segment_uid,start_ms,end_ms FROM hosted_audio_forget
                WHERE origin=? AND account=? AND recap_accepts_forget_uid(segment_uid) ORDER BY pending,rowid LIMIT ?
                """, arguments: [target.origin, target.account, ServerForgetOutbox.batch]).map {
                ServerProcessingWire.Forget(forgetId: $0["forget_id"], segmentUid: $0["segment_uid"],
                                            startMs: $0["start_ms"], endMs: $0["end_ms"])
            }
        }
        guard !batch.isEmpty else { return }
        let ids = Set(batch.map(\.forgetId))
        let states = try await api.forgets(batch)
        try await database.queue.write { db in
            // The server acknowledges the purge only after every copy is removed. A lost response
            // or `pending` is an outstanding obligation and the next round sends the same ID.
            for answer in states where ids.contains(answer.forgetId) {
                let args: StatementArguments = [target.origin, target.account, answer.forgetId]
                if answer.state == "done" {
                    try db.execute(sql: "DELETE FROM hosted_audio_forget WHERE origin=? AND account=? AND forget_id=?", arguments: args)
                } else if answer.state == "pending" {
                    try db.execute(sql: "UPDATE hosted_audio_forget SET pending=1 WHERE origin=? AND account=? AND forget_id=?", arguments: args)
                }
            }
        }
    }
}

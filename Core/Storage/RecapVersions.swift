import Foundation
import GRDB

/// Browsable, durable snapshots of recap text. Undo keeps its existing per-action receipt;
/// this store is the longer-lived history shown to the owner.
struct RecapVersion: Identifiable, Hashable {
    let id: Int64
    let conversationID: Int64
    let createdAt: Int64
    let source: String
    let body: String
    let layout: String?
}

final class RecapVersionStore {
    static let retentionLimit = 50
    let database: RecapDatabase
    init(database: RecapDatabase) { self.database = database }

    /// Keeps the recap a regroup is about to remove (a Combine, Separate or model boundary that
    /// retires or clears this row). Nothing is ever dropped without a version.
    /// `span` is the span the recap covered before this regroup changed the row (Forget finds the
    /// version by it).
    static func saveBeforeRemoving(_ db: Database, conversationID: Int64, span: (start: Int64, end: Int64)) throws {
        try saveCurrent(db, conversationID: conversationID, source: "Regroup", span: span)
    }

    static func saveCurrent(_ db: Database, conversationID: Int64, source: String,
                            now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded()),
                            span override: (start: Int64, end: Int64)? = nil) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT body,layout,coverage_start,coverage_end,photo_ids FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversationID)]) else { return }
        let body: String = row["body"]
        // RV3: the span this recap covered, so Forget can find it wherever its words later live.
        var span = override
        if span == nil, let current = try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [conversationID]) {
            span = (start: current["start_time"] as Int64, end: current["end_time"] as Int64)
        }
        // A restored recap may quote more than its card now holds: its coverage widens the span.
        if let low = row["coverage_start"] as Int64?, let high = row["coverage_end"] as Int64? {
            span = span.map { (start: min($0.start, low), end: max($0.end, high)) } ?? (start: low, end: high)
        }
        // CTXI2: the photos Claude saw for this recap stay with it (identifiers only).
        try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body,layout,span_start,span_end,photo_ids) VALUES(?,?,?,?,?,?,?,?)",
                       arguments: [conversationID, now, source, body, row["layout"] as String?, span?.start, span?.end, row["photo_ids"] as String?])
        try db.execute(sql: """
            DELETE FROM recap_version WHERE conversation_id=? AND id NOT IN (
              SELECT id FROM recap_version WHERE conversation_id=? ORDER BY created_at DESC,id DESC LIMIT ?)
            """, arguments: [conversationID, conversationID, retentionLimit])
    }

    /// This conversation and every conversation merged into it, however many steps back. A regroup
    /// retires a row into its neighbour; that row's saved recaps stay its own, so they are listed
    /// here too and can be restored onto the conversation that now holds those words.
    static let lineageSQL = """
        WITH RECURSIVE lineage(id) AS (
          SELECT ? UNION SELECT c.id FROM conversation c JOIN lineage l ON c.merged_into=l.id WHERE c.state='merged')
        """

    func versions(conversationID: Int64) throws -> [RecapVersion] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: Self.lineageSQL + " SELECT * FROM recap_version WHERE conversation_id IN (SELECT id FROM lineage) ORDER BY created_at DESC,id DESC", arguments: [conversationID]).map {
                RecapVersion(id: $0["id"], conversationID: $0["conversation_id"], createdAt: $0["created_at"], source: $0["source"], body: $0["body"], layout: $0["layout"])
            }
        }
    }

    func restore(_ versionID: Int64, conversationID: Int64) throws {
        try database.queue.write { db in try Self.restore(db, versionID: versionID, conversationID: conversationID) }
    }

    /// `restore` in the caller's transaction (Undo of a Separate restores the version it kept).
    static func restore(_ db: Database, versionID: Int64, conversationID: Int64,
                        now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws {
        guard let version = try Row.fetchOne(db, sql: Self.lineageSQL + " SELECT body,layout,conversation_id,span_start,span_end,photo_ids FROM recap_version WHERE id=? AND conversation_id IN (SELECT id FROM lineage)", arguments: [conversationID, versionID]),
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND state!='merged')", arguments: [conversationID]) == true else {
            throw ProcessingStore.StoreError.itemNotFound
        }
        try Self.saveCurrent(db, conversationID: conversationID, source: "Restore", now: now)
        let key = String(conversationID)
        try db.execute(sql: "UPDATE summary SET body=?,layout=?,photo_ids=? WHERE scope='conversation' AND scope_key=?",
                       arguments: [version["body"] as String, version["layout"] as String?, version["photo_ids"] as String?, key])
        if db.changesCount == 0 {
            // Right after a regroup the card has no recap yet (its new one is still queued).
            // The restored text becomes its recap.
            // A survivor that never finished a recap has no run: the version's own card's run
            // (it wrote this recap) stands in.
            guard let conversation = try Row.fetchOne(db, sql: """
                    SELECT c.transcript_rev, COALESCE(c.run_id, (SELECT run_id FROM conversation WHERE id=?)) AS run_id
                    FROM conversation c WHERE c.id=?
                    """, arguments: [version["conversation_id"] as Int64, conversationID]),
                  let run = conversation["run_id"] as Int64? else { throw ProcessingStore.StoreError.itemNotFound }
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id,layout,photo_ids) VALUES('conversation',?,?,?,?,?,?)",
                           arguments: [key, version["body"] as String, conversation["transcript_rev"] as Int64, run, version["layout"] as String?, version["photo_ids"] as String?])
        }
        // The restored recap quotes what the version covered, which may reach past this card
        // (a version from before a Separate): Forget reads this coverage.
        try db.execute(sql: """
            UPDATE summary SET
              coverage_start=(SELECT MIN(COALESCE(?,start_time),start_time) FROM conversation WHERE id=?),
              coverage_end=(SELECT MAX(COALESCE(?,end_time),end_time) FROM conversation WHERE id=?)
            WHERE scope='conversation' AND scope_key=?
            """, arguments: [version["span_start"] as Int64?, conversationID, version["span_end"] as Int64?, conversationID, key])
        // VF1: the restored gist is the owner's choice; it no longer follows the voices.
        try VoiceFill.releaseGist(db, conversationID: conversationID)
        // The owner's Restore wins: a recap still queued for this card must not replace it.
        try db.execute(sql: "UPDATE job SET desired=0 WHERE kind='extract' AND target=? AND state!='done'", arguments: [key])
        try ExtractionJobs.supersedeUnsent(db, where: "kind='extract' AND target=?", arguments: [key], now: now)
    }
}

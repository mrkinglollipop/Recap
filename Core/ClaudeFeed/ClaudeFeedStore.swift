import Foundation
import GRDB

struct ClaudeActivity: Identifiable, Equatable {
    let id: Int64
    let kind: String
    let title: String
    let importID: Int64?
    let undone: Bool
    var undoReason: String? = nil
    var isEdit: Bool { ClaudeEdits.kinds.contains(kind) }
    var attribution: String { undone ? (isEdit ? "Undone · by Claude" : "Removed · by Claude") : kind == "delete_conversation" || kind == "delete_follow_up" ? "Deleted by Claude" : isEdit ? "Changed by Claude" : "Added by Claude" }
}

/// Durable account/change receipts live beside the imported rows, not in defaults.
final class ClaudeFeedStore {
    static let audioActivityTitle = "Audio recording"
    let database: RecapDatabase
    init(database: RecapDatabase) { self.database = database }
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE claude_feed_application (
              account_id TEXT NOT NULL, change_id INTEGER NOT NULL, kind TEXT NOT NULL,
              title TEXT NOT NULL, import_id INTEGER REFERENCES outside_import(id) ON DELETE SET NULL,
              state TEXT NOT NULL DEFAULT 'applied', reason TEXT, undone INTEGER NOT NULL DEFAULT 0,
              acknowledged INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY(account_id,change_id));
            CREATE TABLE claude_feed_cursor (account_id TEXT PRIMARY KEY, after_id INTEGER NOT NULL);
            """)
    }
    func cursor(account: String) throws -> Int64 {
        try database.queue.read { try Int64.fetchOne($0, sql:"SELECT after_id FROM claude_feed_cursor WHERE account_id=?",arguments:[account]) ?? 0 }
    }
    func outcome(account: String, id: Int64) throws -> (state: String, reason: String?)? {
        try database.queue.read { db in
            try Row.fetchOne(db, sql:"SELECT state,reason FROM claude_feed_application WHERE account_id=? AND change_id=? AND state!='applying'",arguments:[account,id]).map { ($0["state"],$0["reason"]) }
        }
    }
    func pendingAcknowledgements(account: String) throws -> [(id: Int64, state: String, reason: String?)] {
        try database.queue.read { db in
            try Row.fetchAll(db,sql:"SELECT change_id,state,reason FROM claude_feed_application WHERE account_id=? AND acknowledged=0 AND state!='applying' ORDER BY change_id",arguments:[account]).map { ($0["change_id"],$0["state"],$0["reason"]) }
        }
    }
    func advance(account: String, id: Int64) throws {
        try database.queue.write { db in
            try db.execute(sql:"UPDATE claude_feed_application SET acknowledged=1 WHERE account_id=? AND change_id=?",arguments:[account,id])
            try db.execute(sql:"INSERT INTO claude_feed_cursor(account_id,after_id) VALUES(?,?) ON CONFLICT(account_id) DO UPDATE SET after_id=MAX(after_id,excluded.after_id)",arguments:[account,id]) }
    }
    func activity(account: String) throws -> [ClaudeActivity] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql:"SELECT * FROM claude_feed_application WHERE account_id=? AND state='applied' ORDER BY change_id DESC",arguments:[account]).map { row in
                let kind: String = row["kind"]
                let undone: Bool = row["undone"]
                let undo = (row["undo_json"] as String?).flatMap { try? JSONDecoder().decode(ClaudeEditUndo.self,from:Data($0.utf8)) }
                var reason: String? = row["undo_reason"]
                if !undone {
                    if kind == "delete_conversation" { reason = undo?.deleteCanRestore == true ? nil : ClaudeEditUndo.missingAudio }
                    else if let cid = undo?.conversationID,
                        try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM conversation WHERE id=?)",arguments:[cid]) != true {
                        reason = "Can’t undo: the conversation no longer exists on this iPhone."
                    }
                }
                return ClaudeActivity(id:row["change_id"],kind:kind,title:row["title"],importID:row["import_id"],undone:(undone && undo?.externalRemovalPending != true) || (!ClaudeEdits.kinds.contains(kind) && (row["import_id"] as Int64?) == nil),undoReason:reason)
            }
        }
    }
    static func record(_ db: Database, account: String, item: ClaudeFeedItem, importID: Int64?, title: String? = nil, state: String = "applied", reason: String? = nil) throws {
        let supplied = title ?? item.payload.title
        let audio = item.kind == "import_audio"
        let named = audio && supplied?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let activity = audio && !named ? audioActivityTitle : (supplied ?? "Transcript")
        try db.execute(sql: """
            INSERT OR IGNORE INTO claude_feed_application
              (account_id,change_id,kind,title,import_id,state,reason,import_title_supplied)
              VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(account_id,change_id) DO UPDATE SET
              state=excluded.state,reason=excluded.reason,undo_json=NULL,undo_reason=NULL
              WHERE claude_feed_application.state='applying' AND excluded.state='rejected'
            """, arguments: [account, item.id, item.kind, activity, importID, state, reason,
                             named])
    }
}

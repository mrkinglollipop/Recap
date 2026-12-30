import Foundation
import GRDB

extension ClaudeFeedApplier {
    func editTitle(_ item: ClaudeFeedItem) -> String {
        switch item.kind {
        case "update_recap": return "Updated recap"
        case "add_note": return "Added note"
        case "fix_transcript": return "Fixed transcript"
        case "create_follow_up": return "Created follow-up"
        case "update_follow_up": return "Updated follow-up"
        case "delete_follow_up": return "Deleted follow-up"
        case "update_person": return item.payload.profile == nil ? "Updated person" : "Corrected profile"
        case "set_topics": return "Changed topics"
        case "delete_conversation": return "Deleted conversation"
        default: return item.payload.title ?? "Change from Claude"
        }
    }
    func applyDelete(_ item: ClaudeFeedItem, account: String) async throws {
        let repository = repository
        let row = try await repository.database.queue.read { try ClaudeEdits.conversation($0,item.payload) }
        let id: Int64 = row["id"]
        guard let importID: Int64 = row["import_id"] else {
            try await applyPendantDelete(item, account: account, id: id)
            return
        }
        let key = Self.key(account:account,id:item.id)
        let snapshot = try await repository.database.queue.write { db -> ClaudeEditUndo in
            if let raw = try String.fetchOne(db,sql:"SELECT undo_json FROM claude_feed_application WHERE account_id=? AND change_id=? AND state='applying'",arguments:[account,item.id]) { return try JSONDecoder().decode(ClaudeEditUndo.self,from:Data(raw.utf8)) }
            let value = try ClaudeEditUndo.deletion(db,row:row,repository:repository)
            try ClaudeFeedStore.record(db,account:account,item:item,importID:nil,title:"Deleted conversation",state:"applying")
            try ClaudeEdits.persistUndo(value,db:db,key:key)
            return value
        }
        let receipt: (Database) throws -> Void = { db in
            try db.execute(sql:"UPDATE claude_feed_application SET state='applied' WHERE account_id=? AND change_id=?",arguments:[account,item.id])
            try ClaudeEdits.persistUndo(snapshot,db:db,key:key)
            try ClaudeEdits.journal(db,key:key,item:item)
        }
        // Forget's refusals are permanent for this item: reject it so the feed acknowledges and moves
        // on, instead of replaying the same failing delete and stalling every later change.
        do {
            if let deleteConversation { try await deleteConversation(id,receipt) }
            else {
                try await deleteImport(importID,{ db in
                    try Self.removeImportRecapRows(db,repository:repository,importID:importID)
                    try receipt(db)
                })
            }
        } catch let refusal as ForgetError {
            throw ClaudeFeedRejection(reason:Self.deleteRefusal(refusal))
        }
        if !snapshot.deleteCanRestore {
            try await repository.database.queue.write { db in
                try db.execute(sql:"UPDATE claude_feed_application SET undo_json=NULL,undo_reason=? WHERE account_id=? AND change_id=?",arguments:[ClaudeEditUndo.missingAudio,account,item.id])
            }
        }
    }
    static func deleteRefusal(_ error: ForgetError) -> String {
        switch error {
        case .separatedLine: return ForgetError.separatedLineMessage
        case .unreadableRecording: return "This iPhone couldn’t read the whole recording. The conversation was kept."
        default: return "This conversation can’t be deleted on this iPhone."
        }
    }
    func undoEdit(_ activity: ClaudeActivity, account: String) async throws {
        let database = repository.database
        let key = Self.key(account:account,id:activity.id)
        let flightKey = repository.root.path+":"+key
        guard Self.undoInProgress.insert(flightKey).inserted else { return }
        defer { Self.undoInProgress.remove(flightKey) }
        // State, targets, inverse and journal are checked/written in one serialized transaction.
        let pending = try await database.queue.write { db -> ClaudeEditUndo? in
            guard let raw = try Row.fetchOne(db,sql:"SELECT undo_json,undone,undo_reason FROM claude_feed_application WHERE account_id=? AND change_id=? AND state='applied'",arguments:[account,activity.id]) else { return nil }
            guard let json: String = raw["undo_json"] else {
                if raw["undone"] as Bool { return nil }
                throw ClaudeFeedRejection(reason:(raw["undo_reason"] as String?) ?? "This change cannot be undone.")
            }
            let undo = try JSONDecoder().decode(ClaudeEditUndo.self,from:Data(json.utf8))
            if raw["undone"] as Bool { return undo.externalRemovalPending == true ? undo : nil }
            if let reason: String = raw["undo_reason"] { throw ClaudeFeedRejection(reason:reason) }
            return try ClaudeEdits.undo(undo, kind: activity.kind, key: key, db: db, database: database)
        }
        guard var pending, pending.externalRemovalPending == true, let id = pending.externalID, let kind = pending.externalKind else { return }
        // EventKit cannot share a SQLite transaction. A durable pending receipt permits recovery
        // after a denied removal or interruption; local inverses and owner actions never run twice.
        try external.removeClaudeObject(kind:kind,id:id)
        pending.externalRemovalPending = false
        let completed = pending
        try await database.queue.write { try ClaudeEdits.persistUndo(completed,db:$0,key:key) }
    }
}

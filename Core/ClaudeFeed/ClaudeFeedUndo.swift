import Foundation
import GRDB

extension ClaudeFeedApplier {
    /// R155: Undo of an add deletes it, even after extraction has produced its recap.
    func undo(_ activity: ClaudeActivity, account: String) async throws {
        if activity.isEdit { try await undoEdit(activity,account:account); return }
        guard let importID = activity.importID else { return }
        let repository = repository, database = repository.database
        // BLZ5 (blitz F5): a second Undo of an add is a no-op, never a second delete and rollup rebuild.
        func undone() async throws -> Bool {
            try await database.queue.read { try Bool.fetchOne($0,sql:"SELECT undone FROM claude_feed_application WHERE account_id=? AND change_id=?",arguments:[account,activity.id]) } ?? false
        }
        if try await undone() { return }
        do {
            try await deleteImport(importID, { db in
                guard try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM claude_feed_application WHERE account_id=? AND change_id=? AND import_id=? AND undone=0)",arguments:[account,activity.id,importID]) == true else { throw ClaudeFeedError.response }
                try Self.removeImportRecapRows(db,repository:repository,importID:importID)
                try db.execute(sql:"UPDATE claude_feed_application SET undone=1 WHERE account_id=? AND change_id=?",arguments:[account,activity.id])
            })
        } catch {
            // Another Undo of the same add finished first: this one has nothing left to do.
            if (try? await undone()) == true { return }
            throw error
        }
    }
    nonisolated static func removeImportRecapRows(_ db: Database, repository: TranscriptRepository, importID: Int64) throws {
                let segments = try Int64.fetchAll(db,sql:"SELECT id FROM segment WHERE import_id=?",arguments:[importID])
                let stamp = Int64(Date().timeIntervalSince1970*1000)
                try db.execute(sql: """
                    UPDATE handoff SET sent_text='' WHERE id IN (
                        SELECT handoff_id FROM handoff_source WHERE segment_id IN (SELECT id FROM segment WHERE import_id=?)
                    ) OR item_id IN (
                        SELECT i.id FROM item i JOIN conversation c ON c.id=i.conversation_id WHERE c.import_id=?
                    )
                    """, arguments: [importID, importID])
                if let row = try Row.fetchOne(db,sql:"SELECT id,day FROM conversation WHERE import_id=?",arguments:[importID]) {
                    let conversation: Int64 = row["id"]
                    for generation in try String.fetchAll(db,sql:"SELECT DISTINCT generation FROM job WHERE kind='extract' AND target=?",arguments:[String(conversation)]) {
                        try ForgetSteps.cancelGeneration(db,generation:generation,at:stamp)
                    }
                    try db.execute(sql:"DELETE FROM job_input WHERE job_id IN (SELECT id FROM job WHERE kind='extract' AND target=?)",arguments:[String(conversation)])
                    // DEL-4: the Claude, Ask and owner edits of the import's card are read first and blanked once it is gone.
                    let edits = try ForgetSteps.ForgottenEdits.read(db,conversations:[conversation],deletedLines:[],goneOnly:true)
                    try ForgetSteps.clearTopicSummaries(db, conversations: [conversation])
                    try ProfileStore.forget(db, conversationID: conversation)
                    try db.execute(sql:"DELETE FROM item WHERE conversation_id=?",arguments:[conversation])
                    try db.execute(sql:"DELETE FROM summary WHERE scope='conversation' AND scope_key=?",arguments:[String(conversation)])
                    try db.execute(sql:"DELETE FROM conversation WHERE id=?",arguments:[conversation])
                    try ForgetSteps.blankEdits(db,edits)
                    let store = ProcessingStore(database:repository.database)
                    let day: String = row["day"]
                    let keys = try store.rollupScopeKeys(forDay:day)
                    try db.execute(sql:"DELETE FROM summary WHERE (scope='day' AND scope_key=?) OR (scope='week' AND scope_key=?)",arguments:[keys.day,keys.week])
                    try store.bumpScopes(db,day:day)
                }
                // Saved Ask answers and made files stay; only their links to the deleted segments go.
                let tables = ["job_input", "item_source", "handoff_source", "ask_exchange_input",
                              "made_item_input", "ask_exchange_source", "made_item_source"]
                for segment in segments {
                    for table in tables {
                        try db.execute(sql:"DELETE FROM \(table) WHERE segment_id=?",arguments:[segment])
                    }
                }
    }

}

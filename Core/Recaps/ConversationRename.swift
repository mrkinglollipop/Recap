import Foundation
import GRDB

/// Small additions A: the owner's own title for a conversation. It is the same owner edit Ask and Claude make
/// (`update_recap` with only a title, through `ClaudeEdits.apply`), journaled in `owner_action` like theirs, so it
/// replays from the journal, reaches the Mirror with the summary, and is held across every rewrite: Redo, Improve,
/// a Combine's new recap and a contract refresh all re-apply it through `OwnerCorrections.summaryBody`, because the
/// edit sets `summary.title_owner_edited`. Undo restores the previous title and its ownership from the same receipt.
///
/// Clearing the field does not bring back the recap's own title: once the owner's title replaces it, the generated
/// title is no longer stored apart from Versions (which `ClaudeEdits` saves before every edit), so an empty title
/// is refused and Undo or Versions is the way back.
struct ConversationRename {
    let database: RecapDatabase
    /// Who the journal and the version history name for this edit.
    static let by = "You"
    /// The `recap_version.source` saved before a rename ("Before renaming" in Versions).
    static let versionSource = "Rename"

    struct Receipt: Equatable {
        let key: String
        let conversationID: Int64
        let previousTitle: String?
        let undo: ClaudeEditUndo

        static func == (a: Receipt, b: Receipt) -> Bool { a.key == b.key }
    }

    enum RenameError: Error, Equatable {
        /// The field was empty or only spaces.
        case empty
        /// The conversation has no written recap yet; a title alone would stand in for one.
        case noRecap
    }

    /// The title as it is saved: one line, trimmed, never empty.
    static func cleaned(_ title: String) -> String? {
        let one = title.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return one.isEmpty ? nil : one
    }

    /// The recap's current title, as stored.
    static func currentTitle(_ db: Database, conversationID: Int64) throws -> String? {
        guard let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversationID)]),
              let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
        return object["title"] as? String
    }

    /// The owner's title, when the current one is theirs (Redo's confirmation names it); nil otherwise.
    static func ownerTitle(_ db: Database, conversationID: Int64) throws -> String? {
        guard try Int.fetchOne(db, sql: "SELECT title_owner_edited FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversationID)]) == 1 else { return nil }
        return try currentTitle(db, conversationID: conversationID).flatMap(cleaned)
    }

    /// Renames in the caller's transaction. nil when the title is already this one (nothing to undo).
    static func rename(_ db: Database, database: RecapDatabase, conversationID: Int64, to title: String,
                       at stamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000), key: String = "rename:" + UUID().uuidString) throws -> Receipt? {
        guard let clean = cleaned(title) else { throw RenameError.empty }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(conversationID)]) == true else {
            throw RenameError.noRecap
        }
        let previous = try currentTitle(db, conversationID: conversationID)
        if previous == clean, try ownerTitle(db, conversationID: conversationID) != nil { return nil }
        var payload = ClaudeFeedPayload()
        payload.by = by
        payload.conversation_id = String(conversationID)
        payload.changes = ["title": .string(clean)]
        let item = ClaudeFeedItem(id: 0, kind: "update_recap", payload: payload)
        let undo = try ClaudeEdits.apply(item, key: key, db: db, database: database, at: stamp)
        try ClaudeEdits.journal(db, key: key, item: item, at: stamp, by: by)
        return Receipt(key: key, conversationID: conversationID, previousTitle: previous, undo: undo)
    }

    /// Undo in the caller's transaction: the previous title and its ownership come back, and the journal records the undo.
    static func undo(_ db: Database, database: RecapDatabase, _ receipt: Receipt) throws {
        _ = try ClaudeEdits.undo(receipt.undo, kind: "update_recap", key: receipt.key, db: db, database: database)
    }

    func rename(_ conversationID: Int64, to title: String) async throws -> Receipt? {
        let database = database
        return try await Task.detached(priority: .userInitiated) {
            try database.queue.write { db in try Self.rename(db, database: database, conversationID: conversationID, to: title) }
        }.value
    }
    func undo(_ receipt: Receipt) async throws {
        let database = database
        try await Task.detached(priority: .userInitiated) {
            try database.queue.write { db in try Self.undo(db, database: database, receipt) }
        }.value
    }
}

/// Redo Recap's confirmation. A title the owner set stays, and the message says so in one clause.
enum RecapRedoWording {
    static func message(ownerTitle: String?) -> String {
        let kept = ownerTitle.map { " Your title “\($0)” stays." } ?? ""
        return "Claude writes it again from the transcript." + kept + " The current recap stays in Versions."
    }
    /// The wand's Rewrite With and the ⋯ menu's Improve With ask once, naming the model.
    static func rewriteTitle(model: String) -> String { "Rewrite with \(model)?" }
    static func rewriteButton(model: String) -> String { "Rewrite With \(model)" }
    static func rewriteMessage(ownerTitle: String?) -> String {
        let kept = ownerTitle.map { " Your title “\($0)” stays." } ?? ""
        return "The current recap stays in Versions." + kept + " You can cancel while it writes."
    }
    /// REDO2: the wand's top row rewrites with the cloud model that wrote the recap if it is still available. A recap
    /// written on the iPhone or by a model whose account is gone has no row; the wand's other models still rewrite it.
    static func sameModel(writer: String?, usable: [String]) -> String? {
        guard let writer, writer != "device", usable.contains(writer) else { return nil }
        return writer
    }
}

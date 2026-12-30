import Foundation
import GRDB

/// FIXL1: fix a wrong line in a recap where it is read, without going into the transcript.
///
/// A recap line is an `item` row, so this is the same owner edit Ask and Claude make (`update_item`,
/// `update_follow_up`, `delete_item`, `delete_follow_up` and `update_recap` for the summary at the top, through
/// `ClaudeEdits.apply`), journaled in `owner_action` so it replays and reaches the Mirror. What makes it stick:
/// - an edited line is `owner_state='edited'` and a removed one `'dropped'`; a rewrite (Redo, Improve, a new
///   template, Combine, Separate) deletes only `owner_state='none'` items and sends the rest as KEEP / DROPPED,
///   so the owner's wording stays and a removed line never comes back;
/// - Combine and Separate move items with the moment they cite, edits included;
/// - Today, key details, People, topics, the week summary and the connector read the same rows.
/// A plain edit makes no AI call. When the words the owner replaced are in what was said near the line, the same
/// words can be fixed in the transcript in the same step (`TranscriptCorrections`), and one Undo reverses both.
struct RecapLineEdit {
    let database: RecapDatabase
    /// Who the journal names: the same owner label as a rename.
    static let by = ConversationRename.by

    /// A line as the edit sheet shows it: the text to edit and the lines it cites.
    struct Line: Equatable {
        let uid: String
        let conversationID: Int64
        let isCommitment: Bool
        let text: String
        let edited: Bool
        /// What was said where the line came from, as it read when the line was made, oldest first.
        let quotes: [Quote]
        var spoken: ClosedRange<Int64>? {
            guard let first = quotes.map(\.start).min(), let last = quotes.map(\.end).max() else { return nil }
            return first...max(first, last)
        }
    }
    struct Quote: Equatable { let start: Int64; let end: Int64; let text: String }

    /// The same words fixed in what was said.
    struct TranscriptFix: Equatable {
        /// The exact edit this suggestion was made for, before trimming or storage.
        let replacementText: String
        let chunkID: Int64
        let oldWords: String
        let newWords: String
        /// The transcript line as it reads now (speaker label left off).
        let line: String
        func matching(_ text: String) -> TranscriptFix? { replacementText == text ? self : nil }
    }

    struct Receipt: Equatable {
        let key: String
        let kind: String
        let conversationID: Int64
        let undo: ClaudeEditUndo
        /// The transcript correction made in the same step, undone first.
        let correctionID: Int64?
        static func == (a: Receipt, b: Receipt) -> Bool { a.key == b.key }
    }

    enum EditError: Error, Equatable { case empty, gone }

    /// One paragraph, trimmed; nil when nothing is left. Line breaks inside a line become spaces.
    static func cleaned(_ text: String) -> String? {
        let one = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return one.isEmpty ? nil : one
    }

    static func line(_ db: Database, uid: String) throws -> Line? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT id,conversation_id,kind,text,owner_state FROM item WHERE uid=? AND owner_state!='dropped' AND dup_of IS NULL
            """, arguments: [uid]) else { return nil }
        let quotes = try Row.fetchAll(db, sql: "SELECT start_time,end_time,quote FROM item_source WHERE item_id=? ORDER BY start_time",
                                      arguments: [row["id"] as Int64])
            .map { row -> Quote in
                let quote: String = row["quote"]
                return Quote(start: row["start_time"], end: row["end_time"], text: SpeakerLabels.splitLabel(quote)?.rest ?? quote)
            }
        let edited = (row["owner_state"] as String) == "edited"
        let text: String = row["text"]
        return Line(uid: uid, conversationID: row["conversation_id"], isCommitment: (row["kind"] as String) == "promise",
                    text: edited ? text : SummaryNames.clean(text), edited: edited, quotes: quotes)
    }

    /// The words the owner replaced and what replaced them: the shortest differing run of words, with the
    /// punctuation both sides share at its ends left off. Nil when words were only added or only taken out (there
    /// is nothing to look for in the transcript then) or the change is a rewrite rather than a fix.
    static func changedWords(from old: String, to new: String) -> (old: String, new: String)? {
        let a = old.split(whereSeparator: \.isWhitespace).map(String.init)
        let b = new.split(whereSeparator: \.isWhitespace).map(String.init)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        var removed = a[head..<(a.count - tail)].joined(separator: " ")
        var added = b[head..<(b.count - tail)].joined(separator: " ")
        let marks = Set(".,;:!?\"“”‘’'()")
        while let x = removed.last, let y = added.last, x == y, marks.contains(x) { removed.removeLast(); added.removeLast() }
        while let x = removed.first, let y = added.first, x == y, marks.contains(x) { removed.removeFirst(); added.removeFirst() }
        guard !removed.isEmpty, !added.isEmpty, removed != added,
              removed.split(separator: " ").count <= 6, added.split(separator: " ").count <= 8 else { return nil }
        return (removed, added)
    }

    /// The transcript fix to offer for this edit, when the replaced words were said near the line. `old` is the line
    /// as the sheet showed it (names as the recap shows them), which is what the owner typed over.
    static func transcriptFix(_ db: Database, line: Line, from old: String? = nil, to newText: String, replacementText: String? = nil) throws -> TranscriptFix? {
        guard let spoken = line.spoken, let changed = changedWords(from: old ?? line.text, to: newText),
              let found = try TranscriptCorrections.line(db, conversation: line.conversationID, holding: changed.old, near: spoken) else { return nil }
        return TranscriptFix(replacementText: replacementText ?? newText, chunkID: found.chunkID, oldWords: changed.old, newWords: changed.new, line: found.text)
    }

    /// Edits the line in the caller's transaction. nil when the text is unchanged (nothing to undo).
    static func edit(_ db: Database, database: RecapDatabase, uid: String, to text: String, fixing fix: TranscriptFix? = nil,
                     at stamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000), key: String = "line-edit:" + UUID().uuidString) throws -> Receipt? {
        guard let clean = cleaned(text) else { throw EditError.empty }
        guard let current = try line(db, uid: uid) else { throw EditError.gone }
        guard clean != current.text else { return nil }
        var payload = ClaudeFeedPayload()
        payload.by = by
        payload.id = uid
        payload.changes = ["text": .string(clean)]
        let kind = current.isCommitment ? "update_follow_up" : "update_item"
        let item = ClaudeFeedItem(id: 0, kind: kind, payload: payload)
        let undo = try ClaudeEdits.apply(item, key: key, db: db, database: database, at: stamp)
        try ClaudeEdits.journal(db, key: key, item: item, at: stamp, by: by)
        var correction: Int64?
        if let fix = fix?.matching(text) {
            // The recap line already says the new words, so the transcript fix must not raise "Recap out of date".
            try keepingUpdateHint(db, conversationID: current.conversationID) {
                try TranscriptCorrections.apply(db, conversation: current.conversationID, chunkID: fix.chunkID, oldWords: fix.oldWords,
                                                newWords: fix.newWords, scope: .line, now: stamp)
            }
            correction = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM transcript_correction WHERE chunk_id=?", arguments: [fix.chunkID])
        }
        return Receipt(key: key, kind: kind, conversationID: current.conversationID, undo: undo, correctionID: correction)
    }

    /// Takes the line out of the recap in the caller's transaction; a rewrite never brings it back.
    static func remove(_ db: Database, database: RecapDatabase, uid: String,
                       at stamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000), key: String = "line-remove:" + UUID().uuidString) throws -> Receipt {
        guard let current = try line(db, uid: uid) else { throw EditError.gone }
        var payload = ClaudeFeedPayload()
        payload.by = by
        payload.id = uid
        let kind = current.isCommitment ? "delete_follow_up" : "delete_item"
        let item = ClaudeFeedItem(id: 0, kind: kind, payload: payload)
        let undo = try ClaudeEdits.apply(item, key: key, db: db, database: database, at: stamp)
        try ClaudeEdits.journal(db, key: key, item: item, at: stamp, by: by)
        return Receipt(key: key, kind: kind, conversationID: current.conversationID, undo: undo, correctionID: nil)
    }

    /// The summary at the top of the recap, as stored.
    static func currentSummary(_ db: Database, conversationID: Int64) throws -> String? {
        guard let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversationID)]),
              let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
        return (object["gist"] as? String).map(SummaryNames.clean)
    }

    /// Edits the summary at the top. A rewrite keeps it (`gist_owner_edited`), as it keeps a renamed title.
    static func editSummary(_ db: Database, database: RecapDatabase, conversationID: Int64, to text: String,
                            at stamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000), key: String = "summary-edit:" + UUID().uuidString) throws -> Receipt? {
        guard let clean = cleaned(text) else { throw EditError.empty }
        guard let current = try currentSummary(db, conversationID: conversationID) else { throw EditError.gone }
        guard clean != current else { return nil }
        var payload = ClaudeFeedPayload()
        payload.by = by
        payload.conversation_id = String(conversationID)
        payload.changes = ["gist": .string(clean)]
        let item = ClaudeFeedItem(id: 0, kind: "update_recap", payload: payload)
        let undo = try ClaudeEdits.apply(item, key: key, db: db, database: database, at: stamp)
        try ClaudeEdits.journal(db, key: key, item: item, at: stamp, by: by)
        return Receipt(key: key, kind: "update_recap", conversationID: conversationID, undo: undo, correctionID: nil)
    }

    /// Undo in the caller's transaction: the transcript words first, then the line and its ownership.
    static func undo(_ db: Database, database: RecapDatabase, _ receipt: Receipt) throws {
        if let correction = receipt.correctionID {
            try keepingUpdateHint(db, conversationID: receipt.conversationID) { try TranscriptCorrections.undo(db, correctionID: correction) }
        }
        _ = try ClaudeEdits.undo(receipt.undo, kind: receipt.kind, key: receipt.key, db: db, database: database)
    }

    /// A transcript fix made together with its recap line leaves the recap's update note as it was.
    private static func keepingUpdateHint(_ db: Database, conversationID: Int64, _ body: () throws -> Void) throws {
        let hint = try String.fetchOne(db, sql: "SELECT update_hint FROM conversation WHERE id=?", arguments: [conversationID])
        try body()
        try db.execute(sql: "UPDATE conversation SET update_hint=? WHERE id=?", arguments: [hint, conversationID])
    }

    func line(_ uid: String) async throws -> Line? {
        let database = database
        return try await Task.detached(priority: .userInitiated) { try database.queue.read { db in try Self.line(db, uid: uid) } }.value
    }
    func transcriptFix(_ line: Line, from old: String, to newText: String, replacementText: String? = nil) async -> TranscriptFix? {
        let database = database
        let found: TranscriptFix? = await Task.detached(priority: .userInitiated) { () -> TranscriptFix? in
            do { return try database.queue.read { db in try Self.transcriptFix(db, line: line, from: old, to: newText, replacementText: replacementText) } } catch { return nil }
        }.value
        return found
    }
    func summary(_ conversationID: Int64) async throws -> String? {
        let database = database
        return try await Task.detached(priority: .userInitiated) { try database.queue.read { db in try Self.currentSummary(db, conversationID: conversationID) } }.value
    }
    func edit(_ uid: String, to text: String, fixing fix: TranscriptFix?) async throws -> Receipt? {
        let database = database
        return try await Task.detached(priority: .userInitiated) {
            try database.queue.write { db in try Self.edit(db, database: database, uid: uid, to: text, fixing: fix) }
        }.value
    }
    func remove(_ uid: String) async throws -> Receipt {
        let database = database
        return try await Task.detached(priority: .userInitiated) {
            try database.queue.write { db in try Self.remove(db, database: database, uid: uid) }
        }.value
    }
    func editSummary(_ conversationID: Int64, to text: String) async throws -> Receipt? {
        let database = database
        return try await Task.detached(priority: .userInitiated) {
            try database.queue.write { db in try Self.editSummary(db, database: database, conversationID: conversationID, to: text) }
        }.value
    }
    func undo(_ receipt: Receipt) async throws {
        let database = database
        try await Task.detached(priority: .userInitiated) {
            try database.queue.write { db in try Self.undo(db, database: database, receipt) }
        }.value
    }
}

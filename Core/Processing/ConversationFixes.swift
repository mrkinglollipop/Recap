import Foundation
import GRDB

/// PT1b: the owner's fixes on top of CS1's operations. "Combine with…" joins any
/// two pendant conversations (owner default: any two, as drawn), so the span between them joins too
/// and the join also bridges R34. Separate again is the Undo of that combine.
extension ConversationOperations {
    struct Join: Equatable {
        let token: UndoToken
        /// Where the right-hand conversation started: the "Combined here" marker.
        let at: Int64
    }

    @discardableResult func combineAny(_ a: Int64, _ b: Int64) throws -> UndoToken {
        try store.database.queue.write { try combineAny($0, a, b) }
    }
    @discardableResult func combineAny(_ db: Database, _ a: Int64, _ b: Int64) throws -> UndoToken {
        guard a != b else { throw OperationError.notAdjacent }
        let rows = try [Self.conversation(db, a), Self.conversation(db, b)]
            .sorted { ($0["start_time"] as Int64) < ($1["start_time"] as Int64) }
        let left = rows[0], right = rows[1]
        let start: Int64 = left["start_time"], end: Int64 = right["end_time"], stamp = now()
        // A join point at every card that joins on the right, the ones between too, so Undo puts back
        // each boundary it removed and not only the right-hand one. Same span and stamp: one Undo.
        let between = try Row.fetchAll(db, sql: """
            SELECT id,start_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time>? AND start_time<? AND id NOT IN (?,?)
            ORDER BY start_time,id
            """, arguments: [start, right["start_time"] as Int64, left["id"] as Int64, right["id"] as Int64])
        for card in between {
            try record(db, kind: "combine", start: start, end: end, point: card["start_time"], rightID: card["id"], origin: .manual, createdAt: stamp)
        }
        let token = try record(db, kind: "combine", start: start, end: end, point: right["start_time"], rightID: right["id"],
                               origin: .manual, createdAt: stamp)
        try rebuild(db)
        return token
    }

    /// Active owner combines joined inside this span, oldest join point first.
    func joins(start: Int64, end: Int64) throws -> [Join] {
        try store.database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id,at_time FROM conversation_adjustment
                WHERE kind='combine' AND origin='manual' AND undone_at IS NULL AND at_time>? AND at_time<=?
                ORDER BY at_time,id
                """, arguments: [start, end]).map { Join(token: UndoToken(id: $0["id"]), at: $0["at_time"]) }
        }
    }

    /// Separate where the owner tapped: `point` (wall ms) is a whole line's chunk start, or the clock
    /// of the first word of a tapped sentence (`TranscriptCut.clocks`). Exact: a point that starts
    /// no line or word is refused rather than moved to the next line.
    @discardableResult func separate(_ conversation: Int64, atTime point: Int64) throws -> UndoToken {
        try store.database.queue.write { db in
            let lines = try ConversationTranscript.read(db, conversationID: conversation, store: store)?.lines ?? []
            guard let cut = try Self.cut(db, lines, at: point) else { throw OperationError.invalidLine }
            return try separate(db, conversation, lines: lines, line: cut.line, word: cut.word)
        }
    }

    /// SEP3: Separate at several cuts at once. Every cut is checked against the same transcript and recorded before
    /// one rebuild, so the parts' recaps are each written once (cutting one at a time would rebuild, and queue a recap,
    /// after every cut). All or nothing: one bad cut refuses them all. Undo the returned tokens together (`undo(_:)`).
    @discardableResult func separate(_ conversation: Int64, atTimes points: [Int64]) throws -> [UndoToken] {
        let points = Array(Set(points)).sorted()
        guard !points.isEmpty else { throw OperationError.invalidLine }
        return try store.database.queue.write { db in
            let row = try Self.conversation(db, conversation)
            let lines = try ConversationTranscript.read(db, conversationID: conversation, store: store)?.lines ?? []
            var tokens: [UndoToken] = []
            for point in points {
                guard let cut = try Self.cut(db, lines, at: point) else { throw OperationError.invalidLine }
                try tokens.append(separate(db, conversation, lines: lines, line: cut.line, word: cut.word, rebuilding: false))
            }
            var made: [(point: Int64, token: UndoToken)] = []
            for token in tokens {
                let point = try Int64.fetchOne(db, sql: "SELECT at_time FROM conversation_adjustment WHERE id=?", arguments: [token.id])
                if let point { made.append((point, token)) }
            }
            try settleSeparate(db, start: row["start_time"], end: row["end_time"], cuts: made)
            return tokens
        }
    }

    /// The line and word (in that line's words) that start at `point`, by the same clocks the reader uses.
    static func cut(_ db: Database, _ lines: [ProcessingStore.TranscriptLine], at point: Int64) throws -> (line: Int, word: Int)? {
        let ids = Array(Set(lines.compactMap(\.chunkID)))
        let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        var starts: [Int64: Int64] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,CAST(round(start_time*1000) AS INTEGER) AS start_ms FROM transcript_chunk WHERE id IN (SELECT value FROM json_each(?))", arguments: [json]) {
            let id: Int64 = row["id"], start: Int64 = row["start_ms"]
            starts[id] = start
        }
        for (index, line) in lines.enumerated() {
            guard let id = line.chunkID, let chunkStart = starts[id], let words = line.words, !words.isEmpty,
                  TranscriptCut.ranges(words: words, text: line.text, ownerEdited: line.ownerEdited,
                                       chunkStart: chunkStart) != nil else {
                if line.startTime == point { return (index, 0) }
                continue
            }
            // The line's words keep their place in the chunk, so its first word clocks at the chunk's start.
            let base = line.wordRange?.lowerBound ?? 0
            let clock = words.indices.map { TranscriptCut.clock(words[$0], at: base + $0, chunkStart: chunkStart) }
            if let offset = clock.indices.first(where: { clock[$0] == point && ($0 == 0 || clock[$0 - 1] < point) }) { return (index, offset) }
        }
        return nil
    }

    /// Separate again: undoes the owner's combine at that join.
    func separateAgain(_ join: Join) throws { try undo(join.token) }

    /// SQL for "this conversation is shown": hidden (Not a conversation) pendant conversations leave
    /// Recaps, Ask and topics; an import's own `ambient` never hides it (C8).
    static let shownSQL = "(c.ambient=0 OR c.import_id IS NOT NULL)"
}

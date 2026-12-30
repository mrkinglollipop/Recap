import Foundation
import GRDB

/// IMP1: the owner's importance mark on a conversation, from the hold menu's Importance row.
/// "matters" keeps a conversation shown on Today whatever its recap's signal says; "noise" (shown as Not Important)
/// folds it into the quiet line. The mark never changes the recap's text. Marks are also how Recap learns what matters
/// to the owner: a few of them go to each new recap as examples (`examples`, off until an eval shows they help), and
/// the mirror carries every mark so recap-eval scores prompt changes against all of them.
enum ConversationImportance {
    static let matters = "matters"
    static let noise = "noise"
    static let values = [matters, noise]

    /// Sets (or, with nil, clears) the owner's mark and returns the mark it had, for Undo.
    @discardableResult
    static func set(_ value: String?, conversation id: Int64, database: RecapDatabase) throws -> String? {
        if let value { precondition(values.contains(value)) }
        return try database.queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT owner_signal FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) else {
                throw ConversationOperations.OperationError.missingConversation
            }
            let previous: String? = row["owner_signal"]
            try db.execute(sql: "UPDATE conversation SET owner_signal=? WHERE id=? AND owner_signal IS NOT ?", arguments: [value, id, value])
            // The owner's own choice now: a routine's earlier mark no longer counts as the routine's, and its Undo leaves it.
            try db.execute(sql: "UPDATE routine_filed SET changes=json_remove(changes,'$.mark','$.markWas') WHERE conversation_id=? AND json_extract(changes,'$.mark') IS NOT NULL",
                           arguments: [id])
            return previous
        }
    }

    /// A rebuild that joins conversations: the result matters when any piece of it did.
    static func raise(_ db: Database, conversation id: Int64) throws {
        try db.execute(sql: "UPDATE conversation SET owner_signal='matters' WHERE id=? AND owner_signal IS NOT 'matters'", arguments: [id])
    }

    // MARK: - Examples for new recaps

    /// Leave examples out until a recap evaluation shows that they help. While this flag is off,
    /// the request bytes are exactly as before.
    static let examplesEnabled = false
    /// At most this many of each mark go to one recap, so months of marks never grow the request: about 250 tokens.
    static let perMark = 3

    struct Example: Equatable {
        let conversationID: Int64
        let mark: String
        let title: String
        let gist: String
        let start: Int64
        let end: Int64
        /// How much it has in common with the conversation being written: shared named people, then the same place.
        let shared: Int
    }

    /// Up to `perMark` "matters" and `perMark` "noise" marks for a recap of `excluding`: the ones that share the most
    /// named people or the place with it, then the most recent. Only marked conversations with a written recap and no
    /// private rule count. General preferences, never a rule for one case: the selection changes as the marks grow.
    static func examples(_ db: Database, excluding conversationID: Int64, people: Set<Int64>, place: Int64?) throws -> [Example] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.id,c.owner_signal,c.start_time,c.end_time,c.place_id,s.body,
                   (SELECT group_concat(cp.person_id) FROM conversation_person cp WHERE cp.conversation_id=c.id) AS people
            FROM conversation c JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            WHERE c.owner_signal IS NOT NULL AND c.state!='merged' AND c.id!=? AND c.ambient=0 AND NOT \(RoutineFiling.routineMarkSQL)
            ORDER BY c.start_time DESC,c.id DESC LIMIT 400
            """, arguments: [conversationID])
        var picked: [Example] = []
        for mark in values {
            var candidates: [Example] = []
            for row in rows where (row["owner_signal"] as String) == mark {
                guard let body = try? JSONSerialization.jsonObject(with: Data((row["body"] as String).utf8)) as? [String: Any],
                      let title = body["title"] as? String, !title.isEmpty else { continue }
                let theirs = Set(((row["people"] as String?) ?? "").split(separator: ",").compactMap { Int64($0) })
                let samePlace = place != nil && (row["place_id"] as Int64?) == place
                candidates.append(Example(conversationID: row["id"], mark: mark, title: title, gist: body["gist"] as? String ?? "",
                                          start: row["start_time"], end: row["end_time"],
                                          shared: theirs.intersection(people).count * 2 + (samePlace ? 1 : 0)))
            }
            // Stable: rows are newest first, so equal scores keep the most recent.
            let ranked = candidates.enumerated().sorted { $0.element.shared != $1.element.shared ? $0.element.shared > $1.element.shared : $0.offset < $1.offset }
            var taken = 0
            for candidate in ranked.map(\.element) where taken < perMark {
                guard try !RuleProcessingIntervals.conversation(db, id: candidate.conversationID).isKeptPrivate else { continue }
                picked.append(candidate); taken += 1
            }
        }
        return picked.sorted { $0.start < $1.start }
    }

    /// The OWNER MARKS lines for the request header, or nil with no examples.
    static func block(_ examples: [Example], field: (String) -> String) -> String? {
        guard !examples.isEmpty else { return nil }
        return (["OWNER MARKS (earlier conversations the owner marked; preferences for signal only, not evidence):"]
            + examples.map { "\($0.mark == matters ? "matters" : "not important"): \"\(field($0.title))\" | \(field($0.gist))" })
            .joined(separator: "\n")
    }
}

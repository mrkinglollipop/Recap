import Foundation
import GRDB

/// Reads rollups for the screens that come later (P17's day page, a week view), with no UI here.
/// Every line resolves through its cited items to their first source anchor, so a play button
/// plays the moment (R33): "first" is the order `ProcessingStore` reads sources in (start, end,
/// then segment uid). A cited item that no longer exists is skipped. No count here or anywhere
/// comes from the model (R43, R47).
final class RollupStore {
    struct Anchor: Equatable {
        let segmentID: Int64
        let startTime: Int64
        let endTime: Int64
    }
    struct CitedItem: Equatable {
        let itemID: Int64
        let uid: String
        /// The item's first source.
        let anchor: Anchor
    }
    struct Line: Equatable {
        let text: String
        /// In the order the line cites them; the first one's anchor is the line's moment.
        let items: [CitedItem]
        var moment: Anchor? { items.first?.anchor }
    }
    struct Section: Equatable {
        let title: String
        let lines: [Line]
    }
    struct Day: Equatable {
        let key: String
        let paragraph: String
        let sections: [Section]
        /// TTR1: small things settled in passing; empty for a day written before schema v2.
        var remember: [Line] = []
        let inputRev: Int64
        let runID: Int64
    }
    struct Week: Equatable {
        let key: String
        let summary: String
        let themes: [Line]
        let inputRev: Int64
        let runID: Int64
    }
    /// SQL counts for a week, over `conversations(scope:)`.
    struct WeekCounts: Equatable {
        let conversations: Int
        /// Distinct people other than Me linked to those conversations (`conversation_person`).
        let people: Int
    }

    let store: ProcessingStore
    init(store: ProcessingStore) { self.store = store }

    func day(_ key: String) throws -> Day? {
        try store.database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.body,s.input_rev,s.run_id FROM summary s
                WHERE s.scope='day' AND s.scope_key=?
                """, arguments: [key]),
                  case .day(let paragraph, let sections, let remember)? = RollupValidator.decode(row["body"], kind: "day") else { return nil }
            return Day(key: key, paragraph: paragraph,
                       sections: try sections.map { Section(title: $0.title, lines: try $0.lines.map { try resolve(db, $0) }) },
                       remember: try remember.map { try resolve(db, $0) },
                       inputRev: row["input_rev"], runID: row["run_id"])
        }
    }

    func week(_ key: String) throws -> Week? {
        try store.database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.body,s.input_rev,s.run_id FROM summary s
                WHERE s.scope='week' AND s.scope_key=?
                """, arguments: [key]),
                  case .week(let summary, let themes)? = RollupValidator.decode(row["body"], kind: "week") else { return nil }
            return Week(key: key, summary: summary, themes: try themes.map { try resolve(db, $0) }, inputRev: row["input_rev"], runID: row["run_id"])
        }
    }

    /// The set a rollup reads: non-merged, non-ambient conversations of the day, or of every day
    /// of the ISO week, in time order. Empty for a key that is neither. An import counts whether
    /// or not it is `ambient` (C8: imports are explicit).
    func conversations(scope key: String) throws -> [ProcessingStore.Conversation] {
        guard let days = RollupScopes.days(of: key, timeZone: store.timeZone) else { return [] }
        return try store.conversations().filter { (!$0.ambient || $0.importID != nil) && days.contains($0.day) }
    }

    func weekCounts(_ key: String) throws -> WeekCounts {
        let ids = try conversations(scope: key).map(\.id)
        guard !ids.isEmpty else { return WeekCounts(conversations: 0, people: 0) }
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        let people = try store.database.queue.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(DISTINCT cp.person_id) FROM conversation_person cp JOIN person p ON p.id=cp.person_id
                WHERE p.is_self=0 AND cp.conversation_id IN (\(marks))
                """, arguments: StatementArguments(ids)) ?? 0
        }
        return WeekCounts(conversations: ids.count, people: people)
    }

    private func resolve(_ db: Database, _ line: RollupLine) throws -> Line {
        var items: [CitedItem] = []
        for ref in line.items {
            guard let id = Int64(ref.dropFirst()),
                  let item = try Row.fetchOne(db, sql: "SELECT id,uid FROM item WHERE id=?", arguments: [id]),
                  let source = try Row.fetchOne(db, sql: """
                    SELECT src.segment_id,src.start_time,src.end_time FROM item_source src JOIN segment s ON s.id=src.segment_id
                    WHERE src.item_id=? ORDER BY src.start_time,src.end_time,s.uid LIMIT 1
                    """, arguments: [id]) else { continue }
            items.append(CitedItem(itemID: item["id"], uid: item["uid"],
                                   anchor: Anchor(segmentID: source["segment_id"], startTime: source["start_time"], endTime: source["end_time"])))
        }
        return Line(text: line.text, items: items)
    }
}

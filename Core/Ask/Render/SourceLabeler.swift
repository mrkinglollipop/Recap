import Foundation
import GRDB

/// Turns a made item's sources into the text of a closing Sources list (F3 decision 3).
///
/// Each label is `<date> · <time> · <conversation title>`, or `Time unknown · <conversation title>` when the
/// source's segment belongs to an import with `time_known = 0` (R117). The date and time come from the
/// source's own `start_time`. The conversation is chosen first and its summary read after (R118: each lane
/// keeps its own conversations). A source whose segment belongs to an import takes that import's own lane
/// conversation and never another lane's; any other source takes the earliest pendant conversation
/// (`import_id IS NULL`, not merged, lowest id on a tie) whose span holds the start. No conversation, no
/// summary, or a missing or empty title gives "Conversation". A transcript line or a quote is never used. The labels are not part of a file's hash, so a conversation retitled later keeps its old
/// title in an existing PDF until something else rebuilds it.
struct SourceLabeler {
    let database: RecapDatabase
    var locale: Locale
    var timeZone: TimeZone

    init(database: RecapDatabase, locale: Locale = .current, timeZone: TimeZone = .current) {
        self.database = database; self.locale = locale; self.timeZone = timeZone
    }

    /// `ref` to the label's text after the ref (`"Nov 3, 2026 · 10:15 AM · Title"`).
    func labels(for sources: [AskStore.Source]) throws -> [String: String] {
        let date = DateFormatter(), time = DateFormatter()
        for formatter in [date, time] { formatter.locale = locale; formatter.timeZone = timeZone }
        date.dateStyle = .medium; date.timeStyle = .none
        time.dateStyle = .none; time.timeStyle = .short
        return try database.queue.read { db in
            var labels: [String: String] = [:]
            for source in sources {
                let context = try Row.fetchOne(db, sql: """
                    SELECT s.import_id AS import_id, o.time_known AS time_known
                    FROM segment s LEFT JOIN outside_import o ON o.id=s.import_id WHERE s.id=?
                    """, arguments: [source.segmentID])
                let importID: Int64? = context?["import_id"]
                let timeKnown: Int = context?["time_known"] ?? 1
                let conversation: Int64?
                if let importID {
                    conversation = try Int64.fetchOne(db, sql: """
                        SELECT id FROM conversation WHERE import_id=? AND state!='merged' ORDER BY start_time,id LIMIT 1
                        """, arguments: [importID])
                } else {
                    conversation = try Int64.fetchOne(db, sql: """
                        SELECT id FROM conversation WHERE import_id IS NULL AND state!='merged' AND start_time<=? AND end_time>=?
                        ORDER BY start_time,id LIMIT 1
                        """, arguments: [source.startTime, source.startTime])
                }
                let body = try conversation.flatMap { id in
                    try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
                }
                let title = body.flatMap(SearchTitle.summaryTitle(body:)) ?? "Conversation"
                if importID != nil, timeKnown == 0 {
                    labels[source.ref] = "Time unknown · " + title
                } else {
                    let when = Date(timeIntervalSince1970: Double(source.startTime) / 1000)
                    labels[source.ref] = date.string(from: when) + " · " + time.string(from: when) + " · " + title
                }
            }
            return labels
        }
    }
}

/// `a2` before `a10`: the number after the `a`, then the whole ref for anything else.
enum MadeRefOrder {
    static func number(_ ref: String) -> Int? {
        guard ref.hasPrefix("a"), let n = Int(ref.dropFirst()) else { return nil }
        return n
    }
    static func sorted<S: Sequence>(_ refs: S) -> [String] where S.Element == String {
        refs.sorted { left, right in
            switch (number(left), number(right)) {
            case let (a?, b?): return a != b ? a < b : left < right
            case (.some, nil): return true
            case (nil, .some): return false
            default: return left < right
            }
        }
    }
}

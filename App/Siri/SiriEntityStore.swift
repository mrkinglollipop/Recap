import Foundation
import GRDB

/// Reads stored entity fields only. Transcripts are read solely for the unindexed Moment query.
struct SiriEntityStore {
    let database: RecapDatabase

    func conversations(identifiers: [String]? = nil) throws -> [ConversationEntity] {
        try database.queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT c.*, (\(DayLine.countedConversation)) AS siri_counted,p.name AS place_name,o.uid AS import_uid,s.body AS summary_body FROM conversation c LEFT JOIN place p ON p.id=c.place_id LEFT JOIN outside_import o ON o.id=c.import_id LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT) ORDER BY c.start_time DESC,c.id DESC")
            let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as Int64, $0) })
            var emitted = Set<Int64>()
            return try (identifiers?.compactMap(Int64.init) ?? rows.map { $0["id"] as Int64 }).compactMap { original in
                var id = original
                var visited = Set<Int64>()
                while let row = byID[id], let next: Int64 = row["merged_into"] {
                    guard visited.insert(id).inserted else { return nil }
                    id = next
                }
                guard let row = byID[id], (row["siri_counted"] as Bool), emitted.insert(id).inserted else { return nil }
                let body = Self.object(row["summary_body"])
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
                let place: String = row["place_name"] ?? ""
                let people = try String.fetchAll(db, sql: "SELECT p.name FROM person p JOIN conversation_person cp ON cp.person_id=p.id WHERE cp.conversation_id=? ORDER BY p.name COLLATE NOCASE,p.id", arguments: [id])
                let subtitle = [Self.time(start), "\(max(0, end-start)/60000)min", place].filter { !$0.isEmpty }.joined(separator: " · ")
                return ConversationEntity(id: String(id), title: body["title"] as? String ?? "Conversation", gist: RecapEmphasis.plain(body["gist"] as? String ?? ""), day: row["day"], place: place, people: people, startMs: start, endMs: end, importUID: row["import_uid"], subtitle: subtitle)
            }
        }
    }

    /// SIRI-DAY1: the parts of one ongoing talk as the single conversation Today shows; nil for no parts.
    static func folded(_ parts: [ConversationEntity]) -> ConversationEntity? {
        guard let first = parts.first else { return nil }
        guard parts.count > 1 else { return first }
        let start = parts.map(\.startMs).min() ?? first.startMs, end = parts.map(\.endMs).max() ?? first.endMs
        let title = parts.first { $0.title != "Conversation" }?.title ?? first.title
        var gists: [String] = []
        for gist in parts.map(\.gist) where !gist.isEmpty && !gists.contains(gist) { gists.append(gist) }
        var people: [String] = []
        for name in parts.flatMap(\.people) where !people.contains(name) { people.append(name) }
        let place = parts.first { !$0.place.isEmpty }?.place ?? ""
        let subtitle = [time(start), "\(max(0, end - start) / 60000)min", place].filter { !$0.isEmpty }.joined(separator: " · ")
        return ConversationEntity(id: first.id, title: title, gist: gists.joined(separator: " "), day: first.day, place: place,
                                  people: people, startMs: start, endMs: end, importUID: first.importUID, subtitle: subtitle)
    }

    func people() throws -> [PersonEntity] {
        try database.queue.read { db in
            // Keep owner-named people independently. Model-derived support and the last-mentioned
            // date must come from the same conversations the day page counts.
            try Row.fetchAll(db, sql: """
                WITH counted_person AS (
                    SELECT cp.person_id,c.end_time FROM conversation_person cp
                    JOIN conversation c ON c.id=cp.conversation_id WHERE \(DayLine.countedConversation)
                    UNION ALL
                    SELECT i.person_id,c.end_time FROM item i JOIN conversation c ON c.id=i.conversation_id
                    WHERE \(DayLine.countedConversation) AND i.owner_state!='dropped' AND i.dup_of IS NULL
                )
                SELECT p.id,p.name,p.kind,MAX(s.end_time) AS last_mentioned FROM person p
                LEFT JOIN counted_person s ON s.person_id=p.id GROUP BY p.id
                HAVING p.owner_named=1 OR COUNT(s.person_id)>0 ORDER BY p.name COLLATE NOCASE,p.id
                """).map { row in
                    let last: Int64? = row["last_mentioned"]
                    let kind = PersonKind(rawValue: row["kind"] as String) ?? .person
                    return PersonEntity(id: String(row["id"] as Int64), name: row["name"], lastMentioned: last.map { "last mentioned " + Self.weekday($0) } ?? "", kind: kind)
                }
        }
    }

    func topics() throws -> [TopicEntity] {
        try database.queue.read { db in
            // Thread has no standing/summary field; do not manufacture that line.
            try Row.fetchAll(db, sql: """
                WITH counted_topic AS (
                    SELECT ct.thread_id FROM conversation_thread ct
                    JOIN conversation c ON c.id=ct.conversation_id WHERE \(DayLine.countedConversation)
                    UNION ALL
                    SELECT i.thread_id FROM item i JOIN conversation c ON c.id=i.conversation_id
                    WHERE \(DayLine.countedConversation) AND i.owner_state!='dropped' AND i.dup_of IS NULL
                )
                SELECT t.id,t.title FROM thread t LEFT JOIN counted_topic s ON s.thread_id=t.id
                GROUP BY t.id HAVING t.owner_named=1 OR COUNT(s.thread_id)>0
                ORDER BY t.title COLLATE NOCASE,t.id
                """).map { TopicEntity(id: String($0["id"] as Int64), title: $0["title"], standing: "") }
        }
    }

    func days() throws -> [DayEntity] {
        try database.queue.read { db in
            let starts = try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation c WHERE \(DayLine.countedConversation) ORDER BY start_time DESC")
            let keys = Set(starts.map { DayLine.dayKey(for: Date(timeIntervalSince1970: Double($0)/1000), timeZone: .current) })
            return try keys.sorted(by: >).map { day in
                let counts = try DayLine.counts(db, day: day)
                let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='day' AND scope_key=?", arguments: [day])
                let paragraph: String
                if let body, case .day(let text, _, _)? = RollupValidator.decode(body, kind: "day") { paragraph = text }
                else { paragraph = "" }
                // SIRI-DAY1: the calendar date, not "Today" or "Yesterday". Spotlight keeps this line after midnight,
                // when a stored "Yesterday" would point Siri at the wrong day.
                let date = SiriRecapContent.calendarDate(day)
                let countLine = "\(counts.conversations) \(counts.conversations == 1 ? "conversation" : "conversations") · \(counts.minutes)min"
                return DayEntity(id: day, line: (date.isEmpty ? day : date) + " · " + countLine, paragraph: paragraph)
            }
        }
    }

    func followUps() throws -> [FollowUpEntity] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT i.uid,i.text,i.due_date,p.name,c.day FROM item i
                JOIN conversation c ON c.id=i.conversation_id LEFT JOIN person p ON p.id=i.person_id
                WHERE i.kind='promise' AND i.owner_state!='dropped' AND i.dup_of IS NULL
                AND \(DayLine.countedConversation)
                ORDER BY c.start_time DESC,i.id DESC
                """).map { FollowUpEntity(id: $0["uid"], words: $0["text"], person: $0["name"] ?? "", day: $0["day"], saidDate: $0["due_date"]) }
        }
    }

    func moments(identifiers: [String]? = nil, matching: String? = nil) throws -> [MomentEntity] {
        try database.queue.read { db in
            var result: [MomentEntity] = []
            // Identifiers are milliseconds, never SQLite chunk ids. No Moment enters Spotlight.
            let spans = identifiers?.compactMap { value -> (Int64, Int64)? in
                let parts = value.split(separator: "-")
                guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]), end >= start else { return nil }
                return (start, end)
            }
            let sql = """
                SELECT t.text,CAST(round(t.start_time*1000) AS INTEGER) AS start_ms,
                  CAST(round(t.end_time*1000) AS INTEGER) AS end_ms,su.body
                FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                LEFT JOIN outside_import o ON o.id=s.import_id
                LEFT JOIN conversation c ON \(DayLine.countedConversation)
                  AND (c.import_id=s.import_id OR (c.import_id IS NULL AND s.import_id IS NULL))
                  AND CAST(round(t.start_time*1000) AS INTEGER)>=c.start_time
                  AND CAST(round(t.start_time*1000) AS INTEGER)<=c.end_time
                LEFT JOIN summary su ON su.scope='conversation' AND su.scope_key=CAST(c.id AS TEXT)
                WHERE (s.import_id IS NULL OR o.state='ready')
                """
            var seen = Set<String>()
            func append(_ row: Row) {
                let id = "\(row["start_ms"] as Int64)-\(row["end_ms"] as Int64)"
                let title = Self.object(row["body"])["title"] as? String ?? "Conversation"
                let text: String = row["text"]
                if let matching, !(text + " " + title).localizedStandardContains(matching) { return }
                guard seen.insert(id).inserted else { return }
                result.append(MomentEntity(id: id, text: text, conversationTitle: title))
            }
            if let spans {
                for (start, end) in spans {
                    let cursor = try Row.fetchCursor(db, sql: sql + " AND CAST(round(t.start_time*1000) AS INTEGER)=? AND CAST(round(t.end_time*1000) AS INTEGER)=? ORDER BY t.id", arguments: [start, end])
                    while let row = try cursor.next() { append(row) }
                }
            } else {
                // Suggestions are bounded; text lookup scans until it finds 50 matches, so an
                // older line is still discoverable without loading the transcript into memory.
                let cursor = try Row.fetchCursor(db, sql: sql + " ORDER BY t.start_time DESC,t.id DESC")
                while result.count < 50, let row = try cursor.next() { append(row) }
            }
            return result
        }
    }

    func findConversations(_ query: String) throws -> [ConversationEntity] {
        let ids = try KeywordSearch(database: database).ownerSearch(query).groups.compactMap(\.conversationID)
        return try conversations(identifiers: ids.map(String.init))
    }

    static func object(_ text: String?) -> [String: Any] {
        guard let text, let data = text.data(using: .utf8) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
    private static func weekday(_ ms: Int64) -> String {
        let formatter = DateFormatter(); formatter.setLocalizedDateFormatFromTemplate("EEE")
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms)/1000))
    }
    static func time(_ ms: Int64) -> String {
        let formatter = DateFormatter(); formatter.setLocalizedDateFormatFromTemplate("EEEhm")
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms)/1000))
    }
}

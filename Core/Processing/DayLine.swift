import Foundation
import GRDB

/// The day line at the top of Home (R47, flow 8): "Today · 5 conversations · 59min · 4 places".
/// Pure SQL counts and wording over processing's conversation rows, never from anything a model
/// wrote. Counts non-merged conversations (ambient ones only when imported) whose
/// start falls on the day in the phone's current zone (R146). P18's evening notification uses `Counts.text`, `counts` and `dayKey`.
enum DayLine {
    struct Counts: Equatable {
        let conversations: Int
        /// The sum of each conversation's whole minutes, as its card shows them.
        let minutes: Int
        /// Distinct named places; an unnamed or blank place is not counted.
        let places: Int

        /// "5 conversations · 59 min · 4 places"; the places part is left out at zero.
        var text: String {
            var parts = [conversations == 1 ? "1 conversation" : "\(conversations) conversations", DayLine.length(minutes: minutes)]
            if places > 0 { parts.append(places == 1 ? "1 place" : "\(places) places") }
            return parts.joined(separator: " · ")
        }
    }

    /// The shared eligibility predicate over `conversation c`. Displayed days group by local start;
    /// stored rollups retain their original day keys (R146). The line, the page's
    /// header and the page's play buttons all use it, so a change to the set is made here once.
    static let countedConversation = "c.state != 'merged' AND (c.ambient = 0 OR c.import_id IS NOT NULL)"

    /// The ids of a day's counted conversations, in time order.
    static func conversationIDs(_ db: Database, day: String, timeZone: TimeZone = .current) throws -> [Int64] {
        guard let bounds = dayBounds(day, timeZone: timeZone) else { return [] }
        return try Int64.fetchAll(db, sql: "SELECT c.id FROM conversation c WHERE \(countedConversation) AND c.start_time >= ? AND c.start_time < ? ORDER BY c.start_time, c.end_time, c.id",
                           arguments: [bounds.lowerBound, bounds.upperBound])
    }

    /// One read over the day's rows. The place name comes back with each row and is normalized in
    /// Swift (SQLite's `trim` strips only spaces and its `lower` is ASCII-only), so two places
    /// the owner named "Home" and " home " count once.
    static func counts(_ db: Database, day: String, timeZone: TimeZone = .current) throws -> Counts {
        guard let bounds = dayBounds(day, timeZone: timeZone) else { return Counts(conversations: 0, minutes: 0, places: 0) }
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.id, c.start_time, c.end_time, \(PlaceStore.displayNameSQL) AS place,
              (c.import_id IS NULL AND c.ambient = 0 AND c.state = 'open') AS ongoing
            FROM conversation c LEFT JOIN place p ON p.id = c.place_id
            WHERE \(countedConversation) AND c.start_time >= ? AND c.start_time < ?
            ORDER BY c.start_time, c.id
            """, arguments: [bounds.lowerBound, bounds.upperBound])
        var minutes = 0
        var names = Set<String>()
        for row in rows {
            let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            minutes += Self.minutes(startMilliseconds: start, endMilliseconds: end)
            if let name = row["place"] as String? {
                let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalized.isEmpty { names.insert(normalized) }
            }
        }
        // LOC5: a place the owner stopped at counts even when no conversation happened there, so the line
        // agrees with the day's Places section.
        for name in try String.fetchAll(db, sql: """
            SELECT \(PlaceStore.displayNameSQL) FROM place_visit v JOIN place p ON p.id = v.place_id
            WHERE \(PlaceStore.inferredArrivalSQL) < ? AND COALESCE(v.departure, ?) >= ? AND \(PlaceStore.displayNameSQL) IS NOT NULL
            """, arguments: [bounds.upperBound, bounds.upperBound, bounds.lowerBound]) {
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty { names.insert(normalized) }
        }
        let conversations = try groups(db, rows).count
        return Counts(conversations: conversations, minutes: minutes, places: names.count)
    }

    /// The day's counted conversations as Today shows them, in time order: each group is one card. An ongoing
    /// talk the builder still holds as several open rows of one settle chain is one group (SIRI-DAY1).
    static func conversationGroups(_ db: Database, day: String, timeZone: TimeZone = .current) throws -> [[Int64]] {
        guard let bounds = dayBounds(day, timeZone: timeZone) else { return [] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.id, c.start_time, c.end_time, (c.import_id IS NULL AND c.ambient = 0 AND c.state = 'open') AS ongoing
            FROM conversation c WHERE \(countedConversation) AND c.start_time >= ? AND c.start_time < ?
            ORDER BY c.start_time, c.id
            """, arguments: [bounds.lowerBound, bounds.upperBound])
        return try groups(db, rows)
    }

    /// TDY1: an ongoing talk the builder still holds as several open rows of one settle chain is one card on
    /// Today (`ConversationGrouping.foldOngoing`), so it is one group here too. `rows` need id, start_time,
    /// end_time and ongoing, ordered by start_time then id.
    private static func groups(_ db: Database, _ rows: [Row]) throws -> [[Int64]] {
        var chainOf: [Int64: Int64] = [:]
        var ownerSplits: [Int64] = []
        if rows.contains(where: { $0["ongoing"] as Bool }) {
            for chain in try ConversationRules.openChains(db) { for id in chain.ids { chainOf[id] = chain.ids[0] } }
            ownerSplits = try ConversationRules.ownerSplits(db)
        }
        var result: [[Int64]] = []
        var previousChain: Int64? = nil, previousEnd = Int64.min
        for row in rows {
            let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            let chain = (row["ongoing"] as Bool) ? chainOf[id] : nil
            // A part continues the card only straight after another visible part of the same chain, under
            // the hard gap and with no owner Separate between, exactly as `foldOngoing` decides.
            let continues = chain != nil && chain == previousChain && start - previousEnd < ConversationRules.hardGap
                && !ConversationRules.ownerSplit(ownerSplits, after: previousEnd, atOrBefore: start)
            if continues, !result.isEmpty { result[result.count - 1].append(id) } else { result.append([id]) }
            previousChain = chain; previousEnd = continues ? max(previousEnd, end) : end
        }
        return result
    }

    static func counts(store: ProcessingStore, day: String, timeZone: TimeZone = .current) throws -> Counts {
        try store.database.queue.read { try counts($0, day: day, timeZone: timeZone) }
    }

    /// Local midnight boundaries, including 23/25 hour days after a clock change.
    static func dayBounds(_ day: String, timeZone zone: TimeZone = .current) -> Range<Int64>? {
        guard let start = RollupScopes.date(day, timeZone: zone) else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return Int64((start.timeIntervalSince1970 * 1000).rounded())..<Int64((end.timeIntervalSince1970 * 1000).rounded())
    }

    /// The local date of a time in `timeZone`, the way a conversation's `day` is computed (R50).
    static func dayKey(for date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    /// The key of the day `days` before the local date of `date`.
    static func dayKey(daysBefore days: Int, of date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return dayKey(for: calendar.date(byAdding: .day, value: -days, to: date) ?? date, timeZone: timeZone)
    }

    /// One conversation's counted minutes: its whole minutes from start to end, as its row shows them. The day's total
    /// is the sum of these, so a row, a folded ongoing card (the sum of its parts) and the day agree (B1).
    static func minutes(startMilliseconds start: Int64, endMilliseconds end: Int64) -> Int {
        Int(max(0, end - start) / 60_000)
    }

    /// A non-breaking space keeps a duration number and its unit on the same line (B8).
    static let unitSpace = "\u{00A0}"

    /// The one duration format used by Home and the day page: "59 min", "1 h", "1 h 5 min", with non-breaking spaces.
    static func length(minutes: Int) -> String {
        let minutes = max(0, minutes)
        let space = unitSpace
        guard minutes >= 60 else { return "\(minutes)\(space)min" }
        let remainder = minutes % 60
        return remainder == 0 ? "\(minutes / 60)\(space)h" : "\(minutes / 60)\(space)h\(space)\(remainder)\(space)min"
    }
    /// The same format for a length in seconds, in whole minutes: the recap's meta line and every other length in words
    /// (B6: use "2 h 5 min", not "125min").
    static func length(duration: TimeInterval) -> String {
        length(minutes: Int(max(0, duration) / 60))
    }

    /// "Today · " plus the counts; nil when there is no conversation to count (the line stays hidden).
    static func line(_ counts: Counts?) -> String? {
        guard let counts, counts.conversations > 0 else { return nil }
        return "Today · " + counts.text
    }
}

import Foundation
import GRDB

/// Home refinement D5: how many items a day-page section shows before its "Show all". A heavy day keeps the same shape;
/// only the counts change. Expanding is in place.
enum DaySectionCap {
    static let remember = 3
    static let narrative = 4
    static let places = 3
    static let related = 2
    /// The hour blocks of one "So far" talk.
    static let soFarBlocks = 4

    /// How many of `count` items are on screen: every one once expanded, else at most `cap`.
    static func shown(_ count: Int, cap: Int, expanded: Bool) -> Int {
        let count = max(0, count)
        return expanded ? count : min(count, max(0, cap))
    }
    /// How many are behind the "Show all"; zero means the section draws no such control.
    static func hidden(_ count: Int, cap: Int, expanded: Bool) -> Int {
        max(0, count) - shown(count, cap: cap, expanded: expanded)
    }
}

/// The day page's one stat line (home refinement B1, 1.8, 2.1, 2.2): the only place the day's totals appear, with the
/// wake and sleep times from Health. Counts come from `DayLine.counts`, the same SQL the evening notification uses.
struct DayStatLine: Equatable {
    enum Kind: String, Equatable { case conversations, time, places, up, asleep }
    struct Item: Equatable, Identifiable {
        let kind: Kind
        let text: String
        /// What VoiceOver reads for it.
        let spoken: String
        var id: String { kind.rawValue }
        var symbol: String {
            switch kind {
            case .conversations: return "bubble.left"
            case .time: return "clock"
            case .places: return "mappin"
            case .up: return "sunrise"
            case .asleep: return "moon"
            }
        }
    }
    let items: [Item]
    var isEmpty: Bool { items.isEmpty }
    /// The whole line as one VoiceOver element.
    var spoken: String { items.map(\.spoken).joined(separator: ", ") }

    static func conversations(_ count: Int) -> String { count == 1 ? "1 conversation" : "\(count) conversations" }
    static func places(_ count: Int) -> String { count == 1 ? "1 place" : "\(count) places" }

    /// `soFar`: a talk on this day is still going on, so its time is still growing. `day` is the page's key; a sleep time
    /// on another date then says which night. nil leaves the weekday out.
    static func make(counts: DayLine.Counts?, soFar: Bool, sleep: SleepWindow.Day?, day: String?,
                     timeZone: TimeZone = .current, locale: Locale = .current) -> DayStatLine {
        var items: [Item] = []
        if let counts, counts.conversations > 0 {
            let talks = Self.conversations(counts.conversations)
            items.append(Item(kind: .conversations, text: talks, spoken: talks))
            let length = DayLine.length(minutes: counts.minutes)
            let spoken = spokenLength(minutes: counts.minutes, locale: locale) + " recorded" + (soFar ? " so far" : "")
            items.append(Item(kind: .time, text: soFar ? length + " so far" : length, spoken: spoken))
        }
        if let counts, counts.places > 0 {
            let stops = Self.places(counts.places)
            items.append(Item(kind: .places, text: stops, spoken: stops))
        }
        let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        if let wake = sleep?.wake {
            let time = wake.formatted(style)
            items.append(Item(kind: .up, text: "Up \(time)", spoken: "Woke up at \(time)"))
        }
        if let slept = sleep?.sleep {
            let time = slept.formatted(style)
            // If sleep falls on another day, name the weekday so it is not mistaken for the previous night (audit 2.2).
            var spoken = "Fell asleep at \(time)"
            if let day, DayLine.dayKey(for: slept, timeZone: timeZone) != day {
                spoken += " " + slept.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone).weekday(.wide))
            }
            items.append(Item(kind: .asleep, text: "Asleep \(time)", spoken: spoken))
        }
        return DayStatLine(items: items)
    }

    /// "7 hours, 14 minutes": a duration VoiceOver reads in words.
    static func spokenLength(minutes: Int, locale: Locale) -> String {
        let minutes = max(0, minutes)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = minutes >= 60 ? [.hour, .minute] : [.minute]
        formatter.unitsStyle = .full
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        formatter.calendar = calendar
        return formatter.string(from: TimeInterval(minutes * 60)) ?? DayLine.length(minutes: minutes)
    }
}

/// The no-AI "So far" timeline shows what the phone already knows about talks still going on. It reads only on-device
/// data, makes no model call and writes nothing. The page shows it only while the day has no summary.
struct DaySoFar: Equatable {
    struct Talk: Equatable, Identifiable {
        /// The card's list key.
        let id: String
        let start: Int64
        let end: Int64
        /// The minutes the day's total counts for it: each part, as `DayLine.counts` sums rows.
        let minutes: Int
        let place: String?
        let blocks: [Block]
    }
    /// One clock hour of a talk; the first and last are partial.
    struct Block: Equatable, Identifiable {
        let start: Int64
        let end: Int64
        /// Seconds of transcribed speech in the hour: how much talk there was.
        let talkSeconds: Int
        /// Places other than the talk's own.
        let places: [String]
        /// People heard, by existing voice matches. Never the owner.
        let people: [String]
        /// Calendar events linked to the talk's rows during the hour.
        let events: [String]
        var id: Int64 { start }
    }
    /// What the database already holds about a talk's rows: place, linked calendar event, and who was heard when.
    struct Facts: Equatable, Sendable {
        struct Row: Equatable, Sendable {
            let id: Int64
            let start: Int64
            let end: Int64
            let place: String?
            let event: String?
            /// The linked calendar event's own bounds, when known. A row can run past its event, so the event is shown
            /// only in the hours it overlaps; without bounds it is shown once, in the first hour the row is in.
            var eventStart: Int64? = nil
            var eventEnd: Int64? = nil
        }
        struct Voice: Equatable, Sendable {
            let start: Int64
            let name: String
        }
        var rows: [Row] = []
        var voices: [Voice] = []
        static let empty = Facts()
    }

    let talks: [Talk]
    var isEmpty: Bool { talks.isEmpty }

    /// The longest timeline built for one talk; a talk this long is far past the soft maximum.
    static let maximumBlocks = 48

    static func make(_ conversations: [RecapConversation], facts: Facts = .empty, timeZone: TimeZone = .current) -> DaySoFar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let live = conversations.filter(\.isOngoing).sorted { ($0.startMilliseconds, $0.id) < ($1.startMilliseconds, $1.id) }
        return DaySoFar(talks: live.map { talk($0, facts: facts, calendar: calendar) })
    }

    private static func talk(_ card: RecapConversation, facts: Facts, calendar: Calendar) -> Talk {
        let ids = Set(card.rowIDs)
        let rows = facts.rows.filter { ids.contains($0.id) }
        let parts = card.ongoingParts.isEmpty ? [(card.startMilliseconds, card.endMilliseconds)] : card.ongoingParts.map { ($0.start, $0.end) }
        let minutes = parts.reduce(0) { $0 + DayLine.minutes(startMilliseconds: $1.0, endMilliseconds: $1.1) }
        let place = trimmed(card.placeName) ?? rows.lazy.compactMap { trimmed($0.place) }.first
        let speech = card.lines.map { (start: Int64(($0.start * 1000).rounded()), end: Int64(($0.end * 1000).rounded())) }
        var blocks: [Block] = []
        var cursor = card.startMilliseconds
        var placedWithoutBounds = Set<Int64>()
        let end = card.endMilliseconds
        while cursor < end, blocks.count < maximumBlocks {
            let date = Date(timeIntervalSince1970: Double(cursor) / 1000)
            let hourEnd = calendar.dateInterval(of: .hour, for: date).map { Int64(($0.end.timeIntervalSince1970 * 1000).rounded()) } ?? cursor + 3_600_000
            let blockEnd = min(end, max(hourEnd, cursor + 60_000))
            let from = cursor
            let spoken = speech.reduce(Int64(0)) { $0 + max(0, min($1.end, blockEnd) - max($1.start, from)) }
            let during = rows.filter { $0.start < blockEnd && $0.end > from }
            let places = distinct(during.compactMap { trimmed($0.place) }.filter { !same($0, place) })
            let events = distinct(during.compactMap { row -> String? in
                guard let title = trimmed(row.event) else { return nil }
                if let eventStart = row.eventStart, let eventEnd = row.eventEnd {
                    return eventStart < blockEnd && eventEnd > from ? title : nil
                }
                return placedWithoutBounds.insert(row.id).inserted ? title : nil
            })
            let people = distinct(facts.voices.filter { $0.start >= from && $0.start < blockEnd }.compactMap { trimmed($0.name) })
            blocks.append(Block(start: from, end: blockEnd, talkSeconds: Int(spoken / 1000), places: places, people: people, events: events))
            cursor = blockEnd
        }
        return Talk(id: card.listKey, start: card.startMilliseconds, end: end, minutes: minutes, place: place, blocks: blocks)
    }

    /// The block's quiet line: how much talk, who was heard, linked events and any other place, in that order.
    static func detail(_ block: Block) -> String {
        var parts = [talk(seconds: block.talkSeconds)]
        if !block.people.isEmpty { parts.append("Heard " + list(block.people)) }
        parts += block.events
        if !block.places.isEmpty { parts.append("At " + list(block.places)) }
        return parts.joined(separator: " · ")
    }
    static func talk(seconds: Int) -> String {
        if seconds <= 0 { return "No speech" }
        if seconds < 60 { return "Under a minute of talk" }
        return DayLine.length(minutes: seconds / 60) + " of talk"
    }
    /// "Dana and Kai", "Dana, Kai and 2 others".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return names[0] + " and " + names[1]
        case 3: return names[0] + ", " + names[1] + " and " + names[2]
        default: return names[0] + ", " + names[1] + " and \(names.count - 2) others"
        }
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
    private static func same(_ a: String, _ b: String?) -> Bool {
        guard let b else { return false }
        return a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
    private static func distinct(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }
}

extension DaySoFar.Facts {
    /// One read over the talks' rows: their place and linked event, and when each named person (never the owner) was
    /// heard, at most once per person per quarter hour. Read only; nothing is computed or stored.
    static func read(_ db: Database, rowIDs: [Int64]) throws -> DaySoFar.Facts {
        guard !rowIDs.isEmpty else { return .empty }
        let marks = rowIDs.map { _ in "?" }.joined(separator: ",")
        // `Row` in here is the fact's own type, so the database row is spelled out.
        let rows = try GRDB.Row.fetchAll(db, sql: """
            SELECT c.id, c.start_time, c.end_time, \(PlaceStore.displayNameSQL) AS place, e.title AS event, e.start_time AS event_start, e.end_time AS event_end
            FROM conversation c LEFT JOIN place p ON p.id = c.place_id
            LEFT JOIN calendar_event e ON e.id = c.calendar_event_id AND e.unlinked = 0
            WHERE c.id IN (\(marks)) AND c.state != 'merged' ORDER BY c.start_time, c.id
            """, arguments: StatementArguments(rowIDs))
        let voices = try GRDB.Row.fetchAll(db, sql: """
            SELECT MIN(st.start_time) AS heard, p.name AS name FROM conversation c
            JOIN speaker_turn st ON st.start_time >= c.start_time AND st.start_time < c.end_time
            JOIN segment seg ON seg.id = st.segment_id AND seg.import_id IS NULL
            JOIN person p ON p.id = st.person_id
            WHERE c.id IN (\(marks)) AND st.suppressed_profile_id IS NULL AND p.is_self = 0 AND trim(p.name) != ''
            GROUP BY p.id, st.start_time / 900000 ORDER BY heard
            """, arguments: StatementArguments(rowIDs))
        return DaySoFar.Facts(
            rows: rows.map { Row(id: $0["id"], start: $0["start_time"], end: $0["end_time"], place: $0["place"], event: $0["event"],
                         eventStart: $0["event_start"], eventEnd: $0["event_end"]) },
            voices: voices.map { Voice(start: $0["heard"], name: $0["name"]) })
    }
}

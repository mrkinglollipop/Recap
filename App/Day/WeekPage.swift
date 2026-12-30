import Foundation
import GRDB

/// Week look-back: a finished week shows the "prior week in review" the app already writes each Monday
/// (`RollupScheduler`, kind week), then each recording day with its top key details. The week still running
/// shows the days only: no "week so far" summary and no AI call of any kind here. Everything is read from storage.
struct WeekPageContent: Equatable {
    struct Theme: Equatable {
        let text: String
        /// "Mon, Thu · Dan": the days its cited items were said and the first person other than the owner.
        let detail: String
        /// The day its first cited item was said, which a tap opens; nil when no cited item still exists.
        let day: String?
    }
    struct Day: Equatable {
        let key: String
        /// "Today", "Yesterday" or the weekday name.
        let name: String
        /// "Nov 27"; "Fri, Nov 27" after Today or Yesterday.
        let date: String
        let conversations: Int
        /// The day's top Things to Remember, as Today ranks them; at most `WeekPage.detailsPerDay`.
        let details: [String]
    }
    let key: String
    /// "This Week", "Last Week" or "Week of Nov 9".
    let title: String
    /// "Nov 16 – 22", "Nov 30 – Dec 6"; with the year when it is not the current one.
    let range: String
    let conversations: Int
    let people: Int
    /// True from 00:00 on the Monday after the week: only then is a summary ever written.
    let isOver: Bool
    /// The stored week summary; nil while the week runs or before its Monday write lands.
    let summary: String?
    let themes: [Theme]
    /// Newest first; days with no counted conversation are left out.
    let days: [Day]
}

enum WeekPage {
    static let detailsPerDay = 2
    /// Themes shown before "Show all".
    static let themesShown = 3

    /// The week a day key belongs to.
    static func week(ofDay day: String, timeZone: TimeZone) -> String? { RollupScopes.week(ofDay: day, timeZone: timeZone) }

    /// The ISO week `offset` weeks from `key` (negative is earlier); nil for a malformed key.
    static func week(_ key: String, offset: Int, timeZone: TimeZone) -> String? {
        guard let monday = RollupScopes.days(ofWeek: key, timeZone: timeZone)?.first,
              let date = RollupScopes.date(monday, timeZone: timeZone) else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        guard let moved = calendar.date(byAdding: .day, value: 7 * offset, to: date) else { return nil }
        return RollupScopes.week(ofDay: DayLine.dayKey(for: moved, timeZone: timeZone), timeZone: timeZone)
    }

    /// Reads one week. Each day is the same page Today builds (`DayModel.loadPage`), so a day's details here are the
    /// ones its own page leads with. No calendar events are read: Coming up belongs to Today, not to a look-back.
    nonisolated static func load(store: ProcessingStore, week key: String, now: Date, locale: Locale,
                                 timeZone: TimeZone = .current) throws -> WeekPageContent? {
        guard let days = RollupScopes.days(ofWeek: key, timeZone: timeZone) else { return nil }
        let rollups = RollupStore(store: store)
        let counts = try rollups.weekCounts(key)
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let isOver = (RollupScopes.weekEnd(key, timeZone: timeZone) ?? .max) <= nowMs
        let stored = try rollups.week(key)
        let today = DayLine.dayKey(for: now, timeZone: timeZone)
        var rows: [WeekPageContent.Day] = []
        for day in days.reversed() where day <= today {
            let dayCounts = try DayLine.counts(store: store, day: day, timeZone: timeZone)
            guard dayCounts.conversations > 0 else { continue }
            let page = try DayModel.loadPage(store: store, day: day, now: now, locale: locale, timeZone: timeZone,
                                             events: { _, _ in [] })
            let labels = dayLabels(day, now: now, timeZone: timeZone, locale: locale)
            rows.append(.init(key: day, name: labels.name, date: labels.date, conversations: dayCounts.conversations,
                              details: page.remember.prefix(detailsPerDay).map(\.line.text)))
        }
        let themes = try stored.map { week in
            try store.database.queue.read { db in try week.themes.map { try theme($0, db: db, timeZone: timeZone, locale: locale) } }
        } ?? []
        return WeekPageContent(key: key, title: title(key, now: now, timeZone: timeZone, locale: locale),
                               range: range(days, now: now, timeZone: timeZone, locale: locale),
                               conversations: counts.conversations, people: counts.people, isOver: isOver,
                               summary: stored?.summary, themes: themes, days: rows)
    }

    /// A day row's name ("Today", "Yesterday", "Thursday") and date ("Fri, Nov 27" after Today or Yesterday, else "Nov 26").
    static func dayLabels(_ day: String, now: Date, timeZone: TimeZone, locale: Locale) -> (name: String, date: String) {
        let today = DayLine.dayKey(for: now, timeZone: timeZone)
        let yesterday = DayLine.dayKey(daysBefore: 1, of: now, timeZone: timeZone)
        let relative = day == today ? "Today" : day == yesterday ? "Yesterday" : nil
        return (relative ?? format(day, "EEEE", timeZone: timeZone, locale: locale),
                format(day, relative == nil ? "MMMd" : "EEEMMMd", timeZone: timeZone, locale: locale))
    }

    static func title(_ key: String, now: Date, timeZone: TimeZone, locale: Locale) -> String {
        let current = week(ofDay: DayLine.dayKey(for: now, timeZone: timeZone), timeZone: timeZone)
        if key == current { return "This Week" }
        if let current, key == week(current, offset: -1, timeZone: timeZone) { return "Last Week" }
        guard let monday = RollupScopes.days(ofWeek: key, timeZone: timeZone)?.first else { return "Week" }
        return "Week of " + format(monday, sameYear(monday, now, timeZone) ? "MMMd" : "yMMMd", timeZone: timeZone, locale: locale)
    }

    /// "Nov 16 – 22" within a month, "Nov 30 – Dec 6" across one, the year added when the week is not in this year.
    static func range(_ days: [String], now: Date, timeZone: TimeZone, locale: Locale) -> String {
        guard let first = days.first, let last = days.last,
              let start = RollupScopes.date(first, timeZone: timeZone), let end = RollupScopes.date(last, timeZone: timeZone) else { return "" }
        let formatter = DateIntervalFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        formatter.calendar = calendar
        formatter.dateTemplate = sameYear(last, now, timeZone) ? "MMMd" : "yMMMd"
        return formatter.string(from: start, to: end)
    }

    private static func theme(_ line: RollupStore.Line, db: Database, timeZone: TimeZone, locale: Locale) throws -> WeekPageContent.Theme {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEE")
        var weekdays: [String] = []
        var seenDays = Set<String>()
        for item in line.items {
            let date = Date(timeIntervalSince1970: Double(item.anchor.startTime) / 1000)
            let day = DayLine.dayKey(for: date, timeZone: timeZone)
            if seenDays.insert(day).inserted { weekdays.append(formatter.string(from: date)) }
        }
        let ids = line.items.map(\.itemID)
        var person: String?
        if !ids.isEmpty {
            let marks = ids.map { _ in "?" }.joined(separator: ",")
            let names = try Row.fetchAll(db, sql: """
                SELECT i.id, p.name FROM item i JOIN person p ON p.id = i.person_id
                WHERE p.is_self = 0 AND i.id IN (\(marks))
                """, arguments: StatementArguments(ids))
            let byID = Dictionary(names.map { (($0["id"] as Int64), ($0["name"] as String?) ?? "") }, uniquingKeysWith: { a, _ in a })
            person = ids.lazy.compactMap { byID[$0] }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        let firstDay = line.moment.map { DayLine.dayKey(for: Date(timeIntervalSince1970: Double($0.startTime) / 1000), timeZone: timeZone) }
        return .init(text: line.text, detail: ([weekdays.joined(separator: ", ")] + [person ?? ""]).filter { !$0.isEmpty }.joined(separator: " · "),
                     day: firstDay)
    }

    private static func sameYear(_ day: String, _ now: Date, _ timeZone: TimeZone) -> Bool {
        day.prefix(4) == DayLine.dayKey(for: now, timeZone: timeZone).prefix(4)
    }

    private static func format(_ day: String, _ template: String, timeZone: TimeZone, locale: Locale) -> String {
        guard let date = RollupScopes.date(day, timeZone: timeZone) else { return day }
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }
}

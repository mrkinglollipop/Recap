import Foundation

/// Rollup scope keys (flow 8): a day is `YYYY-MM-DD`, its week the ISO week `YYYY-Www` (Monday to Sunday).
/// One place computes which week a day belongs to and when each is due (R7: 21:00 local on the day, and
/// 00:00 local on the Monday after the week), so `ProcessingStore.bumpScopes`, the rollup input and the
/// read API never disagree. "Local" is the zone the caller passes: the store's, not the device's.
enum RollupScopes {
    struct Scopes: Equatable {
        let week: String
        let dayDue: Int64
        let weekDue: Int64
    }

    static func kind(of key: String) -> String { key.contains("-W") ? "week" : "day" }

    /// One formatter per zone: building a `DateFormatter` loads ICU data and took 3 s on the main thread when the
    /// evening reminder checked a week of days. `DateFormatter` is safe to share across threads.
    private static let formatters = NSLock()
    nonisolated(unsafe) private static var formatterByZone: [String: DateFormatter] = [:]

    private static func formatter(for timeZone: TimeZone) -> DateFormatter {
        formatters.lock()
        defer { formatters.unlock() }
        let key = timeZone.identifier
        if let cached = formatterByZone[key], cached.timeZone == timeZone { return cached }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        formatterByZone[key] = formatter
        return formatter
    }

    /// A strict `YYYY-MM-DD` at local midnight in `timeZone`; nil for anything else.
    static func date(_ day: String, timeZone: TimeZone) -> Date? {
        let formatter = formatter(for: timeZone)
        guard let date = formatter.date(from: day), formatter.string(from: date) == day else { return nil }
        return date
    }

    /// The day's ISO week and both due times, in milliseconds.
    static func scopes(day: String, timeZone: TimeZone) -> Scopes? {
        guard let date = date(day, timeZone: timeZone) else { return nil }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = timeZone
        let week = String(format: "%04d-W%02d", iso.component(.yearForWeekOfYear, from: date), iso.component(.weekOfYear, from: date))
        guard let dayDue = local.date(bySettingHour: 21, minute: 0, second: 0, of: date),
              let weekStart = iso.dateInterval(of: .weekOfYear, for: date)?.start,
              let weekDue = iso.date(byAdding: .day, value: 7, to: weekStart) else { return nil }
        return Scopes(week: week, dayDue: Int64((dayDue.timeIntervalSince1970 * 1000).rounded()),
                      weekDue: Int64((weekDue.timeIntervalSince1970 * 1000).rounded()))
    }

    static func week(ofDay day: String, timeZone: TimeZone) -> String? { scopes(day: day, timeZone: timeZone)?.week }

    /// When an ISO week key is over: 00:00 local on the Monday after its Sunday, in milliseconds.
    /// nil for a malformed key. The week summary is written only from then on (`RollupScheduler`).
    static func weekEnd(_ key: String, timeZone: TimeZone) -> Int64? {
        guard let monday = days(ofWeek: key, timeZone: timeZone)?.first else { return nil }
        return scopes(day: monday, timeZone: timeZone)?.weekDue
    }

    /// Monday to Sunday of an ISO week key, as day keys; nil for a malformed key. Each day is
    /// checked against `week(ofDay:)`, so the two directions are the same computation.
    static func days(ofWeek key: String, timeZone: TimeZone) -> [String]? {
        let parts = key.split(separator: "-")
        guard parts.count == 2, parts[0].count == 4, parts[1].count == 3, parts[1].hasPrefix("W"),
              let year = Int(parts[0]), let number = Int(parts[1].dropFirst()), (1...53).contains(number) else { return nil }
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = timeZone
        guard let monday = iso.date(from: DateComponents(weekday: 2, weekOfYear: number, yearForWeekOfYear: year)) else { return nil }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        let days = (0..<7).compactMap { offset -> String? in
            guard let date = local.date(byAdding: .day, value: offset, to: monday) else { return nil }
            let c = local.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
        guard days.count == 7, days.allSatisfy({ week(ofDay: $0, timeZone: timeZone) == key }) else { return nil }
        return days
    }

    /// The days a scope covers: itself for a day, Monday to Sunday for a week.
    static func days(of key: String, timeZone: TimeZone) -> [String]? {
        kind(of: key) == "week" ? days(ofWeek: key, timeZone: timeZone) : (date(key, timeZone: timeZone) == nil ? nil : [key])
    }
}

import Foundation

/// Recording days follow Home's local start dates, including imports and audio awaiting transcription.
/// Recreate against the clock on refresh: a midnight or zone change must not strand the next button.
struct DayNavigation: Equatable {
    let days: [String]
    let today: String
    let timeZone: TimeZone

    init(starts: [Date], now: Date = .now, timeZone: TimeZone = .current) {
        self.timeZone = timeZone
        let currentDay = DayLine.dayKey(for: now, timeZone: timeZone)
        today = currentDay
        days = Set(starts.map { DayLine.dayKey(for: $0, timeZone: timeZone) }).filter { $0 <= currentDay }.sorted()
    }
    /// `reminderStarts`: TRV1 hidden-reminder conversations (`DayRemember.reminderStarts`), so a day whose only content
    /// is a Things to Remember reminder stays reachable. They add days only; Home's cards and counts never see them.
    init(conversations: [RecapConversation], reminderStarts: [Date] = [], now: Date = .now, timeZone: TimeZone = .current) {
        self.init(starts: conversations.filter { !$0.isAmbient || $0.importID != nil }.map(\.start) + reminderStarts, now: now, timeZone: timeZone)
    }
    var entry: String { days.last ?? today }
    func previous(_ day: String) -> String? { days.last { $0 < day } }
    func next(_ day: String) -> String? { day < today ? days.first { $0 > day } : nil }
    func spokenDate(_ day: String, locale: Locale = .current) -> String {
        guard let date = RollupScopes.date(day, timeZone: timeZone) else { return day }
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEE MMMM d yyyy")
        return formatter.string(from: date)
    }
}

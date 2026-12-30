import Foundation
import GRDB

/// Key details: "Coming up" on today's page. A commitment whose said date is today or tomorrow, from any
/// conversation. It is what was said, not a task: there is no open or done state, and a line simply stops showing once
/// its date has passed. Today's page only; nothing shows when no commitment named those dates.
/// CALU1: with Use Calendar on, today's remaining and tomorrow's calendar events lead each day's lines.
/// Events are read live from the phone's calendar, never stored or sent anywhere.
enum DayComingUp {
    static let title = "Coming up"
    /// At most this many lines, soonest first.
    static let limit = 5

    struct Said: Equatable {
        let text: String
        let due: String
        let direction: String
        let owner: String?
        let saidAt: Int64
        /// IMP1: the item, so the owner can Remove the line (`DayRemember`, the same list Things to Remember uses).
        var itemID: Int64 = 0
        var uid: String? = nil
    }

    /// One calendar occurrence as Coming up shows it.
    struct Event: Equatable {
        let title: String
        let start: Date
        let end: Date
        let allDay: Bool
        /// Everyone invited but the owner, for "Before you see them"; empty when the calendar lists none.
        var invitees: [BeforeYouSee.Invitee] = []
        /// The line from the owner's last talk with someone clearly in the invite list (`BeforeYouSee`); nil shows nothing.
        var lastTalk: DayPageContent.LastTalk? = nil
    }

    /// The live calendar read: events still to come (or under way) from `now` to the end of tomorrow, only with Use
    /// Calendar on and access granted. Off, it reads nothing.
    static func calendarEvents(now: Date, timeZone: TimeZone) -> [Event] {
        guard CalendarSync.shared.enabled else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let end = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) else { return [] }
        return UpcomingCalendar.source.upcoming(from: now, to: end)
    }

    /// Commitments due `today` or `tomorrow` (day keys), from counted conversations, minus removed or duplicate items
    /// and any line the owner removed from the page (`DayRemember.removed`).
    static func said(_ db: Database, today: String, tomorrow: String) throws -> [Said] {
        let removed = try DayRemember.removed(db)
        return Array(try Row.fetchAll(db, sql: """
            SELECT i.id, i.uid, i.text, i.due_date, i.direction, COALESCE(i.follow_up_owner, p.name) AS owner,
                   COALESCE((SELECT MIN(s.start_time) FROM item_source s WHERE s.item_id=i.id), c.start_time) AS said_at
            FROM item i JOIN conversation c ON c.id=i.conversation_id LEFT JOIN person p ON p.id=i.person_id
            WHERE i.kind='promise' AND i.due_date IN (?,?) AND i.owner_state!='dropped' AND i.dup_of IS NULL
              AND \(DayLine.countedConversation)
            ORDER BY i.due_date, said_at, i.id
            """, arguments: [today, tomorrow]).compactMap { row -> Said? in
            let uid: String? = row["uid"]
            if let uid, removed.contains(uid) { return nil }
            return Said(text: row["text"], due: row["due_date"], direction: row["direction"], owner: row["owner"], saidAt: row["said_at"],
                        itemID: row["id"], uid: uid)
        }.prefix(limit))
    }

    /// Each day starts with calendar events (all-day first, then by start time) followed by commitments.
    /// Events show their start time or "All day"; commitments show when or by whom they were said.
    /// An event carries no citation, so it offers no play chip and no Remove.
    static func lines(_ said: [Said], events: [Event] = [], today: String, now: Date = Date(), timeZone: TimeZone, locale: Locale) -> [DayPageContent.Remembered] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let clock = DateFormatter()
        clock.locale = locale; clock.timeZone = timeZone
        clock.setLocalizedDateFormatFromTemplate("jmm")
        func key(_ event: Event) -> (Int, Int, Date, String) {
            (event.start < tomorrowStart ? 0 : 1, event.allDay ? 0 : 1, event.start, event.title)
        }
        let sorted = distinct(events.filter { $0.end > now && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { key($0) < key($1) }, tomorrowStart: tomorrowStart)
        func eventLines(today isToday: Bool) -> [DayPageContent.Remembered] {
            sorted.filter { ($0.start < tomorrowStart) == isToday }.map { event in
                let when = isToday ? "Today" : "Tomorrow"
                let time = event.allDay ? "All day" : event.start <= now ? "Until \(clock.string(from: event.end))" : clock.string(from: event.start)
                let detail = "\(when) · \(time)"
                return DayPageContent.Remembered(line: .init(text: event.title.trimmingCharacters(in: .whitespacesAndNewlines), moment: nil, cited: nil),
                                                 detail: detail, person: detail, lastTalk: event.lastTalk)
            }
        }
        let todaySaid = saidLines(said.filter { $0.due == today }, today: today, timeZone: timeZone, locale: locale)
        let tomorrowSaid = saidLines(said.filter { $0.due != today }, today: today, timeZone: timeZone, locale: locale)
        return eventLines(today: true) + todaySaid + eventLines(today: false) + tomorrowSaid
    }

    /// Show one entry when multiple calendars list the same event on the same day. Both must be all-day or have
    /// the same start time. Titles must match after normalizing case, apostrophes and spacing, and omitting ages.
    /// Keep the longer title in the first entry's place.
    static func distinct(_ events: [Event], tomorrowStart: Date) -> [Event] {
        func name(_ title: String) -> String {
            title.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
                .replacingOccurrences(of: #"\b\d+(st|nd|rd|th)\s+"#, with: "", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var result: [Event] = []
        var index: [String: Int] = [:]
        for event in events {
            let when = event.allDay ? (event.start < tomorrowStart ? "today" : "tomorrow") : String(event.start.timeIntervalSince1970)
            let key = when + "|" + name(event.title)
            if let at = index[key] {
                if event.title.count > result[at].title.count { result[at] = event }
            } else {
                index[key] = result.count
                result.append(event)
            }
        }
        return result
    }

    private static func saidLines(_ said: [Said], today: String, timeZone: TimeZone, locale: Locale) -> [DayPageContent.Remembered] {
        said.map { item in
            let when = item.due == today ? "Today" : "Tomorrow"
            let named = item.owner.flatMap { $0.isEmpty ? nil : $0 } ?? "Someone"
            let who = item.direction == "i_owe" ? "You" : named
            let date = Date(timeIntervalSince1970: Double(item.saidAt) / 1000)
            let formatter = DateFormatter()
            formatter.locale = locale; formatter.timeZone = timeZone
            formatter.setLocalizedDateFormatFromTemplate("EEEjmm")
            let detail = "\(when) · \(who) said this \(formatter.string(from: date))"
            // IMP1: the cited item only names what Remove hides; with no moment, nothing plays or proves it.
            let cited = item.uid.map { DayPageContent.Cited(itemID: item.itemID, uid: $0, day: today, rollupRunID: 0) }
            return DayPageContent.Remembered(line: .init(text: item.text, moment: nil, cited: cited), detail: detail, person: detail)
        }
    }
}

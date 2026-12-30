import XCTest
@testable import Recap

/// Home refinement: the one date format and the one duration format the list shares with the rest of the app.
/// These check the rules (no year this year, a year otherwise, a weekday beside an older date, no breakable space in
/// a duration), not exact wording, which follows the locale.
@MainActor final class HomeListFormatTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = locale
        return calendar
    }
    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
    }

    /// B7: catches the current year added to every day older than yesterday (`.medium`), and a past year left out.
    func testDayWordingAddsTheYearOnlyOutsideTheCurrentYear() throws {
        let now = try date(2026, 11, 19)
        let older = try date(2026, 11, 16)
        let lastYear = try date(2025, 12, 30)
        let thisYear = ConversationGrouping.dayHeading(older, now: now, calendar: calendar, locale: locale)
        XCTAssertFalse(thisYear.contains("2026"), thisYear)
        XCTAssertTrue(thisYear.contains(ConversationGrouping.weekday(older, calendar: calendar, locale: locale)), "names the weekday: \(thisYear)")
        XCTAssertTrue(ConversationGrouping.dayHeading(lastYear, now: now, calendar: calendar, locale: locale).contains("2025"))
        XCTAssertEqual(ConversationGrouping.dayHeading(now, now: now, calendar: calendar), ConversationGrouping.relativeDay(now, now: now, calendar: calendar))
    }

    /// The list's day header: a relative day keeps its full date beside it; an older day is titled by its weekday,
    /// so the date beside it does not repeat the weekday. Neither carries the current year or any count.
    func testDayHeadingsPairAShortTitleWithADate() throws {
        let now = try date(2026, 11, 19, hour: 23)
        let wednesday = try date(2026, 11, 18)
        let lastYear = try date(2025, 11, 16)
        let yesterday = HomeDayHeading(day: wednesday, now: now, calendar: calendar, locale: locale)
        XCTAssertEqual(yesterday.title, ConversationGrouping.relativeDay(wednesday, now: now, calendar: calendar))
        XCTAssertTrue(yesterday.date.contains(ConversationGrouping.weekday(wednesday, calendar: calendar, locale: locale)))
        let monday = try date(2026, 11, 16)
        let older = HomeDayHeading(day: monday, now: now, calendar: calendar, locale: locale)
        XCTAssertEqual(older.title, ConversationGrouping.weekday(monday, calendar: calendar, locale: locale))
        XCTAssertFalse(older.date.contains(older.title), "the weekday is said once: \(older.date)")
        for heading in [yesterday, older] {
            XCTAssertFalse(heading.date.contains("2026"), heading.date)
            XCTAssertFalse(heading.title.contains("conversation") || heading.date.contains("conversation"))
        }
        XCTAssertTrue(HomeDayHeading(day: lastYear, now: now, calendar: calendar, locale: locale).date.contains("2025"))
    }

    /// B8: catches "7 h 14 / min": every space inside a duration is non-breaking, so it wraps only between parts.
    func testDurationsNeverContainABreakableSpace() {
        for minutes in [0, 1, 14, 59, 60, 61, 434, 600, 1_439] {
            let text = DayLine.length(minutes: minutes)
            XCTAssertFalse(text.contains(" "), "\(minutes): \(text)")
            XCTAssertTrue(text.contains(DayLine.unitSpace), "\(minutes): \(text)")
        }
        let start: Int64 = 1_794_700_800_000
        var card = RecapConversation(id: "text-1", startMilliseconds: start, endMilliseconds: start + 434 * 60_000, lines: [], conversationID: 1)
        card.isOpen = true
        XCTAssertTrue(card.ongoingMeta(mainPlace: nil).contains(DayLine.length(minutes: 434)))
        XCTAssertTrue(card.homeMeta.contains(DayLine.length(minutes: 434)))
    }

    /// The day total's per-row rule is whole minutes from start to end, never negative.
    func testCountedMinutesAreWholeAndNeverNegative() {
        XCTAssertEqual(DayLine.minutes(startMilliseconds: 0, endMilliseconds: 59_999), 0)
        XCTAssertEqual(DayLine.minutes(startMilliseconds: 0, endMilliseconds: 60_000), 1)
        XCTAssertEqual(DayLine.minutes(startMilliseconds: 120_000, endMilliseconds: 0), 0)
    }
}

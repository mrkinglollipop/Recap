import XCTest
@testable import Recap

final class DayNavigationTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    func testGapsFirstDayTodayAndNoRecordings() {
        let now = date("2026-11-14T12:00:00Z")
        let index = DayNavigation(starts: [date("2026-11-10T10:00:00Z"), date("2026-11-12T10:00:00Z"), now, now,
                                           date("2026-11-15T10:00:00Z")], now: now, timeZone: utc)
        XCTAssertEqual(index.days, ["2026-11-10", "2026-11-12", "2026-11-14"])
        XCTAssertEqual(index.previous("2026-11-14"), "2026-11-12")
        XCTAssertEqual(index.next("2026-11-10"), "2026-11-12")
        XCTAssertNil(index.previous("2026-11-10"))
        XCTAssertNil(index.next("2026-11-14"))
        XCTAssertEqual(index.next("2026-11-11"), "2026-11-12")
        XCTAssertEqual(index.entry, "2026-11-14")
        let empty = DayNavigation(starts: [], now: now, timeZone: utc)
        XCTAssertEqual(empty.entry, "2026-11-14")
        XCTAssertNil(empty.previous(empty.entry)); XCTAssertNil(empty.next(empty.entry))
        let earlier = DayNavigation(starts: [date("2026-11-10T10:00:00Z")], now: now, timeZone: utc)
        XCTAssertEqual(earlier.entry, "2026-11-10")
        XCTAssertNil(earlier.next(earlier.entry), "Skip today when it has no recording")
    }

    func testLocalDatesAndMidnightRecompute() {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let start = date("2026-11-14T07:59:59Z")
        let nextStart = date("2026-11-14T08:00:00Z")
        let before = DayNavigation(starts: [start, nextStart], now: start, timeZone: la)
        XCTAssertEqual(before.days, ["2026-11-13"])
        XCTAssertNil(before.next("2026-11-13"))
        let after = DayNavigation(starts: [start, nextStart], now: nextStart, timeZone: la)
        XCTAssertEqual(after.today, "2026-11-14")
        XCTAssertEqual(after.next("2026-11-13"), "2026-11-14")
        XCTAssertEqual(after.previous("2026-11-14"), "2026-11-13")
        let tokyo = DayNavigation(starts: [start, nextStart], now: nextStart, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        XCTAssertEqual(tokyo.days, ["2026-11-14"], "Regroup timestamps after a zone change")
    }

    func testDaylightSavingAndYearBoundary() {
        let zone = TimeZone(identifier: "America/New_York")!
        let dst = DayNavigation(starts: [date("2026-11-01T05:30:00Z"), date("2026-11-01T06:30:00Z"), date("2026-11-02T05:00:00Z")],
                                now: date("2026-11-02T12:00:00Z"), timeZone: zone)
        XCTAssertEqual(dst.days, ["2026-11-01", "2026-11-02"])
        XCTAssertEqual(dst.previous("2026-11-02"), "2026-11-01")
        let spring = DayNavigation(starts: [date("2026-03-08T06:59:59Z"), date("2026-03-09T04:00:00Z")],
                                   now: date("2026-03-09T12:00:00Z"), timeZone: zone)
        XCTAssertEqual(spring.next("2026-03-08"), "2026-03-09")
        let year = DayNavigation(starts: [date("2025-12-31T23:59:59Z"), date("2026-01-01T00:00:00Z")],
                                 now: date("2026-01-01T01:00:00Z"), timeZone: utc)
        XCTAssertEqual(year.previous("2026-01-01"), "2025-12-31")
    }

    func testHiddenAudioExcludedImportsAndUntranscribedIncluded() {
        let now = date("2026-11-14T12:00:00Z")
        func recap(_ day: String, ambient: Bool, imported: Bool = false) -> RecapConversation {
            RecapConversation(id: day, startMilliseconds: Int64(date(day + "T10:00:00Z").timeIntervalSince1970 * 1000),
                              endMilliseconds: 0, lines: [], importID: imported ? 1 : nil, isAmbient: ambient)
        }
        let index = DayNavigation(conversations: [recap("2026-11-10", ambient: true), recap("2026-11-11", ambient: true, imported: true),
                                                  recap("2026-11-12", ambient: false)], now: now, timeZone: utc)
        XCTAssertEqual(index.days, ["2026-11-11", "2026-11-12"])
        XCTAssertEqual(index.spokenDate("2026-11-12", locale: Locale(identifier: "en_US")), "Thursday, November 12, 2026")
    }
}

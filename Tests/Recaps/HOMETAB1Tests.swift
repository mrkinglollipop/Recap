import XCTest
@testable import Recap

/// HOMETAB1: one re-tap of the selected Recaps tab lands on Today, whatever was open (it used to only pop, so reaching
/// the top took a second tap).
@MainActor final class HOMETAB1Tests: XCTestCase {
    private let today = "2026-11-19"

    func testOneRetapClosesAnOpenRecapAndDayAndShowsToday() {
        for (recap, day) in [(true, false), (false, true), (true, true), (false, false)] {
            var route = HomeRoute()
            if day { route.openDay("2026-11-17") }
            if recap { route.openRecap("text-1") }
            route.returnToToday()
            XCTAssertEqual(route.detail(regular: true, todayKey: today), .day(today), "unfolded, today's page beside the list")
            XCTAssertEqual(route.shownDay(regular: true, todayKey: today), today, "and Today's header is the one marked")
            XCTAssertEqual(route.detail(regular: false, todayKey: today), .empty, "folded, the list itself")
        }
    }
}

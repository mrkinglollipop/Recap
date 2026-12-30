import XCTest
@testable import Recap

/// The recording-rule calendar checklist saved titles without ids (two writes through bindings to captured copies,
/// the second undoing the first), so a "Work" rule matched every calendar. A toggle now changes both in one value.
final class CalendarPickTests: XCTestCase {
    private let work = RuleCalendarInfo(id: "work-id", title: "Work")
    private let home = RuleCalendarInfo(id: "home-id", title: "Home")

    func testTickSavesIdAndTitleTogetherAndRuleMatchesOnlyThatCalendar() {
        let pick = CalendarPick(ids: [], titles: []).toggling(work, known: [work, home])
        XCTAssertEqual(pick, CalendarPick(ids: ["work-id"], titles: ["Work"]))
        let rule = CalendarRule(calendarIDs: pick.ids, calendarTitles: pick.titles, titleWord: "", leadMinutes: 0, tailMinutes: 0)
        XCTAssertFalse(rule.calendarIDs.isEmpty, "empty ids mean any calendar")
        XCTAssertEqual(rule.calendarIDs.count, rule.calendarTitles.count, "Ask's validator refuses a rule out of step")
    }

    func testUntickRemovesOnlyThatCalendarEvenWhenTwoShareAName() {
        let other = RuleCalendarInfo(id: "work-2", title: "Work")
        let both = CalendarPick(ids: [], titles: []).toggling(work, known: [work, other]).toggling(other, known: [work, other])
        XCTAssertEqual(both.toggling(work, known: [work, other]), CalendarPick(ids: ["work-2"], titles: ["Work"]))
    }

    func testPickSavedOutOfStepKeepsItsIdsAndRebuildsTitles() {
        let broken = CalendarPick(ids: ["work-id"], titles: ["Work", "Home", "Home"])
        XCTAssertEqual(broken.toggling(home, known: [work, home]), CalendarPick(ids: ["work-id", "home-id"], titles: ["Work", "Home"]))
        let titlesOnly = CalendarPick(ids: [], titles: ["Work"])
        XCTAssertEqual(titlesOnly.toggling(work, known: [work, home]), CalendarPick(ids: ["work-id"], titles: ["Work"]))
    }
}

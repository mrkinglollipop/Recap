import XCTest
@testable import Recap

/// Calendar routines can match several title words, invitees (With), location (Where) and kind, all optional.
/// Older rules still read and run as before.
final class CalendarRoutineMatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ title: String, attendees: [String] = [], location: String = "", video: Bool = false,
                       allDay: Bool = false, declined: Bool = false) -> RuleCalendarEvent {
        RuleCalendarEvent(id: UUID().uuidString, calendarID: "work", title: title, start: start, end: start.addingTimeInterval(3_600),
                          allDay: allDay, declined: declined, attendees: attendees, location: location, video: video,
                          others: attendees.filter { !$0.contains("@") }.count)
    }
    private func rule(_ words: String = "", with: [String] = [], place: String = "", kind: CalendarEventKind = .any) -> CalendarRule {
        CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: words, leadMinutes: 5, tailMinutes: 5, with: with, place: place, kind: kind)
    }

    func testAnyOfSeveralTitleWordsMatches() {
        let match = rule("Pottery, Drawing ,")
        XCTAssertEqual(match.titleWords, ["Pottery", "Drawing"])
        XCTAssertEqual(match.titlePhrase, "Pottery or Drawing")
        XCTAssertTrue(match.matches(event("Drawing class")))
        XCTAssertTrue(match.matches(event("studio class — POTTERY")))
        XCTAssertFalse(match.matches(event("Team sync")))
        XCTAssertTrue(rule().matches(event("Anything")))
    }

    func testWithMatchesWordStartsOrWholeEmail() {
        let invited = ["Dana Smith", "dana@example.com", "Jordan Lee"]
        XCTAssertTrue(rule(with: ["Dana"]).matches(event("Lunch", attendees: invited)))
        XCTAssertTrue(rule(with: ["dana smith"]).matches(event("Lunch", attendees: invited)))
        XCTAssertTrue(rule(with: ["DANA@example.com"]).matches(event("Lunch", attendees: invited)))
        XCTAssertFalse(rule(with: ["Dan@example.com"]).matches(event("Lunch", attendees: invited)))
        XCTAssertFalse(rule(with: ["Dan Lee"]).matches(event("Lunch", attendees: invited)))
        XCTAssertFalse(rule(with: ["Dana"]).matches(event("Lunch")))
    }

    func testWhereAndKind() {
        let zoom = event("Standup", attendees: ["Sam"], location: "https://zoom.us/j/1", video: true)
        let office = event("Review", attendees: ["Sam"], location: "Room 4B")
        let solo = event("Focus time")
        XCTAssertTrue(rule(place: "room").matches(office))
        XCTAssertFalse(rule(place: "room").matches(solo))
        XCTAssertTrue(rule(kind: .videoCall).matches(zoom))
        XCTAssertFalse(rule(kind: .videoCall).matches(office))
        XCTAssertTrue(rule(kind: .inPerson).matches(office))
        XCTAssertFalse(rule(kind: .inPerson).matches(zoom))
        XCTAssertTrue(rule(kind: .withOthers).matches(office))
        XCTAssertFalse(rule(kind: .withOthers).matches(solo))
        XCTAssertTrue(CalendarRule.hasVideoLink("Join: https://MEET.google.com/abc"))
        XCTAssertFalse(CalendarRule.hasVideoLink("Conference Room"))
    }

    func testAllDayAndDeclinedNeverMatch() {
        XCTAssertFalse(rule().matches(event("Pottery", allDay: true)))
        XCTAssertFalse(rule().matches(event("Pottery", declined: true)))
    }

    func testOldRowsDecodeAndPlainRulesEncodeAsBefore() throws {
        let old = #"{"calendarIDs":["doc"],"calendarTitles":["Pottery"],"titleWord":"meeting","leadMinutes":2,"tailMinutes":3}"#
        let decoded = try JSONDecoder().decode(CalendarRule.self, from: Data(old.utf8))
        XCTAssertEqual(decoded, CalendarRule(calendarIDs: ["doc"], calendarTitles: ["Pottery"], titleWord: "meeting", leadMinutes: 2, tailMinutes: 3))
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["calendarIDs", "calendarTitles", "titleWord", "leadMinutes", "tailMinutes"])
        let full = rule("Pottery, Drawing", with: ["Dana"], place: "Clay Studio", kind: .inPerson)
        XCTAssertEqual(try JSONDecoder().decode(CalendarRule.self, from: JSONEncoder().encode(full)), full)
        let future = #"{"calendarIDs":[],"calendarTitles":[],"titleWord":"","leadMinutes":0,"tailMinutes":0,"kind":"somethingNew"}"#
        XCTAssertEqual(try JSONDecoder().decode(CalendarRule.self, from: Data(future.utf8)).kind, .any)
    }

    func testEventConditionHoldsOnlyDuringMatchingEvent() {
        var step = RecordingRule(trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 0, end: 0)), moment: .while),
                                 actions: [.dontRecord])
        step.conditions = [.calendarEvent(rule(kind: .videoCall))]
        let call = RuleCalendarEvent(id: "c", calendarID: "work", title: "Standup", start: start, end: start.addingTimeInterval(1_800), video: true)
        let engine = RecordingRuleEngine(rules: [step], events: [call])
        XCTAssertTrue(engine.verdict(at: start.addingTimeInterval(600)).paused)
        // A condition has no lead or tail.
        XCTAssertFalse(engine.verdict(at: start.addingTimeInterval(-120)).paused)
        XCTAssertFalse(engine.verdict(at: start.addingTimeInterval(1_900)).paused)
    }
}

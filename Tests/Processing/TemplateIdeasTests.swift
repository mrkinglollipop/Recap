import XCTest
@testable import Recap

/// TIDEA: ideas come only from groups that recur and read alike; covered, dismissed, household and Home groups never show.
final class TemplateIdeasTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!; return calendar
    }()
    private let now = Date(timeIntervalSince1970: 1_795_900_000) // late Nov 2026
    private var nextID: Int64 = 1
    /// `daysAgo` whole days before `now`, at 10 AM local.
    private func sample(_ daysAgo: Int, _ title: String, event: String? = nil, place: (Int64, String)? = nil,
                        people: [Int64: String] = [:], topics: Set<Int64> = []) -> TemplateIdeas.Sample {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now))!
        let start = calendar.date(byAdding: .hour, value: 10, to: day)!
        defer { nextID += 1 }
        var sample = TemplateIdeas.Sample(id: nextID, start: Int64(start.timeIntervalSince1970 * 1000), title: title, calendarTitle: event)
        if let place { sample.place = (id: place.0, name: place.1, latitude: 40, longitude: -75) }
        sample.people = people; sample.topics = topics
        return sample
    }
    private func find(_ samples: [TemplateIdeas.Sample], rules: [RecordingRule] = [], templates: [RecapTemplate] = [],
                      dismissed: Set<String> = []) -> [TemplateIdea] {
        TemplateIdeas.find(samples, rules: rules, templates: templates, dismissed: dismissed, now: now, calendar: calendar)
    }
    private var classes: [TemplateIdeas.Sample] {
        [sample(14, "Maple Street Studio pottery class on glazing", event: "Maple Street Studio"),
         sample(7, "Weekend pottery class: centering the clay", event: "Maple Street Studio"),
         sample(0, "Pottery lesson on pulling handles", event: "Maple Street Studio")]
    }

    func testWeeklyCalendarSeriesThatReadsAlikeIsOneIdea() {
        let ideas = find(classes + [sample(3, "Picnic prep plan")])
        XCTAssertEqual(ideas.count, 1)
        XCTAssertEqual(ideas.first?.key, "calendar:maple street studio")
        XCTAssertEqual(ideas.first?.days, 3)
        XCTAssertEqual(ideas.first?.title, "“Maple Street Studio” events")
        XCTAssertNotNil(ideas.first?.weekday)
        XCTAssertEqual(ideas.first?.conversationIDs.count, 3)
    }

    func testSeriesWhoseRecordingsDifferIsNotAnIdea() {
        // A calendar event that happened to overlap unrelated talk.
        let ideas = find([sample(14, "Morning coffee banter", event: "Weekly Review"),
                          sample(7, "Trying a new recipe", event: "Weekly Review"),
                          sample(0, "Garden hose repair", event: "Weekly Review")])
        XCTAssertTrue(ideas.isEmpty)
    }

    func testTwoOccurrencesOrOneWeekAreNotEnough() {
        XCTAssertTrue(find(Array(classes.prefix(2))).isEmpty)
        let sameWeek = [sample(2, "Lesson on openings", place: (4, "Riverside Chess Club")), sample(1, "Lesson on endgames", place: (4, "Riverside Chess Club")),
                        sample(0, "Lesson on tactics", place: (4, "Riverside Chess Club"))]
        // Three days that fall in one calendar week do not prove a series.
        let weeks = Set(sameWeek.map { calendar.component(.weekOfYear, from: Date(timeIntervalSince1970: Double($0.start) / 1000)) })
        if weeks.count == 1 { XCTAssertTrue(find(sameWeek).isEmpty) }
    }

    func testHomeAndHouseholdNeverAnchorAnIdea() {
        var samples: [TemplateIdeas.Sample] = []
        for day in stride(from: 0, through: 20, by: 2) {
            samples.append(sample(day, "Dinner plans with the family", place: (1, "Home"), people: [9: "Nora"], topics: [5]))
        }
        XCTAssertTrue(find(samples).isEmpty)
    }

    func testRecurringPeopleOutsideTheHouseholdAreAnIdea() {
        var samples: [TemplateIdeas.Sample] = []
        for day in stride(from: 0, through: 20, by: 2) { samples.append(sample(day, "Errands", people: [9: "Nora"])) }
        for day in [21, 14, 7] { samples.append(sample(day, "Planning call on the spring catalog", people: [9: "Nora", 12: "Dana"], topics: [30])) }
        let ideas = find(samples)
        XCTAssertEqual(ideas.map(\.key), ["people:12"])
        XCTAssertEqual(ideas.first?.title, "With Dana")
        XCTAssertNil(ideas.first?.rule(templateUID: "x"), "People have no trigger, so no rule is offered")
    }

    func testSomeoneWhoIsOnlyAroundWhileAProjectComesUpIsNotAnIdea() {
        // Someone present while an event being planned all week also came up: the event belongs to the week, not to them.
        var samples: [TemplateIdeas.Sample] = []
        for (day, title) in [(20, "Fair booth options"), (13, "Fair volunteer list"), (6, "Fair budget")] {
            samples.append(sample(day, title, people: [25: "Theo"], topics: [28]))
        }
        for day in [19, 12, 5, 4] { samples.append(sample(day, "Fair tables and signs", topics: [28])) }
        samples.append(sample(2, "Music in the hall", people: [25: "Theo"]))
        XCTAssertTrue(find(samples).isEmpty)
    }

    func testDismissedAndCoveredIdeasStayGone() {
        XCTAssertTrue(find(classes, dismissed: ["calendar:maple street studio"]).isEmpty)
        let rule = RecordingRule(trigger: .init(thing: .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "Maple Street",
                                                                            leadMinutes: 5, tailMinutes: 5)), moment: .while),
                                 actions: [.recapTemplate("t1")])
        XCTAssertTrue(find(classes, rules: [rule]).isEmpty)
        let template = RecapTemplate(uid: "t2", name: "Class notes", outline: "Topic · Points · Context: Maple Street Studio on Sundays", role: nil)
        XCTAssertTrue(find(classes, templates: [template]).isEmpty)
    }

    func testSameConversationsByCalendarAndPlaceShowOnce() {
        let samples = classes.map { sample -> TemplateIdeas.Sample in var copy = sample; copy.place = (id: 7, name: "Maple Street Studio", latitude: 40, longitude: -75); return copy }
        XCTAssertEqual(find(samples).map(\.key), ["calendar:maple street studio"])
        // Not Interested on the calendar idea must not bring the same days back by place.
        XCTAssertTrue(find(samples, dismissed: ["calendar:maple street studio"]).isEmpty)
    }

    func testAcceptedIdeaMakesAWhileRuleWithTheTemplate() throws {
        let idea = try XCTUnwrap(find(classes).first)
        let rule = try XCTUnwrap(idea.rule(templateUID: "abc"))
        XCTAssertEqual(rule.actions, [.recapTemplate("abc")])
        guard case .calendar(let match) = rule.trigger.thing else { return XCTFail("calendar trigger") }
        XCTAssertEqual(match.titleWord, "Maple Street Studio")
        XCTAssertEqual(rule.trigger.moment, .while)
        // Once saved, the same idea is covered.
        XCTAssertTrue(find(classes, rules: [rule]).isEmpty)
    }

    func testDraftReplyIsKeptOnlyWhenItSavesAsATemplate() throws {
        let idea = try XCTUnwrap(find(classes).first)
        let good = TemplateIdeaDrafter.validated(.object([
            "name": .string("Class notes"),
            "headings": .array([.string("Topic"), .string("Main points"), .string("Practice")]),
            "context": .string("Weekly classes at Maple Street Studio; focus on the practice.")]), fallback: idea)
        XCTAssertEqual(good?.headings, ["Topic", "Main points", "Practice"])
        XCTAssertNoThrow(try RecapTemplates.validate(outline: try XCTUnwrap(good).outline))
        XCTAssertNil(TemplateIdeaDrafter.validated(.object(["name": .string("x"), "headings": .array([.string("Only one")]), "context": .string("")]), fallback: idea))
        let long = TemplateIdeaDrafter.validated(.object([
            "name": .string(String(repeating: "N", count: 80)),
            "headings": .array((1...8).map { .string("Heading \($0)") }), "context": .string("")]), fallback: idea)
        XCTAssertEqual(long?.name, "Maple Street Studio")
        XCTAssertEqual(long?.headings.count, RecapTemplates.maxHeadings)
        XCTAssertEqual(long?.context, idea.suggestedContext)
    }
}

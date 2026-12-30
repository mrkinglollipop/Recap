import XCTest
import GRDB
@testable import Recap

/// Small additions F: a place's Recap Template row writes the same Place rule Recording Rules shows, and a
/// conversation that starts there is written with that template.
final class PlaceTemplateRuleTests: XCTestCase {
    private let clinic = (latitude: 47.6205, longitude: -122.3493)

    private func apply(_ change: PlaceTemplateRule.Change, to rules: [RecordingRule]) -> [RecordingRule] {
        switch change {
        case .save(let rule):
            var next = rules
            if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule } else { next.append(rule) }
            return next
        case .delete(let id): return rules.filter { $0.id != id }
        case .nothing: return rules
        }
    }
    private func choose(_ uid: String, _ rules: [RecordingRule]) -> [RecordingRule] {
        apply(PlaceTemplateRule.choose(uid, in: rules, name: "Fernhill Clinic", latitude: clinic.latitude, longitude: clinic.longitude), to: rules)
    }
    private func state(_ rules: [RecordingRule]) -> PlaceTemplateRule.State {
        PlaceTemplateRule.state(rules, latitude: clinic.latitude, longitude: clinic.longitude)
    }

    func testChoosingWritesOnePlaceRuleAndDefaultRemovesIt() throws {
        var rules: [RecordingRule] = []
        XCTAssertEqual(state(rules), .noRule)
        XCTAssertEqual(PlaceTemplateRule.choose("", in: rules, name: "Fernhill Clinic", latitude: clinic.latitude, longitude: clinic.longitude), .nothing,
                       "the default with no rule stores nothing")
        rules = choose("site-visit", rules)
        let rule = try XCTUnwrap(rules.first)
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rule.trigger.moment, .while)
        XCTAssertEqual(rule.place?.name, "Fernhill Clinic")
        XCTAssertEqual(rule.actions, [.recapTemplate("site-visit")], "the same rule Recording Rules makes: At the place · Recap Template")
        XCTAssertEqual(state(rules), .one(rule: rule.id, template: "site-visit"))
        rules = choose("team-meeting", rules)
        XCTAssertEqual(rules.map(\.id), [rule.id], "changing the template edits that rule, never adds one")
        XCTAssertEqual(rules.first?.actions, [.recapTemplate("team-meeting")])
        rules = choose("", rules)
        XCTAssertTrue(rules.isEmpty, "Use Conversation Default removes a rule that only set the template")
    }

    func testRulesMadeInRecordingRulesAreReadAndKeepTheirOtherActions() throws {
        // A rule made in Recording Rules, centred 60 m away with its own radius and another action.
        let nearby = PlaceRule(name: "Clinic", latitude: clinic.latitude + 0.00054, longitude: clinic.longitude, radius: 150)
        let rule = RecordingRule(trigger: .init(thing: .place(nearby), moment: .while), actions: [.keepPrivate(.noCloudAI), .recapTemplate("site-visit")])
        let far = RecordingRule(trigger: .init(thing: .place(PlaceRule(name: "Office", latitude: clinic.latitude + 0.05, longitude: clinic.longitude, radius: 200)), moment: .while),
                                actions: [.recapTemplate("team-meeting")])
        var rules = [rule, far]
        XCTAssertEqual(state(rules), .one(rule: rule.id, template: "site-visit"), "a rule elsewhere does not cover this place")
        rules = choose("", rules)
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.first?.actions, [.keepPrivate(.noCloudAI)], "the default takes only the template off a rule that does more")
        XCTAssertEqual(state(rules), .noRule)
    }

    func testSeveralRulesAreLeftToRecordingRules() {
        let place = PlaceRule(name: "Clinic", latitude: clinic.latitude, longitude: clinic.longitude, radius: 200)
        let rules = [RecordingRule(trigger: .init(thing: .place(place), moment: .while), actions: [.recapTemplate("a")]),
                     RecordingRule(trigger: .init(thing: .place(place), moment: .starts), actions: [.recapTemplate("b")])]
        XCTAssertEqual(state(rules), .several(2))
        XCTAssertEqual(PlaceTemplateRule.choose("c", in: rules, name: "Clinic", latitude: clinic.latitude, longitude: clinic.longitude), .nothing)
    }

    func testDisabledRuleIsShownAsOffAndChangedOnlyInRecordingRules() {
        let place = PlaceRule(name: "Clinic", latitude: clinic.latitude, longitude: clinic.longitude, radius: 200)
        let rule = RecordingRule(enabled: false, trigger: .init(thing: .place(place), moment: .while),
                                 actions: [.recapTemplate("site-visit")])
        XCTAssertEqual(state([rule]), .disabled(rule: rule.id, template: "site-visit"))
        XCTAssertEqual(PlaceTemplateRule.choose("team-meeting", in: [rule], name: "Clinic",
                                                latitude: clinic.latitude, longitude: clinic.longitude), .nothing,
                       "the place picker must not make an off rule look effective")
    }

    /// The rule the row writes is a processing rule like any other: while the place signal is on, a conversation
    /// that starts there freezes the chosen template's outline (RUL-E1 interval, TPL-B trigger).
    func testConversationStartingAtThePlaceIsWrittenWithItsTemplate() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database)
        let visit = try store.create(name: "Site Visit", outline: "Findings · Next steps")
        let rules = choose(visit.uid, [])
        let rule = try XCTUnwrap(rules.first)
        let intervals = RuleProcessingIntervals(database: f.database)
        var previous: [String: Bool] = [:]
        try intervals.evaluate(engine: .init(rules: rules, signals: [.place(rule.id): true]), at: UInt64(t0), previous: &previous)
        let here = try f.conversation([("Checked the east wall", t0 + 1_000, t0 + 2_000)])
        let row = try XCTUnwrap(f.rows("SELECT template_name,template_outline FROM conversation WHERE id=?", [here]).first)
        XCTAssertEqual(row["template_name"] as String?, "Site Visit")
        XCTAssertEqual(row["template_outline"] as String?, "Findings · Next steps")
        XCTAssertEqual(try f.database.queue.read { db in try RecapTemplates.conversationOutline(db, id: here) }, "Findings · Next steps",
                       "the recap request reads this outline")
        try intervals.evaluate(engine: .init(rules: rules, signals: [.place(rule.id): false]), at: UInt64(t0 + 900_000), previous: &previous)
        let elsewhere = try f.conversation([("Back at home", t0 + 1_800_000, t0 + 1_801_000)])
        XCTAssertEqual(try f.database.queue.read { db in try RecapTemplates.conversationOutline(db, id: elsewhere) }, RecapTemplates.conversationOutline)
    }
}

import XCTest
@testable import Recap

/// RUL-B: the rule switch "Notify When It Runs" and Keep private's level, added with defaults that read rules
/// RUL-A stored (no `notify`, a level-less Keep private) without losing them, and the words the screens show.
final class RecordingRuleRULBTests: XCTestCase {
    private let home = PlaceRule(name: "Home", latitude: 40.75, longitude: -73.98, radius: 200)
    private let en = Locale(identifier: "en_US")

    /// JSON exactly as RUL-A's synthesised coding wrote `recording.rules.v2`.
    private let rulaJSON = """
    [{"id":"6F1C2A8E-3D4B-4C5A-9E7F-0A1B2C3D4E5F","enabled":true,
      "trigger":{"thing":{"place":{"_0":{"name":"Home","latitude":40.75,"longitude":-73.98,"radius":200}}},"moment":"while"},
      "conditions":[],"actions":[{"dontRecord":{}}]},
     {"id":"1A2B3C4D-5E6F-4A8B-9C0D-1E2F3A4B5C6D","enabled":false,
      "trigger":{"thing":{"time":{"_0":{"weekdays":[2,3,4,5,6],"start":540,"end":1020}}},"moment":"while"},
      "conditions":[{"days":{"_0":[2,3]}}],"actions":[{"onlyRecord":{}},{"keepPrivate":{}},{"pauseFor":{"_0":"4h"}},{"transcribeWith":{"_0":"apple"}}]}]
    """

    func testRulesStoredByRULADecodeWithNotifyOffAndNoCloudAI() throws {
        let rules = try JSONDecoder().decode([RecordingRule].self, from: Data(rulaJSON.utf8))
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.map(\.notify), [false, false])
        XCTAssertEqual(rules[0].place, home)
        XCTAssertEqual(rules[0].actions, [.dontRecord])
        XCTAssertEqual(rules[1].conditions, [.days([2, 3])])
        XCTAssertEqual(rules[1].actions, [.onlyRecord, .keepPrivate(.noCloudAI), .pauseFor("4h"), .transcribeWith("apple")])
        XCTAssertEqual(rules[1].effect, .recordOnly)
    }

    func testStoreKeepsRULARulesUnderTheV2Key() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RULB.\(UUID().uuidString)"))
        defaults.set(Data(rulaJSON.utf8), forKey: RecordingRuleStore.key)
        let store = RecordingRuleStore(defaults: defaults)
        XCTAssertEqual(store.rules.count, 2, "A new field must not make the store drop every rule")
        XCTAssertEqual(store.rules[0].name(locale: en), "Home")
    }

    func testRoundTripKeepsNotifyAndLevel() throws {
        let rule = RecordingRule(trigger: RuleTrigger(thing: .place(home), moment: .while),
                                 conditions: [.days(Set(2...6)), .timeRange(start: 480, end: 1200)],
                                 actions: [.dontRecord, .keepPrivate(.noCloudAIOrClaude), .start, .stop, .pauseFor("15m"), .bookmark, .transcribeWith("parakeet")],
                                 notify: true)
        let data = try JSONEncoder().encode([rule])
        XCTAssertEqual(try JSONDecoder().decode([RecordingRule].self, from: data), [rule])
        // Same shape Swift synthesises, so RUL-A builds read what this build writes.
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains(#""dontRecord":{}"#), json)
        XCTAssertTrue(json.contains(#""keepPrivate":{"_0":"noCloudAIOrClaude"}"#), json)
        XCTAssertTrue(json.contains(#""notify":true"#), json)
    }

    func testStricterPrivateLevelSortsHigher() {
        XCTAssertEqual([RulePrivateLevel.noCloudAIOrClaude, .noCloudAI].max(), .noCloudAIOrClaude)
    }

    func testMigratedRulesAreUnchangedByTheNewFields() {
        let v1 = RecordingRuleV1(id: UUID(), enabled: true, effect: .dontRecord, condition: .place(home))
        XCTAssertFalse(v1.migrated.notify)
        XCTAssertEqual(v1.migrated.actions, [.dontRecord])
    }

    func testMoveReordersAndSaves() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RULB.\(UUID().uuidString)"))
        let store = RecordingRuleStore(defaults: defaults)
        let rules = (0..<4).map { _ in RecordingRule(effect: .dontRecord, condition: .place(home)) }
        rules.forEach(store.save)
        store.move(fromOffsets: [0, 2], toOffset: 4)
        XCTAssertEqual(store.rules.map(\.id), [rules[1].id, rules[3].id, rules[0].id, rules[2].id])
        store.move(fromOffsets: [3], toOffset: 0)
        XCTAssertEqual(store.rules.map(\.id), [rules[2].id, rules[1].id, rules[3].id, rules[0].id])
        XCTAssertEqual(RecordingRuleStore(defaults: defaults).rules.map(\.id), store.rules.map(\.id))
    }

    func testHeadlinesReadLikeTheMocks() {
        // Formatters put a narrow no-break space before AM/PM.
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
        let time = RecordingRule(effect: .recordOnly, condition: .time(TimeWindowRule(weekdays: Set(2...6), start: 540, end: 1020)))
        XCTAssertEqual(plain(time.headline(locale: en)), "While it’s 9 AM–5 PM on weekdays")
        XCTAssertEqual(RecordingRule(effect: .dontRecord, condition: .place(home)).headline(locale: en), "While I’m at Home")
        let doctor = RecordingRule(effect: .dontRecord, condition: .calendar(CalendarRule(calendarIDs: ["doc"], calendarTitles: ["Doctor"], titleWord: "", leadMinutes: 5, tailMinutes: 5)))
        XCTAssertEqual(doctor.headline(locale: en), "While a Doctor event is on")
        let meeting = RecordingRule(effect: .recordOnly, condition: .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "Meeting", leadMinutes: 5, tailMinutes: 5)))
        XCTAssertEqual(meeting.headline(locale: en), "While a “Meeting” event is on")
        var office = RecordingRule(trigger: RuleTrigger(thing: .place(PlaceRule(name: "Office", latitude: 1, longitude: 1, radius: 100)), moment: .starts),
                                   conditions: [.days(Set(2...6))], actions: [.start, .bookmark, .keepPrivate(.noCloudAI)], notify: true)
        XCTAssertEqual(office.headline(locale: en), "When I arrive at Office on weekdays")
        XCTAssertEqual(office.triggerPhrase(locale: en), "When I arrive at Office")
        XCTAssertEqual(office.triggerDetail(locale: en), "Weekdays · Notify")
        XCTAssertEqual(office.actionSummary, "Start recording, Bookmark, Keep private")
        office.actions = [.transcribeWith("parakeet"), .pauseFor("1h")]
        XCTAssertEqual(office.actionSummary, "Transcribe with Parakeet, Pause recording for 1 hour")
        XCTAssertEqual(RuleAction.keepPrivate(.noCloudAI).token, "No cloud AI")
    }

    func testOnlyTodaysTriggersAndStretchActionsAreLive() {
        // Pendant Charging stays hidden until it can't drop audio (#452); Pendant Connection, Pendant Battery (#642), A Recap Is Written (#644)
        // and Focus (Recap's Focus filter) are live.
        XCTAssertEqual(RuleTriggerKind.allCases.filter(\.isLive), [.time, .calendar, .place, .pendantConnection, .pendantBattery, .recapWritten, .focus])
        // RUL-C: the moment actions are live; Keep private and Transcribe with wait for RUL-E.
        XCTAssertEqual(RuleActionKind.allCases.filter(\.isLive), [.start, .stop, .pauseFor, .bookmark, .onlyRecord, .dontRecord, .recapTemplate, .recapModel,
                                                                       .addToFolder, .colorTag, .addTopic, .markImportance, .notify, .sendCommitments, .sendToAgent])
        // What the chooser, the Add Condition menu and the Add Action sheet list is live, and nothing else.
        XCTAssertEqual(RuleTriggerKind.chooserKinds, RuleTriggerKind.allCases.filter(\.isLive))
        XCTAssertTrue(RuleTriggerKind.chooserKinds.allSatisfy(\.isLive))
        for hidden in [RuleTriggerKind.conversationEnds, .tagAdded, .pendantCharging] {
            XCTAssertFalse(RuleTriggerKind.chooserKinds.contains(hidden), "\(hidden) is not live")
        }
        XCTAssertTrue(RuleActionKind.listedKinds.allSatisfy(\.isLive))
        XCTAssertFalse(RuleActionKind.listedKinds.contains(.keepPrivate) || RuleActionKind.listedKinds.contains(.transcribeWith))
        for thing in [RuleThing.place(PlaceRule(name: "Home", latitude: 40.75, longitude: -73.98, radius: 200)), .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "", leadMinutes: 0, tailMinutes: 0))] {
            let menu = RuleConditionKind.menuKinds(for: thing)
            XCTAssertTrue(menu.allSatisfy(\.isLive), "\(menu)")
            XCTAssertTrue(menu.allSatisfy { $0.fits(thing) })
            XCTAssertTrue(Set(menu).isDisjoint(with: [.battery, .charging]))
            XCTAssertTrue(menu.contains(.focus))
        }
        XCTAssertFalse(RuleActionKind.onlyRecord.fits(.starts))
        XCTAssertTrue(RuleActionKind.dontRecord.fits(.while))
        XCTAssertFalse(RuleActionKind.start.fits(.while))
        XCTAssertTrue(RuleActionKind.keepPrivate.fits(.while) && RuleActionKind.keepPrivate.fits(.ends))
        // A new rule starts as a While rule with nothing to do yet, so it cannot be saved until an action is added.
        let fresh = RuleTriggerKind.place.newRule
        XCTAssertEqual(fresh?.trigger.moment, .while)
        XCTAssertEqual(fresh?.isComplete, false)
        XCTAssertNil(RuleTriggerKind.carPlay.newRule)
        XCTAssertEqual(RuleTriggerKind.pendantCharging.newRule?.trigger.thing, .pendantCharging)
        XCTAssertEqual(RuleTriggerKind(.charging), .charger)
        XCTAssertEqual(RuleTriggerKind(.pendantCharging), .pendantCharging)
    }

    /// RUL-C: switching the moment under actions that need the other shape blocks Save until they go.
    func testWhenRulesSaveOnlyWithActionsThatFitTheMoment() throws {
        var rule = try XCTUnwrap(RuleTriggerKind.place.newRule)
        rule.trigger.thing = .place(PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200))
        rule.actions = [.dontRecord]
        XCTAssertTrue(rule.isComplete)
        rule.trigger.moment = .starts
        XCTAssertEqual(rule.misfitActions, [.dontRecord])
        XCTAssertFalse(rule.isComplete)
        rule.actions = [.start, .bookmark]
        XCTAssertTrue(rule.isComplete)
        XCTAssertEqual(rule.headline(locale: Locale(identifier: "en_US")), "When I arrive at Office")
        XCTAssertTrue(RuleAction.stop.isRecordingMoment && !RuleAction.bookmark.isRecordingMoment && !RuleAction.dontRecord.isRecordingMoment)
    }

    /// Every idea in the Routines gallery opens a routine the builder can save once its place is picked: live
    /// triggers, only listed actions, and actions that fit each step's moment.
    func testRoutineIdeasOpenRoutinesTheBuilderCanSave() {
        XCTAssertFalse(RoutineIdea.all.isEmpty)
        for idea in RoutineIdea.all {
            let routine = idea.routine()
            XCTAssertFalse(routine.name.isEmpty, idea.id)
            XCTAssertFalse(routine.steps.isEmpty, idea.id)
            for rule in routine.steps {
                XCTAssertTrue(RuleTriggerKind(rule.trigger.thing).isLive, idea.id)
                XCTAssertTrue(rule.actions.allSatisfy { RuleActionKind.listedKinds.contains($0.kind) }, idea.id)
                XCTAssertTrue(rule.misfitActions.isEmpty, idea.id)
                XCTAssertTrue(rule.isComplete, idea.id)
            }
            XCTAssertEqual(Set(routine.steps.map(\.id)).count, routine.steps.count, idea.id)
            XCTAssertNotEqual(idea.routine().id, routine.id, "Each tap starts a new routine")
        }
        XCTAssertEqual(Set(RoutineIdea.all.map(\.id)).count, RoutineIdea.all.count)
    }
}

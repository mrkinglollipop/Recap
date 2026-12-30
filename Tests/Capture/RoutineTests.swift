import XCTest
@testable import Recap

/// Steps that share routine info form one routine with one switch. Older rules become one-step routines
/// without changing what is stored or how they run.
@MainActor final class RoutineTests: XCTestCase {
    private let en = Locale(identifier: "en_US")
    private let gym = PlaceRule(name: "Gym", latitude: 40.7, longitude: -73.9, radius: 150)

    private func store() throws -> (RecordingRuleStore, RecapDatabase, UserDefaults) {
        let suite = "routines-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let database = try RecapDatabase(path: ":memory:")
        return (RecordingRuleStore(defaults: defaults, database: database), database, defaults)
    }
    private var night: RecordingRule {
        RecordingRule(trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 20 * 60, end: 7 * 60)), moment: .while),
                      actions: [.dontRecord])
    }
    private var home: RecordingRule {
        RecordingRule(enabled: false, trigger: RuleTrigger(thing: .place(PlaceRule(name: "88 Birch Ln", latitude: 40, longitude: -74, radius: 200)), moment: .while),
                      actions: [.dontRecord])
    }

    func testRulesSavedBeforeRoutinesAreOneStepRoutinesNamedByTrigger() {
        let rules = [night, home]
        let routines = Routine.group(rules, locale: en)
        XCTAssertEqual(routines.map(\.id), rules.map(\.id))
        XCTAssertEqual(routines.map(\.name), ["Night", "88 Birch Ln"])
        XCTAssertEqual(routines.map(\.enabled), [true, false])
        XCTAssertEqual(routines.map { $0.steps.count }, [1, 1])
    }

    func testRuleJSONWithoutRoutineStillDecodesAndRoundTripsWithOne() throws {
        let legacy = try JSONEncoder().encode([night])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [[String: Any]])
        XCTAssertNil(object[0]["routine"], "A rule outside a routine stores exactly what it stored before")
        XCTAssertNil(try JSONDecoder().decode([RecordingRule].self, from: legacy)[0].routine)

        var step = night
        step.routine = RoutineInfo(id: UUID(), name: "Bedtime", symbol: "moon.fill", color: RoutineColor.indigo.rawValue)
        let decoded = try JSONDecoder().decode(RecordingRule.self, from: JSONEncoder().encode(step))
        XCTAssertEqual(decoded, step)
    }

    func testDamagedRoutineBlockKeepsTheStep() throws {
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(night)) as? [String: Any])
        body["routine"] = ["id": "not-a-uuid"]
        let decoded = try JSONDecoder().decode(RecordingRule.self, from: JSONSerialization.data(withJSONObject: body))
        XCTAssertNil(decoded.routine)
        XCTAssertEqual(decoded.actions, [.dontRecord])
    }

    func testSavingATwoStepRoutineKeepsItsPlaceAndOneSwitchRunsBoth() throws {
        let (store, database, defaults) = try store()
        let first = night, last = home
        store.save(first); store.save(last)
        let info = RoutineInfo(id: UUID(), name: "Gym", symbol: "figure.strengthtraining.traditional", color: RoutineColor.green.rawValue)
        let arrive = RecordingRule(trigger: RuleTrigger(thing: .place(gym), moment: .starts), actions: [.pauseFor(CapturePauseLength.oneHour.rawValue)])
        let leave = RecordingRule(trigger: RuleTrigger(thing: .place(gym), moment: .ends), actions: [.start])
        // A new routine goes after the others.
        store.save(Routine(info: info, steps: [arrive, leave]))
        XCTAssertEqual(store.routines.map(\.name), ["Night", "88 Birch Ln", "Gym"])
        XCTAssertEqual(store.routines[2].steps.map(\.id), [arrive.id, leave.id])

        store.setRoutineEnabled(info.id, false)
        XCTAssertEqual(store.rules.filter { $0.routine?.id == info.id }.map(\.enabled), [false, false])
        XCTAssertTrue(store.rules[0].enabled, "Other routines keep their switch")

        // Removing a step from the routine deletes it; the other stays in place.
        var edited = store.routines[2]; edited.steps.removeLast()
        store.save(edited)
        XCTAssertEqual(store.rules.map(\.id), [first.id, last.id, arrive.id])

        let reopened = RecordingRuleStore(defaults: defaults, database: database)
        XCTAssertEqual(reopened.routines.map(\.name), ["Night", "88 Birch Ln", "Gym"])
        XCTAssertEqual(reopened.rules.last?.routine, info)
    }

    func testMoveAndDeleteActOnWholeRoutines() throws {
        let (store, _, _) = try store()
        let night = self.night
        store.save(night)
        let info = RoutineInfo(id: UUID(), name: "Gym", symbol: "location.fill", color: RoutineColor.green.rawValue)
        let arrive = RecordingRule(trigger: RuleTrigger(thing: .place(gym), moment: .starts), actions: [.bookmark])
        let leave = RecordingRule(trigger: RuleTrigger(thing: .place(gym), moment: .ends), actions: [.start])
        store.save(Routine(info: info, steps: [arrive, leave]))
        store.moveRoutines(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(store.rules.map(\.id), [arrive.id, leave.id, night.id])
        XCTAssertEqual(store.routines.map(\.name), ["Gym", "Night"])
        store.deleteRoutine(info.id)
        XCTAssertEqual(store.routines.map(\.name), ["Night"])
        XCTAssertEqual(store.rules.count, 1)
    }
}

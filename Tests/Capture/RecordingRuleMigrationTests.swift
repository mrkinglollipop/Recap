import XCTest
@testable import Recap

/// RUL-A: v1 rules (`recording.rules`) become v2 While rules with the same ids and the same verdicts.
/// `V1Engine` below is SCH's engine as it shipped, kept verbatim as the oracle; the v2 engine must agree with it.
final class RecordingRuleMigrationTests: XCTestCase {
    static let newYork = TimeZone(identifier: "America/New_York")!
    static var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = newYork; c.locale = Locale(identifier: "en_US"); return c }
    static func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // Ids fixed so the JSON below is exactly what SCH wrote.
    static let ids = (1...9).map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }

    /// v1 JSON as SCH's synthesized Codable wrote it: one of each shape and effect, night windows, a Monday-only
    /// window, an all-day window, a window ending in the skipped spring hour, a disabled rule, calendar rules with
    /// calendars, title words, lead and tail.
    static let legacyJSON = """
    [
     {"id":"\(ids[0])","enabled":true,"effect":"recordOnly","condition":{"time":{"_0":{"weekdays":[2,3,4,5,6],"start":540,"end":1020}}}},
     {"id":"\(ids[1])","enabled":true,"effect":"dontRecord","condition":{"time":{"_0":{"weekdays":[1,2,3,4,5,6,7],"start":1380,"end":420}}}},
     {"id":"\(ids[2])","enabled":true,"effect":"dontRecord","condition":{"time":{"_0":{"weekdays":[2],"start":1380,"end":420}}}},
     {"id":"\(ids[3])","enabled":true,"effect":"dontRecord","condition":{"place":{"_0":{"name":"Home","latitude":40.7,"longitude":-74,"radius":200}}}},
     {"id":"\(ids[4])","enabled":true,"effect":"recordOnly","condition":{"place":{"_0":{"name":"Office","latitude":40.75,"longitude":-73.98,"radius":100}}}},
     {"id":"\(ids[5])","enabled":true,"effect":"dontRecord","condition":{"calendar":{"_0":{"calendarIDs":["doc"],"calendarTitles":["Clay Studio"],"titleWord":"","leadMinutes":5,"tailMinutes":10}}}},
     {"id":"\(ids[6])","enabled":true,"effect":"recordOnly","condition":{"calendar":{"_0":{"calendarIDs":[],"calendarTitles":[],"titleWord":"meeting","leadMinutes":2,"tailMinutes":3}}}},
     {"id":"\(ids[7])","enabled":false,"effect":"dontRecord","condition":{"time":{"_0":{"weekdays":[1,7],"start":0,"end":0}}}},
     {"id":"\(ids[8])","enabled":true,"effect":"dontRecord","condition":{"time":{"_0":{"weekdays":[1],"start":90,"end":150}}}}
    ]
    """

    static func events() -> [RuleCalendarEvent] {
        var result: [RuleCalendarEvent] = []
        // The fall-back week (2026-10-29 to 11-05, with 2026-11-01 repeating 1 AM) plus a day either side.
        for day in 27...30 {
            result.append(RuleCalendarEvent(id: "doc\(day)", calendarID: "doc", title: "Pottery class", start: at(2026, 10, day, 14), end: at(2026, 10, day, 15)))
            result.append(RuleCalendarEvent(id: "m\(day)", calendarID: "work", title: "Team MEETING", start: at(2026, 10, day, 10), end: at(2026, 10, day, 11, 30)))
        }
        for day in 1...6 {
            result.append(RuleCalendarEvent(id: "n\(day)", calendarID: "work", title: "Planning meeting", start: at(2026, 11, day, 8, 45), end: at(2026, 11, day, 9, 15)))
            result.append(RuleCalendarEvent(id: "x\(day)", calendarID: "doc", title: "Drawing class", start: at(2026, 11, day, 16), end: at(2026, 11, day, 17)))
            result.append(RuleCalendarEvent(id: "y\(day)", calendarID: "doc", title: "Follow-up", start: at(2026, 11, day, 16, 30), end: at(2026, 11, day, 18)))
            result.append(RuleCalendarEvent(id: "h\(day)", calendarID: "doc", title: "Holiday", start: at(2026, 11, day, 0), end: at(2026, 11, day + 1, 0), allDay: true))
        }
        // An event over the repeated hour itself.
        result.append(RuleCalendarEvent(id: "dst", calendarID: "doc", title: "Night call", start: ISO8601DateFormatter().date(from: "2026-11-01T05:30:00Z")!,
                                        end: ISO8601DateFormatter().date(from: "2026-11-01T06:45:00Z")!))
        return result
    }

    func testOldJSONMigratesToWhileRulesWithTheSameIdsOrderAndShape() throws {
        let rules = RecordingRuleStore.migrate(Data(Self.legacyJSON.utf8))
        XCTAssertEqual(rules.map(\.id), Self.ids)
        XCTAssertEqual(rules.map(\.enabled), [true, true, true, true, true, true, true, false, true])
        XCTAssertTrue(rules.allSatisfy { $0.trigger.moment == .while && $0.conditions.isEmpty && $0.actions.count == 1 })
        XCTAssertEqual(rules[0].trigger.thing, .time(TimeWindowRule(weekdays: Set(2...6), start: 540, end: 1020)))
        XCTAssertEqual(rules[0].actions, [.onlyRecord])
        XCTAssertEqual(rules[3].trigger.thing, .place(PlaceRule(name: "Home", latitude: 40.7, longitude: -74, radius: 200)))
        XCTAssertEqual(rules[3].actions, [.dontRecord])
        XCTAssertEqual(rules[3].watchedPlaces.keys.first, Self.ids[3], "the CLMonitor identifier is still the rule id")
        XCTAssertEqual(rules[5].trigger.thing, .calendar(CalendarRule(calendarIDs: ["doc"], calendarTitles: ["Clay Studio"], titleWord: "", leadMinutes: 5, tailMinutes: 10)))
        // v2 JSON round-trips.
        XCTAssertEqual(try JSONDecoder().decode([RecordingRule].self, from: JSONEncoder().encode(rules)), rules)
    }

    /// The gate: the same verdict, cause and reason as SCH's engine at 500 instants across the fall-back week.
    func testMigratedRulesGiveTheSameVerdictsAt500InstantsAcrossADSTWeek() throws {
        let legacy = try JSONDecoder().decode([RecordingRuleV1].self, from: Data(Self.legacyJSON.utf8))
        let migrated = try JSONDecoder().decode([RecordingRule].self, from: JSONEncoder().encode(RecordingRuleStore.migrate(Data(Self.legacyJSON.utf8))))
        let events = Self.events()
        let start = Self.at(2026, 10, 29, 0), end = Self.at(2026, 11, 5, 0)
        let span = end.timeIntervalSince(start)
        var generator = SplitMix(seed: 0x5EED)
        // Half evenly spread, half random, plus the DST repeat hour and every half hour near it.
        var instants = (0..<200).map { start.addingTimeInterval(span * Double($0) / 200) }
        instants += (0..<280).map { _ in start.addingTimeInterval(Double(generator.next() % UInt64(span))) }
        let repeatHour = ISO8601DateFormatter().date(from: "2026-11-01T04:00:00Z")!
        instants += (0..<20).map { repeatHour.addingTimeInterval(Double($0) * 15 * 60) }
        XCTAssertEqual(instants.count, 500)
        var paused = 0
        // Places as SCH2 would hold them: none, Home only, Office only, both.
        for inside in [Set<UUID>(), [Self.ids[3]], [Self.ids[4]], [Self.ids[3], Self.ids[4]]] {
            let old = V1Engine(rules: legacy, inside: inside, events: events, calendar: Self.calendar)
            var signals: [SignalKey: Bool] = [:]
            for id in inside { signals[.place(id)] = true }
            let new = RecordingRuleEngine(rules: migrated, signals: signals, events: events, calendar: Self.calendar)
            for instant in instants {
                let a = old.verdict(at: instant), b = new.verdict(at: instant)
                XCTAssertEqual(a.paused, b.paused, "\(instant) inside \(inside)")
                XCTAssertEqual(a.cause?.id, b.cause?.id, "\(instant) inside \(inside)")
                XCTAssertEqual(old.reason(at: instant), new.reason(at: instant), "\(instant) inside \(inside)")
                XCTAssertEqual(old.nextEdge(after: instant), new.nextEdge(after: instant), "\(instant)")
                if a.paused { paused += 1 }
            }
            let a = old.flips(after: start, through: end), b = new.flips(after: start, through: end)
            XCTAssertEqual(a.map(\.0), b.map(\.0))
            XCTAssertEqual(a.map(\.1.paused), b.map(\.1.paused))
            XCTAssertEqual(a.map { $0.1.cause?.id }, b.map { $0.1.cause?.id })
        }
        XCTAssertGreaterThan(paused, 100, "the sample exercises both verdicts")
        XCTAssertLessThan(paused, 1900)
    }

    func testFirstLaunchWritesV2OnceAndKeepsTheOldKey() throws {
        let defaults = UserDefaults(suiteName: "RULA.\(UUID().uuidString)")!
        let legacy = Data(Self.legacyJSON.utf8)
        defaults.set(legacy, forKey: RecordingRuleStore.legacyKey)
        XCTAssertNil(defaults.data(forKey: RecordingRuleStore.key))
        let store = RecordingRuleStore(defaults: defaults)
        XCTAssertEqual(store.rules.map(\.id), Self.ids)
        let written = try XCTUnwrap(defaults.data(forKey: RecordingRuleStore.key))
        XCTAssertEqual(try JSONDecoder().decode([RecordingRule].self, from: written), store.rules)
        XCTAssertEqual(defaults.data(forKey: RecordingRuleStore.legacyKey), legacy, "the old key stays for a downgrade")

        // An edit writes v2 only.
        store.setEnabled(Self.ids[0], false)
        XCTAssertEqual(defaults.data(forKey: RecordingRuleStore.legacyKey), legacy)
        XCTAssertFalse(try JSONDecoder().decode([RecordingRule].self, from: XCTUnwrap(defaults.data(forKey: RecordingRuleStore.key)))[0].enabled)

        // Later launches read v2 and never convert again, even if the old key changes (a downgrade edited it).
        defaults.set(Data("[]".utf8), forKey: RecordingRuleStore.legacyKey)
        let again = RecordingRuleStore(defaults: defaults)
        XCTAssertEqual(again.rules.count, Self.ids.count)
        XCTAssertFalse(again.rules[0].enabled, "the v2 edit survives; v1 was not converted a second time")
        defaults.removeObject(forKey: RecordingRuleStore.legacyKey)
        XCTAssertEqual(RecordingRuleStore(defaults: defaults).rules.count, Self.ids.count)

        // No rules at all writes nothing.
        let empty = UserDefaults(suiteName: "RULA.\(UUID().uuidString)")!
        XCTAssertTrue(RecordingRuleStore(defaults: empty).rules.isEmpty)
        XCTAssertNil(empty.data(forKey: RecordingRuleStore.key))
    }

    func testControllerStateFromBeforeV2KeepsPlacesAndOwnedPauses() throws {
        let home = Self.ids[3]
        let old = #"{"lastEvaluated":1800000000000,"lastPaused":true,"owned":[7,9],"inside":["\#(home.uuidString)"]}"#
        let state = try JSONDecoder().decode(RecordingRuleController.State.self, from: Data(old.utf8))
        XCTAssertEqual(state.owned, [7, 9])
        XCTAssertEqual(state.lastEvaluated, 1_800_000_000_000)
        XCTAssertEqual(state.lastPaused, true)
        XCTAssertEqual(state.signals, [.place(home): true])
        XCTAssertEqual(state.inside, [home])
        // Saved again, it reads back the same and still carries `inside` for a downgrade.
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(RecordingRuleController.State.self, from: data), state)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["inside"] as? [String], [home.uuidString])
        XCTAssertEqual(object["signals"] as? [String: Bool], ["place:" + home.uuidString: true])
    }

    func testRelaunchAfterUpgradeKeepsTheRulePauseAtHome() throws {
        let defaults = UserDefaults(suiteName: "RULA.\(UUID().uuidString)")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rula-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pauses = try CapturePauseStore(database: RecapDatabase(path: folder.appendingPathComponent("recap.sqlite").path))
        let clock = ManualScheduler(); clock.now = RecordingRuleController.millis(Self.at(2026, 11, 16, 18))
        let session = CaptureSession(transport: ScriptedTransport(), persistence: MemoryPersistence(), scheduler: clock, preferences: defaults,
                                     appState: { "background" }, pauses: pauses)
        // The previous build: v1 rules, a rule pause it opened at Home, and its state.
        let home = Self.ids[3]
        defaults.set(Data(Self.legacyJSON.utf8), forKey: RecordingRuleStore.legacyKey)
        let pause = try XCTUnwrap(session.rulesPause(at: clock.now - 60_000, feedback: false))
        let old = #"{"lastEvaluated":\#(clock.now - 60_000),"lastPaused":true,"owned":[\#(pause)],"inside":["\#(home.uuidString)"]}"#
        defaults.set(Data(old.utf8), forKey: RecordingRuleController.stateKey)
        let places = FakeRulePlaces()
        let controller = RecordingRuleController(store: RecordingRuleStore(defaults: defaults), target: session, calendarSource: nil, places: places,
                                                 scheduler: clock, defaults: defaults, calendar: { Self.calendar })
        session.rules = controller
        controller.start()
        XCTAssertEqual(Set(places.watched.keys), [home, Self.ids[4]], "the same CLMonitor identifiers")
        XCTAssertTrue(session.pauseStatus(at: clock.now)?.isPaused == true)
        XCTAssertEqual(controller.reason(at: clock.now), .at("Home"), "still the rule's pause, with its reason")
        XCTAssertEqual(controller.currentState.owned, [pause])
        places.send(home, inside: false)
        XCTAssertTrue(session.pauseStatus(at: clock.now)?.isPaused == true, "Monday 6 PM is outside the weekday Record-only window")
        XCTAssertEqual(controller.currentState.signals, [:])
    }
}

private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// SCH's `RecordingRuleEngine` before RUL-A, verbatim apart from the type names, as the migration oracle.
private struct V1Engine {
    struct Verdict { let paused: Bool; let cause: RecordingRuleV1? }
    let rules: [RecordingRuleV1]
    let inside: Set<UUID>
    let events: [RuleCalendarEvent]
    let calendar: Calendar
    static let horizon: TimeInterval = 8 * 86_400

    init(rules: [RecordingRuleV1], inside: Set<UUID> = [], events: [RuleCalendarEvent] = [], calendar: Calendar = .current) {
        self.rules = rules.filter(\.enabled); self.inside = inside; self.events = events; self.calendar = calendar
    }

    func verdict(at time: Date) -> Verdict {
        if let blocking = rules.first(where: { $0.effect == .dontRecord && matches($0, at: time) }) {
            return Verdict(paused: true, cause: blocking)
        }
        let only = rules.filter { $0.effect == .recordOnly }
        guard let first = only.first else { return Verdict(paused: false, cause: nil) }
        return only.contains { matches($0, at: time) } ? Verdict(paused: false, cause: nil) : Verdict(paused: true, cause: first)
    }

    func matches(_ rule: RecordingRuleV1, at time: Date) -> Bool {
        switch rule.condition {
        case .place: return inside.contains(rule.id)
        case .time, .calendar: return windows(of: rule, around: time, through: time).contains { $0.lowerBound <= time && time < $0.upperBound }
        }
    }

    func windows(of rule: RecordingRuleV1, around from: Date, through: Date) -> [Range<Date>] {
        switch rule.condition {
        case .place: return []
        case .time(let window):
            guard let first = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: from)) else { return [] }
            var result: [Range<Date>] = []
            var day = first
            while day <= through {
                if window.weekdays.contains(calendar.component(.weekday, from: day)),
                   let start = wallTime(window.start, on: day),
                   let endDay = window.end <= window.start ? calendar.date(byAdding: .day, value: 1, to: day) : day,
                   let end = wallTime(window.end, on: endDay), end > start {
                    result.append(start..<end)
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
            return result
        case .calendar(let match):
            let word = match.titleWord.trimmingCharacters(in: .whitespaces)
            return events.compactMap { event in
                guard !event.allDay, match.calendarIDs.isEmpty || match.calendarIDs.contains(event.calendarID),
                      word.isEmpty || event.title.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { return nil }
                let start = event.start.addingTimeInterval(-Double(max(0, match.leadMinutes)) * 60)
                let end = event.end.addingTimeInterval(Double(max(0, match.tailMinutes)) * 60)
                return end > start ? start..<end : nil
            }
        }
    }

    private func wallTime(_ minutes: Int, on day: Date) -> Date? {
        let start = calendar.startOfDay(for: day)
        if minutes == 0 { return start }
        return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: start,
                             matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
    }

    func edges(after: Date, through: Date) -> [Date] {
        var all = Set<Date>()
        for rule in rules {
            for window in windows(of: rule, around: after, through: through) {
                for edge in [window.lowerBound, window.upperBound] where edge > after && edge <= through { all.insert(edge) }
            }
        }
        return all.sorted()
    }

    func flips(after: Date, through: Date) -> [(Date, Verdict)] {
        var current = verdict(at: after).paused
        var result: [(Date, Verdict)] = []
        for edge in edges(after: after, through: through) {
            let next = verdict(at: edge)
            if next.paused != current { result.append((edge, next)); current = next.paused }
        }
        return result
    }

    func nextFlip(after time: Date) -> Date? { flips(after: time, through: time.addingTimeInterval(Self.horizon)).first?.0 }
    func nextEdge(after time: Date) -> Date? { edges(after: time, through: time.addingTimeInterval(2 * 86_400)).first }

    func reason(at time: Date) -> RulePauseReason? {
        let now = verdict(at: time)
        guard now.paused, let cause = now.cause else { return nil }
        if cause.effect == .dontRecord, case .place(let place) = cause.condition { return .at(place.name.isEmpty ? "Place" : place.name) }
        if let until = nextFlip(after: time) { return .until(until) }
        return cause.effect == .dontRecord ? .at(cause.migrated.name()) : .outside(cause.migrated.name())
    }
}

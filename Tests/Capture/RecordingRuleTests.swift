import XCTest
import GRDB
import Combine
@testable import Recap

/// SCH. The real `RecordingRuleController` on the real `CaptureSession` and `CapturePauseStore` (a real database
/// file); fakes only for the radio, time (`ManualScheduler`), the calendar (`FakeRuleCalendar`) and places
/// (`FakeRulePlaces`). Wall times are in America/New_York so midnight and both DST changes are exercised.
final class FakeRuleCalendar: RuleCalendarSource {
    var authorized = true
    var onChange: (() -> Void)?
    var items: [RuleCalendarEvent] = []
    var requests = 0
    func events(from: Date, to: Date) -> [RuleCalendarEvent] { items.filter { $0.end > from && $0.start < to } }
    func calendars() -> [RuleCalendarInfo] { [RuleCalendarInfo(id: "doc", title: "Clay Studio"), RuleCalendarInfo(id: "work", title: "Work")] }
    func requestAccess() async -> Bool { requests += 1; return authorized }
    func change(_ items: [RuleCalendarEvent]) { self.items = items; onChange?() }
}

final class FakeRulePlaces: RulePlaceMonitor {
    var onEvent: ((UUID, Bool, Date) -> Void)?
    var onUnobservable: ((UUID) -> Void)?
    var watched: [UUID: PlaceRule] = [:]
    func watch(_ places: [UUID: PlaceRule]) { watched = places }
    func send(_ id: UUID, inside: Bool, at date: Date = Date()) { onEvent?(id, inside, date) }
    func unobservable(_ id: UUID) { onUnobservable?(id) }
}

private final class RuleRig {
    static let zone = TimeZone(identifier: "America/New_York")!
    static var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = zone; c.locale = Locale(identifier: "en_US"); return c }
    static let device = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    let clock = ManualScheduler()
    let defaults = UserDefaults(suiteName: "SCHTests.\(UUID().uuidString)")!
    let transport = ScriptedTransport()
    let database: RecapDatabase
    let pauses: CapturePauseStore
    let session: CaptureSession
    let store: RecordingRuleStore
    let events = FakeRuleCalendar()
    let places = FakeRulePlaces()
    let controller: RecordingRuleController

    init(start: UInt64, rules: [RecordingRule] = [], begin: Bool = true) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        pauses = try CapturePauseStore(database: database)
        clock.now = start
        session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: clock, preferences: defaults,
                                 appState: { "background" }, pauses: pauses)
        session.start(); transport.emit(.power(true)); session.select(Self.device); transport.emit(.connected(Self.device))
        store = RecordingRuleStore(defaults: defaults)
        for rule in rules { store.save(rule) }
        controller = RecordingRuleController(store: store, target: session, calendarSource: events, places: places,
                                             scheduler: clock, defaults: defaults, calendar: { RuleRig.calendar })
        session.rules = controller
        if begin { controller.start() }
    }

    static func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> UInt64 {
        RecordingRuleController.millis(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!)
    }
    static func date(_ millis: UInt64) -> Date { RecordingRuleController.date(millis) }
    /// Runs timers up to `time`, as the live app would with the capture session alive in the background.
    func run(to time: UInt64) { precondition(time >= clock.now); clock.advance(time - clock.now) }
    /// The app slept: the clock jumps with no timer firing; then a capture wake arrives.
    func sleep(to time: UInt64) { clock.tasks.removeAll(); clock.now = time; transport.emit(.error("wake")) }
    var paused: Bool { session.pauseStatus(at: clock.now)?.isPaused == true }
    var reason: RulePauseReason? { controller.reason(at: clock.now) }
    func reasonText(_ locale: String = "en_US") -> String? {
        reason?.text(now: Self.date(clock.now), calendar: Self.calendar, locale: Locale(identifier: locale)).replacingOccurrences(of: "\u{202F}", with: " ")
    }
    func edit(_ change: () -> Void) { change(); controller.rulesChanged() }
}

private func timeRule(_ effect: RecordingRuleEffect, days: Set<Int> = Set(1...7), _ start: Int, _ end: Int) -> RecordingRule {
    RecordingRule(effect: effect, condition: .time(TimeWindowRule(weekdays: days, start: start, end: end)))
}
private func calendarRule(_ effect: RecordingRuleEffect, calendars: [String] = [], word: String = "", lead: Int = 0, tail: Int = 0) -> RecordingRule {
    RecordingRule(effect: effect, condition: .calendar(CalendarRule(calendarIDs: calendars, calendarTitles: [], titleWord: word, leadMinutes: lead, tailMinutes: tail)))
}
private func placeRule(_ effect: RecordingRuleEffect, _ name: String) -> RecordingRule {
    RecordingRule(effect: effect, condition: .place(PlaceRule(name: name, latitude: 40.7, longitude: -74, radius: 200)))
}
private func event(_ id: String, calendar: String = "doc", _ title: String, _ start: UInt64, _ end: UInt64, allDay: Bool = false,
                   cancelled: Bool = false, declined: Bool = false) -> RuleCalendarEvent {
    RuleCalendarEvent(id: id, calendarID: calendar, title: title, start: RuleRig.date(start), end: RuleRig.date(end), allDay: allDay,
                      cancelled: cancelled, declined: declined)
}

final class RecordingRuleTests: XCTestCase {
    // 2026-11-16 is a Monday.
    let monday = (2026, 11, 16)

    func testPendantChargingSignalPausesAndResumesWithNamedCause() throws {
        let rule = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord])
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [rule])
        XCTAssertFalse(r.paused)
        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused: Pendant charging")
        r.controller.signal(.pendantCharging, false)
        XCTAssertFalse(r.paused)
    }

    @MainActor func testStatusReasonKeepsTheRuleWordingAcrossSignalsAndClockEdges() async throws {
        let charging = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord])
        let rig = try RuleRig(start: RuleRig.at(2026, 11, 16, 8), rules: [charging, timeRule(.dontRecord, 540, 600)])
        let end = RuleRig.at(2026, 11, 16, 10)
        let initial = await rig.controller.displayReason(at: rig.clock.now)
        XCTAssertNil(initial)
        rig.run(to: RuleRig.at(2026, 11, 16, 9))
        let timed = await rig.controller.displayReason(at: rig.clock.now)
        XCTAssertEqual(timed?.reason, .until(RuleRig.date(end)))
        XCTAssertEqual(rig.controller.scheduledDisplayBoundary(after: RuleRig.date(rig.clock.now)), RuleRig.date(end))
        rig.controller.signal(.pendantCharging, true)
        let docked = await rig.controller.displayReason(at: rig.clock.now)
        XCTAssertEqual(docked?.reason, rig.reason)
        XCTAssertNotEqual(docked, timed)
        rig.controller.signal(.pendantCharging, false)
        rig.sleep(to: end + 1)
        let resumed = await rig.controller.displayReason(at: rig.clock.now)
        XCTAssertNil(resumed)
        XCTAssertFalse(rig.paused)
    }

    @MainActor func testStatusReasonRefreshesAtClockEdgesDuringTheSamePause() async throws {
        let start = RuleRig.at(2026, 11, 16, 9)
        let firstEdge = RuleRig.at(2026, 11, 16, 9, 15)
        let secondEdge = RuleRig.at(2026, 11, 16, 9, 30)
        let end = RuleRig.at(2026, 11, 16, 10)
        var place = placeRule(.dontRecord, "Sample place")
        place.conditions = [.timeRange(start: 555, end: 570)]
        let rig = try RuleRig(start: start, rules: [place, timeRule(.dontRecord, 540, 600)])
        XCTAssertEqual(rig.controller.scheduledDisplayBoundary(after: RuleRig.date(start)), RuleRig.date(firstEdge),
                       "the controller seeds Home's edge on launch, without a status read")
        rig.controller.signal(.place(place.id), true)
        let initial = await rig.controller.displayReason(at: start)
        let previous = try XCTUnwrap(initial)
        XCTAssertEqual(previous.reason, .until(RuleRig.date(end)))

        var publishedEdges: [Date?] = []
        let observer = rig.controller.$revision.dropFirst().sink { _ in
            publishedEdges.append(rig.controller.scheduledDisplayBoundary(after: RuleRig.date(rig.clock.now)))
        }
        defer { observer.cancel() }

        // Let the rule timer run without a pendant event, a Sheet read, or any change to the pause ID.
        rig.run(to: firstEdge)
        XCTAssertEqual(publishedEdges.last ?? nil, RuleRig.date(secondEdge),
                       "the timer publishes a revision with the next edge already installed")
        let atPlace = await rig.controller.displayReason(at: rig.clock.now)
        let placeReason = try XCTUnwrap(atPlace)
        XCTAssertEqual(placeReason.pauseID, previous.pauseID)
        XCTAssertEqual(placeReason.reason, .at("Sample place"))
        XCTAssertEqual(previous.reason(for: placeReason.pauseID), previous.reason,
                       "Home can keep this label while the new one is being computed")
        XCTAssertNil(previous.reason(for: previous.pauseID + 1), "a replacement pause must not inherit the old label")
        XCTAssertNil(previous.reason(for: nil), "a resumed pause must not retain its label")

        rig.run(to: secondEdge)
        XCTAssertEqual(publishedEdges.last ?? nil, RuleRig.date(end))
        let afterPlace = await rig.controller.displayReason(at: rig.clock.now)
        XCTAssertEqual(afterPlace, previous)

        rig.edit { rig.store.save(timeRule(.dontRecord, 580, 590)) }
        XCTAssertEqual(publishedEdges.last ?? nil, RuleRig.date(RuleRig.at(2026, 11, 16, 9, 40)),
                       "editing the rule book replaces the timer's edge before Home sees the revision")
    }

    /// Release review follow-up 2 (#443 H1): only pauses the pendant-charging rule joins or opens depend on
    /// a charging sighting. A time rule's pause drops pendant audio as usual until the charging rule joins it.
    func testOnlyPausesTheChargingRuleTakesPartInRestOnTheChargingSight() throws {
        let charging = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord])
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 8), rules: [charging, timeRule(.dontRecord, 9 * 60, 10 * 60)])
        func marked() throws -> Bool {
            let id = try XCTUnwrap(r.session.rulesOpenPause(at: r.clock.now)?.id)
            return ChargingSight(preferences: r.defaults).holds(id)
        }
        r.run(to: RuleRig.at(2026, 11, 16, 9))
        XCTAssertTrue(r.paused)
        XCTAssertFalse(try marked(), "the time rule alone holds this pause")
        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(try marked(), "the charging rule now takes part in the same pause")
        r.run(to: RuleRig.at(2026, 11, 16, 10, 30))
        r.controller.signal(.pendantCharging, false)
        XCTAssertFalse(r.paused)
        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused)
        XCTAssertTrue(try marked(), "a pause the charging rule opens is marked")
    }

    /// Bugbot on #515: an Only-record charging rule holds a pause only when docking alone would make it match; one its
    /// other conditions keep from matching does not, so the other Only-record rules' pause drops audio as usual.
    func testAnOnlyRecordChargingRuleHoldsThePauseOnlyWhenDockingAloneWouldRecord() {
        let charging = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while),
                                     conditions: [.charging(true)], actions: [.onlyRecord])
        let rules = [charging, timeRule(.recordOnly, 9 * 60, 17 * 60)]
        let eight = RuleRig.date(RuleRig.at(2026, 11, 16, 8))
        let unplugged = RecordingRuleEngine(rules: rules, calendar: RuleRig.calendar)
        XCTAssertTrue(unplugged.verdict(at: eight).paused)
        XCTAssertFalse(unplugged.pendantChargingHoldsPause(at: eight), "the phone is not charging, so docking would not record")
        let phoneCharging = RecordingRuleEngine(rules: rules, signals: [.charging: true], calendar: RuleRig.calendar)
        XCTAssertTrue(phoneCharging.pendantChargingHoldsPause(at: eight), "docking the pendant alone would record now")
    }

    func testPauseWhileChargingSwitchKeepsOneStableRuleAndReflectsRulesToggle() {
        let defaults = UserDefaults(suiteName: "ChargingSwitch.\(UUID().uuidString)")!
        let store = RecordingRuleStore(defaults: defaults)
        store.setPauseWhileCharging(true)
        store.setPauseWhileCharging(true)
        XCTAssertEqual(store.rules.filter { $0.id == RecordingRuleStore.pauseWhileChargingID }.count, 1)
        XCTAssertTrue(store.pauseWhileChargingEnabled)
        store.setEnabled(RecordingRuleStore.pauseWhileChargingID, false)
        XCTAssertFalse(store.pauseWhileChargingEnabled)
        store.setPauseWhileCharging(true)
        XCTAssertTrue(store.pauseWhileChargingEnabled)
    }

    func testRuleStorePreservesUndecodableRowsWhenEditingOnDowngrade() throws {
        let defaults = UserDefaults(suiteName: "RuleDowngrade.\(UUID().uuidString)")!
        let known = RecordingRule(
            trigger: RuleTrigger(thing: .charging, moment: .while),
            actions: [.dontRecord])
        let knownObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(known))
        let future: [String: Any] = ["id": UUID().uuidString, "enabled": true,
                                     "trigger": ["thing": ["pendantChargingInFuture": [:]], "moment": "while"],
                                     "conditions": [], "actions": [["dontRecord": [:]]], "notify": false]
        defaults.set(try JSONSerialization.data(withJSONObject: [knownObject, future]), forKey: RecordingRuleStore.key)

        let store = RecordingRuleStore(defaults: defaults)
        XCTAssertEqual(store.rules, [known])
        var edited = known; edited.enabled = false; store.save(edited)
        let data = try XCTUnwrap(defaults.data(forKey: RecordingRuleStore.key))
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [Any])
        XCTAssertEqual(saved.count, 2)
        XCTAssertNotNil(try XCTUnwrap(saved[1] as? [String: Any])["trigger"])
        XCTAssertEqual(RecordingRuleStore(defaults: defaults).rules, [edited])
    }

    func testPauseWhileChargingSwitchRepairsEditedManagedFields() {
        let defaults = UserDefaults(suiteName: "ChargingSwitch.\(UUID().uuidString)")!
        let store = RecordingRuleStore(defaults: defaults)
        store.save(RecordingRule(id: RecordingRuleStore.pauseWhileChargingID,
            trigger: RuleTrigger(thing: .pendantCharging, moment: .starts),
            conditions: [.charging(false)], actions: [.onlyRecord]))
        XCTAssertFalse(store.pauseWhileChargingEnabled)
        store.setPauseWhileCharging(true)
        XCTAssertTrue(store.pauseWhileChargingEnabled)
        XCTAssertEqual(store.rules.first?.trigger, RuleTrigger(thing: .pendantCharging, moment: .while))
        XCTAssertEqual(store.rules.first?.conditions, [])
        XCTAssertEqual(store.rules.first?.actions, [.dontRecord])
    }

    // MARK: time rules

    func testRecordOnlyWeekdaysPausesOutsideAndFlipsExactlyAtTheBoundaries() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 8), rules: [timeRule(.recordOnly, days: Set(2...6), 9 * 60, 17 * 60)])
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until 9:00 AM")
        r.run(to: RuleRig.at(2026, 11, 16, 9))
        XCTAssertFalse(r.paused, "recording starts at 9:00 on the dot")
        XCTAssertEqual(try r.rows().last?.resumedAt, RuleRig.at(2026, 11, 16, 9))
        r.run(to: RuleRig.at(2026, 11, 16, 17) - 1)
        XCTAssertFalse(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 17))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.rows().last?.start, RuleRig.at(2026, 11, 16, 17))
        XCTAssertEqual(r.reasonText(), "Paused until Tue 9:00 AM")
        // Friday evening waits for Monday.
        r.run(to: RuleRig.at(2026, 11, 20, 17, 30))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until Mon 9:00 AM")
        r.run(to: RuleRig.at(2026, 11, 23, 9))
        XCTAssertFalse(r.paused)
    }

    func testNightWindowCrossesMidnightWithoutAFlip() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 22), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        XCTAssertFalse(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 23))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until Tue 7:00 AM")
        let id = try r.rows().last?.id
        r.run(to: RuleRig.at(2026, 11, 17, 0, 30))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.rows().last?.id, id, "midnight is not a boundary: one pause covers the night")
        XCTAssertEqual(r.reasonText(), "Paused until 7:00 AM")
        r.run(to: RuleRig.at(2026, 11, 17, 7))
        XCTAssertFalse(r.paused)
        XCTAssertEqual(try r.rows().count, 1)
    }

    func testAWindowBelongsToTheDayItStarts() throws {
        // Monday only, 11 PM to 7 AM: Tuesday 6 AM is still inside; Tuesday 11:30 PM is not.
        let rule = timeRule(.dontRecord, days: [2], 23 * 60, 7 * 60)
        let engine = RecordingRuleEngine(rules: [rule], calendar: RuleRig.calendar)
        XCTAssertTrue(engine.verdict(at: RuleRig.date(RuleRig.at(2026, 11, 17, 6))).paused)
        XCTAssertFalse(engine.verdict(at: RuleRig.date(RuleRig.at(2026, 11, 17, 23, 30))).paused)
        XCTAssertFalse(engine.verdict(at: RuleRig.date(RuleRig.at(2026, 11, 16, 6))).paused, "Sunday night was not chosen")
    }

    func testSpringForwardWindowEndingInTheSkippedHourEndsAtThreeAM() throws {
        // 2026-03-08: 2:00 AM EST jumps to 3:00 AM EDT. 1:30 to 2:30 ends at the next valid time, 3:00.
        let engine = RecordingRuleEngine(rules: [timeRule(.dontRecord, 90, 150)], calendar: RuleRig.calendar)
        let inside = RuleRig.date(RuleRig.at(2026, 3, 8, 1, 45))
        XCTAssertTrue(engine.verdict(at: inside).paused)
        let end = try XCTUnwrap(engine.nextFlip(after: inside))
        XCTAssertEqual(end, ISO8601DateFormatter().date(from: "2026-03-08T07:00:00Z"), "3:00 AM EDT")
        XCTAssertEqual(end.timeIntervalSince(ISO8601DateFormatter().date(from: "2026-03-08T06:30:00Z")!), 30 * 60, "30 real minutes")
    }

    func testFallBackRepeatedHourUsesTheFirstOccurrenceAndNightRuleSpansNineHours() throws {
        // 2026-11-01: 2:00 AM EDT falls back to 1:00 AM EST. 0:30 to 1:30 ends at the first 1:30 (EDT).
        let short = RecordingRuleEngine(rules: [timeRule(.dontRecord, 30, 90)], calendar: RuleRig.calendar)
        let iso = ISO8601DateFormatter()
        XCTAssertTrue(short.verdict(at: iso.date(from: "2026-11-01T05:15:00Z")!).paused, "1:15 AM EDT")
        XCTAssertFalse(short.verdict(at: iso.date(from: "2026-11-01T06:15:00Z")!).paused, "1:15 AM EST, the repeat")
        // Saturday 11 PM EDT to Sunday 7 AM EST is nine real hours.
        let night = RecordingRuleEngine(rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)], calendar: RuleRig.calendar)
        let start = iso.date(from: "2026-11-01T03:00:00Z")!
        XCTAssertTrue(night.verdict(at: start).paused)
        XCTAssertEqual(night.nextFlip(after: start), iso.date(from: "2026-11-01T12:00:00Z"))
        XCTAssertTrue(night.verdict(at: iso.date(from: "2026-11-01T11:30:00Z")!).paused, "6:30 AM EST")
    }

    func testDSTNightRuleRunsLiveThroughTheChange() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 10, 31, 22), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        r.run(to: RuleRig.at(2026, 10, 31, 23))
        XCTAssertTrue(r.paused)
        r.run(to: RuleRig.at(2026, 11, 1, 6, 59))
        XCTAssertTrue(r.paused)
        r.run(to: RuleRig.at(2026, 11, 1, 7))
        XCTAssertFalse(r.paused)
        let row = try XCTUnwrap(r.rows().last)
        XCTAssertEqual((row.resumedAt ?? 0) - row.start, 9 * 3_600_000)
    }

    // MARK: manual pause and resume against boundaries

    func testManualPauseHoldsUntilTheNextBoundaryThenTheRuleTakesOver() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [timeRule(.recordOnly, days: Set(2...6), 9 * 60, 17 * 60)])
        XCTAssertFalse(r.paused)
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))
        XCTAssertNil(r.reason, "a manual pause shows no rule reason")
        r.run(to: RuleRig.at(2026, 11, 16, 16, 59))
        XCTAssertTrue(r.paused, "the hourly timer never ends the owner's pause")
        r.run(to: RuleRig.at(2026, 11, 16, 17))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until Tue 9:00 AM", "the rule took the pause over at 5 PM")
        let rows = try r.rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].resumedAt, RuleRig.at(2026, 11, 16, 17))
        r.run(to: RuleRig.at(2026, 11, 17, 9))
        XCTAssertFalse(r.paused)
    }

    /// Codex review: a rule boundary hands an app pause over and later resumes it, so the pendant's battery
    /// notification (a suspended app's only regular wake) stays on through it, as for a timed pause.
    func testAnAppPauseWithARuleAheadKeepsThePendantWake() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [timeRule(.recordOnly, days: Set(2...6), 9 * 60, 17 * 60)])
        r.transport.emit(.characteristics([OmiGATT.audioData], primary: true))
        r.transport.emit(.subscribed(OmiGATT.audioData))
        r.transport.emit(.characteristics([OmiGATT.battery], primary: false))
        let on = "subscribe:\(OmiGATT.battery)", off = "unsubscribe:\(OmiGATT.battery)"
        let battery = { r.transport.commands.filter { $0 == on || $0 == off } }
        XCTAssertEqual(battery(), [on])
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))
        r.run(to: RuleRig.at(2026, 11, 16, 11))
        XCTAssertEqual(battery(), [on], "the 5 PM boundary takes the pause over; the 9 AM one resumes")
        r.run(to: RuleRig.at(2026, 11, 17, 9))
        XCTAssertFalse(r.paused)
        XCTAssertEqual(battery(), [on])
    }

    /// Release review of #481: a rule edge that would end this pause keeps the pendant wake. Since #832, firmware without
    /// custody (this rig, like 3.0.21) keeps the wake through any pause, so a When rule that only bookmarks keeps it too.
    func testARuleEdgeDuringAPauseKeepsThePendantWakeOnOlderFirmware() throws {
        let noon = RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 12 * 60, end: 12 * 60 + 30)), moment: .starts)
        let on = "subscribe:\(OmiGATT.battery)", off = "unsubscribe:\(OmiGATT.battery)"
        for (actions, ends) in [([RuleAction.bookmark], false), ([RuleAction.start], true)] {
            let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [RecordingRule(trigger: noon, actions: actions)])
            r.transport.emit(.characteristics([OmiGATT.audioData], primary: true))
            r.transport.emit(.subscribed(OmiGATT.audioData))
            r.transport.emit(.characteristics([OmiGATT.battery], primary: false))
            let battery = { r.transport.commands.filter { $0 == on || $0 == off } }
            XCTAssertEqual(battery(), [on], "\(actions)")
            XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))
            XCTAssertEqual(battery(), [on], "\(actions)")
            r.run(to: RuleRig.at(2026, 11, 16, 12, 1))
            XCTAssertEqual(r.paused, !ends, "\(actions)")
        }
    }

    func testManualResumeOfARulePauseWinsUntilTheNextBoundary() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 23, 30), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.session.resume(source: .app))
        r.run(to: RuleRig.at(2026, 11, 17, 3))
        XCTAssertFalse(r.paused, "the rule does not re-pause before its next boundary")
        r.run(to: RuleRig.at(2026, 11, 17, 7))
        XCTAssertFalse(r.paused)
        r.run(to: RuleRig.at(2026, 11, 17, 23))
        XCTAssertTrue(r.paused, "the next night the rule applies again")
    }

    func testManualPauseAcrossABoundaryThatAgreesIsReplacedAndEndsAtTheFollowingBoundary() throws {
        // Paused by hand at 10 PM; the 11 PM boundary also says pause; the 7 AM boundary resumes.
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 22), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        XCTAssertTrue(r.session.pause(source: .app, length: .fourHours))
        r.run(to: RuleRig.at(2026, 11, 16, 23))
        XCTAssertNotNil(r.reason)
        r.run(to: RuleRig.at(2026, 11, 17, 7))
        XCTAssertFalse(r.paused)
    }

    func testAddingARuleThatAgreesLeavesAManualPauseAlone() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 12))
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))
        r.edit { r.store.save(timeRule(.dontRecord, 23 * 60, 7 * 60)) }
        XCTAssertTrue(r.paused, "the rule says record, but its first verdict is not a boundary")
        r.run(to: RuleRig.at(2026, 11, 16, 23))
        XCTAssertNotNil(r.reason, "at the boundary the rule owns the pause")
    }

    // MARK: sleeping through boundaries

    func testMissedBoundariesAreReplayedAtTheirOwnTimes() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 22), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        r.sleep(to: RuleRig.at(2026, 11, 17, 8))
        XCTAssertFalse(r.paused)
        let row = try XCTUnwrap(r.rows().last)
        XCTAssertEqual(row.start, RuleRig.at(2026, 11, 16, 23))
        XCTAssertEqual(row.resumedAt, RuleRig.at(2026, 11, 17, 7))
        XCTAssertTrue(r.pauses.dropsRingRecord(stampedAt: RuleRig.at(2026, 11, 17, 3)), "pendant audio from the night is discarded on sync")
        XCTAssertFalse(r.pauses.dropsRingRecord(stampedAt: RuleRig.at(2026, 11, 17, 7, 30)))
    }

    func testSleepingIntoAWindowOpensThePauseAtTheBoundary() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 22), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        r.sleep(to: RuleRig.at(2026, 11, 17, 1))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.rows().last?.start, RuleRig.at(2026, 11, 16, 23))
    }

    // MARK: calendar rules

    func testDontRecordStudioCalendarWithLeadAndTail() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 13), rules: [calendarRule(.dontRecord, calendars: ["doc"], lead: 5, tail: 10)])
        r.events.change([event("a", "Pottery class", RuleRig.at(2026, 11, 16, 14), RuleRig.at(2026, 11, 16, 15)),
                         event("b", calendar: "work", "Standup", RuleRig.at(2026, 11, 16, 16), RuleRig.at(2026, 11, 16, 17))])
        r.run(to: RuleRig.at(2026, 11, 16, 13, 54))
        XCTAssertFalse(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 13, 55))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until 3:10 PM")
        r.run(to: RuleRig.at(2026, 11, 16, 15, 10))
        XCTAssertFalse(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 16, 30))
        XCTAssertFalse(r.paused, "another calendar's event never matches")
    }

    func testRecordOnlyMeetingEventsMatchTheTitleWord() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 9), rules: [calendarRule(.recordOnly, word: "meeting", lead: 2, tail: 3)])
        r.events.change([event("m", calendar: "work", "Team MEETING", RuleRig.at(2026, 11, 16, 10), RuleRig.at(2026, 11, 16, 11)),
                         event("l", calendar: "work", "Lunch", RuleRig.at(2026, 11, 16, 12), RuleRig.at(2026, 11, 16, 13))])
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until 9:58 AM")
        r.run(to: RuleRig.at(2026, 11, 16, 9, 58))
        XCTAssertFalse(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 11, 3))
        XCTAssertTrue(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 12, 30))
        XCTAssertTrue(r.paused, "Lunch has no matching word")
    }

    func testOverlappingEventsMakeOnePause() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 13), rules: [calendarRule(.dontRecord, calendars: ["doc"])])
        r.events.change([event("a", "One", RuleRig.at(2026, 11, 16, 14), RuleRig.at(2026, 11, 16, 15)),
                         event("b", "Two", RuleRig.at(2026, 11, 16, 14, 30), RuleRig.at(2026, 11, 16, 16))])
        r.run(to: RuleRig.at(2026, 11, 16, 14))
        XCTAssertEqual(r.reasonText(), "Paused until 4:00 PM")
        r.run(to: RuleRig.at(2026, 11, 16, 15, 30))
        XCTAssertTrue(r.paused, "the first event's end is not a boundary while the second runs")
        r.run(to: RuleRig.at(2026, 11, 16, 16))
        XCTAssertFalse(r.paused)
        XCTAssertEqual(try r.rows().count, 1)
    }

    func testEventMovedOrDeletedWhilePausedResumesAtOnce() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 14, 10), rules: [calendarRule(.dontRecord, calendars: ["doc"])])
        r.events.change([event("a", "Pottery class", RuleRig.at(2026, 11, 16, 14), RuleRig.at(2026, 11, 16, 15))])
        XCTAssertTrue(r.paused)
        r.run(to: RuleRig.at(2026, 11, 16, 14, 20))
        r.events.change([event("a", "Pottery class", RuleRig.at(2026, 11, 16, 16), RuleRig.at(2026, 11, 16, 17))])
        XCTAssertFalse(r.paused, "moved later: recording resumes on EKEventStoreChanged")
        XCTAssertEqual(try r.rows().last?.resumedAt, RuleRig.at(2026, 11, 16, 14, 20))
        r.run(to: RuleRig.at(2026, 11, 16, 16, 5))
        XCTAssertTrue(r.paused, "the moved event still pauses at its new time")
        r.events.change([])
        XCTAssertFalse(r.paused, "deleted: recording resumes")
    }

    func testEventMovedOntoNowWhileRecordingPausesAtOnce() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [calendarRule(.dontRecord, calendars: ["doc"])])
        r.events.change([event("a", "Pottery class", RuleRig.at(2026, 11, 16, 15), RuleRig.at(2026, 11, 16, 16))])
        XCTAssertFalse(r.paused)
        r.events.change([event("a", "Pottery class", RuleRig.at(2026, 11, 16, 9, 30), RuleRig.at(2026, 11, 16, 10, 30))])
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until 10:30 AM")
    }

    func testAllDayAndUnauthorizedCalendarsNeverMatch() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [calendarRule(.dontRecord)])
        r.events.change([event("d", "Holiday", RuleRig.at(2026, 11, 16, 0), RuleRig.at(2026, 11, 17, 0), allDay: true)])
        XCTAssertFalse(r.paused)
        r.events.authorized = false
        r.events.change([event("x", "Pottery class", RuleRig.at(2026, 11, 16, 9), RuleRig.at(2026, 11, 16, 11))])
        XCTAssertFalse(r.paused, "no calendar access: calendar rules never match")
    }

    // BLZ2: a meeting the organizer cancelled, or one the owner declined, is not a meeting they are in.

    func testRecordOnlyMeetingsSkipsCancelledAndDeclinedMeetings() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 9), rules: [calendarRule(.recordOnly, word: "meeting")])
        r.events.change([event("c", calendar: "work", "Team meeting", RuleRig.at(2026, 11, 16, 10), RuleRig.at(2026, 11, 16, 11), cancelled: true),
                         event("d", calendar: "work", "Design meeting", RuleRig.at(2026, 11, 16, 12), RuleRig.at(2026, 11, 16, 13), declined: true),
                         event("p", calendar: "work", "Planning meeting", RuleRig.at(2026, 11, 16, 14), RuleRig.at(2026, 11, 16, 15))])
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused until 2:00 PM", "the next meeting he is in is the planning meeting")
        r.run(to: RuleRig.at(2026, 11, 16, 10, 30))
        XCTAssertTrue(r.paused, "cancelled: no recording")
        r.run(to: RuleRig.at(2026, 11, 16, 12, 30))
        XCTAssertTrue(r.paused, "declined: no recording")
        r.run(to: RuleRig.at(2026, 11, 16, 14))
        XCTAssertFalse(r.paused, "an accepted meeting still records")
        r.run(to: RuleRig.at(2026, 11, 16, 15))
        XCTAssertTrue(r.paused)
    }

    func testDontRecordCalendarIgnoresCancelledAndDeclinedEvents() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 13), rules: [calendarRule(.dontRecord, calendars: ["doc"], lead: 5, tail: 10)])
        r.events.change([event("c", "Pottery class", RuleRig.at(2026, 11, 16, 14), RuleRig.at(2026, 11, 16, 15), cancelled: true),
                         event("d", "Drawing class", RuleRig.at(2026, 11, 16, 16), RuleRig.at(2026, 11, 16, 17), declined: true)])
        r.run(to: RuleRig.at(2026, 11, 16, 14, 30))
        XCTAssertFalse(r.paused, "a cancelled class does not pause recording")
        r.run(to: RuleRig.at(2026, 11, 16, 16, 30))
        XCTAssertFalse(r.paused, "a declined one does not either")
        XCTAssertEqual(try r.rows().count, 0)
    }

    func testMeetingCancelledWhileRecordingStopsAtOnce() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10, 10), rules: [calendarRule(.recordOnly, word: "meeting")])
        r.events.change([event("m", calendar: "work", "Team meeting", RuleRig.at(2026, 11, 16, 10), RuleRig.at(2026, 11, 16, 11))])
        XCTAssertFalse(r.paused)
        r.events.change([event("m", calendar: "work", "Team meeting", RuleRig.at(2026, 11, 16, 10), RuleRig.at(2026, 11, 16, 11), cancelled: true)])
        XCTAssertTrue(r.paused, "cancelled mid-meeting: recording stops on EKEventStoreChanged")
    }

    func testCancelledAndDeclinedEventsMakeNoWindowInTheEngine() {
        let at = RuleRig.date(RuleRig.at(2026, 11, 16, 10, 30))
        func paused(_ event: RuleCalendarEvent) -> Bool {
            RecordingRuleEngine(rules: [calendarRule(.dontRecord)], events: [event], calendar: RuleRig.calendar).verdict(at: at).paused
        }
        let start = RuleRig.at(2026, 11, 16, 10), end = RuleRig.at(2026, 11, 16, 11)
        XCTAssertTrue(paused(event("a", "Call", start, end)))
        XCTAssertFalse(paused(event("c", "Call", start, end, cancelled: true)))
        XCTAssertFalse(paused(event("d", "Call", start, end, declined: true)))
    }

    // MARK: place rules

    func testDontRecordAtHomeEnterAndExit() throws {
        let home = placeRule(.dontRecord, "Home")
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 18), rules: [home])
        XCTAssertEqual(r.places.watched[home.id]?.name, "Home")
        XCTAssertFalse(r.paused)
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused: Home")
        r.run(to: RuleRig.at(2026, 11, 16, 20))
        XCTAssertTrue(r.paused)
        r.places.send(home.id, inside: false)
        XCTAssertFalse(r.paused)
    }

    func testRecordOnlyAtOfficeSaysOutside() throws {
        let office = placeRule(.recordOnly, "Office")
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 8), rules: [office])
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused: outside Office")
        r.places.send(office.id, inside: true)
        XCTAssertFalse(r.paused)
    }

    func testDeletingOrDisablingARuleEndsItsPauseAndStopsWatching() throws {
        let home = placeRule(.dontRecord, "Home")
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 18), rules: [home, timeRule(.dontRecord, 23 * 60, 7 * 60)])
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.paused)
        r.edit { r.store.setEnabled(home.id, false) }
        XCTAssertFalse(r.paused)
        XCTAssertTrue(r.places.watched.isEmpty)
        r.edit { r.store.setEnabled(home.id, true) }
        XCTAssertFalse(r.paused, "inside state was dropped with the watch; the monitor reports again")
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.paused)
        r.edit { r.store.rules.forEach { r.store.delete($0.id) } }
        XCTAssertFalse(r.paused)
    }

    // MARK: precedence

    func testDontRecordBeatsRecordOnly() throws {
        let home = placeRule(.dontRecord, "Home")
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 10), rules: [timeRule(.recordOnly, days: Set(2...6), 9 * 60, 17 * 60), home])
        XCTAssertFalse(r.paused)
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.reasonText(), "Paused: Home")
        r.places.send(home.id, inside: false)
        XCTAssertFalse(r.paused)
    }

    func testManualResumeAtHomeHoldsUntilLeaving() throws {
        let home = placeRule(.dontRecord, "Home")
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 18), rules: [home])
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.session.resume(source: .control))
        r.run(to: RuleRig.at(2026, 11, 16, 21))
        XCTAssertFalse(r.paused)
        r.places.send(home.id, inside: false)
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.paused, "coming home again is a new boundary")
    }

    func testTheStateSurvivesARelaunch() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 23, 30), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        XCTAssertTrue(r.session.resume(source: .app))
        let again = RecordingRuleController(store: RecordingRuleStore(defaults: r.defaults), target: r.session, calendarSource: r.events,
                                            places: r.places, scheduler: r.clock, defaults: r.defaults, calendar: { RuleRig.calendar })
        r.session.rules = again
        again.start()
        XCTAssertFalse(r.paused, "the owner's resume still holds after a relaunch")
        XCTAssertTrue(again.overrideActive)
    }

    // MARK: the chip and the sheet

    func testChipAndSheetShowTheReason() {
        let chip = PendantPresentation.live(connected: true, secondsSinceLastAudio: 1, battery: 80, paused: true, pauseReason: "Paused: Home")
        XCTAssertEqual(chip.text, "Paused")
        XCTAssertEqual(chip.accessibilityLabel, "Pendant, paused: Home, battery 80 percent")
        XCTAssertEqual(PendantPresentation.live(connected: true, secondsSinceLastAudio: 1, battery: nil, paused: true).accessibilityLabel, "Pendant, paused")
        let now = RuleRig.at(2026, 11, 16, 23)
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: nil, lastPacket: nil, storageStatus: "", warning: nil,
                                       pause: .pausedUntilResumed, pauseLength: .oneHour, pauseOutcome: nil, now: now)
        XCTAssertEqual(model.untilText(), "Until you resume")
        model.ruleReason = .at("Home")
        XCTAssertEqual(model.untilText(), "Home")
        model.ruleReason = .until(RuleRig.date(RuleRig.at(2026, 11, 17, 7)))
        XCTAssertEqual(model.untilText(calendar: RuleRig.calendar, locale: Locale(identifier: "en_US"))?.replacingOccurrences(of: "\u{202F}", with: " "),
                       "Until Tue 7:00 AM")
    }

    func testRuleNames() {
        XCTAssertEqual(timeRule(.recordOnly, days: Set(2...6), 9 * 60, 17 * 60).name(locale: Locale(identifier: "en_US")).replacingOccurrences(of: "\u{202F}", with: " "), "Weekdays 9 AM–5 PM")
        XCTAssertEqual(timeRule(.dontRecord, 23 * 60, 7 * 60 + 30).name(locale: Locale(identifier: "en_US")).replacingOccurrences(of: "\u{202F}", with: " "),
                       "Every day 11 PM–7:30 AM")
        XCTAssertEqual(calendarRule(.recordOnly, word: "Meeting").name(), "“Meeting” events")
        XCTAssertEqual(placeRule(.dontRecord, "Clay Studio").name(), "Clay Studio")
    }

    func testDiagnosticsSummary() throws {
        let r = try RuleRig(start: RuleRig.at(2026, 11, 16, 23, 30), rules: [timeRule(.dontRecord, 23 * 60, 7 * 60)])
        XCTAssertEqual(r.controller.summary(at: r.clock.now)?.replacingOccurrences(of: "\u{202F}", with: " "), "Paused until Tue 7:00 AM")
        r.session.resume(source: .app)
        XCTAssertEqual(r.controller.summary(at: r.clock.now), "Resumed by you until the next change")
    }

    // MARK: nextFlip early exit

    func testNextFlipMatchesFullFlipsFirstAcrossEdgeCases() {
        let iso = ISO8601DateFormatter()
        let focus = RuleFocus.named("Work")
        let officeID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let officePlace = PlaceRule(name: "Harbor Office", latitude: 40.75, longitude: -73.98, radius: 150)
        let rules: [RecordingRule] = [
            RecordingRule(
                id: officeID,
                trigger: RuleTrigger(thing: .place(officePlace), moment: .while),
                conditions: [.days(Set(2...6)), .timeRange(start: 9 * 60, end: 17 * 60)],
                actions: [.onlyRecord]
            ),
            RecordingRule(
                trigger: RuleTrigger(
                    thing: .calendar(CalendarRule(calendarIDs: ["work"], calendarTitles: [], titleWord: "Sync", leadMinutes: 15, tailMinutes: 10)),
                    moment: .while
                ),
                conditions: [.calendarBusy(calendarIDs: ["doc"], calendarTitles: [])],
                actions: [.onlyRecord]
            ),
            timeRule(.dontRecord, days: [2, 4, 7], 23 * 60, 7 * 60),
            RecordingRule(
                trigger: RuleTrigger(
                    thing: .calendar(CalendarRule(calendarIDs: ["doc"], calendarTitles: [], titleWord: "Clinic", leadMinutes: -5, tailMinutes: 20)),
                    moment: .while
                ),
                conditions: [.calendarEvent(CalendarRule(calendarIDs: ["work"], calendarTitles: [], titleWord: "Review", leadMinutes: 30, tailMinutes: 30)),
                             .focus(focus, on: true)],
                actions: [.dontRecord]
            ),
            RecordingRule(
                trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 10 * 60, end: 11 * 60)), moment: .while),
                actions: [.keepPrivate(.noCloudAI)]
            ),
            RecordingRule(
                trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 12 * 60, end: 13 * 60)), moment: .starts),
                actions: [.bookmark]
            )
        ]
        let events: [RuleCalendarEvent] = [
            event("e1", calendar: "work", "Team Sync", RuleRig.at(2026, 3, 8, 1, 0), RuleRig.at(2026, 3, 8, 2, 0)),
            event("e2", calendar: "doc", "Clinic", RuleRig.at(2026, 3, 8, 1, 30), RuleRig.at(2026, 3, 8, 2, 30)),
            event("e3", calendar: "work", "Design Review", RuleRig.at(2026, 3, 8, 1, 45), RuleRig.at(2026, 3, 8, 3, 30)),
            event("e4", calendar: "work", "Team Sync", RuleRig.at(2026, 11, 1, 0, 30), RuleRig.at(2026, 11, 1, 1, 30)),
            event("e5", calendar: "doc", "Drawing class", RuleRig.at(2026, 11, 1, 0, 0), RuleRig.at(2026, 11, 1, 3, 0)),
            event("e6", calendar: "work", "Sync overlap A", RuleRig.at(2026, 11, 16, 15, 0), RuleRig.at(2026, 11, 16, 16, 0)),
            event("e7", calendar: "work", "Sync overlap B", RuleRig.at(2026, 11, 16, 15, 30), RuleRig.at(2026, 11, 16, 17, 0)),
            event("e8", calendar: "doc", "Busy bridge", RuleRig.at(2026, 11, 16, 14, 50), RuleRig.at(2026, 11, 16, 17, 20))
        ]
        let times: [Date] = [
            iso.date(from: "2026-03-08T06:30:00Z")!, // spring forward
            iso.date(from: "2026-11-01T05:15:00Z")!, // fall back first fold
            iso.date(from: "2026-11-01T06:15:00Z")!, // fall back repeat fold
            RuleRig.date(RuleRig.at(2026, 11, 16, 6, 0)), // overnight lookback
            RuleRig.date(RuleRig.at(2026, 11, 16, 14, 45)), // exact padded start
            RuleRig.date(RuleRig.at(2026, 11, 16, 15, 30)), // overlapping events
            RuleRig.date(RuleRig.at(2026, 11, 16, 17, 10)), // exact padded end
            RuleRig.date(RuleRig.at(2026, 11, 16, 23, 0)) // exact overnight start
        ]
        for signals: [SignalKey: Bool] in [[.place(officeID): false, .focus(focus.id): true], [.place(officeID): true, .focus(focus.id): false]] {
            let engine = RecordingRuleEngine(rules: rules, signals: signals, events: events, calendar: RuleRig.calendar)
            for time in times {
                let expected = engine.flips(after: time, through: time.addingTimeInterval(RecordingRuleEngine.horizon)).first?.0
                XCTAssertEqual(engine.nextFlip(after: time), expected)
                let verdict = engine.verdict(at: time)
                let expectedReason: RulePauseReason?
                if verdict.paused, let cause = verdict.cause {
                    if cause.effect == .dontRecord, let place = cause.place {
                        expectedReason = .at(place.name.isEmpty ? "Place" : place.name)
                    } else if let expected {
                        expectedReason = .until(expected)
                    } else {
                        expectedReason = cause.effect == .dontRecord ? .at(cause.name()) : .outside(cause.name())
                    }
                } else {
                    expectedReason = nil
                }
                XCTAssertEqual(engine.reason(at: time), expectedReason)
            }
        }
        // No-flip case: unconditional blocking rule.
        let blocked = RecordingRuleEngine(
            rules: [RecordingRule(trigger: RuleTrigger(thing: .charging, moment: .while), actions: [.dontRecord]),
                    timeRule(.recordOnly, 9 * 60, 17 * 60)],
            signals: [.charging: true],
            calendar: RuleRig.calendar
        )
        let probe = RuleRig.date(RuleRig.at(2026, 11, 16, 10, 0))
        XCTAssertNil(blocked.nextFlip(after: probe))
        XCTAssertEqual(blocked.flips(after: probe, through: probe.addingTimeInterval(RecordingRuleEngine.horizon)).first?.0, nil)
    }

    func testFirstFlipStopsAtFirstChange() {
        let base = RuleRig.date(RuleRig.at(2026, 11, 16, 9, 0))
        let edges = (1...5).map { base.addingTimeInterval(Double($0) * 600) }
        var visited: [Date] = []
        let flip = RecordingRuleEngine.firstFlip(in: edges, initialPaused: false) { edge in
            visited.append(edge)
            return edge >= edges[1]
        }
        XCTAssertEqual(flip, edges[1])
        XCTAssertEqual(visited, [edges[0], edges[1]])

        var allVisited: [Date] = []
        let none = RecordingRuleEngine.firstFlip(in: edges, initialPaused: true) { edge in
            allVisited.append(edge)
            return true
        }
        XCTAssertNil(none)
        XCTAssertEqual(allVisited, edges)
    }
}

private extension RuleRig {
    struct PauseRow { let id: Int64; let start: UInt64; let resumedAt: UInt64? }
    func rows() throws -> [PauseRow] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,start_time,resumed_at FROM capture_pause ORDER BY id").map {
                PauseRow(id: $0["id"], start: UInt64($0["start_time"] as Int64), resumedAt: ($0["resumed_at"] as Int64?).map(UInt64.init))
            }
        }
    }
}

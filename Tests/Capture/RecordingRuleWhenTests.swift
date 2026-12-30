import XCTest
import GRDB
@testable import Recap

/// RUL-C: When rules fire once at their edge (at a time, an event's start or end, arriving or leaving a place) with
/// the moment actions Start, Stop, Pause For and Bookmark, and Notify When It Runs. The real controller on the real
/// `CaptureSession` and `CapturePauseStore`, as in RecordingRuleTests; fakes for the radio, time, the calendar,
/// places and notifications. Wall times are America/New_York.
final class FakeRuleNotifier: RuleNotifier {
    var posts: [(rule: UUID, at: Date)] = []
    var schedules: [[RuleMomentFiring]] = []
    func post(_ rule: RecordingRule, firedAt date: Date) { posts.append((rule.id, date)) }
    func schedule(_ firings: [RuleMomentFiring]) { schedules.append(firings) }
}

private final class WhenRig {
    static var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/New_York")!; c.locale = Locale(identifier: "en_US"); return c }
    static let device = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    let clock = ManualScheduler()
    let defaults = UserDefaults(suiteName: "RULCTests.\(UUID().uuidString)")!
    let transport = ScriptedTransport()
    let persistence = MemoryPersistence()
    let database: RecapDatabase
    let pauses: CapturePauseStore
    let session: CaptureSession
    let store: RecordingRuleStore
    let events = FakeRuleCalendar()
    let places = FakeRulePlaces()
    let notifier = FakeRuleNotifier()
    var controller: RecordingRuleController

    init(start: UInt64, rules: [RecordingRule] = []) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rulc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        pauses = try CapturePauseStore(database: database)
        clock.now = start
        session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock, preferences: defaults,
                                 appState: { "background" }, pauses: pauses)
        session.start(); transport.emit(.power(true)); session.select(Self.device); transport.emit(.connected(Self.device))
        store = RecordingRuleStore(defaults: defaults)
        for rule in rules { store.save(rule) }
        controller = Self.controller(store: store, session: session, events: events, places: places, clock: clock, defaults: defaults, notifier: notifier)
        session.rules = controller
        controller.start()
    }
    static func controller(store: RecordingRuleStore, session: CaptureSession, events: FakeRuleCalendar, places: FakeRulePlaces,
                           clock: ManualScheduler, defaults: UserDefaults, notifier: FakeRuleNotifier) -> RecordingRuleController {
        RecordingRuleController(store: store, target: session, calendarSource: events, places: places, scheduler: clock, defaults: defaults,
                                notifier: notifier, calendar: { WhenRig.calendar })
    }
    /// A relaunch: a new controller (and store) on the same defaults, session and database.
    func relaunch() {
        controller = Self.controller(store: RecordingRuleStore(defaults: defaults), session: session, events: events, places: places,
                                     clock: clock, defaults: defaults, notifier: notifier)
        session.rules = controller
        controller.start()
    }

    static func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> UInt64 {
        RecordingRuleController.millis(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!)
    }
    static func date(_ millis: UInt64) -> Date { RecordingRuleController.date(millis) }
    func run(to time: UInt64) { precondition(time >= clock.now); clock.advance(time - clock.now) }
    /// The app slept: the clock jumps with no timer firing; then a capture wake arrives.
    func sleep(to time: UInt64) { clock.tasks.removeAll(); clock.now = time; transport.emit(.error("wake")) }
    /// Time passes with no timer and no wake (the app suspended), and nothing evaluates.
    func idle(to time: UInt64) { clock.tasks.removeAll(); clock.now = time }
    var paused: Bool { session.pauseStatus(at: clock.now)?.isPaused == true }
    var reason: RulePauseReason? { controller.reason(at: clock.now) }
    func save(_ rule: RecordingRule) { store.save(rule); controller.rulesChanged() }

    struct PauseRow: Equatable { let start: UInt64; let deadline: UInt64?; let resumedAt: UInt64? }
    func rows() throws -> [PauseRow] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT start_time,end_time,resumed_at FROM capture_pause ORDER BY id").map {
                PauseRow(start: UInt64($0["start_time"] as Int64), deadline: ($0["end_time"] as Int64?).map(UInt64.init),
                         resumedAt: ($0["resumed_at"] as Int64?).map(UInt64.init))
            }
        }
    }
}

private final class FeedbackRuleTarget: RulePauseTarget {
    var pauseFeedback: [Bool] = []
    var endFeedback: [Bool] = []
    private var openPause: CapturePauseInterval?
    func seedPause(at time: UInt64) { openPause = CapturePauseInterval(id: 99, start: time, deadline: nil, resumedAt: nil, source: .app) }
    func rulesOpenPause(at time: UInt64) -> CapturePauseInterval? { openPause }
    func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool) -> Int64? {
        pauseFeedback.append(feedback)
        let id = Int64(pauseFeedback.count)
        openPause = CapturePauseInterval(id: id, start: time, deadline: length.milliseconds.map { time + $0 },
                                         resumedAt: nil, source: .app)
        return id
    }
    func rulesEnd(at time: UInt64, feedback: Bool) -> Bool {
        guard openPause != nil else { return false }
        endFeedback.append(feedback)
        openPause = nil
        return true
    }
    func rulesBookmark(at time: UInt64) -> Bool { false }
}

private let office = PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)
private func when(_ thing: RuleThing, _ moment: RuleMoment, _ actions: [RuleAction], conditions: [RuleCondition] = [], notify: Bool = false) -> RecordingRule {
    RecordingRule(trigger: RuleTrigger(thing: thing, moment: moment), conditions: conditions, actions: actions, notify: notify)
}
/// "At 9 AM" is the start of a 9–10 window; "At 10 AM" (ends) its end.
private func atTime(_ hour: Int, days: Set<Int> = Set(1...7), _ actions: [RuleAction], moment: RuleMoment = .starts, conditions: [RuleCondition] = [], notify: Bool = false) -> RecordingRule {
    let start = moment == .starts ? hour * 60 : (hour - 1) * 60
    return when(.time(TimeWindowRule(weekdays: days, start: start, end: start + 60)), moment, actions, conditions: conditions, notify: notify)
}
private func eventRule(_ moment: RuleMoment, _ actions: [RuleAction], word: String = "", lead: Int = 0, tail: Int = 0, conditions: [RuleCondition] = [], notify: Bool = false) -> RecordingRule {
    when(.calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: word, leadMinutes: lead, tailMinutes: tail)), moment, actions, conditions: conditions, notify: notify)
}
private func event(_ id: String, _ title: String, _ start: UInt64, _ end: UInt64) -> RuleCalendarEvent {
    RuleCalendarEvent(id: id, calendarID: "doc", title: title, start: WhenRig.date(start), end: WhenRig.date(end))
}

final class RecordingRuleWhenTests: XCTestCase {
    func testLateScheduledWhenRuleKeepsLiveFeedback() {
        let start = WhenRig.at(2026, 11, 16, 8)
        let boundary = WhenRig.at(2026, 11, 16, 9)
        let defaults = UserDefaults(suiteName: "RULCLiveFeedback.\(UUID().uuidString)")!
        let store = RecordingRuleStore(defaults: defaults)
        store.save(atTime(9, [.stop]))
        let clock = ManualScheduler()
        clock.now = start
        let target = FeedbackRuleTarget()
        let controller = RecordingRuleController(store: store, target: target, calendarSource: nil, places: nil,
                                                 scheduler: clock, defaults: defaults, calendar: { WhenRig.calendar })
        controller.start()

        let scheduled = clock.tasks.removeFirst()
        XCTAssertEqual(scheduled.0, boundary)
        clock.now = boundary + 1
        scheduled.1()

        XCTAssertEqual(target.pauseFeedback, [true], "a slightly late timer is live, not historical replay")
    }

    func testLateScheduledWhileBoundaryKeepsLiveFeedback() {
        let start = WhenRig.at(2026, 11, 16, 8)
        let boundary = WhenRig.at(2026, 11, 16, 9)
        let defaults = UserDefaults(suiteName: "RULCLiveWhileFeedback.\(UUID().uuidString)")!
        let store = RecordingRuleStore(defaults: defaults)
        store.save(RecordingRule(effect: .dontRecord,
                                 condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 9 * 60, end: 10 * 60))))
        let clock = ManualScheduler()
        clock.now = start
        let target = FeedbackRuleTarget()
        let controller = RecordingRuleController(store: store, target: target, calendarSource: nil, places: nil,
                                                 scheduler: clock, defaults: defaults, calendar: { WhenRig.calendar })
        controller.start()

        let scheduled = clock.tasks.removeFirst()
        XCTAssertEqual(scheduled.0, boundary)
        clock.now = boundary + 1
        scheduled.1()

        XCTAssertEqual(target.pauseFeedback, [true], "a late While boundary still gives current feedback")
    }

    func testCaptureWakeAtScheduledBoundaryKeepsLiveFeedbackAndInvalidatesTimer() {
        let start = WhenRig.at(2026, 11, 16, 8), boundary = WhenRig.at(2026, 11, 16, 9)
        let defaults = UserDefaults(suiteName: "RULCStreamingFeedback.\(UUID().uuidString)")!
        let store = RecordingRuleStore(defaults: defaults)
        store.save(atTime(9, [.stop]))
        let clock = ManualScheduler(); clock.now = start
        let target = FeedbackRuleTarget()
        let controller = RecordingRuleController(store: store, target: target, calendarSource: nil, places: nil,
                                                 scheduler: clock, defaults: defaults, calendar: { WhenRig.calendar })
        controller.start()
        clock.now = boundary
        controller.check(boundary) // CaptureSession.receive() uses this path while audio streams.
        XCTAssertEqual(target.pauseFeedback, [true])
        clock.advance(1)
        XCTAssertEqual(target.pauseFeedback, [true], "the stale timer must not buzz a second time")
    }

    func testRuleHandoverProducesOneFeedback() {
        let start = WhenRig.at(2026, 11, 16, 8)
        let boundary = WhenRig.at(2026, 11, 16, 9)
        let defaults = UserDefaults(suiteName: "RULCHandover.\(UUID().uuidString)")!
        let store = RecordingRuleStore(defaults: defaults)
        store.save(RecordingRule(effect: .dontRecord,
                                 condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 9 * 60, end: 10 * 60))))
        let target = FeedbackRuleTarget(); target.seedPause(at: start)
        let clock = ManualScheduler(); clock.now = start
        let controller = RecordingRuleController(store: store, target: target, calendarSource: nil, places: nil,
                                                 scheduler: clock, defaults: defaults, calendar: { WhenRig.calendar })
        controller.start()

        let scheduled = clock.tasks.removeFirst()
        XCTAssertEqual(scheduled.0, boundary)
        clock.now = boundary
        scheduled.1()

        XCTAssertEqual(target.endFeedback, [false])
        XCTAssertEqual(target.pauseFeedback, [true], "handover closes silently and buzzes for the new state once")
    }

    func testDisconnectWhilePendantChargingKeepsPauseAndReconnectAddsNoHistory() throws {
        let whileRule = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord])
        let starts = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .starts), actions: [.bookmark])
        let ends = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .ends), actions: [.bookmark])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [whileRule, starts, ends])

        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused)
        let history = r.controller.log.entries
        r.transport.emit(.disconnected("range", requested: false))
        XCTAssertTrue(r.paused, "losing Bluetooth is not evidence that the pendant left its charger")

        r.transport.emit(.connected(WhenRig.device))
        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.controller.log.entries, history, "reconnect while still docked adds no Resumed/Paused pair")
        XCTAssertEqual(r.persistence.bookmarks, [], "reconnect while still docked is not a charging edge")

        r.controller.signal(.pendantCharging, false)
        XCTAssertFalse(r.paused, "an off-charger report ends the charging pause")
        XCTAssertEqual(r.persistence.bookmarks.count, 1, "leaving the dock remains a real charging edge")
    }

    func testForgetClearsChargingKnowledgeAndRepairingDockedPendantPausesAgain() throws {
        let whileRule = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord])
        let starts = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .starts), actions: [.bookmark])
        let ends = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .ends), actions: [.bookmark])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [whileRule, starts, ends])

        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused)
        r.session.forget()
        XCTAssertFalse(r.paused, "forget ends the charging pause")
        XCTAssertEqual(r.persistence.bookmarks, [], "forget is not a physical Off Charger edge")

        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused, "a repaired pendant still on its charger must pause immediately")
        XCTAssertEqual(r.persistence.bookmarks, [], "the first report after repair is an initial observation")
    }

    func testRelaunchClearsRestoredChargingBeforeInitialEvaluation() throws {
        let whileRule = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .while), actions: [.dontRecord])
        let ends = RecordingRule(trigger: RuleTrigger(thing: .pendantCharging, moment: .ends), actions: [.bookmark])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [whileRule, ends])

        r.controller.signal(.pendantCharging, true)
        XCTAssertTrue(r.paused)
        r.relaunch()

        XCTAssertFalse(r.paused, "restored charging state must not pause capture before Bluetooth reconnects")
        XCTAssertEqual(r.persistence.bookmarks, [], "launch cleanup is not a physical off-charger edge")
        r.controller.signal(.pendantCharging, false)
        XCTAssertEqual(r.persistence.bookmarks, [], "the first report after launch is an initial observation")
    }

    func testPendantConnectionIgnoresShortDropsAndFiresAfterTheGrace() throws {
        let connects = RecordingRule(trigger: RuleTrigger(thing: .pendantConnected, moment: .starts), actions: [.bookmark])
        let disconnects = RecordingRule(trigger: RuleTrigger(thing: .pendantConnected, moment: .ends), actions: [.bookmark])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [connects, disconnects])
        // The rig connected before the controller existed; the next connect is where things stand, not an edge.
        r.transport.emit(.disconnected("range", requested: false))
        r.clock.advance(30_000)
        r.transport.emit(.connected(WhenRig.device))
        r.clock.advance(UInt64(CaptureSession.pendantLinkGrace * 1000) + 60_000)
        XCTAssertEqual(r.persistence.bookmarks, [], "a 30-second blip and the first report are not edges")

        r.transport.emit(.disconnected("range", requested: false))
        r.clock.advance(UInt64(CaptureSession.pendantLinkGrace * 1000) - 1_000)
        XCTAssertEqual(r.persistence.bookmarks, [], "still inside the grace")
        r.clock.advance(2_000)
        XCTAssertEqual(r.persistence.bookmarks.count, 1, "away past the grace is Disconnects")
        r.transport.emit(.connected(WhenRig.device))
        XCTAssertEqual(r.persistence.bookmarks.count, 2, "coming back after a real drop is Connects")
    }

    func testFocusFilterReportsAreEdgesAndOneFocusAtATime() throws {
        let work = RuleFocus.named("Work"), sleep = RuleFocus.named("Sleep")
        let workOn = RecordingRule(trigger: RuleTrigger(thing: .focus(work), moment: .starts), actions: [.bookmark])
        let whileSleep = RecordingRule(trigger: RuleTrigger(thing: .focus(sleep), moment: .while), actions: [.dontRecord])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [workOn, whileSleep])
        // iOS runs the filter only when a Focus changes, so even the first report is an edge.
        r.controller.focusChanged(to: " work ")
        XCTAssertEqual(r.persistence.bookmarks.count, 1, "Work turning on fires Turns On")
        XCTAssertFalse(r.paused)
        r.controller.focusChanged(to: "work")
        XCTAssertEqual(r.persistence.bookmarks.count, 1, "a repeat report is not a change")
        // Straight from Work to Sleep: Work is off, Sleep is on.
        r.clock.advance(60_000)
        r.controller.focusChanged(to: sleep.id)
        XCTAssertTrue(r.paused, "While Sleep is on")
        XCTAssertEqual(r.controller.currentState.signals[.focus(work.id)], nil)
        r.clock.advance(60_000)
        r.controller.focusChanged(to: nil)
        XCTAssertFalse(r.paused, "the Focus turned off")
        XCTAssertTrue(r.controller.currentState.signals.filter { $0.key.rawValue.hasPrefix("focus:") }.isEmpty)
        r.clock.advance(60_000)
        r.controller.focusChanged(to: work.id)
        XCTAssertEqual(r.persistence.bookmarks.count, 2, "Work on again")
    }

    func testFocusFilterOffersStandardAndRoutineNamesOnce() {
        let own = RecordingRule(trigger: RuleTrigger(thing: .focus(.named("Pottery Prep")), moment: .while), conditions: [.focus(.named("work"), on: true)],
                                actions: [.dontRecord])
        let names = FocusNameQuery.all(rules: [own]).map(\.name)
        XCTAssertEqual(names, RuleFocus.standardNames + ["Pottery Prep"])
    }

    func testPendantBatteryCrossesItsLineWithHeadroom() throws {
        let whileLow = RecordingRule(trigger: RuleTrigger(thing: .pendantBattery(below: 20), moment: .while), actions: [.dontRecord])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [whileLow])
        r.controller.pendantBattery(25)
        XCTAssertFalse(r.paused)
        r.controller.pendantBattery(19)
        XCTAssertTrue(r.paused, "below the line")
        r.controller.pendantBattery(21)
        XCTAssertTrue(r.paused, "hovering just over the line stays below")
        r.controller.pendantBattery(20 + RecordingRuleController.batteryHeadroom)
        XCTAssertFalse(r.paused, "back above with headroom")
    }

    // 2026-11-16 is a Monday.

    func testMergedReplayLogsWhileFlipsAndInterleavesMomentActionsIncludingTies() throws {
        let stretch = RecordingRule(effect: .dontRecord, condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 9 * 60, end: 10 * 60)))
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [stretch, atTime(9, [.start]), atTime(11, [.stop])])
        r.sleep(to: WhenRig.at(2026, 11, 16, 12))
        XCTAssertEqual(try r.rows(), [
            .init(start: WhenRig.at(2026, 11, 16, 9), deadline: nil, resumedAt: WhenRig.at(2026, 11, 16, 9)),
            .init(start: WhenRig.at(2026, 11, 16, 11), deadline: nil, resumedAt: nil)
        ], "the While flip pauses first at 9; the tied Start resumes; the later Stop holds")
        XCTAssertTrue(r.paused)
        XCTAssertEqual(r.controller.log.entries.map(\.kind), [.paused, .skipped, .recording, .paused])
        XCTAssertEqual(r.controller.log.entries.map(\.time), [WhenRig.at(2026, 11, 16, 11), WhenRig.at(2026, 11, 16, 10),
                                                               WhenRig.at(2026, 11, 16, 9), WhenRig.at(2026, 11, 16, 9)])
        XCTAssertEqual(r.controller.log.entries.map(\.ruleID), [r.store.rules[2].id, stretch.id, r.store.rules[1].id, stretch.id])
    }

    func testMergedCurrentEdgeLogsFlipBeforeTiedMomentWins() throws {
        let stretch = RecordingRule(effect: .dontRecord, condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 9 * 60, end: 10 * 60)))
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [stretch, atTime(9, [.start])])
        r.run(to: WhenRig.at(2026, 11, 16, 9))
        XCTAssertFalse(r.paused)
        XCTAssertEqual(r.controller.log.entries.map(\.kind), [.recording, .paused])
        XCTAssertEqual(r.controller.log.entries.last?.ruleID, stretch.id)
        XCTAssertEqual(try r.rows().first?.resumedAt, WhenRig.at(2026, 11, 16, 9))
    }

    func testMergedStateRoundTripKeepsProcessingAndMomentFields() throws {
        var state = RecordingRuleState()
        let id = UUID()
        state.lastEvaluated = 1; state.lastFlip = 2; state.lastManual = 3; state.lastPaused = true
        state.owned = [4]; state.signals = [.carPlay: true]
        state.processingMatches = [id.uuidString: true]; state.processingLastEvaluated = 5
        state.seen = [.carPlay]; state.armed = [id: 6]; state.momentPause = .init(id: 7, rule: id)
        XCTAssertEqual(try JSONDecoder().decode(RecordingRuleState.self, from: JSONEncoder().encode(state)), state)
    }

    // MARK: each edge

    func testAtATimeFiresOnceAtTheEdgeEachDay() throws {
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [atTime(9, [.bookmark])])
        r.run(to: WhenRig.at(2026, 11, 16, 8, 59))
        XCTAssertEqual(r.persistence.bookmarks, [])
        r.run(to: WhenRig.at(2026, 11, 16, 9))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 9)], "fires at 9:00 on the dot")
        XCTAssertEqual(r.persistence.bookmarkLabels, ["Rule"])
        r.run(to: WhenRig.at(2026, 11, 16, 23))
        XCTAssertEqual(r.persistence.bookmarks.count, 1, "once, not again while the window lasts")
        r.run(to: WhenRig.at(2026, 11, 17, 9, 30))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 9), WhenRig.at(2026, 11, 17, 9)])
        XCTAssertFalse(r.paused, "Bookmark never touches recording")
        XCTAssertNil(r.controller.currentState.lastManual, "Bookmark alone is not a manual action")
    }

    /// Silent Notification and the buzz choices are not a Boolean `notify`; none of them may re-arm the rule on
    /// every evaluation and so swallow its due firing.
    func testNoDeliveryChoiceContinuouslyRearmsTheRule() throws {
        for delivery in RuleDelivery.allCases {
            var rule = atTime(9, [.bookmark])
            rule.delivery = delivery
            let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [rule])

            r.run(to: WhenRig.at(2026, 11, 16, 9))

            XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 9)], "\(delivery)")
            XCTAssertEqual(r.controller.log.entries.first?.kind, .bookmarked, "\(delivery)")
            XCTAssertEqual(r.controller.log.entries.first?.ruleID, rule.id, "\(delivery)")
        }
    }

    /// The editor offers a Let Me Know choice only when the rule's run gives that feedback: a choice the engine
    /// ignores (the pendant buzzes, a While rule's notification) stays out of the build until it is wired.
    func testEveryOfferedLetMeKnowChoiceGivesFeedbackWhenTheRuleRuns() throws {
        for moment in RuleMoment.allCases {
            for delivery in RuleDelivery.offered(for: moment) {
                var rule = when(.place(office), moment, moment == .while ? [.dontRecord] : [.bookmark])
                rule.delivery = delivery
                let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [rule])
                let arrives = moment != .ends
                r.places.send(rule.id, inside: !arrives)
                r.places.send(rule.id, inside: arrives)

                XCTAssertEqual(r.notifier.posts.map(\.rule), delivery == .quietly ? [] : [rule.id], "\(moment) \(delivery)")
            }
        }
    }

    func testAtTheEndOfAWindowStopsUntilResumed() throws {
        let rule = atTime(17, days: Set(2...6), [.stop], moment: .ends)
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 16), rules: [rule])
        r.run(to: WhenRig.at(2026, 11, 16, 17))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.rows(), [.init(start: WhenRig.at(2026, 11, 16, 17), deadline: nil, resumedAt: nil)])
        XCTAssertEqual(r.reason, .at(rule.name()), "the chip names the rule")
        XCTAssertEqual(r.controller.log.entries.first?.kind, .paused)
        XCTAssertEqual(r.controller.log.entries.first?.what, "Paused")
        r.run(to: WhenRig.at(2026, 11, 17, 12))
        XCTAssertTrue(r.paused, "Stop holds until resumed")
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertFalse(r.paused)
    }

    func testWhenHistoryOmitsStopThatDoesNotChangeAnExistingIndefinitePause() throws {
        let rule = atTime(9, [.stop])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [rule])
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))

        r.run(to: WhenRig.at(2026, 11, 16, 9))

        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.controller.log.entries.isEmpty, "a When run writes History only when it actually changes something")
    }

    func testWhenHistoryOmitsPauseForThatDoesNotChangeAnExistingIndefinitePause() throws {
        let rule = atTime(9, [.pauseFor(CapturePauseLength.oneHour.rawValue)])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [rule])
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))

        r.run(to: WhenRig.at(2026, 11, 16, 9))

        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.controller.log.entries.isEmpty, "an already-paused capture makes Pause For a no-op")
    }

    func testWhenHistoryOmitsStartThatDoesNotChangeAnything() throws {
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [atTime(9, [.start])])

        r.run(to: WhenRig.at(2026, 11, 16, 9))

        XCTAssertFalse(r.paused)
        XCTAssertTrue(r.controller.log.entries.isEmpty, "a When run that changes nothing has no History entry")
    }

    func testCalendarStartsPausesForAndEndsStarts() throws {
        let starts = eventRule(.starts, [.pauseFor(CapturePauseLength.fifteenMinutes.rawValue)], word: "Pottery", lead: 5)
        let ends = eventRule(.ends, [.start, .bookmark], word: "Pottery", tail: 10)
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 9), rules: [starts, ends])
        r.events.change([event("d", "Pottery class", WhenRig.at(2026, 11, 16, 10), WhenRig.at(2026, 11, 16, 11)),
                         event("m", "Meeting", WhenRig.at(2026, 11, 16, 12), WhenRig.at(2026, 11, 16, 13))])
        r.run(to: WhenRig.at(2026, 11, 16, 9, 55))
        XCTAssertTrue(r.paused, "starts, five minutes early")
        XCTAssertEqual(try r.rows(), [.init(start: WhenRig.at(2026, 11, 16, 9, 55), deadline: WhenRig.at(2026, 11, 16, 10, 10), resumedAt: nil)])
        XCTAssertEqual(r.reason, .until(WhenRig.date(WhenRig.at(2026, 11, 16, 10, 10))))
        XCTAssertEqual(r.controller.log.entries.first?.kind, .paused)
        XCTAssertEqual(r.controller.log.entries.first?.what, "Paused")
        r.run(to: WhenRig.at(2026, 11, 16, 10, 10))
        XCTAssertFalse(r.paused, "the timed pause ran out")
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))
        r.run(to: WhenRig.at(2026, 11, 16, 11, 10))
        XCTAssertFalse(r.paused, "ends, with the tail: Start resumes the owner's pause")
        XCTAssertEqual(try r.rows().last?.resumedAt, WhenRig.at(2026, 11, 16, 11, 10))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 11, 10)])
        r.run(to: WhenRig.at(2026, 11, 16, 14))
        XCTAssertEqual(try r.rows().count, 2, "the Meeting doesn't match")
    }

    func testArriveAndLeave() throws {
        let arrive = when(.place(office), .starts, [.stop, .bookmark])
        let leave = when(.place(office), .ends, [.start])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [arrive, leave])
        XCTAssertEqual(Set(r.places.watched.keys), [arrive.id, leave.id])
        // The first report is where things stand, not an edge.
        r.places.send(arrive.id, inside: false); r.places.send(leave.id, inside: false)
        r.run(to: WhenRig.at(2026, 11, 16, 9))
        r.places.send(arrive.id, inside: true); r.places.send(leave.id, inside: true)
        XCTAssertTrue(r.paused, "arrive: Stop")
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 9)])
        XCTAssertEqual(r.reason, .at("Office"))
        r.run(to: WhenRig.at(2026, 11, 16, 17))
        XCTAssertTrue(r.paused)
        r.places.send(arrive.id, inside: false); r.places.send(leave.id, inside: false)
        XCTAssertFalse(r.paused, "leave: Start")
        XCTAssertEqual(try r.rows(), [.init(start: WhenRig.at(2026, 11, 16, 9), deadline: nil, resumedAt: WhenRig.at(2026, 11, 16, 17))])
        r.places.send(arrive.id, inside: false)
        XCTAssertEqual(r.persistence.bookmarks.count, 1, "an unchanged report is not an edge")
    }

    func testARuleSavedWhileAlreadyThereDoesNotFire() throws {
        let arrive = when(.place(office), .starts, [.bookmark])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [arrive])
        r.places.send(arrive.id, inside: true)
        XCTAssertEqual(r.persistence.bookmarks, [], "saved at the office: the first report is not an arrival")
        r.places.send(arrive.id, inside: false)
        r.places.send(arrive.id, inside: true)
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 8)])
    }

    func testConditionsAreCheckedAtTheEdge() throws {
        // At 9 on Mondays only; arrive only between 9 and 5; an event's end checks its time range when it fires.
        let monday = atTime(9, [.bookmark], conditions: [.days([2])])
        let arrive = when(.place(office), .starts, [.bookmark], conditions: [.timeRange(start: 9 * 60, end: 17 * 60)])
        let ends = eventRule(.ends, [.bookmark], conditions: [.timeRange(start: 9 * 60, end: 11 * 60 + 1)])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 7), rules: [monday, arrive, ends])
        r.events.change([event("a", "A", WhenRig.at(2026, 11, 16, 10), WhenRig.at(2026, 11, 16, 11)),
                         event("b", "B", WhenRig.at(2026, 11, 16, 11), WhenRig.at(2026, 11, 16, 12))])
        r.places.send(arrive.id, inside: false)
        r.run(to: WhenRig.at(2026, 11, 16, 8))
        r.places.send(arrive.id, inside: true)
        XCTAssertEqual(r.persistence.bookmarks, [], "arriving at 8 is outside 9 to 5")
        r.run(to: WhenRig.at(2026, 11, 16, 12, 30))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 9), WhenRig.at(2026, 11, 16, 11)],
                       "Monday 9:00, and A's end at 11:00 (B's end at noon is outside the range)")
        r.places.send(arrive.id, inside: false); r.places.send(arrive.id, inside: true)
        XCTAssertEqual(r.persistence.bookmarks.last, WhenRig.at(2026, 11, 16, 12, 30))
        r.run(to: WhenRig.at(2026, 11, 17, 10))
        XCTAssertEqual(r.persistence.bookmarks.count, 3, "not on Tuesday")
    }

    func testDisabledAndStretchOnlyRulesDoNotFire() throws {
        var off = atTime(9, [.bookmark]); off.enabled = false
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [off])
        r.run(to: WhenRig.at(2026, 11, 16, 10))
        XCTAssertEqual(r.persistence.bookmarks, [])
    }

    func testEndEdgeRequiresConditionsAtTheFiringInstant() throws {
        let ends = eventRule(.ends, [.bookmark], conditions: [.timeRange(start: 9 * 60, end: 11 * 60)])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [ends])
        r.events.change([event("inside", "Inside", WhenRig.at(2026, 11, 16, 9), WhenRig.at(2026, 11, 16, 10, 30)),
                         event("boundary", "Boundary", WhenRig.at(2026, 11, 16, 10), WhenRig.at(2026, 11, 16, 11))])
        r.sleep(to: WhenRig.at(2026, 11, 16, 12))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 10, 30)],
                       "11:00 is outside the half-open condition, even though the event was inside it before ending")
    }

    // MARK: missed edges

    func testMissedEdgesReplayAtTheirOwnTimes() throws {
        let bookmark = atTime(9, [.bookmark])
        let pause = atTime(12, [.pauseFor(CapturePauseLength.fifteenMinutes.rawValue)])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [bookmark, pause])
        r.sleep(to: WhenRig.at(2026, 11, 18, 13))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 9), WhenRig.at(2026, 11, 17, 9), WhenRig.at(2026, 11, 18, 9)])
        XCTAssertEqual(try r.rows().map(\.start), [WhenRig.at(2026, 11, 16, 12), WhenRig.at(2026, 11, 17, 12), WhenRig.at(2026, 11, 18, 12)])
        XCTAssertEqual(try r.rows().map(\.deadline), [WhenRig.at(2026, 11, 16, 12, 15), WhenRig.at(2026, 11, 17, 12, 15), WhenRig.at(2026, 11, 18, 12, 15)])
        XCTAssertTrue(r.pauses.dropsRingRecord(stampedAt: WhenRig.at(2026, 11, 17, 12, 5)), "pendant audio in a missed pause is discarded on sync")
        XCTAssertFalse(r.pauses.dropsRingRecord(stampedAt: WhenRig.at(2026, 11, 17, 12, 30)))
        XCTAssertFalse(r.paused)
    }

    func testMissedCalendarEdgesReplayAfterARelaunch() throws {
        let stop = eventRule(.starts, [.stop], word: "Pottery")
        let start = eventRule(.ends, [.start], word: "Pottery")
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [stop, start])
        r.events.items = [event("d", "Pottery", WhenRig.at(2026, 11, 16, 10), WhenRig.at(2026, 11, 16, 11))]
        r.idle(to: WhenRig.at(2026, 11, 16, 12))
        r.relaunch()
        XCTAssertEqual(try r.rows(), [.init(start: WhenRig.at(2026, 11, 16, 10), deadline: nil, resumedAt: WhenRig.at(2026, 11, 16, 11))])
        XCTAssertFalse(r.paused)
    }

    func testARuleSavedOrChangedLaterDoesNotReplayEarlierEdges() throws {
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [atTime(20, [.bookmark])])
        // The app sat suspended since 8:00; a rule "at 9" is saved at 9:30. 9:00 was before it existed.
        r.idle(to: WhenRig.at(2026, 11, 16, 9, 30))
        var nine = atTime(9, [.bookmark])
        r.save(nine)
        XCTAssertEqual(r.persistence.bookmarks, [])
        // Changed to "at 10" at 10:30 after another quiet hour: 10:00 was before the change.
        r.idle(to: WhenRig.at(2026, 11, 16, 10, 30))
        nine.trigger.thing = .time(TimeWindowRule(weekdays: Set(1...7), start: 600, end: 660))
        r.save(nine)
        XCTAssertEqual(r.persistence.bookmarks, [])
        r.run(to: WhenRig.at(2026, 11, 17, 10))
        XCTAssertEqual(r.persistence.bookmarks, [WhenRig.at(2026, 11, 16, 20), WhenRig.at(2026, 11, 17, 10)])
    }

    // MARK: precedence

    func testAWhenStopHoldsUntilTheNextWhileBoundary() throws {
        // While 1 to 2 PM: Don't record. At noon: Stop. At 1 the While rule takes the pause over; at 2 it ends it.
        let stretch = RecordingRule(effect: .dontRecord, condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 13 * 60, end: 14 * 60)))
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 11), rules: [stretch, atTime(12, [.stop])])
        r.run(to: WhenRig.at(2026, 11, 16, 12))
        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.controller.overrideActive, "a When Stop counts as manual")
        r.run(to: WhenRig.at(2026, 11, 16, 13, 30))
        XCTAssertTrue(r.paused)
        XCTAssertNotNil(r.reason)
        r.run(to: WhenRig.at(2026, 11, 16, 14))
        XCTAssertFalse(r.paused, "the next While boundary takes the state back")
        XCTAssertEqual(try r.rows().map(\.start), [WhenRig.at(2026, 11, 16, 12), WhenRig.at(2026, 11, 16, 13)])
    }

    func testAWhenStartWinsOverDontRecordUntilTheNextBoundary() throws {
        let stretch = RecordingRule(effect: .dontRecord, condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 9 * 60, end: 17 * 60)))
        let night = RecordingRule(effect: .dontRecord, condition: .time(TimeWindowRule(weekdays: Set(1...7), start: 18 * 60, end: 19 * 60)))
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 10), rules: [stretch, night, atTime(12, [.start])])
        XCTAssertTrue(r.paused)
        r.run(to: WhenRig.at(2026, 11, 16, 12))
        XCTAssertFalse(r.paused, "Start resumes inside Don't record")
        r.run(to: WhenRig.at(2026, 11, 16, 16, 59))
        XCTAssertFalse(r.paused, "the hourly timer does not re-pause")
        r.run(to: WhenRig.at(2026, 11, 16, 18))
        XCTAssertTrue(r.paused, "the next boundary that pauses does")
    }

    func testWhenAndWhileAtTheSameArrivalTheWhenRuleWins() throws {
        let home = RecordingRule(effect: .dontRecord, condition: .place(office))
        let arrive = when(.place(office), .starts, [.start])
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [home, arrive])
        r.places.send(home.id, inside: false); r.places.send(arrive.id, inside: false)
        r.places.send(home.id, inside: true)
        XCTAssertTrue(r.paused, "the While rule alone")
        r.places.send(arrive.id, inside: true)
        XCTAssertFalse(r.paused, "the When rule at the same arrival wins, like a tap")
    }

    func testManualPausesAndWhenActions() throws {
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 10), rules: [atTime(11, [.pauseFor(CapturePauseLength.fifteenMinutes.rawValue)]), atTime(12, [.start])])
        XCTAssertTrue(r.session.pause(source: .app, length: .untilResume))
        r.run(to: WhenRig.at(2026, 11, 16, 11, 30))
        XCTAssertTrue(r.paused, "Pause For never shortens the owner's longer pause")
        XCTAssertEqual(try r.rows().count, 1)
        r.run(to: WhenRig.at(2026, 11, 16, 12))
        XCTAssertFalse(r.paused, "Start resumes the owner's pause: the later action wins")
        XCTAssertTrue(r.session.pause(source: .app, length: .fifteenMinutes))
        r.run(to: WhenRig.at(2026, 11, 17, 11))
        XCTAssertTrue(r.paused, "next day: Pause For")
        XCTAssertEqual(try r.rows().last?.deadline, WhenRig.at(2026, 11, 17, 11, 15))
        XCTAssertTrue(r.session.resume(source: .app))
        XCTAssertFalse(r.paused, "the owner's Resume wins over the When pause")
        r.run(to: WhenRig.at(2026, 11, 17, 11, 50))
        XCTAssertFalse(r.paused)
    }

    func testPauseForExtendsAShorterPause() throws {
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 10), rules: [atTime(11, [.pauseFor(CapturePauseLength.oneHour.rawValue)])])
        r.run(to: WhenRig.at(2026, 11, 16, 10, 50))
        XCTAssertTrue(r.session.pause(source: .app, length: .fifteenMinutes))
        r.run(to: WhenRig.at(2026, 11, 16, 11))
        XCTAssertEqual(try r.rows().map(\.deadline), [WhenRig.at(2026, 11, 16, 11, 5), WhenRig.at(2026, 11, 16, 12)])
        XCTAssertEqual(try r.rows().first?.resumedAt, WhenRig.at(2026, 11, 16, 11))
        r.run(to: WhenRig.at(2026, 11, 16, 11, 30))
        XCTAssertTrue(r.paused)
    }

    // MARK: Notify When It Runs

    func testTimeRulesScheduleTheirNotificationsAhead() throws {
        var rule = atTime(9, days: Set(2...6), [.bookmark], notify: true)
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [rule])
        let scheduled = try XCTUnwrap(r.notifier.schedules.last)
        XCTAssertEqual(Array(scheduled.prefix(2)).map(\.time), [WhenRig.date(WhenRig.at(2026, 11, 16, 9)), WhenRig.date(WhenRig.at(2026, 11, 17, 9))])
        XCTAssertEqual(scheduled.count, 6, "notifications cover the same eight days as missed-edge replay")
        XCTAssertEqual(scheduled.last?.time, WhenRig.date(WhenRig.at(2026, 11, 23, 9)))
        XCTAssertTrue(scheduled.allSatisfy { $0.rule.id == rule.id })
        r.run(to: WhenRig.at(2026, 11, 16, 9))
        XCTAssertTrue(r.notifier.posts.isEmpty, "scheduled ahead, so not posted again")
        XCTAssertEqual(r.notifier.schedules.last.map { Array($0.prefix(2)).map(\.time) }, [WhenRig.date(WhenRig.at(2026, 11, 17, 9)), WhenRig.date(WhenRig.at(2026, 11, 18, 9))])
        let count = r.notifier.schedules.count
        r.run(to: WhenRig.at(2026, 11, 16, 10))
        XCTAssertEqual(r.notifier.schedules.count, count, "unchanged schedules are not resent")
        rule.notify = false
        r.save(rule)
        XCTAssertEqual(r.notifier.schedules.last?.count, 0, "switching Notify off clears them")
    }

    func testPlaceAndCalendarRulesPostWhenTheyFire() throws {
        let arrive = when(.place(office), .starts, [.bookmark], notify: true)
        let quiet = when(.place(office), .ends, [.bookmark])
        let ends = eventRule(.ends, [.bookmark], notify: true)
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [arrive, quiet, ends])
        r.places.send(arrive.id, inside: false); r.places.send(quiet.id, inside: true)
        r.places.send(arrive.id, inside: true); r.places.send(quiet.id, inside: false)
        XCTAssertEqual(r.notifier.posts.map(\.rule), [arrive.id], "only the rule with Notify on")
        XCTAssertEqual(r.notifier.posts.first?.at, WhenRig.date(WhenRig.at(2026, 11, 16, 8)))
        // Three events end while the app sleeps: three bookmarks, one notification, for the latest.
        r.events.items = [event("a", "A", WhenRig.at(2026, 11, 16, 9), WhenRig.at(2026, 11, 16, 10)),
                          event("b", "B", WhenRig.at(2026, 11, 16, 11), WhenRig.at(2026, 11, 16, 12)),
                          event("c", "C", WhenRig.at(2026, 11, 16, 13), WhenRig.at(2026, 11, 16, 14))]
        r.sleep(to: WhenRig.at(2026, 11, 16, 15))
        XCTAssertEqual(r.persistence.bookmarks.count, 5)
        XCTAssertEqual(r.notifier.posts.map(\.rule), [arrive.id, ends.id])
        XCTAssertEqual(r.notifier.posts.last?.at, WhenRig.date(WhenRig.at(2026, 11, 16, 14)))
    }

    func testAFlickeringPlaceNotifiesOncePerRealArrival() throws {
        let arrive = when(.place(office), .starts, [.bookmark], notify: true)
        let r = try WhenRig(start: WhenRig.at(2026, 11, 16, 8), rules: [arrive])
        r.places.send(arrive.id, inside: false)
        r.run(to: WhenRig.at(2026, 11, 16, 9))
        r.places.send(arrive.id, inside: true); r.places.send(arrive.id, inside: false)
        r.run(to: WhenRig.at(2026, 11, 16, 9, 1))
        r.places.send(arrive.id, inside: true); r.places.send(arrive.id, inside: false)
        XCTAssertEqual(r.persistence.bookmarks.count, 2, "the rule's action still runs on each edge")
        XCTAssertEqual(r.notifier.posts.count, 1, "GPS jitter does not re-alert within the minimum interval")
        r.run(to: WhenRig.at(2026, 11, 16, 10))
        r.places.send(arrive.id, inside: true)
        XCTAssertEqual(r.notifier.posts.count, 2, "a later arrival is a new event")
    }

    // MARK: state

    func testStateFromBeforeRULCDecodesAndRoundTrips() throws {
        let home = UUID()
        let old = #"{"lastEvaluated":5,"owned":[7],"signals":{"place:\#(home.uuidString)":true},"inside":["\#(home.uuidString)"]}"#
        var state = try JSONDecoder().decode(RecordingRuleState.self, from: Data(old.utf8))
        XCTAssertEqual(state.seen, [.place(home)], "a place stored as inside was reported")
        XCTAssertEqual(state.armed, [:])
        XCTAssertNil(state.momentPause)
        state.armed = [home: 9]; state.momentPause = .init(id: 3, rule: home)
        XCTAssertEqual(try JSONDecoder().decode(RecordingRuleState.self, from: JSONEncoder().encode(state)), state)
    }
}

import XCTest
import GRDB
@testable import Recap

/// Must-pass (data loss), hunt 2 (issue #800) item 4: a recording rule may discard pendant audio only from a stretch it
/// really covered. Each test syncs real ring records through the real `CaptureSession`, `CapturePauseStore` and
/// `RecordingRuleController`; fakes only for the radio, time, the calendar and places. Wall times are America/New_York
/// unless a test moves the phone's zone.
private final class ZoneBox { var zone = TimeZone(identifier: "America/New_York")! }

private final class LossRig {
    static var newYork: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/New_York")!; return c }
    static let device = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
    let clock = ManualScheduler()
    let defaults = UserDefaults(suiteName: "RulePauseLoss.\(UUID().uuidString)")!
    let transport = ScriptedTransport()
    let memory = MemoryPersistence()
    let database: RecapDatabase
    let pauses: CapturePauseStore
    let session: CaptureSession
    let store: RecordingRuleStore
    let events = FakeRuleCalendar()
    let places = FakeRulePlaces()
    let zone = ZoneBox()
    var controller: RecordingRuleController

    init(start: UInt64, rules: [RecordingRule] = []) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rpl-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        pauses = try CapturePauseStore(database: database)
        clock.now = start
        session = CaptureSession(transport: transport, persistence: memory, scheduler: clock, preferences: defaults,
                                 appState: { "background" }, pauses: pauses)
        session.start(); transport.emit(.power(true)); session.select(Self.device); transport.emit(.connected(Self.device))
        store = RecordingRuleStore(defaults: defaults)
        for rule in rules { store.save(rule) }
        controller = Self.controller(store: store, session: session, events: events, places: places, clock: clock, defaults: defaults, zone: zone)
        session.rules = controller
        controller.start()
    }
    static func controller(store: RecordingRuleStore, session: CaptureSession, events: FakeRuleCalendar, places: FakeRulePlaces,
                           clock: ManualScheduler, defaults: UserDefaults, zone: ZoneBox) -> RecordingRuleController {
        RecordingRuleController(store: store, target: session, calendarSource: events, places: places, scheduler: clock, defaults: defaults,
                                calendar: { var c = Calendar(identifier: .gregorian); c.timeZone = zone.zone; return c })
    }
    /// A relaunch: a new controller (and store) on the same preferences, session and database.
    func relaunch() {
        controller = Self.controller(store: RecordingRuleStore(defaults: defaults), session: session, events: events, places: places,
                                     clock: clock, defaults: defaults, zone: zone)
        session.rules = controller
        controller.start()
    }
    static func at(_ hour: Int, _ minute: Int = 0) -> UInt64 {
        // 2026-11-16 is a Monday.
        RecordingRuleController.millis(newYork.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: hour, minute: minute))!)
    }
    func run(to time: UInt64) { precondition(time >= clock.now); clock.advance(time - clock.now) }
    /// Time passes with no timer and no wake (the app suspended), and nothing evaluates.
    func idle(to time: UInt64) { clock.tasks.removeAll(); clock.now = time }
    var paused: Bool { session.pauseStatus(at: clock.now)?.isPaused == true }
    func save(_ rule: RecordingRule) { store.save(rule); controller.rulesChanged() }
    var pauseRows: Int { (try? database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM capture_pause") ?? 0 }) ?? -1 }
    func pauseStart() throws -> UInt64? {
        try database.queue.read { try Int64.fetchOne($0, sql: "SELECT start_time FROM capture_pause ORDER BY id DESC LIMIT 1") }.map(UInt64.init)
    }

    // MARK: ring sync (as `CapturePauseTests`)
    func storage() {
        transport.emit(.characteristics([OmiGATT.timeRead, OmiGATT.timeWrite, OmiGATT.codec, OmiGATT.audioData, OmiGATT.firmware], primary: true))
        transport.emit(.characteristics([OmiGATT.storageControl], primary: false))
        transport.emit(.value(OmiGATT.firmware, Data("3.0.21".utf8)))
        transport.emit(.subscribed(OmiGATT.storageControl))
    }
    /// Reads one ring record per stamp, each with two frames, and returns the stamps of the frames the phone kept.
    func sync(_ stamps: [UInt64]) -> [UInt64] {
        let before = memory.ring.count
        storage()
        let count = UInt64(stamps.count)
        var info = Data([2]); info.appendInteger(UInt64(4), bigEndian: true); info.appendInteger(4 + count, bigEndian: true)
        info.appendInteger(UInt32(1000), bigEndian: true); info.appendInteger(UInt64(0), bigEndian: true); info.appendInteger(UInt16(444), bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, info))
        var begin = Data([5]); begin.appendInteger(UInt64(4), bigEndian: true); begin.appendInteger(UInt32(stamps.count), bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, begin))
        for stamp in stamps {
            var data = Data(); data.appendInteger(UInt32(stamp / 1000), bigEndian: true)
            data.append(contentsOf: [2, 0x98, 1, 2, 0x98, 2]); data.append(Data(repeating: 0, count: 444 - data.count))
            transport.emit(.value(OmiGATT.storageControl, Data([3]) + data))
        }
        var done = Data([4, 0]); done.appendInteger(4 + count, bigEndian: true)
        transport.emit(.value(OmiGATT.storageControl, done))
        return memory.ring.dropFirst(before).map(\.arrivalUnixMilliseconds)
    }
}

private func window(_ effect: RecordingRuleEffect, _ start: Int, _ end: Int) -> RecordingRule {
    RecordingRule(effect: effect, condition: .time(TimeWindowRule(weekdays: Set(1...7), start: start, end: end)))
}

final class RulePauseDataLossTests: XCTestCase {
    /// Must-pass (data loss), routines-rules-1: a Don't Record window saved at 10:10 covering 10:00 to 10:30 pauses from
    /// 10:10. The pendant audio from 10:00 to 10:10 was recorded before the rule existed and is kept.
    func testSavingADontRecordWindowNeverReachesBackBeforeTheRuleExisted() throws {
        let r = try LossRig(start: LossRig.at(9, 55))
        r.idle(to: LossRig.at(10, 10))
        r.save(window(.dontRecord, 10 * 60, 10 * 60 + 30))
        XCTAssertTrue(r.paused, "the window is in force from now")
        XCTAssertEqual(try r.pauseStart(), LossRig.at(10, 10), "the pause starts when the rule was saved, not at 10:00")
        r.run(to: LossRig.at(10, 25))
        let before = LossRig.at(10, 5), inside = LossRig.at(10, 20)
        XCTAssertEqual(r.sync([before, inside]), [before, before + 20], "only audio from after the save is discarded")
    }

    /// Edited rules: the stretch before the edit is judged by the rule as it was. Moving a 10:00 window to 9:00 at 9:30
    /// pauses from 9:30; widening a rule never reaches back.
    func testWideningAWindowNeverReachesBackBeforeTheEdit() throws {
        var rule = window(.dontRecord, 10 * 60, 11 * 60)
        let r = try LossRig(start: LossRig.at(8, 55), rules: [rule])
        r.idle(to: LossRig.at(9, 30))
        rule.trigger = RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 9 * 60, end: 11 * 60)), moment: .while)
        r.save(rule)
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.pauseStart(), LossRig.at(9, 30))
        r.run(to: LossRig.at(9, 45))
        XCTAssertEqual(r.sync([LossRig.at(9, 10)]), [LossRig.at(9, 10), LossRig.at(9, 10) + 20])
    }

    /// Rules that were in force are still replayed: sleeping through a window's start still opens the pause at its start.
    func testAnUnchangedRuleStillReplaysAMissedStart() throws {
        let r = try LossRig(start: LossRig.at(9, 55), rules: [window(.dontRecord, 10 * 60, 10 * 60 + 30)])
        r.idle(to: LossRig.at(10, 10)); r.transport.emit(.error("wake"))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.pauseStart(), LossRig.at(10))
    }

    /// Must-pass (data loss), routines-rules-2: switching straight from one allowed Focus to another never pauses, and
    /// leaves no zero-length pause whose ring margins discard the 20 seconds around the switch.
    func testSwitchingBetweenTwoAllowedFocusesDiscardsNothing() throws {
        let work = RuleFocus.named("Work"), personal = RuleFocus.named("Personal")
        let rules = [work, personal].map { RecordingRule(trigger: RuleTrigger(thing: .focus($0), moment: .while), actions: [.onlyRecord]) }
        let r = try LossRig(start: LossRig.at(8), rules: rules)
        r.controller.focusChanged(to: work.id)
        XCTAssertFalse(r.paused)
        let rows = r.pauseRows
        r.run(to: LossRig.at(8, 10))
        let switched = r.clock.now
        r.controller.focusChanged(to: personal.id)
        XCTAssertFalse(r.paused)
        XCTAssertEqual(r.pauseRows, rows, "no pause, not even for an instant")
        r.run(to: LossRig.at(8, 15))
        XCTAssertEqual(r.sync([switched - 5_000, switched + 5_000]), [switched - 5_000, switched - 4_980, switched + 5_000, switched + 5_020])
    }

    /// Bugbot on #819: a switch is one change for the While rules, but the old Focus's Turns Off still acts before the
    /// new Focus's Turns On, so Personal's Start wins over Work's Stop and nothing is discarded.
    func testAFocusSwitchLetsTheNewFocusWhenRuleHaveTheLastWord() throws {
        let work = RuleFocus.named("Work"), personal = RuleFocus.named("Personal")
        let stop = RecordingRule(trigger: RuleTrigger(thing: .focus(work), moment: .ends), actions: [.stop])
        let start = RecordingRule(trigger: RuleTrigger(thing: .focus(personal), moment: .starts), actions: [.start])
        let r = try LossRig(start: LossRig.at(8), rules: [stop, start])
        r.controller.focusChanged(to: work.id)
        r.run(to: LossRig.at(8, 10))
        let switched = r.clock.now
        r.controller.focusChanged(to: personal.id)
        XCTAssertFalse(r.paused, "Personal turning on starts recording after Work's Stop")
        r.run(to: LossRig.at(8, 15))
        XCTAssertEqual(r.sync([switched - 5_000, switched + 5_000]), [switched - 5_000, switched - 4_980, switched + 5_000, switched + 5_020])
    }

    /// The store's own guard: a pause that ended where it began drops no ring record, margins included.
    func testAZeroLengthPauseDropsNoRingRecord() {
        let instant = CapturePauseInterval(id: 1, start: 100_000, deadline: nil, resumedAt: 100_000, source: .control, observedUntil: 100_000)
        XCTAssertFalse([95_000, 100_000, 105_000].contains { instant.dropsRingRecord(stampedAt: $0) })
        let second = CapturePauseInterval(id: 2, start: 100_000, deadline: nil, resumedAt: 101_000, source: .control, observedUntil: 101_000)
        XCTAssertTrue(second.dropsRingRecord(stampedAt: 95_000), "a real pause keeps its margins")
    }

    /// Must-pass (data loss), routines-rules-3: with location access taken away, a place's last "inside" no longer holds
    /// its pause; recording resumes, and audio recorded after that is kept.
    func testRevokedLocationEndsAPlacePause() throws {
        let office = RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)))
        let r = try LossRig(start: LossRig.at(9), rules: [office])
        r.places.send(office.id, inside: true)
        XCTAssertTrue(r.paused)
        r.run(to: LossRig.at(10))
        r.places.unobservable(office.id)
        XCTAssertFalse(r.paused, "an unobservable place cannot keep the pause")
        r.run(to: LossRig.at(11))
        XCTAssertEqual(r.sync([LossRig.at(10, 30)]), [LossRig.at(10, 30), LossRig.at(10, 30) + 20])
    }

    func testLateDepartureKeepsAudioAfterTheLastInsideReportAcrossRelaunch() throws {
        let office = RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)))
        let r = try LossRig(start: LossRig.at(9), rules: [office])
        r.places.send(office.id, inside: true, at: RecordingRuleController.date(r.clock.now))
        let lastInside = LossRig.at(9, 15)
        r.run(to: lastInside)
        r.places.send(office.id, inside: true, at: RecordingRuleController.date(lastInside))
        let left = LossRig.at(9, 20), delivered = LossRig.at(10)
        r.idle(to: delivered)
        r.relaunch()
        XCTAssertTrue(r.paused)
        r.places.send(office.id, inside: false, at: RecordingRuleController.date(left))
        XCTAssertFalse(r.paused)
        XCTAssertEqual(r.pauses.intervals.last?.resumedAt, delivered)
        try r.pauses.reloadAfterAsk() // Read the same persisted pause a new capture session would load.
        let uncertain = [lastInside + 1_000, left + 1_000, delivered - 1_000]
        XCTAssertEqual(r.sync([lastInside - 1_000] + uncertain), uncertain.flatMap { [$0, $0 + 20] })
    }

    func testOnTimeDepartureKeepsTheExistingTenSecondMargin() throws {
        let office = RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)))
        let start = LossRig.at(9), left = LossRig.at(9, 20)
        let r = try LossRig(start: start, rules: [office])
        r.places.send(office.id, inside: true, at: RecordingRuleController.date(start))
        r.run(to: left)
        r.places.send(office.id, inside: false, at: RecordingRuleController.date(left))
        r.run(to: left + 20_000)
        XCTAssertEqual(r.sync([start - 11_000, start - 10_000, left - 1_000, left + 9_000, left + 10_000]),
                       [start - 11_000, start - 10_980, left + 10_000, left + 10_020])
    }

    func testOnTimeDepartureSettlesBothRulesAtTheSameFence() throws {
        let place = PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)
        let first = RecordingRule(effect: .dontRecord, condition: .place(place))
        let second = RecordingRule(effect: .dontRecord, condition: .place(place))
        let start = LossRig.at(9), left = LossRig.at(9, 20)
        let r = try LossRig(start: start, rules: [first, second])
        r.places.send(first.id, inside: true, at: RecordingRuleController.date(start))
        // Each identifier gets its own callbacks. A second on-time report must not leave a gap in the pause.
        r.run(to: start + 2_000)
        r.places.send(second.id, inside: true, at: RecordingRuleController.date(r.clock.now))
        r.run(to: left)
        r.places.send(first.id, inside: false, at: RecordingRuleController.date(left))
        XCTAssertTrue(r.paused, "the second rule has not seen its departure yet")
        r.run(to: left + 1_000)
        let resumed = r.clock.now
        r.places.send(second.id, inside: false, at: RecordingRuleController.date(resumed))
        XCTAssertFalse(r.paused)
        try r.pauses.reloadAfterAsk()
        r.run(to: resumed + 20_000)
        XCTAssertEqual(r.sync([start - 11_000, start - 10_000, start + 1_000, left - 1_000, resumed + 9_000, resumed + 10_000]),
                       [start - 11_000, start - 10_980, resumed + 10_000, resumed + 10_020])
    }

    func testLateDepartureFromTwoRulesAtTheSameFenceKeepsOnlyUncertainAudio() throws {
        let place = PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)
        let first = RecordingRule(effect: .dontRecord, condition: .place(place))
        let second = RecordingRule(effect: .dontRecord, condition: .place(place))
        let start = LossRig.at(9), lastInside = LossRig.at(9, 15), left = LossRig.at(9, 20), delivered = LossRig.at(10)
        for secondOnTime in [false, true] {
            let r = try LossRig(start: start, rules: [first, second])
            for rule in [first, second] { r.places.send(rule.id, inside: true, at: RecordingRuleController.date(start)) }
            r.run(to: lastInside)
            for rule in [first, second] { r.places.send(rule.id, inside: true, at: RecordingRuleController.date(lastInside)) }
            r.idle(to: delivered)
            r.places.send(first.id, inside: false, at: RecordingRuleController.date(left))
            // Even an on-time sibling cannot erase the earlier recorded uncertainty.
            r.places.send(second.id, inside: false, at: RecordingRuleController.date(secondOnTime ? delivered : left))
            XCTAssertFalse(r.paused)
            XCTAssertEqual(r.pauses.intervals.last?.resumedAt, delivered)
            try r.pauses.reloadAfterAsk()
            let uncertain = [lastInside + 1_000, left + 1_000, delivered - 1_000]
            XCTAssertEqual(r.sync([lastInside - 1_000, lastInside] + uncertain), uncertain.flatMap { [$0, $0 + 20] })
        }
    }

    func testOnTimeArrivalSettlesBothOnlyRecordRulesAtTheSameFence() throws {
        let place = PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)
        let first = RecordingRule(effect: .recordOnly, condition: .place(place))
        let second = RecordingRule(effect: .recordOnly, condition: .place(place))
        let start = LossRig.at(9), arrived = LossRig.at(9, 20)
        let r = try LossRig(start: start, rules: [first, second])
        r.places.send(first.id, inside: false, at: RecordingRuleController.date(start))
        XCTAssertTrue(r.paused)
        r.run(to: arrived)
        r.places.send(second.id, inside: true, at: RecordingRuleController.date(arrived))
        XCTAssertFalse(r.paused)
        r.run(to: arrived + 20_000)
        XCTAssertEqual(r.sync([start - 11_000, start - 10_000, arrived - 1_000, arrived + 9_000, arrived + 10_000]),
                       [start - 11_000, start - 10_980, arrived + 10_000, arrived + 10_020])
    }

    func testLeaveStartSettlesAWhilePauseOnlyAtTheSameFence() throws {
        let office = PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)
        let start = LossRig.at(9), left = LossRig.at(9, 20)
        for sameFence in [true, false] {
            // Both places overlap and can have the same name. Different radii are different evidence.
            var leavePlace = office
            leavePlace.radius = sameFence ? 200 : 150
            let held = RecordingRule(effect: .dontRecord, condition: .place(office))
            let resume = RecordingRule(trigger: RuleTrigger(thing: .place(leavePlace), moment: .ends), actions: [.start])
            let r = try LossRig(start: start, rules: [held, resume])
            for rule in [held, resume] { r.places.send(rule.id, inside: true, at: RecordingRuleController.date(start)) }
            XCTAssertTrue(r.paused)
            r.run(to: left)
            // The Start arrives first. It can close the live pause at either fence.
            r.places.send(resume.id, inside: false, at: RecordingRuleController.date(left))
            XCTAssertFalse(r.paused)
            r.run(to: left + 20_000)
            let tail = [left - 1_000, left + 9_000]
            let outside = [start - 11_000, left + 10_000]
            let kept = sameFence ? outside : [outside[0]] + tail + [outside[1]]
            XCTAssertEqual(r.sync([start - 11_000, start - 10_000] + tail + [left + 10_000]),
                           kept.flatMap { [$0, $0 + 20] }, sameFence ? "same fence" : "overlapping fence")
        }
    }

    func testLateArrivalDoesNotMakeAnUnobservedTailSafeToDiscard() throws {
        let office = RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)))
        let arrived = LossRig.at(9), delivered = LossRig.at(9, 20)
        let r = try LossRig(start: arrived, rules: [office])
        r.idle(to: delivered)
        r.places.send(office.id, inside: true, at: RecordingRuleController.date(arrived))
        XCTAssertTrue(r.paused)
        XCTAssertEqual(try r.pauseStart(), delivered)
        r.run(to: delivered + 30_000)
        XCTAssertEqual(r.sync([delivered - 5_000, delivered + 5_000]),
                       [delivered - 5_000, delivered - 4_980, delivered + 5_000, delivered + 5_020])
    }

    func testIndependentClockPauseStillDiscardsDuringUnknownLocation() throws {
        let office = RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200)))
        let start = LossRig.at(9), end = LossRig.at(10)
        let r = try LossRig(start: start, rules: [office, window(.dontRecord, 9 * 60, 10 * 60)])
        r.places.send(office.id, inside: true, at: RecordingRuleController.date(start))
        r.idle(to: LossRig.at(9, 45))
        r.places.send(office.id, inside: false, at: RecordingRuleController.date(LossRig.at(9, 10)))
        XCTAssertTrue(r.paused)
        r.run(to: end + 30_000)
        XCTAssertEqual(r.sync([LossRig.at(9, 20), end + 9_000, end + 10_000]), [end + 10_000, end + 10_020])
    }

    /// The place monitor reports every watched place as unobservable when access is denied, and nothing while undetermined.
    @MainActor
    func testLocationMonitorReportsPlacesUnobservableWhenAccessIsDenied() {
        let place = PlaceRule(name: "Office", latitude: 40.7, longitude: -74, radius: 200), id = UUID()
        var lost: [UUID] = []
        let denied = LocationRulePlaces(authorization: { .init(status: .denied, precise: true) }, manageSession: false,
                                        factory: { FakeConditionMonitor() })
        denied.onUnobservable = { lost.append($0) }
        denied.watch([id: place])
        XCTAssertEqual(lost, [id])
        let undetermined = LocationRulePlaces(authorization: { .init(status: .notDetermined, precise: false) }, manageSession: false,
                                              factory: { FakeConditionMonitor() })
        undetermined.onUnobservable = { lost.append($0) }
        undetermined.watch([id: place])
        XCTAssertEqual(lost, [id], "never asked is not taken away")
    }

    /// Must-pass (data loss), routines-rules-4: a disconnect's Stop is ended by the reconnect's Start even when the app
    /// was relaunched in between.
    func testAReconnectAfterARelaunchStartsWhatADisconnectStopped() throws {
        let stop = RecordingRule(trigger: RuleTrigger(thing: .pendantConnected, moment: .ends), actions: [.stop])
        let start = RecordingRule(trigger: RuleTrigger(thing: .pendantConnected, moment: .starts), actions: [.start])
        let r = try LossRig(start: LossRig.at(8), rules: [stop, start])
        // The rig connected before the controller existed: establish the link's state first.
        r.transport.emit(.disconnected("range", requested: false)); r.clock.advance(30_000)
        r.transport.emit(.connected(LossRig.device))
        r.clock.advance(60_000)
        r.transport.emit(.disconnected("range", requested: false))
        r.clock.advance(UInt64(CaptureSession.pendantLinkGrace * 1000) + 1_000)
        XCTAssertTrue(r.paused, "Disconnects: Stop")
        r.relaunch()
        r.clock.advance(60_000)
        r.transport.emit(.connected(LossRig.device))
        XCTAssertFalse(r.paused, "Connects after the relaunch: Start")
        let back = r.clock.now
        r.run(to: back + 120_000)
        XCTAssertEqual(r.sync([back + 30_000]), [back + 30_000, back + 30_020])
    }

    /// Must-pass (data loss), hunt 3 item 2: a pendant that restarts away from the phone restores its clock from
    /// the last time sync, so its stored audio is stamped early. Audio really recorded after a Don't Record window but
    /// stamped inside it is kept; with the pendant's clock on time, the same stamps are still dropped.
    func testAPendantClockLeftBehindByARestartNeverLetsAWindowDropItsAudio() throws {
        let rule = window(.dontRecord, 10 * 60, 10 * 60 + 30)
        let early = LossRig.at(10, 5), later = LossRig.at(10, 15)
        let stale = try LossRig(start: LossRig.at(9, 55), rules: [rule])
        stale.run(to: LossRig.at(10, 40))
        XCTAssertFalse(stale.paused)
        stale.storage()
        XCTAssertTrue(stale.transport.commands.contains("read:\(OmiGATT.timeRead)"))
        // Read before the time sync: 20 minutes behind this phone.
        stale.transport.emit(.value(OmiGATT.timeRead, OmiValues.timeSync(epochSeconds: UInt32(LossRig.at(10, 20) / 1000))))
        XCTAssertEqual(stale.sync([early, later]), [early, early + 20, later, later + 20],
                       "stamps from a clock restored at a restart are not proof of when the audio was recorded")

        let onTime = try LossRig(start: LossRig.at(9, 55), rules: [rule])
        onTime.run(to: LossRig.at(10, 40))
        onTime.storage()
        onTime.transport.emit(.value(OmiGATT.timeRead, OmiValues.timeSync(epochSeconds: UInt32(LossRig.at(10, 40) / 1000) - 5)))
        XCTAssertEqual(onTime.sync([early, later]), [], "a pendant clock within seconds of the phone's still lets the window drop its audio")
    }

    /// The exception is only as wide as the data allows: a restored clock stamps from the sync it restored (9:20) up to
    /// the reading at connect (10:00). Stamps before that sync, or after the reading, are still proof, and a window drops
    /// them. A refused clock read or a short reply skips the check without failing the connection.
    func testAStaleClockKeepsOnlyStampsBetweenTheRestoredSyncAndTheReading() throws {
        let r = try LossRig(start: LossRig.at(8, 55), rules: [window(.dontRecord, 9 * 60, 10 * 60 + 30)])
        // An earlier connection set the pendant's clock at 9:20.
        r.defaults.set(Double(LossRig.at(9, 20)), forKey: "capture.timeSyncAt.\(LossRig.device)")
        r.run(to: LossRig.at(10, 40))
        r.transport.emit(.operationError(OmiGATT.timeRead, "refused"))
        r.transport.emit(.value(OmiGATT.timeRead, Data([1, 2])))
        XCTAssertTrue(r.session.connected, "the optional clock read never fails the connection")
        r.storage() // the clock reads 10:00: restored to 9:20 at a 10:00 restart
        r.transport.emit(.value(OmiGATT.timeRead, OmiValues.timeSync(epochSeconds: UInt32(LossRig.at(10) / 1000))))
        let beforeSync = LossRig.at(9, 10), restored = LossRig.at(9, 40), afterReading = LossRig.at(10, 15)
        XCTAssertEqual(r.sync([beforeSync, restored, afterReading]), [restored, restored + 20],
                       "only the stamp the restored clock could have written is kept")
    }

    /// Must-pass (data loss), routines-rules-5: a low-battery pause keeps audio recorded while the pendant was out of reach
    /// (it may have been recharged unseen), and still drops what the app saw recorded below the line.
    func testALowBatteryPauseKeepsAudioFromWhileOutOfReach() throws {
        let low = RecordingRule(trigger: RuleTrigger(thing: .pendantBattery(below: 20), moment: .while), actions: [.dontRecord])
        let r = try LossRig(start: LossRig.at(8), rules: [low])
        let seenLow = r.clock.now
        r.transport.emit(.value(OmiGATT.battery, Data([15])))
        XCTAssertTrue(r.paused)
        r.clock.advance(30_000)
        r.transport.emit(.disconnected("range", requested: false)); let lost = r.clock.now
        r.clock.advance(600_000)
        r.transport.emit(.connected(LossRig.device))
        XCTAssertTrue(r.paused, "no fresh reading yet")
        let unseen = lost + 300_000
        XCTAssertEqual(r.sync([seenLow + 15_000, unseen]), [unseen, unseen + 20],
                       "audio recorded below the line while seen is dropped; audio from out of reach is kept")
        r.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertFalse(r.paused)
    }

    /// Must-pass (data loss), ui-logic-2: an Only Record 6 to 7 AM rule paused at 9:02 Eastern; the phone moves to Pacific
    /// at 9:10 Eastern (6:10 local, inside the window). The next wake resumes recording, and its audio is kept.
    func testATimeZoneChangeIntoAnAllowedWindowResumesAtTheNextWake() throws {
        let r = try LossRig(start: LossRig.at(9, 2), rules: [window(.recordOnly, 6 * 60, 7 * 60)])
        XCTAssertTrue(r.paused)
        r.run(to: LossRig.at(9, 10))
        r.zone.zone = TimeZone(identifier: "America/Los_Angeles")!
        // Any pendant event is a capture wake. (Not a transport error: on a link not yet set up that restarts it.)
        r.transport.emit(.value(OmiGATT.battery, Data([80])))
        XCTAssertFalse(r.paused, "6:10 Pacific is inside the window")
        r.run(to: LossRig.at(9, 20))
        XCTAssertEqual(r.sync([LossRig.at(9, 15)]), [LossRig.at(9, 15), LossRig.at(9, 15) + 20])
    }
}

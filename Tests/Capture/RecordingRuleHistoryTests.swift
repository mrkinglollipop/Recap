import XCTest
import GRDB
@testable import Recap

/// RUL-D. The firing log, written by the real `RecordingRuleController` on the real `CaptureSession` (same rig
/// shape as `RecordingRuleTests`; fakes only for the radio, time, calendar and places).
private final class HistoryRig {
    static let zone = TimeZone(identifier: "America/New_York")!
    static var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = zone; c.locale = Locale(identifier: "en_US"); return c }
    static let device = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    let clock = ManualScheduler()
    let defaults = UserDefaults(suiteName: "RULDTests.\(UUID().uuidString)")!
    let transport = ScriptedTransport()
    let session: CaptureSession
    let store: RecordingRuleStore
    let events = FakeRuleCalendar()
    let places = FakeRulePlaces()
    let controller: RecordingRuleController
    var log: RuleFiringLog { controller.log }

    init(start: UInt64, rules: [RecordingRule]) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ruld-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        clock.now = start
        session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: clock, preferences: defaults,
                                 appState: { "background" }, pauses: try CapturePauseStore(database: database))
        session.start(); transport.emit(.power(true)); session.select(Self.device); transport.emit(.connected(Self.device))
        store = RecordingRuleStore(defaults: defaults)
        for rule in rules { store.save(rule) }
        controller = RecordingRuleController(store: store, target: session, calendarSource: events, places: places,
                                             scheduler: clock, defaults: defaults, calendar: { HistoryRig.calendar })
        session.rules = controller
        controller.start()
    }
    static func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> UInt64 {
        RecordingRuleController.millis(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!)
    }
    func run(to time: UInt64) { clock.advance(time - clock.now) }
    func sleep(to time: UInt64) { clock.tasks.removeAll(); clock.now = time; transport.emit(.error("wake")) }
    /// Newest first, as the screen shows them.
    var lines: [String] { log.entries.map { "\($0.what) · \($0.why)" } }
}

private func weekdayWindow(_ start: Int = 9 * 60, _ end: Int = 17 * 60) -> RecordingRule {
    RecordingRule(effect: .recordOnly, condition: .time(TimeWindowRule(weekdays: Set(2...6), start: start, end: end)))
}
private func place(_ effect: RecordingRuleEffect, _ name: String) -> RecordingRule {
    RecordingRule(effect: effect, condition: .place(PlaceRule(name: name, latitude: 40.7, longitude: -74, radius: 200)))
}

final class RecordingRuleHistoryTests: XCTestCase {
    private func normal(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

    // MARK: written on each flip

    func testAPlaceFlipIsLoggedWithTheTriggerInWordsAndTheTime() throws {
        let home = place(.dontRecord, "Home")
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [home])
        XCTAssertEqual(r.lines, [], "starting with a known verdict is not a firing")
        r.clock.now = HistoryRig.at(16, 8, 30)
        r.places.send(home.id, inside: true)
        XCTAssertEqual(r.lines, ["Paused · Arrived at Home"])
        XCTAssertEqual(r.log.entries[0].time, HistoryRig.at(16, 8, 30))
        XCTAssertEqual(r.log.entries[0].kind, .paused)
        XCTAssertEqual(r.log.entries[0].ruleID, home.id)
        r.clock.now = HistoryRig.at(16, 9, 15)
        r.places.send(home.id, inside: false)
        XCTAssertEqual(r.lines, ["Resumed · Left Home", "Paused · Arrived at Home"], "newest first")
        XCTAssertEqual(r.log.entries[0].kind, .resumed)
        XCTAssertEqual(r.log.entries[0].time, HistoryRig.at(16, 9, 15))
    }

    func testTimeWindowEdgesAreLoggedAtTheirOwnTimes() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        r.run(to: HistoryRig.at(16, 18))
        let rule = r.store.rules[0]
        XCTAssertEqual(r.lines, ["Paused · " + RuleFiringWording.why(rule, started: false), "Resumed · " + RuleFiringWording.why(rule, started: true)])
        XCTAssertEqual(r.log.entries.map(\.time), [HistoryRig.at(16, 17), HistoryRig.at(16, 9)])
    }

    func testCalendarEventStartAndEnd() throws {
        let rule = RecordingRule(effect: .dontRecord, condition: .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "doctor", leadMinutes: 0, tailMinutes: 0)))
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [rule])
        r.events.items = [RuleCalendarEvent(id: "e", calendarID: "doc", title: "Doctor visit", start: RecordingRuleController.date(HistoryRig.at(16, 10)),
                                            end: RecordingRuleController.date(HistoryRig.at(16, 11)))]
        r.controller.reloadAndEvaluate()
        r.run(to: HistoryRig.at(16, 12))
        XCTAssertEqual(r.lines, ["Resumed · Doctor event ended", "Paused · Doctor event started"])
    }

    func testFlipsTheAppSleptThroughAreLoggedAtTheirOwnTimes() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        r.sleep(to: HistoryRig.at(17, 8))
        XCTAssertEqual(r.log.entries.map(\.what), ["Paused", "Resumed"])
        XCTAssertEqual(r.log.entries.map(\.time), [HistoryRig.at(16, 17), HistoryRig.at(16, 9)])
    }

    func testEditingTheRulesThatFlipsTheVerdictSaysSo() throws {
        let home = place(.dontRecord, "Home"), work = place(.dontRecord, "Work")
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [home, work])
        r.places.send(home.id, inside: true)
        XCTAssertEqual(r.lines, ["Paused · Arrived at Home"])
        r.store.setEnabled(home.id, false); r.controller.rulesChanged()
        XCTAssertEqual(r.lines.first, "Resumed · Rules changed")
    }

    // MARK: skipped

    func testAResumeTheOwnerAlreadyDidIsLoggedAsSkipped() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        XCTAssertTrue(r.session.pauseStatus(at: r.clock.now)?.isPaused == true, "outside the window the rules pause")
        r.run(to: HistoryRig.at(16, 8, 30))
        XCTAssertTrue(r.session.resume(source: .app))
        r.run(to: HistoryRig.at(16, 9))
        XCTAssertEqual(r.lines, ["Skipped: you resumed · " + RuleFiringWording.why(r.store.rules[0], started: true)])
        XCTAssertEqual(r.log.entries[0].kind, .skipped)
        XCTAssertEqual(r.log.entries[0].time, HistoryRig.at(16, 9))
        r.run(to: HistoryRig.at(16, 17))
        XCTAssertEqual(r.log.entries.first?.what, "Paused", "a later boundary takes the state back as usual")
    }

    func testASkippedEntryIsNotTheRulesLastRun() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        let rule = r.store.rules[0]
        r.run(to: HistoryRig.at(16, 8, 30))
        XCTAssertTrue(r.session.resume(source: .app))
        r.run(to: HistoryRig.at(16, 9))
        XCTAssertEqual(r.log.entries.map(\.kind), [.skipped])
        XCTAssertEqual(r.log.entries.first?.ruleID, rule.id)
        XCTAssertNil(r.log.lastRun(of: rule.id), "the row says Never ran yet, not Ran today 9:00 AM")
        r.run(to: HistoryRig.at(16, 17))
        XCTAssertEqual(r.log.lastRun(of: rule.id)?.what, "Paused")
        XCTAssertEqual(r.log.lastRun(of: rule.id)?.time, HistoryRig.at(16, 17))
    }

    func testAResumeThatReallyHappensIsNotSkipped() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        r.run(to: HistoryRig.at(16, 9))
        XCTAssertEqual(r.log.entries.map(\.what), ["Resumed"])
    }

    // MARK: the log itself

    func testTheLogKeepsTheLast200NewestFirstAndSurvivesRelaunch() throws {
        let defaults = UserDefaults(suiteName: "RULDCap.\(UUID().uuidString)")!
        let log = RuleFiringLog(defaults: defaults)
        for index in 0..<205 { log.record(RuleFiring(time: UInt64(1_000 + index), kind: .paused, what: "Paused", why: "Number \(index)")) }
        XCTAssertEqual(log.entries.count, 200)
        XCTAssertEqual(log.entries.first?.why, "Number 204")
        XCTAssertEqual(log.entries.last?.why, "Number 5", "the five oldest were dropped")
        let again = RuleFiringLog(defaults: defaults)
        XCTAssertEqual(again.entries, log.entries)
        XCTAssertEqual(RuleFiringLog.key, "recording.rules.history")
    }

    func testDeleteAllEmptiesTheLogAndTheStoredList() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        r.run(to: HistoryRig.at(16, 18))
        XCTAssertEqual(r.log.entries.count, 2)
        r.log.deleteAll()
        XCTAssertEqual(r.log.entries, [])
        XCTAssertNil(r.defaults.data(forKey: RuleFiringLog.key))
        XCTAssertEqual(RuleFiringLog(defaults: r.defaults).entries, [])
        // The rules carry on and the next flip starts a fresh log.
        r.run(to: HistoryRig.at(17, 9))
        XCTAssertEqual(r.log.entries.map(\.what), ["Resumed"], "only the flip after the delete")
    }

    func testTheLogDoesNotTouchTheRulesOrTheirState() throws {
        let r = try HistoryRig(start: HistoryRig.at(16, 8), rules: [weekdayWindow()])
        let rules = r.store.rules
        r.log.record(RuleFiring(time: 1, kind: .skipped, what: "Skipped: you resumed", why: "x"))
        r.log.deleteAll()
        XCTAssertEqual(r.store.rules, rules)
        XCTAssertNotNil(r.defaults.data(forKey: RecordingRuleStore.key))
    }

    // MARK: day groups and wording

    func testDayGroupsAreNewestFirstWithTodayAndYesterday() throws {
        let calendar = HistoryRig.calendar
        let now = RecordingRuleController.date(HistoryRig.at(16, 20))
        let entries = [
            RuleFiring(time: HistoryRig.at(15, 17), kind: .paused, what: "Paused", why: "a"),
            RuleFiring(time: HistoryRig.at(16, 8, 58), kind: .paused, what: "Paused", why: "b"),
            RuleFiring(time: HistoryRig.at(11, 9), kind: .resumed, what: "Resumed", why: "c"),
            RuleFiring(time: HistoryRig.at(16, 7, 55), kind: .resumed, what: "Resumed", why: "d"),
        ]
        let groups = RuleFiringDay.groups(entries, now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(groups.map(\.title), ["Today", "Yesterday", "Wednesday, November 11"])
        XCTAssertEqual(groups[0].entries.map(\.why), ["b", "d"], "newest first inside a day")
        XCTAssertEqual(normal(RuleFiringDay.clock(HistoryRig.at(16, 8, 58), calendar: calendar, locale: Locale(identifier: "en_US"))), "8:58 AM")
    }

    func testTriggerWords() throws {
        let en = Locale(identifier: "en_US")
        func words(_ thing: RuleThing, _ started: Bool) -> String {
            normal(RuleFiringWording.why(RecordingRule(trigger: RuleTrigger(thing: thing, moment: .while), actions: [.dontRecord]), started: started, locale: en))
        }
        XCTAssertEqual(words(.place(PlaceRule(name: "Office", latitude: 0, longitude: 0, radius: 100)), true), "Arrived at Office")
        XCTAssertEqual(words(.place(PlaceRule(name: "Office", latitude: 0, longitude: 0, radius: 100)), false), "Left Office")
        XCTAssertEqual(words(.calendar(CalendarRule(calendarIDs: [], calendarTitles: ["Work"], titleWord: "", leadMinutes: 0, tailMinutes: 0)), true), "Work event started")
        XCTAssertEqual(words(.calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "", leadMinutes: 0, tailMinutes: 0)), false), "Event ended")
        XCTAssertEqual(words(.time(TimeWindowRule(weekdays: Set(2...6), start: 540, end: 1020)), false), "9 AM–5 PM ended")
        XCTAssertEqual(words(.focus(RuleFocus(id: "sleep", name: "Sleep")), true), "Sleep turned on")
        XCTAssertEqual(words(.carPlay, false), "CarPlay disconnected")
        XCTAssertEqual(words(.bluetooth(device: "AirPods"), true), "AirPods connected")
        XCTAssertEqual(words(.charging, true), "Charging started")
        XCTAssertEqual(words(.phoneBattery(below: 20), true), "Battery below 20%")
    }
}

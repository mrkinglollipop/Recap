import XCTest
@testable import Recap

/// PAUSE1: the pause choices' times and words, the pendant button's menu, and what the sheet model offers.
/// A fixed calendar and locale, so the wording is checked across midnight on any test machine.
final class PAUSE1Tests: XCTestCase {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()
    private static let locale = Locale(identifier: "en_US")
    private static func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }
    private static func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }
    private func titles(at now: Date) -> [String] {
        PauseChoices.shortcuts(now: now, calendar: Self.calendar, locale: Self.locale).map { Self.plain($0.title) ?? "" }
    }

    /// Catches a shortcut in the past or under ten minutes away, a duplicate time, or one that does not roll to tomorrow.
    func testShortcutsDropPastAndNearOnesAndRollToTomorrow() {
        XCTAssertEqual(titles(at: Self.at(16, 14, 45)), ["3:00 PM", "5:00 PM", "Tonight, 9:00 PM", "Tomorrow, 8:00 AM"])
        // 5:00 PM is five minutes away: dropped, and the next whole hour (also 5:00 PM) with it.
        XCTAssertEqual(titles(at: Self.at(16, 16, 55)), ["Tonight, 9:00 PM", "Tomorrow, 8:00 AM"])
        XCTAssertEqual(titles(at: Self.at(16, 20, 55)), ["Tomorrow, 8:00 AM"])
        // Late evening: the next whole hour is past midnight and says so.
        let late = PauseChoices.shortcuts(now: Self.at(16, 23, 30), calendar: Self.calendar, locale: Self.locale)
        XCTAssertEqual(late.map { Self.plain($0.title) }, ["Tomorrow, 12:00 AM", "Tomorrow, 8:00 AM"])
        XCTAssertEqual(late.map(\.date), [Self.at(17, 0, 0), Self.at(17, 8, 0)])
        // Small hours: 8:00 AM is later today, not a day away.
        let early = PauseChoices.shortcuts(now: Self.at(17, 1, 0), calendar: Self.calendar, locale: Self.locale)
        XCTAssertEqual(early.first { Self.plain($0.title) == "8:00 AM" }?.date, Self.at(17, 8, 0))
    }

    /// Catches the wheel picking a time earlier than now for today instead of tomorrow.
    func testWheelTimeEarlierThanNowMeansTomorrow() {
        let now = Self.at(16, 14, 45)
        XCTAssertEqual(PauseChoices.resolve(Self.at(16, 17, 0), now: now, calendar: Self.calendar), Self.at(16, 17, 0))
        XCTAssertEqual(PauseChoices.resolve(Self.at(16, 8, 0), now: now, calendar: Self.calendar), Self.at(17, 8, 0))
        XCTAssertEqual(PauseChoices.resolve(Self.at(16, 14, 45), now: now, calendar: Self.calendar), Self.at(17, 14, 45), "now itself is tomorrow")
        // Only the time of day counts, whatever day the wheel's date carries.
        XCTAssertEqual(PauseChoices.resolve(Self.at(20, 17, 0), now: now, calendar: Self.calendar), Self.at(16, 17, 0))
    }

    /// Catches "until" text that loses the day past midnight, or lengths whose end line is wrong.
    func testUntilTextAcrossMidnight() {
        let now = Self.at(16, 23, 30)
        func clock(_ date: Date) -> String? { Self.plain(PauseChoices.clock(date, now: now, calendar: Self.calendar, locale: Self.locale)) }
        XCTAssertEqual(clock(Self.at(16, 23, 45)), "11:45 PM")
        XCTAssertEqual(clock(Self.at(17, 8, 0)), "tomorrow, 8:00 AM")
        XCTAssertEqual(clock(Self.at(18, 9, 0)), "Wed 9:00 AM")
        XCTAssertEqual(PauseChoices.remaining(from: now, to: Self.at(17, 8, 0), short: true), "8 h 30 min")
        XCTAssertEqual(PauseChoices.remaining(from: now, to: Self.at(17, 8, 0), short: false), "8 hours 30 minutes")
        XCTAssertEqual(PauseChoices.remaining(from: now, to: Self.at(17, 0, 30), short: false), "1 hour")
        XCTAssertEqual(PauseChoices.remaining(from: now, to: now.addingTimeInterval(30), short: true), "1 min", "never 0 before the end")
        // The length buttons' end lines: clock time without AM/PM, rolling past midnight.
        XCTAssertEqual(PauseChoices.lengths.compactMap { Self.plain(PauseChoices.lengthEndLine($0, now: now, calendar: Self.calendar, locale: Self.locale)) },
                       ["until 11:45", "until 12:30", "until 3:30"])
        XCTAssertNil(PauseChoices.lengthEndLine(.untilResume, now: now))

        // The paused sheet and the menu header use the same words.
        var model = Self.model(now: now)
        model.pause = .pausedUntil(CaptureSession.milliseconds(Self.at(17, 8, 0)))
        XCTAssertEqual(Self.plain(model.untilText(calendar: Self.calendar, locale: Self.locale)), "Until tomorrow, 8:00 AM")
        XCTAssertTrue(model.detail.hasSuffix(" · 8 h 30 min left"), model.detail)
        let menu = PendantQuickMenu.make(pause: model.pause, connected: true, paired: true, now: now, calendar: Self.calendar, locale: Self.locale)
        XCTAssertEqual(Self.plain(menu?.header), "Paused until tomorrow, 8:00 AM")
    }

    /// Catches the picker starting off a five-minute step, or not on the current end when changing it.
    func testPickerStartsAnHourAheadOrOnTheCurrentEnd() {
        let now = Self.at(16, 14, 47)
        XCTAssertEqual(PauseChoices.initialPick(now: now, current: nil), Self.at(16, 15, 50))
        XCTAssertEqual(PauseChoices.initialPick(now: now, current: Self.at(16, 17, 0)), Self.at(16, 17, 0))
        XCTAssertEqual(PauseChoices.initialPick(now: now, current: Self.at(16, 14, 0)), Self.at(16, 15, 50), "a past end is not offered")
    }

    /// Catches the pendant button's menu offering pause with nothing to pause, or the wrong choices for the state.
    func testPendantButtonMenu() {
        let now = Self.at(16, 14, 45)
        let recording = PendantQuickMenu.make(pause: .recording, connected: true, paired: true, now: now)
        XCTAssertEqual(recording?.header, "Pause recording")
        XCTAssertEqual(recording?.items.map(PendantQuickMenu.title), ["For 15 Minutes", "For 1 Hour", "For 4 Hours", "Until…", "Until I Resume"])
        XCTAssertEqual(recording?.items.last, .length(.untilResume))
        XCTAssertNil(PendantQuickMenu.make(pause: .recording, connected: false, paired: true, now: now), "nothing connected to pause")
        XCTAssertNil(PendantQuickMenu.make(pause: .recording, connected: true, paired: false, now: now), "no paired pendant")
        XCTAssertNil(PendantQuickMenu.make(pause: nil, connected: true, paired: true, now: now), "pause unavailable")

        let timed = PendantQuickMenu.make(pause: .pausedUntil(CaptureSession.milliseconds(Self.at(16, 17, 0))), connected: false, paired: true,
                                          now: now, calendar: Self.calendar, locale: Self.locale)
        XCTAssertEqual(Self.plain(timed?.header), "Paused until 5:00 PM")
        XCTAssertEqual(timed?.items, [.resumeNow, .changeEnd, .clearEnd], "Resume stays offered while the pendant is away")
        XCTAssertEqual(timed?.items.map(PendantQuickMenu.title), ["Resume Now", "Change End Time…", "Until I Resume"])
        let open = PendantQuickMenu.make(pause: .pausedUntilResumed, connected: true, paired: true, now: now)
        XCTAssertEqual(open?.items, [.resumeNow, .changeEnd], "Until I Resume only when there is an end time")
    }

    /// Catches the sheet keeping a single Pause button while recording, or the paused choices showing at the wrong time.
    func testSheetOffersChoicesByState() {
        let now = Self.at(16, 14, 45)
        var model = Self.model(now: now)
        XCTAssertNil(model.mainButtonTitle)
        XCTAssertTrue(model.offersPauseChoices); XCTAssertFalse(model.offersPauseChanges)
        model.pause = .pausedUntil(CaptureSession.milliseconds(Self.at(16, 17, 0)))
        XCTAssertEqual(model.mainButtonTitle, "Resume Now")
        XCTAssertFalse(model.offersPauseChoices); XCTAssertTrue(model.offersPauseChanges)
        XCTAssertEqual(model.pauseDeadline, Self.at(16, 17, 0))
        XCTAssertTrue(model.detail.hasSuffix(" · 2 h 15 min left"), model.detail)
        // A rule's reason still wins over the countdown.
        model.ruleReason = .at("Home")
        XCTAssertEqual(model.detail, "Home")
        model.ruleReason = nil
        model.pauseOutcome = CapturePauseOutcome(text: "Change failed · still paused: x", whilePaused: true)
        XCTAssertEqual(model.visibleOutcome, "The new end time could not be saved; the pause keeps its old end.")
        // Not connected while recording: the way back, not pause choices.
        model = Self.model(now: now); model.connected = false; model.state = "Waiting for Omi"
        XCTAssertEqual(model.mainButtonTitle, "Try Again"); XCTAssertFalse(model.offersPauseChoices)
        model.connected = true; model.state = "Capturing"; model.firmwareState = .uploading(0.4)
        XCTAssertFalse(model.offersPauseChoices, "no pause choices while the firmware updates")
    }

    static func model(now: Date) -> PendantStatusModel {
        PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: nil, storageStatus: "Up to date", warning: nil,
                           pause: .recording, pauseLength: .oneHour, pauseOutcome: nil, now: CaptureSession.milliseconds(now))
    }
}

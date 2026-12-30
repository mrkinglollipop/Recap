import XCTest
@testable import Recap

/// The Lock Screen card's status rules (App/LockScreen/RecordingActivityController.swift).
final class RecordingCardTrackerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func input(paired: Bool = true, paused: Bool = false, until: Date? = nil, connected: Bool = true,
                       recording: Bool = true, battery: Int? = 80) -> RecordingCardInput {
        RecordingCardInput(paired: paired, paused: paused, pauseUntil: until, connected: connected, recording: recording, battery: battery)
    }

    func testNoPendantMeansNoCard() {
        var tracker = RecordingCardTracker()
        XCTAssertNil(tracker.update(input(paired: false), now: start))
    }

    func testStatusFollowsCapture() {
        var tracker = RecordingCardTracker()
        XCTAssertEqual(tracker.update(input(), now: start)?.status, .listening)
        XCTAssertEqual(tracker.update(input(recording: false), now: start)?.status, .notRecording)
        XCTAssertEqual(tracker.update(input(connected: false, recording: false), now: start)?.status, .notConnected)
        let until = start.addingTimeInterval(3600)
        let paused = tracker.update(input(paused: true, until: until, connected: false), now: start)
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(paused?.until, until)
    }

    func testSinceIsWhenTheStatusBeganAndSurvivesUpdates() {
        var tracker = RecordingCardTracker()
        tracker.update(input(), now: start)
        let later = tracker.update(input(battery: 60), now: start.addingTimeInterval(600))
        XCTAssertEqual(later?.since, start)
        let stopped = tracker.update(input(connected: false, recording: false), now: start.addingTimeInterval(900))
        XCTAssertEqual(stopped?.since, start.addingTimeInterval(900))
    }

    func testShortDropKeepsListeningSinceAndLongDropResetsIt() {
        var tracker = RecordingCardTracker()
        tracker.update(input(), now: start)
        tracker.update(input(connected: false, recording: false), now: start.addingTimeInterval(100))
        XCTAssertEqual(tracker.update(input(), now: start.addingTimeInterval(130))?.since, start)
        tracker.update(input(connected: false, recording: false), now: start.addingTimeInterval(200))
        let back = start.addingTimeInterval(200 + RecordingCardTracker.blip + 1)
        XCTAssertEqual(tracker.update(input(), now: back)?.since, back)
    }

    func testPauseRestartsListeningSinceEvenWhenShort() {
        var tracker = RecordingCardTracker()
        tracker.update(input(), now: start)
        tracker.update(input(paused: true), now: start.addingTimeInterval(100))
        let back = start.addingTimeInterval(120)
        XCTAssertEqual(tracker.update(input(), now: back)?.since, back)
        // A drop that turns into a pause also restarts it.
        tracker.update(input(connected: false, recording: false), now: start.addingTimeInterval(200))
        tracker.update(input(paused: true, connected: false), now: start.addingTimeInterval(210))
        let again = start.addingTimeInterval(230)
        XCTAssertEqual(tracker.update(input(), now: again)?.since, again)
    }

    func testAdoptedCardKeepsItsSince() {
        var tracker = RecordingCardTracker()
        let shown = RecordingActivityAttributes.ContentState(status: .listening, since: start, until: nil, battery: 50, updated: start)
        tracker.adopt(shown)
        XCTAssertEqual(tracker.update(input(), now: start.addingTimeInterval(3600))?.since, start)
    }

    func testOnlyRealChangesArePushed() throws {
        var tracker = RecordingCardTracker()
        let first = try XCTUnwrap(tracker.update(input(battery: 80), now: start))
        XCTAssertTrue(RecordingCardTracker.needsPush(first, over: nil))
        let small = try XCTUnwrap(tracker.update(input(battery: 78), now: start.addingTimeInterval(60)))
        XCTAssertFalse(RecordingCardTracker.needsPush(small, over: first))
        let big = try XCTUnwrap(tracker.update(input(battery: 74), now: start.addingTimeInterval(120)))
        XCTAssertTrue(RecordingCardTracker.needsPush(big, over: first))
        let refresh = try XCTUnwrap(tracker.update(input(battery: 80), now: start.addingTimeInterval(RecordingCardTracker.refresh)))
        XCTAssertTrue(RecordingCardTracker.needsPush(refresh, over: first))
        let stopped = try XCTUnwrap(tracker.update(input(recording: false), now: start.addingTimeInterval(130)))
        XCTAssertTrue(RecordingCardTracker.needsPush(stopped, over: first))
    }

    func testListeningGoesStaleWithoutUpdates() throws {
        var tracker = RecordingCardTracker()
        let listening = try XCTUnwrap(tracker.update(input(), now: start))
        let stale = try XCTUnwrap(RecordingCardTracker.staleDate(for: listening))
        XCTAssertGreaterThan(stale, start.addingTimeInterval(RecordingCardTracker.refresh))
        let off = try XCTUnwrap(tracker.update(input(connected: false, recording: false), now: start))
        XCTAssertNil(RecordingCardTracker.staleDate(for: off))
    }
}

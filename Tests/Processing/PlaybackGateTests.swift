import XCTest
import GRDB
@testable import Recap

/// FG1: a Forget closes the process-wide playback gate before its playback stop (R22) and keeps it
/// closed through the transaction and a second stop, so no player can start the audio being
/// forgotten in between. Real storage, repository, forget engine and audio engine throughout; the
/// only seams are the hooks named in each test.
///
/// Every wait here is on an event (a hook reached, a state reached), never on the clock. In Xcode Cloud pass 20261199 a
/// correct run missed a 10-second deadline while its simulator stalled (the simulator's accessibility speech helper
/// hung for 15 seconds and crashed in that same window). A real hang still fails, on the execution time allowance.
final class PlaybackGateTests: ForgetTestCase {
    struct Boom: Error {}
    /// Ten frames (200 ms) of real speech at wall clock 100000 ms; the Forget takes 100040 to 100080.
    let start: Int64 = 100_000, end: Int64 = 100_200
    let ranges = [ForgetRange(segmentID: 1, start: 100_040, end: 100_080)]

    override func setUp() {
        super.setUp()
        // Enforced where test timeouts are on (Xcode Cloud and the Mac runners); a whole FG1 test takes about a second.
        executionTimeAllowance = 60
    }

    /// Registers the known-speech capture file as segment 1 of the fixture's repository.
    func audio(_ f: ForgetFixture) throws {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: f.root)
        for i in 0..<10 { try store.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        try store.close()
        try f.repository.register(url: XCTUnwrap(store.segmentURLs().first))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM segment WHERE id=1"), 1)
    }
    /// A player on `gate` (registered at init), reading the fixture's repository; the test host is
    /// treated as frontmost so the only refusals are the generation and the gate.
    @MainActor func player(_ f: ForgetFixture, _ gate: PlaybackGate) -> TranscriptPlayback {
        let player = TranscriptPlayback(gate: gate)
        player.repository = f.repository; player.isActive = { true }
        XCTAssertTrue(gate.isRegistered(player))
        return player
    }
    /// Polls `condition` on the main actor until it holds (no deadline: see the class comment).
    @MainActor func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        while !condition() { try await Task.sleep(nanoseconds: 2_000_000) }
    }
    /// Waits until a hook reports `event`, or until `play` ends without reaching it, which fails the test with the
    /// play's outcome. True when the event happened.
    @MainActor func reached(_ what: String, _ event: FG1Event, before play: Task<Void, Error>) async -> Bool {
        Task { _ = await play.result; event.fire(false) }
        if await event.wait() { return true }
        let outcome = await play.result
        XCTFail("\(what): the play ended first: \(outcome)")
        return false
    }

    // MARK: - The window

    /// Catches the bug itself: a `play` started while a Forget is between its playback stop and its
    /// commit. The audio is prepared and playable (asserted first), the player is registered, and the
    /// play is asked from inside the Forget (its before-commit hook). It must start no sound and throw
    /// `CancellationError`. Without the gate's checks in `play` this plays (recorded in FG1-REPORT.md).
    @MainActor func testPlayWhileForgetIsBeforeItsCommitPlaysNothing() async throws {
        let f = try ForgetFixture(); try audio(f)
        let gate = PlaybackGate(); f.gate = gate
        let p = player(f, gate)
        let prepared = try await p.prepare(segment: 1, start: start, end: end)
        XCTAssertEqual(prepared.samples.count, 3200, "the audio is there and playable")
        var inside: (closed: Bool, starts: Int, playing: Bool, error: Error?)?
        let start = self.start, end = self.end
        f.beforeCommit = { @MainActor in
            var thrown: Error?
            do { try await p.play(segment: 1, start: start, end: end) } catch { thrown = error }
            inside = (gate.isClosed, p.soundStarts, p.isPlaying, thrown)
        }
        try await f.forgetter().forget(ranges: ranges)
        let seen = try XCTUnwrap(inside, "the hook ran inside the Forget")
        XCTAssertTrue(seen.closed, "the gate is closed while the Forget is before its commit")
        XCTAssertEqual(seen.starts, 0, "no sound started inside the Forget")
        XCTAssertFalse(seen.playing)
        XCTAssertTrue(seen.error is CancellationError, "a refused play throws CancellationError: \(String(describing: seen.error))")
        XCTAssertEqual(f.stops.count, 1, "R22's injected stop still runs")
        XCTAssertFalse(gate.isClosed)
    }

    /// Two players were both mid-preparation (gate open, early check passed) when the Forget closed
    /// the gate; the second is released while `close()` still waits on the first's decoder, and must
    /// play nothing. Before fix 1, `close()` stopped players one at a time, so the second was still
    /// unstopped here and only the late gate check refused it (this test failed with that check
    /// removed). Since fix 1 every player is stopped before any decoder is awaited, so the second's
    /// generation refuses it too and the late check is defence in depth (FG1-REPORT.md, Fix 1).
    @MainActor func testLateCheckRefusesAPlayPreparedBeforeTheGateClosed() async throws {
        let f = try ForgetFixture(); try audio(f)
        let gate = PlaybackGate(); f.gate = gate
        let first = player(f, gate), second = player(f, gate)
        XCTAssertTrue(gate.players.first === first, "close() stops `first` before `second`")
        let holdFirst = DispatchSemaphore(value: 0), holdSecond = DispatchSemaphore(value: 0)
        let firstHeld = FG1Event(), secondHeld = FG1Event()
        first.onLocalReadHold = { firstHeld.fire(); holdFirst.wait() }
        second.onLocalReadHold = { secondHeld.fire(); holdSecond.wait() }
        let start = self.start, end = self.end
        let playFirst = Task { @MainActor in try await first.play(segment: 1, start: start, end: end) }
        let playSecond = Task { @MainActor in try await second.play(segment: 1, start: start, end: end) }
        // A test that stops early still lets go of the decode threads before the fixture closes.
        addTeardownBlock { holdFirst.signal(); holdSecond.signal(); _ = await playFirst.result; _ = await playSecond.result }
        let firstReady = await reached("first holds its read", firstHeld, before: playFirst)
        let secondReady = await reached("second holds its read", secondHeld, before: playSecond)
        guard firstReady, secondReady else { return }
        let engine = f.forgetter(), ranges = self.ranges
        let forgetting = Task { try await engine.forget(ranges: ranges) }
        addTeardownBlock { holdFirst.signal(); holdSecond.signal(); _ = await forgetting.result }
        try await waitUntil { gate.isClosed }
        // close() is now waiting on `first`'s decoder; `second` is untouched.
        holdSecond.signal()
        let secondResult = await playSecond.result
        XCTAssertEqual(second.soundStarts, 0, "the late check refused the prepared play")
        XCTAssertFalse(second.isPlaying)
        XCTAssertThrowsError(try secondResult.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertTrue(f.stops.isEmpty, "the Forget is still closing the gate")
        holdFirst.signal()
        _ = try await forgetting.value
        let firstResult = await playFirst.result
        XCTAssertThrowsError(try firstResult.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(first.soundStarts, 0)
        XCTAssertFalse(gate.isClosed)
    }

    /// Fix 1. Catches `close()` awaiting one player's decoder before stopping the others. A (registered
    /// first) is preparing with its read held; B is already playing. Closing the gate silences B while
    /// A is still held, and `close()` returns only once A's decoder has let go.
    @MainActor func testCloseStopsEveryPlayerBeforeAwaitingAnyDecoder() async throws {
        let f = try ForgetFixture(); try audio(f)
        let gate = PlaybackGate()
        let a = player(f, gate), b = player(f, gate)
        XCTAssertTrue(gate.players.first === a, "close() reaches A before B")
        let start = self.start, end = self.end
        try await b.play(segment: 1, start: start, end: end)
        XCTAssertTrue(b.isPlaying, "B is sounding before the close")
        let hold = DispatchSemaphore(value: 0), held = FG1Event()
        let released = FG1Counter()
        a.onLocalReadHold = { held.fire(); hold.wait(); _ = released.next() }
        let playA = Task { @MainActor in try await a.play(segment: 1, start: start, end: end) }
        addTeardownBlock { hold.signal(); _ = await playA.result }
        let aHeld = await reached("A holds its read", held, before: playA)
        guard aHeld else { return }
        var closed = false
        let closing = Task { @MainActor in await gate.close(); closed = true }
        try await waitUntil { gate.isClosed }
        XCTAssertFalse(b.isPlaying, "B stopped while A's decoder is still held")
        XCTAssertEqual(released.value, 0, "A is still held")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(closed, "close() waits for A's held decoder")
        XCTAssertFalse(b.isPlaying)
        hold.signal()
        await closing.value
        XCTAssertTrue(closed)
        XCTAssertEqual(released.value, 1)
        let resultA = await playA.result
        XCTAssertThrowsError(try resultA.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(a.soundStarts, 0)
        XCTAssertEqual(b.soundStarts, 1)
        gate.open()
    }

    // MARK: - Prepared before, starts after

    /// Catches a play whose audio was decoded and validated before the gate closed and which then
    /// tries to start once the Forget is in its critical section. The caller's own eligibility check
    /// (the day page's `gate:` closure, the last `await` in `play`) is held while the Forget closes
    /// the gate, and released from inside the Forget, before its commit. Nothing plays.
    @MainActor func testPreparedPlayReleasedInsideTheForgetPlaysNothing() async throws {
        let f = try ForgetFixture(); try audio(f)
        let gate = PlaybackGate(); f.gate = gate
        let p = player(f, gate)
        let checking = FG1Event()
        var release: CheckedContinuation<Void, Never>?
        let start = self.start, end = self.end
        let playing = Task { @MainActor in
            try await p.play(segment: 1, start: start, end: end, gate: {
                checking.fire()
                await withCheckedContinuation { release = $0 }
                return true
            })
        }
        let pending = await reached("audio prepared; the caller's check is pending", checking, before: playing)
        guard pending else { return }
        var inside: (closed: Bool, starts: Int, error: Error?)?
        f.beforeCommit = { @MainActor in
            XCTAssertNotNil(release)
            release?.resume(); release = nil
            let result = await playing.result
            var thrown: Error?; if case .failure(let error) = result { thrown = error }
            inside = (gate.isClosed, p.soundStarts, thrown)
        }
        try await f.forgetter().forget(ranges: ranges)
        let seen = try XCTUnwrap(inside)
        XCTAssertTrue(seen.closed)
        XCTAssertEqual(seen.starts, 0, "the prepared play started no sound")
        XCTAssertTrue(seen.error is CancellationError, "\(String(describing: seen.error))")
        XCTAssertFalse(p.isPlaying)
    }

    /// Catches a decode that straddles the transaction. A play's decode is held mid-file when the
    /// Forget closes the gate: `close()` cancels it and waits for the decoder to let go, so R22's stop
    /// and the transaction do not run until the held decode is released; released, it plays nothing.
    @MainActor func testDecodeHeldWhenTheGateClosesUnwindsBeforeTheTransaction() async throws {
        let f = try ForgetFixture(); try audio(f)
        let gate = PlaybackGate(); f.gate = gate
        let p = player(f, gate)
        let decoding = FG1Event()
        let hold = DispatchSemaphore(value: 0)
        let frames = FG1Counter()
        p.onDecodeFrame = { if frames.next() == 1 { decoding.fire(); hold.wait() } }
        let start = self.start, end = self.end
        let playing = Task { @MainActor in try await p.play(segment: 1, start: start, end: end) }
        addTeardownBlock { hold.signal(); _ = await playing.result }
        let decodeHeld = await reached("decode reached its first frame", decoding, before: playing)
        guard decodeHeld else { return }
        var reachedCommit = false
        f.beforeCommit = { @MainActor in reachedCommit = true; XCTAssertEqual(p.soundStarts, 0) }
        let engine = f.forgetter(), ranges = self.ranges
        let forgetting = Task { try await engine.forget(ranges: ranges) }
        addTeardownBlock { hold.signal(); _ = await forgetting.result }
        try await waitUntil { gate.isClosed }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(f.stops.isEmpty, "R22's stop waits for the held decode")
        XCTAssertFalse(reachedCommit, "the transaction waits for the held decode")
        hold.signal()
        let playResult = await playing.result
        XCTAssertThrowsError(try playResult.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        _ = try await forgetting.value
        XCTAssertTrue(reachedCommit)
        XCTAssertEqual(p.soundStarts, 0)
        XCTAssertEqual(frames.value, 1, "cancellation reached the decode loop before the remaining frames")
    }

    // MARK: - Stop again after commit

    /// Catches a missing second stop. A player that got sound started past the gate (the test seam
    /// `bypassesGateForTesting`, standing for any start the checks did not reach) after the Forget's
    /// first stop is still playing at the commit; the Forget's stop after the commit silences it.
    @MainActor func testStopAfterCommitSilencesAStartThatSlippedIn() async throws {
        let f = try ForgetFixture(); try audio(f)
        let gate = PlaybackGate(); f.gate = gate
        let p = player(f, gate)
        p.bypassesGateForTesting = true
        var slipped: (starts: Int, playing: Bool)?
        let start = self.start, end = self.end
        f.beforeCommit = { @MainActor in
            try await p.play(segment: 1, start: start, end: end)
            slipped = (p.soundStarts, p.isPlaying)
        }
        try await f.forgetter().forget(ranges: ranges)
        let seen = try XCTUnwrap(slipped)
        XCTAssertEqual(seen.starts, 1, "the seam really started sound after the first stop")
        XCTAssertTrue(seen.playing)
        XCTAssertFalse(p.isPlaying, "the stop after the commit silenced it")
        XCTAssertFalse(gate.isClosed)
    }

    // MARK: - Reopens

    /// Catches a gate left closed (playback dead until relaunch) by any way out of a Forget: success,
    /// a thrown commit, a thrown after-commit hook, a thrown before-commit hook and a cancelled task.
    /// After each, the gate's count is zero and a real `play` starts sound.
    @MainActor func testGateReopensAfterSuccessAndEveryFailure() async throws {
        for way in ["success", "commit throws", "afterCommitHook throws", "beforeCommitHook throws", "cancelled"] {
            let f = try ForgetFixture(); try audio(f)
            let gate = PlaybackGate(); f.gate = gate
            let p = player(f, gate)
            switch way {
            case "commit throws":
                try f.write { try $0.execute(sql: "CREATE TRIGGER fg1_fail BEFORE INSERT ON forgotten_range BEGIN SELECT RAISE(ABORT,'fg1'); END") }
            case "afterCommitHook throws": f.afterCommit = { if $0 { throw Boom() } }
            case "beforeCommitHook throws": f.beforeCommit = { throw Boom() }
            case "cancelled": f.beforeCommit = { try Task.checkCancellation() }
            default: break
            }
            let engine = f.forgetter(), ranges = self.ranges
            let forgetting = Task { try await engine.forget(ranges: ranges) }
            if way == "cancelled" { forgetting.cancel() }
            let result = await forgetting.result
            switch (way, result) {
            case ("success", .success): break
            case ("success", .failure(let error)): XCTFail("\(way): \(error)")
            case ("cancelled", .failure(let error)): XCTAssertTrue(error is CancellationError, "\(way): \(error)")
            case (_, .failure): break
            case (_, .success): XCTFail("\(way): the Forget should have thrown")
            }
            XCTAssertFalse(gate.isClosed, way)
            XCTAssertEqual(gate.closures, 0, way)
            XCTAssertEqual(f.stops.count, 1, way)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), ["success", "afterCommitHook throws"].contains(way) ? 1 : 0, way)
            do { try await p.play(segment: 1, start: start, end: end) } catch { XCTFail("\(way): play after the Forget: \(error)") }
            XCTAssertEqual(p.soundStarts, 1, way)
            XCTAssertTrue(p.isPlaying, way)
            p.stop()
        }
    }

    /// Catches a resume that starts sound without a paused playback behind it, or one that survives the gate
    /// closing: with nothing paused (never played, or dropped by a stop) resume plays nothing.
    @MainActor func testResumeWithNothingPausedPlaysNothing() async {
        let gate = PlaybackGate()
        let p = TranscriptPlayback(gate: gate)
        XCTAssertFalse(p.resume(), "never played")
        await gate.close()
        XCTAssertFalse(p.resume(), "a closed gate")
        gate.open()
        p.pause(); p.stop()
        XCTAssertFalse(p.resume(), "a stop drops the paused state")
        XCTAssertEqual(p.soundStarts, 0); XCTAssertFalse(p.isPlaying)
    }

    // MARK: - Nesting

    /// Catches a Bool gate (or one that goes negative): two overlapping closes stay closed until both
    /// open, an extra open never leaves debt, and a Forget nested inside an outside close leaves the
    /// gate closed for the outside one.
    @MainActor func testOverlappingClosesNest() async throws {
        let gate = PlaybackGate()
        let p = TranscriptPlayback(gate: gate)  // no repository: an unrefused play throws invalidAudio, not CancellationError
        await gate.close(); await gate.close()
        XCTAssertEqual(gate.closures, 2)
        gate.open()
        XCTAssertTrue(gate.isClosed, "one of two still in flight")
        do { try await p.play(segment: 1, start: start, end: end); XCTFail("closed") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        gate.open()
        XCTAssertFalse(gate.isClosed)
        do { try await p.play(segment: 1, start: start, end: end); XCTFail("no repository") }
        catch { XCTAssertFalse(error is CancellationError, "the open gate let the play through to its preparation: \(error)") }
        gate.open()
        XCTAssertEqual(gate.closures, 0, "never below zero")
        await gate.close()
        XCTAssertTrue(gate.isClosed, "an extra open left no debt")
        gate.open()

        let f = try ForgetFixture(); try audio(f)
        f.gate = gate
        await gate.close()
        try await f.forgetter().forget(ranges: ranges)
        XCTAssertTrue(gate.isClosed, "the Forget's open leaves the outside close in place")
        XCTAssertEqual(gate.closures, 1)
        gate.open()
        XCTAssertFalse(gate.isClosed)
    }

    // MARK: - Every player

    /// Catches a player the gate cannot reach. The app has one `TranscriptPlayback`, made by the
    /// transcripts model and handed to the day page (`DayMomentPlayer`) and the recap player
    /// (`RecapPlayer`); each of the three paths starts real sound through it, and the shared gate's
    /// `close()` stops it. Any other instance registers itself too.
    @MainActor func testEveryAppPlayerIsRegisteredAndStoppedByClose() async throws {
        let f = try ForgetFixture(); try audio(f)
        let shared = PlaybackGate.shared
        XCTAssertFalse(shared.isClosed)
        let model = TranscriptsModel()
        let playback = model.playback
        XCTAssertTrue(shared.isRegistered(playback), "the transcripts model's player")
        playback.repository = f.repository; playback.isActive = { true }
        let chunk = TranscriptChunk(id: 1, segmentID: 1, start: 100, end: 100.2, text: "x", audioPath: "")

        // The transcripts list.
        await model.play(chunk)
        XCTAssertEqual(model.playing, 1, model.status)
        XCTAssertTrue(playback.isPlaying)
        await shared.close()
        XCTAssertFalse(playback.isPlaying, "transcripts list stopped")
        shared.open()

        // The day page.
        let day = DayMomentPlayer(playback: playback)
        day.play(RollupStore.Anchor(segmentID: 1, startTime: start, endTime: end))
        await day.current?.value
        XCTAssertNil(day.error)
        XCTAssertEqual(playback.soundStarts, 2)
        XCTAssertTrue(playback.isPlaying)
        await shared.close()
        XCTAssertFalse(playback.isPlaying, "day page stopped")
        shared.open()

        // The recap player.
        // A minute-long line, so the recap's own clock neither moves to another line nor ends while the test runs.
        let line = TranscriptChunk(id: 2, segmentID: 1, start: 100, end: 160, text: "x", audioPath: "")
        let recap = RecapPlayer(conversation: RecapConversation(id: "c", startMilliseconds: start, endMilliseconds: 160_000, lines: [line]),
                                playback: playback)
        recap.toggle()
        try await waitUntil { playback.soundStarts == 3 }  // the recap started sound
        XCTAssertTrue(playback.isPlaying)
        await shared.close()
        XCTAssertFalse(playback.isPlaying, "recap player stopped")
        shared.open()
        recap.pause()

        let others = (0..<3).map { _ in TranscriptPlayback() }
        for other in others { XCTAssertTrue(shared.isRegistered(other)) }
        XCTAssertFalse(shared.isClosed)
    }
}

/// A one-time event that a hook on another thread reports and a test awaits. The first report wins: true when the
/// event happened, false from `reached` when the play ended without it.
final class FG1Event: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    func fire(_ happened: Bool = true) {
        let waiting: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard value == nil else { return nil }
            value = happened
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: happened)
    }
    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let now: Bool? = lock.withLock {
                if value == nil { waiter = continuation }
                return value
            }
            if let now { continuation.resume(returning: now) }
        }
    }
}

/// A counter shared with a decode thread.
final class FG1Counter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

import XCTest
import GRDB
@testable import Recap

/// TSK1: one Live Activity row per catch-up, a heartbeat while it works, no failed rows piling
/// up, backoff for failing passes, and heavy on-device work slowed when hot or on battery.
@MainActor final class TSK1Tests: XCTestCase {
    @MainActor private final class Rows {
        var requests = 0, open = 0, maxOpen = 0
        var completions: [Bool] = []
        var completionSubtitles: [String?] = []
        var completionFractions: [Double] = []
        var titles: [String] = []
        var subtitles: [String] = []
        var beat: (@MainActor () -> Void)?
        var stopped = 0
        var expiration: (@Sendable () -> Void)?
        var time = Date(timeIntervalSince1970: 1_000_000)
        let progress = Progress(totalUnitCount: 0)
        func assertion(launchOnSubmit: Bool = true) -> ContinuedTranscription {
            var launch: ContinuedTranscription.Launch?
            return ContinuedTranscription(register: { _, body in launch = body; return true }, submit: { _ in
                self.requests += 1; self.open += 1; self.maxOpen = max(self.maxOpen, self.open)
                if launchOnSubmit {
                    launch?(.init(progress: self.progress, expiration: { self.expiration = $0 }, subtitle: { self.subtitles.append($0) },
                                  retitle: { title, subtitle in self.titles.append(title); self.subtitles.append(subtitle) },
                                  complete: {
                                      self.completions.append($0)
                                      self.completionSubtitles.append(self.subtitles.last)
                                      self.completionFractions.append(self.progress.fractionCompleted)
                                      self.open -= 1
                                  }))
                }
            }, cancel: { _ in }, now: { self.time }, pulse: { beat in
                self.beat = beat
                return { self.stopped += 1; self.beat = nil }
            }, minimumBacklog: 0) // the row's lifecycle on 1 s fixtures; the backlog rule is in BackgroundTimingTests
        }
    }
    @MainActor private final class Scheduler: TranscriptCatchUpScheduling {
        var fire: (() -> Void)?
        var delays: [TimeInterval] = []
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
            fire = action; delays.append(seconds)
            return { self.fire = nil }
        }
    }

    func testHeartbeatKeepsRowAliveWithoutMovingThePercentage() async {
        let rows = Rows(), assertion = rows.assertion()
        _ = await assertion.start(value: .init(completed: 2, total: 10), expire: {})
        assertion.update(.init(completed: 10, total: 10))
        XCTAssertEqual(rows.progress.completedUnitCount, 10_000)
        XCTAssertLessThanOrEqual(rows.progress.fractionCompleted, 0.99, "An active row must not round to 100%")
        // TASKFAIL1: iOS expires a row whose completed count stops moving, and an expired row
        // always reads "Task failed". Each beat moves both counts so the shown fraction holds.
        let fraction = rows.progress.fractionCompleted
        let beat = try? XCTUnwrap(rows.beat)
        beat?(); beat?()
        XCTAssertEqual(rows.progress.completedUnitCount, 10_002)
        XCTAssertEqual(rows.progress.fractionCompleted, fraction, accuracy: 0.001)
        XCTAssertLessThanOrEqual(rows.progress.fractionCompleted, 0.99, "A heartbeat must not push the row above 99%")
        // A pass with no real activity for the stall limit stops ticking, so a stuck row expires.
        rows.time += ContinuedTranscription.stallLimit + 1
        beat?(); XCTAssertEqual(rows.progress.completedUnitCount, 10_002)
        assertion.noteActivity()
        beat?(); XCTAssertEqual(rows.progress.completedUnitCount, 10_003)
        assertion.end(.finished)
        XCTAssertEqual(rows.stopped, 1, "The heartbeat stops with its row")
        XCTAssertEqual(rows.progress.fractionCompleted, 1)
        XCTAssertEqual(rows.completions, [true])
        XCTAssertEqual(rows.titles.last, "Transcription complete")
        XCTAssertEqual(rows.completionSubtitles, ["100%"])
        XCTAssertEqual(rows.completionFractions, [1])
    }

    func testHandoffAt99PercentKeepsTheNotificationPaused() async throws {
        let rows = Rows(), assertion = rows.assertion()
        _ = await assertion.start(value: .init(completed: 99, total: 100), expire: {})
        XCTAssertEqual(rows.subtitles.last, "99%")
        assertion.end(.handedOff)
        XCTAssertEqual(rows.titles.last, ContinuedTranscription.pausedTitle)
        XCTAssertEqual(rows.completionSubtitles, [ContinuedTranscription.pausedSubtitle])
        XCTAssertLessThan(try XCTUnwrap(rows.completionFractions.last), 1)
        XCTAssertEqual(rows.completions, [true], "The system task handed off successfully")
    }

    func testFinishReplacesTheLastReported99PercentBeforeCompleting() async {
        let rows = Rows(), assertion = rows.assertion()
        _ = await assertion.start(value: .init(completed: 99, total: 100), expire: {})
        XCTAssertEqual(rows.subtitles.last, "99%")
        assertion.end(.finished)
        XCTAssertEqual(rows.titles.last, "Transcription complete")
        XCTAssertEqual(rows.completionSubtitles, ["100%"])
        XCTAssertEqual(rows.completionFractions, [1])
        XCTAssertEqual(rows.completions, [true])
    }

    func testContentStateNeverCombinesDoneAndPercent() {
        let progress = TranscriptionProgress(completed: 89, total: 100)
        let active = TranscriptionContentState(progress: progress, isDone: false)
        XCTAssertFalse(active.isDone)
        XCTAssertEqual(active.percent, "89%")
        let done = TranscriptionContentState(progress: progress, isDone: true)
        XCTAssertTrue(done.isDone)
        XCTAssertNil(done.percent)
    }

    func testExpirationHandsOffSuccessfullyAndForegroundRetryDoesNotStackAnother() async throws {
        let rows = Rows(), assertion = rows.assertion()
        var expired = 0
        _ = await assertion.start(value: .init(completed: 99, total: 100), expire: { expired += 1 })
        XCTAssertEqual(rows.subtitles.last, "99%")
        rows.expiration?()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(expired, 1)
        XCTAssertEqual(rows.titles.last, ContinuedTranscription.pausedTitle)
        XCTAssertEqual(rows.completionSubtitles, [ContinuedTranscription.pausedSubtitle])
        XCTAssertLessThan(try XCTUnwrap(rows.completionFractions.last), 1)
        XCTAssertEqual(rows.completions, [true], "Durably checkpointed work is a successful handoff, not a failed task")
        assertion.update(.init(completed: 199, total: 200))
        XCTAssertEqual(rows.subtitles.last, ContinuedTranscription.pausedSubtitle, "Late progress must not replace the paused subtitle")
        assertion.end(.handedOff)
        XCTAssertEqual(rows.completions, [true], "Ending the cancelled pass must not complete twice")
        let retried = await assertion.start(value: .init(completed: 1, total: 10), expire: {})
        XCTAssertFalse(retried, "The foreground pass continues without stacking a second system row")
        XCTAssertEqual(rows.requests, 1)
        XCTAssertEqual(rows.maxOpen, 1)
        assertion.end(.finished)
    }

    private func chunk(_ storage: RecapStorage, _ repository: TranscriptRepository, at start: Int) throws -> URL {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: storage.audioDirectory)
        for index in 0..<50 {
            try store.append(.init(arrivalUnixMilliseconds: UInt64(start + index * 20), packetID: UInt16(index), source: .ring, opus: packet))
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: url)
        return url
    }

    /// The capture store's idle close posts `didCloseFile` on its own queue, while the main thread may be waiting on
    /// that queue (`CaptureStore.append`, `flushLive`). No observer of a file close may make the post wait for the main
    /// thread: here the main thread blocks until the post returns (a deadlock before, as Transcripts observed on
    /// `.main`). The close still starts the catch-up once the main thread is free.
    func testAFileClosePostedOffTheMainThreadNeverWaitsForIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tsk1-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(storage: storage)
        let url = try chunk(storage, repository, at: 100_000)
        let coordinator = TranscriptionCoordinator(repository: repository) { ParakeetEngine(provenance: .apple) { _ in "Chunk words" } }
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { active }, scheduler: Scheduler(), continued: Rows().assertion())
        defer { active = false; model.enteredBackground() }
        XCTAssertTrue(try repository.hasPendingAudio())

        let posted = DispatchSemaphore(value: 0)
        DispatchQueue(label: "test.capture-store").async {
            NotificationCenter.default.post(name: CaptureStore.didCloseFile, object: url)
            posted.signal()
        }
        XCTAssertEqual(posted.wait(timeout: .now() + 5), .success, "The post returned while the main thread was blocked")

        let deadline = Date().addingTimeInterval(10)
        while (try repository.hasPendingAudio() || model.busy) && Date() < deadline { await Task.yield() }
        XCTAssertFalse(try repository.hasPendingAudio(), "The close still woke the catch-up on the main actor")
    }

    /// Offline audio comes off the pendant as several chunk files. A chunk that fails is retried,
    /// new chunks keep arriving, and the whole catch-up shows exactly one row, which ends when done.
    func testMultiChunkCatchUpWithFailuresKeepsOneLiveActivity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tsk1-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(storage: storage)
        var urls = try [100_000, 110_000, 120_000].map { try chunk(storage, repository, at: $0) }
        var calls = 0
        let coordinator = TranscriptionCoordinator(repository: repository) {
            ParakeetEngine(provenance: .apple) { _ in
                calls += 1
                if calls == 2 { throw ProviderError.transport } // the second chunk fails once
                return "Chunk words"
            }
        }
        let rows = Rows(), scheduler = Scheduler()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { active }, scheduler: scheduler, continued: rows.assertion())
        defer { active = false; model.enteredBackground() }
        model.catchUp()
        var deadline = Date().addingTimeInterval(10)
        while (model.busy || scheduler.fire == nil) && Date() < deadline { await Task.yield() }
        XCTAssertTrue(try repository.hasPendingAudio(), "The failed chunk is still waiting")
        XCTAssertEqual(rows.completions, [], "The row stays up while the catch-up retries")
        XCTAssertNotNil(rows.beat, "The waiting row keeps its heartbeat")
        XCTAssertEqual(scheduler.delays.last, 30)
        // A fourth chunk arrives from the pendant and wakes the next pass.
        urls.append(try chunk(storage, repository, at: 130_000))
        NotificationCenter.default.post(name: CaptureStore.didCloseFile, object: urls.last)
        deadline = Date().addingTimeInterval(10)
        while (try repository.hasPendingAudio() || model.busy || rows.open > 0) && Date() < deadline { await Task.yield() }
        XCTAssertFalse(try repository.hasPendingAudio())
        XCTAssertEqual(rows.requests, 1, "One Live Activity covers the whole catch-up")
        XCTAssertEqual(rows.maxOpen, 1)
        XCTAssertEqual(rows.completions, [true], "When the catch-up finishes, its activity ends")
        XCTAssertGreaterThanOrEqual(calls, 5)
        for url in urls { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "A failed chunk's audio is never deleted") }
    }

    private final class OpenFile { var name: String? }
    private final class Gate {
        var continuation: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { continuation = $0 } }
        func release() { continuation?.resume(); continuation = nil }
    }
    /// One closed chunk and the file the pendant is still writing. The open file stays pending
    /// until it closes, so a caught-up pass leaves `overallTranscription` set.
    private func recordingFixture(gate: Gate? = nil, rewriteHeld: Bool = false) throws -> (RecapStorage, TranscriptRepository, TranscriptionCoordinator) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tsk1-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let open = OpenFile()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { $0.lastPathComponent == open.name })
        let closed = try chunk(storage, repository, at: 100_000)
        let recording = try chunk(storage, repository, at: 110_000)
        XCTAssertNotEqual(closed, recording)
        open.name = recording.lastPathComponent
        if rewriteHeld {
            // A forget rewrite waits on the closed file while a reader holds it, so catch-up
            // skips that file without an error.
            let segment = try XCTUnwrap(repository.segments().first { $0.1.lastPathComponent == closed.lastPathComponent }?.0)
            try repository.database.queue.write { db in
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(?,100020,100060)", arguments: [segment])
            }
            repository.rewriter.beginRead(closed)
            addTeardownBlock { repository.rewriter.endRead(closed) }
        }
        var calls = 0
        let coordinator = TranscriptionCoordinator(repository: repository) {
            ParakeetEngine(provenance: .apple) { _ in
                calls += 1
                if calls == 1, let gate { await gate.wait() }
                return "Chunk words"
            }
        }
        return (storage, repository, coordinator)
    }

    /// While the pendant streams, a pass that transcribed every closed file ends the row as done,
    /// not as paused: only the file still being recorded is pending.
    func testCaughtUpWhileRecordingFinishesTheRow() async throws {
        let (storage, repository, coordinator) = try recordingFixture()
        let rows = Rows(), scheduler = Scheduler()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { active }, scheduler: scheduler, continued: rows.assertion())
        defer { active = false; model.enteredBackground() }
        model.catchUp()
        let deadline = Date().addingTimeInterval(10)
        while (model.busy || rows.completions.isEmpty) && Date() < deadline { await Task.yield() }
        XCTAssertNotNil(model.overallTranscription, "The file still recording stays pending")
        XCTAssertEqual(rows.requests, 1)
        XCTAssertEqual(rows.completions, [true])
        XCTAssertEqual(rows.completionFractions, [1], "No closed audio is left, so the row reads as complete")
    }

    /// A successful pass that skipped a closed file (its forget rewrite is held by a reader) has
    /// closed audio left beside the recording file, so the row hands off instead of finishing.
    func testCaughtUpPassThatSkippedClosedAudioDoesNotFinishTheRow() async throws {
        let (storage, repository, coordinator) = try recordingFixture(rewriteHeld: true)
        let rows = Rows(), scheduler = Scheduler()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { active }, scheduler: scheduler, continued: rows.assertion())
        defer { active = false; model.enteredBackground() }
        model.catchUp()
        let deadline = Date().addingTimeInterval(10)
        while (model.busy || rows.completions.isEmpty) && Date() < deadline { await Task.yield() }
        let closedLeft = try repository.hasPendingClosedAudio()
        XCTAssertTrue(closedLeft, "The skipped closed file is still waiting")
        XCTAssertEqual(rows.completions, [true], "The system task hands off")
        let fraction = try XCTUnwrap(rows.completionFractions.last)
        XCTAssertLessThan(fraction, 1, "Closed audio is left, so the row must not read as complete")
    }

    /// Leaving Recap mid-pass keeps the granted row; when that pass then catches up off screen,
    /// with only the recording file pending, the row still ends as done.
    func testBackgroundedPassThatCatchesUpFinishesTheRow() async throws {
        let gate = Gate()
        let (storage, repository, coordinator) = try recordingFixture(gate: gate)
        let rows = Rows(), scheduler = Scheduler(), assertion = rows.assertion()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { active }, scheduler: scheduler, continued: assertion)
        defer { active = false; model.enteredBackground() }
        model.catchUp()
        var deadline = Date().addingTimeInterval(10)
        while gate.continuation == nil && Date() < deadline { await Task.yield() }
        XCTAssertTrue(assertion.isRunning)
        active = false; model.enteredBackground()
        XCTAssertTrue(model.busy, "The pass keeps running under the granted row")
        XCTAssertEqual(rows.completions, [])
        gate.release()
        deadline = Date().addingTimeInterval(10)
        while (model.busy || rows.completions.isEmpty) && Date() < deadline { await Task.yield() }
        XCTAssertNotNil(model.overallTranscription, "The file still recording stays pending")
        XCTAssertEqual(rows.completions, [true])
        XCTAssertEqual(rows.completionFractions, [1], "No closed audio is left, so the row reads as complete")
    }

    func testFailingPassesBackOffAndNeverStop() {
        // Zero is the ordinary caught-up poll; the first through fifth consecutive failures
        // must wait 30 s, 1 min, 2 min, 5 min, and 15 min respectively.
        XCTAssertEqual((0...6).map { TranscriptsModel.retryDelay(failedPasses: $0) }, [30, 30, 60, 120, 300, 900, 900])
        XCTAssertEqual(TranscriptsModel.retryLabel(30), "30 sec")
        XCTAssertEqual(TranscriptsModel.retryLabel(900), "15 min")
        XCTAssertEqual(TranscriptsModel.failureMessage(ProviderError.authentication), "Cloud transcription needs a working OpenRouter key. Check it in Settings.")
        XCTAssertEqual(TranscriptsModel.failureMessage(CocoaError(.fileReadNoSuchFile)), "Some audio is missing from this iPhone, so it can't be transcribed.")
    }

    func testStatusNamesTheEngineThatIsRunning() {
        let cloud = TranscriberRoute(engine: .cloud(model: "x-ai/grok-stt-2.0"), wantedRank: 30, reason: nil, line: "")
        XCTAssertEqual(TranscriptsModel.runningStatus(route: cloud), "Transcribing in the cloud…")
        let phone = TranscriberRoute(engine: .parakeet, wantedRank: 30, reason: "Waiting for network", line: "")
        XCTAssertEqual(TranscriptsModel.runningStatus(route: phone), "Transcribing on this iPhone…")
    }

    func testCloudStandInIsShortAndGrowsOnlyWithRepeatedFailures() {
        XCTAssertEqual((0...6).map { TranscriberRuntime.cloudCooldown(failures: $0) }, [0, 0, 0, 600, 1_200, 1_800, 1_800])
        XCTAssertFalse(TranscriberRuntime.shouldFallback(kind: .rateLimited, failures: 2))
        XCTAssertTrue(TranscriberRuntime.shouldFallback(kind: .rateLimited, failures: 3))
        XCTAssertTrue(TranscriberRuntime.shouldFallback(kind: .keyRejected, failures: 1))
    }

    @MainActor func testCloudFailureThresholdOfflineAndResets() {
        TranscriberRuntime.resetCloudFailure()
        XCTAssertFalse(TranscriberRuntime.cloudFailed(URLError(.timedOut)))
        XCTAssertFalse(TranscriberRuntime.cloudFailed(URLError(.timedOut)))
        XCTAssertNil(TranscriberRuntime.activeCloudFailure, "Home stays quiet below the fallback threshold")
        XCTAssertTrue(TranscriberRuntime.cloudFailed(URLError(.timedOut)))
        XCTAssertEqual(TranscriberRuntime.cloudFailureCount, 3)
        XCTAssertNotNil(TranscriberRuntime.activeCloudFailure)
        TranscriberRuntime.cloudSucceeded()
        XCTAssertEqual(TranscriberRuntime.cloudFailureCount, 0)

        XCTAssertTrue(TranscriberRuntime.cloudFailed(CloudTranscriptionError.http(status: 402, message: nil)))
        XCTAssertTrue(TranscriberRuntime.cloudFailureIsActive(at: .now.addingTimeInterval(1_799)))
        XCTAssertFalse(TranscriberRuntime.cloudFailureIsActive(at: .now.addingTimeInterval(1_801)),
                       "a permanent refusal gets a bounded recovery probe")
        TranscriberRuntime.resetCloudFailure()
        XCTAssertTrue(TranscriberRuntime.cloudFailed(URLError(.notConnectedToInternet)))
        XCTAssertEqual(TranscriberRuntime.cloudFailureCount, 0, "offline does not consume the threshold")
        XCTAssertNil(TranscriberRuntime.activeCloudFailure)
        TranscriberRuntime.resetCloudFailure()
    }

    func testDurationsReadAsMinutesOrHours() {
        XCTAssertEqual(TranscriptDuration.label(seconds: 3_331), "56 min")
        XCTAssertEqual(TranscriptDuration.label(seconds: 45), "45 sec")
        XCTAssertEqual(TranscriptDuration.label(seconds: 3_600), "1 hr")
        XCTAssertEqual(TranscriptDuration.label(seconds: 3_900), "1 hr 5 min")
        XCTAssertEqual(TranscriptDuration.catchingUp(.init(completed: 34, total: 100)), "Catching up… 34%")
        XCTAssertEqual(TranscriptDuration.catchingUp(nil), "Catching up…")
    }

    func testHeavyWorkSlowsWhenHotOrOnBatteryButNeverStops() async throws {
        typealias C = HeavyWorkPacing.Conditions
        XCTAssertEqual(HeavyWorkPacing.delay(C(thermal: .nominal, onBattery: false)), 0)
        XCTAssertEqual(HeavyWorkPacing.delay(C(thermal: .fair, onBattery: true)), 1)
        XCTAssertEqual(HeavyWorkPacing.delay(C(thermal: .serious, onBattery: false)), 5)
        XCTAssertEqual(HeavyWorkPacing.delay(C(thermal: .critical, onBattery: true)), 15)
        var waits: [TimeInterval] = []
        try await HeavyWorkPacing.pace(conditions: C(thermal: .serious, onBattery: true)) { waits.append($0) }
        try await HeavyWorkPacing.pace(conditions: C(thermal: .nominal, onBattery: false)) { waits.append($0) }
        XCTAssertEqual(waits, [5], "A hot iPhone waits, then the batch runs; a cool one on the charger never waits")
    }

    func testCloudFallbackWaitsBeforeTheOnDeviceStandIn() async throws {
        var paced = 0
        let engine = FallbackSTTEngine(wantedRank: 30, primary: { throw ProviderError.transport },
                                       fallback: { ParakeetEngine(provenance: .parakeet) { _ in "Local words" } })
        engine.pace = { paced += 1 }
        try await engine.ingest(PCMChunk(samples: Array(repeating: 0, count: 16_000), sampleRate: 16_000, startUnixMilliseconds: 0))
        try await engine.finish()
        XCTAssertEqual(paced, 1)
    }

    func testTransientBelowThresholdStopsThePassWithoutStartingFallback() async throws {
        var fallbackStarts = 0
        let engine = FallbackSTTEngine(wantedRank: 30, primary: { throw URLError(.timedOut) }, fallback: {
            fallbackStarts += 1
            return ParakeetEngine(provenance: .apple) { _ in "must not run" }
        }, primaryFailed: { _ in false })
        engine.pace = { XCTFail("below-threshold failures are spaced by the retry timer") }
        try await engine.ingest(PCMChunk(samples: [0], sampleRate: 16_000, startUnixMilliseconds: 0))
        do { try await engine.finish(); XCTFail("the pass must wait") }
        catch TranscriptionError.unavailable { }
        XCTAssertEqual(fallbackStarts, 0)
    }

    func testCloudFallbackKeepsTheOnDeviceRankUntilOwnerImprovesIt() async throws {
        let engine = FallbackSTTEngine(wantedRank: 30, primary: { throw ProviderError.transport },
                                       fallback: { ParakeetEngine(provenance: .parakeet) { _ in "Local words" } },
                                       fallbackUsesOwnRank: true)
        engine.pace = { }
        try await engine.ingest(PCMChunk(samples: Array(repeating: 0, count: 16_000), sampleRate: 16_000, startUnixMilliseconds: 0))
        try await engine.finish()
        XCTAssertEqual(engine.provenance, .parakeet)
        XCTAssertEqual(engine.wantedRank, STTProvenance.parakeet.rank,
                       "Cloud recovery must not create an automatic paid second pass")
    }

    func testAppleSelectedCloudFallbackDoesNotStartParakeet() async throws {
        var parakeetStarts = 0, appleStarts = 0
        let draft = DraftTranscriber(database: nil, engines: .init(
            route: { _ in TranscriberRoute.resolve(choice: .cloud, onDeviceOnly: false, hasNetwork: false,
                hasKey: true, parakeetCached: true, appleFallback: true, model: "cloud", modelName: "Cloud") },
            cloud: { _ in XCTFail("offline routing must not call Cloud"); throw ProviderError.transport },
            parakeet: {
                parakeetStarts += 1
                return ParakeetEngine(provenance: .parakeet) { _ in "Parakeet words" }
            },
            apple: {
                appleStarts += 1
                return ParakeetEngine(provenance: .apple) { _ in "Apple words" }
            },
            phoneFallback: {
                appleStarts += 1
                return ParakeetEngine(provenance: .apple) { _ in "Apple words" }
            }))
        let engine = try await draft.engine(start: 0, end: 1)
        guard let engine = engine as? FallbackSTTEngine else { return XCTFail("expected routed engine") }
        engine.pace = { }
        try await engine.ingest(PCMChunk(samples: Array(repeating: 0, count: 16_000), sampleRate: 16_000, startUnixMilliseconds: 0))
        try await engine.finish()
        XCTAssertEqual(parakeetStarts, 0)
        XCTAssertEqual(appleStarts, 1)
        XCTAssertEqual(engine.provenance, .apple)
    }

    func testExplicitParakeetRouteIgnoresApplePhoneFallbackPreference() async throws {
        var parakeetStarts = 0, phoneFallbackStarts = 0
        let draft = DraftTranscriber(database: nil, engines: .init(
            route: { _ in TranscriberRoute.resolve(choice: .parakeet, onDeviceOnly: false, hasNetwork: true,
                hasKey: true, parakeetCached: true, appleFallback: true, model: "cloud", modelName: "Cloud") },
            cloud: { _ in throw ProviderError.transport },
            parakeet: {
                parakeetStarts += 1
                return ParakeetEngine(provenance: .parakeet) { _ in "Parakeet words" }
            },
            apple: { ParakeetEngine(provenance: .apple) { _ in "Apple words" } },
            phoneFallback: {
                phoneFallbackStarts += 1
                return ParakeetEngine(provenance: .apple) { _ in "Apple words" }
            }))
        let engine = try await draft.engine(start: 0, end: 1)
        try await engine.ingest(PCMChunk(samples: [0], sampleRate: 16_000, startUnixMilliseconds: 0))
        try await engine.finish()
        XCTAssertEqual(parakeetStarts, 1)
        XCTAssertEqual(phoneFallbackStarts, 0)
        XCTAssertEqual((engine as? any ProvenancedSTTEngine)?.provenance, .parakeet)
    }

    func testPhoneFallbackSkipsBrokenCachedParakeetAndUsesApple() async throws {
        var attempts: [String] = []
        let engine = try await TranscriberRuntime.phoneFallback(useApple: false, parakeetCandidates: [
            {
                attempts.append("selected")
                throw ModelLoadGuard.Disabled(key: "test")
            },
            {
                attempts.append("next")
                throw ProviderError.transport
            }
        ], apple: {
            attempts.append("apple")
            return ParakeetEngine(provenance: .apple) { _ in "Apple words" }
        })
        XCTAssertEqual(attempts, ["selected", "next", "apple"])
        XCTAssertEqual((engine as? any ProvenancedSTTEngine)?.provenance, .apple)
    }

    func testForegroundImprovementWaitsForBackgroundCatchUpOwner() async {
        let gate = BackgroundCatchUpGate()
        XCTAssertTrue(gate.begin())
        var finished = false
        let waiter = Task { @MainActor in
            await gate.waitUntilFinished()
            finished = true
        }
        await Task.yield()
        XCTAssertFalse(finished, "the explicit request must remain while background catch-up owns the queue")
        gate.finish()
        await waiter.value
        XCTAssertTrue(finished)
        XCTAssertFalse(gate.isRunning)
    }

    func testImproveActionAppearsOnlyForPhoneTextWhileCloudIsSelected() {
        XCTAssertTrue(TranscriptCloudImprovement.isAvailable(hasOnDeviceText: true, choice: .cloud, onDeviceOnly: false))
        XCTAssertFalse(TranscriptCloudImprovement.isAvailable(hasOnDeviceText: false, choice: .cloud, onDeviceOnly: false))
        XCTAssertFalse(TranscriptCloudImprovement.isAvailable(hasOnDeviceText: true, choice: .parakeet, onDeviceOnly: false))
        XCTAssertFalse(TranscriptCloudImprovement.isAvailable(hasOnDeviceText: true, choice: .cloud, onDeviceOnly: true))
    }
}

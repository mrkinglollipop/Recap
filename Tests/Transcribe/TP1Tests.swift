import XCTest
import GRDB
import BackgroundTasks
@testable import Recap

private actor TP1Calls {
    var samples: [Int] = []
    func add(_ count: Int) -> Int { samples.append(count); return samples.count }
}

final class TP1ProgressTests: XCTestCase {
    func testFractionClampsAndCombinesByAudioDuration() throws {
        XCTAssertEqual(TranscriptionProgress(completed: -1, total: 10).fraction, 0)
        XCTAssertEqual(TranscriptionProgress(completed: 20, total: 10).fraction, 1)
        XCTAssertEqual(TranscriptionProgress(completed: 0, total: 0).fraction, 0)
        let all = try XCTUnwrap(TranscriptionProgress.combined([.init(completed: 5, total: 10), .init(completed: 0, total: 90)]))
        XCTAssertEqual(all.fraction, 0.05, accuracy: 0.001)
        XCTAssertNil(TranscriptionProgress.combined([]))
        XCTAssertNil(all.timeLeft)
        XCTAssertEqual(TranscriptionProgress(completed: 1, total: 2, remainingSeconds: 61).timeLeft, "About 2 min left")
    }
    func testEstimateWaitsForStableWorkAndResetsOnStallResumeAndTotalChange() {
        var estimate = TranscriptionTimeEstimate()
        let origin = Date(timeIntervalSince1970: 0)
        func observe(_ done: Double, _ time: Double, total: Double = 100) -> Double? {
            estimate.observe(.init(completed: done, total: total), at: origin.addingTimeInterval(time))
        }
        XCTAssertNil(observe(0, 0)); XCTAssertNil(observe(10, 5))
        // UI polls with no new checkpoint must not shorten the next measured interval.
        XCTAssertNil(observe(10, 8)); XCTAssertNil(observe(20, 10))
        XCTAssertEqual(observe(30, 15) ?? -1, 35, accuracy: 0.001)
        XCTAssertEqual(observe(30, 16) ?? -1,35,accuracy: 0.001,"A duplicate notification must not make a stable ETA flicker")
        XCTAssertNil(observe(30, 140)); XCTAssertNil(observe(40, 145))
        XCTAssertNil(observe(10, 150)); XCTAssertNil(observe(20, 155, total: 200))
    }
    func testUnstableSpeedHasNoEstimate() {
        var e = TranscriptionTimeEstimate()
        for (time,done) in [(0.0,0.0),(5,10),(10,11),(15,30)] {
            XCTAssertNil(e.observe(.init(completed: done,total: 100), at: Date(timeIntervalSince1970: time)))
        }
    }
    func testConversationWithinLongSegmentUsesItsOwnFramesAndExcludesClockGaps() throws {
        let item = SegmentTranscriptionProgress(segmentID: 1,importID: nil,start: 0,end: 100_000,
            progress: .init(completed: 1,total: 2),pending: true,
            audioSpans: [.init(start: 0,firstFrame: 0,count: 50),.init(start: 99_000,firstFrame: 50,count: 50)],completedPassFrames: [50])
        XCTAssertEqual(item.progress(start: 0,end: 1000).fraction,1)
        XCTAssertEqual(item.progress(start: 99_000,end: 100_000).fraction,0)
        XCTAssertEqual(item.progress(start: 0,end: 100_000).total,2)
        XCTAssertEqual(item.progress(start: 0,end: 100_000).fraction,0.5)
        let done = RecapConversation(id: "first",startMilliseconds: 0,endMilliseconds: 1000,lines: [])
        XCTAssertNil([item].progress(for: done),"A finished conversation must not inherit its segment's later unfinished audio")
    }
    func testConversationAndImportMatchOnlyTheirOwnAudio() throws {
        let values: [SegmentTranscriptionProgress] = [
            .init(segmentID: 1, importID: nil, start: 0, end: 1000, progress: .init(completed: 1,total: 1), pending: false),
            .init(segmentID: 2, importID: nil, start: 1000, end: 2000, progress: .init(completed: 0,total: 3), pending: true),
            .init(segmentID: 3, importID: 7, start: 0, end: 1000, progress: .init(completed: 5,total: 10), pending: true)]
        let conversation = RecapConversation(id: "a", startMilliseconds: 0, endMilliseconds: 2000, lines: [])
        XCTAssertEqual(try XCTUnwrap(values.progress(for: conversation)).fraction, 0.25)
        var imported = conversation; imported.importID = 7
        XCTAssertEqual(try XCTUnwrap(values.progress(for: imported)).fraction, 0.5)
        XCTAssertNil(Array(values.prefix(1)).progress(for: conversation))
    }

    func testRetryIDsFindStoppedImportedLiveAndDraftSegments() throws {
        let importedStopped = SegmentTranscriptionProgress(segmentID: 3, importID: 7, start: 0, end: 1000,
            progress: .init(completed: 1,total: 1), pending: false, blocked: TranscriptionRetry.stoppedMessage)
        let importedFinished = SegmentTranscriptionProgress(segmentID: 4, importID: 7, start: 1000, end: 2000,
            progress: .init(completed: 1,total: 1), pending: false)
        let liveStopped = SegmentTranscriptionProgress(segmentID: 5, importID: nil, start: 0, end: 1000,
            progress: .init(completed: 1,total: 1), pending: false, blocked: TranscriptionRetry.stoppedMessage)
        let liveFinished = SegmentTranscriptionProgress(segmentID: 6, importID: nil, start: 1000, end: 2000,
            progress: .init(completed: 1,total: 1), pending: false)
        let values = [importedStopped, importedFinished, liveStopped, liveFinished]
        var imported = RecapConversation(id: "import", startMilliseconds: 0, endMilliseconds: 2000, lines: [], importID: 7)
        XCTAssertEqual(TranscriptionRetry.stoppedSegmentIDs(for: imported, progress: values), [3],
                       "An import retries its stopped segment, not its finished one or a live segment")
        var live = RecapConversation(id: "live", startMilliseconds: 0, endMilliseconds: 2000, lines: [])
        XCTAssertTrue(live.draftSpans.isEmpty)
        XCTAssertEqual(TranscriptionRetry.stoppedSegmentIDs(for: live, progress: values), [5],
                       "A live conversation without draft spans finds its stopped segment in progress")
        live.draftSpans = [
            RecapDraftSpan(segmentID: 8, startMilliseconds: 0, endMilliseconds: 1000, stopped: false),
            RecapDraftSpan(segmentID: 9, startMilliseconds: 1000, endMilliseconds: 2000, stopped: true)
        ]
        XCTAssertEqual(TranscriptionRetry.stoppedSegmentIDs(for: live, progress: values), [9],
                       "The existing draft case still retries only its stopped draft spans")
        imported.draftSpans = [RecapDraftSpan(segmentID: 10, startMilliseconds: 0, endMilliseconds: 1000, stopped: true)]
        XCTAssertEqual(TranscriptionRetry.stoppedSegmentIDs(for: imported, progress: values), [10])
    }
}

final class TP1CheckpointTests: XCTestCase {
    private func fixture() throws -> (TranscriptRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let r = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root, rewriteAfterCommit: false)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: root, rotationSeconds: 3600)
        for index in 0..<125 {
            // A clock gap must not become work in the progress denominator.
            try store.append(.init(arrivalUnixMilliseconds: 1_000_000 + UInt64(index * 20), packetID: UInt16(index), source: .live, opus: packet))
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first); try r.register(url: url)
        return (r,url)
    }
    private func draft(_ r: TranscriptRepository) async throws {
        try await TranscriptionCoordinator(repository: r, maxChunkSeconds: 1) {
            ParakeetEngine(provenance: .apple) { _ in "Apple draft" }
        }.catchUp()
    }
    private func queue(_ r: TranscriptRepository, provenance: STTProvenance = .parakeet, calls: TP1Calls, expireSecond: Bool) -> TranscriptionUpgradeQueue {
        TranscriptionUpgradeQueue(repository: r) {
            .init(provenance: provenance, maxChunkSeconds: 1, makeEngines: { _ in {
                ParakeetEngine(provenance: provenance) { samples in
                    let call = await calls.add(samples.count)
                    if expireSecond && call == 2 { throw CancellationError() }
                    return "Finished speech"
                }
            } })
        }
    }
    func testDraftProgressUsesCommittedFramesAndNotTextOrFileBytes() async throws {
        let (r,_) = try fixture()
        try r.commit(segment: 1, frameCount: 50, results: [], consumedThrough: 1_001_000)
        let values = try await TranscriptionProgressReader().read(repository: r)
        XCTAssertEqual(try XCTUnwrap(values.first).progress.total, 2.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(values.first).progress.fraction, 0.4, accuracy: 0.001)
    }
    /// BAT4: a relaunch (a new reader) reuses the saved frame count of an unchanged audio file instead of decoding
    /// it again; a file that changed is counted again.
    func testRelaunchReusesSavedCountsAndRecountsAChangedFile() async throws {
        let (r,url) = try fixture()
        try r.commit(segment: 1, frameCount: 50, results: [], consumedThrough: 1_001_000)
        // A whole-second time, so setting it again below restores it exactly (a Date loses the file system's nanoseconds).
        let modified = Date(timeIntervalSince1970: 1_764_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let first = try await TranscriptionProgressReader().read(repository: r)
        XCTAssertEqual(try XCTUnwrap(first.first).progress.total, 2.5, accuracy: 0.001)
        // Same size and time, but nothing a reader can decode: only a reused count still sees 125 frames.
        let size = try Data(contentsOf: url).count
        try Data(repeating: 0xFF, count: size).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let relaunched = try await TranscriptionProgressReader().read(repository: r)
        XCTAssertEqual(relaunched.map(\.audioSpans), first.map(\.audioSpans), "an unchanged file is not decoded again")
        XCTAssertEqual(try XCTUnwrap(relaunched.first).progress.total, 2.5, accuracy: 0.001)
        try FileManager.default.setAttributes([.modificationDate: modified.addingTimeInterval(5)], ofItemAtPath: url.path)
        let changed = try await TranscriptionProgressReader().read(repository: r)
        XCTAssertNotEqual(changed.first?.progress.total ?? 0, 2.5, "a changed file is counted again")
    }
    /// A growing recording is counted from its last read and gives the same frames, spans and walls as a full count,
    /// even across a burst of frames sharing a wall clock. A different file at the same path is counted from its start.
    func testGrownFileIsCountedFromWhereItStoppedWithTheSameResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let r = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root, rewriteAfterCommit: false)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: root, rotationSeconds: 3600)
        var packetID: UInt16 = 0
        func append(at arrival: UInt64) throws {
            try store.append(.init(arrivalUnixMilliseconds: arrival, packetID: packetID, source: .live, opus: packet)); packetID &+= 1
        }
        for index in 0..<60 { try append(at: 1_000_000 + UInt64(index * 20)) }
        for _ in 0..<10 { try append(at: 1_005_000) }   // a burst: walls 1_005_000, +20, ...
        try store.flush()
        let url = try XCTUnwrap(store.segmentURLs().first); try r.register(url: url)
        let reader = TranscriptionProgressReader()
        let firstValues = try await reader.read(repository: r)
        let first = try XCTUnwrap(firstValues.first)
        XCTAssertEqual(first.audioSpans.map(\.count), [60, 10])
        for _ in 0..<10 { try append(at: 1_005_000) }   // the burst goes on across the two reads
        for index in 0..<30 { try append(at: 1_010_000 + UInt64(index * 20)) }
        try store.flush()
        let grownValues = try await reader.read(repository: r)
        let grown = try XCTUnwrap(grownValues.first)
        try FileManager.default.removeItem(atPath: root.appendingPathComponent("db.sqlite-audio-counts.plist").path)
        let wholeValues = try await TranscriptionProgressReader().read(repository: r)
        let whole = try XCTUnwrap(wholeValues.first)
        XCTAssertEqual(whole.audioSpans.map(\.count), [60, 20, 30])
        XCTAssertEqual(grown.audioSpans, whole.audioSpans)
        XCTAssertEqual(grown.progress.total, whole.progress.total)
        XCTAssertEqual(grown.progress.completed, whole.progress.completed)
        try store.close()

        // Another recording at the same path, longer than the counted one: never resumed into.
        let otherRoot = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        let other = try CaptureStore(directory: otherRoot, rotationSeconds: 3600)
        for index in 0..<200 {
            try other.append(.init(arrivalUnixMilliseconds: 2_000_000 + UInt64(index * 20), packetID: UInt16(index), source: .live, opus: packet))
        }
        try other.close()
        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: XCTUnwrap(other.segmentURLs().first), to: url)
        let replacedValues = try await reader.read(repository: r)
        let replaced = try XCTUnwrap(replacedValues.first)
        XCTAssertEqual(replaced.audioSpans.map(\.count), [200])
        XCTAssertEqual(replaced.audioSpans.first?.start, 2_000_000)
    }
    func testGrowingOpenCaptureDoesNotRewriteTheCountsUntilItCloses() async throws {
        let (repository, _) = try fixture()
        let cache = try XCTUnwrap(repository.database.filePath) + "-audio-counts.plist"
        let cacheURL = URL(fileURLWithPath: cache)
        let capture = try CaptureStore(directory: repository.root)
        for frame in 0..<125 {
            try capture.append(.init(arrivalUnixMilliseconds: 2_000_000 + UInt64(frame * 20),
                                     packetID: UInt16(frame), source: .live, opus: CaptureSilence.packet))
        }
        let url = try XCTUnwrap(capture.segmentURLs().first)
        try repository.register(url: url)
        let reader = TranscriptionProgressReader(), start = Date(timeIntervalSince1970: 3_000)
        let initial = try await reader.read(repository: repository, at: start)
        let snapshot = try Data(contentsOf: cacheURL)

        try capture.append(.init(arrivalUnixMilliseconds: 2_002_500, packetID: 125, source: .live, opus: CaptureSilence.packet))
        let grown = try await reader.read(repository: repository, at: start.addingTimeInterval(60))
        XCTAssertEqual(grown.first(where: { $0.start == 2_000_000 })?.audioSpans.first?.count, 126)
        XCTAssertEqual(try Data(contentsOf: cacheURL), snapshot, "growing one entry must not rewrite the full cache")
        let recovered = try await TranscriptionProgressReader().read(repository: repository, at: start.addingTimeInterval(61))
        XCTAssertEqual(recovered.map(\.audioSpans), grown.map(\.audioSpans), "a relaunch still reconstructs current progress")
        XCTAssertNotEqual(initial.map(\.audioSpans), grown.map(\.audioSpans))

        try capture.close()
        _ = try await reader.read(repository: repository, at: start.addingTimeInterval(120))
        XCTAssertNotEqual(try Data(contentsOf: cacheURL), snapshot, "closing publishes the final count even without a new append")
    }

    func testReplacementExpiryReopensAtLastCheckpointForLocalAndCloud() async throws {
        for provenance in [STTProvenance.parakeet, STTProvenance(engine: "cloud",model: "fake",quantization: "",version: "1",rank: 30)] {
            let (r,_) = try fixture(); try await draft(r)
            let first = TP1Calls()
            do { try await queue(r, provenance: provenance, calls: first, expireSecond: true).catchUp(); XCTFail("Expected expiry") }
            catch is CancellationError {}
            let saved = try await r.database.queue.read { try Int.fetchOne($0, sql: "SELECT frames FROM transcription_checkpoint") }
            XCTAssertEqual(saved, 50)
            let original = try await r.database.queue.read { try String.fetchAll($0,sql: "SELECT text FROM transcript_chunk") }
            XCTAssertEqual(original, ["Apple draft", "Apple draft", "Apple draft"], "Incomplete replacement stays invisible")
            let progress = try await TranscriptionProgressReader().read(repository: r, targetRank: provenance.rank)
            XCTAssertEqual(try XCTUnwrap(progress.first).progress.fraction, 0.7, accuracy: 0.001)
            let reopened = try TranscriptRepository(database: RecapDatabase(path: r.root.appendingPathComponent("db.sqlite").path), root: r.root, rewriteAfterCommit: false)
            let remaining = TP1Calls()
            try await queue(reopened, provenance: provenance, calls: remaining, expireSecond: false).catchUp()
            let sizes = await remaining.samples
            XCTAssertEqual(sizes, [16_000,8_000], "The committed first second must not run again")
            let texts = try await reopened.database.queue.read { try String.fetchAll($0,sql: "SELECT text FROM transcript_chunk ORDER BY start_time") }
            XCTAssertEqual(texts, ["Finished speech", "Finished speech", "Finished speech"])
            let count = try await reopened.database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM transcription_checkpoint") }
            XCTAssertEqual(count, 0)
        }
    }
    func testChangedModelDiscardsCheckpointAndReplaysAllAudio() async throws {
        let (r,_) = try fixture(); try await draft(r)
        do { try await queue(r,calls: TP1Calls(),expireSecond: true).catchUp() } catch is CancellationError {}
        var provenance = STTProvenance.parakeet
        provenance = .init(engine: provenance.engine,model: "different model",quantization: provenance.quantization,version: provenance.version,rank: provenance.rank)
        let calls = TP1Calls()
        try await queue(r,provenance: provenance,calls: calls,expireSecond: false).catchUp()
        let sizes = await calls.samples
        XCTAssertEqual(sizes,[16_000,16_000,8_000])
    }
    func testForgetDeletesStagedWords() async throws {
        let (r,_) = try fixture(); try await draft(r)
        do { try await queue(r,calls: TP1Calls(),expireSecond: true).catchUp() } catch is CancellationError {}
        try await r.database.queue.write { try r.forget(segmentID: 1,start: 1_000_000,end: 1_001_000,in: $0) }
        let count = try await r.database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM transcription_checkpoint") }
        XCTAssertEqual(count, 0)
    }
}

@MainActor final class TP1TaskTests: XCTestCase {
    @MainActor private final class Scheduler {
        var launches: [ContinuedTranscription.Launch] = []
        var requests: [BGContinuedProcessingTaskRequest] = []
        var cancelled: [String] = []
        var expiration: (@Sendable () -> Void)?
        var completions: [Bool] = []
        let progress = Progress(totalUnitCount: 0)
        func assertion(refuse: Bool = false, reject: Bool = false) -> ContinuedTranscription {
            ContinuedTranscription(register: { _, launch in self.launches.append(launch); return !refuse }, submit: { request in
                self.requests.append(request)
                if reject { throw TranscriptionError.unavailable }
            }, cancel: { self.cancelled.append($0) }, minimumBacklog: 0) // the backlog rule is in BackgroundTimingTests
        }
        func launch(_ index: Int = 0) {
            launches[index](.init(progress: progress, expiration: { self.expiration = $0 }, subtitle: { _ in }, complete: { self.completions.append($0) }))
        }
    }
    func testRequestReportsProgressExpiryAndCompletion() async throws {
        let scheduler = Scheduler(), assertion = scheduler.assertion()
        var expired = false
        let started = await assertion.start(value: .init(completed: 2,total: 10), expire: { expired = true })
        XCTAssertTrue(started); XCTAssertFalse(assertion.isRunning)
        let request = try XCTUnwrap(scheduler.requests.first)
        XCTAssertTrue(request.identifier.hasPrefix(RecapIdentity.id("transcription.continued.")))
        XCTAssertEqual(request.strategy, .fail)
        scheduler.launch(); XCTAssertTrue(assertion.isRunning)
        XCTAssertEqual(scheduler.progress.completedUnitCount,2_000)
        assertion.update(.init(completed: 10,total: 10))
        XCTAssertEqual(scheduler.progress.completedUnitCount,10_000,"Report the durable checkpoint without a synthetic final unit")
        scheduler.expiration?()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(expired); XCTAssertFalse(assertion.isRunning)
        assertion.end(.finished)
        XCTAssertEqual(scheduler.completions,[true],"Recoverable expiry is a successful handoff, and ending it later must not complete twice")
        XCTAssertEqual(scheduler.cancelled,[request.identifier])
    }
    func testSuccessAndLateLaunchAreCompletedExactlyOnce() async {
        let scheduler = Scheduler(), assertion = scheduler.assertion()
        _ = await assertion.start(value: .init(completed: 0,total: 1),expire: {})
        scheduler.launch(); assertion.end(.finished); assertion.end(.finished)
        XCTAssertEqual(scheduler.completions,[true])
        XCTAssertEqual(scheduler.progress.fractionCompleted,1)
        _ = await assertion.start(value: .init(completed: 0,total: 2),expire: {})
        assertion.end(.handedOff); scheduler.launch(1)
        XCTAssertEqual(scheduler.completions,[true,true]); XCTAssertFalse(assertion.isRunning)
    }
    func testSchedulerRefusalAndSubmissionErrorLeaveNoAssertion() async {
        for (refuse,reject) in [(true,false),(false,true)] {
            let scheduler = Scheduler(), assertion = scheduler.assertion(refuse: refuse,reject: reject)
            let result = await assertion.start(value: .init(completed: 0,total: 1),expire: {})
            XCTAssertFalse(result); XCTAssertFalse(assertion.isRunning)
            scheduler.launch(); XCTAssertEqual(scheduler.completions,[true])
        }
    }
    func testFollowingPassReusesTheRowAtItsProgress() async {
        let scheduler = Scheduler(), assertion = scheduler.assertion()
        _ = await assertion.start(value: .init(completed: 2, total: 10), expire: {})
        scheduler.launch()
        // TSK1: the next pass of the same catch-up updates the row; it never submits a second one.
        _ = await assertion.start(value: .init(completed: 3, total: 20), expire: {})
        XCTAssertEqual(scheduler.requests.count, 1)
        XCTAssertEqual(scheduler.completions, [])
        XCTAssertEqual(scheduler.progress.completedUnitCount, 3_000)
        assertion.end(.handedOff)
        XCTAssertEqual(scheduler.completions, [true])
    }
    func testPendingWorkHandsOffButUnrecoverableErrorFails() async {
        for outcome in [ContinuedTaskOutcome.handedOff, .failed] {
            let scheduler = Scheduler(), assertion = scheduler.assertion()
            _ = await assertion.start(value: .init(completed: 3, total: 10), expire: {})
            scheduler.launch(); assertion.end(outcome); assertion.end(outcome)
            XCTAssertEqual(scheduler.completions, [outcome != .failed])
            XCTAssertEqual(scheduler.progress.completedUnitCount, 3_000)
        }
    }
    func testRepeatedExpiryStopsOnlyOnce() async {
        let scheduler = Scheduler(), assertion = scheduler.assertion()
        var expirations = 0
        _ = await assertion.start(value: .init(completed: 1, total: 10), expire: { expirations += 1 })
        scheduler.launch()
        scheduler.expiration?(); scheduler.expiration?()
        for _ in 0..<20 { await Task.yield() }
        assertion.end(.handedOff); scheduler.expiration?()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(expirations, 1)
        XCTAssertEqual(scheduler.completions, [true], "Recoverable expiry completes the system task as a successful handoff")
    }
    func testDeferredAndOwnerCancelledImportsCompleteSuccessfully() async {
        for cancelled in [false, true] {
            let control = ImportControl(), progress = Progress(totalUnitCount: 0)
            var completions: [Bool] = []
            let assertion = ImportBackgroundAssertion(register: { _, launch in
                launch(.init(progress: progress, expiration: { _ in }, subtitle: { _ in }, complete: { completions.append($0) }))
                return true
            }, submit: { _ in }, cancel: { _ in })
            _ = await assertion.start(control: control, totalMilliseconds: 1_000)
            assertion.update(milliseconds: 400)
            if cancelled { control.cancel() }
            assertion.end(.handedOff)
            XCTAssertEqual(completions, [true])
            XCTAssertEqual(progress.completedUnitCount, 400)
        }
    }
    func testImportModelDeferredRecoveryAndUnrecoverableErrorHaveDistinctOutcomes() async throws {
        enum Broken: Error { case disk }
        for deferred in [false, true] {
            let fixture = try ImportFixture()
            var completions: [Bool] = []
            let assertion = ImportBackgroundAssertion(register: { _, launch in
                launch(.init(progress: Progress(totalUnitCount: 0), expiration: { _ in }, subtitle: { _ in }, complete: { completions.append($0) }))
                return true
            }, submit: { _ in }, cancel: { _ in })
            let placement = fixture.makePlacement { stage in
                // Registered is retried by recover(); rowWritten has no saved import to retry.
                if stage == (deferred ? .registered : .rowWritten) { throw Broken.disk }
            }
            let model = ImportsModel(placement: placement, fileAccess: OutsideFileAccess(start: { _ in true }, stop: { _ in }, coordinate: { _, body in try body() }), background: assertion)
            model.ready = true
            model.pick(try fixture.source())
            let picked = Date().addingTimeInterval(5)
            // The check screen appears before async hashing/capacity checks enable Add.
            while !model.canAdd && model.screen != .failed && Date() < picked { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.screen, .check)
            XCTAssertTrue(model.canAdd)
            model.add()
            let finished = Date().addingTimeInterval(10)
            while completions.isEmpty && Date() < finished { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.screen, .failed)
            XCTAssertEqual(completions, [deferred])
            if deferred {
                XCTAssertEqual(model.failure, "Finishing this recording when Recap next opens.")
                // Remove the injected disk fault: the same saved work is recoverable next open.
                _ = try fixture.placement.recover()
                XCTAssertEqual(try fixture.placement.imports().first?.state, "ready")
            } else {
                XCTAssertEqual(try fixture.scalar("SELECT count(*) FROM outside_import WHERE state='ready'"), 0)
            }
        }
    }
    func testDeferredTaskExpiryCancelsWorkAndSchedulesFallback() async {
        var expiry: (@Sendable () -> Void)?, completed: [Bool] = [], reschedules = 0
        var started = false
        let work = BackgroundTranscriptionTask.handle(.init(expiration: { expiry = $0 },complete: { completed.append($0) }),run: {
            started = true
            do { try await Task.sleep(for: .seconds(10)) } catch {}
            return false
        },reschedule: { reschedules += 1 })
        while !started { await Task.yield() }
        expiry?(); await work.value
        XCTAssertEqual(completed,[true], "expiry checkpoints and queues work; it is not a failure"); XCTAssertEqual(reschedules,1)
    }
    func testDeferredTaskSuccessAndRemainingWork() async {
        for remains in [false,true] {
            var completed: [Bool] = [], reschedules = 0
            let work = BackgroundTranscriptionTask.handle(.init(expiration: { _ in },complete: { completed.append($0) }),run: { remains },reschedule: { reschedules += 1 })
            await work.value
            XCTAssertEqual(completed,[true]); XCTAssertEqual(reschedules,remains ? 1 : 0)
        }
    }
    func testDeferredRequestIncludesCloudNetworkConstraint() {
        let date = Date(timeIntervalSince1970: 12345)
        for cloud in [false,true] {
            let request = TranscriptionCatchUp.request(earliest: date,needsNetwork: cloud)
            XCTAssertEqual(request.identifier,TranscriptionCatchUp.identifier)
            XCTAssertTrue(request.requiresExternalPower)
            XCTAssertEqual(request.requiresNetworkConnectivity,cloud)
            XCTAssertEqual(request.earliestBeginDate,date)
        }
    }
}

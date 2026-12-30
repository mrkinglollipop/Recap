import XCTest
import GRDB
@testable import Recap

private final class S2Engine: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    var samples: [Int16] = []
    var beforeFinish: (() throws -> Void)?
    var text = "surviving words"
    var words: [TimedTranscript.Word]?
    var mapped: TimedTranscript?
    init() {
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { samples += pcm.samples }
    func finish() async throws {
        do {
            try beforeFinish?()
            if !text.isEmpty {
                continuation.yield(mapped ?? TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: UInt64(samples.count / 16), text: text, engine: "fixture", isFinal: true, words: words))
            }
            continuation.finish()
        } catch { continuation.finish(throwing: error); throw error }
    }
}
final class S2LifecycleTests: XCTestCase {
    func fixture(frames: Int = 5, isOpen: ((URL) -> Bool)? = nil, syncInterval: TimeInterval = CaptureStore.defaultSyncInterval,
                 now: @escaping () -> Date = Date.init) throws -> (TranscriptRepository, CaptureStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, isFileOpen: isOpen)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try bytes.integer(at: 0), packet = bytes.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root, syncInterval: syncInterval, now: now)
        for i in 0..<frames { try store.append(CapturedFrame(arrivalUnixMilliseconds: 100000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        let url = try XCTUnwrap(store.openFileURL)
        try repository.register(url: url)
        return (repository, store, url)
    }
    func read<T>(_ repository: TranscriptRepository, _ body: (Database) throws -> T) throws -> T {
        try repository.database.queue.read(body)
    }
    func scalar(_ repository: TranscriptRepository, _ sql: String) throws -> Int64? {
        try read(repository) { try Int64.fetchOne($0, sql: sql) }
    }
    func testClosedFullyConsumedSealsAndFinishesRunButOpenNeverSeals() async throws {
        let (repository, store, _) = try fixture()
        let coordinator = TranscriptionCoordinator(repository: repository) { S2Engine() }
        try await coordinator.catchUp()
        XCTAssertEqual(try scalar(repository, "SELECT sealed FROM transcription_progress"), 0)
        XCTAssertNil(try repository.coverage()) // open, all bytes consumed
        try store.close()
        try await coordinator.catchUp()
        XCTAssertEqual(try scalar(repository, "SELECT sealed FROM transcription_progress"), 1)
        XCTAssertNotNil(try scalar(repository, "SELECT finished_at FROM transcript_run"))
        XCTAssertEqual(try scalar(repository, "SELECT consumed_through_ms FROM transcription_progress"), 100100)
        XCTAssertEqual(try read(repository) { try Double.fetchOne($0, sql: "SELECT end_time FROM segment") }, 100.1)
    }
    func testCoverageSilenceGapsOpenBytesLateImportAndNil() async throws {
        let (repository, store, url) = try fixture()
        XCTAssertEqual(try repository.coverage(), 100000)
        let silence = S2Engine(); silence.text = ""
        try await TranscriptionCoordinator(repository: repository) { silence }.catchUp()
        XCTAssertNil(try repository.coverage())
        let reader = try CaptureFileReader(url: url), packet = try XCTUnwrap(reader.next()).opus
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 100100, packetID: 5, source: .live, opus: packet))
        XCTAssertEqual(try repository.coverage(), 100100)
        try await repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(2,500,'later.opuslog'),(3,50,'older-ring.opuslog'); INSERT INTO transcription_progress(segment_id) VALUES(2),(3)")
        }
        XCTAssertEqual(try repository.coverage(), 50000)
        try await repository.database.queue.write { db in try db.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=3") }
        XCTAssertEqual(try repository.coverage(), 100100)
        try store.close()
        try repository.commit(segment: 1, frameCount: 6, results: [], consumedThrough: 100120)
        try repository.finish(segment: 1, consumedFileSize: UInt64(try Data(contentsOf: url).count))
        XCTAssertEqual(try repository.coverage(), 500000)
        try await repository.database.queue.write { db in try db.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=2") }
        XCTAssertNil(try repository.coverage())
    }
    func testHigherRankSkippedAndEngineWideErrorDoesNotCountFailure() async throws {
        let (repository, store, _) = try fixture(); try store.close()
        try await repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO stt_engine(engine,model,quantization,version,rank) VALUES('qwen3-asr','Qwen','mlx-5bit','fixture',30)")
            try db.execute(sql: "INSERT INTO transcript_run(segment_id,engine_id,state,started_at) VALUES(1,last_insert_rowid(),'current',100000)")
        }
        var calls = 0
        try await TranscriptionCoordinator(repository: repository) { calls += 1; return S2Engine() }.catchUp()
        XCTAssertEqual(calls, 0)
        try await repository.database.queue.write { db in try db.execute(sql: "DELETE FROM transcript_run") }
        do { try await TranscriptionCoordinator(repository: repository) { throw TranscriptionError.unavailable }.catchUp(); XCTFail("expected unavailable") }
        catch TranscriptionError.unavailable { }
        XCTAssertEqual(try scalar(repository, "SELECT draft_failures FROM transcription_progress"), 0)
        do { try await TranscriptionCoordinator(repository: repository) { throw TranscriptionError.invalidAudio }.catchUp(); XCTFail("expected segment failure") }
        catch TranscriptionError.invalidAudio { }
        XCTAssertEqual(try scalar(repository, "SELECT draft_failures FROM transcription_progress"), 1)
    }
    func testForgetOuterRollbackDeletesNothingAndRewritesNothing() throws {
        let (repository, store, url) = try fixture(); try store.close()
        let bytes = try Data(contentsOf: url)
        try repository.commit(segment: 1, frameCount: 5, results: [TimedTranscript(startUnixMilliseconds: 100000, endUnixMilliseconds: 100100, text: "kept", engine: "fixture", isFinal: true)])
        try repository.database.queue.writeWithoutTransaction { db in
            try db.inTransaction {
                try repository.forget(segmentID: 1, start: 100020, end: 100060, in: db)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk"), 0)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM forgotten_range"), 1)
                return .rollback
            }
        }
        try repository.rewriter.drain()
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM forgotten_range"), 0)
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_chunk"), 1)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testForgetWithoutLocalFileMarksNoneAndFTSDeletes() throws {
        let (repository, store, url) = try fixture(); try store.close()
        try repository.commit(segment: 1, frameCount: 5, results: [TimedTranscript(startUnixMilliseconds: 100000, endUnixMilliseconds: 100100, text: "vanish", engine: "fixture", isFinal: true)])
        try FileManager.default.removeItem(at: url)
        try repository.database.queue.write { db in try repository.forget(segmentID: 1, start: 100020, end: 100060, in: db) }
        XCTAssertEqual(try read(repository) { try String.fetchOne($0, sql: "SELECT local_audio FROM forgotten_range") }, "none")
        XCTAssertEqual(try repository.database.search("vanish"), [])
    }
    func testR20ForgetBetweenReadAndCommitRetriesWithoutResurrectingWords() async throws {
        let (repository, store, _) = try fixture(); try store.close()
        var engines: [S2Engine] = []
        let coordinator = TranscriptionCoordinator(repository: repository) {
            let engine = S2Engine()
            if engines.isEmpty { engine.beforeFinish = { try repository.database.queue.write { db in try repository.forget(segmentID: 1, start: 100020, end: 100060, in: db) } } }
            engines.append(engine); return engine
        }
        try await coordinator.catchUp()
        XCTAssertGreaterThanOrEqual(engines.count, 2)
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_chunk WHERE start_time<100.06 AND end_time>100.02"), 0)
        XCTAssertEqual(try scalar(repository, "SELECT draft_failures FROM transcription_progress"), 0)
    }
    func testOpenForgottenFramesAreSilencedAndDeferredUntilClose() async throws {
        let (repository, store, url) = try fixture()
        let original = try Data(contentsOf: url)
        try await repository.database.queue.write { db in try repository.forget(segmentID: 1, start: 100020, end: 100060, in: db) }
        try repository.rewriter.drain()
        XCTAssertEqual(try Data(contentsOf: url), original)
        var calls = 0
        try await TranscriptionCoordinator(repository: repository) { calls += 1; return S2Engine() }.catchUp()
        XCTAssertEqual(calls, 0) // pending rewrite on an open file must not be leased
        try store.close()
        let engine = S2Engine()
        try await TranscriptionCoordinator(repository: repository) { engine }.catchUp()
        XCTAssertEqual(try read(repository) { try String.fetchOne($0, sql: "SELECT local_audio FROM forgotten_range") }, "removed")
        XCTAssertTrue(engine.samples[320..<960].allSatisfy { $0 == 0 }) // forgotten physical records decode to silence
        XCTAssertEqual(try scalar(repository, "SELECT count(*) FROM transcript_chunk WHERE start_time<100.06 AND end_time>100.02"), 0)
    }
    func testIdleCloseTriggersPassWithoutLifecycleAndGapKeepsAllFrames() async throws {
        let (repository, store, url) = try fixture()
        let coordinator = TranscriptionCoordinator(repository: repository) { S2Engine() }
        try await coordinator.catchUp()
        try store.closeIfIdle(at: Date().addingTimeInterval(61))
        let deadline = Date().addingTimeInterval(5)
        while try scalar(repository, "SELECT sealed FROM transcription_progress") != 1, Date()<deadline { await Task.yield() }
        XCTAssertNil(store.openFileURL)
        XCTAssertEqual(try scalar(repository, "SELECT sealed FROM transcription_progress"), 1)
        let reader = try CaptureFileReader(url: url), packet = try XCTUnwrap(reader.next()).opus
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 161100, packetID: 5, source: .live, opus: packet))
        XCTAssertEqual(store.segmentURLs().count, 2)
        try store.close()
        var ids: [UInt16] = []
        for file in store.segmentURLs() { let r = try CaptureFileReader(url: file); while let frame = try r.next() { ids.append(frame.packetID) } }
        XCTAssertEqual(ids, [0,1,2,3,4,5])
    }
    func testTimerActuallyClosesAtSixtySecondsWithoutAnotherAppend() async throws {
        let lock = NSLock()
        var clock = Date(timeIntervalSince1970: 1000)
        // The idle check rides the store's sync timer. With the production 5 s cadence (657a47aa) its first tick came at
        // the end of the 5 s wait below, leaving the pass no time to seal; a short tick tests the 60 s rule, not the cadence.
        let (repository,store,_) = try fixture(syncInterval: 0.05, now: { lock.lock(); defer { lock.unlock() }; return clock })
        let coordinator = TranscriptionCoordinator(repository: repository) { S2Engine() }
        try await coordinator.catchUp()
        lock.lock(); clock = clock.addingTimeInterval(60); lock.unlock()
        let deadline = Date().addingTimeInterval(5)
        while store.openFileURL != nil, Date()<deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        while try scalar(repository, "SELECT sealed FROM transcription_progress") != 1, Date()<deadline { await Task.yield() }
        XCTAssertNil(store.openFileURL)
        XCTAssertEqual(try scalar(repository, "SELECT sealed FROM transcription_progress"), 1)
        try store.close()
    }
    func testSixtyOneSecondArrivalGapRotatesWithoutWaitingForTimer() throws {
        let (_,store,url) = try fixture()
        let reader = try CaptureFileReader(url: url), packet = try XCTUnwrap(reader.next()).opus
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 161080, packetID: 5, source: .live, opus: packet))
        XCTAssertEqual(store.segmentURLs().count,2)
        try store.close()
        var ids: [UInt16] = []
        for url in store.segmentURLs() { let reader = try CaptureFileReader(url: url); while let frame = try reader.next() { ids.append(frame.packetID) } }
        XCTAssertEqual(ids,[0,1,2,3,4,5])
    }
    func testMappedCursorResumesAtFirstUnconsumedPhysicalFrame() async throws {
        let (repository,store,_) = try fixture(); try store.close()
        try repository.commit(segment: 1, frameCount: 4, results: [], consumedThrough: 100080)
        try await repository.database.queue.write { db in
            try repository.forget(segmentID: 1,start: 100020,end: 100060,in: db)
        }
        try repository.rewriter.drain()
        XCTAssertEqual(try scalar(repository,"SELECT frame_count FROM transcription_progress"),4)
        let engine = S2Engine()
        try await TranscriptionCoordinator(repository: repository) { engine }.catchUp()
        XCTAssertEqual(engine.samples.count,320)
        XCTAssertEqual(try scalar(repository,"SELECT frame_count FROM transcription_progress"),5)
        XCTAssertEqual(try read(repository) { try Double.fetchOne($0,sql:"SELECT start_time FROM transcript_chunk") },100.08)
    }
    func testUnreleasedHeavyModelTokenKeepsLaterHolderWaiting() async throws {
        let lease = HeavyModelLease()
        _ = try await lease.acquire() // intentionally discard token, no deinit unlock
        let waiter = Task { try await lease.acquire() }
        while await lease.waitingCount == 0 { await Task.yield() }
        let held = await lease.isHeld; XCTAssertTrue(held)
        waiter.cancel()
        do { _ = try await waiter.value; XCTFail("leaked owner must keep the lease") } catch is CancellationError { }
    }
    func testHeavyModelLeaseWaitsAndDoesNotReleaseAutomatically() async throws {
        let lease = HeavyModelLease()
        let first = try await lease.acquire()
        let second = Task { try await lease.acquire() }
        while await lease.waitingCount == 0 { await Task.yield() }
        let waiting = await lease.waitingCount; XCTAssertEqual(waiting, 1)
        await lease.release(first)
        let held = try await second.value
        let third = Task { try await lease.acquire() }
        while await lease.waitingCount == 0 { await Task.yield() }
        third.cancel()
        do { _ = try await third.value; XCTFail("cancelled waiter acquired") } catch is CancellationError { }
        let isHeld = await lease.isHeld; XCTAssertTrue(isHeld)
        await lease.release(held)
    }
}

extension HeavyModelLease {
    // Both operations occur in one actor turn: the cancellation cleanup cannot
    // dequeue the waiter before release promotes it.
    func cancelThenPromote(_ waiter: Task<Token, Error>, releasing token: Token) {
        waiter.cancel()
        release(token)
    }
}
extension S2LifecycleTests {
    func testHeavyLeaseCancelledPromotionReturnsOwnershipAndFIFOWithThreeWaiters() async throws {
        let lease = HeavyModelLease(), first = try await lease.acquire()
        let cancelled = Task { try await lease.acquire() }
        while await lease.waitingCount != 1 { await Task.yield() }
        await lease.cancelThenPromote(cancelled, releasing: first)
        do {
            let leaked = try await cancelled.value
            await lease.release(leaked) // keep a failed regression from hanging the suite
            XCTFail("cancelled promotion must throw and release its token")
        } catch is CancellationError { }
        let held = await lease.isHeld; XCTAssertFalse(held)
        let owner = try await lease.acquire()
        let a = Task { try await lease.acquire() }
        while await lease.waitingCount != 1 { await Task.yield() }
        let b = Task { try await lease.acquire() }
        while await lease.waitingCount != 2 { await Task.yield() }
        let c = Task { try await lease.acquire() }
        while await lease.waitingCount != 3 { await Task.yield() }
        await lease.release(owner)
        let ta = try await a.value
        let two = await lease.waitingCount; XCTAssertEqual(two,2)
        await lease.release(ta)
        let tb = try await b.value
        let one = await lease.waitingCount; XCTAssertEqual(one,1)
        await lease.release(tb)
        let tc = try await c.value; await lease.release(tc)
    }
    func testCoverageIncludesOpenUnregisteredFile() throws {
        let (repository,store,url) = try fixture()
        try repository.database.queue.write { db in try db.execute(sql: "DELETE FROM transcription_progress; DELETE FROM segment") }
        XCTAssertTrue(CaptureStore.isOpen(url))
        XCTAssertEqual(try repository.coverage(),100000)
        try store.close()
    }
    func testDamagedRewriteDoesNotBlockOtherDraftSegmentsOrCountDraftFailures() async throws {
        let (repository,store,url) = try fixture(); try store.close()
        let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
        try Data([0]).write(to: url) // invalid header: a genuine rewrite failure, not a tolerable tail
        try await repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,100020,100060)")
        }
        let other = try CaptureStore(directory: repository.root.appendingPathComponent("other"))
        try other.append(CapturedFrame(arrivalUnixMilliseconds: 200000,packetID: 0,source: .live,opus: packet)); try other.close()
        try repository.register(url: XCTUnwrap(other.segmentURLs().first))
        do { try await TranscriptionCoordinator(repository: repository) { S2Engine() }.catchUp(); XCTFail("rewrite error must surface after other segments") }
        catch { }
        XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcript_chunk WHERE segment_id=2"),1)
        XCTAssertEqual(try scalar(repository,"SELECT draft_failures FROM transcription_progress WHERE segment_id=1"),0)
        XCTAssertGreaterThan(try scalar(repository,"SELECT count(*) FROM connection_event WHERE kind='audio_rewrite_error'") ?? 0,0)
    }
    func testClosedSnapshotCutInsideNowCompleteRecordDoesNotLogTailSkip() async throws {
        let (repository,store,url) = try fixture(); try store.close()
        let actual = UInt64(try Data(contentsOf: url).count)
        var reads = 0
        let coordinator = TranscriptionCoordinator(repository: repository, fileSize: { _ in
            reads += 1; return reads == 1 ? actual - 1 : actual
        }) { S2Engine() }
        try await coordinator.catchUp()
        XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcription_skip_file"),0)
        XCTAssertEqual(try scalar(repository,"SELECT sealed FROM transcription_progress"),0)
        XCTAssertEqual(try scalar(repository,"SELECT frame_count FROM transcription_progress"),4)
    }
    func testAppleProvenanceUsesRequestedBCP47Locale() {
        let engine = SpeechAnalyzerEngine(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(engine.provenance.model,"SpeechTranscriber en-US")
        XCTAssertEqual(STTProvenance.apple.model,"SpeechTranscriber \(Locale.current.identifier(.bcp47))")
    }
}

extension S2LifecycleTests {
    func testTimedWordsOutsideForgetSurviveWhileUntimedOverlapDropsWhole() async throws {
        for timed in [true, false] {
            let (repository,store,_) = try fixture(); try store.close()
            try await repository.database.queue.write { db in
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,100020,100060,'removed')")
            }
            let engine = S2Engine(); engine.text = "before forgotten after"
            if timed {
                engine.words = [.init(startUnixMilliseconds: 0,endUnixMilliseconds: 20,text: "before"),
                                .init(startUnixMilliseconds: 20,endUnixMilliseconds: 60,text: "forgotten"),
                                .init(startUnixMilliseconds: 60,endUnixMilliseconds: 100,text: "after")]
            }
            try await TranscriptionCoordinator(repository: repository) { engine }.catchUp()
            let chunks = try read(repository) { try Row.fetchAll($0, sql: "SELECT start_time,end_time,text FROM transcript_chunk ORDER BY start_time") }
            XCTAssertEqual(chunks.map { $0["text"] as String },timed ? ["before","after"] : [])
            XCTAssertFalse(chunks.contains { ($0["start_time"] as Double)<100.06 && ($0["end_time"] as Double)>100.02 })
        }
    }
    func testFinishingUsesExistingEngineLocaleWithoutCreatingCurrentLocaleRow() throws {
        let (repository,store,url) = try fixture(); try store.close()
        let provenance = SpeechAnalyzerEngine(locale: Locale(identifier: "fr_FR")).provenance
        try repository.commit(segment: 1,frameCount: 5,results: [],provenance: provenance)
        let count = try scalar(repository,"SELECT count(*) FROM stt_engine")
        try repository.finish(segment: 1,consumedFileSize: UInt64(try Data(contentsOf: url).count))
        XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM stt_engine"),count)
    }
    func testRewriteFailureInSegmentAndForgetRetryDoesNotCountOrStopLaterSegment() async throws {
        for retry in [false,true] {
            let (base,store,url) = try fixture(); try store.close()
            // Finish the fixture repository's close-triggered writer before installing
            // the controlled failure repository and its pending journal entry.
            try base.rewriter.drain()
            let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
            var openChecks = 0
            let repository = try TranscriptRepository(database: base.database,root: base.root,isFileOpen: { _ in
                openChecks += 1
                return !retry && openChecks == 1
            },rewriteAfterCommit: false,waitForLeases: { id in
                if id == 1, try base.hasPendingRewrite(segmentID: 1) { throw CaptureStoreError.closed }
            })
            if !retry {
                try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,100020,100060)") }
            }
            let other = try CaptureStore(directory: base.root.appendingPathComponent("later"))
            try other.append(CapturedFrame(arrivalUnixMilliseconds: 200000,packetID: 0,source: .live,opus: packet)); try other.close()
            try repository.register(url: XCTUnwrap(other.segmentURLs().first))
            var engines = 0
            let coordinator = TranscriptionCoordinator(repository: repository) {
                engines += 1
                let engine = S2Engine()
                if retry && engines == 1 { engine.beforeFinish = { try repository.database.queue.write { try repository.forget(segmentID: 1,start: 100020,end: 100060,in: $0) } } }
                return engine
            }
            do { try await coordinator.catchUp(); XCTFail("rewrite error must surface") } catch { }
            XCTAssertEqual(try scalar(repository,"SELECT draft_failures FROM transcription_progress WHERE segment_id=1"),0)
            XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcript_chunk WHERE segment_id=2"),1)
        }
    }
}

extension S2LifecycleTests {
    func testBothDamagedTailKindsRewriteWhileCatchUpTranscribesOtherSegments() async throws {
        for tail in [Data([1,2,3]),Data(repeating: 0,count: 25)] {
            let (base,store,url) = try fixture(); try store.close()
            let repository = try TranscriptRepository(database: base.database,root: base.root,rewriteAfterCommit: false)
            let original = try S2RewriterTests().rawRecords(url)
            let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd(); try handle.write(contentsOf: tail); try handle.close()
            try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,100020,100060)") }
            let other = try CaptureStore(directory: base.root.appendingPathComponent("other"))
            try other.append(CapturedFrame(arrivalUnixMilliseconds: 200000,packetID: 0,source: .live,opus: packet)); try other.close()
            try repository.register(url: XCTUnwrap(other.segmentURLs().first))
            try await TranscriptionCoordinator(repository: repository) { S2Engine() }.catchUp()
            XCTAssertEqual(try read(repository) { try String.fetchOne($0,sql:"SELECT local_audio FROM forgotten_range") },"removed")
            XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcript_chunk WHERE segment_id=2"),1)
            let reader = try CaptureFileReader(url: url)
            var ids: [UInt16] = []
            while let frame = try reader.next() { ids.append(frame.packetID) }
            XCTAssertEqual(ids,[0,1,2,3,4])
            try S2RewriterTests().assertRecovered(repository, url, original: original)
        }
    }
}

extension S2LifecycleTests {
    func testSpeechTimingAnomaliesLoseWordTimingsWithoutThrowing() throws {
        for run in [("zero", 0.02, 0.02), ("negative", 0.04, 0.02),
                    ("past", 0.08, 0.12), ("nonfinite", Double.nan, 0.02)] {
            do {
                let mapped = try SpeechAnalyzerEngine.mapResult(start: 0, end: 0.1, text: "safe result",
                    runs: [(run.0,run.1,run.2)], origin: 5000, duration: 0.1)
                if run.0 == "zero" || run.0 == "negative" { XCTAssertEqual(mapped.words?.count, 0, run.0) }
                else { XCTAssertNil(mapped.words, run.0) }
                XCTAssertEqual(mapped.text,"safe result")
            } catch { XCTFail("timing anomaly \(run.0) threw \(error)") }
        }
        for bounds in [(0.02,0.02),(0.04,0.02),(0.0,0.12),(-0.02,0.04),(Double.nan,0.1)] {
            let result = try SpeechAnalyzerEngine.mapResult(start: bounds.0,end: bounds.1,text: "unaligned",
                runs: [("word",0,0.01)],origin: 5000,duration: 0.1)
            XCTAssertNil(result.words)
            XCTAssertGreaterThanOrEqual(result.endUnixMilliseconds - result.startUnixMilliseconds,20)
            XCTAssertLessThanOrEqual(result.endUnixMilliseconds,5100)
        }
        let mapped = try SpeechAnalyzerEngine.mapResult(start: 0,end: 0.1,text: "valid",
            runs: [("valid",0,0.1)],origin: 5000,duration: 0.1)
        XCTAssertEqual(mapped.words?.first?.endUnixMilliseconds,5100)
    }
    func testCoordinatorMalformedWordsDoNotThrowOrCountDraftFailure() async throws {
        let (repository,store,_) = try fixture(); try store.close()
        try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,100020,100060,'removed')") }
        let engine = S2Engine(); engine.text = "before anomaly after"
        engine.words = [.init(startUnixMilliseconds: 0,endUnixMilliseconds: 20,text: "before"),
                        .init(startUnixMilliseconds: 20,endUnixMilliseconds: 20,text: "zero"),
                        .init(startUnixMilliseconds: 40,endUnixMilliseconds: 30,text: "backward"),
                        .init(startUnixMilliseconds: 60,endUnixMilliseconds: 120,text: "after")]
        do { try await TranscriptionCoordinator(repository: repository) { engine }.catchUp() }
        catch { XCTFail("coordinator timing anomaly threw \(error)") }
        XCTAssertEqual(try scalar(repository,"SELECT draft_failures FROM transcription_progress"),0)
        XCTAssertEqual(try read(repository) { try String.fetchAll($0,sql:"SELECT text FROM transcript_chunk ORDER BY start_time") },["before","after"])
    }
    func testEveryCoordinatorSizeReadUsesInjectedSnapshotIncludingTailChecks() async throws {
        let (repository,store,url) = try fixture(); try store.close()
        let real = UInt64(try Data(contentsOf: url).count)
        var reads = 0
        let coordinator = TranscriptionCoordinator(repository: repository, fileSize: { _ in reads += 1; return real - 1 }) { S2Engine() }
        try await coordinator.catchUp()
        XCTAssertEqual(reads,3)
        XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcription_skip_file"),1)
        XCTAssertEqual(try scalar(repository,"SELECT consumed_file_size FROM transcription_progress"),Int64(real - 1))
        // Repository sealing independently observes the real, larger file size.
        XCTAssertEqual(try scalar(repository,"SELECT sealed FROM transcription_progress"),0)
    }
}

extension S2LifecycleTests {
    func testDegenerateRunsAreSkippedAndOneMillisecondOvershootClamped() throws {
        let result = try SpeechAnalyzerEngine.mapResult(start: 0,end: 0.100000001,text: "hello . tiny world",
            runs: [("hello",0,0.02),(".",0.02,0.02),("tiny",0.03,0.0301),("world",0.06,0.1005)],origin: 0,duration: 0.1)
        XCTAssertEqual(result.words?.map(\.text),["hello","world"])
        XCTAssertEqual(result.words?.last?.endUnixMilliseconds,100)
    }
    func testOutOfOrderSpeechRunsDiscardWordAlignment() throws {
        let result = try SpeechAnalyzerEngine.mapResult(start: 0,end: 0.1,text: "late early",
            runs: [("late",0.06,0.08),("early",0.01,0.02)],origin: 0,duration: 0.1)
        XCTAssertNil(result.words)
    }
    func testUnusableSpeechResultBoundsKeepTextThroughCoordinator() async throws {
        for bounds in [(0.02,0.02),(0.04,0.02),(Double.nan,Double.infinity),(0.1,0.1),(0.02,0.0201)] {
            for existingForget in [false,true] {
                let (repository,store,_) = try fixture(); try store.close()
                let result = try SpeechAnalyzerEngine.mapResult(start: bounds.0,end: bounds.1,text: "keep text",
                    runs: [("keep",0,0.01)],origin: 0,duration: 0.1)
                XCTAssertEqual(result.startUnixMilliseconds,0,"unusable timing starts at batch start")
                XCTAssertEqual(result.endUnixMilliseconds,100,"unusable timing ends at batch end")
                XCTAssertNil(result.words)
                if existingForget {
                    try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,100060,100080,'removed')") }
                }
                let engine = S2Engine(); engine.mapped = result
                try await TranscriptionCoordinator(repository: repository) { engine }.catchUp()
                XCTAssertEqual(try read(repository) { try String.fetchAll($0,sql: "SELECT text FROM transcript_chunk") },existingForget ? [] : ["keep text"])
                XCTAssertEqual(try scalar(repository,"SELECT draft_failures FROM transcription_progress"),0)
                if !existingForget {
                    XCTAssertEqual(try read(repository) { try Double.fetchOne($0,sql: "SELECT start_time FROM transcript_chunk") },100)
                    XCTAssertEqual(try read(repository) { try Double.fetchOne($0,sql: "SELECT end_time FROM transcript_chunk") },100.1)
                    try await repository.database.queue.write { try repository.forget(segmentID: 1,start: 100060,end: 100080,in: $0) }
                    try repository.rewriter.drain()
                    XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcript_chunk"),0,"later forget anywhere in batch removes untimed text")
                }
            }
        }
    }
    func testEqualAndCloseRingWallsPreserveResultsAndMappedWordsWithoutReversedChunks() async throws {
        for spacing: UInt64 in [0,5] {
            for timedWords in [false,true] {
                let (repository,initial,_) = try fixture(); try initial.close()
                try await repository.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=1") }
                let store = try CaptureStore(directory: repository.root.appendingPathComponent("ring"))
                let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech",withExtension: "frames")))
                let size: UInt16 = try bytes.integer(at: 0), packet = bytes.subdata(in: 2..<(2 + Int(size)))
                for (index,offset) in [UInt64(0),spacing,spacing + 20].enumerated() {
                    try store.append(.init(arrivalUnixMilliseconds: 100000 + offset,packetID: UInt16(index),source: .ring,opus: packet))
                }
                try store.close()
                try repository.register(url: XCTUnwrap(store.segmentURLs().first))
                if timedWords { try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(2,100000,100001,'removed')") } }
                let engine = S2Engine()
                engine.mapped = .init(startUnixMilliseconds: timedWords ? 0 : 19,endUnixMilliseconds: timedWords ? 60 : 25,text: "kept",engine: "fixture",isFinal: true,
                    words: timedWords ? [.init(startUnixMilliseconds: 19,endUnixMilliseconds: 25,text: "kept")] : nil)
                do { try await TranscriptionCoordinator(repository: repository) { engine }.catchUp() }
                catch { XCTFail("equal/close walls must not fail a batch: \(error)") }
                XCTAssertEqual(try scalar(repository,"SELECT draft_failures FROM transcription_progress"),0)
                XCTAssertEqual(try read(repository) { try String.fetchAll($0,sql: "SELECT text FROM transcript_chunk") },["kept"],"must preserve result and individual word text")
                XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcript_chunk WHERE end_time<=start_time"),0)
            }
        }
    }
    func testCoordinatorOutOfOrderWordsNeverCreateReversedChunk() async throws {
        let (repository,store,_) = try fixture(); try store.close()
        try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,100080,100100,'removed')") }
        let engine = S2Engine(); engine.text = "late early"
        engine.words = [.init(startUnixMilliseconds: 50,endUnixMilliseconds: 60,text: "late"),.init(startUnixMilliseconds: 10,endUnixMilliseconds: 20,text: "early")]
        do { try await TranscriptionCoordinator(repository: repository) { engine }.catchUp() }
        catch { XCTFail("out of order words threw \(error)") }
        XCTAssertEqual(try scalar(repository,"SELECT draft_failures FROM transcription_progress"),0)
        XCTAssertEqual(try scalar(repository,"SELECT count(*) FROM transcript_chunk WHERE end_time<start_time"),0)
        XCTAssertEqual(try read(repository) { try String.fetchAll($0,sql:"SELECT text FROM transcript_chunk ORDER BY start_time") },["early","late"])
    }
}

extension S2LifecycleTests {
    func testCoordinatorMasksWholeFrameTouchingForgottenRange() async throws {
        let (repository,store,url) = try fixture(); try store.close()
        let reader = try SegmentAudioReader(url: url)
        var original: [Int16] = []
        while let frame = try reader.next() { original += frame.samples }
        XCTAssertTrue(original[320..<640].contains { $0 != 0 })
        // A replayed range must mask every sample in the frame the file filter silences.
        try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,100025,100030,'removed')") }
        let engine = S2Engine()
        try await TranscriptionCoordinator(repository: repository) { engine }.catchUp()
        XCTAssertTrue(engine.samples[320..<640].allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(engine.samples[..<320]),TranscriptionAudio.process(Array(original[..<320])))
        XCTAssertEqual(Array(engine.samples[640...]),TranscriptionAudio.process(Array(original[640...])))
    }
}


extension S2LifecycleTests {
    func testNonemptyOvershootKeepsClampedSpanPastForgottenFirstFrame() async throws {
        let (repository,store,_) = try fixture(); try store.close()
        try await repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,100000,100020,'removed')") }
        let result = try SpeechAnalyzerEngine.mapResult(start: 0.04,end: 0.1015,text: "survives overshoot",
            runs: [("survives",0.04,0.1015)],origin: 0,duration: 0.1)
        XCTAssertEqual(result.startUnixMilliseconds,40)
        XCTAssertEqual(result.endUnixMilliseconds,100)
        XCTAssertNil(result.words)
        let engine = S2Engine(); engine.mapped = result
        try await TranscriptionCoordinator(repository: repository) { engine }.catchUp()
        try await repository.database.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db,sql: "SELECT text FROM transcript_chunk"),["survives overshoot"])
            XCTAssertEqual(try Double.fetchOne(db,sql: "SELECT start_time FROM transcript_chunk"),100.04)
            XCTAssertEqual(try Double.fetchOne(db,sql: "SELECT end_time FROM transcript_chunk"),100.1)
            XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT draft_failures FROM transcription_progress"),0)
        }
    }
}

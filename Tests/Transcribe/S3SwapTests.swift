import XCTest
import GRDB
@testable import Recap

private final class S3Engine: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    var samples: [Int16] = []
    init() { let stream = AsyncThrowingStream<TimedTranscript, Error>.makeStream(); results = stream.stream; continuation = stream.continuation }
    func ingest(_ pcm: PCMChunk) async throws { samples += pcm.samples }
    func finish() async throws {
        continuation.yield(.init(startUnixMilliseconds: 0, endUnixMilliseconds: UInt64(samples.count / 16), text: "new words", engine: "fake", isFinal: true))
        continuation.finish()
    }
}

extension S3SwapTests {
    func testCheckpointIdentitySurvivesChunkSizeChange() throws {
        let (repository,url) = try fixture(draft: false)
        let snapshot = try repository.beginReplacement(segment: 1,provenance: provenance)
        let short = try TranscriptionCheckpoint.identity(snapshot: snapshot,provenance: provenance,url: url,chunkSeconds: 30)
        let long = try TranscriptionCheckpoint.identity(snapshot: snapshot,provenance: provenance,url: url,chunkSeconds: 600)
        XCTAssertEqual(short,long)
        try repository.cancelReplacement(snapshot)
    }
    func testCheckpointWrittenBeforeCC1SurvivesTheIdentityChange() throws {
        let (repository,url) = try fixture(draft: false)
        let snapshot = try repository.beginReplacement(segment: 1,provenance: provenance)
        let identity = try TranscriptionCheckpoint.identity(snapshot: snapshot,provenance: provenance,url: url,chunkSeconds: 30)
        var legacy = try JSONDecoder().decode([String].self,from: Data(identity.utf8)); legacy.append("30")
        let legacyIdentity = String(decoding: try JSONEncoder().encode(legacy),as: UTF8.self)
        var paid = TranscriptionCheckpoint(through: snapshot.start); paid.frames = 50
        paid.pieces = [TimedTranscript(startUnixMilliseconds: 100000,endUnixMilliseconds: 101000,text: "paid words",engine: "fake",isFinal: true)]
        try repository.checkpointReplacement(paid,snapshot: snapshot,identity: legacyIdentity,engine: provenance.checkpointKey)
        let resumed = try repository.replacementCheckpoint(segment: 1,identity: identity,engine: provenance.checkpointKey)
        XCTAssertEqual(resumed?.pieces.map(\.text),["paid words"])
        XCTAssertEqual(resumed?.frames,50)
        var otherModel = legacy; otherModel[1] = "other"
        XCTAssertFalse(TranscriptionCheckpoint.matches(stored: String(decoding: try JSONEncoder().encode(otherModel),as: UTF8.self),current: identity))
        try repository.cancelReplacement(snapshot)
    }
    func testReplacementSnapshotRetainsChosenBoundsAndSharedGeneration() throws {
        let (r,_) = try fixture(draft: false)
        try r.database.queue.write { try r.forget(segmentID: 1,start: 100025,end: 100030,in: $0) }
        let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
        XCTAssertEqual(snapshot.forgotten.ranges,[ForgottenRange(start: 100020,end: 100040,chosenStart: 100025,chosenEnd: 100030)])
        XCTAssertEqual(snapshot.forgotten.revision,try r.forgetSnapshot(segmentID: 1).revision)
        XCTAssertEqual(snapshot.forgotten.revision,try r.database.queue.read { try TranscriptRepository.forgetRevision(in: $0,segmentID: 1) })
        XCTAssertGreaterThan(snapshot.forgotten.revision,try scalar(r,"SELECT MAX(id) FROM forgotten_range"))
        try r.cancelReplacement(snapshot)
    }
    func testReplacementSnapshotRejectsMissingChosenBoundsWithoutLeavingBuildingRun() throws {
        let (r,_) = try fixture(draft: false)
        try r.database.queue.write { db in
            try r.forget(segmentID: 1,start: 100025,end: 100030,in: db)
            try db.execute(sql: "UPDATE forgotten_range SET chosen_start=NULL")
        }
        XCTAssertThrowsError(try r.beginReplacement(segment: 1,provenance: provenance)) { error in
            guard case ForgottenRange.ReadError.missingChosenBounds = error else { return XCTFail("wrong chosen-bound guard: \(error)") }
        }
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='building'"),0)
    }
    func testCloseTimeWideningRefusesSwapWithoutNewRangeOrFailureThenRereads() throws {
        let (r,original) = try fixture(draft: false)
        let packet = try XCTUnwrap(CaptureFileReader(url: original).next()).opus
        let store = try CaptureStore(directory: r.root)
        defer { try? store.close() }
        try store.append(.init(arrivalUnixMilliseconds: 200000,packetID: 0,source: .live,opus: packet))
        let url = try XCTUnwrap(store.openFileURL)
        try r.register(url: url)
        try r.database.queue.write { try r.forget(segmentID: 2,start: 200000,end: 200001,in: $0) }
        let stale = try r.beginReplacement(segment: 2,provenance: provenance)
        let rangeID = try scalar(r,"SELECT MAX(id) FROM forgotten_range WHERE segment_id=2")
        XCTAssertEqual(stale.forgotten.ranges.first?.end,200020)
        for id in [UInt16(1),2] { try store.append(.init(arrivalUnixMilliseconds: 200000,packetID: id,source: .live,opus: packet)) }
        try store.close()
        try r.rewriter.removeForgottenFrames(segmentID: 2)
        XCTAssertEqual(try scalar(r,"SELECT MAX(id) FROM forgotten_range WHERE segment_id=2"),rangeID)
        XCTAssertEqual(try r.progress(segment: 2).frames,stale.frameCount)
        let freshForget = try r.forgetSnapshot(segmentID: 2)
        XCTAssertGreaterThan(freshForget.revision,stale.forgotten.revision)
        XCTAssertEqual(freshForget.ranges,[ForgottenRange(start: 200000,end: 200060,chosenStart: 200000,chosenEnd: 200001)])
        let before = try state(r), size = UInt64(try Data(contentsOf: url).count)
        XCTAssertThrowsError(try r.swapReplacement(stale,accepted: [],rejected: [200000..<200060],frameCount: 3,consumedFileSize: size,consumedThrough: 200060)) { error in
            guard case TranscriptRepository.WriteError.forgottenAudioChanged = error else { return XCTFail("widening must win over rejection: \(error)") }
        }
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
        let fresh = try r.beginReplacement(segment: 2,provenance: provenance)
        let frames = try XCTUnwrap(SegmentBatcher(url: url).nextBatch())
        XCTAssertEqual(frames.count,3)
        XCTAssertTrue(SegmentBatcher.samples(frames,forgotten: fresh.forgotten.ranges).allSatisfy { $0 == 0 })
        try r.swapReplacement(fresh,accepted: [],rejected: [],frameCount: 3,consumedFileSize: size,consumedThrough: 200060)
        XCTAssertEqual(try scalar(r,"SELECT sealed FROM transcription_progress WHERE segment_id=2"),1)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_chunk WHERE segment_id=2"),0)
    }
    func testBatcherPreservesS2PositiveSpansAtEqualAndCloseRingWalls() throws {
        for spacing: UInt64 in [0,5] {
            let frames = [UInt64(100000),100000 + spacing,100020 + spacing].enumerated().map {
                DecodedAudioFrame(samples: Array(repeating: 1,count: 320),wallMilliseconds: $0.element,consumedFrames: $0.offset + 1)
            }
            let untimed = try SegmentBatcher.map([.init(startUnixMilliseconds: 19,endUnixMilliseconds: 25,text: "kept",engine: "fake",isFinal: true)],frames: frames,forgotten: [])
            XCTAssertEqual(untimed.map(\.text),["kept"])
            XCTAssertEqual(untimed.first?.startUnixMilliseconds,100019)
            XCTAssertEqual(untimed.first?.endUnixMilliseconds,100020)
            let timed = try SegmentBatcher.map([.init(startUnixMilliseconds: 0,endUnixMilliseconds: 60,text: "kept",engine: "fake",isFinal: true,
                words: [.init(startUnixMilliseconds: 19,endUnixMilliseconds: 25,text: "kept")])],frames: frames,forgotten: [.init(start: 100000,end: 100001)])
            XCTAssertEqual(timed.map(\.text),["kept"])
            XCTAssertTrue(timed.allSatisfy { $0.endUnixMilliseconds > $0.startUnixMilliseconds })
        }
    }
    func testBatcherClipsAndSeparatesWordsLikeS2AndSkipsZeroDurationResults() throws {
        let frames = (0..<5).map { DecodedAudioFrame(samples: Array(repeating: 1,count: 320),wallMilliseconds: UInt64(100000 + $0 * 20),consumedFrames: $0 + 1) }
        let mapped = try SegmentBatcher.map([.init(startUnixMilliseconds: 5,endUnixMilliseconds: 100,text: "clipped late early forgotten",engine: "fake",isFinal: true,
            words: [.init(startUnixMilliseconds: 0,endUnixMilliseconds: 20,text: "clipped"),
                    .init(startUnixMilliseconds: 50,endUnixMilliseconds: 60,text: "late"),
                    .init(startUnixMilliseconds: 10,endUnixMilliseconds: 20,text: "early"),
                    .init(startUnixMilliseconds: 80,endUnixMilliseconds: 120,text: "forgotten")])],frames: frames,forgotten: [.init(start: 100080,end: 100100)])
        XCTAssertEqual(mapped.map(\.text),["clipped late","early"])
        XCTAssertEqual(mapped.first?.startUnixMilliseconds,100005)
        XCTAssertTrue(mapped.allSatisfy { $0.endUnixMilliseconds > $0.startUnixMilliseconds })
        XCTAssertEqual(try SegmentBatcher.map([.init(startUnixMilliseconds: 20,endUnixMilliseconds: 20,text: "zero",engine: "fake",isFinal: true)],frames: frames,forgotten: []),[])
    }
    func testBatcherMasksWholeOverlappingFrameLikeS2() {
        let frames = (0..<3).map { DecodedAudioFrame(samples: Array(repeating: Int16($0 + 1),count: 320),wallMilliseconds: UInt64(100000 + $0 * 20),consumedFrames: $0 + 1) }
        let samples = SegmentBatcher.samples(frames,forgotten: [.init(start: 100025,end: 100030)])
        XCTAssertEqual(samples.count,960)
        XCTAssertEqual(Array(samples[..<320]),frames[0].samples)
        XCTAssertTrue(samples[320..<640].allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(samples[640...]),frames[2].samples)
    }
}
final class S3SwapTests: XCTestCase {
    let provenance = STTProvenance(engine: "qwen3-asr", model: "fixture", quantization: "test", version: "one", rank: 30)
    func fixture(draft: Bool = true) throws -> (TranscriptRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try fixture.integer(at: 0)
        let packet = fixture.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root)
        for i in 0..<10 { try store.append(.init(arrivalUnixMilliseconds: 100000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        try store.close(); let url = try XCTUnwrap(store.segmentURLs().first); try repository.register(url: url)
        if draft { try repository.commit(segment: 1, frameCount: 10, results: [piece(0, 200, "old words")], consumedThrough: 100200) }
        return (repository, url)
    }
    func piece(_ start: UInt64, _ end: UInt64, _ text: String) -> TimedTranscript {
        .init(startUnixMilliseconds: 100000 + start, endUnixMilliseconds: 100000 + end, text: text, engine: "fake", isFinal: true)
    }
    func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int64 { try r.database.queue.read { try Int64.fetchOne($0, sql: sql)! } }
    func state(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { db in
            try ["SELECT * FROM transcript_chunk ORDER BY id", "SELECT * FROM transcription_progress", "SELECT * FROM transcript_change ORDER BY id", "SELECT * FROM transcript_run WHERE state='current'"].flatMap { try Row.fetchAll(db, sql: $0).map { String(describing: $0) } }
        }
    }
    func testFakeEngineSwapReplacesFTSAndPreservesAnchor() async throws {
        let (r,url) = try fixture()
        let anchor = try XCTUnwrap(r.searchAnchors("old").first)
        let snapshot = try r.beginReplacement(segment: 1, provenance: provenance)
        let batcher = try SegmentBatcher(url: url)
        let frames = try XCTUnwrap(batcher.nextBatch())
        let results = try await SegmentBatcher.transcribe(frames, makeEngine: { S3Engine() }, forgotten: snapshot.forgotten.ranges)
        try r.swapReplacement(snapshot, accepted: results, rejected: [], frameCount: 10, consumedFileSize: UInt64(Data(contentsOf: url).count), consumedThrough: 100200)
        XCTAssertEqual(try r.database.search("old"), [])
        XCTAssertEqual(try r.searchAnchors("new").count, 1)
        XCTAssertEqual(try r.resolve(anchor).map(\.text), ["new words"])
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_chunk"),1)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='superseded'"),1)
        XCTAssertEqual(try scalar(r,"SELECT words_changed FROM transcript_change ORDER BY id DESC LIMIT 1"),1)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_change WHERE kind='replaced' AND start_time=100000 AND end_time=100200"),1)
    }
    func testRejectedBoundaryAndStraddlingPiecesKeepCurrentSnapshot() throws {
        for cuts in [[(0,4000),(4000,12000),(12000,20000)],[(0,11000),(11000,20000)]] {
            let (r,url) = try fixture(draft: false)
            try r.commit(segment: 1,frameCount: 10,results: cuts.map { piece(UInt64($0.0),UInt64($0.1),"draft") })
            let snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
            XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(0,10000,"accepted")],rejected: [110000..<120000],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 120000))
            XCTAssertEqual(try state(r),before)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed' AND error='rejected_piece'"),1)
        }
    }
    func testUncoveredDraftWordsFailWithoutMutation() throws {
        let (r,url) = try fixture(); let snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
        XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(400,600,"miss")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100600))
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE error='missing_piece'"),1)
    }
    func testStaleRunAndFrameCountRefuseWithoutFailure() throws {
        for changeRun in [false,true] {
            let (r,url) = try fixture(); let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
            try r.database.queue.write { db in
                if changeRun { try db.execute(sql:"UPDATE transcript_run SET state='superseded' WHERE state='current'") }
                else { try db.execute(sql:"UPDATE transcription_progress SET frame_count=11") }
            }
            let before = try state(r)
            XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(0,200,"new")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200))
            XCTAssertEqual(try state(r),before)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
        }
    }
    func testForgetRaceRefusesThenRereadSwapNeverResurrects() throws {
        let (r,url) = try fixture(); let stale = try r.beginReplacement(segment: 1,provenance: provenance)
        try r.database.queue.write { try r.forget(segmentID: 1,start: 100060,end: 100100,in: $0) }
        let before = try state(r)
        XCTAssertThrowsError(try r.swapReplacement(stale,accepted: [piece(0,200,"stale")],rejected: [100000..<100200],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200)) { error in
            guard case TranscriptRepository.WriteError.forgottenAudioChanged = error else { return XCTFail("wrong guard: \(error)") }
        }
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
        let fresh = try r.beginReplacement(segment: 1,provenance: provenance)
        try r.swapReplacement(fresh,accepted: [piece(0,60,"before"),piece(100,200,"after")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_chunk WHERE start_time<100.1 AND end_time>100.06"),0)
    }
    func testFirstTranscriptAddsSealsAndAdvancesOnlyItsCursor() throws {
        let (r,url) = try fixture(draft: false)
        let other = r.root.appendingPathComponent("200000-" + UUID().uuidString + ".opuslog")
        try Data(contentsOf: url).write(to: other); try r.register(url: other)
        try r.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET frame_count=7,consumed_file_size=123,consumed_through_ms=200140 WHERE segment_id=2") }
        let otherBefore = try r.database.queue.read { try Row.fetchOne($0,sql: "SELECT * FROM transcription_progress WHERE segment_id=2")! }
        let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
        let size = UInt64(try Data(contentsOf: url).count)
        try r.swapReplacement(snapshot,accepted: [piece(0,200,"first")],rejected: [],frameCount: 10,consumedFileSize: size,consumedThrough: 100200)
        XCTAssertEqual(try scalar(r,"SELECT sealed FROM transcription_progress WHERE segment_id=1"),1)
        XCTAssertEqual(try scalar(r,"SELECT frame_count FROM transcription_progress WHERE segment_id=1"),10)
        XCTAssertEqual(try scalar(r,"SELECT consumed_file_size FROM transcription_progress WHERE segment_id=1"),Int64(size))
        XCTAssertEqual(try scalar(r,"SELECT consumed_through_ms FROM transcription_progress WHERE segment_id=1"),100200)
        XCTAssertEqual(try r.database.queue.read { try Double.fetchOne($0,sql: "SELECT end_time FROM segment WHERE id=1") },100.2)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_change WHERE segment_id=1 AND kind='added' AND start_time=100000 AND end_time=100200"),1)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE segment_id=1 AND state='current' AND finished_at IS NOT NULL"),1)
        XCTAssertEqual(try r.database.queue.read { try Row.fetchOne($0,sql: "SELECT * FROM transcription_progress WHERE segment_id=2")! },otherBefore)
    }
    func testNormalizedWordsAnd1500WordTiming() {
        let words = Array(repeating: "will",count: 1500).joined(separator: " ")
        let started = Date()
        XCTAssertFalse(TranscriptRepository.wordsChanged(words, words.uppercased() + "!"))
        XCTAssertTrue(TranscriptRepository.wordsChanged(words, Array(repeating: "will",count: 1499).joined(separator: " ") + " won't"))
        XCTAssertLessThan(Date().timeIntervalSince(started),0.05)
        XCTAssertFalse(TranscriptRepository.wordsChanged("Hello, WORLD!", "hello world"))
    }
    func testBatcherMatchesCoordinatorAtCutsGapsAndSilencesInPlace() async throws {
        let (r,url) = try fixture(draft: false)
        let engine = S3Engine()
        try await TranscriptionCoordinator(repository: r,maxChunkSeconds: 1) { engine }.catchUp()
        let expected = try r.searchAnchors("new")
        let batcher = try SegmentBatcher(url: url,maxChunkSeconds: 1)
        let frames = try XCTUnwrap(batcher.nextBatch())
        let mapped = try await SegmentBatcher.transcribe(frames,makeEngine: { S3Engine() },forgotten: [])
        XCTAssertEqual(expected.first?.start,Int64(mapped[0].startUnixMilliseconds))
        XCTAssertEqual(expected.first?.end,Int64(mapped[0].endUnixMilliseconds))
        let samples = SegmentBatcher.samples(frames,forgotten: [.init(start: 100040,end: 100080)])
        XCTAssertEqual(samples.count,frames.count * 320)
        XCTAssertTrue(samples[640..<1280].allSatisfy { $0 == 0 })
        XCTAssertEqual(frames.last?.consumedFrames,10)
        let gapFrames = [DecodedAudioFrame(samples: Array(repeating: 1,count: 320),wallMilliseconds: 1000,consumedFrames: 1),DecodedAudioFrame(samples: Array(repeating: 2,count: 320),wallMilliseconds: 2000,consumedFrames: 2)]
        let atCut = try SegmentBatcher.map([.init(startUnixMilliseconds: 0,endUnixMilliseconds: 20,text: "cut",engine: "fake",isFinal: true)],frames: gapFrames,forgotten: [])
        XCTAssertEqual(atCut.first?.endUnixMilliseconds,1020)
    }
    func testRangePlaybackMatchesChunkAndMasksForgottenSamples() throws {
        let (r,url) = try fixture()
        let chunk = TranscriptChunk(id: 999,segmentID: 1,start: 100.02,end: 100.14,text: "irrelevant",audioPath: url.lastPathComponent)
        let unmasked = try TranscriptPlayback.samples(url: url,start: 100020,end: 100140,forgotten: [])
        let reader = try SegmentAudioReader(url: url)
        var independentlyDecoded: [Int16] = []
        while let frame = try reader.next() {
            if frame.wallMilliseconds >= 100020 && frame.wallMilliseconds < 100140 { independentlyDecoded += frame.samples }
        }
        XCTAssertEqual(unmasked,independentlyDecoded)
        XCTAssertTrue(unmasked.contains { $0 != 0 })
        XCTAssertEqual(try TranscriptPlayback.samples(for: chunk,root: r.root),independentlyDecoded)
        let masked = try TranscriptPlayback.samples(url: url,start: 100020,end: 100140,forgotten: [.init(start: 100040,end: 100080)])
        XCTAssertEqual(masked.count,1920)
        XCTAssertEqual(Array(masked[..<320]),Array(unmasked[..<320]))
        XCTAssertTrue(masked[320..<960].allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(masked[960...]),Array(unmasked[960...]))
    }
    func testActualBatchCutsGapBackwardsAndPLCMatchCoordinator() async throws {
        let (r,url) = try fixture(draft: false)
        let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
        var arrivals: [UInt64] = (0..<65).map { 200000 + UInt64($0 * 20 + ($0 >= 4 ? 20 : 0)) }
        arrivals += (0..<8).map { 210000 + UInt64($0 * 20) }
        arrivals += (0..<7).map { 209000 + UInt64($0 * 20) }
        // The production writer refuses backwards clocks. Serialize a reader
        // fixture directly to exercise its supported backwards-clock recovery.
        let file = r.root.appendingPathComponent("200000-" + UUID().uuidString + ".opuslog")
        var data = Data(try Data(contentsOf: url).prefix(11)); data.appendInteger(UInt64(200000))
        for (i,time) in arrivals.enumerated() {
            data.appendInteger(time)
            let id = UInt16(i + (i >= 4 ? 1 : 0))
            data.appendInteger(id); data.appendInteger(id); data.appendInteger(UInt64(0)); data.append(CaptureSource.live.rawValue)
            data.appendInteger(UInt32(packet.count)); data.append(packet)
        }
        try data.write(to: file); try r.register(url: file)
        try await TranscriptionCoordinator(repository: r,maxChunkSeconds: 1) { S3Engine() }.catchUp()
        let expected = try r.searchAnchors("new").filter { $0.segmentID == 2 }
        let batcher = try SegmentBatcher(url: file,maxChunkSeconds: 1)
        var actual: [TimedTranscript] = [], counts: [Int] = []
        while let frames = try batcher.nextBatch() {
            counts.append(frames.count)
            actual += try await SegmentBatcher.transcribe(frames,makeEngine: { S3Engine() },forgotten: [])
        }
        XCTAssertGreaterThan(counts.count,2)
        XCTAssertEqual(actual.sorted { $0.startUnixMilliseconds < $1.startUnixMilliseconds }.map { Int64($0.startUnixMilliseconds) },expected.map(\.start))
        XCTAssertEqual(actual.sorted { $0.startUnixMilliseconds < $1.startUnixMilliseconds }.map { Int64($0.endUnixMilliseconds) },expected.map(\.end))
        XCTAssertEqual(counts.reduce(0,+),81)
    }
    func testSwapSQLFailureRollsBackChunksRunsAndOutbox() throws {
        let (r,url) = try fixture(); let snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
        try r.database.queue.write { try $0.execute(sql: "CREATE TRIGGER fail_s3_outbox BEFORE INSERT ON transcript_change BEGIN SELECT RAISE(ABORT,'fixture'); END") }
        XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(0,200,"replacement")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200))
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='building'"),1)
        XCTAssertEqual(try r.database.search("old"),["old words"])
    }
    @MainActor func testPlaybackLeaseReleasedOnSuccessThrowCancelAndForgetRace() async throws {
        let (r,url) = try fixture(); var released = 0
        func lease(_ validation: @escaping () throws -> Void = {}) -> TranscriptPlayback.AudioLease {
            .init(url: url,forgotten: [],validate: validation,release: { released += 1 })
        }
        _ = try await TranscriptPlayback.prepare(segment: 1,start: 100000,end: 100100,lease: { _ in lease() })
        XCTAssertEqual(released,1)
        do { _ = try await TranscriptPlayback.prepare(segment: 1,start: 100100,end: 100000,lease: { _ in lease() }); XCTFail("bad range") } catch { }
        XCTAssertEqual(released,2)
        let cancelled = Task { @MainActor in
            try await TranscriptPlayback.prepare(segment: 1,start: 100000,end: 100100,lease: { _ in
                withUnsafeCurrentTask { $0?.cancel() }; return lease()
            })
        }
        do { _ = try await cancelled.value; XCTFail("cancel") } catch is CancellationError { }
        XCTAssertEqual(released,3)
        do {
            _ = try await TranscriptPlayback.prepare(segment: 1,start: 100000,end: 100100,lease: { _ in lease { throw TranscriptRepository.WriteError.forgottenAudioChanged } })
            XCTFail("forget race")
        } catch TranscriptRepository.WriteError.forgottenAudioChanged { }
        XCTAssertEqual(released,4)
        let playback = TranscriptPlayback(); playback.repository = r
        let prepared = try await playback.prepare(segment: 1,start: 100000,end: 100100)
        XCTAssertEqual(prepared.samples.count,1600)
    }
    func testEmptyAcceptedPieceCannotCoverDraftAndOverlapsAreInvalid() throws {
        for accepted in [[piece(0,200," \n ")],[piece(0,150,"one"),piece(100,200,"two")]] {
            let (r,url) = try fixture(); let snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
            XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: accepted,rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200))
            XCTAssertEqual(try state(r),before)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),1)
        }
    }
    func testFirstTranscriptRefusesOpenFileAndPartialDraftSealsOnlyClosed() throws {
        for draft in [false,true] {
            let (base,url) = try fixture(draft: draft)
            let open = try TranscriptRepository(database: base.database,root: base.root,isFileOpen: { _ in true },rewriteAfterCommit: false)
            let snapshot = try open.beginReplacement(segment: 1,provenance: provenance), before = try state(open)
            XCTAssertThrowsError(try open.swapReplacement(snapshot,accepted: [piece(0,200,"new")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200))
            XCTAssertEqual(try state(open),before)
            XCTAssertEqual(try scalar(open,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
            let closed = try base.beginReplacement(segment: 1,provenance: provenance)
            try base.swapReplacement(closed,accepted: [piece(0,200,"closed")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200)
            XCTAssertEqual(try scalar(base,"SELECT sealed FROM transcription_progress"),1)
        }
    }
    func testCaseAndPunctuationOnlySwapWritesUnchangedOutboxAndCancelKeepsCurrent() throws {
        let (r,url) = try fixture(); let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
        try r.swapReplacement(snapshot,accepted: [piece(0,200,"OLD, WORDS!")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200)
        XCTAssertEqual(try scalar(r,"SELECT words_changed FROM transcript_change ORDER BY id DESC LIMIT 1"),0)
        let before = try state(r), cancelled = try r.beginReplacement(segment: 1,provenance: provenance)
        try r.cancelReplacement(cancelled)
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='building'"),0)
    }
    func testBatcherClampsAtSixHundredSeconds() throws {
        let (r,url) = try fixture(draft: false)
        let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
        let file = r.root.appendingPathComponent("large.opuslog")
        var data = Data(try Data(contentsOf: url).prefix(19))
        for i in 0..<30001 {
            data.appendInteger(UInt64(100000 + i * 20)); data.appendInteger(UInt16(i)); data.appendInteger(UInt16(i)); data.appendInteger(UInt64(0))
            data.append(CaptureSource.live.rawValue); data.appendInteger(UInt32(packet.count)); data.append(packet)
        }
        try data.write(to: file)
        let batcher = try SegmentBatcher(url: file,maxChunkSeconds: 1000)
        XCTAssertEqual(try batcher.nextBatch()?.count,30000)
        XCTAssertEqual(try batcher.nextBatch()?.count,1)
        XCTAssertNil(try batcher.nextBatch())
    }
    func testNoForeignKeyToChunks() throws {
        let (r,_) = try fixture()
        try r.database.queue.read { db in
            for name in try String.fetchAll(db,sql: "SELECT name FROM sqlite_master WHERE type='table'") {
                XCTAssertFalse(try Row.fetchAll(db,sql: "PRAGMA foreign_key_list(\"\(name)\")").contains { ($0["table"] as String)=="transcript_chunk" })
            }
        }
    }
    @MainActor func testLocalPlaybackUsesSharedRepositoryDuringCoordinatorCommit() async throws {
        let (r,_) = try fixture(draft: false)
        let playback = TranscriptPlayback(); playback.repository = r
        let commitReady = expectation(description: "coordinator reached commit")
        let allowCommit = DispatchSemaphore(value: 0)
        let commitEntering = DispatchSemaphore(value: 0)
        let coordinator = TranscriptionCoordinator(repository: r,onWillCommit: {
            commitReady.fulfill()
            guard allowCommit.wait(timeout: .now() + 5) == .success else {
                XCTFail("playback never opened its repository read")
                return
            }
            commitEntering.signal()
        }) { S3Engine() }
        let commit = Task { try await coordinator.catchUp() }
        await fulfillment(of: [commitReady],timeout: 5)
        let expectedConnection = try await r.database.queue.read { $0.sqliteConnection.map { UInt(bitPattern: $0) } }
        playback.onLocalRead = { db in
            XCTAssertEqual(db.sqliteConnection.map { UInt(bitPattern: $0) },expectedConnection,"playback must use the injected database connection")
            XCTAssertFalse(Thread.isMainThread)
            // Release the coordinator only while the shared queue's playback
            // read is held, then wait for its real pre-commit checkpoint.
            allowCommit.signal()
            XCTAssertEqual(commitEntering.wait(timeout: .now() + 5),.success)
        }
        _ = try await playback.prepare(segment: 1,start: 100000,end: 100100)
        try await commit.value
        XCTAssertEqual(try scalar(r,"SELECT draft_failures FROM transcription_progress"),0)
        XCTAssertEqual(try scalar(r,"SELECT sealed FROM transcription_progress"),1)
    }
    @MainActor func testRejectedLocalPlaybackLeaseReschedulesHeldRewrite() async throws {
        let (r,_) = try fixture()
        let playback = TranscriptPlayback(); playback.repository = r
        playback.onDecodeFrame = { XCTFail("decoded against a stale generation") }
        playback.onLocalReadHold = {
            try r.database.queue.write { try r.forget(segmentID: 1,start: 100040,end: 100080,in: $0) }
            r.rewriter.schedule(segmentID: 1)
            try r.rewriter.drain()
            XCTAssertTrue(try r.hasPendingRewrite(segmentID: 1), "Active read hold must block rewrite")
        }
        do { _ = try await playback.prepare(segment: 1,start: 100000,end: 100100); XCTFail("pending rewrite must refuse lease") }
        catch TranscriptRepository.WriteError.forgottenAudioChanged { }
        try r.rewriter.drain()
        XCTAssertFalse(try r.hasPendingRewrite(segmentID: 1), "Rejected lease must reschedule after releasing hold")
    }
    func testUntimedForgottenEdgesKeepSafeTextAndCoverDraft() throws {
        for leading in [false,true] {
            let (r,url) = try fixture(draft: false)
            try r.commit(segment: 1,frameCount: 10,results: [piece(40,160,"safe draft")])
            try r.database.queue.write { try r.forget(segmentID: 1,start: leading ? 100000 : 100180,end: leading ? 100020 : 100200,in: $0) }
            let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
            let frames = try XCTUnwrap(SegmentBatcher(url: url).nextBatch())
            let mapped = try SegmentBatcher.map([.init(startUnixMilliseconds: 0,endUnixMilliseconds: 200,text: "safe new words",engine: "fake",isFinal: true)],frames: frames,forgotten: snapshot.forgotten.ranges)
            XCTAssertEqual(mapped.map(\.text),["safe new words"])
            XCTAssertEqual(mapped.first?.startUnixMilliseconds,leading ? 100020 : 100000)
            XCTAssertEqual(mapped.first?.endUnixMilliseconds,leading ? 100200 : 100180)
            try r.swapReplacement(snapshot,accepted: mapped,rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200)
            XCTAssertEqual(try r.database.search("safe"),["safe new words"])
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
        }
    }
    func testUntimedInteriorForgetFailsInsteadOfDroppingPaidText() throws {
        let frames = (0..<150).map { DecodedAudioFrame(samples: Array(repeating: 1,count: 320),wallMilliseconds: UInt64(100000 + $0 * 20),consumedFrames: $0 + 1) }
        XCTAssertThrowsError(try SegmentBatcher.map([.init(startUnixMilliseconds: 0,endUnixMilliseconds: 3000,text: "cannot bridge",engine: "fake",isFinal: true)],frames: frames,forgotten: [.init(start: 101000,end: 102000)]))
    }
    func testMalformedInvertedResultDoesNotDiscardValidSibling() throws {
        let frames = (0..<10).map { DecodedAudioFrame(samples: Array(repeating: 1,count: 320),wallMilliseconds: UInt64(100000 + $0 * 20),consumedFrames: $0 + 1) }
        let results = [
            TimedTranscript(startUnixMilliseconds: 100,endUnixMilliseconds: 20,text: "bad",engine: "fake",isFinal: true),
            TimedTranscript(startUnixMilliseconds: 20,endUnixMilliseconds: 80,text: "paid text",engine: "fake",isFinal: true)
        ]
        let mapped = try SegmentBatcher.map(results,frames: frames,forgotten: [])
        XCTAssertEqual(mapped.map(\.text),["paid text"])
    }
    func testInteriorForgetSplitsBeforeEngineCallsAndKeepsUntimedTextOnEachSide() async throws {
        let frames = (0..<150).map { DecodedAudioFrame(samples: Array(repeating: Int16($0 + 1),count: 320),wallMilliseconds: UInt64(100000 + $0 * 20),consumedFrames: $0 + 1) }
        let forgotten = [ForgottenRange(start: 101000,end: 102000)]
        var engines: [S3Engine] = []
        let mapped = try await SegmentBatcher.transcribe(frames,makeEngine: {
            let engine = S3Engine(); engines.append(engine); return engine
        },forgotten: forgotten)
        XCTAssertEqual(engines.count,2)
        XCTAssertEqual(engines.map(\.samples),[TranscriptionAudio.process(frames[..<50].flatMap(\.samples)),TranscriptionAudio.process(frames[100...].flatMap(\.samples))])
        XCTAssertEqual(mapped.map(\.text),["new words","new words"])
        XCTAssertEqual(mapped.map(\.startUnixMilliseconds),[100000,102000])
        XCTAssertEqual(mapped.map(\.endUnixMilliseconds),[101000,103000])
        XCTAssertFalse(mapped.contains { piece in forgotten.contains { $0.overlaps(start: piece.startUnixMilliseconds,end: piece.endUnixMilliseconds) } })
        var allForgottenCalls = 0
        let empty = try await SegmentBatcher.transcribe(frames,makeEngine: {
            allForgottenCalls += 1; return S3Engine()
        },forgotten: [.init(start: 100000,end: 103000)])
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(allForgottenCalls,0)
    }
    func testOffBoundaryForgetExcludesWholeOverlappingFramesBeforeTranscribe() async throws {
        let frames = (0..<150).map { DecodedAudioFrame(samples: Array(repeating: Int16($0 + 1),count: 320),wallMilliseconds: UInt64(100000 + $0 * 20),consumedFrames: $0 + 1) }
        let forgotten = [ForgottenRange(start: 101010,end: 101990)]
        var engines: [S3Engine] = []
        let mapped = try await SegmentBatcher.transcribe(frames,makeEngine: {
            let engine = S3Engine(); engines.append(engine); return engine
        },forgotten: forgotten)
        XCTAssertEqual(engines.count,2)
        XCTAssertEqual(engines.map(\.samples),[TranscriptionAudio.process(frames[..<50].flatMap(\.samples)),TranscriptionAudio.process(frames[100...].flatMap(\.samples))],"partial overlaps must exclude each entire 20 ms frame")
        XCTAssertEqual(mapped.map(\.text),["new words","new words"])
        XCTAssertEqual(mapped.map(\.startUnixMilliseconds),[100000,102000])
        XCTAssertEqual(mapped.map(\.endUnixMilliseconds),[101000,103000])
    }
    func testForgetInsideSubTwoSecondClockGapCreatesTwoUntimedEngineSessions() async throws {
        let frames = (0..<100).map { index in
            DecodedAudioFrame(samples: Array(repeating: Int16(index + 1),count: 320),wallMilliseconds: UInt64(100000 + index * 20 + (index >= 50 ? 1000 : 0)),consumedFrames: index + 1)
        }
        let forgotten = [ForgottenRange(start: 101200,end: 101600)]
        var engines: [S3Engine] = []
        let mapped = try await SegmentBatcher.transcribe(frames,makeEngine: {
            let engine = S3Engine(); engines.append(engine); return engine
        },forgotten: forgotten)
        XCTAssertEqual(engines.count,2,"a forgotten clock gap must split engine sessions")
        XCTAssertEqual(engines.map(\.samples),[TranscriptionAudio.process(frames[..<50].flatMap(\.samples)),TranscriptionAudio.process(frames[50...].flatMap(\.samples))])
        XCTAssertEqual(mapped.map(\.text),["new words","new words"])
        XCTAssertEqual(mapped.map(\.startUnixMilliseconds),[100000,102000])
        XCTAssertEqual(mapped.map(\.endUnixMilliseconds),[101000,103000])
    }
    func appendBadTail(_ url: URL, invalid: Bool) throws -> UInt64 {
        let original = UInt64(try Data(contentsOf: url).count)
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.seekToEnd()
        // A full zero metadata record has invalid size=0; a short record is truncated.
        try handle.write(contentsOf: Data(repeating: 0,count: invalid ? 25 : 7))
        return original
    }
    func testClosedInvalidRecordReturnsReadablePrefixAndSkipReason() throws {
        let (_,url) = try fixture(draft: false)
        let prefix = try appendBadTail(url,invalid: true)
        let batcher = try SegmentBatcher(url: url)
        XCTAssertEqual(try batcher.nextBatch()?.count,10)
        XCTAssertNil(try batcher.nextBatch())
        XCTAssertEqual(batcher.completeByteCount,prefix)
        XCTAssertEqual(batcher.skipReason,"Invalid closed record; readable prefix retained")
    }
    func testOpenOrChangedInvalidRecordRemainsAnError() throws {
        for open in [true,false] {
            let (_,url) = try fixture(draft: false)
            _ = try appendBadTail(url,invalid: true)
            let batcher = try SegmentBatcher(url: url,isFileOpen: { _ in open })
            if !open { let h = try FileHandle(forWritingTo: url); try h.seekToEnd(); try h.write(contentsOf: Data([1])); try h.close() }
            XCTAssertThrowsError(try batcher.nextBatch())
            XCTAssertNil(batcher.skipReason)
        }
    }
    func testFirstTranscriptRefusesWrongConsumedSizeWithoutFailure() throws {
        let (r,_) = try fixture(draft: false), snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
        XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(0,200,"first")],rejected: [],frameCount: 10,consumedFileSize: 1,consumedThrough: 100200))
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed'"),0)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcription_skip_file"),0)
    }
    func testClosedUnreadableTailSwapRecordsSkipAtomically() throws {
        for invalid in [true,false] {
            let (r,url) = try fixture(draft: false)
            let prefix = try appendBadTail(url,invalid: invalid), size = UInt64(try Data(contentsOf: url).count)
            let batcher = try SegmentBatcher(url: url)
            var frames: [DecodedAudioFrame] = []
            do { while let batch = try batcher.nextBatch() { frames += batch } }
            catch { XCTFail("Closed tail must retain prefix: \(error)") }
            XCTAssertEqual(frames.count,10)
            XCTAssertEqual(batcher.completeByteCount,prefix)
            let reason = invalid ? "Invalid closed record; readable prefix retained" : "Incomplete closed record; readable prefix retained"
            XCTAssertEqual(batcher.skipReason,reason)
            let snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
            try r.database.queue.write { try $0.execute(sql: "CREATE TRIGGER fail_skip_swap BEFORE INSERT ON transcript_change BEGIN SELECT RAISE(ABORT,'fixture'); END") }
            XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(0,200,"first")],rejected: [],frameCount: 10,consumedFileSize: size,consumedThrough: 100200,skipReason: reason))
            XCTAssertEqual(try state(r),before)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcription_skip_file"),0)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM connection_event WHERE kind='transcription_skip'"),0)
            try r.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_skip_swap") }
            try r.swapReplacement(snapshot,accepted: [piece(0,200,"first")],rejected: [],frameCount: 10,consumedFileSize: size,consumedThrough: 100200,skipReason: reason)
            XCTAssertEqual(try scalar(r,"SELECT sealed FROM transcription_progress"),1)
            XCTAssertEqual(try r.progress(segment: 1).bytes,size)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcription_skip_file"),1)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM connection_event WHERE kind='transcription_skip'"),1)
            let detail = try r.database.queue.read { try String.fetchOne($0,sql: "SELECT detail FROM connection_event WHERE kind='transcription_skip'") }
            XCTAssertTrue(detail?.contains(reason) == true)
        }
    }

    func testSwapAcceptedPieceOverForgetIsInvalidWithoutMutation() throws {
        let (r,url) = try fixture(draft: false)
        try r.commit(segment: 1,frameCount: 10,results: [piece(0,40,"safe draft")],consumedThrough: 100200)
        try r.database.queue.write { try r.forget(segmentID: 1,start: 100060,end: 100100,in: $0) }
        let snapshot = try r.beginReplacement(segment: 1,provenance: provenance), before = try state(r)
        XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: [piece(0,200,"overlap")],rejected: [],frameCount: 10,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: 100200)) { error in
            guard case TranscriptRepository.ReplacementError.invalidPiece = error else { return XCTFail("wrong refusal: \(error)") }
        }
        XCTAssertEqual(try state(r),before)
        XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed' AND error='invalid_piece'"),1)
    }
    func testSealedUpgradePreservesProgressAndDoesNotRequireCurrentFileSize() throws {
        let (r,url) = try fixture()
        let size = UInt64(try Data(contentsOf: url).count)
        try r.finish(segment: 1,consumedFileSize: size)
        XCTAssertEqual(try scalar(r,"SELECT sealed FROM transcription_progress WHERE segment_id=1"),1)
        let before = try r.database.queue.read { try Row.fetchOne($0,sql: "SELECT * FROM transcription_progress WHERE segment_id=1")! }
        let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
        // Size validation belongs to unsealed first-transcript work. A sealed
        // upgrade replaces text without advancing any of the sealed cursor fields.
        try r.swapReplacement(snapshot,accepted: [piece(0,200,"upgrade")],rejected: [],frameCount: 11,consumedFileSize: size + 123,consumedThrough: 100240)
        XCTAssertEqual(try r.database.queue.read { try Row.fetchOne($0,sql: "SELECT * FROM transcription_progress WHERE segment_id=1")! },before)
        XCTAssertEqual(try r.database.search("upgrade"),["upgrade"])
    }
    func testSwapRefusalBranchesRecordExpectedErrorOrDiscardStaleRun() throws {
        enum Refusal: CaseIterable { case beforeStart, afterEnd, nonFinal, fewerFrames, cancelled, engineFailed, consumedBeforeStart }
        for refusal in Refusal.allCases {
            let (r,url) = try fixture(draft: refusal != .consumedBeforeStart)
            let snapshot = try r.beginReplacement(segment: 1,provenance: provenance)
            var accepted = [piece(0,200,"replacement")], frames = 10
            switch refusal {
            case .beforeStart: accepted = [.init(startUnixMilliseconds: 99999,endUnixMilliseconds: 100200,text: "early",engine: "fake",isFinal: true)]
            case .afterEnd: accepted = [piece(0,201,"late")]
            case .nonFinal: accepted = [.init(startUnixMilliseconds: 100000,endUnixMilliseconds: 100200,text: "partial",engine: "fake",isFinal: false)]
            case .fewerFrames: frames = 9
            case .cancelled: try r.cancelReplacement(snapshot)
            case .engineFailed: break
            case .consumedBeforeStart: accepted = []
            }
            let before = try state(r)
            XCTAssertThrowsError(try r.swapReplacement(snapshot,accepted: accepted,rejected: [],frameCount: frames,consumedFileSize: UInt64(Data(contentsOf: url).count),consumedThrough: refusal == .consumedBeforeStart ? snapshot.start - 1 : 100200,engineFailed: refusal == .engineFailed)) { error in
                if refusal == .cancelled {
                    guard case TranscriptRepository.WriteError.staleTranscript = error else { return XCTFail("wrong stale error: \(error)") }
                } else if refusal == .engineFailed {
                    guard case TranscriptRepository.ReplacementError.engineFailure = error else { return XCTFail("wrong engine error: \(error)") }
                } else {
                    guard case TranscriptRepository.ReplacementError.invalidPiece = error else { return XCTFail("wrong invalid error: \(error)") }
                }
            }
            XCTAssertEqual(try state(r),before,"\(refusal)")
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed' AND error='invalid_piece'"),refusal == .cancelled || refusal == .engineFailed ? 0 : 1)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='failed' AND error='engine_error'"),refusal == .engineFailed ? 1 : 0)
            XCTAssertEqual(try scalar(r,"SELECT count(*) FROM transcript_run WHERE state='building'"),0)
        }
    }
    @MainActor func testLocalLeaseDatabaseGateValidationAndReleaseAreOffMain() async throws {
        let (r,_) = try fixture()
        let playback = TranscriptPlayback(); playback.repository = r
        var stages: [String] = []
        playback.onLocalWork = { stage in
            XCTAssertFalse(Thread.isMainThread,"main-thread lease work: \(stage)")
            stages.append(stage)
        }
        playback.onLocalReadHold = { XCTAssertFalse(Thread.isMainThread) }
        let prepared = try await playback.prepare(segment: 1,start: 100000,end: 100100)
        try await prepared.validate()
        for stage in ["audio_path","forgetSnapshot","hasPendingRewrite","beginRead","validate","release"] {
            XCTAssertTrue(stages.contains(stage),"missing off-main checkpoint: \(stage)")
        }
    }
    @MainActor func testRealLocalLeaseValidateRefusesForgetAfterPrepare() async throws {
        let (r,_) = try fixture()
        let playback = TranscriptPlayback(); playback.repository = r
        let prepared = try await playback.prepare(segment: 1,start: 100000,end: 100100)
        try await r.database.queue.write { try r.forget(segmentID: 1,start: 100040,end: 100080,in: $0) }
        do { try await prepared.validate(); XCTFail("real validation must reject changed generation") }
        catch TranscriptRepository.WriteError.forgottenAudioChanged { }
    }
    @MainActor func testClosedPendingRewriteDrainsAndTakesFreshSnapshotBeforePlayback() async throws {
        let (r,_) = try fixture()
        try await r.database.queue.write { db in
            try r.forget(segmentID: 1,start: 100041,end: 100079,in: db)
            // Model a restored row not yet widened against this local file.
            try db.execute(sql: "UPDATE forgotten_range SET start_time=chosen_start,end_time=chosen_end WHERE segment_id=1")
        }
        let before = try r.forgetSnapshot(segmentID: 1)
        XCTAssertTrue(try r.hasPendingRewrite(segmentID: 1))
        let playback = TranscriptPlayback(); playback.repository = r
        var leaseRanges: [ForgottenRange]?
        playback.onLocalLease = { leaseRanges = $0.forgotten }
        let prepared = try await playback.prepare(segment: 1,start: 100000,end: 100100)
        let after = try r.forgetSnapshot(segmentID: 1)
        XCTAssertGreaterThan(after.revision,before.revision)
        XCTAssertNotEqual(after.ranges,before.ranges)
        XCTAssertEqual(leaseRanges,after.ranges,"lease must use the post-rewrite snapshot")
        XCTAssertFalse(try r.hasPendingRewrite(segmentID: 1))
        XCTAssertTrue(prepared.samples[640..<1280].allSatisfy { $0 == 0 })
        try await prepared.validate()
    }
    @MainActor func testPlaybackWaitPreservesUnrelatedAsynchronousRewriteFailure() async throws {
        enum BackgroundFailure: Error { case segmentTwo }
        let (base,url) = try fixture()
        var failSegmentTwo = true
        let r = try TranscriptRepository(database: base.database,root: base.root,rewriteAfterCommit: false,waitForLeases: { id in
            if id == 2 && failSegmentTwo { throw BackgroundFailure.segmentTwo }
        })
        let other = r.root.appendingPathComponent("200000-" + UUID().uuidString + ".opuslog")
        try Data(contentsOf: url).write(to: other)
        try r.register(url: other)
        try await r.database.queue.write { db in
            try r.forget(segmentID: 2,start: 100040,end: 100080,in: db)
            try r.forget(segmentID: 1,start: 100040,end: 100080,in: db)
        }
        r.rewriter.schedule(segmentID: 2)
        r.rewriter.waitForIdle()
        // Recovery can now succeed: only the saved asynchronous error can throw.
        failSegmentTwo = false
        let playback = TranscriptPlayback(); playback.repository = r
        do {
            let prepared = try await playback.prepare(segment: 1,start: 100000,end: 100100)
            XCTAssertTrue(prepared.samples[640..<1280].allSatisfy { $0 == 0 })
            try await prepared.validate()
        } catch { XCTFail("healthy segment playback consumed an unrelated failure: \(error)") }
        XCTAssertFalse(try r.hasPendingRewrite(segmentID: 1))
        XCTAssertThrowsError(try r.rewriter.recover(),"coordinator recovery must still report the saved segment-two failure") { error in
            guard case BackgroundFailure.segmentTwo = error else { return XCTFail("wrong retained failure: \(error)") }
        }
        XCTAssertFalse(try r.hasPendingRewrite(segmentID: 2),"one-shot failure must not be rediscovered during recovery")
        XCTAssertNoThrow(try r.rewriter.drain(),"recovery reports the saved failure once")
    }
    @MainActor func testOpenPendingRewriteRefusesAndRemainsPending() async throws {
        let (base,_) = try fixture()
        let r = try TranscriptRepository(database: base.database,root: base.root,isFileOpen: { _ in true },rewriteAfterCommit: false)
        try await r.database.queue.write { try r.forget(segmentID: 1,start: 100040,end: 100080,in: $0) }
        let playback = TranscriptPlayback(); playback.repository = r
        playback.onLocalWork = { if $0 == "drain" { XCTFail("open file must not schedule or wait for rewrite") } }
        playback.onLocalReadHold = { XCTFail("open pending file must refuse before taking a read hold") }
        do { _ = try await playback.prepare(segment: 1,start: 100000,end: 100100); XCTFail("open file must refuse") }
        catch TranscriptRepository.WriteError.forgottenAudioChanged { }
        XCTAssertTrue(try r.hasPendingRewrite(segmentID: 1))
    }
    @MainActor func testSecondPendingStateAfterDrainRefuses() async throws {
        let (r,url) = try fixture()
        // Another reader makes drain leave the range pending; playback gets one
        // drain attempt, then refuses instead of spinning or leasing old bytes.
        r.rewriter.beginRead(url)
        defer { r.rewriter.endRead(url) }
        try await r.database.queue.write { try r.forget(segmentID: 1,start: 100040,end: 100080,in: $0) }
        let playback = TranscriptPlayback(); playback.repository = r
        do { _ = try await playback.prepare(segment: 1,start: 100000,end: 100100); XCTFail("second pending state must refuse") }
        catch TranscriptRepository.WriteError.forgottenAudioChanged { }
        XCTAssertTrue(try r.hasPendingRewrite(segmentID: 1))
    }
    /// P17 fix 3. Catches the start gate asked too early or ignored: it runs after the audio is prepared and its lease
    /// validated, and a false answer plays nothing.
    @MainActor func testAClosedGateAfterValidationPlaysNothing() async throws {
        let (r,_) = try fixture()
        let playback = TranscriptPlayback(); playback.repository = r
        var work: [String] = []
        playback.onLocalWork = { work.append($0) }
        do {
            try await playback.play(segment: 1,start: 100000,end: 100100,gate: { work.append("gate"); return false })
            XCTFail("a closed gate must not start sound")
        } catch is CancellationError { }
        XCTAssertEqual(Array(work.suffix(3)),["validate","forgetSnapshot","gate"],"the gate follows the lease's last validation: \(work)")
    }
    @MainActor func testMidDecodeCancellationReleasesLocalReadBeforeRemainingFrames() async throws {
        for stopPlayback in [false,true] {
            let (r,_) = try fixture()
            let playback = TranscriptPlayback(); playback.repository = r
            let started = expectation(description: "decode reached first frame")
            let resume = DispatchSemaphore(value: 0)
            var decodedFrames = 0
            playback.onDecodeFrame = {
                decodedFrames += 1
                if decodedFrames == 1 {
                    started.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 5),.success)
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let task = Task {
                if stopPlayback { try await playback.play(segment: 1,start: 100000,end: 100200) }
                else { _ = try await playback.prepare(segment: 1,start: 100000,end: 100200) }
            }
            await fulfillment(of: [started],timeout: 5)
            try await r.database.queue.write { try r.forget(segmentID: 1,start: 100040,end: 100080,in: $0) }
            r.rewriter.schedule(segmentID: 1); try r.rewriter.drain()
            XCTAssertTrue(try r.hasPendingRewrite(segmentID: 1),"decode must hold the file")
            if stopPlayback { playback.stop() } else { task.cancel() }
            resume.signal()
            do { _ = try await task.value; XCTFail("cancelled decode returned audio") }
            catch is CancellationError { }
            catch { XCTFail("cancelled decode must throw CancellationError: \(error)") }
            XCTAssertEqual(decodedFrames,1,"cancellation must reach the decode loop before the remaining nine frames")
            try r.rewriter.drain()
            XCTAssertFalse(try r.hasPendingRewrite(segmentID: 1),"cancel must release and reschedule the read hold")
        }
    }

}

extension S3SwapTests {
    /// FXC (H6): an upgrade snapshots the segment and its engine runs; meanwhile Claude's correction is applied
    /// through the feed path. The swap built from the pre-edit snapshot keeps the corrected row (same id, so its
    /// Undo still works) and drops only the new pieces over its span. Nothing else of the upgrade is lost.
    func testCorrectionAppliedWhileAnUpgradeIsPausedSurvivesItsSwap() throws {
        let (r,url) = try fixture(draft: false)
        try r.commit(segment: 1, frameCount: 10, results: [piece(0, 100, "old first"), piece(100, 200, "old second")], consumedThrough: 100200)
        let cid = try r.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(100000,100200,'1970-01-01','closed',0)")
            return db.lastInsertedRowID
        }
        let snapshot = try r.beginReplacement(segment: 1, provenance: provenance)
        // The engine is paused here: the correction arrives exactly as the feed applier runs it.
        var fix = ClaudeFeedPayload(); fix.by = "Claude"; fix.conversation_id = String(cid); fix.idx = 1
        fix.text = "Corrected second"; fix.anchor = ClaudeFeedLineAnchor(start_ms: 100, text: "old second")
        let corrected = try r.database.queue.write { db -> Int64 in
            _ = try ClaudeEdits.apply(ClaudeFeedItem(id: 7, kind: "fix_transcript", payload: fix), key: "claude:fxc:7", db: db, database: r.database)
            return try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM transcript_chunk WHERE text='Corrected second'"))
        }
        // The engine is released with output from the pre-edit audio.
        try r.swapReplacement(snapshot, accepted: [piece(0, 100, "new first"), piece(100, 200, "new second")], rejected: [], frameCount: 10,
                              consumedFileSize: UInt64(Data(contentsOf: url).count), consumedThrough: 100200)
        let rows = try r.database.queue.read { try Row.fetchAll($0, sql: "SELECT id,text,run_id FROM transcript_chunk ORDER BY start_time,id") }
        XCTAssertEqual(rows.map { $0["text"] as String }, ["new first", "Corrected second"], "The correction survives the upgrade")
        XCTAssertEqual(rows[1]["id"] as Int64, corrected)
        XCTAssertEqual(rows.map { $0["run_id"] as Int64 }, [snapshot.buildingRunID, snapshot.buildingRunID])
        XCTAssertEqual(try scalar(r, "SELECT id FROM transcript_run WHERE segment_id=1 AND state='current'"), snapshot.buildingRunID)
    }
}

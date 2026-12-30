import XCTest
import GRDB
@testable import Recap

private final class FakeSTT: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    var duration: UInt64 = 0
    let fail: Bool
    let text: String
    init(fail: Bool = false, text: String = "blue notebook") {
        self.fail = fail; self.text = text
        let stream = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = stream.stream; continuation = stream.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { duration += UInt64(pcm.samples.count / 16) }
    func finish() async throws {
        if fail { continuation.finish(throwing: CancellationError()); throw CancellationError() }
        if !text.isEmpty { continuation.yield(TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: duration, text: text, engine: "fake", isFinal: true)) }
        continuation.finish()
    }
}
private final class EngineFactory {
    var durations: [FakeSTT] = []
    var failAt: Int?
    var text = "blue notebook"
    func make() -> FakeSTT {
        let engine = FakeSTT(fail: durations.count == failAt, text: text)
        durations.append(engine); return engine
    }
}
final class TranscriptionTests: XCTestCase {
    private func setup(frames: Int = 125, start: UInt64 = 1_000_000) throws -> (URL, TranscriptRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try fixture.integer(at: 0)
        let packet = fixture.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root, rotationSeconds: 3600)
        for index in 0..<frames {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: start + UInt64(index * 20), packetID: UInt16(truncatingIfNeeded: index), source: .live, opus: packet))
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: url)
        return (root, repository, url)
    }
    func testChunkingAndWallClockMapping() async throws {
        let (_, repository, _) = try setup()
        let factory = EngineFactory()
        let coordinator = TranscriptionCoordinator(repository: repository, maxChunkSeconds: 1) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(factory.durations.map(\.duration), [1000, 1000, 500])
        let chunks = try repository.chunks(day: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(chunks.map(\.start), [1000, 1001, 1002])
        XCTAssertEqual(chunks.map(\.end), [1001, 1002, 1002.5])
        try await coordinator.catchUp()
        XCTAssertEqual(factory.durations.count, 3)
    }
    func testKilledBatchReplaysOnlyUncommittedFrames() async throws {
        let (root, repository, _) = try setup()
        let first = EngineFactory(); first.failAt = 1
        do {
            try await TranscriptionCoordinator(repository: repository, maxChunkSeconds: 1) { first.make() }.catchUp()
            XCTFail("Expected interruption")
        } catch is CancellationError { }
        // Reopen the database and coordinator, as after process termination.
        let reopened = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        let second = EngineFactory()
        try await TranscriptionCoordinator(repository: reopened, maxChunkSeconds: 1) { second.make() }.catchUp()
        XCTAssertEqual(second.durations.map(\.duration), [1000, 500])
        XCTAssertEqual(try reopened.chunks(day: Date(timeIntervalSince1970: 1000)).count, 3)
    }
    func testSilentBatchesAlsoPersistProgress() async throws {
        let (_, repository, _) = try setup()
        let factory = EngineFactory(); factory.text = ""
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        try await coordinator.catchUp(); try await coordinator.catchUp()
        XCTAssertEqual(factory.durations.count, 1)
        XCTAssertTrue(try repository.chunks(day: Date(timeIntervalSince1970: 1000)).isEmpty)
    }
    func testSearchUsesFTSAndTreatsSyntaxAsText() async throws {
        let (_, repository, _) = try setup()
        try await TranscriptionCoordinator(repository: repository) { FakeSTT() }.catchUp()
        let day = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(try repository.chunks(day: day, query: "notebook").count, 1)
        XCTAssertEqual(try repository.chunks(day: day, query: "BLUE notebook").count, 1)
        XCTAssertTrue(try repository.chunks(day: day, query: "purple").isEmpty)
        XCTAssertNoThrow(try repository.chunks(day: day, query: "\" OR *"))
        XCTAssertTrue(try repository.chunks(day: day.addingTimeInterval(86400), query: "notebook").isEmpty)
    }
    func testGroupingUsesRunningEndAndInclusiveTwoMinuteBoundary() {
        func chunk(_ id: Int64, _ start: Double, _ end: Double) -> TranscriptChunk {
            TranscriptChunk(id: id, segmentID: 1, start: start, end: end, text: "test", audioPath: "")
        }
        let groups = TranscriptConversation.group([chunk(4, 420, 430), chunk(2, 10, 20), chunk(1, 0, 200), chunk(3, 319, 320)])
        XCTAssertEqual(groups.map { $0.chunks.map(\.id) }, [[1,2,3,4]])
        XCTAssertEqual(TranscriptConversation.group([chunk(1, 0, 20), chunk(2, 140, 150)]).count, 2)
    }
    func testLossConcealmentAndTimestampDiscontinuity() async throws {
        let (root, repository, original) = try setup(frames: 1)
        let source = try CaptureFileReader(url: original)
        let packet = try XCTUnwrap(source.next()).opus
        let store = try CaptureStore(directory: root)
        let times: [UInt64] = [2_000_000, 2_000_060, 2_180_000]
        for (index, time) in times.enumerated() {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: time,
                packetID: UInt16(index * 3), streamID: 7, source: .live, opus: packet))
        }
        try store.close()
        var clocks: [UInt64] = []
        for url in store.segmentURLs() {
            let reader = try SegmentAudioReader(url: url)
            while let frame = try reader.next() { clocks.append(frame.wallMilliseconds) }
            try repository.register(url: url)
        }
        XCTAssertEqual(clocks, [2_000_000, 2_000_020, 2_000_040, 2_000_060, 2_180_000])
        let factory = EngineFactory()
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        let chunks = try repository.chunks(day: Date(timeIntervalSince1970: 2000))
        XCTAssertEqual(chunks.map(\.start), [1000, 2000, 2180])
        XCTAssertEqual(chunks.map(\.end), [1000.02, 2000.08, 2180.02])
        XCTAssertEqual(factory.durations.map(\.duration), [20, 80, 20])
    }
    func testNotificationFragmentCountIsNotLostFrameCount() throws {
        let (root, _, original) = try setup(frames: 1)
        let source = try CaptureFileReader(url: original)
        let packet = try XCTUnwrap(source.next()).opus
        let store = try CaptureStore(directory: root)
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 3_000_000, packetID: 0, lastPacketID: 4, streamID: 1, source: .live, opus: packet))
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 3_000_020, packetID: 5, lastPacketID: 9, streamID: 1, source: .live, opus: packet))
        try store.close()
        let reader = try SegmentAudioReader(url: XCTUnwrap(store.segmentURLs().first))
        XCTAssertNotNil(try reader.next()); XCTAssertNotNil(try reader.next()); XCTAssertNil(try reader.next())
    }
    func testDefaultChunkNeverExceedsTenMinutes() async throws {
        let (_, repository, _) = try setup(frames: 30_001)
        let factory = EngineFactory()
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        XCTAssertEqual(factory.durations.map(\.duration), [600_000, 20])
    }
    func testDayQueryHasBoundedIndexedPlanAndMidnightOverlap() throws {
        let (_, repository, _) = try setup(frames: 1)
        let plan = try repository.database.queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + TranscriptRepository.chunksSQL(searching: false), arguments: [85800,172800,86400]).map { (row: Row) -> String in row["detail"] }
        }
        XCTAssertTrue(plan.contains { $0.contains("USING INDEX transcript_chunk_start") }, "\(plan)")
        try repository.commit(segment: XCTUnwrap(repository.segments().first).0, frameCount: 1, results: [TimedTranscript(startUnixMilliseconds: 86_390_000, endUnixMilliseconds: 86_410_000, text: "midnight", engine: "test", isFinal: true)])
        XCTAssertEqual(try repository.chunks(day: Date(timeIntervalSince1970: 86401), query: "midnight").map(\.text), ["midnight"])
    }
    func testSearchPlanBoundsDayBeforeCorrelatedFTSLookup() throws {
        let (_, repository, _) = try setup(frames: 1)
        let plan = try repository.database.queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + TranscriptRepository.chunksSQL(searching: true), arguments: [85800,172800,86400,"notebook"]).map { (row: Row) -> String in row["detail"] }
        }
        XCTAssertTrue(plan.contains { $0.contains("USING INDEX transcript_chunk_start") }, "\(plan)")
        // SQLite may flatten EXISTS instead of labeling a correlated subquery.
        // FTS5's '=' plan token proves the rowid equality constraint is applied.
        XCTAssertTrue(plan.contains { $0.contains("VIRTUAL TABLE INDEX") && $0.contains("=M") }, "\(plan)")
        XCTAssertFalse(plan.contains { $0.contains("LIST SUBQUERY") }, "\(plan)")
    }
    #if DEBUG
    func testDebugImportMatchesS1Fixture() throws {
        let (root, repository, _) = try setup(frames: 1)
        let storage = try RecapStorage(root: root)
        try SampleAudioImporter.importSample(storage: storage, repository: repository, start: 2_000_000)
        XCTAssertEqual(try repository.segments().count, 2)
        let sample = try XCTUnwrap(repository.segments().last)
        let reader = try CaptureFileReader(url: sample.1)
        var count = 0
        while let frame = try reader.next() { XCTAssertEqual(frame.arrivalUnixMilliseconds, 2_000_000 + UInt64(count * 20)); count += 1 }
        XCTAssertGreaterThan(count, 50)
    }
    #endif
}

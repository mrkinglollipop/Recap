import XCTest
import GRDB
@testable import Recap

final class S2RewriterTests: XCTestCase {
    enum Crash: Error { case simulated }
    func fixture() throws -> (TranscriptRepository, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let database = try RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path)
        let repository = try TranscriptRepository(database: database, root: root)
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0), packet = data.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root)
        for i in 0..<5 { try store.append(CapturedFrame(arrivalUnixMilliseconds: 100000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first); try repository.register(url: url)
        try repository.commit(segment: 1, frameCount: 5, results: [])
        try repository.finish(segment: 1, consumedFileSize: UInt64(try Data(contentsOf: url).count))
        return (repository, url)
    }
    func addPending(_ repository: TranscriptRepository, start: Int64 = 100020, end: Int64 = 100060) throws {
        // Direct journal replay fixture: deliberately no after-commit scheduling, to inject a kill point.
        try repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [start,end])
        }
    }
    func states(_ repository: TranscriptRepository) throws -> [String] {
        try repository.database.queue.read { try String.fetchAll($0, sql: "SELECT local_audio FROM forgotten_range ORDER BY id") }
    }
    func ids(_ url: URL) throws -> [UInt16] {
        let reader = try CaptureFileReader(url: url); var result: [UInt16] = []
        while let frame = try reader.next() { result.append(frame.packetID) }
        return result
    }
    func testRewritePreservesHeaderNameClocksAndExactOutsideRecordsAndMapsCursor() throws {
        let (repository,url) = try fixture(), before = try Data(contentsOf: url)
        try addPending(repository)
        let copy = url.appendingPathExtension("copy")
        _ = try CaptureFileRewriter.removeFrames(from: url, to: copy, ranges: [ForgottenRange(start: 100020,end: 100060)])
        try repository.rewriter.removeForgottenFrames(segmentID: 1)
        let after = try Data(contentsOf: url)
        XCTAssertEqual(after.prefix(19), before.prefix(19))
        XCTAssertEqual(after, try Data(contentsOf: copy))
        let recordSize = (before.count - 19) / 5
        let rewritten = try frames(url)
        XCTAssertEqual(rewritten.count, 5)
        XCTAssertEqual(rewritten[1].opus, CaptureSilence.packet)
        XCTAssertEqual(rewritten[2].opus, CaptureSilence.packet)
        XCTAssertEqual(after.subdata(in: 19..<(19+recordSize)), before.subdata(in: 19..<(19+recordSize)))
        XCTAssertEqual(after.suffix(recordSize * 2), before.suffix(recordSize * 2))
        XCTAssertEqual(try ids(url), [0,1,2,3,4])
        let reader = try CaptureFileReader(url: url); var times: [UInt64] = []
        while let frame = try reader.next() { times.append(frame.arrivalUnixMilliseconds) }
        XCTAssertEqual(times, [100000,100020,100040,100060,100080])
        try repository.database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT frame_count FROM transcription_progress"), 5)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT consumed_file_size FROM transcription_progress"), after.count)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment"), String(url.deletingPathExtension().lastPathComponent.suffix(36)).lowercased())
        }
        let audio = try SegmentAudioReader(url: url); var count = 0
        while try audio.next() != nil { count += 1 }
        XCTAssertEqual(count, 5) // R63 keeps every physical frame and its wall-time slot
        XCTAssertEqual(try states(repository), ["removed"])
    }
    func testCrashBeforeCursorDiscardsTempAndRecomputes() throws {
        let (repository,url) = try fixture(), before = try Data(contentsOf: url)
        try addPending(repository)
        let crashing = CaptureFileRewriter(database: repository.database, root: repository.root, checkpoint: { stage in if stage == .filtered { throw Crash.simulated } })
        XCTAssertThrowsError(try crashing.removeForgottenFrames(segmentID: 1))
        XCTAssertEqual(try states(repository), ["pending"])
        XCTAssertEqual(try Data(contentsOf: url), before)
        let next = CaptureFileRewriter(database: try RecapDatabase(path: repository.root.appendingPathComponent("recap.sqlite").path), root: repository.root)
        try next.recover()
        XCTAssertEqual(try ids(url), [0,1,2,3,4]); XCTAssertEqual(try states(repository), ["removed"])
        try assertRecovered(repository, url, original: splitRecords(before))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("rewrite").path))
    }
    func testCrashAfterCursorFinishesRenameAndAfterRenameFinishesMarker() throws {
        for killPoint in [CaptureFileRewriter.Stage.cursorCommitted, .renamed] {
            let (repository,url) = try fixture(), before = try rawRecords(url)
            try addPending(repository)
            let crashing = CaptureFileRewriter(database: repository.database, root: repository.root, checkpoint: { stage in if stage == killPoint { throw Crash.simulated } })
            XCTAssertThrowsError(try crashing.removeForgottenFrames(segmentID: 1))
            XCTAssertEqual(try states(repository), ["swapping"])
            let reopened = try RecapDatabase(path: repository.root.appendingPathComponent("recap.sqlite").path)
            try CaptureFileRewriter(database: reopened, root: repository.root).recover()
            XCTAssertEqual(try ids(url), [0,1,2,3,4]); XCTAssertEqual(try states(repository), ["removed"])
            XCTAssertEqual(try repository.database.queue.read { try Int.fetchOne($0, sql: "SELECT frame_count FROM transcription_progress") }, 5)
            try assertRecovered(repository, url, original: before)
        }
    }
    func testR27SecondForgetStaysPendingUntilSecondRewrite() throws {
        let (repository,url) = try fixture()
        try addPending(repository)
        var injected = false
        let rewriter = CaptureFileRewriter(database: repository.database, root: repository.root, checkpoint: { stage in
            if stage == .filtered, !injected { injected = true; try self.addPending(repository, start: 100060, end: 100080) }
        })
        try rewriter.removeForgottenFrames(segmentID: 1)
        XCTAssertEqual(try states(repository), ["removed","pending"])
        XCTAssertEqual(try ids(url), [0,1,2,3,4])
        try rewriter.removeForgottenFrames(segmentID: 1)
        XCTAssertEqual(try states(repository), ["removed","removed"])
        XCTAssertEqual(try ids(url), [0,1,2,3,4])
        XCTAssertEqual(try frames(url)[3].opus, CaptureSilence.packet)
    }
    func testLeaseWaitHookRunsBeforeReadingAndMissingPendingBecomesNone() throws {
        let (repository,url) = try fixture()
        try addPending(repository)
        var waited = false
        let rewriter = CaptureFileRewriter(database: repository.database, root: repository.root, waitForLeases: { id in XCTAssertEqual(id,1); waited = true })
        try rewriter.removeForgottenFrames(segmentID: 1)
        XCTAssertTrue(waited)
        try addPending(repository, start: 100060, end: 100080)
        try FileManager.default.removeItem(at: url)
        try rewriter.removeForgottenFrames(segmentID: 1)
        XCTAssertEqual(try states(repository), ["removed","none"])
    }
}

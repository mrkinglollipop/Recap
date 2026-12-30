import XCTest
import GRDB
@testable import Recap

extension S2RewriterTests {
    func testDamagedClosedTailsRewriteAndMapConsumedBytes() throws {
        for tail in [Data([1,2,3]), Data(repeating: 0, count: 25)] {
            let (repository,url) = try fixture(), original = try rawRecords(url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd(); try handle.write(contentsOf: tail); try handle.close()
            try repository.database.queue.write { db in
                try db.execute(sql: "UPDATE transcription_progress SET consumed_file_size=?", arguments: [try Data(contentsOf: url).count])
            }
            try addPending(repository)
            try repository.rewriter.recover()
            XCTAssertEqual(try ids(url), [0,1,2,3,4])
            XCTAssertEqual(try states(repository), ["removed"])
            let progress = try repository.progress(segment: 1)
            XCTAssertEqual(progress.frames, 5)
            XCTAssertEqual(progress.bytes, UInt64(try Data(contentsOf: url).count))
            try assertRecovered(repository, url, original: original)
        }
    }
    func testBurstWallSpanIsSilencedEvenWhenArrivalIsEarlier() throws {
        let (repository,url) = try fixture()
        let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
        let store = try CaptureStore(directory: repository.root.appendingPathComponent("burst"))
        for i in 0..<50 { try store.append(CapturedFrame(arrivalUnixMilliseconds: 200000, packetID: UInt16(i), source: .live, opus: packet)) }
        try store.close()
        let source = try XCTUnwrap(store.segmentURLs().first), copy = source.appendingPathExtension("filtered")
        let reader = try SegmentAudioReader(url: source)
        var walls: [UInt64] = []
        while let frame = try reader.next() { walls.append(frame.wallMilliseconds) }
        XCTAssertEqual(walls, (0..<50).map { 200000 + UInt64($0 * 20) })
        try CaptureFileRewriter.removeFrames(from: source, to: copy, ranges: [.init(start: 200500,end: 201000)])
        XCTAssertEqual(try ids(copy), (0..<50).map(UInt16.init))
        XCTAssertTrue(try frames(copy).suffix(25).allSatisfy { $0.opus == CaptureSilence.packet })
    }
    func testOpenAndReadRegistryResolveSymlinkAliases() throws {
        let (repository,url) = try fixture()
        let alias = repository.root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository.root)
        let aliased = alias.appendingPathComponent(url.lastPathComponent)
        try addPending(repository)
        repository.rewriter.beginRead(aliased)
        try repository.rewriter.removeForgottenFrames(segmentID: 1)
        repository.rewriter.endRead(aliased)
        XCTAssertEqual(try states(repository), ["pending"])
        XCTAssertEqual(try ids(url), [0,1,2,3,4])
        let store = try CaptureStore(directory: alias.appendingPathComponent("open"))
        let packet = try XCTUnwrap(CaptureFileReader(url: url).next()).opus
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 200000,packetID: 0,source: .live,opus: packet))
        XCTAssertTrue(CaptureStore.isOpen(try XCTUnwrap(store.openFileURL).resolvingSymlinksInPath()))
        try store.close()
    }
}

extension S2RewriterTests {
    func testRepositoryLeaseHookRunsOutsideProcessGate() throws {
        let (base,url) = try fixture()
        try addPending(base)
        let repository = try TranscriptRepository(database: base.database, root: base.root, waitForLeases: { _ in
            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                base.rewriter.beginRead(url); base.rewriter.endRead(url)
                completed.signal()
            }
            XCTAssertEqual(completed.wait(timeout: .now() + 1),.success,"lease wait held the process gate")
        })
        try repository.rewriter.removeForgottenFrames(segmentID: 1)
        XCTAssertEqual(try states(repository),["removed"])
    }
}

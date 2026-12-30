import XCTest
import GRDB
@testable import Recap

extension S2RewriterTests {
    func frames(_ url: URL) throws -> [CapturedFrame] {
        let reader = try CaptureFileReader(url: url)
        var frames: [CapturedFrame] = []
        while let frame = try reader.next() { frames.append(frame) }
        return frames
    }
    func rawRecords(_ url: URL) throws -> [Data] {
        let bytes = try Data(contentsOf: url)
        var offset = 19, records: [Data] = []
        while offset < bytes.count {
            let length: UInt32 = try bytes.integer(at: offset + 21)
            let end = offset + 25 + Int(length)
            records.append(bytes.subdata(in: offset..<end)); offset = end
        }
        return records
    }
    func audio(_ url: URL) throws -> [DecodedAudioFrame] {
        let reader = try SegmentAudioReader(url: url)
        var frames: [DecodedAudioFrame] = []
        while let frame = try reader.next() { frames.append(frame) }
        return frames
    }
    func testMiddleBurstSilencePreservesClocksRecordsAndIdempotenceAcrossTwoForgets() throws {
        let (repository, fixtureURL) = try fixture()
        let packet = try XCTUnwrap(frames(fixtureURL).first).opus
        let store = try CaptureStore(directory: repository.root.appendingPathComponent("middle"))
        for i in 0..<50 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: 200000, packetID: UInt16(i * 2),
                lastPacketID: UInt16(i * 2 + 1), streamID: 47, source: .live, opus: packet))
        }
        try store.close()
        let original = try XCTUnwrap(store.segmentURLs().first)
        let first = original.appendingPathExtension("first"), second = original.appendingPathExtension("second")
        let repeated = original.appendingPathExtension("repeated")
        let range = ForgottenRange(start: 200200, end: 200400)
        let later = ForgottenRange(start: 200900, end: 201000)
        let before = try frames(original), beforeAudio = try audio(original)
        XCTAssertTrue(beforeAudio[10..<20].contains { $0.samples.contains { $0 != 0 } }, "fixture must contain signal in forgotten range")
        let firstMapping = try CaptureFileRewriter.removeFrames(from: original, to: first, ranges: [range])
        XCTAssertEqual(firstMapping.frameCount(before: 35), 35)
        XCTAssertEqual(firstMapping.fileSize(before: 19), 19)
        try CaptureFileRewriter.removeFrames(from: first, to: second, ranges: [range, later])
        try CaptureFileRewriter.removeFrames(from: second, to: repeated, ranges: [range, later])
        let after = try frames(second), afterAudio = try audio(second)
        let beforeRaw = try rawRecords(original), afterRaw = try rawRecords(second)
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(afterAudio.map(\.wallMilliseconds), beforeAudio.map(\.wallMilliseconds))
        for (index, pair) in zip(before, after).enumerated() {
            XCTAssertEqual(pair.0.arrivalUnixMilliseconds, pair.1.arrivalUnixMilliseconds)
            XCTAssertEqual(pair.0.packetID, pair.1.packetID)
            XCTAssertEqual(pair.0.lastPacketID, pair.1.lastPacketID)
            XCTAssertEqual(pair.0.streamID, pair.1.streamID)
            XCTAssertEqual(pair.0.source, pair.1.source)
            if (10..<20).contains(index) || (45..<50).contains(index) {
                XCTAssertEqual(pair.1.opus, Data([0xf8,0xff,0xfe]))
                XCTAssertTrue(afterAudio[index].samples.allSatisfy { $0 == 0 }, "forgotten PCM at \(index)")
                XCTAssertTrue(try OpusDecoder().decode(pair.1.opus).allSatisfy { $0 == 0 })
            } else {
                XCTAssertEqual(pair.1, pair.0, "outside union at \(index)")
                XCTAssertEqual(beforeRaw[index], afterRaw[index], "raw outside union at \(index)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: second), try Data(contentsOf: repeated))
        XCTAssertEqual(try Data(contentsOf: second).prefix(19), try Data(contentsOf: original).prefix(19))
        // The cursor ends after the same physical frame even when its encoded size changes.
        let oldCursor = UInt64(19 + 35 * (25 + packet.count))
        let firstFrames = try frames(first)
        XCTAssertEqual(firstMapping.fileSize(before: oldCursor), UInt64(19 + firstFrames.prefix(35).reduce(0) { $0 + 25 + $1.opus.count }))
    }
    func testCreationItselfPublishesCanonicalOpenPathAfterFileExists() throws {
        let (repository, _) = try fixture()
        let alias = repository.root.appendingPathComponent("directory-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository.root)
        let path = alias.appendingPathComponent("direct-created.opuslog")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertFalse(CaptureStore.isOpen(path))
        try CaptureStore.createTrackedFile(path)
        defer { CaptureStore.markClosed(path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        XCTAssertTrue(CaptureStore.isOpen(path))
        XCTAssertTrue(CaptureStore.isOpen(repository.root.appendingPathComponent(path.lastPathComponent)))
        XCTAssertTrue(CaptureStore.openFileURLs.contains(path.resolvingSymlinksInPath().standardizedFileURL))
        CaptureStore.markClosed(repository.root.appendingPathComponent(path.lastPathComponent))
        XCTAssertFalse(CaptureStore.isOpen(path))
    }
    func testRecoveryMismatchRestoresCursorThenRewritesWithinSameCall() throws {
        let (repository,url) = try fixture()
        let old = try repository.progress(segment: 1)
        try addPending(repository)
        let crash = CaptureFileRewriter(database: repository.database, root: repository.root,
            checkpoint: { if $0 == .cursorCommitted { throw Crash.simulated } })
        XCTAssertThrowsError(try crash.removeForgottenFrames(segmentID: 1))
        try FileManager.default.removeItem(at: url.appendingPathExtension("rewrite"))
        var restarted = false
        let recovered = CaptureFileRewriter(database: repository.database, root: repository.root, checkpoint: { stage in
            if stage == .filtered {
                restarted = true
                XCTAssertEqual(try repository.progress(segment: 1).frames, old.frames)
                XCTAssertEqual(try repository.progress(segment: 1).bytes, old.bytes)
            }
        })
        try recovered.recover()
        XCTAssertTrue(restarted)
        XCTAssertEqual(try states(repository), ["removed"])
        XCTAssertEqual(try frames(url).count, 5)
        XCTAssertEqual(try frames(url)[1].opus, Data([0xf8,0xff,0xfe]))
    }
}

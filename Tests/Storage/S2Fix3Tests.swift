import XCTest
import GRDB
@testable import Recap

extension S2RewriterTests {
    func splitRecords(_ bytes: Data) -> [Data] {
        var offset = 19, result: [Data] = []
        while offset + 25 <= bytes.count {
            guard let length: UInt32 = try? bytes.integer(at: offset + 21), offset + 25 + Int(length) <= bytes.count else { break }
            let end = offset + 25 + Int(length)
            result.append(bytes.subdata(in: offset..<end)); offset = end
        }
        return result
    }
    func assertRecovered(_ repository: TranscriptRepository, _ url: URL, original: [Data],
                         file: StaticString = #filePath, line: UInt = #line, fullCursor: Bool = true) throws {
        let records = try rawRecords(url), recovered = try frames(url)
        XCTAssertEqual(recovered.count, 5, file: file, line: line)
        for index in [1,2] { XCTAssertEqual(recovered[index].opus, CaptureSilence.packet, "forgotten payload \(index)", file: file, line: line) }
        for index in [0,3,4] { XCTAssertEqual(records[index], original[index], "outside record \(index)", file: file, line: line) }
        if fullCursor { XCTAssertEqual(try repository.progress(segment: 1).bytes, UInt64(try Data(contentsOf: url).count), "byte cursor", file: file, line: line) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("rewrite").path), "rewrite leftover", file: file, line: line)
    }
    func testLeadingEdgePartialFrameIsSilencedAndRangeWidenedInOwnerTransaction() throws {
        let (repository,url) = try fixture()
        let original = try rawRecords(url)
        try repository.commit(segment: 1, frameCount: 5, results: [.init(startUnixMilliseconds: 100000,endUnixMilliseconds: 100005,text: "edge",engine: "fixture",isFinal: true)])
        try repository.database.queue.writeWithoutTransaction { db in
            try db.inTransaction {
                try repository.forget(segmentID: 1,start: 100010,end: 100015,in: db)
                XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT start_time FROM forgotten_range"),100000)
                XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT end_time FROM forgotten_range"),100020)
                XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM transcript_chunk"),0)
                return .commit
            }
        }
        try repository.rewriter.drain()
        XCTAssertEqual(try frames(url)[0].opus,CaptureSilence.packet)
        XCTAssertEqual(Array(try rawRecords(url).dropFirst()),Array(original.dropFirst()))
    }
    func testEqualArrivalBurstWidensStoredRangeDeletesChunksAndReplaysIdempotently() throws {
        let (repository,url) = try fixture()
        let packet = try frames(url)[0].opus
        let store = try CaptureStore(directory: repository.root.appendingPathComponent("burst-r63a"))
        for i in 0..<50 { try store.append(.init(arrivalUnixMilliseconds: 200000,packetID: UInt16(i),source: .live,opus: packet)) }
        let speech = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech",withExtension: "frames")))
        let length: UInt16 = try speech.integer(at: 0), livePacket = speech.subdata(in: 2..<(2 + Int(length)))
        XCTAssertNotEqual(livePacket,CaptureSilence.packet,"replay sentinel must contain live audio")
        try store.append(.init(arrivalUnixMilliseconds: 200990,packetID: 50,source: .live,opus: livePacket))
        for i in 51..<54 { try store.append(.init(arrivalUnixMilliseconds: 201500 + UInt64((i - 51) * 20),packetID: UInt16(i),source: .live,opus: livePacket)) }
        try store.close()
        let burst = try XCTUnwrap(store.segmentURLs().first)
        let original = try rawRecords(burst)
        try repository.register(url: burst)
        try repository.commit(segment: 2,frameCount: 0,results: [.init(startUnixMilliseconds: 200900,endUnixMilliseconds: 201000,text: "burst tail",engine: "fixture",isFinal: true)])
        // Direct pending journal replay must widen and remove chunks in its cursor transaction.
        try repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(2,200000,200020)") }
        try repository.rewriter.recover()
        try repository.database.queue.read { db in
            XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT end_time FROM forgotten_range"),201000)
            XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM transcript_chunk WHERE segment_id=2"),0)
        }
        XCTAssertTrue(try frames(burst).prefix(50).allSatisfy { $0.opus == CaptureSilence.packet })
        XCTAssertEqual(try frames(burst)[50].arrivalUnixMilliseconds,200990)
        XCTAssertEqual(try frames(burst)[50].opus,livePacket,"wall 201000 is outside the exclusive hull end")
        XCTAssertEqual(Array(try rawRecords(burst).suffix(4)),Array(original.suffix(4)))
        let once = try Data(contentsOf: burst)
        // A new pending row forces a real replay even though the first row was removed.
        try repository.database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(2,200000,200020)") }
        var replayed = false
        try CaptureFileRewriter(database: repository.database, root: repository.root, checkpoint: { if $0 == .filtered { replayed = true } }).recover()
        XCTAssertTrue(replayed)
        XCTAssertEqual(try states(repository),["removed","removed"])
        XCTAssertEqual(try Data(contentsOf: burst),once)
        XCTAssertEqual(Array(try rawRecords(burst).suffix(4)),Array(original.suffix(4)),"live records outside chosen bounds and hull survive replay")
        try repository.database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db,sql: "SELECT start_time FROM forgotten_range ORDER BY id"),[200000,200000])
            XCTAssertEqual(try Int64.fetchAll(db,sql: "SELECT end_time FROM forgotten_range ORDER BY id"),[201000,201000])
        }
    }
    func testMissingTemporaryRestoresDifferentSizeCursorAndRefilters() throws {
        let (repository,url) = try fixture()
        // Non-silent packets differ in size from silence, so restoring the cursor is observable.
        let records = try frames(url)
        let replacement = try CaptureStore(directory: repository.root.appendingPathComponent("collision"))
        for frame in records { try replacement.append(.init(arrivalUnixMilliseconds: frame.arrivalUnixMilliseconds,packetID: frame.packetID,source: frame.source,opus: Data([0xf8,0x01,0x02,0x03,0x04,0x05]))) }
        try replacement.close()
        try Data(contentsOf: XCTUnwrap(replacement.segmentURLs().first)).write(to: url)
        try repository.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET consumed_file_size=?",arguments: [try Data(contentsOf: url).count]) }
        let original = try rawRecords(url), old = try repository.progress(segment: 1)
        try addPending(repository)
        let crash = CaptureFileRewriter(database: repository.database,root: repository.root,checkpoint: { if $0 == .cursorCommitted { throw Crash.simulated } })
        XCTAssertThrowsError(try crash.removeForgottenFrames(segmentID: 1))
        try FileManager.default.removeItem(at: url.appendingPathExtension("rewrite"))
        var refiltered = false
        let recovery = CaptureFileRewriter(database: repository.database,root: repository.root,checkpoint: { stage in
            if stage == .filtered {
                refiltered = true
                XCTAssertEqual(try repository.progress(segment: 1).bytes,old.bytes)
            }
        })
        try recovery.recover()
        XCTAssertTrue(refiltered)
        try assertRecovered(repository,url,original: original)
        XCTAssertEqual(try states(repository),["removed"])
    }
    func testWideningClosureIncludesBurstArrivalAndIsStableOnRefilter() throws {
        let (repository,url) = try fixture()
        let packet = try frames(url)[0].opus
        let store = try CaptureStore(directory: repository.root.appendingPathComponent("closure"))
        for i in 0..<100 { try store.append(.init(arrivalUnixMilliseconds: i == 0 ? 300000 : 300000 + UInt64(i * 20 - 10),packetID: UInt16(i),source: .live,opus: packet)) }
        try store.close()
        let source = try XCTUnwrap(store.segmentURLs().first)
        let original = try rawRecords(source)
        try repository.register(url: source)
        try repository.database.queue.write { try repository.forget(segmentID: 2,start: 300001,end: 300002,in: $0) }
        try repository.rewriter.drain()
        let stored = try repository.forgetSnapshot(segmentID: 2).ranges
        XCTAssertLessThanOrEqual(try XCTUnwrap(stored.first).end,300040)
        XCTAssertEqual(try frames(source)[0].opus,CaptureSilence.packet)
        XCTAssertEqual(Array(try rawRecords(source).dropFirst(2)),Array(original.dropFirst(2)),"frames 2...99 must survive the first filter")
        let second = source.appendingPathExtension("second")
        try CaptureFileRewriter.removeFrames(from: source,to: second,ranges: stored)
        XCTAssertEqual(try Data(contentsOf: source),try Data(contentsOf: second))
        XCTAssertEqual(Array(try rawRecords(second).dropFirst(2)),Array(original.dropFirst(2)),"refilter must preserve actual payloads")
    }

    func testMissingTemporaryAfterRenameRefiltersWithoutAdvancingPartialByteCursor() throws {
        let (repository,url) = try fixture()
        let original = try rawRecords(url)
        let oldBytes = 19 + original[0].count + original[1].count
        try repository.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET frame_count=2,consumed_file_size=?",arguments: [oldBytes]) }
        try addPending(repository)
        let crash = CaptureFileRewriter(database: repository.database,root: repository.root,checkpoint: { if $0 == .renamed { throw Crash.simulated } })
        XCTAssertThrowsError(try crash.removeForgottenFrames(segmentID: 1))
        var refiltered = false
        try CaptureFileRewriter(database: repository.database,root: repository.root,checkpoint: { if $0 == .filtered { refiltered = true } }).recover()
        XCTAssertTrue(refiltered)
        let rewritten = try rawRecords(url)
        XCTAssertEqual(try repository.progress(segment: 1).frames,2)
        XCTAssertEqual(try repository.progress(segment: 1).bytes,UInt64(19 + rewritten[0].count + rewritten[1].count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("rewrite").path))
        try assertRecovered(repository,url,original: original,fullCursor: false)
        XCTAssertEqual(try states(repository),["removed"])
    }

    func testRewriteWideningAndChunkDeletionSignalRevisionAtomically() throws {
        for widen in [false,true] {
            let (repository,url) = try fixture()
            try repository.commit(segment: 1,frameCount: 5,results: [.init(startUnixMilliseconds: 100021,endUnixMilliseconds: 100024,text: "late chunk",engine: "fixture",isFinal: true)])
            try addPending(repository,start: widen ? 100025 : 100020,end: widen ? 100030 : 100040)
            let before = try repository.forgetSnapshot(segmentID: 1).revision
            let original = try Data(contentsOf: url)
            try repository.database.queue.write { db in
                try db.execute(sql: "DELETE FROM transcript_change")
                try db.execute(sql: "CREATE TRIGGER fail_forget_signal BEFORE INSERT ON transcript_change BEGIN SELECT RAISE(ABORT,'forget signal fixture'); END")
            }
            XCTAssertThrowsError(try repository.rewriter.removeForgottenFrames(segmentID: 1),"outbox failure must abort rewrite metadata")
            XCTAssertEqual(try repository.forgetSnapshot(segmentID: 1).revision,before,"revision rollback")
            try repository.database.queue.read { db in
                XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM transcript_chunk"),1,"chunk rollback")
                XCTAssertEqual(try Int64.fetchOne(db,sql: "SELECT start_time FROM forgotten_range"),widen ? 100025 : 100020,"hull rollback")
                XCTAssertEqual(try String.fetchOne(db,sql: "SELECT local_audio FROM forgotten_range"),"pending")
            }
            XCTAssertEqual(try Data(contentsOf: url),original,"no rename on failed metadata transaction")
            try repository.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_forget_signal") }
            try repository.rewriter.recover()
            XCTAssertGreaterThan(try repository.forgetSnapshot(segmentID: 1).revision,before)
            try repository.database.queue.read { db in
                XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM transcript_chunk"),0)
                XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT count(*) FROM transcript_change WHERE kind='replaced' AND start_time=100020 AND end_time=100040"),1)
                XCTAssertNil(try Int64.fetchOne(db,sql: "SELECT rewrite_expected_size FROM forgotten_range"),"dead journal field must stay unused")
            }
            let firstRevision = try repository.forgetSnapshot(segmentID: 1).revision
            let firstSignals = try repository.database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM transcript_change") }
            // A lost temporary file forces a real refilter of an already-completed rewrite.
            try repository.database.queue.write { db in
                try db.execute(sql: "UPDATE forgotten_range SET local_audio='swapping',rewrite_old_frames=5,rewrite_old_bytes=?",arguments: [try Data(contentsOf: url).count])
            }
            var refiltered = false
            try CaptureFileRewriter(database: repository.database,root: repository.root,checkpoint: { if $0 == .filtered { refiltered = true } }).recover()
            XCTAssertTrue(refiltered)
            XCTAssertEqual(try repository.forgetSnapshot(segmentID: 1).revision,firstRevision,"recovery must not invent a forget mutation")
            XCTAssertEqual(try repository.database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM transcript_change") },firstSignals,"recovery must not duplicate the outbox signal")
        }
    }
}


extension S2RewriterTests {
    func testDatabaseReadersRejectNullChosenBoundsInsteadOfUsingHull() throws {
        for column in ["chosen_start","chosen_end"] {
            let (repository,url) = try fixture()
            try addPending(repository)
            try repository.database.queue.write { try $0.execute(sql: "UPDATE forgotten_range SET \(column)=NULL") }
            let before = try Data(contentsOf: url)
            XCTAssertThrowsError(try repository.forgetSnapshot(segmentID: 1),column)
            XCTAssertThrowsError(try repository.rewriter.removeForgottenFrames(segmentID: 1),column)
            XCTAssertEqual(try Data(contentsOf: url),before,"malformed bounds must not rewrite audio")
            XCTAssertEqual(try states(repository),["pending"])
        }
    }
    func testForgetRevisionCombinesInsertedIDsAndMutationsForAllGuards() throws {
        let (repository,_) = try fixture()
        try addPending(repository)
        let inserted = try repository.forgetSnapshot(segmentID: 1).revision
        try repository.database.queue.write { try TranscriptRepository.signalForget(in: $0,segmentID: 1,start: 100020,end: 100060) }
        let changed = try repository.forgetSnapshot(segmentID: 1).revision
        XCTAssertEqual(changed,inserted + 1)
        XCTAssertThrowsError(try repository.commit(segment: 1,frameCount: 5,results: [],expectedForgetID: inserted))
        XCTAssertThrowsError(try repository.finish(segment: 1,consumedFileSize: 19,expectedForgetID: inserted))
        try repository.commit(segment: 1,frameCount: 5,results: [],expectedForgetID: changed)
    }
}

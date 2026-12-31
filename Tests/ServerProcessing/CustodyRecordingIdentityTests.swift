import GRDB
import XCTest
@testable import Recap

final class CustodyRecordingIdentityTests: XCTestCase {
    private let name = "1700000000000-custody-11111111-2222-4333-8444-555555555555-123456789-17-21.opuslog"
    private let uid = "22d8d03a-6a49-89d2-bf68-a579820729fd"
    private let legacy = "33-8444-555555555555-123456789-17-21"
    private let start: Int64 = 1_700_000_000_000
    private var relative: String { "audio/ring/" + name }

    private func testRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func receipt(in directory: URL) throws -> URL {
        let capture = try CaptureStore(directory: directory)
        for index in 0..<4 {
            try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start) + UInt64(index * 20),
                                             packetID: UInt16(index), source: .ring, opus: Data([0xF8, 0x00, 0x00])))
        }
        try capture.close()
        let file = try XCTUnwrap(capture.segmentURLs().first)
        let target = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: file, to: target)
        return target
    }

    func testRegisteredReceiptPreparesUploadUnderTheSameUUIDOnAnotherDatabase() throws {
        let root = try testRoot()
        let file = try receipt(in: root.appendingPathComponent("audio/ring"))
        let bytes = try Data(contentsOf: file)
        for _ in 0..<2 {
            let db = try RecapDatabase(path: ":memory:")
            defer { try? db.queue.close() }
            let repository = try TranscriptRepository(database: db, root: root, rewriteAfterCommit: false)
            try repository.register(url: file)
            try repository.register(url: file)
            let id = try db.queue.read { db in
                try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment WHERE uid=?", arguments: [uid]))
            }
            let uploader = ServerSegmentUploader(repository: repository)
            guard case .ready(let prepared) = try uploader.prepare(segmentID: id, process: true, uploadID: UUID().uuidString.lowercased())
            else { return XCTFail("A custody receipt must prepare for upload") }
            XCTAssertEqual(prepared.uid, uid)
            XCTAssertEqual(prepared.bytes, bytes)
            XCTAssertEqual(try db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM segment") }, 1)
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testDifferentDevicesWithTheSameOldSuffixDoNotShareAnIdentity() throws {
        let other = relative.replacingOccurrences(of: "11111111-", with: "11111112-")
        let first = try XCTUnwrap(CustodyRecordingIdentity(path: relative))
        let second = try XCTUnwrap(CustodyRecordingIdentity(path: other))
        XCTAssertEqual(first.legacyUID, second.legacyUID)
        XCTAssertNotEqual(first.uid, second.uid)
        let later = relative.replacingOccurrences(of: "1700000000000-", with: "1700000000010-")
        XCTAssertEqual(CustodyRecordingIdentity(path: later)?.uid, first.uid)
        XCTAssertNil(CustodyRecordingIdentity(path: relative.replacingOccurrences(of: "-17-21.", with: "-21-21.")))
    }

    func testRepairPreservesIDsArchiveKeysAndTombstonesAcrossReopen() throws {
        let root = try testRoot(), dbPath = root.appendingPathComponent("recap.sqlite").path
        let file = try receipt(in: root.appendingPathComponent("audio/ring"))
        let bytes = try Data(contentsOf: file)
        let ordinary = "11111111-2222-4333-8444-555555555555", key = "audio/2023/11/14/test-" + legacy + ".rca"
        do {
            let db = try RecapDatabase(path: dbPath, stopAfter: "pendant-rest-tail")
            try db.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO segment(id,start_time,audio_path) VALUES (42,1700000000,?);
                    INSERT INTO segment(id,start_time,uid,audio_path) VALUES (43,1700000001,?,?);
                    INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES (42,1700000000,1700000001,'fixture','test');
                    INSERT INTO archive_object(kind,segment_id,object_key,key_id,created_at,store) VALUES ('audio',42,?,1,0,'r2');
                    INSERT INTO server_processing(segment_id,state,upload_id,upload_failures,updated_at,last_error)
                      VALUES (42,'uploading','failed-upload',20,123456,'segment_uid');
                    INSERT INTO server_processing(segment_id,state,job_id,updated_at) VALUES (43,'running','existing-job',0);
                    INSERT INTO hosted_audio_copy(origin,account,segment_uid) VALUES ('https://example.org','hosted-fixture',?);
                    INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio)
                      VALUES (42,1700000000020,1700000000040,'removed');
                    UPDATE server_forget_outbox SET sent_state='done';
                    """, arguments: [relative, ordinary, "audio/live/1700000001000-" + ordinary + ".opuslog", key, legacy])
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=42"), legacy)
            }
            try db.queue.close()
        }
        for _ in 0..<2 {
            let db = try RecapDatabase(path: dbPath)
            defer { try? db.queue.close() }
            try db.queue.read { db in
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=42"), uid)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=43"), ordinary)
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT segment_id FROM transcript_chunk"), 42)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT object_key FROM archive_object"), key)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM server_processing WHERE segment_id=42"), "waiting")
                XCTAssertNil(try String.fetchOne(db, sql: "SELECT upload_id FROM server_processing WHERE segment_id=42"))
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT job_id FROM server_processing WHERE segment_id=43"), "existing-job")
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT segment_uid FROM hosted_audio_forget"), uid)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT segment_uid FROM hosted_audio_copy"), uid)
                XCTAssertEqual(try CustodyRecordingIdentity.segmentID(db, uid: legacy), 42)
                XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            }
            let outbox = try ServerForgetOutbox(database: db).unconfirmed()
            XCTAssertEqual(outbox.map(\.segmentUid), [uid])
            XCTAssertEqual(outbox.map(\.startMs), [start + 20])
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testCarryOverReattachesALegacyRowAndProtectsUnreplayedForget() throws {
        let root = try testRoot()
        let quarantine = root.appendingPathComponent("aside")
        let file = try receipt(in: quarantine.appendingPathComponent("ring"))
        let restored = try RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path)
        defer { try? restored.queue.close() }
        try restored.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,uid,start_time) VALUES(19,?,1700000000);
                INSERT INTO owner_action(uid,kind,at,payload) VALUES('fixture-forget','forget',0,?);
                """, arguments: [legacy, #"{"ranges":[{"segment_uid":"\#(legacy)","start_time":1700000000020,"end_time":1700000000040}]}"#])
        }
        for _ in 0..<2 {
            ArchiveRestoreCutover.carryOver(from: quarantine, into: root.appendingPathComponent("audio"), restored: restored,
                                           previous: root.appendingPathComponent("missing.sqlite"))
        }
        let target = root.appendingPathComponent(relative)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let reader = try CaptureFileReader(url: target)
        var silent: [Bool] = []
        while let frame = try reader.next() { silent.append(frame.opus == CaptureSilence.packet) }
        XCTAssertEqual(silent, [false, true, false, false])
        try restored.queue.read { db in
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM segment"), [19])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=19"), uid)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=19"), relative)
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT segment_id FROM forgotten_range"), [19])
        }
    }

    func testNewerForgetRekeysAPathlessSnapshotRowBeforeReplay() throws {
        let root = try testRoot(), restored = try RecapDatabase(path: ":memory:")
        defer { try? restored.queue.close() }
        try restored.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,uid,start_time) VALUES(19,?,1700000000);
                INSERT INTO owner_action(uid,kind,at,payload) VALUES('fixture-forget','forget',0,?);
                """, arguments: [legacy, """
                {"ranges":[{"segment_uid":"\(uid)","custody_legacy_uid":"\(legacy)","custody_start_ms":\(start),
                "start_time":1700000000020,"end_time":1700000000040}]}
                """])
        }
        try ArchiveRestore.replay(database: restored, root: root)
        try restored.queue.read { db in
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM segment"), [19])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=19"), uid)
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT segment_id FROM forgotten_range"), [19])
        }
        XCTAssertEqual(try ServerForgetOutbox(database: restored).unconfirmed().map(\.segmentUid), [uid])
    }

    func testRestoreDownloadsServerAudioUnderTheUUIDInABackup() async throws {
        let root = try testRoot()
        let original = try receipt(in: root.appendingPathComponent("fixture"))
        let bytes = try Data(contentsOf: original)
        let server = FakeProcessingServer()
        server.hold(uid, bytes)
        let restored = try RecapDatabase(path: ":memory:")
        defer { try? restored.queue.close() }
        let repository = try TranscriptRepository(database: restored, root: root)
        let uid = uid
        try await restored.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,uid,start_time,local_state) VALUES(19,?,1700000000,'archived')", arguments: [uid])
        }
        let didRestore = try await AudioKeeping.restore(segment: 19, repository: repository, api: server, now: start + 100)
        XCTAssertTrue(didRestore)
        let path = try await restored.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=19") }
        XCTAssertEqual(try Data(contentsOf: repository.audioURL(path: XCTUnwrap(path))), bytes)
        try repository.register(url: repository.audioURL(path: XCTUnwrap(path)))
        let count = try await restored.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM segment") }
        XCTAssertEqual(count, 1)
    }
}

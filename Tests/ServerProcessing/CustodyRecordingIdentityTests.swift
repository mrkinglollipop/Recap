import GRDB
import XCTest
@testable import Recap

final class CustodyRecordingIdentityTests: XCTestCase {
    private let fixtureName = "1700000000000-custody-11111111-2222-4333-8444-555555555555-123456789-17-21.opuslog"
    private let uid = "22d8d03a-6a49-89d2-bf68-a579820729fd"
    private let legacy = "33-8444-555555555555-123456789-17-21"
    private let start: Int64 = 1_700_000_000_000
    private var relative: String { "audio/ring/" + fixtureName }

    private func testRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func receipt(in directory: URL, named receiptName: String? = nil, stamp: Int64? = nil) throws -> URL {
        let capture = try CaptureStore(directory: directory)
        for index in 0..<4 {
            try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(stamp ?? start) + UInt64(index * 20),
                                             packetID: UInt16(index), source: .ring, opus: Data([0xF8, 0x00, 0x00])))
        }
        try capture.close()
        let file = try XCTUnwrap(capture.segmentURLs().first)
        let target = directory.appendingPathComponent(receiptName ?? fixtureName)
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

    func testRepairedRowKeepsTheLegacyForgetAnchorForAPreRepairSnapshot() throws {
        let db = try RecapDatabase(path: ":memory:")
        defer { try? db.queue.close() }
        try db.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,uid,custody_legacy_uid,start_time) VALUES(19,?,?,1700000000)", arguments: [uid, legacy])
            let hull = ForgottenHull(id: 1, segmentID: 19, segmentUID: uid, start: start + 20, end: start + 40,
                                     chosenStart: start + 20, chosenEnd: start + 40)
            try ForgetSteps.journalForget(db, hulls: [hull], uid: "fixture-forget", at: start + 100)
            let payload = try XCTUnwrap(String.fetchOne(db, sql: "SELECT payload FROM owner_action"))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            let raw = try XCTUnwrap((json["ranges"] as? [[String: Any]])?.first)
            XCTAssertEqual(raw["segment_uid"] as? String, legacy)
            XCTAssertEqual(OwnerJournal.ranges(payload).first?.segmentUID, uid)
        }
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

    func testResentPathlessRecordingRearmsTheAppliedForgetBeforeUpload() throws {
        let root = try testRoot(), db = try RecapDatabase(path: ":memory:")
        defer { try? db.queue.close() }
        let repository = try TranscriptRepository(database: db, root: root, rewriteAfterCommit: false)
        try pathlessForgotten(db)
        let file = try receipt(in: root.appendingPathComponent("audio/ring"))
        try repository.register(url: file)
        try db.queue.read { db in
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM segment"), [19])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=19"), relative)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=19"), uid)
        }
        let uploader = ServerSegmentUploader(repository: repository)
        let uploadID = UUID().uuidString.lowercased()
        guard case .wait = try uploader.prepare(segmentID: 19, process: true, uploadID: uploadID)
        else { return XCTFail("Unredacted resend was not held for its rewrite") }
        try repository.rewriter.recover()
        guard case .ready(let prepared) = try uploader.prepare(segmentID: 19, process: true, uploadID: uploadID)
        else { return XCTFail("Redacted resend did not become uploadable") }
        XCTAssertEqual(prepared.manifest.forgotten.map(\.startMs), [start + 20])
        let reader = try CaptureFileReader(url: file)
        _ = try reader.next()
        XCTAssertEqual(try reader.next()?.opus, CaptureSilence.packet)
    }

    func testUncertainResendOfForgottenSequencesIsNotRegistered() throws {
        let root = try testRoot(), db = try RecapDatabase(path: ":memory:")
        defer { try? db.queue.close() }
        try pathlessForgotten(db)
        let repository = try TranscriptRepository(database: db, root: root, rewriteAfterCommit: false)
        let stamp = start + 100_000
        let changed = fixtureName.replacingOccurrences(of: String(start), with: String(stamp))
            .replacingOccurrences(of: "-17-21.", with: "-18-22.")
        let file = try receipt(in: root.appendingPathComponent("audio/ring"), named: changed, stamp: stamp)
        let bytes = try Data(contentsOf: file)
        try repository.register(url: file)
        XCTAssertEqual(try db.queue.read { try Int.fetchAll($0, sql: "SELECT id FROM segment") }, [19])
        XCTAssertEqual(try Data(contentsOf: file), bytes, "a held file is still a durable ring receipt")
    }

    func testPendingCustodyForgetRemovesRestoredRecapVersionsBeforePublishing() throws {
        for cutover in [false, true] {
            let root = try testRoot(), db = try RecapDatabase(path: ":memory:")
            defer { try? db.queue.close() }
            try db.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(7,1700000000000,1700000000080,'2023-11-14','closed');
                    INSERT INTO recap_version(conversation_id,created_at,source,body,span_start,span_end)
                      VALUES(7,1,'Redo','{"title":"Synthetic forgotten words"}',1700000000020,1700000000040);
                    INSERT INTO owner_action(uid,kind,at,payload) VALUES('fixture-forget','forget',0,?);
                    """, arguments: [#"{"ranges":[{"segment_uid":"\#(legacy)","start_time":1700000000020,"end_time":1700000000040}]}"#])
            }
            if cutover {
                let aside = root.appendingPathComponent("aside")
                _ = try receipt(in: aside.appendingPathComponent("ring"))
                ArchiveRestoreCutover.carryOver(from: aside, into: root.appendingPathComponent("audio"), restored: db,
                                               previous: root.appendingPathComponent("missing.sqlite"))
            } else {
                let file = try receipt(in: root.appendingPathComponent("audio/ring"))
                let repository = try TranscriptRepository(database: db, root: root, rewriteAfterCommit: false)
                try repository.register(url: file)
            }
            try db.queue.read { db in
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM recap_version"), 0, "cutover=\(cutover)")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM forgotten_range"), 1, "cutover=\(cutover)")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM owner_action WHERE replayed_at IS NOT NULL"), 1, "cutover=\(cutover)")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path))
        }
    }

    func testAmbiguousRestoreLeavesBothFilesAndTheLegacyRowUntouched() throws {
        let root = try testRoot(), aside = root.appendingPathComponent("aside")
        let ring = aside.appendingPathComponent("ring")
        let first = try receipt(in: ring)
        let second = try receipt(in: ring, named: fixtureName.replacingOccurrences(of: "11111111-", with: "11111112-"))
        let db = try RecapDatabase(path: ":memory:")
        defer { try? db.queue.close() }
        try pathlessForgotten(db)
        let bytes = try Data(contentsOf: first)
        ArchiveRestoreCutover.carryOver(from: aside, into: root.appendingPathComponent("audio"), restored: db,
                                       previous: root.appendingPathComponent("missing.sqlite"))
        XCTAssertEqual(try Data(contentsOf: first), bytes)
        XCTAssertEqual(try Data(contentsOf: second), bytes)
        try db.queue.read { db in
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM segment"), [19])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=19"), legacy)
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=19"))
        }
    }

    func testMigrationSkipsEveryCollidingReceiptButRepairsTheNextOne() throws {
        let root = try testRoot(), dbPath = root.appendingPathComponent("recap.sqlite").path
        let duplicate = relative.replacingOccurrences(of: "-17-21.", with: "-017-21.")
        let unrelated = relative.replacingOccurrences(of: "-17-21.", with: "-25-27.")
        let occupied = relative.replacingOccurrences(of: "-17-21.", with: "-30-32.")
        let occupiedUID = try XCTUnwrap(CustodyRecordingIdentity(path: occupied)).uid
        let old = try RecapDatabase(path: dbPath, stopAfter: "pendant-rest-tail")
        let originals = try old.queue.write { db in
            for path in [relative, duplicate, unrelated, occupied] {
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(1700000000,?)", arguments: [path])
            }
            try db.execute(sql: "INSERT INTO segment(start_time,uid) VALUES(1700000000,?)", arguments: [occupiedUID.uppercased()])
            return try String.fetchAll(db, sql: "SELECT uid FROM segment ORDER BY id")
        }
        try old.queue.close()
        let repaired = try RecapDatabase(path: dbPath)
        defer { try? repaired.queue.close() }
        let actual = try repaired.queue.read { try String.fetchAll($0, sql: "SELECT uid FROM segment ORDER BY id") }
        XCTAssertEqual(actual, [originals[0], originals[1], try XCTUnwrap(CustodyRecordingIdentity(path: unrelated)).uid, originals[3], originals[4]])
    }

    func testUntidyLegacyLedgerDoesNotAbortOrPartiallyRepairTheRow() throws {
        let root = try testRoot(), dbPath = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: dbPath, stopAfter: "pendant-rest-tail")
        try old.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,audio_path) VALUES(42,1700000000,?);
                INSERT INTO server_processing(segment_id,state,upload_id,updated_at) VALUES(42,'uploading','old-upload',0);
                INSERT INTO hosted_audio_copy(origin,account,segment_uid) VALUES('https://example.org','fixture',?);
                CREATE TRIGGER fixture_reject_ledger_repair BEFORE DELETE ON hosted_audio_copy
                    BEGIN SELECT RAISE(ABORT,'fixture legacy ledger constraint'); END;
                """, arguments: [relative, legacy])
        }
        try old.queue.close()
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let oldUnchecked = try DatabaseQueue(path: dbPath, configuration: configuration)
        try oldUnchecked.write { db in
            try db.execute(sql: "INSERT INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(99999,'missing','',0)")
        }
        try oldUnchecked.close()
        let repaired = try RecapDatabase(path: dbPath)
        defer { try? repaired.queue.close() }
        try repaired.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=42"), legacy)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT upload_id FROM server_processing WHERE segment_id=42"), "old-upload")
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT segment_uid FROM hosted_audio_copy"), [legacy])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT segment_id FROM audio_offload"), [99999])
        }
    }

    func testFirstLaunchRepairsALargeSyntheticLibrary() throws {
        let root = try testRoot(), dbPath = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: dbPath, stopAfter: "pendant-rest-tail")
        try old.queue.write { db in
            try db.execute(sql: """
                WITH RECURSIVE sample(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM sample WHERE n<100000)
                INSERT INTO segment(id,start_time,audio_path)
                SELECT n,1700000000+n,
                  CASE WHEN n%5=0 THEN printf('audio/ring/%d-custody-11111111-2222-4333-8444-555555555555-123456789-%d-%d.opuslog',
                                             1700000000000+n*1000,n*4,n*4+4)
                    ELSE printf('audio/live/%d-11111111-2222-4333-8444-%012d.opuslog',1700000000000+n*1000,n)
                  END FROM sample;
                INSERT INTO transcription_progress(segment_id) SELECT id FROM segment;
                INSERT INTO server_processing(segment_id,state,upload_id,updated_at,upload_failures)
                  SELECT id,'uploading','old-upload',0,3 FROM segment WHERE id%5=0;
                INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio)
                  SELECT id,CAST(start_time*1000 AS INTEGER),CAST(start_time*1000 AS INTEGER)+20,'removed'
                  FROM segment WHERE id%20=0;
                """)
        }
        try old.queue.close()
        let begin = ProcessInfo.processInfo.systemUptime
        let repaired = try RecapDatabase(path: dbPath)
        let first = ProcessInfo.processInfo.systemUptime - begin
        try repaired.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM segment WHERE custody_legacy_uid IS NOT NULL"), 20_000)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM server_processing WHERE state='waiting'"), 20_000)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM server_forget_outbox WHERE sent_state='new'"), 5_000)
        }
        try repaired.queue.close()
        let repeatStart = ProcessInfo.processInfo.systemUptime
        let reopened = try RecapDatabase(path: dbPath)
        let repeatOpen = ProcessInfo.processInfo.systemUptime - repeatStart
        try reopened.queue.close()
        print("CUSTODY_MIGRATION_TIMING rows=100000 custody=20000 forgets=5000 first=\(first)s reopen=\(repeatOpen)s")
    }

    private func pathlessForgotten(_ db: RecapDatabase) throws {
        try db.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,uid,start_time) VALUES(19,?,1700000000);
                INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio)
                  VALUES(19,1700000000020,1700000000040,'removed');
                INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('fixture-forget','forget',0,?,0);
                """, arguments: [legacy, #"{"ranges":[{"segment_uid":"\#(legacy)","start_time":1700000000020,"end_time":1700000000040}]}"#])
        }
    }
}

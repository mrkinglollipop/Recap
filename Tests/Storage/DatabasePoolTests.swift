import XCTest
import GRDB
@testable import Recap

final class DatabasePoolTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("db2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testMemoryUsesQueueAndEveryPoolConnectionOverwritesDeletes() throws {
        let memory = try RecapDatabase(path: ":memory:")
        defer { try? memory.queue.close() }
        XCTAssertTrue(memory.queue is DatabaseQueue)
        let disk = try RecapDatabase(path: root().appendingPathComponent("recap.sqlite").path)
        defer { try? disk.queue.close() }
        XCTAssertTrue(disk.queue is DatabasePool)
        XCTAssertEqual(disk.openReport.journalMode, "wal")
        XCTAssertEqual(try disk.queue.write { try Int.fetchOne($0, sql: "PRAGMA secure_delete") }, 1)
        // Force simultaneous reader checkouts, not repeated reuse of one connection.
        let readers = DispatchGroup(), release = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        for _ in 0..<4 {
            readers.enter()
            DispatchQueue.global().async {
                defer { readers.leave() }
                do {
                    try disk.queue.read { db in
                        XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA secure_delete"), 1)
                        entered.signal()
                        XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                    }
                } catch { XCTFail("reader: \(error)"); entered.signal() }
            }
        }
        for _ in 0..<4 { XCTAssertEqual(entered.wait(timeout: .now() + 10), .success) }
        for _ in 0..<4 { release.signal() }
        XCTAssertEqual(readers.wait(timeout: .now() + 10), .success)
    }

    func testFourHourMidTranscriptionMainThreadReadsStayUnder50msDuringTwoSecondWrite() async throws {
        let database = try RecapDatabase(path: root().appendingPathComponent("recap.sqlite").path)
        defer { try? database.queue.close() }
        try await database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,end_time,uid,audio_path) VALUES(1,0,14400,'db2-recording','fixture.opuslog');
                INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms,sealed) VALUES(1,360000,7200000,0);
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,0,14400000,'2026-11-14','open');
                WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000)
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding)
                SELECT 1,(x-1)*144,x*144,0,'S1',X'0000803F00000000' FROM n;
                INSERT INTO ask_thread(title,created_at,updated_at) VALUES('Recent question',1,1);
                """)
        }
        let asks = AskStore(database: database), settings = try AccountSettings(database: database)
        XCTAssertTrue(settings.set(true, forKey: "processing.onDeviceOnly"))
        _ = try asks.threads(limit: 20); _ = settings.bool(forKey: "processing.onDeviceOnly")
        let entered = expectation(description: "write transaction open")
        let writer = Task.detached {
            try database.queue.write { db in
                try db.execute(sql: "UPDATE transcription_progress SET frame_count=frame_count+32 WHERE segment_id=1")
                entered.fulfill()
                Thread.sleep(forTimeInterval: 2)
            }
        }
        await fulfillment(of: [entered], timeout: 10)
        try await MainActor.run {
            XCTAssertTrue(Thread.isMainThread)
            for _ in 0..<10 {
                let start = ProcessInfo.processInfo.systemUptime
                XCTAssertEqual(try asks.threads(limit: 20).map(\.title), ["Recent question"])
                XCTAssertTrue(settings.bool(forKey: "processing.onDeviceOnly"))
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                print("DB2-MAIN-READ-ms \(elapsed * 1000)")
                XCTAssertLessThan(elapsed, 0.050)
            }
            // The uncommitted transcription batch is invisible to readers.
            XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT frame_count FROM transcription_progress WHERE segment_id=1") }, 360000)
        }
        try await writer.value
        let frames = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT frame_count FROM transcription_progress WHERE segment_id=1") }
        XCTAssertEqual(frames, 360032)
    }

    func testAwaitedWritesAndObservationDeliverCommittedValues() async throws {
        let database = try RecapDatabase(path: root().appendingPathComponent("recap.sqlite").path)
        defer { try? database.queue.close() }
        let observed = expectation(description: "observation sees committed write")
        let observation = ValueObservation.tracking { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ask_thread")!
        }.start(in: database.queue, onError: { XCTFail("\($0)") }, onChange: { count in
            if count == 1 { observed.fulfill() }
        })
        defer { observation.cancel() }
        try await database.queue.write { try $0.execute(sql: "INSERT INTO ask_thread(title,created_at,updated_at) VALUES('Committed',1,1)") }
        let titles = try await database.queue.read { try String.fetchAll($0, sql: "SELECT title FROM ask_thread") }
        XCTAssertEqual(titles, ["Committed"])
        await fulfillment(of: [observed], timeout: 10)
    }

    func testBackupIncludesWALAndRestoresAStandaloneFile() throws {
        let directory = try root(), url = directory.appendingPathComponent("recap.sqlite")
        let database = try RecapDatabase(path: url.path)
        defer { try? database.queue.close() }
        try database.queue.write { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint=0")
            try db.execute(sql: "INSERT INTO ask_thread(title,created_at,updated_at) VALUES('WAL-only snapshot',1,1)")
        }
        XCTAssertNotNil(try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal")).range(of: Data("WAL-only snapshot".utf8)))
        let snapshot = directory.appendingPathComponent("snapshot.sqlite")
        try database.backup(to: snapshot)
        print("DB2-BACKUP-FILES " + (try FileManager.default.contentsOfDirectory(atPath: directory.path)).joined(separator: ","))
        for suffix in ["-wal", "-shm"] { XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path + suffix), "snapshot" + suffix) }
        let restored = try RecapDatabase(path: snapshot.path)
        defer { try? restored.queue.close() }
        XCTAssertEqual(try restored.queue.read { try String.fetchAll($0, sql: "SELECT title FROM ask_thread") }, ["WAL-only snapshot"])
        XCTAssertEqual(try restored.queue.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }, "ok")
    }

    func testOwnerDeleteCheckpointsAfterOuterCommitAndNotRollback() throws {
        let url = try root().appendingPathComponent("recap.sqlite")
        let database = try RecapDatabase(path: url.path)
        defer { try? database.queue.close() }
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO collection(id,uid,name,created_at) VALUES(1,'db2','db2deletemarker',1)")
        }
        XCTAssertEqual(database.checkpoint()?.busy, 0)
        let store = CollectionsStore(database: database)
        try store.delete(1)
        for suffix in ["", "-wal"] {
            let data = try Data(contentsOf: URL(fileURLWithPath: url.path + suffix))
            XCTAssertNil(data.range(of: Data("db2deletemarker".utf8)))
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal")).count, 0)
        enum Abort: Error { case rollback }
        XCTAssertThrowsError(try database.queue.write { db in
            RecapDatabase.checkpointAfterCommit(db)
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('rollback','retained',1)")
            throw Abort.rollback
        })
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM collection") }, 0)
    }

    /// DB2 audit: a pool reader mid-read when an owner delete commits (a screen reload, an
    /// observation refetch, the archive backup) makes the after-commit TRUNCATE checkpoint busy.
    /// Before the fix nothing retried, so the deleted text stayed in -wal until a later launch.
    func testOwnerDeleteDuringAReadStillClearsTheWALOnceTheReadEnds() throws {
        let url = try root().appendingPathComponent("recap.sqlite")
        let database = try RecapDatabase(path: url.path)
        defer { try? database.queue.close() }
        XCTAssertEqual(database.checkpoint()?.busy, 0)
        // In the WAL only: committed frames that a busy checkpoint never erases.
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO collection(id,uid,name,created_at) VALUES(1,'db2','db2readermarker',1)")
        }
        let wal = URL(fileURLWithPath: url.path + "-wal"), marker = Data("db2readermarker".utf8)
        XCTAssertNotNil(try Data(contentsOf: wal).range(of: marker), "precondition: the marker is in the WAL")
        let entered = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? database.queue.read { db in
                _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collection")
                entered.signal()
                Thread.sleep(forTimeInterval: 0.5)
            }
            finished.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        try CollectionsStore(database: database).delete(1)
        XCTAssertNotNil(try Data(contentsOf: wal).range(of: marker), "precondition: the reader made the checkpoint busy")
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, (try Data(contentsOf: wal)).count > 0 { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(try Data(contentsOf: wal).count, 0, "a retried TRUNCATE checkpoint empties the WAL")
        for file in [url, wal] {
            XCTAssertNil(try Data(contentsOf: file).range(of: marker), file.lastPathComponent)
        }
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM collection") }, 0)
    }

    func testDatabaseAndSidecarsUseBackgroundRecordingProtectionOnDevice() throws {
        #if os(iOS) && !targetEnvironment(simulator)
        let url = try root().appendingPathComponent("recap.sqlite")
        let database = try RecapDatabase(path: url.path)
        defer { try? database.queue.close() }
        try database.queue.write { try $0.execute(sql: "INSERT INTO ask_thread(title,created_at,updated_at) VALUES('Protection',1,1)") }
        for suffix in ["", "-wal", "-shm"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path + suffix)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        }
        #else
        throw XCTSkip("Physical-device lock/Data Protection gate; simulator and macOS cannot establish it.")
        #endif
    }
}

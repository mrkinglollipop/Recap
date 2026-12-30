import XCTest
import GRDB
import Compression
@testable import Recap

@MainActor final class SnapshotBackupTests: XCTestCase {
    typealias Fixture = A4UploadTests.Fixture
    func fixture() throws -> Fixture {
        let f = try Fixture()
        f.remote.serverClock = { [weak f] in f?.clock ?? 0 }; f.remote.enforceLocks = true
        try f.reopen(snapshots: true)
        return f
    }
    func complete(_ f: Fixture) async { await f.queue.tick(); await f.queue.tick() }
    func opened(_ row: ArchiveObjectRow, _ f: Fixture) throws -> Data {
        let compressed = try ArchiveCrypto.open(XCTUnwrap(f.remote.objects[row.objectKey]), objectKey: row.objectKey, masterKey: f.master)
        var result = Data()
        let filter = try OutputFilter(.decompress, using: .lzfse) { if let bytes = $0 { result.append(bytes) } }
        try filter.write(compressed); try filter.finalize(); return result
    }
    func testUpdateOnlyIsDueAtSixHoursAndBookkeepingDoesNotDirtyIt() async throws {
        let f = try fixture(); await complete(f)
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 1)
        let seq: Int64 = try XCTUnwrap(f.value("SELECT snapshot_seq FROM profile"))
        XCTAssertEqual(try f.value("SELECT value FROM change_seq") as Int64?, seq)
        f.clock += SnapshotBackup.day / 4
        try f.queue.write { db in
            try db.execute(sql: "UPDATE profile SET archive_state_a4=NULL, snapshot_due_at=0")
            try db.execute(sql: "INSERT INTO archive_delete(object_key,requested_at,store) VALUES('db/irrelevant',0,'linode')")
        }
        await f.queue.tick()
        XCTAssertEqual(try f.queue.rows("kind='db'").count, 1)
        try f.queue.write { try $0.execute(sql: "UPDATE profile SET display_name='Updated only'") }
        await complete(f)
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 2)
        XCTAssertEqual(try f.value("SELECT snapshot_seq FROM profile") as Int64?, seq + 1)
        XCTAssertEqual(try f.value("SELECT sum(interim) FROM snapshot_a7") as Int?, 1)
        XCTAssertTrue(f.remote.refusedLocks.isEmpty)
    }
    /// DB-3: the writes every 10-s tick makes wait for the writer lock off the main thread,
    /// and a due snapshot still copies, checks, compresses and seals correctly.
    func testTickBookkeepingWritesStayOffTheMainThread() async throws {
        let onMain = StatementThreads()
        let f = try Fixture(onStatement: { @Sendable sql in if Thread.isMainThread { onMain.add(sql) } })
        f.remote.serverClock = { [weak f] in f?.clock ?? 0 }; f.remote.enforceLocks = true
        try f.reopen(snapshots: true)
        await complete(f)
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 1)
        f.clock += SnapshotBackup.day / 4
        await f.queue.tick()
        let tickWrites = ["UPDATE profile SET archive_state_a4=", "UPDATE profile SET writer_lost_at=", "UPDATE profile SET snapshot_due_at="]
        let blocking = onMain.statements.filter { sql in tickWrites.contains { sql.hasPrefix($0) } }
        XCTAssertEqual(blocking, [])
        XCTAssertNotNil(try f.value("SELECT archive_state_a4 FROM profile") as String?)
        XCTAssertNotNil(try f.value("SELECT snapshot_due_at FROM profile") as Int64?)
    }
    func testCopiedSequenceDoesNotSwallowWriteAfterCopyAndMissedDaysCatchUp() async throws {
        let f = try fixture()
        f.remote.afterUpload = { try! f.queue.write { try $0.execute(sql: "UPDATE profile SET display_name='After copy'") } }
        await complete(f); f.remote.afterUpload = nil
        let seq: Int64 = try XCTUnwrap(f.value("SELECT snapshot_seq FROM profile"))
        XCTAssertGreaterThan(try XCTUnwrap(f.value("SELECT value FROM change_seq") as Int64?), seq)
        f.clock += 3 * SnapshotBackup.day
        await complete(f)
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 2)
        XCTAssertEqual(try f.value("SELECT snapshot_seq FROM profile") as Int64?, try f.value("SELECT value FROM change_seq") as Int64?)
    }
    func testTwentyFourHoursAfterLargeSnapshotAndManualBypassesCadence() async throws {
        let f = try fixture(); await complete(f)
        try f.queue.write { try $0.execute(sql: "UPDATE snapshot_a7 SET compressed_size=?", arguments: [SnapshotBackup.interimLimit + 1]) }
        try f.queue.write { try $0.execute(sql: "UPDATE profile SET display_name='new'") }
        f.clock += SnapshotBackup.day / 4
        await f.queue.tick(); XCTAssertEqual(try f.queue.rows("kind='db'").count, 1)
        await f.queue.backUpNow(); await f.queue.tick()
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 2)
        XCTAssertEqual(SnapshotBackup.interval(size: SnapshotBackup.interimLimit), SnapshotBackup.day / 4)
        XCTAssertEqual(SnapshotBackup.interval(size: SnapshotBackup.interimLimit + 1), SnapshotBackup.day)
    }
    func testBackUpNowFlushesYoungJournalAndSnapshotAndScansAudioQueue() async throws {
        let f = try fixture(), audio = A7AudioBackend()
        try f.reopen(snapshots: true, audio: audio)
        try f.action()
        let audioURL = f.root.appendingPathComponent("sealed.opuslog")
        try Data("sealed audio".utf8).write(to: audioURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(f.clock - 7_200_000) / 1000)], ofItemAtPath: audioURL.path)
        try f.queue.write { db in
            try db.execute(sql: "UPDATE owner_action SET at=?", arguments: [f.clock])
            try db.execute(sql: "UPDATE profile SET audio_store='r2'")
            try db.execute(sql: "INSERT INTO segment(id,uid,start_time,audio_path) VALUES(1,'audio-one',1,'sealed.opuslog')")
        }
        await f.queue.backUpNow(); await f.queue.tick()
        XCTAssertNotNil(try f.value("SELECT uploaded_at FROM owner_action") as Int64?)
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count, 1)
        XCTAssertEqual(audio.puts.count, 1)
        let seq: Int64 = try XCTUnwrap(f.value("SELECT value FROM change_seq"))
        try f.queue.write { try $0.execute(sql: "UPDATE owner_action SET uploaded_at=17,replayed_at=18") }
        XCTAssertEqual(try f.value("SELECT value FROM change_seq") as Int64?, seq)
        XCTAssertFalse(f.remote.operations.contains { $0.hasPrefix("UPLOAD audio/") })
    }
    func testSnapshotOpensContainsSettingsAndNoKeyBytesAndCleansEveryWorkFile() async throws {
        let f = try fixture()
        try f.queue.write { db in
            try db.execute(sql: "INSERT INTO setting VALUES('processing.onDeviceOnly','fixture-setting')")
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,1)")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1,2,'snapshot marker','Apple')")
        }
        await complete(f)
        let row = try XCTUnwrap(f.queue.rows("kind='db'").first), bytes = try opened(row, f)
        XCTAssertNil(bytes.range(of: f.stored.bytes))
        let target = f.root.appendingPathComponent("opened.sqlite"); try bytes.write(to: target)
        let copy = try DatabaseQueue(path: target.path); defer { try? copy.close() }
        try await copy.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM setting"), "fixture-setting")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk"), "snapshot marker")
        }
        for name in ["snapshot.tmp.sqlite", "snapshot.a4.lzfse", "journal.a4.jsonl"] {
            let url = f.queue.outbox.appendingPathComponent(name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            try Data("left by kill".utf8).write(to: url)
        }
        try f.reopen(snapshots: true)
        for name in ["snapshot.tmp.sqlite", "snapshot.a4.lzfse", "journal.a4.jsonl"] { XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent(name).path)) }
    }
    func testForgetBetweenCopyAndSendRestagesWithoutMarker() async throws {
        let f = try fixture()
        try f.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,1)")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1,2,'forgotten-violet-marker','Apple')")
        }
        f.queue.beforeSend = {
            f.queue.beforeSend = {}
            let repository = try TranscriptRepository(database: f.db, root: f.root, rewriteAfterCommit: false)
            try f.queue.write { try repository.forget(segmentID: 1, start: 1000, end: 2000, in: $0) }
            // The documented A4 substitute, independent of P10's owner-action handling.
            try f.queue.write { try $0.execute(sql: "UPDATE transcript_chunk SET text='' WHERE segment_id=1") }
        }
        await f.queue.tick()
        XCTAssertEqual(f.remote.uploads, 0)
        await complete(f)
        let row = try XCTUnwrap(f.queue.rows("kind='db' AND state='verified'").first)
        XCTAssertNil(try opened(row, f).range(of: Data("forgotten-violet-marker".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.tmp.sqlite").path))
    }
    func testPruningUnknownOldFilenameUsesObservationNotNameAndNoClockMeansNoDelete() async throws {
        let f = try fixture()
        f.remote.objects["db/2000/01/20000101T000000Z-old.rcdb"] = Data("old name stored now".utf8)
        await complete(f)
        XCTAssertTrue(f.remote.operations.filter { $0.hasPrefix("DELETE ") }.isEmpty)
        XCTAssertNotNil(f.remote.objects["db/2000/01/20000101T000000Z-old.rcdb"])
        f.remote.serverClock = nil; f.queue.snapshots.needsPrune = true
        await f.queue.tick()
        XCTAssertTrue(f.remote.operations.filter { $0.hasPrefix("DELETE ") }.isEmpty)
    }
    func testLockBoundariesAndNewerEvidenceAreConservative() {
        let d = SnapshotBackup.day
        let anchor = SnapshotRetentionEntry(key: "a", size: 1, upper: 0, lower: 0, interim: false)
        let interim = SnapshotRetentionEntry(key: "b", size: 1, upper: d, lower: d, interim: true)
        let newest = SnapshotRetentionEntry(key: "c", size: 1, upper: 40*d, lower: 40*d-1000, interim: false)
        XCTAssertFalse(SnapshotBackup.deletions([anchor,newest], serverTime: 35*d-1, reserve: SnapshotBackup.budget).contains("a"))
        XCTAssertTrue(SnapshotBackup.deletions([anchor,newest], serverTime: 35*d, reserve: SnapshotBackup.budget).contains("a"))
        XCTAssertFalse(SnapshotBackup.deletions([interim,newest], serverTime: 3*d-1).contains("b"))
        // Monthly retention can retain b; put it in the same month as newest so it isn't the monthly choice.
        let newer = SnapshotRetentionEntry(key: "z", size: 1, upper: 4*d, lower: 4*d-1000, interim: false)
        XCTAssertTrue(SnapshotBackup.deletions([interim,newer], serverTime: 4*d).contains("b"))
        XCTAssertTrue(SnapshotBackup.deletions([interim], serverTime: 100*d).isEmpty)
    }
    func testFourHundredDaysRetainDailyAnchorsInterimsAndTwelveMonthsAndThinOldestFirst() {
        let d = SnapshotBackup.day
        // 2025-01-01, on a UTC boundary, simulated on the server clock.
        let base: Int64 = 1_735_689_600_000
        for (size, perDay) in [(Int64(175*1024*1024),4), (425*1024*1024,1), (600*1024*1024,1)] {
            var retained: [SnapshotRetentionEntry] = []
            var all: [SnapshotRetentionEntry] = []
            for day in 0..<400 {
                for part in 0..<perDay {
                    let time = base + Int64(day)*d + Int64(part)*d/Int64(perDay)
                    let entry = SnapshotRetentionEntry(key: "\(day)-\(part)", size: size, upper: time, lower: time, interim: part>0)
                    all.append(entry); retained.append(entry)
                    let deletes = SnapshotBackup.deletions(retained, serverTime: time)
                    for removed in retained where deletes.contains(removed.key) {
                        XCTAssertGreaterThanOrEqual(time - removed.upper!, (removed.interim ? 2 : 35)*d)
                        if removed.interim { XCTAssertTrue(retained.contains { $0.lower! > removed.upper! }) }
                    }
                    retained.removeAll { deletes.contains($0.key) }
                }
            }
            let now = all.last!.upper!
            let anchors = all.filter { !$0.interim && now - $0.upper! < 35*d }
            XCTAssertEqual(anchors.count, 35)
            XCTAssertTrue(Set(anchors.map(\.key)).isSubset(of: Set(retained.map(\.key))))
            var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
            func month(_ time: Int64) -> Int { let p = utc.dateComponents([.year,.month], from: Date(timeIntervalSince1970: Double(time)/1000)); return p.year!*12+p.month! }
            let monthly = Dictionary(grouping: all.filter { month(now)-month($0.upper!) < 12 }, by: { month($0.upper!) }).values.compactMap { $0.max { $0.upper! < $1.upper! } }
            let locked = all.filter { now - $0.upper! < ($0.interim ? 2 : 35)*d }
            var expected = Set((monthly+locked+[all.last!]).map(\.key))
            for candidate in monthly.sorted(by: { $0.upper! < $1.upper! }) {
                let total = all.filter { expected.contains($0.key) }.reduce(Int64(0)) { $0 + SnapshotBackup.charged($1.size) }
                if total > SnapshotBackup.budget && !locked.contains(where: { $0.key == candidate.key }) { expected.remove(candidate.key) }
            }
            XCTAssertEqual(Set(retained.map(\.key)), expected)
            if size < 600*1024*1024 { XCTAssertLessThanOrEqual(retained.reduce(Int64(0)) { $0 + SnapshotBackup.charged($1.size) }, SnapshotBackup.budget) }
        }
    }
    func testQueued409RetriesAfterRelaunchAndPaginationAndEpochReset() async throws {
        let f = try fixture(); await complete(f)
        // A second snapshot in the same month makes the first no longer a monthly candidate.
        f.clock += 36*SnapshotBackup.day; await f.queue.backUpNow(); await f.queue.tick()
        f.clock += SnapshotBackup.day; await f.queue.backUpNow(); await f.queue.tick()
        f.remote.refuseDeletes = true; f.remote.pageSize = 1
        f.clock += 36*SnapshotBackup.day; f.queue.snapshots.needsPrune = true
        await f.queue.tick()
        XCTAssertGreaterThan(try XCTUnwrap(f.value("SELECT count(*) FROM archive_delete WHERE last_error='locked'") as Int?), 0)
        f.remote.refuseDeletes = false; try f.reopen(snapshots: true)
        await f.queue.tick()
        XCTAssertEqual(try f.value("SELECT count(*) FROM archive_delete") as Int?, 0)
        XCTAssertTrue(f.remote.refusedLocks.allSatisfy { f.remote.canDelete($0) || f.remote.objects[$0] == nil })
        let before = f.remote.operations.filter { $0.hasPrefix("DELETE ") }.count
        try await f.queue.snapshots.prune(backend: f.backend, epoch: "new-epoch", force: true, requireCurrent: {})
        XCTAssertEqual(f.remote.operations.filter { $0.hasPrefix("DELETE ") }.count, before)
        XCTAssertEqual(try f.value("SELECT sum(interim) FROM snapshot_a7") as Int?, 0)
    }
    func testPrunesFortyNineHourInterimsButKeepsYoungAnchorUsingServerClock() async throws {
        let f = try fixture()
        f.clock = f.clock / SnapshotBackup.day * SnapshotBackup.day + 3_600_000
        await complete(f)
        let anchor = try XCTUnwrap(f.queue.rows("kind='db'").first).objectKey
        for _ in 0..<2 { f.clock += SnapshotBackup.day/4; await f.queue.backUpNow(); await f.queue.tick() }
        XCTAssertEqual(try f.value("SELECT sum(interim) FROM snapshot_a7") as Int?, 2)
        f.clock += 49*3_600_000
        await f.queue.backUpNow(); await f.queue.tick()
        XCTAssertNotNil(f.remote.objects[anchor])
        XCTAssertEqual(f.remote.objects.keys.filter { $0.hasPrefix("db/") }.count, 2)
        XCTAssertTrue(f.remote.refusedLocks.isEmpty)
    }
    func testDiscoveryRetainsNamedMonthlyRecoveryPointsAfterObservationLockExpires() {
        let now: Int64 = 1_767_225_600_000 // 2026-01-01
        let entries = (1...12).map { month in
            SnapshotRetentionEntry(key: String(format: "db/2025/%02d/2025%02d01T000000Z-fixture.rcdb", month, month), size: 100, upper: now-36*SnapshotBackup.day, lower: nil, interim: false)
        }
        let deleted = SnapshotBackup.deletions(entries, serverTime: now)
        // January 2025 is outside the current plus eleven previous months.
        XCTAssertEqual(deleted, [entries[0].key])
    }
    func testSnapshotDuringConcurrentWritesIsConsistent() async throws {
        let f = try fixture(), database = f.db
        let writer = Task.detached {
            for i in 0..<100 {
                try database.queue.write { try $0.execute(sql: "INSERT OR REPLACE INTO setting VALUES('concurrent',?)", arguments: [String(i)]) }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        await complete(f); try await writer.value
        let row = try XCTUnwrap(f.queue.rows("kind='db' AND state='verified'").first)
        let url = f.root.appendingPathComponent("concurrent-copy.sqlite"); try opened(row, f).write(to: url)
        let copy = try DatabaseQueue(path: url.path)
        let integrity = try await copy.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }
        XCTAssertEqual(integrity, "ok")
        try copy.close()
    }
    func testFixtureYearMeasuresCompressedSizeBelowFiveHundredMegabytes() async throws {
        let f = try fixture()
        // 365 x (180 KB transcript + 512 KB request/response). Random job bodies are
        // deliberately harder to compress than the estimated text-heavy real workload.
        for day in 0..<365 {
            try f.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(?,?)", arguments: [day+1, day*86400])
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?, 'Apple')", arguments: [day+1,day*86400,day*86400+3600,String(repeating: "A fixture conversation about the work and the day. ", count: 3600)])
                try db.execute(sql: "INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at,request_body,response_body) VALUES(?,?,'day',?,0,'new','live','fixture','fixture','low',1,1,0,0,randomblob(262144),randomblob(262144))", arguments: ["fixture-\(day)","fixture-\(day)","day-\(day)"])
            }
        }
        await complete(f)
        let measured = try XCTUnwrap(f.value("SELECT compressed_size FROM snapshot_a7 WHERE copied_seq IS NOT NULL") as Int64?)
        XCTAssertLessThan(measured, 500*1024*1024)
        print("A7 fixture year compressed bytes: \(measured)")
        // The measurement note goes to build/ beside the sources when they are on this machine.
        // Xcode Cloud runs tests on a machine without the checkout, so it falls back to the temp folder.
        let report = "365 days; transcript 180 KB/day; high-entropy job bodies 512 KiB/day; compressed bytes: \(measured)\n"
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build")
        do {
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try report.write(to: build.appendingPathComponent("a7-fixture-year.txt"), atomically: true, encoding: .utf8)
        } catch {
            try report.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("a7-fixture-year.txt"), atomically: true, encoding: .utf8)
        }
    }
    func testPruningKeepsTheNewerWitnessWhenAnOldObjectWasOnlyJustDiscovered() {
        let d = SnapshotBackup.day
        let entries = [
            SnapshotRetentionEntry(key:"interim-one",size:1,upper:d,lower:d,interim:true),
            SnapshotRetentionEntry(key:"interim-two",size:1,upper:2*d,lower:2*d,interim:true),
            SnapshotRetentionEntry(key:"old-discovered-later",size:1,upper:10*d,lower:nil,interim:false)
        ]
        let deletes = SnapshotBackup.deletions(entries,serverTime:50*d)
        XCTAssertTrue(deletes.contains("interim-one"))
        XCTAssertFalse(deletes.contains("interim-two"))
    }
    func testOfflineAndQuotaKeepSnapshotDueAndStagedUntilVerified() async throws {
        let f = try fixture(); f.queue.policy.wifi = false
        try f.queue.write { try $0.execute(sql: "UPDATE profile SET upload_on_cellular=0 WHERE id=1") }
        await f.queue.tick()
        XCTAssertEqual(f.remote.uploads,0)
        XCTAssertEqual(try f.value("SELECT snapshot_seq FROM profile") as Int64?,0)
        f.queue.policy.wifi = true; f.remote.uploadError = ArchiveBackendError.refused(507,"quota")
        await f.queue.tick()
        XCTAssertEqual(f.queue.progress.status,.full)
        let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
        XCTAssertEqual(row.state,"staged")
        XCTAssertTrue(FileManager.default.fileExists(atPath:f.queue.file(row).path))
        XCTAssertEqual(try f.value("SELECT snapshot_seq FROM profile") as Int64?,0)
        f.remote.uploadError = nil
        await f.queue.backUpNow(); await f.queue.tick()
        XCTAssertEqual(try f.queue.rows("kind='db' AND state='verified'").count,1)
    }
    func testNewestAndMonthlyChoiceMatchRestoreKeyOrderRatherThanDiscoveryOrder() {
        let now: Int64 = 1_769_904_000_000 // 2026-02-01
        let d = SnapshotBackup.day
        let old = SnapshotRetentionEntry(key:"db/2024/01/20240101T000000Z-old.rcdb",size:1,upper:now-36*d,lower:nil,interim:false)
        let earlyDecember = SnapshotRetentionEntry(key:"db/2025/12/20251201T000000Z-early.rcdb",size:1,upper:now-37*d,lower:nil,interim:false)
        let lateDecember = SnapshotRetentionEntry(key:"db/2025/12/20251230T000000Z-late.rcdb",size:1,upper:now-38*d,lower:nil,interim:false)
        let newest = SnapshotRetentionEntry(key:"db/2026/01/20260101T000000Z-newest.rcdb",size:1,upper:now-39*d,lower:nil,interim:false)
        XCTAssertEqual(SnapshotBackup.deletions([old,earlyDecember,lateDecember,newest],serverTime:now),[old.key,earlyDecember.key])
    }
    func testOldObjectDiscoveredTodayCannotProveTodaysAnchor() async throws {
        let f = try fixture()
        let key = "db/2000/01/20000101T000000Z-discovered.rcdb"
        f.remote.objects[key] = Data("an old object".utf8)
        f.remote.stored[key] = (f.clock-100*SnapshotBackup.day,true)
        f.queue.policy.wifi = false
        await f.queue.tick() // Observe yesterday's object, without sending today's snapshot.
        f.clock += 60_000; f.queue.policy.wifi = true
        await complete(f)
        let row = try XCTUnwrap(f.queue.rows("kind='db' AND state='verified'").first)
        XCTAssertEqual(try f.value("SELECT interim FROM snapshot_a7 WHERE copied_seq IS NOT NULL") as Int?,0)
        XCTAssertEqual(f.remote.stored[row.objectKey]?.anchor,true)
        f.clock += 3*SnapshotBackup.day
        await f.queue.backUpNow(); await f.queue.tick()
        XCTAssertNotNil(f.remote.objects[row.objectKey])
        XCTAssertTrue(f.remote.refusedLocks.isEmpty)
    }
    /// Snapshot `recordCopy` and `willSend` must queue their writes off the main thread
    /// without blocking while another writer holds the lock, while still persisting all snapshot state.
    func testSnapshotStagingWritesStayOffTheMainThreadAndDoNotBlockHeldWriter() async throws {
        let onMain = StatementThreads()
        let f = try Fixture(onStatement: { @Sendable sql in if Thread.isMainThread { onMain.add(sql) } })
        f.remote.serverClock = { [weak f] in f?.clock ?? 0 }; f.remote.enforceLocks = true
        try f.reopen(snapshots: true)

        let recordHold = WriterHold(), sendHold = WriterHold()
        let recordQueued = expectation(description: "recordCopy write queued behind held writer")
        let sendQueued = expectation(description: "willSend write queued behind held writer")
        defer { recordHold.release(); sendHold.release() }

        f.queue.snapshots.beforeRecordCopy = {
            f.queue.snapshots.beforeRecordCopy = nil
            await recordHold.acquire(on: f.db.queue)
        }
        f.queue.snapshots.onRecordCopyQueued = {
            f.queue.snapshots.onRecordCopyQueued = nil
            recordQueued.fulfill()
        }
        f.queue.snapshots.beforeWillSend = {
            f.queue.snapshots.beforeWillSend = nil
            await sendHold.acquire(on: f.db.queue)
        }
        f.queue.snapshots.onWillSendQueued = {
            f.queue.snapshots.onWillSendQueued = nil
            sendQueued.fulfill()
        }

        let tick = Task { @MainActor in await f.queue.tick() }

        await fulfillment(of: [recordQueued], timeout: 5)
        XCTAssertTrue(recordHold.isHeld, "Main actor must not block while recordCopy waits for the writer lock")
        recordHold.release()

        await fulfillment(of: [sendQueued], timeout: 5)
        XCTAssertTrue(sendHold.isHeld, "Main actor must not block while willSend waits for the writer lock")
        sendHold.release()

        await tick.value
        let stagingPrefixes = ["INSERT INTO snapshot_a7", "UPDATE snapshot_a7 SET put_lower="]
        let blocking = onMain.statements.filter { sql in stagingPrefixes.contains { sql.hasPrefix($0) } }
        XCTAssertEqual(blocking, [])
        XCTAssertEqual(f.remote.uploads, 1)
        let copiedSeq: Int64? = try f.value("SELECT copied_seq FROM snapshot_a7")
        let putLower: Int64? = try f.value("SELECT put_lower FROM snapshot_a7")
        XCTAssertNotNil(copiedSeq)
        XCTAssertNotNil(putLower)

        await f.queue.tick()
        let verified = try f.queue.rows("kind='db' AND state='verified'")
        XCTAssertEqual(verified.count, 1)
    }
    /// Cancelling a background snapshot tick after `recordCopy` or `willSend` has already queued its
    /// write behind a held writer must stop cleanly without leaking temp files or starting an upload.
    func testCancellationWhileRecordCopyOrWillSendWaitsStopsCleanlyWithoutStaleFiles() async throws {
        // Case 1: cancel after `recordCopy` write is queued
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "recordCopy queued")
            defer { hold.release() }
            f.queue.snapshots.beforeRecordCopy = {
                f.queue.snapshots.beforeRecordCopy = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onRecordCopyQueued = {
                f.queue.snapshots.onRecordCopyQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            tick.cancel()
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            XCTAssertEqual(f.queue.progress.status, .ready)
            let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
            XCTAssertEqual(row.state, "pending")
            XCTAssertEqual(row.attempts, 0)
            XCTAssertNil(row.nextAttempt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.tmp.sqlite").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.a4.lzfse").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.file(row).path))

            await complete(f)
            let verified = try f.queue.rows("kind='db' AND state='verified'")
            XCTAssertEqual(verified.count, 1)
        }

        // Case 2: cancel after `willSend` write is queued (valid staged ciphertext remains retryable)
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "willSend queued")
            defer { hold.release() }
            f.queue.snapshots.beforeWillSend = {
                f.queue.snapshots.beforeWillSend = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onWillSendQueued = {
                f.queue.snapshots.onWillSendQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            tick.cancel()
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            XCTAssertEqual(f.queue.progress.status, .ready)
            let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
            XCTAssertEqual(row.state, "staged")
            XCTAssertEqual(row.attempts, 0)
            XCTAssertNil(row.nextAttempt)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.queue.file(row).path))

            await complete(f)
            let verified = try f.queue.rows("kind='db' AND state='verified'")
            XCTAssertEqual(verified.count, 1)
        }
    }
    /// Sign-out, account switch, or erase while a queued `recordCopy` or `willSend` awaits the writer
    /// must never seal a stale snapshot after erase, leak compressed plaintext, or upload for the old account.
    func testAccountChangeOrEraseDuringRecordCopyOrWillSendLeavesNoStaleSnapshotOrUpload() async throws {
        // Case 1: erase removes outbox and clears session while `recordCopy` is queued
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "recordCopy queued before erase")
            defer { hold.release() }
            f.queue.snapshots.beforeRecordCopy = {
                f.queue.snapshots.beforeRecordCopy = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onRecordCopyQueued = {
                f.queue.snapshots.onRecordCopyQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            f.session = nil
            try FileManager.default.removeItem(at: f.queue.outbox)
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            XCTAssertEqual(f.queue.progress.status, .signedOut)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.path),
                           "Resuming after erase must not recreate outbox or seal a stale snapshot")
            let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
            XCTAssertEqual(row.state, "pending")
        }

        // Case 2: sign-out without erasing outbox while `recordCopy` is queued cleans up compressed source
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "recordCopy queued before sign-out")
            defer { hold.release() }
            f.queue.snapshots.beforeRecordCopy = {
                f.queue.snapshots.beforeRecordCopy = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onRecordCopyQueued = {
                f.queue.snapshots.onRecordCopyQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            f.session = nil
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            XCTAssertEqual(f.queue.progress.status, .signedOut)
            let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
            XCTAssertEqual(row.state, "pending")
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.a4.lzfse").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.file(row).path))
        }

        // Case 3: account switch while `willSend` is queued must not upload or advance row state
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "willSend queued before switch")
            defer { hold.release() }
            f.queue.snapshots.beforeWillSend = {
                f.queue.snapshots.beforeWillSend = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onWillSendQueued = {
                f.queue.snapshots.onWillSendQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            f.session = AccountSession(token: "other", accountID: "other-account", appleUser: "other-apple", created: false)
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
            XCTAssertEqual(row.state, "staged")
            XCTAssertEqual(row.attempts, 0)
        }
    }
    /// A same-account, same-epoch transfer reset (`ArchiveRestore.resetDeviceState`) deletes unverified
    /// DB rows and `snapshot_a7` without changing session, key, epoch, or `forget_clock`. Queued
    /// `recordCopy`/`willSend` writes and the Forget send gate must never recreate orphan metadata or PUT it.
    func testSameEpochTransferResetWhileQueuedLeavesNoOrphanMetadataOrStalePut() async throws {
        // Case 1: same-epoch reset commits on the writer right before an already-queued `recordCopy`
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "recordCopy queued behind transfer reset")
            defer { hold.release() }
            f.queue.snapshots.beforeRecordCopy = {
                f.queue.snapshots.beforeRecordCopy = nil
                await hold.acquire(on: f.db.queue) { db in
                    try db.execute(sql: "DELETE FROM snapshot_a7")
                    try db.execute(sql: "DELETE FROM archive_delete")
                    try db.execute(sql: "DELETE FROM archive_object WHERE kind!='audio' AND state!='verified'")
                }
            }
            f.queue.snapshots.onRecordCopyQueued = {
                f.queue.snapshots.onRecordCopyQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            let metaCount: Int? = try f.value("SELECT count(*) FROM snapshot_a7")
            XCTAssertEqual(metaCount, 0, "Queued recordCopy must not recreate orphan snapshot_a7 metadata")
            let dbRows = try f.queue.rows("kind='db'")
            XCTAssertTrue(dbRows.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.a4.lzfse").path))
            let rcaFiles = try FileManager.default.contentsOfDirectory(at: f.queue.outbox, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "rca" }
            XCTAssertTrue(rcaFiles.isEmpty)
        }

        // Case 2: same-epoch reset commits on the writer right before an already-queued `willSend`
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "willSend queued behind transfer reset")
            defer { hold.release() }
            f.queue.snapshots.beforeWillSend = {
                f.queue.snapshots.beforeWillSend = nil
                await hold.acquire(on: f.db.queue) { db in
                    try db.execute(sql: "DELETE FROM snapshot_a7")
                    try db.execute(sql: "DELETE FROM archive_delete")
                    try db.execute(sql: "DELETE FROM archive_object WHERE kind!='audio' AND state!='verified'")
                }
            }
            f.queue.snapshots.onWillSendQueued = {
                f.queue.snapshots.onWillSendQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            let staged = try XCTUnwrap(f.queue.rows("kind='db' AND state='staged'").first)
            let stagedFile = f.queue.file(staged)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFile.path))
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            let metaCount: Int? = try f.value("SELECT count(*) FROM snapshot_a7")
            XCTAssertEqual(metaCount, 0)
            let dbRows = try f.queue.rows("kind='db'")
            XCTAssertTrue(dbRows.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFile.path))
        }

        // Case 3: real `ArchiveRestore.resetDeviceState` runs right after `willSend`, before Forget gate
        do {
            let f = try fixture()
            let suiteName = "snapshot-reset-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            var stagedFile: URL?
            let session = try XCTUnwrap(f.session)
            f.queue.beforeSend = {
                f.queue.beforeSend = {}
                if let row = try f.queue.rows("kind='db' AND state='staged'").first {
                    stagedFile = f.queue.file(row)
                }
                try ArchiveRestore.resetDeviceState(
                    f.db,
                    session: session,
                    key: f.stored,
                    master: f.master,
                    epoch: "epoch-one",
                    now: f.clock,
                    clearAudioPaths: false,
                    defaults: defaults
                )
            }
            await f.queue.tick()

            XCTAssertEqual(f.remote.uploads, 0, "Forget send gate must require a live staged->uploading transition")
            let metaCount: Int? = try f.value("SELECT count(*) FROM snapshot_a7")
            XCTAssertEqual(metaCount, 0)
            let dbRows = try f.queue.rows("kind='db'")
            XCTAssertTrue(dbRows.isEmpty)
            let file = try XCTUnwrap(stagedFile)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }
    /// An epoch rotation while `recordCopy` or `willSend` is queued must abort the stale upload,
    /// retire the old unsent snapshot on reseed, and never reuse its ciphertext on normal ticks after reseed.
    func testEpochRotationDuringRecordCopyOrWillSendRetiresOldSnapshotThroughNormalTick() async throws {
        // Case 1: epoch rotates while `recordCopy` is queued
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "recordCopy queued before rotation")
            defer { hold.release() }
            f.queue.snapshots.beforeRecordCopy = {
                f.queue.snapshots.beforeRecordCopy = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onRecordCopyQueued = {
                f.queue.snapshots.onRecordCopyQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            f.remote.epoch = "epoch-two"
            _ = try await f.backend.state()
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            let row = try XCTUnwrap(f.queue.rows("kind='db'").first)
            XCTAssertEqual(row.state, "pending")
            XCTAssertEqual(row.attempts, 0)
            XCTAssertNil(row.nextAttempt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.a4.lzfse").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.file(row).path))
        }

        // Case 2: epoch rotates while `willSend` is queued; reseed retires old snapshot and first normal
        // tick + first normal backup after reseed never reuse or upload the pre-rotation ciphertext.
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "willSend queued before rotation")
            defer { hold.release() }
            f.queue.snapshots.beforeWillSend = {
                f.queue.snapshots.beforeWillSend = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onWillSendQueued = {
                f.queue.snapshots.onWillSendQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            f.remote.epoch = "epoch-two"
            _ = try await f.backend.state()
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            let oldRow = try XCTUnwrap(f.queue.rows("kind='db'").first)
            let oldKey = oldRow.objectKey
            let oldFile = f.queue.file(oldRow)
            XCTAssertEqual(oldRow.state, "staged")
            XCTAssertEqual(oldRow.attempts, 0)

            // Complete reseed under epoch-two.
            await f.queue.tick()
            await f.queue.tick()
            await f.queue.tick()
            XCTAssertNil(f.queue.progress.reseedEpoch)
            let storedEpoch: String? = try f.value("SELECT server_epoch FROM profile")
            XCTAssertEqual(storedEpoch, "epoch-two")
            let retired = try XCTUnwrap(f.queue.rows("object_key=?", arguments: [oldKey]).first)
            XCTAssertEqual(retired.state, "failed")
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
            XCTAssertNil(f.remote.objects[oldKey])

            // First ordinary tick after reseed: nothing dirty, old snapshot must not become eligible or upload.
            let uploadsAfterReseed = f.remote.uploads
            await f.queue.tick()
            XCTAssertEqual(f.remote.uploads, uploadsAfterReseed)
            XCTAssertNil(f.remote.objects[oldKey])

            // First ordinary backup after reseed: fresh epoch-two snapshot stages, uploads, and verifies.
            f.clock += SnapshotBackup.day / 4
            try f.queue.write { try $0.execute(sql: "UPDATE profile SET display_name='Post-reseed update'") }
            await complete(f)
            XCTAssertNil(f.remote.objects[oldKey])
            let verified = try f.queue.rows("kind='db' AND state='verified'")
            XCTAssertEqual(verified.count, 2)
            for row in verified {
                let rowEpoch: String? = try await f.db.queue.read {
                    try String.fetchOne($0, sql: "SELECT epoch FROM snapshot_a7 WHERE object_key=?", arguments: [row.objectKey])
                }
                XCTAssertEqual(rowEpoch, "epoch-two")
            }
        }
    }
    /// Forget committing on the writer lock right before an already-queued `willSend` must still
    /// invalidate the staged snapshot in the Forget send transaction, delete the stale ciphertext,
    /// and restage cleanly on the next tick.
    func testForgetWhileWillSendWaitsOnHeldWriterPreservesSendTransactionAndRestagesCleanly() async throws {
        let f = try fixture()
        try f.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,1)")
            try db.execute(
                sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1,2,'forgotten-amber-marker','Apple')"
            )
        }
        let hold = WriterHold()
        let queued = expectation(description: "willSend queued behind Forget")
        defer { hold.release() }
        f.queue.snapshots.beforeWillSend = {
            f.queue.snapshots.beforeWillSend = nil
            await hold.acquire(on: f.db.queue) { db in
                try db.execute(sql: "UPDATE transcript_chunk SET text='' WHERE segment_id=1")
                try db.execute(sql: "UPDATE forget_clock SET value=value+1 WHERE id=1")
            }
        }
        f.queue.snapshots.onWillSendQueued = {
            f.queue.snapshots.onWillSendQueued = nil
            queued.fulfill()
        }
        let tick = Task { @MainActor in await f.queue.tick() }
        await fulfillment(of: [queued], timeout: 5)
        XCTAssertTrue(hold.isHeld)
        hold.release()
        await tick.value

        XCTAssertEqual(f.remote.uploads, 0)
        let pending = try XCTUnwrap(f.queue.rows("kind='db'").first)
        XCTAssertEqual(pending.state, "pending")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.file(pending).path))

        await complete(f)
        let verified = try XCTUnwrap(f.queue.rows("kind='db' AND state='verified'").first)
        let bytes = try opened(verified, f)
        XCTAssertNil(bytes.range(of: Data("forgotten-amber-marker".utf8)))
    }
    /// DB staging checks must not regress unrelated upload paths: an R2 audio `.alreadyExists` after a
    /// Linode epoch rotation still verifies, and a backend `CancellationError` after `uploading` retries.
    func testLinodeEpochChangeDoesNotStrandR2AudioAlreadyExistsOrBackendCancellation() async throws {
        // Case 1: R2 audio PUT returns .alreadyExists after Linode epoch rotates
        do {
            let f = try fixture(), audio = A7AudioBackend()
            try f.reopen(snapshots: false, audio: audio)
            let audioURL = f.root.appendingPathComponent("sealed-already.opuslog")
            try Data("sealed audio".utf8).write(to: audioURL)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(f.clock - 7_200_000) / 1000)],
                ofItemAtPath: audioURL.path
            )
            try f.queue.write { db in
                try db.execute(sql: "UPDATE profile SET audio_store='r2'")
                try db.execute(sql: "INSERT INTO segment(id,uid,start_time,audio_path) VALUES(1,'audio-already',1,'sealed-already.opuslog')")
            }
            audio.onPut = { _ in
                f.remote.epoch = "epoch-two"
                _ = try await f.backend.state()
                return .alreadyExists
            }
            await f.queue.tick()
            let rows = try f.queue.rows("kind='audio'")
            XCTAssertEqual(rows.map(\.state), ["verified"])
        }

        // Case 2: R2 audio PUT throws CancellationError after transitioning to `uploading`
        do {
            let f = try fixture(), audio = A7AudioBackend()
            try f.reopen(snapshots: false, audio: audio)
            let audioURL = f.root.appendingPathComponent("sealed-cancel.opuslog")
            try Data("sealed audio".utf8).write(to: audioURL)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(f.clock - 7_200_000) / 1000)],
                ofItemAtPath: audioURL.path
            )
            try f.queue.write { db in
                try db.execute(sql: "UPDATE profile SET audio_store='r2'")
                try db.execute(sql: "INSERT INTO segment(id,uid,start_time,audio_path) VALUES(1,'audio-cancel',1,'sealed-cancel.opuslog')")
            }
            audio.onPut = { _ in throw CancellationError() }
            await f.queue.tick()
            let row = try XCTUnwrap(f.queue.rows("kind='audio'").first)
            XCTAssertEqual(row.state, "staged")
            XCTAssertEqual(row.attempts, 1)
            XCTAssertNotNil(row.nextAttempt)
        }
    }
    /// A live transfer to epoch C while the running queue holds an in-memory reseed for epoch B
    /// (with stored `server_epoch` already set to C) must clear the stale reseed and back up cleanly on C.
    func testTransferToNewEpochClearsStaleInMemoryReseedAndBacksUpCleanly() async throws {
        let f = try fixture()
        let suiteName = "snapshot-reseed-transfer-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        await complete(f)
        f.remote.epoch = "epoch-two"
        await f.queue.tick()
        XCTAssertEqual(f.queue.progress.reseedEpoch, "epoch-two")
        let staleReseedKey = try XCTUnwrap(f.queue.progress.snapshotKey)
        let beforeTransferEpoch: String? = try f.value("SELECT server_epoch FROM profile")
        XCTAssertEqual(beforeTransferEpoch, "epoch-one")

        let session = try XCTUnwrap(f.session)
        try ArchiveRestore.resetDeviceState(
            f.db,
            session: session,
            key: f.stored,
            master: f.master,
            epoch: "epoch-three",
            now: f.clock,
            clearAudioPaths: false,
            defaults: defaults
        )
        f.remote.epoch = "epoch-three"
        f.clock += SnapshotBackup.day / 4
        try f.queue.write { try $0.execute(sql: "UPDATE profile SET display_name='Transferred to C'") }

        await complete(f)
        XCTAssertNil(f.queue.progress.reseedEpoch)
        let storedEpoch: String? = try f.value("SELECT server_epoch FROM profile")
        XCTAssertEqual(storedEpoch, "epoch-three")
        let staleRows = try f.queue.rows("object_key=?", arguments: [staleReseedKey])
        XCTAssertTrue(staleRows.isEmpty)
        XCTAssertNil(f.remote.objects[staleReseedKey])
        let verifiedOnC = try await f.db.queue.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT object_key FROM snapshot_a7 WHERE epoch='epoch-three' AND copied_seq IS NOT NULL AND seen_upper IS NOT NULL"
            )
        }
        XCTAssertEqual(verifiedOnC.count, 1)
        XCTAssertNotNil(f.remote.objects[verifiedOnC[0]])
    }
    /// If a transfer reset deletes the staged snapshot row while `willSend` is queued AND the task is
    /// canceled before returning, the canceled exit must remove the orphaned ciphertext, while a normal
    /// cancellation on a live staged row preserves its ciphertext for retry.
    func testCanceledWillSendRemovesOrphanAfterTransferResetWithoutDeletingLiveStagedFile() async throws {
        // Case 1: transfer reset + cancellation while `willSend` is queued removes the orphaned file
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "willSend queued behind reset before cancel")
            defer { hold.release() }
            f.queue.snapshots.beforeWillSend = {
                f.queue.snapshots.beforeWillSend = nil
                await hold.acquire(on: f.db.queue) { db in
                    try db.execute(sql: "DELETE FROM snapshot_a7")
                    try db.execute(sql: "DELETE FROM archive_delete")
                    try db.execute(sql: "DELETE FROM archive_object WHERE kind!='audio' AND state!='verified'")
                }
            }
            f.queue.snapshots.onWillSendQueued = {
                f.queue.snapshots.onWillSendQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            let staged = try XCTUnwrap(f.queue.rows("kind='db' AND state='staged'").first)
            let stagedFile = f.queue.file(staged)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFile.path))
            tick.cancel()
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            let dbRows = try f.queue.rows("kind='db'")
            XCTAssertTrue(dbRows.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFile.path),
                           "Canceled willSend must clean up ciphertext once SQLite confirms no row owns it")
        }

        // Case 2: cancellation while `willSend` is queued on a live staged row preserves the file for retry
        do {
            let f = try fixture()
            let hold = WriterHold()
            let queued = expectation(description: "willSend queued on live row before cancel")
            defer { hold.release() }
            f.queue.snapshots.beforeWillSend = {
                f.queue.snapshots.beforeWillSend = nil
                await hold.acquire(on: f.db.queue)
            }
            f.queue.snapshots.onWillSendQueued = {
                f.queue.snapshots.onWillSendQueued = nil
                queued.fulfill()
            }
            let tick = Task { @MainActor in await f.queue.tick() }
            await fulfillment(of: [queued], timeout: 5)
            XCTAssertTrue(hold.isHeld)
            let staged = try XCTUnwrap(f.queue.rows("kind='db' AND state='staged'").first)
            let stagedFile = f.queue.file(staged)
            tick.cancel()
            hold.release()
            await tick.value

            XCTAssertEqual(f.remote.uploads, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFile.path))
            await complete(f)
            let verified = try f.queue.rows("kind='db' AND state='verified'")
            XCTAssertEqual(verified.count, 1)
        }
    }
    /// Back Up Now must ignore deliberate `epoch-superseded` DB retirement while the replacement reseed
    /// snapshot progresses and succeeds, without masking real `digest-mismatch` verification failures.
    func testManualOutcomeIgnoresEpochSupersededRetirementWhilePreservingDigestFailure() async throws {
        // Case 1: tracked DB snapshot retired as `epoch-superseded` does not fail Back Up Now
        do {
            let f = try fixture()
            f.remote.uploadError = URLError(.networkConnectionLost)
            await f.queue.tick()
            f.remote.uploadError = nil
            f.clock += 60_000

            var tracked = Set<Int64>()
            let stagedRow = try XCTUnwrap(f.queue.rows("kind='db' AND state='staged'").first)
            XCTAssertNil(f.queue.manualOutcome(since: 0, tracked: &tracked))
            XCTAssertTrue(tracked.contains(stagedRow.id))

            // Rotate epoch: old row is retired as `epoch-superseded` and reseed creates its replacement.
            f.remote.epoch = "epoch-two"
            await f.queue.tick()
            let retired = try XCTUnwrap(f.queue.rows("id=?", arguments: [stagedRow.id]).first)
            XCTAssertEqual(retired.state, "failed")
            XCTAssertNil(f.queue.manualOutcome(since: 0, tracked: &tracked),
                         "Deliberate epoch-superseded retirement must not report verificationFailed")

            // Replacement reseed snapshot uploads and verifies cleanly.
            await f.queue.tick()
            await f.queue.tick()
            let verified = try XCTUnwrap(f.queue.snapshots.lastVerified)
            XCTAssertEqual(f.queue.manualOutcome(since: 0, tracked: &tracked), .succeeded(at: verified))
        }

        // Case 2: genuine `digest-mismatch` failure still reports `.verificationFailed` even if status is ready
        do {
            let f = try fixture()
            await complete(f)
            try f.queue.write { db in
                try db.execute(
                    sql: "INSERT INTO archive_object(kind,object_key,key_id,created_at,store,state,last_error) VALUES('db','db/2026/01/mismatch.rcdb',1,?,'linode','failed','digest-mismatch')",
                    arguments: [f.clock]
                )
            }
            var tracked = Set<Int64>()
            XCTAssertEqual(
                f.queue.manualOutcome(since: 0, tracked: &tracked),
                .failed(ManualBackupResult.message(status: .verificationFailed))
            )
        }
    }
}

/// Holds the GRDB writer lock until `release()` is called, returning as soon as the writer enters the lock.
/// The 5 s wait bound makes a synchronous regression fail its assertion instead of deadlocking the suite.
private final class WriterHold: @unchecked Sendable {
    private let releaseGate = DispatchSemaphore(value: 0)
    private let finishedGate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var released = false
    var isHeld: Bool { finishedGate.wait(timeout: .now()) == .timedOut }
    func acquire(on writer: any DatabaseWriter, body: (@Sendable (Database) throws -> Void)? = nil) async {
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            writer.asyncWriteWithoutTransaction { db in
                entered.resume()
                _ = self.releaseGate.wait(timeout: .now() + .seconds(5))
                if let body { try? db.inTransaction { try body(db); return .commit } }
                self.finishedGate.signal()
            }
        }
    }
    func release() {
        lock.lock()
        let shouldSignal = !released
        released = true
        lock.unlock()
        if shouldSignal { releaseGate.signal() }
    }
    deinit { release() }
}

@MainActor private final class A7AudioBackend: ArchiveBackend {
    let kind = StoreKind.r2
    let events = AsyncStream<BackendEvent> { _ in }
    var puts: [String] = []
    var onPut: (@MainActor (String) async throws -> PutOutcome)?
    func status() async -> StoreStatus { .ready }
    func put(objectKey: String, file: URL, digest: ObjectDigest, keyID: Data) async throws -> PutOutcome {
        puts.append(objectKey)
        if let onPut { return try await onPut(objectKey) }
        return .alreadyExists
    }
    func verify(objectKey: String, expected: ObjectDigest) async throws -> VerifyOutcome { .match }
    func get(objectKey: String, into tmp: URL) async throws -> ObjectDigest { throw ArchiveBackendError.unavailable }
    func list(prefix: String, after: String?, order: ListOrder) async throws -> (items: [(key: String, size: Int64)], next: String?) { ([],nil) }
    func delete(objectKey: String) async throws -> Bool { false }
    func reconcile(inFlight: [ArchiveObjectRow]) async throws {}
}
/// Statements the database ran on the main thread, recorded from its trace callback.
private final class StatementThreads: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    func add(_ sql: String) { lock.lock(); recorded.append(sql); lock.unlock() }
    var statements: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
}

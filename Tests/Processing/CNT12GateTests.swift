import XCTest
import GRDB
@testable import Recap

extension CNT12Tests {
    func test8GateIgnoresBackoffStoppedAndUnrelatedBuildingWork() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        let job = try replacement(f,id)
        // A future retry is not upgrade activity now.
        let future = try f.database.queue.read { try TranscriptionUpgradeQueue.recoveryActive($0,conversation:id,now:f.now,aim:.engine(cloud)) }
        XCTAssertFalse(future)
        // A building run on audio outside this conversation must not hold it.
        let lo = t0+3_600_000
        try f.chunk("Another conversation",lo,lo+60_000,segment:4)
        try f.write { db in
            try db.execute(sql:"UPDATE segment SET start_time=?,end_time=?,audio_path='other' WHERE id=4",arguments:[Double(lo)/1000,Double(lo+60_000)/1000])
            try db.execute(sql:"INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed) VALUES(4,3000,0,1)")
            try TranscriptionRetry.write(db,segment:2,engine:cloud.checkpointKey,state:.init(attempts:3,lastAt:0,failures:3,refusals:3))
        }
        _ = try f.repository.beginReplacement(segment:4,provenance:cloud,now:f.now)
        XCTAssertNotNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
    }
    func test9LegacyDueRetryUsesTheWorkersFailedRunFallback() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        try f.write { db in
            try db.execute(sql:"DELETE FROM setting WHERE key=?",arguments:[TranscriptionRetry.key(segment:2,engine:cloud.checkpointKey)])
        }
        f.now += 3_600_000
        XCTAssertNil(try f.queue.prepare(jobID:replacement(f,id).id,gate:{ true }), "The worker treats its stored failed run as a due retry, even before a COST1 setting exists")
    }

    func test10RecoveryHoldSchedulesRecheckAndExpiresWithoutNetwork() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        f.now += 3_600_000
        let job = try replacement(f,id)
        XCTAssertNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
        let held = try XCTUnwrap(f.desired(id).first { $0.id == job.id })
        XCTAssertEqual(held.nextAttemptAt, f.now + TranscriptionUpgradeQueue.recoveryHoldDuration)

        // No transcription worker runs (the no-network/blocked-route case). The processing
        // queue's scheduled wake must release the bounded hold by itself.
        f.now = held.nextAttemptAt
        XCTAssertNotNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
    }

    func test13RecoveryHoldDoesNotOverwriteJobErrorMarks() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        f.now += 3_600_000
        let job = try replacement(f,id)
        try f.write { try $0.execute(sql: "UPDATE job SET error='released;routing=2' WHERE id=?", arguments: [job.id]) }

        XCTAssertNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
        XCTAssertEqual(try f.value("SELECT error FROM job WHERE id=?", [job.id]) as String?, "released;routing=2")
        XCTAssertEqual(try f.value("SELECT value FROM setting WHERE key=?", ["cnt12.recovery_hold.\(job.id)"]) as String?, "holding")
    }

    func test14ReleasedRecoveryHoldNeverRenews() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        f.now += 3_600_000
        let job = try replacement(f,id)
        XCTAssertNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
        try f.write { db in
            try db.execute(sql: "UPDATE setting SET value='released' WHERE key=?", arguments: ["cnt12.recovery_hold.\(job.id)"])
            try db.execute(sql: "UPDATE job SET next_attempt_at=0 WHERE id=?", arguments: [job.id])
        }

        XCTAssertNotNil(try f.queue.prepare(jobID:job.id,gate:{ true }), "active recovery must not renew a released hold")
        XCTAssertNil(try f.value("SELECT value FROM setting WHERE key=?", ["cnt12.recovery_hold.\(job.id)"]) as String?,
            "the released marker is consumed when the attempt starts")
    }

    func test15RecoveryHoldUsesLastBuildingProgress() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        let initial = f.now
        let building = try f.repository.beginReplacement(segment:2,provenance:cloud,now:initial)
        f.now = initial + TranscriptionUpgradeQueue.recoveryHoldDuration + 60_000
        let progress = f.now - 30_000
        try f.write { try $0.execute(sql: "UPDATE transcript_run SET started_at=? WHERE id=?", arguments: [progress,building.buildingRunID]) }
        let job = try replacement(f,id)

        XCTAssertNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
        XCTAssertEqual(try XCTUnwrap(f.desired(id).first { $0.id == job.id }).nextAttemptAt,
            progress + TranscriptionUpgradeQueue.recoveryHoldDuration)
    }

    func test16StaleBuildingRunFallsThroughToDueRetryHold() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        let building = try f.repository.beginReplacement(segment:2,provenance:cloud,now:f.now)
        f.now += 3_600_000
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_run SET started_at=? WHERE id=?",
                arguments: [f.now - 3_600_000,building.buildingRunID])
        }
        let job = try replacement(f,id)

        XCTAssertNil(try f.queue.prepare(jobID:job.id,gate:{ true }))
        XCTAssertEqual(try XCTUnwrap(f.desired(id).first { $0.id == job.id }).nextAttemptAt,
            f.now + TranscriptionUpgradeQueue.recoveryHoldDuration,
            "the stale building row must not hide the due retry's fresh hold")
    }

    func test17RecoveryHoldMarkersAreRemovedOnSendAndSupersede() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        f.now += 3_600_000
        let sent = try replacement(f,id)
        XCTAssertNil(try f.queue.prepare(jobID:sent.id,gate:{ true }))
        try f.write { db in
            try db.execute(sql: "UPDATE setting SET value='released' WHERE key=?", arguments: ["cnt12.recovery_hold.\(sent.id)"])
            try db.execute(sql: "UPDATE job SET next_attempt_at=0 WHERE id=?", arguments: [sent.id])
        }
        XCTAssertNotNil(try f.queue.prepare(jobID:sent.id,gate:{ true }))
        XCTAssertNil(try f.value("SELECT value FROM setting WHERE key=?", ["cnt12.recovery_hold.\(sent.id)"]) as String?)

        let (other,otherID) = try fixture(failed: [1,2], published: false)
        try recover(other,1)
        other.now += 3_600_000
        let superseded = try replacement(other,otherID)
        XCTAssertNil(try other.queue.prepare(jobID:superseded.id,gate:{ true }))
        try other.write { db in
            try ExtractionJobs.supersedeUnsent(db, where: "id=?", arguments: [superseded.id], now: other.now)
        }
        XCTAssertNil(try other.value("SELECT value FROM setting WHERE key=?", ["cnt12.recovery_hold.\(superseded.id)"]) as String?)
    }

    func test18TransportWakesAtRecoveryHoldDeadline() async throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        f.now += 3_600_000
        let job = try replacement(f,id)
        // A transcript replacement is queued on the batch route, and this transport has no batch
        // worker, so `due()` never offered it and nothing was held or woken. Send it live, as the
        // queue does while the batch route is unusable.
        XCTAssertEqual(job.route, "batch")
        f.queue.batchRouteLive = { _ in true }
        let armed = Flag()
        let finished = Flag()
        let sleeper = P7Gate()
        let http = FakeProcessingHTTP { request, _ in
            (request.url?.host == "openrouter.ai" ? router(extraction(items: [])) : xai(extraction(items: [])), 200, [:])
        }
        let transport = ProcessingTransport(queue:f.queue,http:http,keys:FakeKeys(),pauses:f.pauses,
            isOnDeviceOnly:{ false },now:{ f.now },sleep:{ _ in
                armed.value = true
                await sleeper.wait()
            })

        let run = Task {
            defer { finished.value = true }
            do { try await transport.run() }
            catch { XCTFail("transport run failed: \(error)") }
        }
        defer { run.cancel(); sleeper.open() }
        await p7WaitUntil("recovery-hold wake armed") { armed.value }
        let deadline = try XCTUnwrap(f.desired(id).first { $0.id == job.id }).nextAttemptAt
        XCTAssertTrue(http.uploads.isEmpty)
        f.now = deadline
        sleeper.open()
        await p7WaitUntil("recovery-hold wake upload") { !http.uploads.isEmpty }
        await p7WaitUntil("transport run completion") { finished.value }
        // The first pass armed the deadline. Its completion does not cover the
        // separate pass that woke and uploaded. Let that pass finish using SQLite.
        await transport.idle()
        await transport.stopForAccountDeletion()
        XCTAssertEqual(http.uploads.count,1)
    }
}

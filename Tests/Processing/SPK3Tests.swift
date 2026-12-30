import GRDB
import XCTest
@testable import Recap

/// SPK3: a first recap waits briefly for speaker labels, and an open talk no longer holds the
/// day's summary for hours.
final class SPK3Tests: XCTestCase {
    private func splitReply(at line: Int) throws -> String {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(extraction(items: []).utf8)) as? [String: Any])
        object["looks_like_two"] = true
        object["split_at_line"] = line
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func saveRecap(_ f: QueueFixture, conversation: Int64) throws {
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation])!
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,?,'xai','fixture',1,1,'cloud',?)", arguments: [String(conversation), rev, f.now])
            try db.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,?,?)", arguments: [String(conversation), "{\"title\":\"Morning\",\"gist\":\"Closed talk\"}", rev, db.lastInsertedRowID])
        }
    }

    /// Pendant audio for the fixture's segment 1: transcribed through `transcribed`, diarized through `diarized`.
    private func audio(_ f: QueueFixture, transcribed: Int64, diarized: Int64?) throws {
        try f.write { db in
            try db.execute(sql: "UPDATE segment SET audio_path='audio/spk3.rcap', start_time=? WHERE id=1", arguments: [Double(t0) / 1000])
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) VALUES(1)")
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=1", arguments: [transcribed])
            if let diarized {
                try db.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms) VALUES(1,?) ON CONFLICT(segment_id) DO UPDATE SET through_ms=excluded.through_ms", arguments: [diarized])
            }
        }
    }

    func testFirstRecapWaitsUntilItsAudioIsDiarized() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })

        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }), "speaker labels are not ready")
        let held = try XCTUnwrap(try f.jobs(id).first { $0.id == job.id })
        XCTAssertEqual(held.nextAttemptAt, f.now + SpeakerHold.recheck)
        XCTAssertNil(held.requestBody, "nothing is built while it waits")

        f.now += SpeakerHold.recheck
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }), "diarized: the recap goes out")
    }

    func testHeldRecapAsksForABackgroundRefreshAtItsLimit() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        let refresher = SPK3Refresher()
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now }, refresher: refresher)
        scheduler.refresh()
        let created = try XCTUnwrap(try f.rows("SELECT created_at FROM job WHERE id=?", [job.id]).first?["created_at"] as Int64?)
        XCTAssertEqual(refresher.submitted.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }, [created + SpeakerHold.limit])
    }

    func testHoldEndsAtItsLimit() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        f.now += SpeakerHold.limit
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }), "a stalled pass never costs the recap")
    }

    func testEveryFailedPassHoldsUntilMinimumOfCapAndReadyLimit() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        let created = job.createdAt
        let ready = created + 90 * 60_000
        f.now = ready

        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        let deadline = min(created + SpeakerHold.cap, ready + SpeakerHold.limit)
        f.now = deadline - 1
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }),
                     "failed passes leave the recap waiting until min(created+2h, ready+30min)")
        f.now = deadline
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }),
                        "the hold releases at min(created+2h, ready+30min)")
    }

    func testNoHoldWhereDiarizationDoesNotRun() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: nil)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }))
    }

    func testFailedDiarizationDoesNotHold() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        try f.write { try $0.execute(sql: "UPDATE diarization_progress SET failures=3 WHERE segment_id=1") }
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }))
    }

    /// SPK4: an open talk that shares the audio file keeps the diarization pass away from it
    /// (`SpeakerDiarizationPass.pending`) until it closes.
    @discardableResult
    private func openTalk(_ f: QueueFixture, from start: Int64, to end: Int64) throws -> Int64 {
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-11','open')", arguments: [start, end])
        }
        return try XCTUnwrap(try f.rows("SELECT MAX(id) AS id FROM conversation").first?["id"] as Int64?)
    }

    func testLateClosedRecapWaitsWhileItsAudioCannotBeLabelledAndGoesOutAtTheCap() throws {
        XCTAssertEqual(SpeakerHold.cap, 2 * 60 * 60_000, "the hard cap is two hours after the job was created")
        let f = try QueueFixture()
        // The conversation closes long after its audio (`f.now` is far past t0).
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        try openTalk(f, from: t0 + 90_000, to: t0 + 110_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        let created = job.createdAt

        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }), "the pass cannot reach the audio yet")
        let refresher = SPK3Refresher()
        RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now }, refresher: refresher).refresh()
        XCTAssertEqual(refresher.submitted.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }, [created + SpeakerHold.cap],
                       "a blocked hold wakes the app at its cap, not its limit after the close")

        f.now = created + SpeakerHold.limit + SpeakerHold.recheck
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }), "its limit after the close is not time the pass could label")

        f.now = created + SpeakerHold.cap
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }), "the hold always ends: by the cap the recap goes out without labels")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_hold"), 0)
    }

    func testHoldLimitCountsFromWhenLabellingCanFirstRun() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let other = try openTalk(f, from: t0 + 90_000, to: t0 + 110_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))

        f.now += 30 * 60_000
        try f.write { try $0.execute(sql: "UPDATE conversation SET state='closed' WHERE id=?", arguments: [other]) }
        let freed = f.now
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }), "the file is free: labelling can run, and its limit starts now")
        let held = try XCTUnwrap(try f.jobs(id).first { $0.id == job.id })
        XCTAssertEqual(held.nextAttemptAt, freed + SpeakerHold.recheck)

        f.now = freed + SpeakerHold.limit - 1
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        f.now = freed + SpeakerHold.limit
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }), "its limit the pass could label without labels: the recap goes out")
    }

    func testHoldFirstSeenAndJobLifecycleCleanup() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        f.now += 15 * 60_000

        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        XCTAssertEqual(try f.rows("SELECT ready_at FROM speaker_hold WHERE generation=?", [job.generation]).first?["ready_at"] as Int64?, f.now,
                       "the first time a free file is seen starts the hold")
        try f.write { db in
            try db.execute(sql: "UPDATE speaker_hold SET ready_at=? WHERE generation=?", arguments: [f.now - 1_000, job.generation])
            try db.execute(sql: "UPDATE conversation SET state='open' WHERE id=?", arguments: [id])
        }
        let firstSeen = f.now - 1_000
        f.now += SpeakerHold.recheck
        _ = try f.queue.prepare(jobID: job.id, gate: { true })
        XCTAssertEqual(try f.rows("SELECT ready_at FROM speaker_hold WHERE generation=?", [job.generation]).first?["ready_at"] as Int64?, firstSeen,
                       "sharing the file again does not reset the first free time")

        try f.write { try $0.execute(sql: "UPDATE job SET state='superseded',desired=0 WHERE generation=?", arguments: [job.generation]) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_hold WHERE generation=?", [job.generation]), 0,
                       "replacing the job removes its phone-local hold")
        try f.write { db in
            try db.execute(sql: "INSERT INTO speaker_hold(generation,ready_at) VALUES(?,?)", arguments: [job.generation, f.now])
            try db.execute(sql: "DELETE FROM job WHERE generation=?", arguments: [job.generation])
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_hold WHERE generation=?", [job.generation]), 0,
                       "deleting or forgetting the job removes its phone-local hold")
    }

    // MARK: SPK5: label right after the close, then let the recap go

    func testHeldRecapIsDueAtOnceWhenADiarizationPassLabelledIt() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        XCTAssertTrue(try f.database.queue.read { try SpeakerHold.labellingDue($0, now: f.now) }, "the pass can label the closed talk now")
        XCTAssertEqual(try f.database.queue.write { try SpeakerHold.wake($0, now: f.now) }, 0, "not labelled yet: it keeps waiting")

        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        XCTAssertFalse(try f.database.queue.read { try SpeakerHold.labellingDue($0, now: f.now) })
        XCTAssertEqual(try f.database.queue.write { try SpeakerHold.wake($0, now: f.now) }, 1)
        let woken = try XCTUnwrap(try f.jobs(id).first { $0.id == job.id })
        XCTAssertEqual(woken.nextAttemptAt, f.now, "due now, not at its next look up to its limit away off screen")
        XCTAssertNotNil(try f.queue.prepare(jobID: job.id, gate: { true }))
    }

    func testBlockedOrRetriedRecapsAreNotWoken() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let other = try openTalk(f, from: t0 + 90_000, to: t0 + 110_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        XCTAssertFalse(try f.database.queue.read { try SpeakerHold.labellingDue($0, now: f.now) }, "an open talk shares the file: no pass can label it")
        XCTAssertEqual(try f.database.queue.write { try SpeakerHold.wake($0, now: f.now) }, 0)

        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET state='closed' WHERE id=?", arguments: [other])
            try db.execute(sql: "UPDATE job SET attempts=1 WHERE id=?", arguments: [job.id])
        }
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        let before = try XCTUnwrap(try f.jobs(id).first { $0.id == job.id }).nextAttemptAt
        XCTAssertEqual(try f.database.queue.write { try SpeakerHold.wake($0, now: f.now) }, 0, "a retry keeps its backoff")
        XCTAssertEqual(try XCTUnwrap(try f.jobs(id).first { $0.id == job.id }).nextAttemptAt, before)
    }

    /// The trigger the app runs after every pass: drain, then one diarization pass only when a held recap can be
    /// labelled, then a send when one was let go.
    @MainActor
    func testLabelAfterCloseDiarizesOnlyForAHeldRecapAndSendsIt() async throws {
        let f = try QueueFixture()
        var drains = 0, diarized = 0, sends = 0
        let stamp = f.now
        // Nothing held: the drain runs, diarization does not.
        var ran = await SpeakerHold.labelAfterClose(database: f.database, now: { stamp }, drain: { drains += 1 },
                                                    diarize: { diarized += 1; return true }, send: { sends += 1 })
        XCTAssertFalse(ran); XCTAssertEqual([drains, diarized, sends], [1, 0, 0])

        // The drain closes a talk whose audio the pass skipped while it was open.
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        ran = await SpeakerHold.labelAfterClose(database: f.database, now: { stamp }, drain: { drains += 1 },
                                                diarize: {
                                                    diarized += 1
                                                    try self.audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
                                                    return true
                                                }, send: { sends += 1 })
        XCTAssertTrue(ran); XCTAssertEqual([drains, diarized, sends], [2, 1, 1])
        XCTAssertEqual(try XCTUnwrap(try f.jobs(id).first { $0.id == job.id }).nextAttemptAt, stamp)

        // A pass that could not run (another pass is running) or labelled nothing sends nothing.
        try f.write { try $0.execute(sql: "UPDATE diarization_progress SET through_ms=? WHERE segment_id=1", arguments: [t0 + 10_000]) }
        try f.write { try $0.execute(sql: "UPDATE job SET next_attempt_at=? WHERE id=?", arguments: [stamp + SpeakerHold.recheck, job.id]) }
        ran = await SpeakerHold.labelAfterClose(database: f.database, now: { stamp }, drain: { drains += 1 },
                                                diarize: { diarized += 1; return false }, send: { sends += 1 })
        XCTAssertFalse(ran); XCTAssertEqual([drains, diarized, sends], [3, 2, 1])
        ran = await SpeakerHold.labelAfterClose(database: f.database, now: { stamp }, drain: { drains += 1 },
                                                diarize: { diarized += 1; return true }, send: { sends += 1 })
        XCTAssertTrue(ran); XCTAssertEqual([drains, diarized, sends], [4, 3, 1], "still unlabelled: nothing is let go")
    }

    @MainActor
    func testLabelAfterCloseWakesLabelsCompletedByTheNormalPass() async throws {
        let f = try QueueFixture()
        let stamp = f.now
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)

        var diarized = 0, sends = 0
        let ran = await SpeakerHold.labelAfterClose(database: f.database, now: { stamp }, drain: {},
                                                    diarize: { diarized += 1; return true }, send: { sends += 1 })

        XCTAssertFalse(ran, "the normal pass already completed the labels, so no extra pass is due")
        XCTAssertEqual(diarized, 0)
        XCTAssertEqual(sends, 1, "completed labels release the held recap independently of an extra pass")
        XCTAssertEqual(try XCTUnwrap(try f.jobs(id).first { $0.id == job.id }).nextAttemptAt, stamp)
    }

    // MARK: SPK5: a recap over the same audio takes over the hold of the one it replaces

    func testMigrationBackfillsOnlyTheLatestJobsOwnConversationSpan() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("spk5-\(UUID().uuidString).sqlite").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let old = try RecapDatabase(path: path, stopAfter: "ctf1-cloud-failure-detail")
        try old.queue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES
                  (1,1000,2000,'2026-11-11','closed'),
                  (2,5000,6000,'2026-11-11','closed');
                INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES
                  (1,'spk5-original','spk5-original','extract','2',0,'new','live','done','xai','fixture','low',1,1,7000,7000),
                  (2,'spk5-late-audio','spk5-late-audio','extract','2',1,'late_audio','live','queued','xai','fixture','low',1,1,8000,8000);
                INSERT INTO job_input(job_id,start_time,end_time) VALUES
                  (1,1000,2000),(1,5000,5500),
                  (2,1000,2000),(2,5000,6000);
                """)
        }
        try old.queue.close()

        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertNil(try Row.fetchOne(db, sql: "SELECT * FROM speaker_hold_job_span WHERE job_id=1"),
                         "an older extraction is not credited with late audio added after it ran")
            let span = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time,end_time FROM speaker_hold_job_span WHERE job_id=2"))
            XCTAssertEqual(span["start_time"] as Int64, 5000, "PREVIOUS context is not part of the job's conversation span")
            XCTAssertEqual(span["end_time"] as Int64, 6000)
        }
        try migrated.queue.close()
    }

    func testARecapAfterASplitKeepsTheTwoHourCapOfTheRecapItReplaced() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("first topic", t0, t0 + 20_000), ("second topic", t0 + 30_000, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let first = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        let created = first.createdAt
        XCTAssertNil(try f.queue.prepare(jobID: first.id, gate: { true }))
        // The conversation goes out at its limit, and its recap splits it.
        f.now = created + SpeakerHold.limit
        let prepared = try XCTUnwrap(f.queue.prepare(jobID: first.id, gate: { true }))
        XCTAssertEqual(try f.respond(prepared, splitReply(at: 2)), .received)
        try f.queue.applyReady()
        XCTAssertEqual(try f.rows("SELECT end_time FROM conversation WHERE id=?", [id]).first?["end_time"] as Int64?, t0 + 20_000,
                       "the real rebuild retains the original ID for the shortened left part")
        // The part is first looked at late enough that a fresh limit from then would run past the first recap's cap.
        f.now = created + SpeakerHold.cap - SpeakerHold.limit / 2
        let partID = try XCTUnwrap(f.store.conversations().first { $0.id != id }?.id)
        let part = try XCTUnwrap(try f.desired(partID).first { $0.state == "queued" })

        XCTAssertNil(try f.queue.prepare(jobID: part.id, gate: { true }), "its audio is still not labelled")
        let refresher = SPK3Refresher()
        RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now }, refresher: refresher).refresh()
        XCTAssertEqual(refresher.submitted.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }, [created + SpeakerHold.cap],
                       "the refresh wakes at the first recap's cap, not a fresh limit later")
        f.now = created + SpeakerHold.cap - 1
        XCTAssertNil(try f.queue.prepare(jobID: part.id, gate: { true }))
        f.now = created + SpeakerHold.cap
        XCTAssertNotNil(try f.queue.prepare(jobID: part.id, gate: { true }),
                        "two hours after the first recap of this audio, not three: the chain does not restart the hold")
    }

    func testARecapOfOtherAudioKeepsItsOwnHold() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 10 * 60_000, diarized: t0 + 10_000)
        let first = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: first.id, gate: { true }))
        f.now += 90 * 60_000
        let other = try f.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-11','closed')", arguments: [t0 + 5 * 60_000, t0 + 6 * 60_000])
            let other = db.lastInsertedRowID
            try ExtractionJobs.queue(db, target: String(other), rev: 0, reason: "new", settings: f.settings, now: f.now)
            return other
        }
        let job = try XCTUnwrap(try f.desired(other).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }))
        XCTAssertEqual(try f.database.queue.read { try SpeakerHold.origin($0, job: job) }, job.createdAt, "no overlap: its own hold")
    }

    func testLateAudioExtendingTheSpanGetsItsOwnHoldAfterTheOldCap() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk in the car", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 60_000)
        let first = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        let oldCap = first.createdAt + SpeakerHold.cap
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='done',desired=0 WHERE id=?", arguments: [first.id])
        }

        f.now = oldCap + 60 * 60_000
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET end_time=?,transcript_rev=transcript_rev+1 WHERE id=?",
                           arguments: [t0 + 120_000, id])
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id])!
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "late_audio", settings: f.settings, now: f.now)
        }
        let late = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })

        XCTAssertEqual(try f.database.queue.read { try SpeakerHold.origin($0, job: late) }, late.createdAt,
                       "new audio outside the old span must not inherit an expired hold")
        XCTAssertNil(try f.queue.prepare(jobID: late.id, gate: { true }),
                     "late audio still waits while its new portion can be labelled")
    }

    func testLongOpenTalkNoLongerHoldsTheDay() throws {
        let f = try QueueFixture()
        let later = t0 + 2 * 60 * 60_000
        let morning = try f.conversation([("morning talk", t0, t0 + 60_000)])
        let ongoing = try f.conversation([("ongoing talk", later, later + 60_000)])
        XCTAssertNotEqual(morning, ongoing)
        let day = try XCTUnwrap(try f.rows("SELECT day FROM conversation WHERE id=?", [morning]).first?["day"] as String?)
        XCTAssertEqual(try f.rows("SELECT day FROM conversation WHERE id=?", [ongoing]).first?["day"] as String?, day)
        try f.write { db in
            try db.execute(sql: "DELETE FROM job WHERE kind='extract'")
            try db.execute(sql: "UPDATE conversation SET state='open' WHERE id=?", arguments: [ongoing])
        }
        try saveRecap(f, conversation: morning)
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now })

        f.now = later + 5 * 60_000
        _ = try scheduler.pass()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='day' AND target=?", [day]), 0, "a talk that just started still holds its day")

        f.now = later + RollupScheduler.interval + 60_000
        _ = try scheduler.pass()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='day' AND target=? AND state='queued'", [day]), 1,
                       "after 30 minutes the day is written from what has closed")
    }
}

private final class SPK3Refresher: ProcessingRefreshScheduling {
    var submitted: [Date] = []
    func submit(earliest: Date) { submitted.append(earliest) }
    func cancel() {}
}

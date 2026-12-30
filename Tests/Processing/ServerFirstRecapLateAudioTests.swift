import GRDB
import XCTest
@testable import Recap

/// When late audio reaches conversations after the server writes their first recaps, the new generations must not
/// fail as "unconfirmed" before sending anything.
final class ServerFirstRecapLateAudioTests: XCTestCase {
    private let account = "recap-account"
    private let unconfirmed = ServerFirstRecapHandoff.Failure.unconfirmed.rawValue

    private func lateAudio(_ fixture: QueueFixture, _ id: Int64) throws -> ProcessingQueue.Job {
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id])
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id])!
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "late_audio", settings: fixture.settings, now: fixture.now)
        }
        return try XCTUnwrap(fixture.desired(id).first)
    }

    /// The server's earlier generation still has an open handoff. Its purchase is not settled, so
    /// the late-audio generation waits for it, queued, instead of failing or buying a second recap.
    func testALateAudioGenerationWaitsForTheOpenHandoffInsteadOfFailing() throws {
        let fixture = try QueueFixture(onDisk: true)
        let id = try fixture.conversation([("hello there", t0, t0 + 5_000)])
        let first = try XCTUnwrap(fixture.desired(id).first)
        let part = try fixture.prepare(first)
        let entry = try XCTUnwrap(fixture.database.queue.write { db in
            try ServerFirstRecapHandoff.reserve(db, accountID: self.account, job: first, prepared: [part], requestBodies: [part.body])
        })
        let next = try lateAudio(fixture, id)
        XCTAssertNotEqual(next.generation, first.generation)
        XCTAssertNil(try fixture.queue.prepare(jobID: next.id, gate: { true }))
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job WHERE id=? AND state='queued' AND next_attempt_at>?",
                                         [next.id, fixture.now]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=?", [next.id]), 0)
        XCTAssertNotNil(try fixture.database.queue.read { try ProcessingQueue.nextServerRecapPoll($0, after: fixture.now) })

        try fixture.write { try entry.remove($0) }
        fixture.now += ProcessingQueue.openPurchaseWait
        XCTAssertNotNil(try fixture.queue.prepare(jobID: next.id, gate: { true }))
    }

    /// A paid attempt whose recap was applied is settled. The repair lifts its fence and requeues
    /// the late-audio job that failed without any attempt.
    func testRepairRequeuesANeverSentJobAndLiftsADeliveredFence() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("a recap the server wrote", t0, t0 + 5_000)])
        let first = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_microusd) VALUES(?,?,?,'ok',120352)",
                           arguments: [first.id, fixture.now, fixture.now])
            try db.execute(sql: """
                INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES(?,'extract',?,0,'xai','fixture',1,1,'cloud',?)
                """, arguments: [first.id, String(id), fixture.now])
            try db.execute(sql: "UPDATE job SET state='done' WHERE id=?", arguments: [first.id])
        }
        let next = try lateAudio(fixture, id)
        try fixture.write { db in
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
            try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?", arguments: [self.unconfirmed, next.id])
        }
        try fixture.write { try ServerFirstRecapPolicy.repairDeliveredPurchaseFences($0) }
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 0)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job WHERE id=? AND state='queued' AND error IS NULL", [next.id]), 1)
        XCTAssertNotNil(try fixture.queue.prepare(jobID: next.id, gate: { true }))
    }

    /// The repair never touches a purchase that may have been bought without a result.
    func testRepairKeepsAnUnknownPurchaseFencedAndASentJobFailed() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("a send whose result never came back", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome) VALUES(?,?,?,'unknown')",
                           arguments: [job.id, fixture.now, fixture.now])
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
            try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?", arguments: [self.unconfirmed, job.id])
        }
        try fixture.write { try ServerFirstRecapPolicy.repairDeliveredPurchaseFences($0) }
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job WHERE id=? AND state='failed' AND error=?", [job.id, unconfirmed]), 1)
    }

    /// No delivered purchase is no proof: a fence with no attempt behind it stays.
    func testRepairNeedsADeliveredPurchaseToLiftAFence() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("a restored copy with no attempts", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { db in
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
            try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?", arguments: [self.unconfirmed, job.id])
        }
        try fixture.write { try ServerFirstRecapPolicy.repairDeliveredPurchaseFences($0) }
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job WHERE id=? AND state='failed'", [job.id]), 1)
    }

    // MARK: A fence lifted on the server's proof

    private func fenceKey(_ id: Int64) -> String { "processing.firstRecapPaymentUnresolved.\(id)" }

    /// A phone attempt from before the route marker (NULL), cut off with cost unknown, failed its recap as
    /// "unconfirmed". The server never took that conversation's recap, so the fence goes and the recap is queued.
    private func cutOffAndFenced(_ fixture: QueueFixture, _ text: String, at start: Int64 = t0,
                                 endedAt: Int64? = nil) throws -> (Int64, ProcessingQueue.Job) {
        let id = try fixture.conversation([(text, start, start + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_source) VALUES(?,?,?,'unknown','unknown')",
                           arguments: [job.id, fixture.now - 8_000, endedAt ?? fixture.now])
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
            try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?", arguments: [self.unconfirmed, job.id])
        }
        return (id, job)
    }

    func testServerProofLiftsACutOffPhoneFenceAndRequeuesTheRecap() throws {
        let fixture = try QueueFixture()
        let (id, job) = try cutOffAndFenced(fixture, "a recap the phone tried in the background")
        XCTAssertEqual(try fixture.database.queue.read { try ServerFirstRecapPolicy.fencedForProof($0, now: .max) }, [id])
        let lifted = try fixture.database.queue.write { db in
            try ServerFirstRecapPolicy.liftUnsentFence(db, conversation: id, asked: fixture.now + 1)
        }
        XCTAssertTrue(lifted)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", [fenceKey(id)]), 0)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job WHERE id=? AND state='queued' AND error IS NULL", [job.id]), 1)
        // The attempt is the phone's own now; its cost stays unknown, as recorded.
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=? AND server_purchase=0 AND cost_microusd IS NULL", [job.id]), 1)
        XCTAssertNotNil(try fixture.queue.prepare(jobID: job.id, gate: { true }))
        XCTAssertEqual(try fixture.database.queue.read { try ServerFirstRecapPolicy.fencedForProof($0, now: .max) }, [])
    }

    /// The proof covers only attempts that ended before the server was asked, and nothing still open.
    func testServerProofNeverCoversAnOpenOrLaterAttempt() throws {
        let fixture = try QueueFixture()
        let (later, laterJob) = try cutOffAndFenced(fixture, "an attempt that ended after the question", endedAt: fixture.now + 10)
        XCTAssertFalse(try fixture.database.queue.write { try ServerFirstRecapPolicy.liftUnsentFence($0, conversation: later, asked: fixture.now) })
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", [fenceKey(later)]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job WHERE id=? AND state='failed'", [laterJob.id]), 1)

        let (open, openJob) = try cutOffAndFenced(fixture, "an attempt still in flight", at: t0 + 3_600_000)
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at) VALUES(?,?)", arguments: [openJob.id, fixture.now])
        }
        XCTAssertFalse(try fixture.database.queue.read { try ServerFirstRecapPolicy.fencedForProof($0, now: .max) }.contains(open))
        XCTAssertFalse(try fixture.database.queue.write { try ServerFirstRecapPolicy.liftUnsentFence($0, conversation: open, asked: fixture.now + 1) })
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", [fenceKey(open)]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=? AND server_purchase IS NULL", [openJob.id]), 2)
    }

    /// A server batch names only its first conversation, so the proof never covers a batch attempt, and a retained
    /// server batch keeps its conversations out of the proof altogether.
    func testServerProofNeverCoversABatchAttempt() throws {
        let fixture = try QueueFixture()
        let (id, job) = try cutOffAndFenced(fixture, "a recap sent in a batch")
        try fixture.write { db in
            let attempt = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM job_attempt WHERE job_id=?", arguments: [job.id]))
            try db.execute(sql: """
                INSERT INTO batch_submission(id,name,state,error,created_at,reconciled_at) VALUES(1,'test','collected',NULL,?,?);
                INSERT INTO batch_member(submission_id,job_id,attempt_id,custom_id,result_at,body_sha) VALUES(1,?,?,'line',?,'sha')
                """, arguments: [fixture.now, fixture.now, job.id, attempt, fixture.now])
        }
        XCTAssertFalse(try fixture.database.queue.write { try ServerFirstRecapPolicy.liftUnsentFence($0, conversation: id, asked: fixture.now + 1) })
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM setting WHERE key=?", [fenceKey(id)]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=? AND server_purchase IS NULL", [job.id]), 1)

        try fixture.write { db in
            try db.execute(sql: "INSERT INTO server_first_recap_batch(submission_id,id,account_id,expires_at,body) VALUES(1,'kept',?,?,X'')",
                           arguments: [self.account, fixture.now + ServerFirstRecapHandoff.maximumAge])
        }
        XCTAssertEqual(try fixture.database.queue.read { try ServerFirstRecapPolicy.fencedForProof($0, now: .max) }, [])
    }

    /// A handoff that names the conversation keeps it out of the proof, even with every attempt ended.
    func testServerProofSkipsAConversationWithAnOpenHandoff() throws {
        let fixture = try QueueFixture(onDisk: true)
        let id = try fixture.conversation([("a send the server is still settling", t0, t0 + 5_000)])
        let first = try XCTUnwrap(fixture.desired(id).first)
        let part = try fixture.prepare(first)
        _ = try XCTUnwrap(fixture.database.queue.write { db in
            try ServerFirstRecapHandoff.reserve(db, accountID: self.account, job: first, prepared: [part], requestBodies: [part.body])
        })
        try fixture.write { db in
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
            try db.execute(sql: "UPDATE job_attempt SET ended_at=? WHERE id=?", arguments: [fixture.now, part.attemptID])
        }
        XCTAssertEqual(try fixture.database.queue.read { try ServerFirstRecapPolicy.fencedForProof($0, now: .max) }, [])
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE id=? AND server_purchase=1", [part.attemptID]), 1,
                       "a reserved attempt may be a server purchase")
    }

    /// An off-screen wake with too little time left starts no recap call of the phone's own: no attempt, no cost.
    func testARecapCallWaitsForTheScreenInAShortBackgroundWake() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we will finish the deck on Saturday", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in (xai(extraction(items: [XItem(text: "Deck on Saturday")])), 200, [:]) }
        let window = Box<TimeInterval>(30)
        let transport = ProcessingTransport(queue: fixture.queue, http: http, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { [unowned fixture] in fixture.now },
                                            sendWindow: { window.value })
        try await transport.run()
        XCTAssertTrue(http.uploads.isEmpty)
        let waiting = try XCTUnwrap(fixture.desired(id).first)
        XCTAssertEqual(waiting.state, "queued")
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=?", [waiting.id]), 0)

        window.value = .infinity
        try await transport.run()
        XCTAssertEqual(http.uploads.count, 1)

        // Only a live first recap waits: once the conversation has its recap, no job for it is held.
        XCTAssertFalse(try fixture.queue.isLiveFirstRecap(waiting))
    }

    func testOnlyALiveFirstRecapIsHeldInAShortWake() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we will finish the deck on Saturday", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        XCTAssertTrue(try fixture.queue.isLiveFirstRecap(job))
        try fixture.write { try $0.execute(sql: "UPDATE job SET route='batch' WHERE id=?", arguments: [job.id]) }
        XCTAssertFalse(try fixture.queue.isLiveFirstRecap(XCTUnwrap(fixture.queue.job(id: job.id))))
        try fixture.write { try $0.execute(sql: "UPDATE job SET route='live', reason='improve' WHERE id=?", arguments: [job.id]) }
        XCTAssertFalse(try fixture.queue.isLiveFirstRecap(XCTUnwrap(fixture.queue.job(id: job.id))))
    }

    /// The repair runs on open, just before the attempt-route marker.
    func testRepairRunsJustBeforeTheAttemptRouteMarker() throws {
        XCTAssertEqual(Array(try MigrationTestOrder.from("server-first-recap-late-audio-repair").prefix(2)), ["server-first-recap-late-audio-repair", "first-recap-attempt-route"])
    }
}

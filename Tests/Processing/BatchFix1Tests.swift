import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9 fix 1: the review findings that cost money or state, each written failing first
/// (Codex 1, 3, 4; Muse 1, 3, 4), then the rest of the round.
final class BatchFix1Tests: XCTestCase {
    private let hour: Int64 = 3_600_000
    /// Four lines the injected estimator makes 50K tokens each: the request splits in two parts.
    /// Far before the fixture's clock, so the conversation is closed.
    static let longLines: [(String, Int64, Int64)] = [("LONG alpha", 1_000, 6_000), ("LONG beta", 11_000, 16_000),
                                                      ("LONG gamma", 21_000, 26_000), ("LONG delta", 31_000, 36_000)]

    private func key(_ f: BatchFixture, _ conversation: Int64) throws -> String { try XCTUnwrap(f.q.jobs(conversation).last?.key) }
    private func forget(_ f: BatchFixture, _ conversation: Int64) throws {
        let generation = try XCTUnwrap(f.q.jobs(conversation).last?.generation)
        try f.q.write { db in try ForgetSteps.cancelGeneration(db, generation: generation, at: f.q.now) }
    }
    private func submissionID(_ f: BatchFixture) throws -> Int64 {
        try XCTUnwrap(f.q.rows("SELECT id FROM batch_submission ORDER BY id").last?["id"] as Int64?)
    }
    /// A submission left `creating` with its file id saved: the create's fate is unknown.
    private func creating(_ f: BatchFixture) async throws {
        let w = await f.worker(hook: { if case .fileIDSaved = $0 { throw SimulatedKill() } })
        do { _ = try await w.pass(); XCTFail("expected the kill") } catch is SimulatedKill {}
        try f.reopen()
        XCTAssertEqual(try f.submission(), ["creating"])
    }

    // MARK: - Written failing first

    /// Codex 1, Muse 1 (R73). Catches: a create whose response is lost re-created on the next
    /// pass against the miss recorded before it, so a lagging list pays for a second batch.
    func testEveryAmbiguousCreateNeedsTwoFreshMissesBeforeAnother() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        try await creating(f)
        f.fake.listLags = true
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("missed_at"), [f.q.now], "the first miss")
        f.q.now += BatchWorker.missWindow
        f.fake.loseCreateResponses = 1
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 1, "the second miss creates; xAI made it, the answer was lost")
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertEqual(try f.stamps("missed_at"), [nil], "the window starts again after an ambiguous create")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 1, "one fresh miss is not enough for another paid batch")
        XCTAssertEqual(try f.stamps("missed_at"), [f.q.now])
        f.fake.reveal()
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"], "the lost create is found by name")
        XCTAssertEqual(f.fake.batches.count, 1)
    }

    /// Codex 3 (R70). Catches: the expiry read at a poll ignored, so the deadline and the end stay
    /// on the create's 24-hour fallback while xAI expires the batch sooner.
    func testAPollsExpiryIsSavedAndMovesTheDeadline() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("expires_at"), [t0 + BatchExpiry.defaultLife], "null at create: created + 24 h")
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.fake.setExpiry(id, .string("2026-11-12T02:02:00Z")) // t0 + 12 h
        f.q.now = t0 + 7 * hour
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("expires_at"), [t0 + 12 * hour])
        XCTAssertEqual(f.fake.log.filter { $0.path.hasSuffix(":cancel") }.count, 1, "past the refreshed deadline (12 h − 6 h)")
        XCTAssertEqual(try f.submission(), ["cancelling"])
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"], "nothing pending after the cancel: read and settled")
        // Garbage at a later poll keeps the saved value.
        let g = try BatchFixture()
        try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        g.fake.setExpiry(try XCTUnwrap(g.fake.batches.first?.id), .string("soon"))
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertEqual(try g.stamps("expires_at"), [t0 + BatchExpiry.defaultLife])
    }

    /// Codex 4, Claude C2. Catches: a results page that fails at the batch's end swallowed by
    /// `try?`, so lines xAI already completed (and billed) are sent live and paid twice.
    func testAFailedResultsReadAtTheEndKeepsThePaidLinesAndSendsNothingLive() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.fake.complete(only: [try key(f, a)])
        f.fake.slowCancel = true
        f.q.now = t0 + BatchExpiry.defaultLife + 1
        f.fake.fail("GET", "/v1/batches/\(id)/results", status: 500)
        _ = try await w.pass()
        XCTAssertEqual(try [a, b].map(f.jobState), ["batched", "batched"], "nothing goes live on a failed read")
        XCTAssertNotEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 2)
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "received", "the paid line is kept")
        XCTAssertEqual(try f.jobState(b), "batched", "R74: still pending after the cancel, so not live yet")
        XCTAssertEqual(f.fake.log.filter { $0.path.hasSuffix(":cancel") }.count, 1, "Claude C1: cancelled at its end before anything goes live")
        f.fake.drainCancel()
        f.q.now += 60_000
        _ = try await w.pass()
        let jb = try XCTUnwrap(f.q.jobs(b).last)
        XCTAssertEqual(jb.state, "queued"); XCTAssertEqual(jb.route, "live")
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.submission("error"), ["abandoned"])
        // A batch with nothing pending whose results read fails: not settled, nothing live; the
        // next pass reads the lines.
        let g = try BatchFixture()
        let ga = try g.batchConversation("one", at: 1_000), gb = try g.batchConversation("two", at: 4 * hour)
        let w2 = await g.worker()
        _ = try await w2.pass()
        let gid = try XCTUnwrap(g.fake.batches.first?.id)
        g.fake.complete()
        g.fake.fail("GET", "/v1/batches/\(gid)/results", status: 500)
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertEqual(try [ga, gb].map(g.jobState), ["batched", "batched"], "done but unread: nothing settles")
        XCTAssertEqual(try g.submission(), ["open"])
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertEqual(try [ga, gb].map(g.jobState), ["received", "received"])
        XCTAssertEqual(try g.submission(), ["collected"])
    }

    /// Muse 3 (R76, decision 12). Catches: a forget committed while the create is in flight still
    /// opening a batch that holds the forgotten words.
    func testAForgetDuringTheCreateNeverOpensTheBatch() async throws {
        // Forget's after-commit action reaches the worker while the create is in flight: cancelled.
        let f = try BatchFixture()
        let a = try f.batchConversation("forget these words", at: 1_000)
        let b = try f.batchConversation("keep these words", at: 4 * hour)
        let ka = try key(f, a), kb = try key(f, b)
        let w = await f.worker()
        let once = Flag()
        f.fake.duringCreate = { [unowned self] in
            guard !once.value else { return }
            once.value = true
            try? self.forget(f, a)
            await w.cancelPurged()
        }
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 0, "the create was cancelled before it reached xAI")
        f.route.set(.verified)
        for _ in 0..<3 { f.q.now += BatchWorker.missWindow; _ = try await w.pass() }
        XCTAssertEqual(f.fake.batches.count, 1)
        XCTAssertEqual(f.fake.batches[0].lines.map(\.customID), [kb], "the new file holds only what was kept")
        XCTAssertFalse(f.fake.batches.flatMap(\.lines).contains { $0.customID == ka })
        // The batch was made before any cancel could land: the open transaction sees the forget,
        // and the batch is cancelled and its file deleted instead of opening.
        let g = try BatchFixture()
        let ga = try g.batchConversation("forget these words", at: 1_000)
        let gb = try g.batchConversation("keep these words", at: 4 * hour)
        let w2 = await g.worker()
        let flag = Flag()
        g.fake.duringCreate = { [unowned self] in
            guard !flag.value else { return }
            flag.value = true
            try? self.forget(g, ga)
            g.route.set(.off) // so the kept member is not batched again in the same pass
        }
        _ = try await w2.pass()
        XCTAssertEqual(g.fake.batches.count, 1)
        XCTAssertTrue(g.fake.batches[0].cancelled, "cancelled in the same pass")
        XCTAssertEqual(g.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 0, "the file is deleted now")
        XCTAssertEqual(try g.submission("error"), ["purge"])
        XCTAssertEqual(try g.submission(), ["collected"])
        XCTAssertEqual(try g.jobState(ga), "superseded")
        let kept = try XCTUnwrap(g.q.jobs(gb).last)
        XCTAssertEqual(kept.state, "queued"); XCTAssertEqual(kept.route, "batch", "R76: the others keep their route")
    }

    /// Muse 4, Claude C9. Catches: a split restart resetting a `batched` part, whose old line
    /// then applies against the new split.
    func testASplitRestartNeverResetsABatchedPart() async throws {
        let f = try BatchFixture()
        f.q.queue.estimateTokens = { $0.contains("LONG") ? 50_000 : 1 }
        let id = try f.q.conversation(Self.longLines)
        try f.write { db in try db.execute(sql: "UPDATE job SET route='batch' WHERE target=?", arguments: [String(id)]) }
        _ = try await f.worker().pass()
        let parts = try f.q.jobs(id)
        XCTAssertEqual(parts.map(\.state), ["batched", "batched"], "a two-part generation is batched whole")
        // Part 2 comes back unbuilt while part 1 is still batched (a stop, then A→B→A's revive).
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='superseded', request_body=NULL, source_map=NULL, submission_id=NULL WHERE id=?", arguments: [parts[1].id])
            try ExtractionJobs.revive(db, generation: parts[0].generation, now: f.q.now)
        }
        XCTAssertEqual(try f.q.jobs(id).map(\.state), ["batched", "queued"])
        f.q.queue.estimateTokens = { _ in 1 } // the split no longer fits: one part
        XCTAssertNil(try f.q.queue.prepare(jobID: parts[1].id, gate: { true }))
        let after = try f.q.jobs(id)
        XCTAssertEqual(after[0].state, "batched", "a batched part is never reset")
        XCTAssertEqual(after[0].requestBody, parts[0].requestBody)
        XCTAssertEqual(after[0].attempts, parts[0].attempts)
    }

    /// Muse 4's defence in depth. Catches: a late line applied to a job rebuilt since (another
    /// body), because the guard checked state and revision only.
    func testALateLineAppliesOnlyToTheBodyThatWasBatched() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        _ = try await f.worker().pass()
        let job = try XCTUnwrap(f.q.jobs(id).last)
        let submission = try submissionID(f)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='queued', attempts=1, request_body=?, submission_id=NULL WHERE id=?",
                           arguments: [Data("{\"rebuilt\":true}".utf8), job.id])
        }
        let receipt = try f.write { db in
            try f.q.queue.receiveBatch(db, submission: submission, customID: job.key,
                                       outcome: BatchResultParser.parse(line: FakeXAIBatch.completedLine(job.key), model: "grok-4.7"), now: f.q.now)
        }
        XCTAssertEqual(receipt, .ignored)
        XCTAssertEqual(try f.jobState(id), "queued")
    }

    // MARK: - The rest of the round

    private let utc = TimeZone(secondsFromGMT: 0)!
    private let fixedName = "recap-fixed-0001"

    /// Claude C1. Catches: an expiry 78 h or more out puts the deadline on the end, so the batch
    /// was abandoned and its jobs sent live without the cancel that stops it billing.
    func testAtItsEndAnOpenBatchIsCancelledBeforeAnythingGoesLive() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-14T22:02:00Z") // t0 + 80 h: the deadline and the end are both t0 + 72 h
        f.fake.slowCancel = true
        let id = try f.batchConversation()
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("expires_at"), [t0 + 80 * hour])
        f.q.now = t0 + 72 * hour
        _ = try await w.pass()
        XCTAssertEqual(f.fake.log.filter { $0.path.hasSuffix(":cancel") }.count, 1)
        XCTAssertEqual(try f.submission(), ["cancelling"])
        XCTAssertEqual(try f.submission("error"), ["abandoned"])
        XCTAssertEqual(try f.jobState(id), "batched", "R74: nothing goes live while a line is pending")
        f.fake.drainCancel()
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        let job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.route, "live")
    }

    /// Codex 2, Muse 2, Claude C4, C7. Catches: a duplicate batch's cancel tried once in memory,
    /// so a failed cancel or a relaunch leaves a second paid batch running.
    func testADuplicateCancelIsKeptAndRetriedAcrossARelaunchUntilAcknowledged() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let w0 = await f.worker(hook: { if case .fileIDSaved = $0 { throw SimulatedKill() } }, name: { [fixedName] in fixedName })
        do { _ = try await w0.pass(); XCTFail("expected the kill") } catch is SimulatedKill {}
        try f.reopen()
        let late = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:03:00Z"))
        let early = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"))
        f.fake.fail("POST", "/v1/batches/\(late):cancel", status: 500)
        _ = try? await f.worker().pass()
        XCTAssertEqual(try f.submission("batch_id"), [early])
        XCTAssertEqual(f.fake.batches.first { $0.id == late }?.cancelled, false)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate WHERE batch_id=? AND cancelled_at IS NULL", [late]), 1, "kept until acknowledged")
        XCTAssertNotNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) }, "a pending duplicate keeps a refresh asked for")
        try f.reopen()
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.batches.first { $0.id == late }?.cancelled, true, "retried after the relaunch")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate WHERE batch_id=? AND cancelled_at IS NOT NULL", [late]), 1)
        let cancels = f.fake.log.filter { $0.path == "/v1/batches/\(late):cancel" }.count
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.log.filter { $0.path == "/v1/batches/\(late):cancel" }.count, cancels, "acknowledged: never sent again")
    }

    /// Codex 1's cap. Catches: a name whose creates keep coming back ambiguous paying for a batch
    /// at every pair of misses without end.
    func testTheCreateCapAbandonsTheSubmissionToTheLiveRoute() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        try await creating(f)
        try f.write { db in try db.execute(sql: "UPDATE batch_submission SET creates=?", arguments: [BatchWorker.maxCreates]) }
        let w = await f.worker()
        _ = try await w.pass()
        f.q.now += BatchWorker.missWindow
        _ = try await w.pass()
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0, "no create past the cap")
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.submission("error"), ["abandoned"])
        let job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.route, "live")
        // An ordinary create counts once.
        let g = try BatchFixture()
        try g.batchConversation()
        _ = try await g.worker().pass()
        XCTAssertEqual(try g.q.count("SELECT creates FROM batch_submission"), 1)
    }

    /// Claude C8. Catches: a purge that waits on a successful cancel before it deletes the
    /// forgotten file or polls, so a transient cancel failure keeps the forgotten words remote.
    func testAPurgeWhoseCancelFailsStillDeletesTheFileAndPolls() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("forget these words", at: 1_000), b = try f.batchConversation("keep these words", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        try forget(f, a)
        f.route.set(.off)
        f.fake.fail("POST", "/v1/batches/\(id):cancel", status: 500)
        let polls = f.fake.calls("GET", "/v1/batches/\(id)")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(f.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 0, "deleted though the cancel failed")
        XCTAssertGreaterThan(f.fake.calls("GET", "/v1/batches/\(id)"), polls, "polled meanwhile")
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try f.submission("error"), ["purge"])
        XCTAssertEqual(try f.stamps("purge_remote"), [1], "the mark stays until the cancel lands")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertTrue(f.fake.batches[0].cancelled)
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.stamps("purge_remote"), [0])
        let kept = try XCTUnwrap(f.q.jobs(b).last)
        XCTAssertEqual(kept.state, "queued"); XCTAssertEqual(kept.route, "batch")
    }

    /// Codex 5. Catches: a completed line read only when the whole batch is done, so the ledger
    /// and the holds miss spend that already happened.
    func testAnOrdinaryPollKeepsCompletedLinesAndTheLedgerSeesThem() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.read { try SpendLedger.total($0, now: f.q.now, timeZone: self.utc) }, 0)
        f.fake.complete(only: [try key(f, a)])
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try [a, b].map(f.jobState), ["received", "batched"])
        XCTAssertGreaterThan(try f.read { try SpendLedger.total($0, now: f.q.now, timeZone: self.utc) }, 0)
        XCTAssertEqual(try f.submission(), ["open"])
    }

    /// Muse 5. Catches: a replacement with a body already built escaping the hold.
    func testAReplacementWithABuiltBodyIsStillHeld() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation("replace me", at: 1_000, reason: "transcript_replaced")
        try f.write { db in try db.execute(sql: "UPDATE job SET request_body=? WHERE target=?", arguments: [Data("{}".utf8), String(id)]) }
        let swept = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        XCTAssertEqual(swept.held, 1)
        XCTAssertEqual(try f.jobState(id), "held")
        let live = try f.q.conversation([("live replacement", 4 * hour, 4 * hour + 2_000)])
        try f.write { db in
            try db.execute(sql: "UPDATE job SET reason='transcript_replaced', request_body=? WHERE target=?", arguments: [Data("{}".utf8), String(live)])
        }
        f.q.queue.holdReplacements = { _, _ in true }
        XCTAssertNil(try f.q.queue.prepare(jobID: try XCTUnwrap(f.q.jobs(live).last?.id), gate: { true }))
        XCTAssertEqual(try f.jobState(live), "held")
    }

    /// Muse 6. Catches: every replacement in one file checked against the month as it stood
    /// before the file, so one submission can carry the month far past the threshold.
    func testOnePrepareReservesTheEstimateOfWhatItAlreadyBatched() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("first replacement", at: 1_000, reason: "transcript_replaced")
        let b = try f.batchConversation("second replacement", at: 4 * hour, reason: "transcript_replaced")
        try f.write { db in
            let job = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM job WHERE target=?", arguments: [String(a)]))
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,cached_tokens,output_tokens,cost_microusd,cost_source) VALUES(?,1,2,'ok',1000,0,100,1,'provider')",
                           arguments: [job])
        }
        let seen = Box<[Int64?]>([])
        f.q.queue.holdReplacements = { _, reserved in seen.value.append(reserved); return reserved.map { $0 > 0 } ?? true }
        _ = try await f.worker().pass()
        XCTAssertEqual(try [a, b].map(f.jobState), ["batched", "held"])
        let estimate: Int64 = (1_000 * 2 + 100 * 6) * 8 / 10
        XCTAssertTrue(seen.value.contains(Optional(estimate)), "the first one's batch estimate is reserved")
    }

    /// Codex 8, Claude C14. Catches: "cost unknown" read from the outcome, so an ok attempt with
    /// no cost is missed, a late fill still counts, and a request never sent counts.
    func testCostUnknownIsReadFromTheCostNotTheOutcome() throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let job = try XCTUnwrap(f.q.jobs(id).last?.id)
        func unknown() throws -> Int { try f.read { try SpendLedger.month($0, now: t0, timeZone: self.utc, batchUsable: true) }.unknownCost }
        try f.write { db in try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome) VALUES(?,?,?,'ok')", arguments: [job, t0, t0 + 1]) }
        XCTAssertEqual(try unknown(), 1)
        try f.write { db in try db.execute(sql: "UPDATE job_attempt SET cost_microusd=5, cost_source='provider'") }
        XCTAssertEqual(try unknown(), 0, "a late fill makes it known")
        try f.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES(?,?,?,'error',0,'price_table')", arguments: [job, t0, t0 + 1])
        }
        XCTAssertEqual(try unknown(), 0, "never sent: a known zero")
        try f.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES(?,?,?,'ok',7,'unknown')", arguments: [job, t0, t0 + 1])
        }
        XCTAssertEqual(try unknown(), 1, "an unknown source counts")
    }

    /// Claude C11. Catches: Forget's drain of a received batch part recording the run as live.
    func testForgetsDrainOfAReceivedBatchPartRecordsViaBatch() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let w = await f.worker()
        _ = try await w.pass()
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(id), "received")
        try forget(f, id)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM run WHERE target=? AND via_batch=1 AND applied=0", [String(id)]), 1)
    }

    /// Codex 7. Catches: the live check verifying the route on a body that is not exactly the
    /// schema, has no cost, or echoes an option other than the one sent.
    func testTheLiveCheckNeedsTheExactSchemaTheCostAndMatchingOptions() async throws {
        func run(_ line: @escaping (String) -> ProviderJSON) async throws -> (BatchLiveCheck.Result, BatchLiveCheck.Evidence, BatchFixture) {
            let f = try BatchFixture(verified: false)
            let fake = f.fake
            fake.result = { id, _ in line(id) }
            var check = BatchLiveCheck(http: fake, keys: FakeKeys(), route: f.route, model: "grok-4.7", tmp: f.tmp)
            check.wait = { _ in fake.complete() }
            let (result, evidence) = await check.runReporting()
            return (result, evidence, f)
        }
        func echoing(_ body: ProviderJSON, _ key: String, _ value: ProviderJSON) -> ProviderJSON {
            guard case .object(var object) = body else { return body }
            object[key] = value
            return .object(object)
        }
        let third = FakeXAIBatch.completedLine("check-3", body: echoing(FakeXAIBatch.responsesBody("{\"o", status: "incomplete"), "max_output_tokens", .number(1)))
        func with(_ first: ProviderJSON) -> (String) -> ProviderJSON {
            { id in id == "check-3" ? third : FakeXAIBatch.completedLine(id, body: id == "check-1" ? first : FakeXAIBatch.responsesBody("{\"ok\":true}")) }
        }
        let good = echoing(echoing(FakeXAIBatch.responsesBody("{\"ok\":false}"), "max_output_tokens", .number(256)), "store", .bool(false))
        let (verified, evidence, f) = try await run(with(good))
        XCTAssertEqual(verified, .verified)
        XCTAssertEqual(f.route.state, .verified)
        XCTAssertEqual(evidence.schemaValid.prefix(2), [true, true])
        XCTAssertEqual(evidence.costPresent, [true, true, true])
        XCTAssertTrue(evidence.thirdIncomplete)
        XCTAssertTrue(evidence.keyPaths[0].contains("usage.cost_in_usd_ticks"))
        XCTAssertFalse(evidence.keyPaths.joined().contains { $0.contains("false") || $0.contains("true") }, "key paths only, no values")
        for (body, code) in [(FakeXAIBatch.responsesBody("{\"wrong\":123}"), "check_line_1"),
                             (FakeXAIBatch.responsesBody("{\"ok\":true,\"extra\":1}"), "check_line_1"),
                             (FakeXAIBatch.responsesBody("{\"ok\":true}", ticks: nil), "check_cost_1"),
                             (echoing(FakeXAIBatch.responsesBody("{\"ok\":true}"), "max_output_tokens", .number(999)), "check_options_1"),
                             (echoing(FakeXAIBatch.responsesBody("{\"ok\":true}"), "store", .bool(true)), "check_options_1"),
                             (echoing(FakeXAIBatch.responsesBody("{\"ok\":true}"), "reasoning", .object(["effort": .string("high")])), "check_options_1")] {
            let (result, _, g) = try await run(with(body))
            XCTAssertEqual(result, .off(code))
            XCTAssertEqual(g.route.state, .off)
            XCTAssertEqual(g.fake.liveFiles.count, 0)
        }
        let (wrong, seen, _) = try await run(with(FakeXAIBatch.responsesBody("{\"wrong\":123}")))
        XCTAssertEqual(wrong, .off("check_line_1"))
        XCTAssertEqual(seen.schemaValid, [false])
    }

    /// Claude C17. Catches: the production HTTP seam following a redirect, or uploading anything
    /// but the file it was given.
    func testURLSessionBatchHTTPRefusesRedirectsAndUploadsTheFile() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchHTTPStub.self]
        BatchHTTPStub.seen.value = []
        let http = URLSessionBatchHTTP(configuration: configuration)
        let (data, response) = try await http.send(URLRequest(url: URL(string: "https://batch-fixture.invalid/redirect")!))
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(data, Data("refused".utf8))
        XCTAssertEqual(BatchHTTPStub.seen.value.map(\.url), ["https://batch-fixture.invalid/redirect"], "the redirect target is never requested")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("p9-upload-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = Data("--b\r\nline one\r\n--b--\r\n".utf8)
        try bytes.write(to: file)
        var upload = URLRequest(url: URL(string: "https://batch-fixture.invalid/v1/files")!)
        upload.httpMethod = "POST"
        let (body, ok) = try await http.upload(upload, fromFile: file)
        XCTAssertEqual(ok.statusCode, 200)
        XCTAssertEqual(XAIBatchWire.fileID(body), "file-1")
        XCTAssertEqual(BatchHTTPStub.seen.value.last?.body, bytes, "the body is the file")
    }

    /// Claude C17. Catches: the switch turned on through the transport leaving a batch upload
    /// running (only the worker's own method was tested).
    func testTheTransportsSwitchCancelsTheBatchUploadInFlight() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let w = await f.worker()
        let onDevice = f.onDevice
        let transport = ProcessingTransport(queue: f.q.queue, http: FakeProcessingHTTP { _, _ in (Data(), 500, [:]) }, keys: FakeKeys(), pauses: f.q.pauses,
                                            isOnDeviceOnly: { onDevice.value }, now: { f.q.now }, batch: w)
        let once = Flag()
        f.fake.duringUpload = {
            guard !once.value else { return }
            once.value = true
            onDevice.value = true
            await transport.onDeviceOnlyChanged()
        }
        try await transport.run()
        XCTAssertEqual(f.fake.files.count, 0, "the upload was cancelled before anything was stored")
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0)
        // A collected submission's file is not deleted while the switch is on.
        let g = try BatchFixture()
        try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        g.fake.complete()
        g.fake.fail("DELETE", "/v1/files/", status: 500)
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertEqual(try g.submission(), ["collected"])
        XCTAssertNil(try g.stamps("file_deleted_at")[0])
        let deletes = g.fake.calls("DELETE", "/v1/files/")
        g.onDevice.value = true
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertEqual(g.fake.calls("DELETE", "/v1/files/"), deletes, "nothing is sent with the switch on")
        g.onDevice.value = false
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertNotNil(try g.stamps("file_deleted_at")[0])
    }

    /// Claude C17. Catches: the runtime's closures not reaching the worker and queue: the batch
    /// seam, the route's state, the threshold from its defaults, and the background pass's poll.
    @MainActor
    func testTheRuntimeWiresTheBatchSeamRouteThresholdAndRefreshPass() async throws {
        let f = try BatchFixture(verified: false)
        f.q.settings = .init(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
        let fake = FakeOpenRouterBatch()
        f.defaults.set("openrouter", forKey: "processing.provider")
        f.defaults.set("x-ai/grok-4.7", forKey: "processing.model.openrouter")
        let first = try f.batchConversation("first words", at: 1_000)
        let http = FakeProcessingHTTP { _, _ in (router(FakeXAIBatch.validText), 200, [:]) }
        let runtime = ProcessingRuntime(database: f.q.database, defaults: f.defaults, http: http, batchHTTP: fake, keys: FakeKeys(),
                                        uploads: f.q.uploads, now: { f.q.now }, jobSettings: { .openRouterFixture })
        try await runtime.transport.run()
        XCTAssertEqual(http.uploads.count, 1, "an unverified route sends the batch job live")
        XCTAssertEqual(fake.calls.count, 0)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM run WHERE target=? AND via_batch=0", [String(first)]), 1, "a live run is not via batch")
        // The threshold is read from the runtime's defaults.
        SpendThreshold(defaults: f.defaults).set(1)
        let replaced = try f.batchConversation("replace me", at: 4 * hour, reason: "transcript_replaced")
        try await runtime.transport.run()
        XCTAssertEqual(try f.jobState(replaced), "held")
        XCTAssertEqual(http.uploads.count, 1)
        // Verified, under the threshold: batched through the injected seam; the background pass polls.
        SpendThreshold(defaults: f.defaults).set(1_000_000_000_000)
        f.route.set(.verified)
        let later = try f.batchConversation("later words", at: 8 * hour)
        try await runtime.transport.run()
        XCTAssertEqual(try f.jobState(later), "batched")
        fake.finish()
        f.q.now += 1_000
        await runtime.refreshPass()
        XCTAssertEqual(try f.jobState(later), "done")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM run WHERE target=? AND via_batch=1", [String(later)]), 1)
    }

    // MARK: Row P9: late results, multipart, caps

    func testALateLineForADoneJobIsNotApplied() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        _ = try await f.worker().pass()
        let submission = try submissionID(f)
        try f.q.write { db in try f.q.queue.settleBatch(db, submission: submission, live: true, now: f.q.now) }
        let job = try XCTUnwrap(f.q.jobs(id).last)
        try f.write { db in try db.execute(sql: "UPDATE job SET state='done' WHERE id=?", arguments: [job.id]) }
        let receipt = try f.write { db in
            try f.q.queue.receiveBatch(db, submission: submission, customID: job.key,
                                       outcome: BatchResultParser.parse(line: FakeXAIBatch.completedLine(job.key), model: "grok-4.7"), now: f.q.now)
        }
        XCTAssertEqual(receipt, .ignored)
        XCTAssertEqual(try f.jobState(id), "done")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE id=? AND response_body IS NOT NULL", [job.id]), 0)
    }

    func testAMultipartGenerationIsBatchedWholeAndAppliesOnlyWhenEveryPartIsIn() async throws {
        let f = try BatchFixture()
        f.q.queue.estimateTokens = { $0.contains("LONG") ? 50_000 : 1 }
        let id = try f.q.conversation(Self.longLines)
        try f.write { db in try db.execute(sql: "UPDATE job SET route='batch' WHERE target=?", arguments: [String(id)]) }
        let w = await f.worker()
        _ = try await w.pass()
        let parts = try f.q.jobs(id)
        XCTAssertEqual(parts.map(\.state), ["batched", "batched"])
        XCTAssertEqual(f.fake.batches.count, 1)
        XCTAssertEqual(Set(f.fake.batches[0].lines.map(\.customID)), Set(parts.map(\.key)), "both parts in one file")
        f.fake.complete(only: [parts[0].key])
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.q.jobs(id).map(\.state), ["received", "batched"])
        XCTAssertEqual(try f.q.queue.applyReady(), 0, "half a generation applies nothing")
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.q.queue.applyReady(), 1)
        XCTAssertEqual(try f.q.jobs(id).map(\.state), ["done", "done"])
        XCTAssertGreaterThan(try f.q.count("SELECT count(*) FROM run WHERE target=? AND via_batch=1 AND applied=1", [String(id)]), 0)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM run WHERE target=? AND via_batch=0", [String(id)]), 0)
    }

    func testTheCapsSendAnOversizedLineLiveAndLeaveWhatDoesNotFitForTheNextFile() async throws {
        let f = try BatchFixture()
        f.q.queue.batchCaps = (lines: 2, fileBytes: 48_000_000, lineBytes: 25_000_000)
        let ids = [try f.batchConversation("one", at: 1_000), try f.batchConversation("two", at: 4 * hour), try f.batchConversation("three", at: 8 * hour)]
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 1)
        XCTAssertEqual(f.fake.batches[0].lines.count, 2)
        let third = try XCTUnwrap(f.q.jobs(ids[2]).last)
        XCTAssertEqual(third.state, "queued"); XCTAssertEqual(third.route, "batch")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 2)
        XCTAssertEqual(f.fake.batches[1].lines.map(\.customID), [third.key], "the next file")
        // One line over the byte cap goes live; nothing is sent to the batch route.
        let g = try BatchFixture()
        g.q.queue.batchCaps = (lines: 1_000, fileBytes: 48_000_000, lineBytes: 10)
        let big = try g.batchConversation()
        _ = try await g.worker().pass()
        XCTAssertEqual(g.fake.log.count, 0)
        XCTAssertEqual(try g.q.jobs(big).last?.route, "live")
        XCTAssertEqual(try g.jobState(big), "queued")
    }
}

/// Serves every request in memory (never the network): `/redirect` answers 302, anything else
/// `{"id":"file-1"}`. Records each URL and body.
final class BatchHTTPStub: URLProtocol, @unchecked Sendable {
    struct Seen { let url: String; let body: Data }
    static let seen = Box<[Seen]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        Self.seen.value.append(Seen(url: url.absoluteString, body: body))
        if url.path == "/redirect" {
            let destination = URL(string: "https://redirect-fixture.invalid/elsewhere")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": destination.absoluteString])!
            var redirected = request
            redirected.url = destination
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("refused".utf8))
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{\"id\":\"file-1\"}".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9 fix 3: the third round's findings (Codex P1 and P2 of `p9-codex3-final`, Muse New A to D of
/// `p9-muse3`), each with a test that fails without its fix. Nothing reaches the network: every
/// request goes to `FakeXAIBatch`.
final class BatchFix3Tests: XCTestCase {
    private let hour: Int64 = 3_600_000
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let fixedName = "recap-fixed-0003"

    private func key(_ f: BatchFixture, _ conversation: Int64) throws -> String { try XCTUnwrap(f.q.jobs(conversation).last?.key) }
    private func cancels(_ f: BatchFixture, _ id: String) -> Int { f.fake.log.filter { $0.method == "POST" && $0.path == "/v1/batches/\(id):cancel" }.count }
    /// Full batch-list reads (not a batch's own GET, whose path also starts with `/v1/batches`).
    private func lists(_ f: BatchFixture) -> Int { f.fake.log.filter { $0.method == "GET" && $0.path == "/v1/batches" }.count }
    private func total(_ f: BatchFixture) throws -> Int64 { try f.read { try SpendLedger.total($0, now: f.q.now, timeZone: self.utc) } }
    private func duplicateRow(_ f: BatchFixture, _ id: String) throws -> (cancelled: Int64?, settled: Int64?) {
        let row = try XCTUnwrap(f.q.rows("SELECT cancelled_at,settled_at FROM batch_duplicate WHERE batch_id=?", [id]).first)
        return (row["cancelled_at"], row["settled_at"])
    }
    private func liveRecapFiles(_ f: BatchFixture) -> Int { f.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count }
    /// A submission left `creating` under `fixedName` with its file uploaded; returns the file id.
    private func creating(_ f: BatchFixture) async throws -> String {
        let w = await f.worker(hook: { if case .fileIDSaved = $0 { throw SimulatedKill() } }, name: { [fixedName] in fixedName })
        do { _ = try await w.pass(); XCTFail("expected the kill") } catch is SimulatedKill {}
        try f.reopen()
        return try XCTUnwrap(f.q.rows("SELECT input_file_id FROM batch_submission").first?["input_file_id"] as String?)
    }

    // MARK: - Codex P1: a lost create is reconciled after a successful retry

    /// Catches: create A reaches xAI but its response is lost; two lists miss it (they lag); the
    /// retry creates B, which opens directly with no duplicates; nothing ever listed the name
    /// again, so A, once visible, ran and billed with no duplicate row, no cancel and no cost.
    /// Now the unmatched create keeps the name listed across a relaunch and after B is
    /// collected; A is registered, cancelled once and charged once, and its output never applied.
    func testALostCreateFoundAfterASuccessfulRetryIsCancelledAndChargedOnce() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let ka = try key(f, a)
        f.fake.listLags = true
        f.fake.loseCreateResponses = 1
        let named = { [fixedName] in fixedName }
        let w = await f.worker(name: named)
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 1, "create A made the batch")
        let lost = try XCTUnwrap(f.fake.batches.first?.id)
        XCTAssertEqual(try f.submission(), ["creating"], "A's response was lost")
        f.q.now += 60_000
        _ = try await w.pass()
        f.q.now += BatchWorker.missWindow
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 2, "two misses, then the retry made B")
        let kept = try XCTUnwrap(f.fake.batches.last?.id)
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try f.submission("batch_id"), [kept])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate"), 0, "B opened with no duplicate known")

        // B finishes and is collected after a relaunch; A is still running, still unlisted.
        f.fake.complete(in: kept)
        try f.reopen()
        f.q.now += BatchWorker.pollInterval
        let before = lists(f)
        _ = try await f.worker(name: named).pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try [a, b].map(f.jobState), ["received", "received"])
        XCTAssertGreaterThan(lists(f), before, "the name is still listed: one create is unmatched")
        XCTAssertNotNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) }, "an unmatched create keeps a refresh asked for")
        XCTAssertEqual(try total(f), 200_000)

        // A finished a's line (paid) and now shows in the list.
        f.fake.complete(only: [ka], in: lost)
        f.fake.reveal()
        try f.reopen()
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker(name: named).pass()
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate WHERE batch_id=?", [lost]), 1, "A registered as a duplicate")
        XCTAssertEqual(cancels(f, lost), 1)
        XCTAssertEqual(f.fake.batches.first { $0.id == lost }?.cancelled, true)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=? AND cost_microusd=100000 AND cost_source='provider'", [lost]), 1)
        XCTAssertEqual(try total(f), 300_000, "B's two lines and A's one")
        XCTAssertNotNil(try duplicateRow(f, lost).settled, "nothing pending after the cancel, every page read")
        XCTAssertEqual(try [a, b].map(f.jobState), ["received", "received"], "A's output is never applied")

        // Charged once; both creates are matched, so the name is no longer listed.
        let listed = lists(f)
        try f.reopen()
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker(name: named).pass()
        XCTAssertEqual(lists(f), listed, "every create matched: the reconcile is over")
        XCTAssertEqual(cancels(f, lost), 1)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=?", [lost]), 1)
        XCTAssertEqual(try total(f), 300_000)
        XCTAssertNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) })
    }

    /// R149 supersedes the observed-window cutoff: a create that made nothing leaves one
    /// unmatched create. Even a reported 24 h window cannot shorten the seven-day listing bound.
    func testTheReconcileEndsOnlyWithAListSevenDaysAfterTheLastCreate() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-12T14:02:00Z") // create_time t0, so xAI reports a 24 h window
        try f.batchConversation()
        f.fake.fail("POST", "/v1/batches", status: 500) // the first create makes nothing
        let w = await f.worker(name: { [fixedName] in fixedName })
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 0)
        f.q.now += 60_000
        _ = try await w.pass()
        f.q.now += BatchWorker.missWindow
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"])
        let lastCreate = try XCTUnwrap(f.stamps("last_create_at").first ?? nil)
        XCTAssertEqual(lastCreate, f.q.now)
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.stamps("reconcile_until"), [lastCreate + 7 * 24 * hour])
        f.q.now = lastCreate + 7 * 24 * hour - BatchWorker.pollInterval
        let before = lists(f)
        _ = try await w.pass()
        XCTAssertEqual(lists(f), before + 1, "still listed just before the window ends")
        XCTAssertEqual(try f.stamps("reconciled_at"), [nil])
        XCTAssertNotNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) })
        f.q.now = lastCreate + 7 * 24 * hour
        _ = try await w.pass()
        XCTAssertEqual(lists(f), before + 2, "one full list at the window's end")
        XCTAssertEqual(try f.stamps("reconciled_at"), [f.q.now])
        XCTAssertNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) })
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(lists(f), before + 2, "never listed again")
    }

    // MARK: - Codex P2, Muse New C: a refused cancel is not an acknowledgement

    /// Catches: `cancelBatch` swallowing every refusal and stamping `cancelling`, so a deadline
    /// cancel xAI refused was never sent again and the paid batch ran on. Now the batch stays
    /// `open` and due, and the next pass (after a relaunch) sends the cancel again.
    func testARefusedDeadlineCancelIsSentAgainAfterARelaunch() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-11T21:02:00Z") // t0 + 7 h: deadline t0 + 1 h
        f.fake.slowCancel = true
        let a = try f.batchConversation()
        _ = try await f.worker().pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.q.now = t0 + hour
        f.fake.fail("POST", "/v1/batches/\(id):cancel", status: 400)
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, id), 1)
        XCTAssertEqual(try f.submission(), ["open"], "a 400 is not an acknowledgement")
        XCTAssertEqual(try f.submission("error"), [nil])
        XCTAssertEqual(f.fake.batches.first?.cancelled, false)
        XCTAssertEqual(try f.jobState(a), "batched", "nothing goes live")
        try f.reopen()
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, id), 2, "sent again")
        XCTAssertEqual(try f.submission(), ["cancelling"])
        XCTAssertEqual(try f.submission("error"), ["deadline"])
        XCTAssertEqual(f.fake.batches.first?.cancelled, true)
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, id), 2, "accepted once: never sent again")
        XCTAssertEqual(try f.jobState(a), "batched", "R74: still pending after the cancel")
    }

    /// Catches: the purge treating a refused cancel as done, so a batch holding forgotten words
    /// kept running at xAI. The file is deleted at once all the same (C8); the cancel is sent
    /// again, after a relaunch, until xAI accepts it.
    func testARefusedPurgeCancelIsSentAgainAndTheFileIsDeletedAnyway() async throws {
        let f = try BatchFixture()
        f.fake.slowCancel = true
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        _ = try await f.worker().pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        try f.write { db in try db.execute(sql: "UPDATE batch_submission SET purge_remote=1") } // as Forget marks it (R76)
        f.fake.fail("POST", "/v1/batches/\(id):cancel", status: 400)
        f.q.now += 1_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, id), 1)
        XCTAssertEqual(try f.submission(), ["open"], "a refusal is not an acknowledgement")
        XCTAssertEqual(try f.stamps("purge_remote"), [1], "the mark stays until the cancel is accepted")
        XCTAssertEqual(f.fake.batches.first?.cancelled, false)
        XCTAssertEqual(liveRecapFiles(f), 0, "the forgotten file is deleted though the cancel was refused")
        XCTAssertEqual(try [a, b].map(f.jobState), ["batched", "batched"])
        try f.reopen()
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, id), 2, "sent again")
        XCTAssertEqual(f.fake.batches.first?.cancelled, true)
        XCTAssertEqual(try f.submission(), ["cancelling"])
        XCTAssertEqual(try f.submission("error"), ["purge"])
        XCTAssertEqual(try f.stamps("purge_remote"), [0], "nothing remote left to do")
    }

    // MARK: - Muse New B: a 404 settles only once confirmed, and never before the results are read

    /// Catches: one 404 on the batch settling it at once, sending its pending member live while
    /// xAI still runs it. A single lagging 404 settles nothing; the batch reappears, the good read
    /// clears the first 404, and a later isolated 404 starts the window again.
    func testASingleLagging404SettlesNothingAndTheBatchReappears() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.fake.complete(only: [try key(f, a)])
        f.q.now += BatchWorker.pollInterval
        f.fake.fail("GET", "/v1/batches/\(id)", status: 404)
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"], "one 404 settles nothing")
        XCTAssertEqual(try f.jobState(a), "received", "the results were read first")
        let jb = try XCTUnwrap(f.q.jobs(b).last)
        XCTAssertEqual(jb.state, "batched"); XCTAssertEqual(jb.route, "batch", "nothing sent live")
        XCTAssertNotNil(try f.stamps("gone_at").first ?? nil)
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("gone_at"), [nil], "a good read clears the first 404")
        f.q.now += BatchWorker.pollInterval // more than R73's window after the first 404
        f.fake.fail("GET", "/v1/batches/\(id)", status: 404)
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"], "an isolated 404 after a good read is a first 404 again")
        XCTAssertEqual(try f.jobState(b), "batched")
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.submission("error"), [nil])
        XCTAssertEqual(try [a, b].map(f.jobState), ["received", "received"])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt"), 2, "nothing was sent twice")
    }

    /// Catches: a 404 settling without reading results, so a line xAI finished was sent live
    /// again and its charge never recorded. The completed line is read and charged at the first
    /// 404; the batch settles at a second 404 a window later, only the unfinished member goes
    /// live. And after xAI's own reported expiry, a single 404 is confirmation.
    func testLinesReadBeforeAConfirmed404AreKeptAndCharged() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.fake.complete(only: [try key(f, a)])
        f.q.now += BatchWorker.pollInterval
        f.fake.fail("GET", "/v1/batches/\(id)", status: 404)
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "received")
        XCTAssertEqual(try total(f), 100_000, "the finished line is charged")
        f.fake.vanish(id)
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"], "a second 404, a window later: confirmed")
        XCTAssertEqual(try f.submission("error"), ["gone"])
        XCTAssertEqual(try f.jobState(a), "received", "kept")
        XCTAssertEqual(try total(f), 100_000)
        let jb = try XCTUnwrap(f.q.jobs(b).last)
        XCTAssertEqual(jb.state, "queued"); XCTAssertEqual(jb.route, "live"); XCTAssertEqual(jb.error, "batch_no_result")

        // Past the expiry xAI reported, one 404 is enough.
        let g = try BatchFixture()
        g.fake.expireTime = .string("2026-11-11T21:02:00Z") // t0 + 7 h
        let ga = try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        let gid = try XCTUnwrap(g.fake.batches.first?.id)
        XCTAssertEqual(try g.stamps("xai_expires_at"), [t0 + 7 * hour])
        g.fake.vanish(gid)
        g.q.now = t0 + 7 * hour + 1
        _ = try await w2.pass()
        XCTAssertEqual(try g.submission(), ["collected"])
        XCTAssertEqual(try g.submission("error"), ["gone"])
        XCTAssertEqual(try g.q.jobs(ga).last?.route, "live")
    }

    /// Catches: a 404 on a duplicate's cancel settling it, though it was listed moments before,
    /// so it was never cancelled again nor collected. The cancel is sent again until a GET
    /// confirms absence; here the batch is visible, so the cancel is accepted and it is collected.
    func testADuplicateCancel404IsRetriedWhileTheBatchIsVisible() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation()
        let file = try await creating(f)
        _ = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"), linesFrom: file)
        let duplicate = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:03:00Z"), linesFrom: file)
        f.fake.slowCancel = true
        f.fake.fail("POST", "/v1/batches/\(duplicate):cancel", status: 404)
        _ = try await f.worker().pass()
        XCTAssertNil(try duplicateRow(f, duplicate).cancelled)
        XCTAssertNil(try duplicateRow(f, duplicate).settled, "a cancel-404 on a batch just listed is not proof it is gone")
        XCTAssertEqual(f.fake.batches.first { $0.id == duplicate }?.cancelled, false)
        try f.reopen()
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, duplicate), 2, "sent again")
        XCTAssertNotNil(try duplicateRow(f, duplicate).cancelled)
        XCTAssertNil(try duplicateRow(f, duplicate).settled, "R74: still pending")
        XCTAssertEqual(f.fake.batches.first { $0.id == duplicate }?.cancelled, true)
        f.fake.complete(only: [try key(f, a)], in: duplicate)
        f.fake.drainCancel()
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker().pass()
        XCTAssertNotNil(try duplicateRow(f, duplicate).settled)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=?", [duplicate]), 1, "its finished line is charged")
    }

    // MARK: - Muse New A: duplicates are reserved, and an unestimable model fails closed

    /// Catches: `inFlight` reserving nothing for a duplicate, a second paid run of the same
    /// members. The kept batch is collected, so its members are costed; the unsettled duplicate's
    /// two uncharged lines are reserved, and a replacement that would fit under the threshold
    /// beside one of them, but not two, is held.
    func testAnUnsettledDuplicatesPendingLinesPushANewReplacementOver() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let file = try await creating(f)
        let kept = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"), linesFrom: file)
        let duplicate = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:03:00Z"), linesFrom: file)
        f.fake.slowCancel = true
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertNotNil(try duplicateRow(f, duplicate).cancelled)
        f.fake.complete(in: kept)
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try [a, b].map(f.jobState), ["received", "received"])
        XCTAssertNil(try duplicateRow(f, duplicate).settled, "still pending at xAI")
        let model = try XCTUnwrap(f.q.jobs(a).last?.model)
        let each = try XCTUnwrap(try f.read { try SpendEstimate.perJob($0, provider: "xai", model: model, batch: true, price: { _ in nil }) })
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 2 * each, "the duplicate's two uncharged lines")
        let spent = try total(f)
        f.q.queue.holdReplacements = { [utc] db, reserved in
            try SpendLedger.over(db, now: f.q.now, timeZone: utc, threshold: spent + each, reserved: reserved)
        }
        let c = try f.batchConversation("three replacement", at: 8 * hour, reason: "transcript_replaced")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(c), "held")
        XCTAssertEqual(try f.q.jobs(c).last?.error, "held_spend")
        XCTAssertEqual(f.fake.batches.count, 2, "no new file")
    }

    /// Catches: `inFlight` adding zero for a model it cannot estimate, as right after a model
    /// switch, so replacements went out against a total that showed none of the running batch.
    /// Now the gate fails closed (the batch route and the live gate both hold) until the batch's
    /// costs are recorded.
    func testAJustSwitchedModelWithNoEstimateHoldsReplacements() async throws {
        let f = try BatchFixture()
        let old = try f.q.conversation([("old model words", 1_000, 3_000)])
        try f.write { db in
            let job = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM job WHERE target=?", arguments: [String(old)]))
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,cached_tokens,output_tokens,cost_microusd,cost_source) VALUES(?,1,2,'ok',1000,0,100,1,'provider')",
                           arguments: [job])
            try db.execute(sql: "UPDATE job SET state='done' WHERE id=?", arguments: [job])
        }
        f.q.settings.model = "grok-switched"
        let a = try f.batchConversation("new model words", at: 4 * hour)
        XCTAssertEqual(try f.q.jobs(a).last?.model, "grok-switched")
        f.q.queue.holdReplacements = { [utc] db, reserved in
            try SpendLedger.over(db, now: f.q.now, timeZone: utc, threshold: 50_000_000, reserved: reserved)
        }
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "batched", "a new conversation is never held")
        XCTAssertNil(try f.read { try SpendHolds.inFlight($0) }, "no estimate for the model in flight")
        let c = try f.batchConversation("batch replacement", at: 8 * hour, reason: "transcript_replaced")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(c), "held", "far under the threshold, but the work in flight cannot be estimated")
        XCTAssertEqual(f.fake.batches.count, 1)
        let d = try f.q.conversation([("live replacement", 12 * hour, 12 * hour + 2_000)])
        try f.write { db in try db.execute(sql: "UPDATE job SET reason='transcript_replaced' WHERE target=?", arguments: [String(d)]) }
        XCTAssertNil(try f.q.queue.prepare(jobID: try XCTUnwrap(f.q.jobs(d).last?.id), gate: { true }), "the live gate holds too")
        XCTAssertEqual(try f.jobState(d), "held")
        // Once the batch's line has its cost, nothing unestimable is in flight and the holds lift.
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "received")
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 0)
        f.q.now += 1_000 // the hold sweep runs at the start of a pass, before that pass's poll
        _ = try await w.pass()
        XCTAssertNotEqual(try f.jobState(c), "held")
        XCTAssertNotEqual(try f.jobState(d), "held")
    }

    // MARK: - Muse New D: a member dropped unsent never purges the submission

    /// Catches: Forget's membership purge marking a submission for a member that was dropped
    /// before the upload (its generation retired between the submission and the file), so a
    /// later forget of that generation cancelled an innocent batch. A member that was sent still
    /// marks it.
    func testAMemberDroppedBeforeTheUploadNeverPurgesTheSubmission() async throws {
        let f = try BatchFixture()
        f.fake.slowCancel = true
        let x = try f.batchConversation("dropped words", at: 1_000), y = try f.batchConversation("sent words", at: 4 * hour)
        let xJob = try XCTUnwrap(f.q.jobs(x).last), yJob = try XCTUnwrap(f.q.jobs(y).last)
        let w = await f.worker(hook: { [f] step in
            if case .submitted = step {
                try f.write { db in try db.execute(sql: "UPDATE job SET desired=0 WHERE id=?", arguments: [xJob.id]) }
            }
        })
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.first?.lines.map(\.customID), [yJob.key], "x was dropped before the upload")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_member WHERE job_id=? AND dropped_at IS NOT NULL", [xJob.id]), 1)
        try f.write { db in try ForgetSteps.purgeBatchFiles(db, generation: xJob.generation) }
        XCTAssertEqual(try f.stamps("purge_remote"), [0], "x was never in the uploaded file")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.first?.cancelled, false, "the innocent batch is not cancelled")
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try f.jobState(y), "batched")
        try f.write { db in try ForgetSteps.purgeBatchFiles(db, generation: yJob.generation) }
        XCTAssertEqual(try f.stamps("purge_remote"), [1], "a member that was sent still marks it")
    }
}

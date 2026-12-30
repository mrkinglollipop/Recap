import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9 fix 2: the second round's findings (Codex 1 to 5 and C18 of `p9-codex2-final`, Muse New 1
/// to 4 of `p9-muse2`), each with a test that fails without its fix.
final class BatchFix2Tests: XCTestCase {
    private let hour: Int64 = 3_600_000
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let fixedName = "recap-fixed-0002"

    private func key(_ f: BatchFixture, _ conversation: Int64) throws -> String { try XCTUnwrap(f.q.jobs(conversation).last?.key) }
    private func cancels(_ f: BatchFixture, _ id: String) -> Int { f.fake.log.filter { $0.path == "/v1/batches/\(id):cancel" }.count }
    private func openAttempts(_ f: BatchFixture) throws -> Int { try f.q.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL") }

    // MARK: - Codex 2: the due cancel never waits on reading results

    /// Catches: a results page that fails (500, or a body that does not parse) at the cancel
    /// deadline or at the batch's end throwing before the cancel, so the paid batch keeps running
    /// for as long as the read keeps failing. The cancel goes out anyway, nothing goes live, and
    /// the next read keeps the completed line.
    func testAFailedResultsReadAtTheDeadlineOrTheEndStillCancelsAndSendsNothingLive() async throws {
        for (place, expiry, due) in [("deadline", "2026-11-11T21:02:00Z", t0 + hour), ("end", "2026-11-14T22:02:00Z", t0 + 72 * hour)] {
            for (failure, status) in [("500", 500), ("unparseable", 200)] {
                let label = "\(place), \(failure)"
                let f = try BatchFixture()
                f.fake.expireTime = .string(expiry) // t0 + 7 h (deadline t0 + 1 h), or t0 + 80 h (deadline and end t0 + 72 h)
                f.fake.slowCancel = true
                let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
                let w = await f.worker()
                _ = try await w.pass()
                let id = try XCTUnwrap(f.fake.batches.first?.id)
                f.fake.complete(only: [try key(f, a)])
                f.q.now = due
                f.fake.fail("GET", "/v1/batches/\(id)/results", status: status)
                _ = try await w.pass()
                XCTAssertEqual(cancels(f, id), 1, "\(label): cancelled though the read failed")
                XCTAssertEqual(f.fake.batches.first?.cancelled, true, label)
                XCTAssertEqual(try f.submission(), ["cancelling"], label)
                XCTAssertEqual(try f.submission("error"), [place == "end" ? "abandoned" : "deadline"], label)
                XCTAssertEqual(try [a, b].map(f.jobState), ["batched", "batched"], "\(label): nothing unread goes live")
                XCTAssertEqual(try openAttempts(f), 2, label)
                f.q.now += 60_000
                _ = try await w.pass()
                XCTAssertEqual(try f.jobState(a), "received", "\(label): the paid line is read at the next pass")
                XCTAssertEqual(try f.jobState(b), "batched", "\(label): R74, still pending")
                XCTAssertEqual(cancels(f, id), 1, "\(label): one cancel")
            }
        }
    }

    // MARK: - Codex 3: no paid replay on a local timer

    /// Catches the six-hour fallback (`endGrace`): xAI reports expiry at hour 80, the app's end is
    /// hour 72, the cancel leaves a line pending, and at hour 78 the line was sent live while the
    /// batch could still finish and bill it. Now nothing settles until xAI's own expiry passes;
    /// with no expiry reported at all, nothing settles on the local end either.
    func testABatchStillPendingIsNeverReplayedBeforeTheExpiryXAIReports() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-14T22:02:00Z") // t0 + 80 h
        f.fake.slowCancel = true
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.fake.complete(only: [try key(f, a)])
        f.q.now = t0 + 72 * hour
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["cancelling"])
        f.q.now = t0 + 78 * hour + 1 // past the local end + 6 h
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["cancelling"], "a local timer alone settles nothing")
        XCTAssertEqual(try f.jobState(b), "batched", "R74: pending before xAI's expiry, so not live")
        XCTAssertEqual(try f.jobState(a), "received")
        f.q.now = t0 + 80 * hour + 1 // past the expiry xAI reports
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.submission("error"), ["expired"])
        let jb = try XCTUnwrap(f.q.jobs(b).last)
        XCTAssertEqual(jb.state, "queued"); XCTAssertEqual(jb.route, "live"); XCTAssertEqual(jb.error, "batch_no_result")
        _ = id
        // No expiry reported: the local default (created + 24 h) drives the cancel only.
        let g = try BatchFixture()
        g.fake.slowCancel = true
        let ga = try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        g.q.now = t0 + 24 * hour
        _ = try await w2.pass()
        XCTAssertEqual(try g.submission(), ["cancelling"])
        g.q.now = t0 + 72 * hour
        _ = try await w2.pass()
        XCTAssertEqual(try g.jobState(ga), "batched", "never live while xAI still shows it pending")
        g.fake.drainCancel()
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertEqual(try g.submission(), ["collected"])
        XCTAssertEqual(try g.q.jobs(ga).last?.route, "live")
    }

    /// Catches `batch_results_unread`: past the end and its grace, a results page that fails was
    /// swallowed and the paid, completed line sent live. Now the read is tried again until it
    /// works; the completed line is kept, only the line with no result goes live.
    func testAResultsFailurePastTheEndIsNeverSwallowedIntoALiveRetry() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-14T22:02:00Z") // t0 + 80 h
        f.fake.slowCancel = true
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        let id = try XCTUnwrap(f.fake.batches.first?.id)
        f.q.now = t0 + 72 * hour
        _ = try await w.pass()
        f.fake.complete(only: [try key(f, a)], in: id) // a request running at the cancel finishes (R74)
        f.fake.drainCancel()
        f.q.now = t0 + 79 * hour // past the end and the old 6 h grace
        f.fake.fail("GET", "/v1/batches/\(id)/results", status: 500)
        _ = try await w.pass()
        XCTAssertEqual(try [a, b].map(f.jobState), ["batched", "batched"], "nothing settles on a failed read")
        XCTAssertEqual(try f.submission(), ["cancelling"])
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "received", "the paid line is kept")
        XCTAssertEqual(try f.q.jobs(b).last?.route, "live")
        XCTAssertEqual(try f.submission(), ["collected"])
        // Past xAI's own expiry too, a failed read still waits.
        let g = try BatchFixture()
        g.fake.expireTime = .string("2026-11-14T22:02:00Z")
        let ga = try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        let gid = try XCTUnwrap(g.fake.batches.first?.id)
        g.fake.complete()
        g.q.now = t0 + 81 * hour
        g.fake.fail("GET", "/v1/batches/\(gid)/results", status: 500)
        _ = try await w2.pass()
        XCTAssertEqual(try g.jobState(ga), "batched")
        XCTAssertNotEqual(try g.submission(), ["collected"])
    }

    /// Catches a failed batch GET after the end being read as "gone" (`batch = nil`), which
    /// settled the batch and sent its lines live. A transient GET, or another refusal, proves
    /// nothing; only a 404 on the batch is absence, confirmed (fix 3, Muse New B) by a second 404
    /// at least R73's window after the first.
    func testATransientBatchGETIsNeverGoneButA404Is() async throws {
        for (status, gone) in [(500, false), (400, false), (404, true)] {
            let f = try BatchFixture()
            f.fake.slowCancel = true
            let a = try f.batchConversation()
            let w = await f.worker()
            _ = try await w.pass()
            let id = try XCTUnwrap(f.fake.batches.first?.id)
            f.q.now = t0 + 24 * hour
            _ = try await w.pass()
            XCTAssertEqual(try f.submission(), ["cancelling"])
            f.q.now = t0 + 31 * hour // past the end + 6 h
            f.fake.fail("GET", "/v1/batches/\(id)", status: status)
            _ = try await w.pass()
            if gone {
                XCTAssertEqual(try f.submission(), ["cancelling"], "fix 3: one 404 is not yet confirmed")
                XCTAssertEqual(try f.jobState(a), "batched")
                f.fake.vanish(id)
                f.q.now += BatchWorker.missWindow
                _ = try await w.pass()
                XCTAssertEqual(try f.submission(), ["collected"], "404: confirmed absence")
                XCTAssertEqual(try f.submission("error"), ["gone"])
                XCTAssertEqual(try f.q.jobs(a).last?.route, "live")
            } else {
                XCTAssertEqual(try f.submission(), ["cancelling"], "\(status) is not gone")
                XCTAssertEqual(try f.jobState(a), "batched")
                XCTAssertEqual(try openAttempts(f), 1)
            }
        }
    }

    // MARK: - Codex 4, Muse New 2: duplicates are collected for cost and settled only when verified

    /// A submission left `creating` under `fixedName` with its file uploaded; returns the file id.
    private func creating(_ f: BatchFixture) async throws -> String {
        let w = await f.worker(hook: { if case .fileIDSaved = $0 { throw SimulatedKill() } }, name: { [fixedName] in fixedName })
        do { _ = try await w.pass(); XCTFail("expected the kill") } catch is SimulatedKill {}
        try f.reopen()
        return try XCTUnwrap(f.q.rows("SELECT input_file_id FROM batch_submission").first?["input_file_id"] as String?)
    }
    private func duplicateRow(_ f: BatchFixture, _ id: String) throws -> (cancelled: Int64?, settled: Int64?) {
        let row = try XCTUnwrap(f.q.rows("SELECT cancelled_at,settled_at FROM batch_duplicate WHERE batch_id=?", [id]).first)
        return (row["cancelled_at"], row["settled_at"])
    }
    private func month(_ f: BatchFixture) throws -> MonthSpend {
        try f.read { try SpendLedger.month($0, now: f.q.now, timeZone: self.utc, batchUsable: true) }
    }

    /// Catches: a duplicate stamped done on a 2xx cancel (or any refusal) and never read, so its
    /// completed lines' charges never reach the ledger, and a slow cancel lets it run unwatched.
    /// A 400 on cancel is retried; a 2xx is only "requested"; its lines are read for cost only
    /// (never applied), each counted once across re-reads and relaunches; it settles only when a
    /// GET shows nothing pending.
    func testADuplicatesChargesReachTheLedgerOnceAndItSettlesOnlyWhenVerified() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000), b = try f.batchConversation("two", at: 4 * hour)
        let ka = try key(f, a), kb = try key(f, b)
        let file = try await creating(f)
        let kept = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"), linesFrom: file)
        let duplicate = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:03:00Z"), linesFrom: file)
        f.fake.slowCancel = true
        f.fake.complete(only: [ka]) // both batches ran a's line: paid twice
        f.fake.fail("POST", "/v1/batches/\(duplicate):cancel", status: 400)
        _ = try await f.worker().pass()
        XCTAssertEqual(try f.submission("batch_id"), [kept])
        XCTAssertEqual(try duplicateRow(f, duplicate).cancelled, nil, "a 400 is not an acknowledgement")
        XCTAssertEqual(try duplicateRow(f, duplicate).settled, nil)
        XCTAssertFalse(try XCTUnwrap(f.fake.batches.first { $0.id == duplicate }).cancelled)
        XCTAssertEqual(try month(f).unknownCost, 3, "the two lines in flight, and the unsettled duplicate: a charge not yet known")

        try f.reopen() // a relaunch between the refusal and the retry
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, duplicate), 2, "retried after the 400")
        XCTAssertNotNil(try duplicateRow(f, duplicate).cancelled, "2xx: requested")
        XCTAssertNil(try duplicateRow(f, duplicate).settled, "R74: still pending after the cancel, so not settled")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=? AND cost_microusd=100000 AND cost_source='provider'", [duplicate]), 1)
        XCTAssertEqual(try f.jobState(a), "received", "the kept batch's line")
        XCTAssertEqual(try f.read { try SpendLedger.total($0, now: f.q.now, timeZone: self.utc) }, 200_000, "the kept line and the duplicate's")
        XCTAssertNotNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) }, "an unsettled duplicate keeps a refresh asked for")

        // The duplicate finishes b's line too (it was running at the cancel); it is never applied.
        f.fake.complete(only: [kb], in: duplicate)
        try f.reopen()
        f.q.now += 60_000
        _ = try await f.worker().pass()
        XCTAssertEqual(cancels(f, duplicate), 2, "requested once: never sent again")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=?", [duplicate]), 2, "a re-read page counts once")
        XCTAssertEqual(try f.jobState(b), "batched", "a duplicate's output is never applied")
        XCTAssertNotNil(try duplicateRow(f, duplicate).settled, "nothing pending now, every page read")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=?", [duplicate]), 2)
        let spend = try month(f)
        XCTAssertEqual(spend.xaiMicroUSD, 300_000, "a once in the kept batch, a and b in the duplicate")
        XCTAssertEqual(spend.unknownCost, 1, "only b's line in the kept batch, still in flight")
        XCTAssertEqual(try f.jobState(b), "batched")
        let reads = f.fake.calls("GET", "/v1/batches/\(duplicate)")
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.calls("GET", "/v1/batches/\(duplicate)"), reads, "settled: never read again")
        XCTAssertEqual(try month(f).xaiMicroUSD, 300_000)
        // A 404 on the duplicate's cancel or GET settles it: gone, once a second 404 confirms it (fix 3).
        let g = try BatchFixture()
        try g.batchConversation()
        let gfile = try await creating(g)
        _ = g.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"), linesFrom: gfile)
        let gone = g.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:03:00Z"), linesFrom: gfile)
        g.fake.fail("POST", "/v1/batches/\(gone):cancel", status: 404)
        _ = try await g.worker().pass()
        XCTAssertNil(try duplicateRow(g, gone).settled, "fix 3: a cancel-404 on a batch just listed proves nothing")
        g.fake.vanish(gone)
        g.q.now += 60_000
        _ = try await g.worker().pass()
        XCTAssertNil(try duplicateRow(g, gone).settled, "fix 3: one 404 on the GET is not yet confirmed")
        g.q.now += BatchWorker.missWindow
        _ = try await g.worker().pass()
        XCTAssertNotNil(try duplicateRow(g, gone).settled)
    }

    // MARK: - Muse New 3: recovery never cancels the batch it keeps

    /// Catches: list pages that overlap (as they can while creates land) listing the one batch
    /// twice, so it was opened and also registered as its own duplicate, then cancelled.
    func testOverlappingListPagesNeverMakeTheKeptBatchItsOwnDuplicate() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let file = try await creating(f)
        _ = f.fake.seedBatch(name: "someone-else-1")
        let ours = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"), linesFrom: file)
        _ = f.fake.seedBatch(name: "someone-else-2")
        f.fake.overlapBatchPages = true
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.calls("GET", "/v1/batches"), 2, "two pages, ours (second of three) on both")
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try f.submission("batch_id"), [ours])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate"), 0)
        XCTAssertEqual(cancels(f, ours), 0)
        XCTAssertFalse(try XCTUnwrap(f.fake.batches.first { $0.id == ours }).cancelled)
    }

    // MARK: - Muse New 1: the spend reservation spans every submission in flight

    private let estimate: Int64 = 2_080 // decision 11 at the batch price: (1000 × 2 + 100 × 6) × 0.8, as in Fix 1's reservation test

    /// A replacement with one past `ok` attempt (so its model has an estimate), a threshold one
    /// micro-USD under that estimate (the month is at 0), and pass 1, which batches it.
    private func firstFileJustUnderTheThreshold() async throws -> (BatchFixture, BatchWorker, first: Int64) {
        let f = try BatchFixture()
        let a = try f.batchConversation("first replacement", at: 1_000, reason: "transcript_replaced")
        try f.write { db in
            let job = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM job WHERE target=?", arguments: [String(a)]))
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,cached_tokens,output_tokens,cost_microusd,cost_source) VALUES(?,1,2,'ok',1000,0,100,1,'provider')",
                           arguments: [job])
        }
        let threshold = estimate - 1
        f.q.queue.holdReplacements = { [utc] db, reserved in
            try SpendLedger.over(db, now: f.q.now, timeZone: utc, threshold: threshold, reserved: reserved)
        }
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "batched", "pass 1: nothing in flight yet, under the threshold")
        return (f, w, a)
    }

    /// Catches: each new submission checked against a month total that does not show batches
    /// still in flight, so file after file of replacements goes out under a stale total. The first
    /// pass is just under the threshold and batches; the second holds, by the estimate of the
    /// first file's uncosted line (in the sweep and in the new file).
    func testASecondSubmissionJustUnderTheThresholdHoldsForTheFirstStillInFlight() async throws {
        let (f, w, _) = try await firstFileJustUnderTheThreshold()
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, estimate)
        let b = try f.batchConversation("second replacement", at: 4 * hour, reason: "transcript_replaced")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(b), "held", "pass 2: the first file's line is reserved")
        XCTAssertEqual(try f.q.jobs(b).last?.error, "held_spend")
        XCTAssertEqual(f.fake.batches.count, 1, "no second file")
        // Once the first file's line has its cost, the estimate is no longer reserved for it.
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 0)
    }

    /// The same reservation at the live gate: a live replacement checked while the first file's
    /// line is still uncosted is held.
    func testTheLiveGateReservesWhatIsStillInFlight() async throws {
        let (f, _, _) = try await firstFileJustUnderTheThreshold()
        let c = try f.q.conversation([("live replacement", 8 * hour, 8 * hour + 2_000)])
        try f.write { db in try db.execute(sql: "UPDATE job SET reason='transcript_replaced' WHERE target=?", arguments: [String(c)]) }
        let prepared = try f.q.queue.prepare(jobID: try XCTUnwrap(f.q.jobs(c).last?.id), gate: { true })
        XCTAssertNil(prepared, "held, not sent")
        XCTAssertEqual(try f.jobState(c), "held")
    }

    // MARK: - Codex 5: Improve's confirmation is bound to what it showed

    /// Catches: a plan shown (and confirmed) under one model queued under another with the same
    /// conversations, count and route, so the owner pays for work the confirmation never described.
    func testImproveRefusesTheSameCountUnderAnotherModel() throws {
        let f = try BatchFixture()
        f.q.settings.model = "grok-old"
        let a = try f.q.conversation([("alpha words", 1_000, 3_000)])
        func context(_ model: String) -> ImproveContext {
            ImproveContext(settings: ConversationBuilder.JobSettings(provider: "xai", model: model, effort: "low"),
                           threshold: 50_000_000, timeZone: utc, batchUsable: true)
        }
        let shown = try f.read { try Improve.plan($0, scope: .conversation(a), context: context("grok-4.7"), now: f.q.now) }
        XCTAssertEqual(shown.conversations, [a]); XCTAssertEqual(shown.route, "live")
        XCTAssertEqual(shown.settings.model, "grok-4.7")
        XCTAssertEqual(shown.keys.count, 1)
        XCTAssertThrowsError(try f.write { db in try Improve.queue(db, plan: shown, confirmations: [], context: context("grok-4.8"), now: f.q.now) }) {
            guard case .changed(let fresh)? = $0 as? Improve.Refusal else { return XCTFail("\($0)") }
            XCTAssertEqual(fresh.conversations, [a], "the same count")
            XCTAssertEqual(fresh.settings.model, "grok-4.8")
        }
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE reason='improve'"), 0, "nothing queued under the other model")
        try f.write { db in _ = try Improve.queue(db, plan: shown, confirmations: [], context: context("grok-4.7"), now: f.q.now) }
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE reason='improve' AND model='grok-4.7'"), 1)
    }

    // MARK: - Codex C18: the file byte cap and a generation over the line cap

    /// The sizes of the lines of "one" and "two", as written with the default caps.
    private func lineSizes() async throws -> [Int] {
        let m = try BatchFixture()
        try m.batchConversation("one", at: 1_000); try m.batchConversation("two", at: 4 * hour)
        _ = try await m.worker().pass()
        let sizes = String(decoding: try XCTUnwrap(m.fake.files.first).jsonl, as: UTF8.self).split(separator: "\n").map { $0.utf8.count + 1 }
        XCTAssertEqual(sizes.count, 2)
        return sizes
    }

    /// Catches: removing `fileBytes` from the room check. A line that fits alone but not beside
    /// another waits for the next file.
    func testALineThatDoesNotFitTheFileByteCapWaitsForTheNextFile() async throws {
        let sizes = try await lineSizes()
        let f = try BatchFixture()
        f.q.queue.batchCaps = (lines: 1_000, fileBytes: sizes[0] + sizes[1] - 1, lineBytes: 25_000_000)
        let ids = [try f.batchConversation("one", at: 1_000), try f.batchConversation("two", at: 4 * hour)]
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.first?.lines.count, 1, "the second line does not fit beside the first")
        XCTAssertEqual(f.fake.batches.count, 1)
        let second = try XCTUnwrap(f.q.jobs(ids[1]).last)
        XCTAssertEqual(second.state, "queued"); XCTAssertEqual(second.route, "batch")
        f.q.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(f.fake.batches.count, 2)
        XCTAssertEqual(f.fake.batches.dropFirst().first?.lines.map(\.customID), [second.key], "the next file")
    }

    /// Catches: removing `fileBytes` from the go-live check. A generation larger than any file
    /// goes live (the one-line byte cap is not what stops it).
    func testAGenerationLargerThanAnyFileGoesLive() async throws {
        let sizes = try await lineSizes()
        let g = try BatchFixture()
        g.q.queue.batchCaps = (lines: 1_000, fileBytes: min(sizes[0], sizes[1]) - 1, lineBytes: 25_000_000)
        let big = try g.batchConversation("one", at: 1_000)
        _ = try await g.worker().pass()
        XCTAssertEqual(try g.q.jobs(big).last?.route, "live")
        XCTAssertEqual(g.fake.log.count, 0, "nothing uploaded")
        XCTAssertEqual(try g.jobState(big), "queued")
    }

    /// Catches: removing the line-count check on a whole generation. A two-part generation over a
    /// one-line cap goes live whole, nothing of it batched.
    func testAGenerationOverTheLineCapGoesLiveWhole() async throws {
        let h = try BatchFixture()
        h.q.queue.estimateTokens = { $0.contains("LONG") ? 50_000 : 1 }
        h.q.queue.batchCaps = (lines: 1, fileBytes: 48_000_000, lineBytes: 25_000_000)
        let split = try h.q.conversation(BatchFix1Tests.longLines)
        try h.write { db in try db.execute(sql: "UPDATE job SET route='batch' WHERE target=?", arguments: [String(split)]) }
        _ = try await h.worker().pass()
        let parts = try h.q.jobs(split)
        XCTAssertEqual(parts.map(\.route), ["live", "live"])
        XCTAssertEqual(parts.count, 2, "split in two")
        XCTAssertEqual(h.fake.log.count, 0)
        XCTAssertEqual(parts.map(\.state), ["queued", "queued"])
    }
}

/// P9 fix 2, Codex 1 and Muse New 4: Forget takes an uploaded batch file down by membership,
/// whatever the member's state. Full `ProcessingForget` integration (`ForgetFixture`: real
/// storage, repository, builder, queue and forget engine), with the batch worker over the same
/// queue and the fake xAI.
final class BatchForgetMembershipTests: ForgetTestCase {
    private final class Rig {
        let f: ForgetFixture
        let fake = FakeXAIBatch()
        let suite = "p9f2-\(UUID().uuidString)"
        let route: BatchRouteState
        init() throws {
            f = try ForgetFixture()
            let defaults = AccountSettings(suiteName: suite)!
            route = BatchRouteState(defaults: defaults, appVersion: "1.0 (1)")
            route.set(.verified)
            let route = self.route
            f.queue.batchRouteLive = { !route.isUsable(for: $0) }
        }
        deinit { AccountSettings(suiteName: suite)?.removePersistentDomain(forName: suite) }
        func worker() -> BatchWorker {
            BatchWorker(queue: f.queue, http: fake, keys: FakeKeys(), pauses: f.pauses, isOnDeviceOnly: { false }, route: route, tmp: f.tmp,
                        now: { [unowned f] in f.now }, write: { try $0.write(to: $1, options: .atomic) })
        }
        func batched(_ conversation: Int64) throws {
            try f.write { db in try db.execute(sql: "UPDATE job SET route='batch' WHERE target=? AND state='queued'", arguments: [String(conversation)]) }
        }
        func key(_ conversation: Int64) throws -> String { try XCTUnwrap(f.jobs(conversation).last?.key) }
        func state(_ conversation: Int64) throws -> String { try XCTUnwrap(f.jobs(conversation).last?.state) }
        func purge() throws -> [Int64] { try f.rows("SELECT purge_remote FROM batch_submission ORDER BY id").map { $0["purge_remote"] } }
        func liveFiles() -> Int { fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count }
    }

    /// One submission holding `x` (read, or read and applied) and `pending`, still running.
    private func run(_ r: Rig, _ x: Int64, _ pending: Int64, apply: Bool) async throws -> BatchWorker {
        try r.batched(x); try r.batched(pending)
        let w = r.worker()
        _ = try await w.pass()
        XCTAssertEqual(r.fake.batches.count, 1)
        XCTAssertEqual(Set(r.fake.batches.first?.lines.map(\.customID) ?? []), Set([try r.key(x), try r.key(pending)]))
        r.fake.complete(only: [try r.key(x)])
        r.f.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try r.state(x), "received")
        XCTAssertEqual(try r.state(pending), "batched")
        if apply {
            _ = try r.f.queue.applyReady()
            XCTAssertEqual(try r.state(x), "done")
        }
        XCTAssertEqual(try r.purge(), [0])
        return w
    }
    /// After the forget: the mark is set, and the next pass cancels the batch and deletes its
    /// file; the pending member keeps its own route (R76).
    private func assertPurged(_ r: Rig, _ w: BatchWorker, pending: Int64, _ label: String) async throws {
        XCTAssertEqual(try r.purge(), [1], "\(label): the uploaded file holds a forgotten member")
        XCTAssertEqual(r.liveFiles(), 1)
        r.route.set(.off) // so nothing is batched again in the same pass
        r.f.now += 1_000
        _ = try await w.pass()
        XCTAssertEqual(r.fake.batches.first?.cancelled, true, "\(label): cancelled")
        XCTAssertEqual(r.liveFiles(), 0, "\(label): the file is deleted now, not at collection or expiry")
        XCTAssertEqual(try r.f.rows("SELECT error FROM batch_submission").map { $0["error"] as String? }, ["purge"], label)
        let kept = try XCTUnwrap(r.f.jobs(pending).last)
        XCTAssertEqual(kept.state, "queued", label); XCTAssertEqual(kept.route, "batch", "\(label): R76, the other member keeps its route")
    }

    /// Codex 1's sequence with a `received` member: part of its conversation is forgotten
    /// (partly covered, so its generation is cancelled) while another member is pending.
    func testForgettingAReceivedMemberPurgesItsOpenSubmission() async throws {
        let r = try Rig()
        let x = try r.f.conversation([("xenon kept words", at(0), at(10)), ("xenon forgotten words", at(20), at(30))])
        let y = try r.f.conversation([("yonder pending words", at(4 * 3600), at(4 * 3600 + 10))])
        let w = try await run(r, x, y, apply: false)
        try await r.f.forget(at(20), at(30))
        XCTAssertEqual(try r.f.count("SELECT count(*) FROM transcript_chunk WHERE text='xenon forgotten words'"), 0)
        try await assertPurged(r, w, pending: y, "received")
    }

    /// The same with an applied (`done`) member whose conversation is wholly forgotten (deleted).
    func testForgettingAnAppliedMemberPurgesItsOpenSubmission() async throws {
        let r = try Rig()
        let x = try r.f.conversation([("xenon forgotten words", at(0), at(10))])
        let y = try r.f.conversation([("yonder pending words", at(4 * 3600), at(4 * 3600 + 10))])
        let w = try await run(r, x, y, apply: true)
        let result = try await r.f.forget(at(0), at(10))
        XCTAssertTrue(result.outcome.deletedConversations.contains(x), "\(result)")
        try await assertPurged(r, w, pending: y, "done")
    }

    /// FGT1: X read W's gist as PREVIOUS, and W's extraction is of unknown provenance.
    /// Forgetting V's line (near neither) does not reach X through that spread: X keeps its recap,
    /// and nothing is redone or purged.
    func testUnknownProvenanceElsewhereNoLongerSpreadsAForgetToUnrelatedRecaps() async throws {
        let r = try Rig()
        let wc = try r.f.conversation([("walnut words", at(0), at(10))])
        try r.f.extract(wc, extraction(title: "Walnut", gist: "walnut gist", items: []))
        let x = try r.f.conversation([("xylophone words", at(600), at(610))])
        let y = try r.f.conversation([("yarrow words", at(86_400), at(86_410))])
        let w = try await run(r, x, y, apply: true)
        let wSpan: [Int64] = try XCTUnwrap(r.f.rows("SELECT start_time,end_time FROM conversation WHERE id=?", [wc]).first.map { [$0["start_time"], $0["end_time"]] })
        let xJob = try XCTUnwrap(r.f.jobs(x).last?.id)
        XCTAssertEqual(try r.f.count("SELECT count(*) FROM job_input WHERE job_id=? AND start_time<=? AND end_time>=?", [xJob, wSpan[1], wSpan[0]]), 1,
                       "X read W's gist as PREVIOUS")
        let yJob = try XCTUnwrap(r.f.jobs(y).last?.id)
        XCTAssertEqual(try r.f.count("SELECT count(*) FROM job_input WHERE job_id=? AND start_time<=? AND end_time>=?", [yJob, wSpan[1], wSpan[0]]), 0)
        let v = try r.f.conversation([("violet words", at(3000), at(3010))])
        try r.f.write { db in
            // W's extraction read text of unknown provenance (R140); V is extracted live, apart from the batch.
            try db.execute(sql: "UPDATE job SET inputs_unknown=1 WHERE kind='extract' AND target=? AND state='done'", arguments: [String(wc)])
        }
        try r.f.extract(v, extraction(title: "Violet", gist: "violet gist", items: []))
        XCTAssertEqual(try r.f.count("SELECT count(*) FROM job WHERE target=? AND inputs_unknown=1", [String(x)]), 0, "X's own run stays known (R139)")
        let result = try await r.f.forget(at(3000), at(3010))
        XCTAssertFalse(result.outcome.redone.contains(x), "X held none of V's words: \(result)")
        XCTAssertFalse(result.outcome.redone.contains(wc), "W held none of V's words: \(result)")
        XCTAssertEqual(try r.f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(x)]), 1, "X keeps its recap")
        XCTAssertEqual(try r.f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(wc)]), 1, "W keeps its recap")
        XCTAssertEqual(try r.purge(), [0], "no uploaded file holds a forgotten member")
        _ = w
    }
}

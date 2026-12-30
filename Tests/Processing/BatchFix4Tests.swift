import Foundation
import GRDB
import XCTest
@testable import Recap

/// R149 and the fourth reviews: all requests use FakeXAIBatch, with no live provider calls.
final class BatchFix4Tests: XCTestCase {
    private let hour: Int64 = 3_600_000
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let fixedName = "recap-fix4"

    private func lists(_ f: BatchFixture) -> Int { f.fake.log.filter { $0.method == "GET" && $0.path == "/v1/batches" }.count }
    private func total(_ f: BatchFixture) throws -> Int64 { try f.read { try SpendLedger.total($0, now: f.q.now, timeZone: utc) } }
    private func settled(_ f: BatchFixture, _ id: String) throws -> Int64? {
        try f.read { try Int64.fetchOne($0, sql: "SELECT settled_at FROM batch_duplicate WHERE batch_id=?", arguments: [id]) }
    }
    private func registered(_ f: BatchFixture, _ id: String) throws -> Int {
        try f.q.count("SELECT count(*) FROM batch_duplicate WHERE batch_id=?", [id])
    }
    private func estimate(_ f: BatchFixture, _ conversation: Int64) throws -> Int64 {
        let model = try XCTUnwrap(f.q.jobs(conversation).last?.model)
        return try XCTUnwrap(f.read { try SpendEstimate.perJob($0, provider: "xai", model: model, batch: true, price: { _ in nil }) })
    }

    /// Real create requests, lost responses, and two spaced list misses per retry. Every lost
    /// batch remains list-hidden; the successful last create is the principal.
    private func lostCreates(_ f: BatchFixture, count: Int = 1) async throws -> (worker: BatchWorker, hidden: [String], kept: String) {
        f.fake.listLags = true
        f.fake.loseCreateResponses = count
        let worker = await f.worker(name: { [fixedName] in fixedName })
        _ = try await worker.pass()
        for _ in 0..<count {
            f.q.now += 60_000
            _ = try await worker.pass()
            f.q.now += BatchWorker.missWindow
            _ = try await worker.pass()
        }
        XCTAssertEqual(f.fake.batches.count, count + 1)
        XCTAssertEqual(try f.submission(), ["open"])
        return (worker, Array(f.fake.batches.dropLast().map(\.id)), try XCTUnwrap(f.fake.batches.last?.id))
    }

    private func collectKept(_ f: BatchFixture, _ worker: BatchWorker, _ id: String) async throws {
        f.fake.complete(in: id)
        f.q.now += BatchWorker.pollInterval
        _ = try await worker.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
    }

    func testAHiddenLongLivedCreateAppearingAfterTheOldCutoffIsCollected() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let run = try await lostCreates(f)
        let lost = try XCTUnwrap(run.hidden.first)
        // Hidden A lives 72 h; visible B reports just 24 h. The latter cannot bound A.
        f.fake.setExpiry(lost, .string("2026-11-14T14:02:00Z"))
        f.fake.setExpiry(run.kept, .string("2026-11-12T14:02:00Z"))
        f.fake.reveal(run.kept)
        try await collectKept(f, run.worker, run.kept)
        let last = try XCTUnwrap(f.stamps("last_create_at").first ?? nil)
        // An unrelated short-window entry also must not impose a lifetime bound on A.
        f.fake.expireTime = .string("2026-11-12T14:02:00Z")
        _ = f.fake.seedBatch(name: "other-owner")
        f.q.now = last + 24 * hour
        _ = try await run.worker.pass()
        XCTAssertNil(try f.stamps("reconciled_at").first ?? nil, "the old observed-window cutoff must not end listing")
        f.fake.complete(in: lost)
        f.fake.reveal(lost)
        try f.reopen()
        f.q.now = last + 25 * hour
        _ = try await f.worker().pass()
        XCTAssertEqual(try registered(f, lost), 1)
        XCTAssertNotNil(try settled(f, lost))
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=?", [lost]), 1)
        XCTAssertEqual(try total(f), 200_000, "principal plus A, each once")
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker().pass()
        XCTAssertEqual(try total(f), 200_000)
    }

    func testANewBatchAtTheSevenDayCutoffKeepsTheNextListOwed() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let run = try await lostCreates(f, count: 2)
        try await collectKept(f, run.worker, run.kept)
        let a = run.hidden[0], b = run.hidden[1]
        let last = try XCTUnwrap(f.stamps("last_create_at").first ?? nil)
        f.fake.complete(in: a)
        f.fake.reveal(a)
        f.q.now = last + 7 * 24 * hour
        _ = try await run.worker.pass()
        XCTAssertEqual(try registered(f, a), 1)
        XCTAssertNil(try f.stamps("reconciled_at").first ?? nil, "a list that found A cannot close B's obligation")
        XCTAssertNotNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) })
        f.fake.complete(in: b)
        f.fake.reveal(b)
        try f.reopen()
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker().pass()
        XCTAssertEqual(try registered(f, b), 1, "B appears on the next list, after the bound")
        XCTAssertEqual(try total(f), 300_000)
        let before = lists(f)
        f.q.now += BatchWorker.pollInterval
        _ = try await f.worker().pass()
        XCTAssertEqual(lists(f), before, "all three creates matched")
        XCTAssertNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) })
    }

    func testSevenDaysEndsAnUnmatchedCreateEvenWithNoReportedWindow() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        f.fake.fail("POST", "/v1/batches", status: 500) // No batch was made, but the request is ambiguous.
        let worker = await f.worker(name: { [fixedName] in fixedName })
        _ = try await worker.pass()
        f.q.now += 60_000
        _ = try await worker.pass()
        f.q.now += BatchWorker.missWindow
        _ = try await worker.pass()
        let kept = try XCTUnwrap(f.fake.batches.last?.id)
        try await collectKept(f, worker, kept)
        let last = try XCTUnwrap(f.stamps("last_create_at").first ?? nil)
        XCTAssertEqual(try f.stamps("reconcile_until"), [last + 7 * 24 * hour])
        f.q.now = last + 7 * 24 * hour - 1
        await worker.requestPoll()
        _ = try await worker.pass()
        XCTAssertNil(try f.stamps("reconciled_at").first ?? nil)
        XCTAssertGreaterThan(try XCTUnwrap(f.read { try SpendHolds.inFlight($0) }), 0)
        let before = lists(f)
        f.q.now += 1
        await worker.requestPoll()
        _ = try await worker.pass()
        XCTAssertEqual(lists(f), before + 1)
        XCTAssertEqual(try f.stamps("reconciled_at"), [f.q.now])
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 0, "the accepted bound releases the phantom reservation")
        XCTAssertNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) })
        f.q.now += BatchWorker.pollInterval
        _ = try await worker.pass()
        XCTAssertEqual(lists(f), before + 1)
    }

    func testUnmatchedCreatesReserveSentMembersAndTransferOnceToADuplicate() async throws {
        let f = try BatchFixture()
        let a = try f.batchConversation("one", at: 1_000)
        try f.batchConversation("two", at: 4 * hour)
        let run = try await lostCreates(f, count: 2)
        try await collectKept(f, run.worker, run.kept)
        let each = try estimate(f, a)
        XCTAssertGreaterThan(each, 0)
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 4 * each, "two unmatched creates times two sent members")
        let spent = try total(f)
        f.q.queue.holdReplacements = { [utc] db, reserved in
            try SpendLedger.over(db, now: f.q.now, timeZone: utc, threshold: spent + 3 * each, reserved: reserved)
        }
        let replacement = try f.batchConversation("replacement", at: 8 * hour, reason: "transcript_replaced")
        f.q.now += 1_000
        _ = try await run.worker.pass()
        XCTAssertEqual(try f.jobState(replacement), "held", "A and B are still invisible, but paid work cannot vanish from the gate")
        XCTAssertEqual(f.fake.batches.count, 3)
        f.fake.slowCancel = true
        f.fake.reveal(run.hidden[0])
        f.q.now += BatchWorker.pollInterval
        _ = try await run.worker.pass()
        XCTAssertEqual(try registered(f, run.hidden[0]), 1)
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 4 * each, "one matched duplicate plus one unmatched create; no double reservation")
        f.fake.complete(in: run.hidden[0])
        f.q.now += BatchWorker.pollInterval
        _ = try await run.worker.pass()
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 2 * each, "only the still-hidden create remains reserved")
    }

    func testAnUnestimableUnmatchedCreateHoldsAReplacementAfterThePrincipalCollects() async throws {
        let f = try BatchFixture()
        f.q.settings.model = "grok-no-price"
        try f.batchConversation()
        let run = try await lostCreates(f)
        try await collectKept(f, run.worker, run.kept)
        XCTAssertNil(try f.read { try SpendHolds.inFlight($0) }, "a costed principal does not price its hidden duplicate's unknown model")
        f.q.queue.holdReplacements = { [utc] db, reserved in
            try SpendLedger.over(db, now: f.q.now, timeZone: utc, threshold: 50_000_000, reserved: reserved)
        }
        let c = try f.batchConversation("replacement", at: 4 * hour, reason: "transcript_replaced")
        f.q.now += 1_000
        _ = try await run.worker.pass()
        XCTAssertEqual(try f.jobState(c), "held")
        XCTAssertEqual(try f.q.jobs(c).last?.error, "held_spend")
        XCTAssertEqual(f.fake.batches.count, 2)
    }

    /// Leave an uploaded submission, then recover a principal and a duplicate with real member
    /// lines. Slow cancellation keeps the duplicate pending until the test supplies evidence.
    private func duplicate(_ f: BatchFixture) async throws -> (worker: BatchWorker, kept: String, duplicate: String) {
        let killed = await f.worker(hook: { if case .fileIDSaved = $0 { throw SimulatedKill() } }, name: { [fixedName] in fixedName })
        do { _ = try await killed.pass(); XCTFail("expected kill") } catch is SimulatedKill {}
        try f.reopen()
        let file = try XCTUnwrap(f.q.rows("SELECT input_file_id FROM batch_submission").first?["input_file_id"] as String?)
        let kept = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:02:30Z"), linesFrom: file)
        let duplicate = f.fake.seedBatch(name: fixedName, createTime: .string("2026-11-11T14:03:00Z"), linesFrom: file)
        f.fake.slowCancel = true
        let worker = await f.worker()
        _ = try await worker.pass()
        XCTAssertNil(try settled(f, duplicate))
        return (worker, kept, duplicate)
    }

    func testAGetVisibleExpiredDuplicateSettlesOnlyAfterEveryResultsPageIsRead() async throws {
        let f = try BatchFixture()
        f.fake.pageSize = 1
        f.fake.expireTime = .string("2026-11-11T16:02:00Z") // t0 + 2 h
        let a = try f.batchConversation("one", at: 1_000)
        let b = try f.batchConversation("two", at: 4 * hour)
        try f.batchConversation("still pending", at: 8 * hour)
        let run = try await duplicate(f)
        try await collectKept(f, run.worker, run.kept)
        let ids = try Set([a, b].map { try XCTUnwrap(f.q.jobs($0).last?.key) })
        f.fake.complete(only: ids, in: run.duplicate)
        f.q.now = t0 + 3 * hour
        f.fake.fail("GET", "/v1/batches/\(run.duplicate)/results", status: 503)
        _ = try await run.worker.pass()
        XCTAssertNil(try settled(f, run.duplicate), "expiry alone cannot skip an unread results page")
        XCTAssertGreaterThan(try XCTUnwrap(f.read { try SpendHolds.inFlight($0) }), 0)
        f.q.now += BatchWorker.pollInterval
        _ = try await run.worker.pass()
        XCTAssertEqual(f.fake.batches.first { $0.id == run.duplicate }?.pending, 1, "GET still shows a pending line past reported expiry")
        XCTAssertNotNil(try settled(f, run.duplicate))
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=?", [run.duplicate]), 2)
        XCTAssertTrue(f.fake.log.contains { $0.path == "/v1/batches/\(run.duplicate)/results" && $0.url.contains("pagination_token=1") })
        XCTAssertEqual(try total(f), 500_000)
        XCTAssertEqual(try f.read { try SpendHolds.inFlight($0) }, 0, "the pending expired line no longer reserves")
    }

    func testADuplicatesCompletedResultsAreChargedBeforeItsGet404() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let run = try await duplicate(f)
        try await collectKept(f, run.worker, run.kept)
        f.fake.complete(in: run.duplicate)
        f.fake.fail("GET", "/v1/batches/\(run.duplicate)", status: 404)
        f.q.now += BatchWorker.pollInterval
        _ = try await run.worker.pass()
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_duplicate_line WHERE batch_id=? AND cost_microusd=100000", [run.duplicate]), 1, "the 404 branch must read and charge completed results")
        XCTAssertEqual(try total(f), 200_000)
        XCTAssertNil(try settled(f, run.duplicate), "first lagging 404 is unconfirmed")
        f.q.now += BatchWorker.pollInterval
        _ = try await run.worker.pass()
        XCTAssertNotNil(try settled(f, run.duplicate))
        XCTAssertEqual(try total(f), 200_000, "rereading never charges twice")
    }
}

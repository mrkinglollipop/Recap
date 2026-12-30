import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9: kill and relaunch at every batch step, R73's recovery by name, R75's lost file id, and
/// `recover` keeping batch attempts open.
final class BatchRecoveryTests: XCTestCase {
    private let hour: Int64 = 3_600_000
    private let batchName = "recap-fixed-0001"

    private func killed(at step: @escaping (BatchStep) -> Bool, conversations: Int = 3) async throws -> (BatchFixture, [Int64]) {
        let f = try BatchFixture()
        var ids: [Int64] = []
        for n in 0..<conversations { ids.append(try f.batchConversation("words number \(n)", at: Int64(n) * 4 * hour + 1_000)) }
        let w = await f.worker(hook: { if step($0) { throw SimulatedKill() } }, name: { [batchName] in batchName })
        do { _ = try await w.pass(); XCTFail("expected the kill") } catch is SimulatedKill {}
        try f.reopen()
        return (f, ids)
    }

    /// Kill at each step, relaunch with a new worker over a new connection, and run until done:
    /// every job is received exactly once, one batch was made, one attempt per job, nothing left
    /// remote or in `tmp/batch`.
    func testKillAndRecoverAtEveryBatchStep() async throws {
        let steps: [(String, (BatchStep) -> Bool)] = [
            ("submitted", { if case .submitted = $0 { return true }; return false }),
            ("fileWritten", { if case .fileWritten = $0 { return true }; return false }),
            ("uploaded", { if case .uploaded = $0 { return true }; return false }),
            ("fileIDSaved", { if case .fileIDSaved = $0 { return true }; return false }),
            ("created", { if case .created = $0 { return true }; return false }),
            ("opened", { if case .opened = $0 { return true }; return false }),
        ]
        for (label, step) in steps {
            let (f, ids) = try await killed(at: step)
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 3, label)
            // The transport's launch recovery keeps batch attempts open (they are not `sending`).
            try f.q.queue.recover()
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 3, "\(label): recover keeps batch attempts")
            XCTAssertEqual(try ids.map(f.jobState), ["batched", "batched", "batched"], label)
            let w = await f.worker()
            for _ in 0..<4 {
                _ = try await w.pass()
                f.fake.complete()
                f.q.now += BatchWorker.missWindow + BatchWorker.pollInterval
            }
            XCTAssertEqual(try ids.map(f.jobState), ["received", "received", "received"], label)
            XCTAssertEqual(f.fake.batches.count, 1, "\(label): one batch made")
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt"), 3, "\(label): one attempt per job")
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE outcome='ok' AND cost_microusd=100000"), 3, label)
            XCTAssertEqual(f.fake.liveFiles.count, 0, "\(label): no upload left at xAI")
            XCTAssertEqual(f.batchFiles(), [], "\(label): no local file left")
            XCTAssertEqual(try f.submission(), ["collected"], label)
        }
    }

    func testKillWhileStoringResultsOrAfterTheDeleteRereadsHarmlessly() async throws {
        for stop in ["stored", "deleted", "cancelled"] {
            let f = try BatchFixture()
            if stop == "cancelled" { f.fake.expireTime = .string("2026-11-11T21:02:00Z") }
            let ids = [try f.batchConversation("one", at: 1_000), try f.batchConversation("two", at: 4 * hour), try f.batchConversation("three", at: 8 * hour)]
            let w = await f.worker(hook: { step in
                switch (stop, step) {
                case ("stored", .stored), ("deleted", .deleted), ("cancelled", .cancelled): throw SimulatedKill()
                default: break
                }
            })
            _ = try await w.pass()
            // Cancelled at the deadline: two lines done before it, the third never.
            let keys = try ids.map { try XCTUnwrap(f.q.jobs($0).last?.key) }
            f.fake.complete(only: stop == "cancelled" ? Set(keys.prefix(2)) : nil)
            f.q.now = stop == "cancelled" ? t0 + hour : f.q.now + BatchWorker.pollInterval
            do { _ = try await w.pass(); XCTFail("expected the kill at \(stop)") } catch is SimulatedKill {}
            try f.reopen()
            let again = await f.worker()
            for _ in 0..<2 { _ = try await again.pass(); f.q.now += BatchWorker.pollInterval }
            let done = stop == "cancelled" ? 2 : 3
            XCTAssertEqual(try ids.map(f.jobState), stop == "cancelled" ? ["received", "received", "queued"] : ["received", "received", "received"], stop)
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt"), 3, stop)
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE cost_microusd=100000"), done, "\(stop): cost recorded once each")
            XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_member WHERE result_at IS NULL"), 0, stop)
            XCTAssertEqual(f.fake.liveFiles.count, 0, stop)
        }
    }

    // MARK: R75: a lost file id

    func testALostFileIDIsFoundByNameDeletedAndUploadedAgain() async throws {
        let (f, ids) = try await killed(at: { if case .uploaded = $0 { return true }; return false })
        for n in 0..<120 { f.fake.seedFile(filename: "other-\(n).jsonl") }
        f.fake.seedFile(filename: "x-\(batchName).jsonl")
        XCTAssertEqual(f.fake.liveFiles.filter { $0.filename == "\(batchName).jsonl" }.count, 1, "the upload landed; its id was lost")
        XCTAssertEqual(try f.submission("input_file_id"), [nil])
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.calls("GET", "/v1/files"), 2, "every page of the list (100, then the short one)")
        XCTAssertEqual(f.fake.files.filter { $0.filename == "\(batchName).jsonl" }.map(\.deleted), [true, false], "the lost one deleted, a new one up")
        XCTAssertTrue(f.fake.liveFiles.contains { $0.filename == "x-\(batchName).jsonl" }, "a batchName that only ends with ours is not touched")
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try ids.map(f.jobState), ["batched", "batched", "batched"])
    }

    // MARK: R73: recovery by batchName

    private func creating() async throws -> BatchFixture {
        let (f, _) = try await killed(at: { if case .fileIDSaved = $0 { return true }; return false }, conversations: 1)
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertNotNil(try f.submission("input_file_id")[0])
        return f
    }

    func testOneMatchOnAnyPageOpensWithoutCreating() async throws {
        let f = try await creating()
        for n in 0..<4 { _ = f.fake.seedBatch(name: "someone-else-\(n)") }
        let id = f.fake.seedBatch(name: batchName)
        _ = try await f.worker().pass()
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try f.submission("batch_id"), [id])
        XCTAssertEqual(f.fake.calls("GET", "/v1/batches"), 3, "two names a page: every page read")
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0)
    }

    func testTwoMatchesKeepTheEarliestByCreateTimeThenIDAndCancelTheOther() async throws {
        let f = try await creating()
        let late = f.fake.seedBatch(name: batchName, createTime: .string("2026-11-11T14:03:00Z"))
        let early = f.fake.seedBatch(name: batchName, createTime: .string("2026-11-11T14:02:30Z"))
        _ = try await f.worker().pass()
        XCTAssertEqual(try f.submission("batch_id"), [early])
        XCTAssertEqual(f.fake.log.filter { $0.method == "POST" && $0.path == "/v1/batches/\(late):cancel" }.count, 1)
        // A tie on create time: the lower id.
        let g = try await creating()
        let a = g.fake.seedBatch(name: batchName, createTime: .string("2026-11-11T14:02:30Z"))
        let b = g.fake.seedBatch(name: batchName, createTime: .string("2026-11-11T14:02:30Z"))
        _ = try await g.worker().pass()
        XCTAssertEqual(try g.submission("batch_id"), [min(a, b)])
    }

    func testAMissThenFoundOpens() async throws {
        let f = try await creating()
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertEqual(try f.stamps("missed_at"), [f.q.now])
        let id = f.fake.seedBatch(name: batchName)
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(try f.submission("batch_id"), [id])
        XCTAssertEqual(try f.stamps("missed_at"), [nil])
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0)
    }

    func testTwoMissesFiveMinutesApartCreateButFourFiftyNineDoNot() async throws {
        let f = try await creating()
        let w = await f.worker()
        _ = try await w.pass()
        let first = f.q.now
        f.q.now = first + 299_000
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["creating"], "4:59 apart: not yet")
        XCTAssertEqual(try f.stamps("missed_at"), [first], "the first miss is kept")
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0)
        f.q.now = first + 300_000
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 1)
        XCTAssertEqual(f.fake.batches.count, 1)
    }

    func testANameThatOnlyEndsOrStartsWithOursIsAMiss() async throws {
        let f = try await creating()
        _ = f.fake.seedBatch(name: "x-\(batchName)")
        _ = f.fake.seedBatch(name: "\(batchName)-2")
        _ = f.fake.seedBatch(name: batchName.uppercased())
        _ = try await f.worker().pass()
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertNotNil(try f.stamps("missed_at")[0])
    }

    func testARefusedCreateSettlesLiveAndPausesTheRoute() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        f.fake.fail("POST", "/v1/batches", status: 400)
        let changed = try await f.worker().pass()
        XCTAssertTrue(changed)
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.submission("error"), ["create_refused"])
        XCTAssertTrue(f.route.paused)
        let job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.route, "live"); XCTAssertEqual(job.error, "batch_no_result")
        _ = try await f.worker().pass()
        XCTAssertNotNil(try f.stamps("file_deleted_at")[0], "the refused batch's file is deleted")
    }
}

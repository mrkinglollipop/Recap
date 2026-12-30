import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9, decision 12 and R76: a forget at each point of a submission's life. The forget is Forget's
/// own statements (`ForgetSteps.cancelGeneration`, which IM3's Delete also runs), committed from
/// the worker's kill hook, so it lands exactly between two steps.
final class BatchForgetTests: XCTestCase {
    private let hour: Int64 = 3_600_000

    private func setup() throws -> (BatchFixture, forgotten: Int64, kept: Int64) {
        let f = try BatchFixture()
        let a = try f.batchConversation("forget these words", at: 1_000)
        let b = try f.batchConversation("keep these words", at: 4 * hour)
        return (f, a, b)
    }
    private func forget(_ f: BatchFixture, _ conversation: Int64) throws {
        let generation = try XCTUnwrap(f.q.jobs(conversation).last?.generation)
        try f.q.write { db in try ForgetSteps.cancelGeneration(db, generation: generation, at: f.q.now) }
    }
    private func key(_ f: BatchFixture, _ conversation: Int64) throws -> String { try XCTUnwrap(f.q.jobs(conversation).last?.key) }
    private func uploaded(_ f: BatchFixture) -> [String] { f.fake.files.filter { $0.filename.hasPrefix("recap-") }.map { String(decoding: $0.jsonl, as: UTF8.self) } }

    private func once(_ step: @escaping (BatchStep) -> Bool, _ action: @escaping () throws -> Void) -> (BatchStep) throws -> Void {
        let done = Flag()
        return { if !done.value, step($0) { done.value = true; try action() } }
    }

    func testForgottenBeforeTheFileIsWrittenIsLeftOutAndNeverSent() async throws {
        let (f, a, b) = try setup()
        let ka = try key(f, a), kb = try key(f, b)
        let w = await f.worker(hook: once({ if case .submitted = $0 { return true }; return false }) { try self.forget(f, a) })
        _ = try await w.pass()
        XCTAssertEqual(uploaded(f).count, 1)
        XCTAssertFalse(uploaded(f)[0].contains(ka))
        XCTAssertTrue(uploaded(f)[0].contains(kb))
        XCTAssertFalse(uploaded(f)[0].contains("forget these words"))
        XCTAssertEqual(try f.jobState(a), "superseded")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.target=? AND a.outcome='error' AND a.cost_microusd=0 AND a.cost_source='price_table'", [String(a)]), 1,
                       "nothing left the phone: an error with a known zero cost")
        XCTAssertEqual(try f.submission(), ["open"])
    }

    func testForgottenAfterTheFileIsWrittenRewritesItBeforeTheUpload() async throws {
        let (f, a, _) = try setup()
        let ka = try key(f, a)
        var writes: [Data] = []
        let w = await f.worker(hook: once({ if case .fileWritten = $0 { return true }; return false }) { try self.forget(f, a) },
                               write: { data, url in writes.append(data); try data.write(to: url) })
        _ = try await w.pass()
        XCTAssertEqual(writes.count, 2, "written again without the forgotten member")
        XCTAssertNotNil(writes[0].range(of: Data(ka.utf8)))
        XCTAssertNil(writes[1].range(of: Data(ka.utf8)))
        XCTAssertEqual(f.fake.calls("POST", "/v1/files"), 1)
        XCTAssertFalse(uploaded(f)[0].contains(ka))
        XCTAssertEqual(f.batchFiles(), [])
    }

    func testForgottenAfterTheUploadDeletesTheRemoteFileAndUploadsAgainBeforeTheCreate() async throws {
        let (f, a, b) = try setup()
        let ka = try key(f, a), kb = try key(f, b)
        let w = await f.worker(hook: once({ if case .fileIDSaved = $0 { return true }; return false }) { try self.forget(f, a) })
        _ = try await w.pass()
        XCTAssertEqual(f.fake.files.filter { $0.filename.hasPrefix("recap-") }.map(\.deleted), [true, false])
        XCTAssertEqual(f.fake.log.map { "\($0.method) \($0.path.hasPrefix("/v1/files/") ? "/v1/files/{id}" : $0.path)" },
                       ["POST /v1/files", "DELETE /v1/files/{id}", "POST /v1/files", "POST /v1/batches"], "the delete is acknowledged before the new upload")
        let batch = try XCTUnwrap(f.fake.batches.first)
        XCTAssertEqual(batch.lines.map(\.customID), [kb])
        XCTAssertFalse(uploaded(f)[1].contains(ka))
        XCTAssertEqual(try f.stamps("purge_remote"), [0], "the deleted file was never used: no purge left")
        // A failed delete leaves the forgotten member to stop the next create too.
        let (g, ga, _) = try setup()
        let gka = try key(g, ga)
        g.fake.fail("DELETE", "/v1/files/", status: 500)
        let w2 = await g.worker(hook: once({ if case .fileIDSaved = $0 { return true }; return false }) { try self.forget(g, ga) })
        _ = try await w2.pass()
        XCTAssertEqual(g.fake.calls("POST", "/v1/batches"), 0)
        XCTAssertEqual(try g.submission(), ["creating"])
        // Next pass: R76's purge deletes the file now; the create's recovery then finds no batch twice and uploads without the member.
        for _ in 0..<3 { g.q.now += BatchWorker.missWindow; _ = try await w2.pass() }
        XCTAssertEqual(g.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 1)
        XCTAssertEqual(g.fake.batches.count, 1)
        XCTAssertFalse(g.fake.batches[0].lines.contains { $0.customID == gka })
    }

    func testForgottenWhileOpenCancelsDeletesAndKeepsTheOthersOnTheirRoute() async throws {
        let (f, a, b) = try setup()
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"])
        try forget(f, a)
        XCTAssertEqual(try f.stamps("purge_remote"), [1])
        f.route.set(.off) // so the kept member is not batched again in the same pass
        f.q.now += 1_000
        let changed = try await w.pass()
        XCTAssertTrue(changed)
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches/"), 1, "cancelled")
        XCTAssertEqual(f.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 0, "the file is deleted now")
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.submission("error"), ["purge"])
        XCTAssertEqual(try f.stamps("purge_remote"), [0])
        XCTAssertEqual(try f.jobState(a), "superseded")
        let kept = try XCTUnwrap(f.q.jobs(b).last)
        XCTAssertEqual(kept.state, "queued"); XCTAssertEqual(kept.route, "batch", "R76: the others keep their route"); XCTAssertEqual(kept.error, "batch_no_result")
        // A result that arrives later for the forgotten member stores nothing.
        let submission = try XCTUnwrap(f.q.rows("SELECT id FROM batch_submission").first?["id"] as Int64?)
        let ka = try key(f, a)
        let receipt = try f.write { db in
            try f.q.queue.receiveBatch(db, submission: submission, customID: ka, outcome: BatchResultParser.parse(line: FakeXAIBatch.completedLine(ka), model: "grok-4.7"), now: f.q.now)
        }
        XCTAssertEqual(receipt, .ignored)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE response_body IS NOT NULL AND target=?", [String(a)]), 0)
    }

    func testCancelPurgedStopsAnUploadHoldingAForgottenMember() async throws {
        let (f, a, _) = try setup()
        let ka = try key(f, a)
        let w = await f.worker()
        let once = Flag()
        f.fake.duringUpload = { [unowned self] in
            guard !once.value else { return }
            once.value = true
            try? self.forget(f, a)
            await w.cancelPurged()
        }
        _ = try await w.pass()
        XCTAssertEqual(uploaded(f).count, 0, "the upload was cancelled before anything was stored")
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0)
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertFalse(uploaded(f).joined().contains(ka))
        // The transport's own after-commit action reaches the worker.
        let g = try BatchFixture()
        let ga = try g.batchConversation()
        let w2 = await g.worker()
        let transport = ProcessingTransport(queue: g.q.queue, http: FakeProcessingHTTP { _, _ in (Data(), 500, [:]) }, keys: FakeKeys(), pauses: g.q.pauses,
                                            isOnDeviceOnly: { false }, now: { g.q.now }, batch: w2)
        let flag = Flag()
        g.fake.duringUpload = { [unowned self] in
            guard !flag.value else { return }
            flag.value = true
            try? self.forget(g, ga)
            await transport.cancelPurged()
        }
        _ = try await w2.pass()
        XCTAssertEqual(g.fake.files.count, 0)
    }
}

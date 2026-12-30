import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9: the batch worker against the fake xAI server. No test reaches the network.
final class BatchWorkerTests: XCTestCase {
    private let hour: Int64 = 3_600_000

    private func three(_ f: BatchFixture) throws -> [Int64] {
        [try f.batchConversation("first batch words", at: 1_000), try f.batchConversation("second batch words", at: 4 * hour),
         try f.batchConversation("third batch words", at: 8 * hour)]
    }
    private func ours(_ f: BatchFixture) -> [FakeXAIBatch.File] { f.fake.files.filter { $0.filename.hasPrefix("recap-") } }

    func testExpiringBatchPassCancelsTheRegisteredUploadAndJoinsItsReturn() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let worker = await f.worker()
        let gate = P7Gate(), started = Flag(), cancelled = Flag(), finished = Flag()
        defer { gate.open() }
        f.fake.duringUpload = {
            await withTaskCancellationHandler {
                started.value = true
                await gate.wait()
            } onCancel: { cancelled.value = true }
        }
        let pass = Task {
            defer { finished.value = true }
            _ = try await worker.pass()
        }
        await p7WaitUntil("HTTP upload started") { started.value }
        pass.cancel()
        await p7WaitUntil("pass cancellation reached HTTP") { cancelled.value || finished.value }
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(finished.value, "The upload has not returned")
        gate.open()
        try await pass.value
        XCTAssertTrue(f.fake.log.isEmpty, "An expired upload must not start a create")
        await worker.stopForAccountDeletion()
        try f.q.database.queue.close()
    }

    func testDeletionJoinsAnActiveBatchEvenWhenCancellationDoesNotEndTheUpload() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let worker = await f.worker()
        let gate = P7Gate(), started = Flag(), cancelled = Flag(), closed = Flag()
        defer { gate.open() }
        f.fake.duringUpload = {
            await withTaskCancellationHandler {
                started.value = true
                await gate.wait()
            } onCancel: { cancelled.value = true }
        }
        let pass = Task { try await worker.pass() }
        await p7WaitUntil("batch is uploading") { started.value }
        let deletion = Task { await worker.stopForAccountDeletion(); closed.value = true }
        await p7WaitUntil("deletion reached HTTP") { cancelled.value || closed.value }
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(closed.value)
        gate.open()
        await deletion.value
        try f.q.database.queue.close()
        _ = try await pass.value
        await worker.serverCreateWake()
        XCTAssertTrue(f.fake.log.isEmpty)
    }

    func testLateBatchCancelAndWakeCannotReturnToAClosedAccount() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let worker = await f.worker()
        _ = try await worker.pass()
        let id = try XCTUnwrap(try f.q.rows("SELECT id FROM batch_submission").first?["id"] as Int64?)
        let requests = f.fake.log.count
        await worker.stopForAccountDeletion()
        try f.q.database.queue.close()
        try await worker.cancel(id)
        await worker.serverCreateWake()
        let changed = try await worker.pass()
        XCTAssertFalse(changed)
        XCTAssertEqual(f.fake.log.count, requests)
    }

    // MARK: Lifecycle, pagination, upload order, local file, remote delete

    func testLifecycleUploadsCreatesPollsPagesResultsAppliesAndDeletesTheFile() async throws {
        let f = try BatchFixture()
        let ids = try three(f)
        for n in 0..<150 { f.fake.seedFile(filename: "other-\(n).jsonl") }
        var written: [URL] = []
        let w = await f.worker(write: { data, url in written.append(url); try data.write(to: url) })
        let first = try await w.pass()
        XCTAssertFalse(first, "nothing received yet")
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(f.fake.log.map { "\($0.method) \($0.path)" }, ["POST /v1/files", "POST /v1/batches"], "upload, then create; no listing for a new submission")
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written[0].deletingLastPathComponent().lastPathComponent, "batch")
        XCTAssertEqual(written[0].deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL, f.tmp.standardizedFileURL)
        XCTAssertEqual(written[0].lastPathComponent, (try XCTUnwrap(f.submission("name")[0])) + ".jsonl")
        XCTAssertEqual(f.batchFiles(), [], "the local file goes once uploaded")
        XCTAssertEqual(try ids.map(f.jobState), ["batched", "batched", "batched"])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 3, "every line has its open attempt first (invariant 3)")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_member"), 3)
        let file = try XCTUnwrap(ours(f).first)
        XCTAssertEqual(String(decoding: file.jsonl, as: UTF8.self).split(separator: "\n").count, 3)

        // Not yet due to poll: nothing is read.
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(f.fake.calls("GET", "/v1/batches/"), 0)

        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        let second = try await w.pass()
        XCTAssertTrue(second)
        XCTAssertEqual(f.fake.calls("GET", "/v1/batches/"), 3, "one read of the batch and two results pages of 2")
        XCTAssertEqual(try ids.map(f.jobState), ["received", "received", "received"])
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(f.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 0, "R75: the upload file is deleted")
        XCTAssertEqual(f.fake.liveFiles.count, 150, "other files are never touched")
        XCTAssertNotNil(try f.stamps("file_deleted_at")[0])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE outcome='ok' AND cost_microusd=100000 AND cost_source='provider'"), 3)
        XCTAssertEqual(try f.q.queue.applyReady(), 3)
        XCTAssertEqual(try ids.map(f.jobState), ["done", "done", "done"])
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM run WHERE via_batch=1 AND applied=1"), 3)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt"), 3, "one attempt per job")
        XCTAssertNil(try f.read { try BatchDeadlines.next($0, now: f.q.now) }, "nothing left: no refresh for batches")
    }

    func testRemoteDeleteIsRetriedUntilAcknowledged() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        let w = await f.worker()
        _ = try await w.pass()
        f.fake.complete()
        f.fake.fail("DELETE", "/v1/files/", status: 503)
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.stamps("file_deleted_at"), [nil])
        XCTAssertEqual(try f.read { try BatchDeadlines.next($0, now: f.q.now) }, f.q.now + BatchDeadlines.fallback, "a pending delete keeps a refresh")
        f.fake.fail("DELETE", "/v1/files/", error: URLError(.timedOut))
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("file_deleted_at"), [nil])
        f.q.now += 60_000
        _ = try await w.pass()
        XCTAssertNotNil(try f.stamps("file_deleted_at")[0])
        XCTAssertEqual(f.fake.calls("DELETE", "/v1/files/"), 3)
        // A file already gone (404) counts as deleted.
        let g = try BatchFixture()
        try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        g.fake.complete()
        let fileID = try XCTUnwrap(ours(g).first?.id)
        _ = try await g.fake.send(XAIBatchWire.deleteFile(key: TestProviderSecrets.value, id: fileID))
        g.q.now += BatchWorker.pollInterval
        _ = try await w2.pass()
        XCTAssertNotNil(try g.stamps("file_deleted_at")[0])
    }

    // MARK: Results: error codes, R67, malformed, late cost

    func testErrorUnknownMissingIncompleteAndMalformedLinesEachMoveTheirJob() async throws {
        let f = try BatchFixture()
        let ids = [try f.batchConversation("one", at: 1_000), try f.batchConversation("two", at: 4 * hour), try f.batchConversation("three", at: 8 * hour),
                   try f.batchConversation("four", at: 12 * hour), try f.batchConversation("five", at: 16 * hour)]
        let w = await f.worker()
        _ = try await w.pass()
        let keys = try ids.map { try XCTUnwrap(f.q.jobs($0).last?.key) }
        f.fake.result = { id, _ in
            switch keys.firstIndex(of: id) {
            case 0?: return FakeXAIBatch.errorLine(id)
            case 1?: return .object(["batch_request_id": .string(id), "batch_result": .object(["response": .string("unknown")])])
            case 3?: return FakeXAIBatch.completedLine(id, body: FakeXAIBatch.responsesBody("{\"tr", status: "incomplete"))
            case 4?: return FakeXAIBatch.completedLine(id, body: FakeXAIBatch.responsesBody("{\"not\":\"the schema\"}"))
            default: return FakeXAIBatch.completedLine(id)
            }
        }
        f.fake.complete(only: [keys[0], keys[1], keys[3], keys[4]])
        // Line 3 never comes: past the batch's end it is read once, then settled.
        f.q.now = t0 + BatchExpiry.defaultLife + 1 // past the end: read once, then settle
        f.route.set(.off) // so the malformed retry is not batched again in the same pass
        _ = try await w.pass()
        // Claude C1: past its end the batch is cancelled first; nothing settles until the
        // cancel leaves nothing pending (R74).
        XCTAssertEqual(try f.submission(), ["cancelling"])
        XCTAssertEqual(f.fake.log.filter { $0.path.hasSuffix(":cancel") }.count, 1)
        XCTAssertEqual(try f.jobState(ids[2]), "batched")
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        let jobs = try ids.map { try XCTUnwrap(f.q.jobs($0).last) }
        XCTAssertEqual(jobs.map(\.state), ["queued", "queued", "queued", "queued", "queued"])
        XCTAssertEqual(jobs[0].error, "batch_item_error")
        XCTAssertEqual(jobs[1].error, "batch_item_error")
        XCTAssertEqual(jobs[2].error, "batch_no_result")
        XCTAssertEqual(jobs[3].error, "incomplete")
        XCTAssertEqual(jobs[4].error, "malformed;malformed=1")
        XCTAssertEqual(jobs.map(\.attempts), [1, 1, 1, 1, 1], "each counted once")
        XCTAssertEqual(jobs.map(\.route), ["live", "live", "live", "live", "batch"], "R72 and R67 go live; a malformed retry keeps its route")
        XCTAssertEqual(jobs[3].outputCap, StructuredRequest.defaultCap(.extract) * 2, "R67: the cap doubled")
        for code in ["lost", "transport", "offline"] { XCTAssertFalse(jobs.contains { $0.error?.hasPrefix(code) == true }) }
        XCTAssertEqual(try f.submission("error"), ["abandoned"])
        XCTAssertEqual(try f.submission(), ["collected"])
        // Claude C16: the abandoned submission's file is deleted.
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertNotNil(try f.stamps("file_deleted_at")[0])
        XCTAssertEqual(f.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 0)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE outcome='unknown' AND cost_microusd IS NULL"), 1, "the missing line's attempt")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 0)
        // The worker's error strings are never stored.
        for row in try f.q.rows("SELECT error FROM job UNION ALL SELECT error FROM batch_submission") {
            XCTAssertFalse((row["error"] as String?)?.contains("private") == true)
        }
    }

    func testALateResultFillsTheCostOnceAndAppliesOnlyToAQueuedCurrentJob() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let w = await f.worker()
        _ = try await w.pass()
        let submission = try XCTUnwrap(f.q.rows("SELECT id FROM batch_submission").first?["id"] as Int64?)
        // Settled (cancel or expiry) with no result: the job goes live, counted.
        try f.q.write { db in try f.q.queue.settleBatch(db, submission: submission, live: true, now: f.q.now) }
        var job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.route, "live"); XCTAssertEqual(job.attempts, 1)
        let line = FakeXAIBatch.completedLine(job.key)
        let outcome = BatchResultParser.parse(line: line, model: "grok-4.7")
        // R73: the late line is applied to the still-queued job, and decision 6 fills the cost once.
        let key = job.key
        let receipt = try f.write { db in try f.q.queue.receiveBatch(db, submission: submission, customID: key, outcome: outcome, now: f.q.now) }
        XCTAssertEqual(receipt, .received)
        job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "received")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE outcome='unknown' AND cost_microusd=100000"), 1)
        let again = try f.write { db in try f.q.queue.receiveBatch(db, submission: submission, customID: key, outcome: outcome, now: f.q.now) }
        XCTAssertEqual(again, .ignored)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt"), 1, "never a second row")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE cost_microusd=100000"), 1)
        // Not applied to a job that is sending (its live attempt is in flight).
        let g = try BatchFixture()
        let other = try g.batchConversation()
        let w2 = await g.worker()
        _ = try await w2.pass()
        let s2 = try XCTUnwrap(g.q.rows("SELECT id FROM batch_submission").first?["id"] as Int64?)
        try g.q.write { db in try g.q.queue.settleBatch(db, submission: s2, live: true, now: g.q.now) }
        let live = try XCTUnwrap(g.q.jobs(other).last)
        _ = try g.prepareLive(live)
        let ignored = try g.write { db in
            try g.q.queue.receiveBatch(db, submission: s2, customID: live.key, outcome: BatchResultParser.parse(line: FakeXAIBatch.completedLine(live.key), model: "grok-4.7"), now: g.q.now)
        }
        XCTAssertEqual(ignored, .ignored)
        XCTAssertEqual(try g.jobState(other), "sending")
    }

    // MARK: xAI cancel, R74 cancel, deadlines and refresh

    func testXAICancelPausesTheRouteForThisVersionAndSendsTheJobsLive() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let w = await f.worker()
        _ = try await w.pass()
        f.fake.cancelByXAI(try XCTUnwrap(f.fake.batches.first?.id))
        f.q.now += BatchWorker.pollInterval
        let changed = try await w.pass()
        XCTAssertTrue(changed)
        XCTAssertEqual(try f.submission(), ["cancelled_by_xai"])
        XCTAssertEqual(try f.submission("error"), ["xai_cancelled"], "Claude C10: the code, never xAI's message")
        XCTAssertTrue(f.route.paused)
        XCTAssertFalse(f.route.usable)
        XCTAssertEqual(f.route.state, .verified, "the choice stays; only this version is paused")
        let job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.route, "live"); XCTAssertEqual(job.error, "batch_no_result")
        XCTAssertTrue(try f.q.queue.due().contains { $0.id == job.id }, "the job is due live")
        XCTAssertEqual(f.defaults.string(forKey: BatchRouteState.pausedKey), "1.0 (1)")
        let next = BatchRouteState(defaults: f.defaults, appVersion: "1.1 (2)")
        XCTAssertTrue(next.usable, "a new app version clears the pause")
        for table in ["batch_submission", "job"] {
            for row in try f.q.rows("SELECT * FROM \(table)") {
                for column in row.columnNames {
                    XCTAssertFalse(String.fromDatabaseValue(row[column] as DatabaseValue)?.contains("secret detail") == true, "\(table).\(column)")
                }
            }
        }
        // A new submission is not made while paused.
        try f.batchConversation("later words", at: 20 * hour)
        let before = f.fake.calls("POST", "/v1/files")
        _ = try await w.pass()
        XCTAssertEqual(f.fake.calls("POST", "/v1/files"), before)
        XCTAssertNotNil(try f.stamps("file_deleted_at")[0], "Claude C16: the cancelled batch's file is deleted")
        XCTAssertEqual(f.fake.liveFiles.filter { $0.filename.hasPrefix("recap-") }.count, 0)
        let overview = try f.read {
            try SpendOverview.load($0, now: f.q.now, timeZone: TimeZone(secondsFromGMT: 0)!, threshold: 50_000_000, settings: f.q.settings, route: f.route)
        }
        XCTAssertEqual(overview.rows.last?.value, SpendOverview.pausedLine)
        XCTAssertEqual(SpendOverview.pausedLine, "Batch paused: the provider refused a batch file.")
    }

    func testDeadlineCancelsThenWaitsForNothingPendingBeforeSettling() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-11T21:02:00Z") // t0 + 7 h: the deadline is t0 + 1 h
        f.fake.slowCancel = true
        let ids = [try f.batchConversation("one", at: 1_000), try f.batchConversation("two", at: 4 * hour)]
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.stamps("expires_at"), [t0 + 7 * hour])
        let refresh = try f.read { try BatchDeadlines.next($0, now: f.q.now) }
        XCTAssertEqual(refresh, t0 + hour, "the earlier of the deadline and an hour from now")
        let keys = try ids.map { try XCTUnwrap(f.q.jobs($0).last?.key) }
        f.fake.complete(only: [keys[0]])
        f.q.now = t0 + hour
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["cancelling"])
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches/"), 1)
        XCTAssertEqual(try ids.map(f.jobState), ["received", "batched"], "Codex 5: a completed line is kept at once; R74: the pending one does not settle")
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["cancelling"])
        f.fake.drainCancel()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try ids.map(f.jobState), ["received", "queued"])
        XCTAssertEqual(try f.q.jobs(ids[1]).last?.route, "live")
        XCTAssertEqual(try f.q.jobs(ids[1]).last?.error, "batch_no_result")
    }

    func testRefreshTakesTheEarlierOfTheRollupDueTimeAndTheBatchDeadline() async throws {
        let f = try BatchFixture()
        f.fake.expireTime = .string("2026-11-11T21:02:00Z")
        try f.batchConversation()
        _ = try await f.worker().pass()
        let refresher = RecordingRefresh()
        let scheduler = RollupScheduler(queue: f.q.queue, settings: { f.q.settings }, now: { f.q.now }, refresher: refresher)
        scheduler.refresh()
        XCTAssertEqual(refresher.submitted.last, Date(timeIntervalSince1970: Double(t0 + hour) / 1000))
        try f.q.write { db in try db.execute(sql: "INSERT INTO rollup_input(scope_key,rev,due_at) VALUES('2026-11-11',1,?)", arguments: [t0 + 600_000]) }
        scheduler.refresh()
        XCTAssertEqual(refresher.submitted.last, Date(timeIntervalSince1970: Double(t0 + 600_000) / 1000))
        try f.q.write { db in try db.execute(sql: "DELETE FROM rollup_input; UPDATE batch_submission SET state='collected', file_deleted_at=1") }
        scheduler.refresh()
        XCTAssertEqual(refresher.cancels, 1)
    }

    // MARK: Route, switch, keys, privacy

    func testAnUnusableRouteSendsNothingAndItsJobsAreDueLive() async throws {
        let f = try BatchFixture(verified: false)
        let id = try f.batchConversation()
        XCTAssertEqual(f.route.state, .unverified, "unverified by default (decision 1)")
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.log.count, 0)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_submission"), 0)
        let job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertTrue(try f.q.queue.due().contains { $0.id == job.id })
        f.route.set(.verified)
        XCTAssertFalse(try f.q.queue.due().contains { $0.id == job.id }, "a usable route keeps xAI batch jobs off the live pick")
        f.route.set(.off)
        XCTAssertTrue(try f.q.queue.due().contains { $0.id == job.id })
        XCTAssertEqual(BatchRouteState(defaults: f.defaults, appVersion: "x").state, .off)
        // OpenRouter batch-route jobs use the same verified-route gate.
        f.route.set(.verified)
        try f.q.write { db in try db.execute(sql: "UPDATE job SET provider='openrouter' WHERE id=?", arguments: [job.id]) }
        XCTAssertFalse(try f.q.queue.due().contains { $0.id == job.id })
        f.route.set(.off)
        XCTAssertTrue(try f.q.queue.due().contains { $0.id == job.id })
    }

    func testTheSwitchStopsEveryRequestButTheLaunchSweepStillRuns() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        try FileManager.default.createDirectory(at: f.tmp.appendingPathComponent("batch"), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: f.tmp.appendingPathComponent("batch/recap-old.jsonl"))
        f.onDevice.value = true
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(f.batchFiles(), [], "the launch sweep is local and runs with the switch on")
        XCTAssertEqual(f.fake.log.count, 0)
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_submission"), 0)
        // Turned on during the upload: the request is cancelled, nothing is created.
        f.onDevice.value = false
        let onDevice = f.onDevice
        f.fake.duringUpload = { onDevice.value = true; await w.cancelInFlight() }
        _ = try await w.pass()
        XCTAssertEqual(f.fake.calls("POST", "/v1/batches"), 0)
        XCTAssertEqual(ours(f).count, 0, "the cancelled upload stored nothing")
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertEqual(f.batchFiles(), [])
        // Off again: the lost upload is looked for by name, then the file goes up and the batch is made.
        f.fake.duringUpload = nil
        f.onDevice.value = false
        _ = try await w.pass()
        XCTAssertEqual(f.fake.calls("GET", "/v1/files"), 1)
        XCTAssertEqual(try f.submission(), ["open"])
    }

    func testAMissingKeyOrA401PausesXAIBeforeAnyOtherRequest() async throws {
        let f = try BatchFixture()
        try f.batchConversation()
        f.keys = NoKeys()
        _ = try await f.worker().pass()
        XCTAssertEqual(f.fake.log.count, 0)
        XCTAssertEqual(f.q.pauses.providers[.xai], .authentication)
        XCTAssertEqual(try f.submission(), ["creating"], "the submission waits; nothing was sent")
        let g = try BatchFixture()
        try g.batchConversation()
        g.fake.fail("POST", "/v1/files", status: 401)
        let w = await g.worker()
        _ = try await w.pass()
        XCTAssertEqual(g.q.pauses.providers[.xai], .authentication)
        g.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        XCTAssertEqual(g.fake.log.count, 1, "paused: no further request")
    }

    func testTheKeyGoesOnlyIntoAuthorizationAndNoSecretOrMessageIsStored() async throws {
        let f = try BatchFixture()
        let ids = try three(f)
        let w = await f.worker()
        _ = try await w.pass()
        let failing = try XCTUnwrap(f.q.jobs(ids[0]).last?.key)
        f.fake.result = { id, _ in id == failing ? FakeXAIBatch.errorLine(id) : FakeXAIBatch.completedLine(id) }
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        let key = TestProviderSecrets.value
        XCTAssertGreaterThan(f.fake.log.count, 4)
        for entry in f.fake.log {
            XCTAssertEqual(entry.authorization, "Bearer \(key)")
            XCTAssertFalse(entry.url.contains(key))
            XCTAssertNil(entry.body.range(of: Data(key.utf8)))
        }
        try f.read { db in
            for table in ["batch_submission", "batch_member", "job_attempt", "job"] {
                for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table)") {
                    for column in row.columnNames {
                        let value = row[column] as DatabaseValue
                        if let text = String.fromDatabaseValue(value) { XCTAssertFalse(text.contains(key) || text.contains("private words"), "\(table).\(column)") }
                        if let blob = Data.fromDatabaseValue(value) { XCTAssertNil(blob.range(of: Data(key.utf8)), "\(table).\(column)") }
                    }
                }
            }
        }
    }

    // MARK: The local file (R133) and a write failure

    /// Muse 7: a write failure sends nothing, but counts toward the attempt cap and backs off,
    /// so a full disk cannot rebuild and rewrite the batch every pass.
    func testAFailedWriteSendsNothingCountsAndBacksOffAndAnUnsafeFolderWritesNothing() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        _ = try await f.worker(write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }).pass()
        XCTAssertEqual(f.fake.log.count, 0)
        XCTAssertEqual(try f.submission(), ["collected"])
        let job = try XCTUnwrap(f.q.jobs(id).last)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.attempts, 1); XCTAssertEqual(job.route, "batch")
        XCTAssertEqual(job.error, "batch_write_failed")
        XCTAssertGreaterThan(job.nextAttemptAt, f.q.now, "backed off")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE outcome='error' AND cost_microusd=0 AND cost_source='price_table'"), 1, "nothing sent: a known zero")
        // `tmp/batch` is a link: nothing is written through it.
        let g = try BatchFixture()
        try g.batchConversation()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("p9-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: g.tmp, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: g.tmp.appendingPathComponent("batch"), withDestinationURL: outside)
        _ = try await g.worker().pass()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertEqual(g.fake.log.count, 0)
    }

    // MARK: Transport integration

    func testTheTransportRunsTheWorkerAfterItsPickLoopAndAppliesWhatArrived() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let w = await f.worker()
        let http = FakeProcessingHTTP { _, _ in XCTFail("no live send"); return (Data(), 500, [:]) }
        let onDevice = f.onDevice
        let transport = ProcessingTransport(queue: f.q.queue, http: http, keys: FakeKeys(), pauses: f.q.pauses, isOnDeviceOnly: { onDevice.value },
                                            now: { f.q.now }, batch: w)
        try await transport.run()
        XCTAssertEqual(try f.jobState(id), "batched")
        f.fake.complete()
        f.q.now += 60_000
        try await transport.run()
        XCTAssertEqual(try f.jobState(id), "batched", "not yet due to poll")
        // A background refresh asks for a poll first, then runs the transport.
        await w.requestPoll()
        try await transport.run()
        XCTAssertEqual(try f.jobState(id), "done", "received in the worker's pass, applied in the next round")
    }
}

final class RecordingRefresh: ProcessingRefreshScheduling, @unchecked Sendable {
    var submitted: [Date] = []
    var cancels = 0
    func submit(earliest: Date) { submitted.append(earliest) }
    func cancel() { cancels += 1 }
}

struct NoKeys: ProviderKeyStoring {
    func save(_ key: String, for provider: ProcessingProvider) throws {}
    func read(for provider: ProcessingProvider) throws -> String? { nil }
    func contains(_ provider: ProcessingProvider) throws -> Bool { false }
    func delete(for provider: ProcessingProvider) throws {}
}

extension BatchFixture {
    /// The live path's prepare (marks the job `sending`).
    func prepareLive(_ job: ProcessingQueue.Job) throws -> ProcessingQueue.Prepared {
        try XCTUnwrap(q.queue.prepare(jobID: job.id, gate: { true }))
    }
}

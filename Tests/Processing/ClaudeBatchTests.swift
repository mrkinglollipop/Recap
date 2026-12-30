import Foundation
import GRDB
import XCTest
@testable import Recap

/// SO-F: Cheaper Route on Claude's Message Batches, run through the production worker, queue and
/// ledger against an in-memory fake of the documented API. No network.
final class FakeClaudeBatch: BatchHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    var status = "in_progress"
    var customIDs: [String] = []
    /// Indexes (in request order) answered `errored`; the rest `succeeded`.
    var errored: Set<Int> = []
    var incomplete = false
    var text = extraction(items: [XItem(text: "Footings need 4 inches")])
    /// Lists a batch from long ago, ended, whose results Claude no longer serves (29 days).
    var oldBatch = false
    var calls: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    func finish(errored: Set<Int> = []) { self.errored = errored; status = "ended" }

    private func batch() -> Data {
        let n = Int64(customIDs.count), ended = status == "ended"
        let counts: [String: Any] = ["processing": ended ? 0 : n, "succeeded": ended ? n - Int64(errored.count) : 0, "errored": ended ? Int64(errored.count) : 0,
                                     "canceled": 0, "expired": 0]
        return try! JSONSerialization.data(withJSONObject: [
            "id": "msgbatch_fixture", "type": "message_batch", "processing_status": status, "request_counts": counts,
            "created_at": "2026-11-11T14:02:00Z", "expires_at": "2026-11-12T14:02:00Z", "ended_at": ended ? "2026-11-11T14:30:00Z" : NSNull(),
            "results_url": ended ? "https://api.anthropic.com/v1/messages/batches/msgbatch_fixture/results" : NSNull()])
    }
    private func results() -> Data {
        var out = Data()
        for (index, id) in customIDs.enumerated() {
            let result: [String: Any]
            if errored.contains(index) {
                result = ["type": "errored", "error": ["type": "error", "error": ["type": "invalid_request_error", "message": "fixture"]]]
            } else {
                var message = try! JSONSerialization.jsonObject(with: ClaudeProviderTests.response(content: [["type": "text", "text": text]])) as! [String: Any]
                if incomplete { message["stop_reason"] = "max_tokens" }
                result = ["type": "succeeded", "message": message]
            }
            out.append(try! JSONSerialization.data(withJSONObject: ["custom_id": id, "result": result], options: [.sortedKeys]))
            out.append(Data("\n".utf8))
        }
        return out
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); recorded.append(request); lock.unlock()
        let path = request.url!.path
        let data: Data
        switch (request.httpMethod ?? "GET", path) {
        case ("POST", "/v1/messages/batches"):
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            customIDs = (body["requests"] as! [[String: Any]]).map { $0["custom_id"] as! String }
            data = batch()
        case ("GET", "/v1/messages/batches/msgbatch_fixture"): data = batch()
        case ("GET", "/v1/messages/batches"):
            var listed: [Any] = try [JSONSerialization.jsonObject(with: batch())]
            if oldBatch {
                listed.append([
                    "id": "msgbatch_old", "type": "message_batch", "processing_status": "ended",
                    "request_counts": ["processing": 0, "succeeded": 1, "errored": 0, "canceled": 0, "expired": 0],
                    "created_at": "2026-10-01T09:00:00Z", "expires_at": "2026-10-02T09:00:00Z", "ended_at": "2026-10-01T09:30:00Z",
                    "results_url": "https://api.anthropic.com/v1/messages/batches/msgbatch_old/results"] as [String: Any])
            }
            data = try JSONSerialization.data(withJSONObject: ["data": listed, "has_more": false, "last_id": "msgbatch_fixture"])
        case ("GET", "/v1/messages/batches/msgbatch_fixture/results"): data = results()
        case ("POST", "/v1/messages/batches/msgbatch_fixture/cancel"): status = status == "ended" ? "ended" : "canceling"; data = batch()
        default: return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
    }
    func upload(_ request: URLRequest, fromFile: URL) async throws -> (Data, HTTPURLResponse) { XCTFail("Claude batches are inline"); throw URLError(.badURL) }
}

final class ClaudeBatchTests: XCTestCase {
    private let claude = ConversationBuilder.JobSettings(provider: "anthropic", model: "claude-opus-5-5", effort: "medium")

    private func fixture(on: Bool = true) throws -> BatchFixture {
        let f = try BatchFixture(verified: false)
        f.defaults.set("anthropic", forKey: "processing.provider")
        f.route.set(.verified)
        f.route.setOwnerEnabled(on)
        f.q.settings = claude
        f.keys = ClaudeFixtureKeys()
        return f
    }
    private func worker(_ f: BatchFixture, _ fake: FakeClaudeBatch) -> BatchWorker {
        let settings = claude
        return BatchWorker(queue: f.q.queue, http: fake, keys: f.keys, pauses: f.q.pauses, isOnDeviceOnly: { f.onDevice.value },
                           settings: { settings }, route: f.route, tmp: f.tmp, now: { f.q.now })
    }

    @MainActor func testServerCreatesTheOriginalClaudeBatchAndPhoneAppliesItOnceAtBatchPrice() async throws {
        try await exerciseServerBatch(withdrawPhotoAccess: false)
    }

    /// A photo conversation's batch sends only its transcript. No photo is read, and the result still
    /// publishes if photo access is withdrawn.
    @MainActor func testServerBatchOfAPhotoConversationCarriesNoPhotoAndPublishesWithoutPhotoAccess() async throws {
        try await exerciseServerBatch(withdrawPhotoAccess: true)
    }

    /// Codex #946 round 8: the app dies before the complete POST lands. The next wake rebuilds the request from the
    /// stored members, and must rebuild the same text-only copy, not one with photos.
    @MainActor func testAResumedServerBatchOfAPhotoConversationRebuildsTheSameTextOnlyCopy() async throws {
        try await exerciseServerBatch(withdrawPhotoAccess: true, interruptBeforeSeal: true)
    }

    @MainActor private func exerciseServerBatch(withdrawPhotoAccess: Bool, interruptBeforeSeal: Bool = false) async throws {
        let previousPhotos = PhotoContext.shared.library
        defer { PhotoContext.shared.register(previousPhotos) }
        let f = try fixture()
        f.q.now = t0 + 500_000
        let provider = FakeClaudeBatch()
        provider.text = extraction(items: [XItem(kind: "promise", text: "Send the lease")])
        let server = FakeDeliveryAPI()
        let secrets = ServerFirstRecapSecretStore(items: FakeArchiveSecItems())
        let session = AccountSession(token: "fixture", accountID: "tester", appleUser: "fixture-user", created: false)
        try f.write { db in
            try AccountSettings.set(db, value: ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey)
        }
        f.q.testPilot.value = .on
        var library: FixturePhotoLibrary?
        if withdrawPhotoAccess {
            let photo = "FIXTURE/L0/001"
            library = FixturePhotoLibrary([.init(id: photo, created: t0 + 1_000)], images: [photo: Data([0xff, 0xd8, 1, 2, 0xff, 0xd9])])
            PhotoContext.shared.register(library)
            try f.write {
                try AccountSettings.set($0, value: true, forKey: PhotoPreferences.showKey)
                try AccountSettings.set($0, value: true, forKey: PhotoPreferences.claudeKey)
            }
        }
        let actions = try FirstRecapRoutineFixture(f.q)
        let conversation = try f.batchConversation("I will send the lease", at: t0)
        let job = try XCTUnwrap(f.q.desired(conversation).first)
        let model = claude
        func makeWorker() -> BatchWorker {
            let batches = ServerFirstRecapBatch(queue: f.q.queue, keys: f.keys, secrets: secrets, session: { session }, api: { _ in server })
            return BatchWorker(queue: f.q.queue, http: provider, keys: f.keys, pauses: f.q.pauses, isOnDeviceOnly: { false },
                               settings: { model }, route: f.route, tmp: f.tmp, now: { f.q.now }, serverBatches: batches)
        }

        let initial = makeWorker()
        server.loseNextCompleteBeforeSeal = interruptBeforeSeal
        _ = try await initial.pass()
        if withdrawPhotoAccess, let stored = try f.q.queue.job(id: job.id)?.requestBody {
            // The server copy of a member that names a photo carries no image (else the server is never offered it).
            let text = ProcessingQueue.serverBody(stored)
            XCTAssertFalse(PhotoAttachments.identifiers(in: stored).isEmpty, "the stored body names its photo")
            XCTAssertTrue(PhotoAttachments.identifiers(in: text).isEmpty, String(decoding: text.prefix(700), as: UTF8.self))
            XCTAssertFalse(ServerFirstRecapBatch.carriesImages(text), String(decoding: text.prefix(700), as: UTF8.self))
        }
        if interruptBeforeSeal {
            try f.reopen() // No request survives in memory: the next wake rebuilds it from the stored members.
            _ = try await makeWorker().pass()
            XCTAssertTrue(server.cancellations.isEmpty, "the rebuilt copy matches the reservation")
        }
        // An interrupted seal uploads the same part again; both copies are identical text-only bytes.
        let uploads = interruptBeforeSeal ? 2 : 1
        XCTAssertEqual(server.uploaded.count, uploads)
        XCTAssertEqual(Set(server.uploaded).count, 1)
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertTrue(try f.read { db in
            var detail = ProcessingStore.RecapDetail()
            try ProcessingStore.writer(db, conversation: conversation, into: &detail)
            return detail.waitingOnRecapServer
        })
        XCTAssertTrue(provider.calls.isEmpty)
        let frame = try XCTUnwrap(server.uploaded.last)
        let submission = try XCTUnwrap(f.q.scalar("SELECT id FROM batch_submission") as Int64?)
        let lines = try f.read { try f.q.queue.batchFileLines($0, submission: submission) }
        let key = try XCTUnwrap(f.keys.readClaude(account: "1"))
        let bodies = lines.map { ProcessingQueue.serverBody($0.line) } // The server gets the text-only copies.
        let planned = try AnthropicBatchWire.create(key: key, lines: bodies)
        XCTAssertEqual(frame, try ServerFirstRecapRequest.envelope(planned, provider: .anthropic, account: "1"))
        let customID = try XCTUnwrap(f.q.scalar("SELECT custom_id FROM batch_member") as String?)
        XCTAssertTrue(AnthropicBatchWire.isRecoveryID(customID))
        XCTAssertNotEqual(customID, job.key)
        let forwarded = try XCTUnwrap(try server.uploadedProviderRequests().requests.first)
        XCTAssertEqual(forwarded.account, "1")
        XCTAssertEqual(forwarded.request.url, planned.url)
        XCTAssertEqual(forwarded.request.httpBody, planned.httpBody)
        XCTAssertEqual(forwarded.request.value(forHTTPHeaderField: "x-api-key"), key)
        if withdrawPhotoAccess {
            let body = try XCTUnwrap(forwarded.request.httpBody)
            let batch = try JSONDecoder().decode(ProviderJSON.self, from: body)
            let messages = try XCTUnwrap(batch["requests"]?.array?.first?["params"]?["messages"]?.array)
            let images = messages.flatMap { $0["content"]?.array ?? [] }.filter { $0["type"]?.string == "image" }
            XCTAssertTrue(images.isEmpty, "no photo goes to the server")
            XCTAssertFalse(ServerFirstRecapBatch.carriesImages(body))
            XCTAssertFalse(String(decoding: frame, as: UTF8.self).contains(PhotoAttachments.prefix))
            XCTAssertFalse(PhotoAttachments.identifiers(in: try XCTUnwrap(f.q.queue.job(id: job.id)?.requestBody)).isEmpty,
                           "the stored body keeps its photos for a phone send")
            XCTAssertEqual(library?.requested.isEmpty, true, "no photo is read for the server")
        }
        let (receipt, response) = try await provider.send(forwarded.request)
        server.onAcknowledge = {
            XCTAssertEqual(try f.submission("batch_id"), ["msgbatch_fixture"], "persist the batch ID before acknowledgment")
        }

        try f.reopen()
        let resumed = makeWorker()
        server.state = "uncertain"
        await resumed.serverCreateWake()
        XCTAssertEqual(try f.submission(), ["creating"])
        XCTAssertEqual(server.acknowledgements, 0)
        XCTAssertEqual(server.uploaded.count, uploads)

        server.reply = .init(status: response.statusCode, headers: [:], body: receipt)
        server.state = "ready"
        f.q.testPilot.value = .off
        server.loseNextReply = true
        await resumed.serverCreateWake()
        XCTAssertEqual(server.acknowledgements, 0)
        await resumed.serverCreateWake()
        XCTAssertEqual(server.acknowledgements, 1)
        XCTAssertEqual(server.uploaded.count, uploads)
        XCTAssertTrue(server.cancellations.isEmpty, "Turning the pilot off preserves a purchased batch")
        XCTAssertTrue(try f.read { db in
            var detail = ProcessingStore.RecapDetail()
            try ProcessingStore.writer(db, conversation: conversation, into: &detail)
            return detail.waitingOnRecapServer
        }, "The provider batch is still open after the handoff receipt is acknowledged")

        if withdrawPhotoAccess { PhotoContext.shared.register(nil) }
        provider.finish()
        await resumed.serverCreateWake()
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND photo_ids IS NULL"), 1,
                       "a server-written recap saw no photo")
        try await actions.fire(f.q)
        XCTAssertEqual(try f.q.queue.applyReady(), 0)
        try await actions.fire(f.q)
        actions.assertOnce()
        XCTAssertEqual(provider.calls.filter { $0.httpMethod == "POST" }.count, 1)
        let usage = ProviderUsage(inputTokens: 350, cachedTokens: 200, outputTokens: 20, reasoningTokens: nil, cacheWriteTokens: 50)
        let batchCost = ClaudeAPI.cost(model: model.model, usage: usage, batch: true).microUSD
        let paid = try f.q.scalar("SELECT cost_microusd FROM job_attempt WHERE job_id=? AND outcome='ok'", [job.id]) as Int64?
        XCTAssertNotNil(batchCost)
        XCTAssertEqual(paid, batchCost)
        XCTAssertEqual(try f.q.count("""
            SELECT COUNT(*) FROM run r JOIN summary s ON s.run_id=r.id
            WHERE r.job_id=? AND r.provider='anthropic' AND r.applied=1 AND r.via_batch=1
              AND s.scope='conversation' AND s.scope_key=?
            """, [job.id, String(conversation)]), 1)
    }

    func testPaidIncompleteServerBatchDoesNotRequeueLive() async throws {
        let f = try fixture(), provider = FakeClaudeBatch()
        f.q.now = t0 + 500_000
        let id = try f.batchConversation("A first recap with an incomplete paid response", at: t0)
        let job = try XCTUnwrap(f.q.desired(id).first)
        let w = worker(f, provider)
        _ = try await w.pass()
        try f.write { try $0.execute(sql: "UPDATE batch_submission SET server_created=1 WHERE state='open'") }
        provider.incomplete = true
        provider.finish()
        await w.requestPoll()
        _ = try await w.pass()
        XCTAssertEqual(try f.q.queue.job(id: job.id)?.state, "failed")
        XCTAssertTrue(try f.q.queue.due().isEmpty)
        XCTAssertEqual(provider.calls.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testCatchUpWorkGoesAsOneClaudeBatchAndAppliesAtHalfPrice() async throws {
        let f = try fixture(), fake = FakeClaudeBatch()
        let a = try f.batchConversation("first catch-up", reason: "improve")
        let b = try f.batchConversation("second catch-up", at: 10_000_000, reason: "transcript_replaced")
        let live = try f.q.conversation([("a live recap", 20_000_000, 20_002_000)])
        let w = worker(f, fake)
        _ = try await w.pass()
        let create = try XCTUnwrap(fake.calls.first)
        XCTAssertEqual(create.httpMethod, "POST")
        XCTAssertEqual(create.url?.absoluteString, "https://api.anthropic.com/v1/messages/batches")
        XCTAssertEqual(create.value(forHTTPHeaderField: "x-api-key"), "fixture-one", "the active account's key")
        XCTAssertEqual(create.value(forHTTPHeaderField: "anthropic-version"), ClaudeAPI.version)
        XCTAssertNil(create.value(forHTTPHeaderField: "Authorization"))
        let body = try JSONDecoder().decode(ProviderJSON.self, from: XCTUnwrap(create.httpBody))
        let requests = try XCTUnwrap(body["requests"]?.array)
        XCTAssertEqual(requests.count, 2, "catch-up work only; a new conversation's recap stays live")
        let keys = Set(try f.q.rows("SELECT job_key FROM job WHERE target IN (?,?)", [String(a), String(b)]).map { $0["job_key"] as String })
        XCTAssertEqual(Set(requests.compactMap { $0["custom_id"]?.string }), keys)
        for request in requests {
            let params = try XCTUnwrap(request["params"])
            XCTAssertEqual(params["model"]?.string, "claude-opus-5-5")
            XCTAssertNil(params["fallbacks"], "batches refuse server-side fallback")
            XCTAssertNil(params["stream"])
            XCTAssertEqual(params["output_config"]?["format"]?["type"]?.string, "json_schema")
            XCTAssertNotNil(params["messages"]?.array?.first?["content"]?.string)
        }
        XCTAssertEqual(try f.jobState(a), "batched"); XCTAssertEqual(try f.jobState(live), "queued")
        XCTAssertEqual(try f.q.scalar("SELECT route FROM job WHERE target=?", [String(live)]) as String?, "live")
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertTrue(try XCTUnwrap(f.submission("name").first ?? nil).hasSuffix(".1"), "the account rides in the name")

        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "batched", "nothing until the batch ended")
        XCTAssertFalse(fake.calls.contains { $0.url!.path.hasSuffix("/results") })

        fake.finish(errored: [1])
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        let first = fake.customIDs[0], second = fake.customIDs[1]
        let received = try f.q.rows("SELECT target,state,route FROM job WHERE job_key IN (?,?)", [first, second])
        XCTAssertEqual(Set(received.map { $0["state"] as String }), ["received", "queued"], "the errored line goes back live")
        XCTAssertEqual(try f.q.scalar("SELECT route FROM job WHERE job_key=?", [second]) as String?, "live")
        // Half the live price, from the existing batch rate.
        let usage = ProviderUsage(inputTokens: 350, cachedTokens: 200, outputTokens: 20, reasoningTokens: nil, cacheWriteTokens: 50)
        let half = try XCTUnwrap(ClaudeAPI.cost(model: "claude-opus-5-5", usage: usage, batch: true).microUSD)
        XCTAssertEqual(half * 2, ClaudeAPI.cost(model: "claude-opus-5-5", usage: usage).microUSD)
        XCTAssertEqual(try f.q.scalar("SELECT cost_microusd FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.job_key=?", [first]) as Int64?, half)
        let accounts = try f.read { try ClaudeLedger.accounts($0, start: t0 - 1, end: f.q.now + 1) }
        XCTAssertEqual(accounts["1"], half, "batch charges appear under the account that paid")
        XCTAssertEqual(try f.q.queue.applyReady(), 1, "applied through the same path as every batch result")
    }

    /// First recap (Codex on #397): Improve With on ChatGPT, First Recap on Claude, Half-Price Catch-Up
    /// on and verified for Claude. A Claude first recap's catch-up work follows Claude's own route: it
    /// is not sent live at the full price, it goes in a Claude batch, and Claude's switch (not the one
    /// Improve With's provider setting points at) sends it live once turned off.
    func testAClaudeFirstRecapTakesClaudesBatchesWhileImproveWithIsChatGPT() async throws {
        let f = try fixture(), fake = FakeClaudeBatch()
        var mixed = ConversationBuilder.JobSettings(provider: "openai", model: "gpt-6.2-sol", effort: "medium")
        mixed.firstRecap = ConversationBuilder.JobSettings.Model(provider: "anthropic", model: "claude-sonnet-5-5", effort: "medium")
        f.q.settings = mixed
        f.defaults.set("openai", forKey: "processing.provider")
        XCTAssertTrue(f.route.isUsable(for: .anthropic))
        XCTAssertFalse(f.route.isUsable(for: .openai), "ChatGPT has no batch route")

        let replaced = try f.batchConversation("a corrected transcript", reason: "transcript_replaced")
        let job = try XCTUnwrap(try f.q.jobs(replaced).last)
        XCTAssertEqual([job.provider, job.model, job.route], ["anthropic", "claude-sonnet-5-5", "batch"])
        let dueFirst: [Int64] = try f.q.queue.due().map { (due: ProcessingQueue.Job) -> Int64 in due.id }
        XCTAssertFalse(dueFirst.contains(job.id), "Claude's usable route keeps the work off the live price")

        let w = BatchWorker(queue: f.q.queue, http: fake, keys: f.keys, pauses: f.q.pauses, isOnDeviceOnly: { f.onDevice.value },
                            settings: { mixed }, route: f.route, tmp: f.tmp, now: { f.q.now })
        _ = try await w.pass()
        let create = try XCTUnwrap(fake.calls.first)
        XCTAssertEqual(create.url?.absoluteString, "https://api.anthropic.com/v1/messages/batches")
        XCTAssertEqual(try f.jobState(replaced), "batched")

        // Claude's switch decides, whatever Improve With's provider setting points at.
        f.defaults.set(false, forKey: BatchRouteState.claudeOnKey)
        let later = try f.batchConversation("another correction", at: 10_000_000, reason: "transcript_replaced")
        let laterJob = try XCTUnwrap(try f.q.jobs(later).last)
        let dueLater: [Int64] = try f.q.queue.due().map { (due: ProcessingQueue.Job) -> Int64 in due.id }
        XCTAssertTrue(dueLater.contains(laterJob.id), "Claude's route off: the work goes live")
    }

    func testLostCreateDoesNotBuyTheSameWorkAgainWhileClaudeIsStillProcessing() async throws {
        let f = try fixture(), fake = FakeClaudeBatch()
        let id = try f.batchConversation("catch-up after a relaunch", reason: "improve")
        let first = worker(f, fake)
        await first.setHook { if case .created = $0 { throw SimulatedKill() } }
        do { _ = try await first.pass(); XCTFail("expected a kill after Claude accepted") } catch is SimulatedKill {}
        try f.reopen()
        let relaunched = worker(f, fake)
        _ = try await relaunched.pass()
        f.q.now += BatchWorker.missWindow + BatchWorker.pollInterval
        await relaunched.requestPoll(); _ = try await relaunched.pass()
        XCTAssertEqual(fake.calls.filter { $0.httpMethod == "POST" && $0.url?.path == "/v1/messages/batches" }.count, 1,
                       "a pending Claude batch has no visible custom ids yet; that is not evidence it was never created")
        fake.finish()
        await relaunched.requestPoll(); _ = try await relaunched.pass()
        await relaunched.requestPoll(); _ = try await relaunched.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.jobState(id), "received")
        XCTAssertEqual(try f.q.queue.applyReady(), 1)
    }

    /// Audit 2 #17: an old batch whose results Claude has dropped used to fail every list, so a
    /// lost create stayed `creating` for good and blocked every later Claude batch.
    func testLostCreateIsRecoveredPastAnOldBatchWhoseResultsAreGone() async throws {
        let f = try fixture(), fake = FakeClaudeBatch()
        fake.oldBatch = true
        let id = try f.batchConversation("catch-up after a relaunch", reason: "improve")
        let first = worker(f, fake)
        await first.setHook { if case .created = $0 { throw SimulatedKill() } }
        do { _ = try await first.pass(); XCTFail("expected a kill after Claude accepted") } catch is SimulatedKill {}
        try f.reopen()
        let relaunched = worker(f, fake)
        fake.finish()
        _ = try await relaunched.pass()
        XCTAssertEqual(try f.submission(), ["open"], "the lost create is found by its custom ids")
        await relaunched.requestPoll(); _ = try await relaunched.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.jobState(id), "received")
        XCTAssertFalse(fake.calls.contains { $0.url!.path.hasPrefix("/v1/messages/batches/msgbatch_old") },
                       "a batch older than the submission is never read")
        XCTAssertEqual(fake.calls.filter { $0.httpMethod == "POST" && $0.url?.path == "/v1/messages/batches" }.count, 1)
    }

    /// Audit 2 #17: inside the 24-hour window the list is read on the poll cadence, not on every
    /// transport pass (each read downloads every recent ended batch's results).
    func testLostCreateListsOnlyOnThePollCadenceWhileWaiting() async throws {
        let f = try fixture(), fake = FakeClaudeBatch()
        _ = try f.batchConversation("catch-up", reason: "improve")
        let first = worker(f, fake)
        await first.setHook { if case .created = $0 { throw SimulatedKill() } }
        do { _ = try await first.pass(); XCTFail("expected a kill after Claude accepted") } catch is SimulatedKill {}
        try f.reopen()
        let relaunched = worker(f, fake)
        func lists() -> Int { fake.calls.filter { $0.httpMethod == "GET" && $0.url?.path == "/v1/messages/batches" }.count }
        _ = try await relaunched.pass()
        XCTAssertEqual(lists(), 1)
        for _ in 0..<5 { _ = try await relaunched.pass() }
        XCTAssertEqual(lists(), 1, "no list between polls while Claude may still be processing")
        f.q.now += BatchWorker.pollInterval
        _ = try await relaunched.pass()
        XCTAssertEqual(lists(), 2)
    }

    func testTheSwitchIsOffByDefaultAndOffSendsCatchUpWorkLive() async throws {
        let f = try fixture(on: false), fake = FakeClaudeBatch()
        XCTAssertFalse(f.route.usable, "verified but not turned on")
        let id = try f.batchConversation("catch-up", reason: "improve")
        _ = try await worker(f, fake).pass()
        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(try f.q.queue.due().map(\.target), [String(id)], "an unusable route sends batch-route work live")
        // A verification for xAI does not carry over to Claude.
        let other = try BatchFixture(verified: true)
        other.defaults.set("anthropic", forKey: "processing.provider")
        XCTAssertEqual(other.route.state, .unverified)
        other.route.setOwnerEnabled(true)
        XCTAssertFalse(other.route.usable)
    }

    func testCancelReachesClaudeAndFinishedLinesStillApply() async throws {
        let f = try fixture(), fake = FakeClaudeBatch()
        let id = try f.batchConversation("catch-up", reason: "improve")
        let w = worker(f, fake)
        _ = try await w.pass()
        try await w.cancel(try XCTUnwrap(f.q.scalar("SELECT id FROM batch_submission") as Int64?))
        XCTAssertTrue(fake.calls.contains { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/cancel") })
        XCTAssertEqual(try f.submission(), ["cancelling"])
        fake.finish()
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.jobState(id), "received", "a line that finished before the cancel is kept")
    }

    func testTheRouteCheckVerifiesOnClaudeAndAnyMissTurnsItOff() async throws {
        let f = try fixture(on: true)
        f.route.set(.unverified)
        let fake = FakeClaudeBatch()
        fake.text = #"{"ok":true}"#
        // The third request answers cut off (stop_reason max_tokens), as a cap of 1 would.
        let truncated = CutOffThird(base: fake)
        var check = ClaudeBatchCheck(http: truncated, keys: ClaudeFixtureKeys(), route: f.route, model: "claude-opus-5-5", account: "1")
        check.wait = { _ in fake.finish() }
        let result = await check.run()
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(f.route.state, .verified)
        let create = try XCTUnwrap(fake.calls.first?.httpBody)
        let params = try XCTUnwrap(try JSONDecoder().decode(ProviderJSON.self, from: create)["requests"]?.array?.map { $0["params"] })
        XCTAssertEqual(params.map { $0?["max_tokens"]?.integer }, [512, 512, 2])
        // A third line that is not cut off proves nothing about the cap: off.
        f.route.set(.unverified)
        let plain = FakeClaudeBatch(); plain.text = #"{"ok":true}"#
        var miss = ClaudeBatchCheck(http: plain, keys: ClaudeFixtureKeys(), route: f.route, model: "claude-opus-5-5", account: "1")
        miss.wait = { _ in plain.finish() }
        let missed = await miss.run()
        XCTAssertEqual(missed, .off("check_line_3"))
        XCTAssertEqual(f.route.state, .off)
        XCTAssertTrue(plain.calls.contains { $0.url!.path.hasSuffix("/cancel") }, "a failed check still stops the batch")
    }

    /// RQ-1: a batch request sends the recap schema exactly as the live call does, its properties in the contract's
    /// required order (evidence before labels), not alphabetized by the batch body's sorted keys.
    func testABatchRequestKeepsTheSchemasPropertyOrder() throws {
        let schema = try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8))
        var input = StructuredRequest(model: "claude-opus-5-5", system: ExtractionContract.prompt, input: "[1] Ana: hello",
                                      schemaName: ProcessingQueue.schemaName, schema: schema, kind: .extract)
        input.schemaText = ExtractionContract.schema
        let stored = try ClaudeProviderAdapter().body(for: input)
        let rendered = try ClaudeSchema.bytes(schema)
        XCTAssertNotNil(stored.range(of: rendered), "the live body carries the ordered schema")
        let lines = [ProcessingQueue.batchLine(key: String(repeating: "a", count: 64), body: stored),
                     ProcessingQueue.batchLine(key: String(repeating: "b", count: 64), body: stored)]
        let body = try XCTUnwrap(try AnthropicBatchWire.create(key: "fixture-one", lines: lines).httpBody)
        XCTAssertEqual(String(decoding: body, as: UTF8.self).components(separatedBy: String(decoding: rendered, as: UTF8.self)).count, 3,
                       "each request carries the schema exactly as the live call sends it")
        // The recap items' properties, in the contract's required order.
        let order = try XCTUnwrap(schema["properties"]?["items"]?["items"]?["required"]?.array?.compactMap(\.string))
        XCTAssertNotEqual(order, order.sorted(), "the contract's order is not alphabetical, so a sorted body fails here")
        let text = String(decoding: body, as: UTF8.self)
        let start = try XCTUnwrap(text.range(of: "\"properties\":{\"\(order[0])\":"), "the item properties open with \(order[0])")
        let end = try XCTUnwrap(text.range(of: "\"required\":[\"\(order[0])\"", range: start.upperBound..<text.endIndex))
        var cursor = start.lowerBound
        for name in order {
            let found = try XCTUnwrap(text.range(of: "\"\(name)\":", range: cursor..<end.lowerBound), name)
            cursor = found.upperBound
        }
        // Otherwise the request is the stored body, less what batches refuse.
        let requests = try XCTUnwrap(try JSONDecoder().decode(ProviderJSON.self, from: body)["requests"]?.array)
        XCTAssertEqual(requests.compactMap { $0["custom_id"]?.string }, [String(repeating: "a", count: 64), String(repeating: "b", count: 64)])
        let original = try JSONDecoder().decode(ProviderJSON.self, from: stored)
        for request in requests {
            let params = try XCTUnwrap(request["params"])
            XCTAssertEqual(params["output_config"], original["output_config"])
            XCTAssertEqual(params["messages"], original["messages"])
            XCTAssertNil(params["fallbacks"]); XCTAssertNil(params["stream"])
        }
    }
}

/// Answers the check's third request with `stop_reason: max_tokens`.
private final class CutOffThird: BatchHTTP, @unchecked Sendable {
    let base: FakeClaudeBatch
    init(base: FakeClaudeBatch) { self.base = base }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await base.send(request)
        guard request.url!.path.hasSuffix("/results") else { return (data, response) }
        var lines = data.split(separator: 0x0A).map { Data($0) }
        var last = try JSONSerialization.jsonObject(with: lines[2]) as! [String: Any]
        var result = last["result"] as! [String: Any], message = result["message"] as! [String: Any]
        message["stop_reason"] = "max_tokens"; message["content"] = [["type": "text", "text": "{"]]
        result["message"] = message; last["result"] = result
        lines[2] = try JSONSerialization.data(withJSONObject: last)
        return (lines.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }, response)
    }
    func upload(_ request: URLRequest, fromFile: URL) async throws -> (Data, HTTPURLResponse) { throw URLError(.badURL) }
}

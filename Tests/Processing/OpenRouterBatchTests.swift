import Foundation
import GRDB
import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// Runs the production worker and ledger with an inline-only fake. No provider network calls.
final class OpenRouterBatchTests: XCTestCase {
    private func fixture() throws -> BatchFixture {
        let f = try BatchFixture()
        f.q.settings = .init(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
        return f
    }
    private func worker(_ f: BatchFixture, _ fake: FakeOpenRouterBatch) -> BatchWorker {
        let settings = f.q.settings
        return BatchWorker(queue: f.q.queue, http: fake, keys: f.keys, pauses: f.q.pauses,
                           isOnDeviceOnly: { f.onDevice.value }, settings: { settings }, route: f.route,
                           tmp: f.tmp, now: { f.q.now })
    }
    func testInlineCreatePollMixedResultsAndLedger() async throws {
        let f = try fixture(), fake = FakeOpenRouterBatch()
        let a = try f.batchConversation(), b = try f.batchConversation("second", at: 10_000_000)
        let w = worker(f, fake)
        _ = try await w.pass()
        XCTAssertEqual(fake.calls.map { $0.httpMethod! }, ["POST"])
        let create = try XCTUnwrap(fake.calls.first), body = try JSONDecoder().decode(ProviderJSON.self, from: XCTUnwrap(create.httpBody))
        XCTAssertEqual(create.url?.absoluteString, "https://openrouter.ai/api/v1/batches")
        XCTAssertTrue(create.value(forHTTPHeaderField: "Authorization") == "Bearer \(TestProviderSecrets.value)")
        XCTAssertFalse(String(decoding: create.httpBody!, as: UTF8.self).contains(TestProviderSecrets.value))
        XCTAssertEqual(body["model"]?.string, "x-ai/grok-4.7")
        XCTAssertEqual(body["endpoint"]?.string, "/v1/responses")
        XCTAssertNil(body["input_file_id"])
        let requests = try XCTUnwrap(body["requests"]?.array)
        XCTAssertEqual(requests.count, 2)
        XCTAssertNotNil(requests[0]["body"]?["input"])
        XCTAssertEqual(requests[0]["body"]?["text"]?["format"]?["type"]?.string, "json_schema")
        XCTAssertNil(requests[0]["body"]?["messages"])
        XCTAssertEqual(f.batchFiles(), [])
        fake.status = "in_progress"
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "batched")
        fake.finish(fail: [1])
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "received")
        XCTAssertEqual(try f.jobState(b), "queued")
        XCTAssertEqual(try f.submission(), ["collected"])
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job_attempt WHERE cost_microusd=12300 AND cost_source='provider'"), 1)
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job_attempt"), 2)
        let spend = try f.read { try SpendLedger.month($0, now: f.q.now, timeZone: TimeZone(secondsFromGMT: 0)!, batchUsable: true) }
        XCTAssertEqual(spend.openRouterMicroUSD, 12_300); XCTAssertEqual(spend.xaiMicroUSD, 0)
        XCTAssertEqual(spend.calls, 2)
        XCTAssertEqual(fake.calls.filter { $0.httpMethod == "DELETE" }.count, 1)
        XCTAssertFalse(fake.calls.contains { $0.url!.path.contains("files") || $0.url!.path.contains("cancel") })
        XCTAssertEqual(try f.q.queue.applyReady(), 1)
    }
    func testFailedExpiredAndCancelledSettleWithoutAResultsArray() async throws {
        for terminal in ["failed", "expired", "cancelled"] {
            let f = try fixture(), fake = FakeOpenRouterBatch()
            let id = try f.batchConversation(), w = worker(f, fake)
            _ = try await w.pass()
            fake.status = terminal
            await w.requestPoll(); _ = try await w.pass()
            XCTAssertEqual(try f.submission(), ["collected"], terminal)
            XCTAssertEqual(try f.jobState(id), "queued", terminal)
            XCTAssertEqual(try f.q.scalar("SELECT route FROM job WHERE target=?", [String(id)]) as String?, "live")
            XCTAssertEqual(fake.calls.filter { $0.httpMethod == "DELETE" }.count, 1)
        }
    }
    func testCancelStopsWaitingAndLaterCollectsFinishedLines() async throws {
        let f = try fixture(), fake = FakeOpenRouterBatch()
        let id = try f.batchConversation(), w = worker(f, fake)
        _ = try await w.pass()
        try await w.cancel(try XCTUnwrap(f.q.scalar("SELECT id FROM batch_submission") as Int64?))
        XCTAssertEqual(try f.submission(), ["cancelling"])
        XCTAssertEqual(try f.jobState(id), "batched")
        XCTAssertTrue(fake.calls.allSatisfy { $0.httpMethod == "POST" || $0.httpMethod == "GET" })
        fake.finish()
        let relaunched = worker(f, fake)
        _ = try await relaunched.pass()
        XCTAssertEqual(try f.jobState(id), "received")
        XCTAssertEqual(try f.q.queue.applyReady(), 1)
        XCTAssertEqual(try f.jobState(id), "done")
    }
    func testCancelAfterOneStoredLineKeepsItAndCollectsTheRest() async throws {
        let f = try fixture(), fake = FakeOpenRouterBatch()
        _ = try f.batchConversation(); _ = try f.batchConversation("second", at: 10_000_000)
        let w = worker(f, fake)
        _ = try await w.pass(); fake.finish()
        await w.setHook { if case .stored = $0 { throw SimulatedKill() } }
        await w.requestPoll()
        do { _ = try await w.pass(); XCTFail("expected kill") } catch is SimulatedKill {}
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job WHERE state='received'"), 1)
        let relaunched = worker(f, fake)
        try await relaunched.cancel(try XCTUnwrap(f.q.scalar("SELECT id FROM batch_submission") as Int64?))
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job WHERE state='received'"), 1)
        _ = try await relaunched.pass()
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job WHERE state='received'"), 2)
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job_attempt WHERE cost_microusd=12300"), 2)
    }
    func testMissingFailedResultIsSettledAndReportedCostWinsOverFallback() async throws {
        let f = try fixture(), fake = FakeOpenRouterBatch()
        let a = try f.batchConversation(), b = try f.batchConversation("second", at: 10_000_000)
        let w = worker(f, fake); _ = try await w.pass()
        fake.finish(fail: [1], omitFailed: true)
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(try f.jobState(a), "received"); XCTAssertEqual(try f.jobState(b), "queued")
        XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job_attempt WHERE ended_at IS NOT NULL"), 2)
    }
    func testFallbackBatchPriceAndResponsesUsage() throws {
        let line = FakeOpenRouterBatch.line("recap-test:job", cost: nil)
        guard case .body(.success(let result), .responses) = OpenRouterBatchWire.parse(line, model: "x-ai/grok-4.7", kind: .extract) else { return XCTFail("parse") }
        XCTAssertEqual(result.usage.inputTokens, 100)
        XCTAssertEqual(result.usage.outputTokens, 50)
        XCTAssertEqual(result.usage.cachedTokens, 20)
        XCTAssertEqual(result.cost.microUSD, 376) // 80*1.6 + 20*.4 + 50*4.8
        XCTAssertEqual(result.cost.source, .priceTable)
    }
    func testLostCreateRecoveredFromPaginatedListByCustomIDPrefix() async throws {
        let f = try fixture(), fake = FakeOpenRouterBatch()
        let id = try f.batchConversation(), w = worker(f, fake)
        fake.loseCreate = true
        _ = try await w.pass()
        XCTAssertEqual(try f.submission(), ["creating"])
        fake.finish(); fake.paginateList = true
        let relaunched = worker(f, fake)
        _ = try await relaunched.pass()
        XCTAssertEqual(try f.submission(), ["open"])
        XCTAssertEqual(fake.calls.filter { $0.httpMethod == "POST" }.count, 1)
        XCTAssertTrue(fake.calls.contains { $0.url?.query?.contains("after=") == true })
        await relaunched.requestPoll(); _ = try await relaunched.pass()
        XCTAssertEqual(try f.jobState(id), "received")
    }
    /// Audit 2 #17: a lost create used to be re-sent after two list misses 5 minutes apart while
    /// its batch was still running (OpenRouter lists a running batch without a name), so the same
    /// work was paid for twice.
    func testLostCreateIsNotSentAgainWhileItsBatchMayStillBeRunning() async throws {
        let f = try fixture(), fake = FakeOpenRouterBatch()
        _ = try f.batchConversation()
        fake.loseCreate = true
        let w = worker(f, fake); _ = try await w.pass()
        func creates() -> Int { fake.calls.filter { $0.httpMethod == "POST" }.count }
        for _ in 0..<3 {
            f.q.now += BatchWorker.missWindow
            await w.requestPoll(); _ = try await w.pass()
        }
        XCTAssertEqual(creates(), 1, "inside the processing window a miss proves nothing")
        f.q.now += BatchExpiry.defaultLife
        for _ in 0..<3 {
            f.q.now += BatchWorker.missWindow
            await w.requestPoll(); _ = try await w.pass()
        }
        XCTAssertEqual(creates(), 1, "a running batch without a name yet may be this one")
        XCTAssertEqual(try f.submission(), ["creating"])
        // The create never landed after all: two misses 5 minutes apart allow one more create.
        fake.listed = false
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(creates(), 1)
        f.q.now += BatchWorker.missWindow
        await w.requestPoll(); _ = try await w.pass()
        XCTAssertEqual(creates(), 2)
    }
    @MainActor func testOpenXAIBatchFinishesOnItsOwnWireAfterDefaultSwitch() async throws {
        for templateUpgrade in [false, true] {
            let f = try BatchFixture()
            let id = try f.batchConversation()
            _ = try await f.worker().pass()
            if templateUpgrade {
                // The paid batch predates the template contract, while Settings already uses
                // the equivalent OpenRouter model. Its stored wire must still finish once.
                try f.q.write { try $0.execute(sql: "UPDATE job SET prompt_version=8,schema_version=3 WHERE kind='extract'") }
            }
            f.fake.complete()
            let http = FakeProcessingHTTP { _, _ in XCTFail("already-paid work must not be resent"); return (Data(), 500, [:]) }
            let runtime = ProcessingRuntime(database: f.q.database, defaults: f.defaults, http: http, batchHTTP: f.fake,
                                            keys: f.keys, uploads: f.q.uploads, now: { f.q.now }, jobSettings: { .openRouterFixture })
            try await runtime.transport.run()
            XCTAssertEqual(try f.jobState(id), "done")
            XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM run WHERE target=? AND applied=1 AND provider='xai' AND via_batch=1", [String(id)]), 1)
            XCTAssertEqual(http.uploads.count, 0)
            XCTAssertEqual(try f.q.count("SELECT COUNT(*) FROM job_attempt"), 1)
        }
    }

    @MainActor func testSettingsNativeRenderProof() async throws {
        let suite = "or1-render-\(UUID().uuidString)", defaults = AccountSettings(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: FakeProviderKeys(), catalog: FakeModelCatalog())
        let host = UIHostingController(rootView: ProviderSettingsView(settings: settings).environment(\.colorScheme, .light))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(nanoseconds: 500_000_000)
        host.view.layoutIfNeeded()
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        func capture(_ name: String) throws {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let data = try XCTUnwrap(image.pngData())
            try data.write(to: folder.appendingPathComponent(name + ".png"))
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        try capture("or1-settings-top")
        func scrolls(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let scroll = try XCTUnwrap(scrolls(host.view).first { $0.contentSize.height > $0.bounds.height })
        scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        host.view.layoutIfNeeded()
        try capture("or1-settings-models")
        XCTAssertEqual(settings.provider, .anthropic, "R175: Claude is the only provider")
        XCTAssertEqual(settings.model, ClaudeAPI.models[0])
    }

    @MainActor func testSavedXAIPreferenceNoLongerChangesTheProviderOrItsKey() throws {
        let suite = "or1-settings-\(UUID().uuidString)", defaults = AccountSettings(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("xai", forKey: "processing.provider")
        defaults.set("legacy-model", forKey: "processing.model.xai")
        let keys = FakeProviderKeys(); try keys.save(TestProviderSecrets.value, for: .xai)
        let settings = ProviderSettings(defaults: defaults, keys: keys)
        XCTAssertEqual(settings.provider, .anthropic); XCTAssertEqual(settings.model, ClaudeAPI.models[0])
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: defaults).provider, "anthropic")
        XCTAssertTrue(try keys.read(for: .xai) == TestProviderSecrets.value)
        XCTAssertEqual(defaults.string(forKey: "processing.model.xai"), "legacy-model")
    }
}

final class FakeOpenRouterBatch: BatchHTTP, @unchecked Sendable {
    var calls: [URLRequest] = []
    var status = "validating"
    var requests: [ProviderJSON] = []
    var results: [ProviderJSON]? = nil
    var failed = 0
    var loseCreate = false
    var paginateList = false
    /// False: the list shows no batch at all (a create that never reached OpenRouter).
    var listed = true
    static func line(_ id: String, cost: Decimal? = Decimal(string: "0.0123")) -> ProviderJSON {
        var body = try! JSONDecoder().decode(ProviderJSON.self, from: xai(FakeXAIBatch.validText))
        if case .object(var object) = body {
            var usage: [String: ProviderJSON] = ["input_tokens": .number(100), "output_tokens": .number(50), "input_tokens_details": .object(["cached_tokens": .number(20)])]
            if let cost { usage["cost"] = .number(cost) }
            object["usage"] = .object(usage); body = .object(object)
        }
        return .object(["custom_id": .string(id), "response": .object(["status_code": .number(200), "body": body])])
    }
    func finish(fail: Set<Int> = [], omitFailed: Bool = false) {
        status = "completed"; failed = fail.count
        results = requests.enumerated().compactMap { i, request in
            let id = request["custom_id"]!.string!
            if fail.contains(i) { return omitFailed ? nil : .object(["custom_id": .string(id), "error": .object(["message": .string("failed")])]) }
            return Self.line(id)
        }.reversed()
    }
    private var batch: ProviderJSON {
        .object(["id": .string("batch_or1"), "status": .string(status), "created_at": .number(Decimal(t0 / 1000)),
                 "expires_at": .number(Decimal((t0 + 86_400_000) / 1000)),
                 "request_counts": .object(["total": .number(Decimal(requests.count)), "completed": .number(Decimal((results?.count ?? 0) - failed)), "failed": .number(Decimal(failed))]),
                 "results": results.map(ProviderJSON.array) ?? .null])
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        calls.append(request)
        var code = 200
        let json: ProviderJSON
        switch (request.httpMethod!, request.url!.path) {
        case ("POST", "/api/v1/batches"):
            requests = try JSONDecoder().decode(ProviderJSON.self, from: request.httpBody!)["requests"]!.array!
            code = loseCreate ? 500 : 202; loseCreate = false; json = batch
        case ("GET", "/api/v1/batches"):
            let first = paginateList && request.url?.query?.contains("after=") != true
            json = .object(["data": first || !listed ? .array([]) : .array([batch]), "has_more": .bool(first), "last_id": first ? .string("other_batch") : .null])
        case ("GET", "/api/v1/batches/batch_or1"): json = batch
        case ("DELETE", "/api/v1/batches/batch_or1"):
            code = OpenRouterBatchWire.terminal.contains(status) ? 200 : 409; json = .object([:])
        default: throw URLError(.unsupportedURL)
        }
        return (try JSONEncoder().encode(json), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    func upload(_ request: URLRequest, fromFile: URL) async throws -> (Data, HTTPURLResponse) { throw URLError(.unsupportedURL) }
}

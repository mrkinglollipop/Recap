import XCTest
@testable import Recap

/// Owner-facing SO-B regressions. All keys and HTTP replies are hermetic fixtures.
final class SOBAuditTests: XCTestCase {
    private func input() -> AskWireRequest {
        .init(model: ClaudeAPI.models[0], instructions: "Use local tools", input: "Find fixture", provider: .anthropic, effort: .high)
    }
    @MainActor func testRestoredListUsesLaterSavedKeyForRecapsAndAfterRelaunch() async throws {
        let f = try QueueFixture(), defaults = try AccountSettings(database: f.database)
        let keys = ClaudeFixtureKeys(); keys.values["1"] = nil
        defaults.set(["1", "2"], forKey: ClaudeAccounts.listKey)
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        XCTAssertEqual(accounts.inUse, "2", "restored account metadata must not hide a usable local key")
        XCTAssertEqual(ClaudeSettings(defaults: defaults, keys: keys, database: { f.database }).inUse, "2")
        f.settings = ConversationBuilder.JobSettings.current(defaults: defaults)
        let id = try f.conversation([("Cedar plans", t0, t0 + 5000)])
        let http = FakeProcessingHTTP { _, _ in XCTFail("Claude uses the Messages transport"); return (Data(), 500, [:]) }
        http.probe = { _ in (ClaudeProviderTests.response(content: [["type": "text", "text": extraction(items: [XItem(text: "Cedar fact")])]]), 200) }
        let transport = ProcessingTransport(queue: f.queue, http: http, keys: keys, pauses: f.pauses, isOnDeviceOnly: { false }, defaults: defaults)
        try await transport.launch()
        XCTAssertEqual(try f.jobs(id).first?.state, "done")
        XCTAssertEqual(try f.items(id).map(\.text), ["Cedar fact"])
        XCTAssertEqual(http.probes.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-two"])
        XCTAssertEqual(ClaudeAccounts(defaults: defaults, keys: keys).inUse, "2")
    }

    func testRestoredListUsesLaterSavedKeyForQuestions() async throws {
        let f = try AskToolFixture(), defaults = try AccountSettings(database: f.database)
        let keys = ClaudeFixtureKeys(); keys.values["1"] = nil
        defaults.set(["1", "2"], forKey: ClaudeAccounts.listKey)
        let http = ClaudeStatusHTTP([(ClaudeProviderTests.response(content: [["type": "text", "text": "Done"]]), 200)])
        let loop = AskToolLoop(database: f.database, asks: f.asks, tools: f.tools, http: http, keys: keys, defaults: defaults)
        let outcome = await loop.run(exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, request: input())
        guard case .answered = outcome.state else { return XCTFail("the missing restored key must not block the saved key") }
        let requests = await http.all()
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-two"])
    }

    @MainActor func testEnablingBackupResumesAlreadyPausedRecaps() async throws {
        try await resumesPausedRecaps(saveKey: false)
    }
    @MainActor func testSavingBackupKeyResumesAlreadyPausedRecaps() async throws {
        try await resumesPausedRecaps(saveKey: true)
    }
    @MainActor private func resumesPausedRecaps(saveKey: Bool) async throws {
        let f = try QueueFixture(), defaults = try AccountSettings(database: f.database)
        f.settings = ConversationBuilder.JobSettings.current(defaults: defaults)
        let id = try f.conversation([("Cedar plans", t0, t0 + 5000)])
        let keys = ClaudeFixtureKeys()
        if saveKey { keys.providers[.openrouter] = nil }
        defaults.set(saveKey, forKey: ClaudeAccounts.fallbackKey)
        let held = Box<[@Sendable () async -> Void]>([])
        let http = FakeProcessingHTTP { _, _ in XCTFail("Claude uses the Messages transport"); return (Data(), 500, [:]) }
        http.probe = { wire in
            if wire.url?.host == "openrouter.ai" { return (router(extraction(items: [XItem(text: "Backup fact")])), 200) }
            return (Data(#"{"error":{"type":"billing_error"}}"#.utf8), 402)
        }
        let runtime = ProcessingRuntime(database: f.database, defaults: defaults, http: http, keys: keys, uploads: f.uploads,
            schedule: { held.value.append($0) }, now: { f.now }, extractors: [], paths: P7FakePaths())
        try await runtime.transport.launch()
        XCTAssertNotNil(runtime.pauses.pause(provider: .anthropic, model: f.settings.model))
        XCTAssertEqual(try f.desired(id).first?.state, "queued")
        let settings = ClaudeSettings(defaults: defaults, keys: keys, database: { f.database })
        if saveKey { settings.openRouterDraft = "fixture-router"; settings.saveOpenRouterKey() }
        else { settings.fallback = true }
        for _ in 0..<200 where held.value.count < (saveKey ? 2 : 1) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(held.value.isEmpty, "a backup change must wake processing")
        for work in held.value { await work() }
        XCTAssertNil(runtime.pauses.pause(provider: .anthropic, model: f.settings.model))
        XCTAssertEqual(try f.jobs(id).last?.state, "done")
        XCTAssertTrue(try f.desired(id).isEmpty, "no unfinished recap remains")
        XCTAssertEqual(try f.items(id).map(\.text), ["Backup fact"])
        XCTAssertEqual(http.probes.last?.url?.host, "openrouter.ai")
    }

    @MainActor func testOldCheckCannotRejectAReplacementKey() async throws {
        let database = try RecapDatabase(path: ":memory:"), defaults = try AccountSettings(database: database)
        let keys = ClaudeFixtureKeys(), started = expectation(description: "old key check started"), release = P7Gate()
        let http = SOBAuditCheckHTTP(started: started, release: release)
        let settings = ClaudeSettings(defaults: defaults, keys: keys, http: http, database: { database })
        let check = Task { await settings.check("1") }
        await fulfillment(of: [started], timeout: 5)
        let result = await settings.replaceKey("1", key: "fixture-replacement")
        XCTAssertNil(result)
        release.open()
        await check.value
        XCTAssertEqual(try keys.readClaude(account: "1"), "fixture-replacement")
        XCTAssertEqual(settings.accounts.first?.status, .working, "the old key's late 401 says nothing about the replacement")
        XCTAssertEqual(settings.inUse, "1")
    }

    @MainActor func testCancelledAddAndReplaceDoNotSaveAfterALateSuccessfulCheck() async throws {
        for replacing in [false, true] {
            let database = try RecapDatabase(path: ":memory:"), defaults = try AccountSettings(database: database)
            let keys = ClaudeFixtureKeys(), started = expectation(description: "key check started"), release = P7Gate()
            if !replacing { keys.values = [:] }
            let http = SOBAuditCheckHTTP(started: started, release: release, firstStatus: 200)
            let settings = ClaudeSettings(defaults: defaults, keys: keys, http: http, database: { database })
            let original = keys.values, ids = settings.accounts.map(\.id)
            let operation = Task {
                if replacing { return await settings.replaceKey("1", key: "fixture-cancelled") }
                return await settings.addAccount(name: "Cancelled", key: "fixture-cancelled")
            }
            await fulfillment(of: [started], timeout: 5)
            operation.cancel(); release.open()
            let result = await operation.value
            XCTAssertNotNil(result, "cancellation must not be reported as a saved account")
            XCTAssertEqual(keys.values, original, "a late successful HTTP reply must not write a cancelled key")
            XCTAssertEqual(settings.accounts.map(\.id), ids)
        }
    }

    func testQuestionBackupKeepsChosenLowEffortAndClaudeModel() async throws {
        let f = try AskToolFixture(), defaults = try AccountSettings(database: f.database), keys = ClaudeFixtureKeys()
        keys.values["2"] = nil
        defaults.set(true, forKey: ClaudeAccounts.fallbackKey)
        let http = ClaudeStatusHTTP([(Data(#"{"error":{"type":"billing_error"}}"#.utf8), 402), (AskToolFixture.response(text: "Done"), 200)])
        let loop = AskToolLoop(database: f.database, asks: f.asks, tools: f.tools, http: http, keys: keys, defaults: defaults)
        var request = input(); request.effort = .low
        let outcome = await loop.run(exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, request: request)
        guard case .answered = outcome.state else { return XCTFail("expected the opted-in backup to answer") }
        let requests = await http.all()
        let body = try JSONDecoder().decode(ProviderJSON.self, from: XCTUnwrap(requests.last?.httpBody))
        XCTAssertEqual(body["model"]?.string, ClaudeAPI.openRouterModel(request.model))
        XCTAssertEqual(body["reasoning"]?["effort"]?.string, "low", "backup must honor the Questions effort choice")
    }
}

private actor SOBAuditCheckHTTP: AskHTTP {
    let started: XCTestExpectation
    let release: P7Gate
    var calls = 0
    let firstStatus: Int
    init(started: XCTestExpectation, release: P7Gate, firstStatus: Int = 401) {
        self.started = started; self.release = release; self.firstStatus = firstStatus
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        calls += 1
        if calls == 1 {
            started.fulfill(); await release.wait()
            return (firstStatus == 200 ? ClaudeProviderTests.response(model: ClaudeAPI.models[2]) : Data(#"{"error":{"type":"authentication_error"}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: firstStatus, httpVersion: nil, headerFields: nil)!)
        }
        return (ClaudeProviderTests.response(model: ClaudeAPI.models[2]), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

import XCTest
@testable import Recap

struct FakeModelCatalog: ProviderModelLoading {
    static var fixture: ProviderModel {
        ProviderModel(id: "fixture/model", name: "Fixture model", supportedParameters: ["tools", "response_format", "reasoning"],
                      price: ProviderPriceSnapshot(prompt: "0.000002", completion: "0.000006", cached: "0.0000005", fetchedAt: Date(timeIntervalSince1970: 0)))
    }
    @MainActor func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel] { [Self.fixture] }
}

final class ProviderModelTests: XCTestCase {
    private func catalogReasoning(_ metadata: String, id: String = "fixture/model") async throws -> ProviderModel {
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        let data = Data("{\"data\":[{\"id\":\"\(id)\",\"supported_parameters\":[\"tools\",\"response_format\",\"reasoning\"]\(metadata)}]}".utf8)
        ProviderStub.install(token: token, data: data, status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let models = try await ProviderModelCatalog(configuration: configuration).models(key: TestProviderSecrets.value, shouldContinue: { true })
        return try XCTUnwrap(models.first)
    }
    func testP4Fix6CatalogNullReasoningIsNotMetadata() async throws {
        let model = try await catalogReasoning(#","reasoning":null"#)
        XCTAssertNil(model.reasoning)
    }
    func testP4Fix6CatalogMalformedEffortsUsesConservativeFallback() async throws {
        let unknown = try await catalogReasoning(#","reasoning":{"supported_efforts":"high","mandatory":false}"#)
        XCTAssertNil(unknown.reasoning)
        let builtin = try await catalogReasoning(#","reasoning":{"supported_efforts":"high","mandatory":false}"#, id: ProcessingProvider.openrouter.defaultModel)
        XCTAssertEqual(builtin.reasoning, ProviderModel.builtInSnapshot(for: builtin.id)?.reasoning)
    }
    func testP4Fix6CatalogCannotRelaxBuiltInMandatoryReasoning() async throws {
        let model = try await catalogReasoning(#","reasoning":{"supported_efforts":["none","low"],"mandatory":false}"#, id: ProcessingProvider.openrouter.defaultModel)
        XCTAssertEqual(model.reasoning, ProviderReasoning(supportedEfforts: [.none, .low], mandatory: true))
        XCTAssertEqual(model.reasoning?.effort(for: .none), .low)
    }
    func testP4Fix6RedirectStubEmitsOneTerminalSequencePerMode() throws {
        for (mode, expected) in [(RedirectingProviderStub.Mode.follow, ["redirect:302", "finish"]), (.refuse, ["redirect:302", "response:302", "data", "finish"])] {
            let token = UUID().uuidString
            RedirectingProviderStub.install(token: token, mode: mode)
            defer { RedirectingProviderStub.remove(token: token) }
            var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!)
            request.setValue(token, forHTTPHeaderField: "X-Recap-Test")
            let trace = RedirectEventTrace()
            RedirectingProviderStub(request: request, cachedResponse: nil, client: trace).startLoading()
            XCTAssertEqual(trace.events, expected, "\(mode)")
        }
    }
    func testP4Fix5CatalogStoresReasoningMetadataAndSnapshotRoundTrips() async throws {
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(#"{"data":[{"id":"fixture/model","supported_parameters":["tools","response_format","reasoning"],"reasoning":{"supported_efforts":["low","medium","high","xhigh"],"mandatory":true}},{"id":"fixture/all","supported_parameters":["tools","response_format","reasoning"],"reasoning":{"supported_efforts":null,"mandatory":false}}]}"#.utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let models = try await ProviderModelCatalog(configuration: configuration).models(key: TestProviderSecrets.value, shouldContinue: { true })
        let model = try XCTUnwrap(models.first { $0.id == "fixture/model" })
        XCTAssertEqual(model.reasoning, ProviderReasoning(supportedEfforts: [.low, .medium, .high, .xhigh], mandatory: true))
        let restored = try JSONDecoder().decode(ProviderModel.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(restored.reasoning, ProviderReasoning(supportedEfforts: [.low, .medium, .high, .xhigh], mandatory: true))
        let all = try XCTUnwrap(models.first { $0.id == "fixture/all" })
        XCTAssertEqual(all.reasoning, ProviderReasoning(supportedEfforts: nil, mandatory: false))
    }
    /// FABLE1 crash: every Claude model has a built-in snapshot with its own prices, and an id added
    /// without prices never indexes past the price table.
    func testEveryClaudeModelHasABuiltInSnapshotWithPrices() throws {
        for (index, id) in ClaudeAPI.models.enumerated() {
            let model = try XCTUnwrap(ProviderModel.builtInSnapshot(for: id), id)
            XCTAssertEqual(model.name, ClaudeAPI.titles[index])
            XCTAssertNotNil(model.price.prompt, id); XCTAssertNotNil(model.price.completion, id); XCTAssertNotNil(model.price.cached, id)
        }
        XCTAssertEqual(Set(ProviderModel.claudePrices.keys), Set(ClaudeAPI.models))
        let fable = try XCTUnwrap(ProviderModel.builtInSnapshot(for: "claude-fable-5-2"))
        XCTAssertEqual(fable.price.prompt, "0.000008"); XCTAssertEqual(fable.price.completion, "0.000040")
    }
    func testP4Fix5BuiltInGrokReasoningIsMandatoryWithDocumentedEfforts() throws {
        let model = try XCTUnwrap(ProviderModel.builtInSnapshot(for: ProcessingProvider.openrouter.defaultModel))
        XCTAssertEqual(model.reasoning, ProviderReasoning(supportedEfforts: [.low, .medium, .high, .xhigh], mandatory: true))
        // Old persisted snapshots must still load, before a fresh catalog can supply metadata.
        let old = #"{"id":"fixture/old","name":"Old","supportedParameters":["reasoning"],"price":{"fetchedAt":0}}"#
        XCTAssertNil(try JSONDecoder().decode(ProviderModel.self, from: Data(old.utf8)).reasoning)
    }
    func testCatalogFiltersModelsPaginatesAndKeepsPriceSnapshot() async throws {
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        let first = Data("""
        {"data":[
          {"id":"fixture/no-format","supported_parameters":["tools"]},
          {"id":"fixture/no-tools","supported_parameters":["response_format"]},
          {"id":"fixture/grok","name":"Grok fixture","supported_parameters":["tools","response_format","reasoning"],"pricing":{"prompt":"0.000002","completion":"0.000006","input_cache_read":"0.0000005"}}
        ],"total_count":4,"links":{"next":"https://untrusted.invalid/never-follow"}}
        """.utf8)
        let second = Data("""
        {"data":[{"id":"fixture/second","name":"Second fixture","supported_parameters":["tools","response_format"],"pricing":{"prompt":"-1","completion":"invalid"}}],"total_count":4,"links":{"next":null}}
        """.utf8)
        ProviderStub.installPages(token: token, pages: [0:first, 3:second])
        defer { ProviderStub.remove(token: token) }
        let models = try await ProviderModelCatalog(configuration: configuration).models(key: TestProviderSecrets.value, shouldContinue: { true })
        XCTAssertEqual(models.map(\.id), ["fixture/grok", "fixture/second"])
        XCTAssertEqual(models[0].price.prompt, "0.000002")
        XCTAssertEqual(models[0].price.cached, "0.0000005")
        XCTAssertNil(models[1].price.prompt); XCTAssertNil(models[1].price.completion)
        let request = try XCTUnwrap(ProviderStub.captured(token: token))
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(TestProviderSecrets.value)")
        XCTAssertFalse(request.url!.absoluteString.contains(TestProviderSecrets.value))
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.url?.host, "openrouter.ai")
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first(where: { $0.name == "supported_parameters" })?.value, "tools")
        XCTAssertEqual(items?.first(where: { $0.name == "offset" })?.value, "3")
    }
    func testCatalogRejectsHTTP200Error() async throws {
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test":token]
        ProviderStub.install(token: token, data: Data("{\"error\":{\"code\":401}}".utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        do { _ = try await ProviderModelCatalog(configuration: configuration).models(key: TestProviderSecrets.value, shouldContinue: { true }); XCTFail("Expected catalog error") }
        catch let error as ProviderError { XCTAssertEqual(error, .authentication) }
    }
    @MainActor func testSettingsModelSelectionIsExplicitAndOnDeviceOnlyBlocksFetch() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = CountingModelCatalog()
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        XCTAssertEqual(settings.provider, .anthropic, "R175: Claude is the only provider")
        settings.provider = .openrouter; XCTAssertEqual(settings.model, "x-ai/grok-4.7"); XCTAssertFalse(settings.onDeviceOnly)
        settings.onDeviceOnly = true
        await settings.loadModels(); XCTAssertEqual(loader.calls, 0)
        settings.onDeviceOnly = false; await settings.loadModels(); XCTAssertEqual(loader.calls, 1)
        XCTAssertEqual(settings.model, "x-ai/grok-4.7")
        settings.selectModel("unlisted"); XCTAssertEqual(settings.model, "x-ai/grok-4.7")
        settings.selectModel("fixture/model"); XCTAssertEqual(settings.model, "fixture/model")
        XCTAssertEqual(settings.selectedModelSnapshot, FakeModelCatalog.fixture)
        settings.provider = .xai; XCTAssertEqual(settings.model, "grok-4.7")
        settings.provider = .openrouter; XCTAssertEqual(settings.model, "fixture/model")
    }
    @MainActor func testModelFetchWithoutSavedKeyStopsBeforeLoading() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = CountingModelCatalog()
        let settings = ProviderSettings(defaults: defaults, keys: FakeProviderKeys(), catalog: loader)
        settings.provider = .openrouter
        await settings.loadModels()
        XCTAssertEqual(loader.calls, 0)
        XCTAssertEqual(settings.modelStatus, ProviderError.authentication.errorDescription)
        XCTAssertFalse(settings.loadingModels)
    }
    @MainActor func testLoadingCatalogSavesDefaultModelPriceWithoutChangingSelection() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = SuspendedModelCatalog()
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        let task = Task { await settings.loadModels() }
        while loader.continuation == nil { await Task.yield() }
        let current = ProviderModel(id: ProcessingProvider.openrouter.defaultModel, name: "Default fixture", supportedParameters: ["tools", "response_format", "reasoning"], price: FakeModelCatalog.fixture.price)
        loader.continuation?.resume(returning: [current]); await task.value
        XCTAssertEqual(settings.model, current.id)
        XCTAssertEqual(settings.selectedModelSnapshot, current)
        XCTAssertEqual(ProviderModel.storedSnapshot(model: current.id, defaults: defaults), current)
    }
    @MainActor func testLateCatalogErrorCannotShowOnAnotherProvider() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = SuspendedModelCatalog()
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        let task = Task { await settings.loadModels() }
        while loader.continuation == nil { await Task.yield() }
        settings.provider = .xai
        loader.continuation?.resume(throwing: ProviderError.transport); await task.value
        XCTAssertNil(settings.modelStatus); XCTAssertFalse(settings.loadingModels)
    }
    @MainActor func testLateCatalogReplyCannotPublishAfterProviderOrSwitchChange() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = SuspendedModelCatalog()
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        let task = Task { await settings.loadModels() }
        while loader.continuation == nil { await Task.yield() }
        await settings.loadModels(); XCTAssertEqual(loader.calls, 1)
        settings.onDeviceOnly = true; settings.onDeviceOnly = false; loader.continuation?.resume(returning: [FakeModelCatalog.fixture])
        await task.value; XCTAssertTrue(settings.models.isEmpty); XCTAssertFalse(settings.loadingModels)
    }
    @MainActor func testOnDeviceSwitchAfterPageOnePreventsPageTwoAndCancelsOwnedTask() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.installPages(token: token, pages: [
            0: Data(#"{"data":[{"id":"fixture/first","supported_parameters":["tools","response_format"]}],"total_count":2}"#.utf8),
            1: Data(#"{"data":[],"total_count":2}"#.utf8)])
        defer { ProviderStub.remove(token: token) }
        let loader = PageBoundaryCatalog(catalog: ProviderModelCatalog(configuration: configuration))
        let keys = FakeProviderKeys(); try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        // Runs on the real catalog's second pre-dispatch gate, after page one was parsed.
        loader.afterPageOne = { settings.onDeviceOnly = true }
        await settings.loadModels()
        XCTAssertEqual(loader.checks, 2)
        XCTAssertTrue(loader.observedCancellation)
        XCTAssertEqual(ProviderStub.requests(token: token).count, 1)
        XCTAssertTrue(settings.models.isEmpty); XCTAssertFalse(settings.loadingModels)
        XCTAssertNil(settings.modelStatus)
    }
    @MainActor func testOnDeviceSwitchAfterPageTwoGateAllowsPreventsDispatchAndCancelsOwnedTask() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.installPages(token: token, pages: [
            0: Data(#"{"data":[{"id":"fixture/first","supported_parameters":["tools","response_format"]}],"total_count":2}"#.utf8),
            1: Data(#"{"data":[],"total_count":2}"#.utf8)])
        defer { ProviderStub.remove(token: token) }
        let loader = PageBoundaryCatalog(catalog: ProviderModelCatalog(configuration: configuration))
        let keys = FakeProviderKeys(); try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        loader.afterPageTwoGate = { allowed in
            XCTAssertTrue(allowed, "Page two must pass its permission gate before the switch changes")
            settings.onDeviceOnly = true
        }
        await settings.loadModels()
        XCTAssertEqual(loader.checks, 2)
        XCTAssertTrue(settings.onDeviceOnly)
        XCTAssertTrue(loader.observedCancellation)
        XCTAssertEqual(ProviderStub.requests(token: token).count, 1)
        XCTAssertTrue(settings.models.isEmpty); XCTAssertFalse(settings.loadingModels)
        XCTAssertNil(settings.modelStatus)
    }
    @MainActor func testKeyReplacementDiscardsLate401AndClearsExistingList() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = SuspendedModelCatalog(), keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        let seed = Task { await settings.loadModels() }
        while loader.calls < 1 { await Task.yield() }
        loader.continuation?.resume(returning: [FakeModelCatalog.fixture]); await seed.value
        XCTAssertFalse(settings.models.isEmpty)
        let pending = Task { await settings.loadModels() }
        while loader.calls < 2 { await Task.yield() }
        settings.keyDraft = "replacement-fixture"; settings.saveKey()
        XCTAssertTrue(settings.models.isEmpty); XCTAssertFalse(settings.loadingModels)
        XCTAssertTrue(try keys.read(for: .openrouter) == "replacement-fixture")
        loader.continuation?.resume(throwing: ProviderError.authentication); await pending.value
        XCTAssertTrue(loader.observedCancellation)
        XCTAssertNil(settings.modelStatus); XCTAssertTrue(settings.keySaved)
    }
    @MainActor func testKeyRemovalDiscardsLateSuccessWithoutSavingSnapshot() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = SuspendedModelCatalog(), keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        let seed = Task { await settings.loadModels() }
        while loader.calls < 1 { await Task.yield() }
        loader.continuation?.resume(returning: [FakeModelCatalog.fixture]); await seed.value
        let pending = Task { await settings.loadModels() }
        while loader.calls < 2 { await Task.yield() }
        settings.removeKey()
        XCTAssertTrue(settings.models.isEmpty); XCTAssertFalse(settings.loadingModels)
        let current = ProviderModel(id: ProcessingProvider.openrouter.defaultModel, name: "Late default", supportedParameters: ["tools", "response_format"], price: FakeModelCatalog.fixture.price)
        loader.continuation?.resume(returning: [current]); await pending.value
        XCTAssertTrue(loader.observedCancellation)
        XCTAssertTrue(settings.models.isEmpty); XCTAssertNil(settings.modelStatus); XCTAssertFalse(settings.keySaved)
        XCTAssertNil(defaults.data(forKey: "processing.modelSnapshot.openrouter"))
    }
    @MainActor func testProviderChangeClearsLoadedList() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(); try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: FakeModelCatalog())
        settings.provider = .openrouter; await settings.loadModels()
        XCTAssertFalse(settings.models.isEmpty)
        settings.provider = .xai; XCTAssertTrue(settings.models.isEmpty)
        settings.provider = .openrouter; XCTAssertTrue(settings.models.isEmpty)
    }
    @MainActor func testDefaultCapabilitySnapshotNeedsNoCatalogOrKey() throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(), loader = CountingModelCatalog()
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        XCTAssertEqual(settings.selectedModelSnapshot?.supportedParameters, ["tools", "response_format", "reasoning"])
        XCTAssertNil(settings.selectedModelSnapshot?.price.prompt)
        XCTAssertEqual(loader.calls, 0); XCTAssertEqual(keys.readCount, 0)
    }
    @MainActor func testCancelModelLoadPreservesLoadedCatalogAndStatus() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = SuspendedModelCatalog(), keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
        settings.provider = .openrouter
        let seed = Task { await settings.loadModels() }
        while loader.calls < 1 { await Task.yield() }
        loader.continuation?.resume(returning: [FakeModelCatalog.fixture]); await seed.value
        let failed = Task { await settings.loadModels() }
        while loader.calls < 2 { await Task.yield() }
        loader.continuation?.resume(throwing: ProviderError.transport); await failed.value
        XCTAssertEqual(settings.models, [FakeModelCatalog.fixture])
        XCTAssertEqual(settings.modelStatus, ProviderError.transport.errorDescription)
        settings.cancelModelLoad() // Both scene inactivity and dismissal use this path.
        XCTAssertEqual(settings.models, [FakeModelCatalog.fixture])
        XCTAssertEqual(settings.modelStatus, ProviderError.transport.errorDescription)
        XCTAssertFalse(settings.loadingModels)
        let pending = Task { await settings.loadModels() }
        while loader.calls < 3 { await Task.yield() }
        settings.cancelModelLoad()
        XCTAssertEqual(settings.models, [FakeModelCatalog.fixture])
        XCTAssertFalse(settings.loadingModels)
        loader.continuation?.resume(returning: []); await pending.value
        XCTAssertTrue(loader.observedCancellation)
        XCTAssertEqual(settings.models, [FakeModelCatalog.fixture])
    }
    @MainActor func testRejectedKeySavePreservesCatalogStatusAndPendingLoad() async throws {
        for storageFailure in [false, true] {
            let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let loader = SuspendedModelCatalog(), keys = FakeProviderKeys()
            try keys.save(TestProviderSecrets.value, for: .openrouter)
            let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: loader)
            settings.provider = .openrouter
            let seed = Task { await settings.loadModels() }
            while loader.calls < 1 { await Task.yield() }
            loader.continuation?.resume(returning: [FakeModelCatalog.fixture]); await seed.value
            let failed = Task { await settings.loadModels() }
            while loader.calls < 2 { await Task.yield() }
            loader.continuation?.resume(throwing: ProviderError.transport); await failed.value
            keys.saveError = storageFailure ? .missingEntitlement : nil
            let draft = storageFailure ? "valid-replacement" : "invalid key"
            let expectedError: KeyStoreError = storageFailure ? .missingEntitlement : .invalidKey
            settings.keyDraft = draft; settings.saveKey()
            XCTAssertEqual(settings.models, [FakeModelCatalog.fixture])
            XCTAssertEqual(settings.modelStatus, ProviderError.transport.errorDescription)
            XCTAssertTrue(try keys.read(for: .openrouter) == TestProviderSecrets.value)
            XCTAssertEqual(settings.status, expectedError.errorDescription)
            XCTAssertTrue(settings.keyDraft.isEmpty)
            let pending = Task { await settings.loadModels() }
            while loader.calls < 3 { await Task.yield() }
            settings.keyDraft = draft; settings.saveKey()
            XCTAssertTrue(settings.loadingModels)
            loader.continuation?.resume(returning: []); await pending.value
            XCTAssertFalse(loader.observedCancellation)
            XCTAssertTrue(settings.models.isEmpty)
            XCTAssertEqual(settings.modelStatus, "No compatible models are available. Try again later.")
        }
    }
    @MainActor func testOnDeviceSwitchClearsLoadedCatalogAndStatus() async throws {
        let suite = "recap.model.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(); try keys.save(TestProviderSecrets.value, for: .openrouter)
        let settings = ProviderSettings(defaults: defaults, keys: keys, catalog: FakeModelCatalog())
        settings.provider = .openrouter; await settings.loadModels()
        XCTAssertEqual(settings.models, [FakeModelCatalog.fixture])
        settings.onDeviceOnly = true
        XCTAssertTrue(settings.models.isEmpty); XCTAssertNil(settings.modelStatus)
    }
    @MainActor func testCatalogDecodesOffMainActorAndGatesOnMainActor() async throws {
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(#"{"data":[{"id":"fixture/model","supported_parameters":["tools","response_format"]}]}"#.utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let decoder = RecordingCatalogDecoder()
        var gateCalls = 0
        let models = try await ProviderModelCatalog(configuration: configuration, decoder: decoder).models(key: TestProviderSecrets.value, shouldContinue: {
            MainActor.assertIsolated()
            gateCalls += 1
            return true
        })
        XCTAssertEqual(models.map(\.id), ["fixture/model"])
        XCTAssertEqual(gateCalls, 1)
        XCTAssertEqual(decoder.mainThreadDecodes, [false], "Actual catalog decoding must leave the main actor")
    }
    func testCatalogMapsRefused302ResponseToRejection() async throws {
        let token = UUID().uuidString, configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]; configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(), status: 302, headers: ["Location": "https://redirect-fixture.invalid/models"])
        defer { ProviderStub.remove(token: token) }
        // Mapping coverage only; real redirect behavior is covered by the loading-system tests.
        do {
            _ = try await ProviderModelCatalog(configuration: configuration).models(key: TestProviderSecrets.value, shouldContinue: { true })
            XCTFail("Expected catalog rejection")
        } catch let error as ProviderError { XCTAssertEqual(error, .rejected(status: 302)) }
    }
    func testProductionSessionRefusesURLLoadingSystemRedirect() async throws {
        let token = UUID().uuidString
        RedirectingProviderStub.install(token: token, mode: .refuse)
        defer { RedirectingProviderStub.remove(token: token) }
        let configuration = redirectConfiguration(token: token)
        let session = ProviderHTTPSession.make(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let result = await redirectResult(session: session)
        XCTAssertNil(result.error)
        XCTAssertEqual((result.response as? HTTPURLResponse)?.statusCode, 302)
        XCTAssertEqual(result.data, RedirectingProviderStub.redirectBody)
        XCTAssertEqual(RedirectingProviderStub.hosts(token: token), ["openrouter.ai"])
        do {
            _ = try await ProviderModelCatalog(configuration: configuration).models(key: TestProviderSecrets.value, shouldContinue: { true })
            XCTFail("A refused redirect must never return a successful catalog")
        } catch let error as ProviderError { XCTAssertEqual(error, .rejected(status: 302)) }
        XCTAssertEqual(RedirectingProviderStub.hosts(token: token), ["openrouter.ai", "openrouter.ai"])
    }
    func testRedirectRefusalCompletesWithNoNewRequest() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let originalURL = try XCTUnwrap(URL(string: "https://openrouter.ai/api/v1/models"))
        let redirected = URLRequest(url: try XCTUnwrap(URL(string: "https://redirect-fixture.invalid/models")))
        let response = try XCTUnwrap(HTTPURLResponse(url: originalURL, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": redirected.url!.absoluteString]))
        let task = session.dataTask(with: originalURL)
        var completions = 0
        var nextRequest: URLRequest? = redirected
        ProviderRedirectRefusal().urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirected) { request in
            completions += 1
            nextRequest = request
        }
        XCTAssertEqual(completions, 1, "The delegate must complete the redirect decision exactly once")
        XCTAssertNil(nextRequest, "A bearer request must never continue to the redirect destination")
    }
    func testURLLoadingSystemRedirectControlFollowsWithoutRefusal() async throws {
        let token = UUID().uuidString
        RedirectingProviderStub.install(token: token, mode: .follow)
        defer { RedirectingProviderStub.remove(token: token) }
        let session = URLSession(configuration: redirectConfiguration(token: token))
        defer { session.invalidateAndCancel() }
        let result = await redirectResult(session: session)
        XCTAssertNil(result.error)
        XCTAssertEqual((result.response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(result.data, Data("redirect destination".utf8))
        XCTAssertEqual(RedirectingProviderStub.hosts(token: token), ["openrouter.ai", "redirect-fixture.invalid"])
    }
    private func redirectConfiguration(token: String) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        configuration.timeoutIntervalForRequest = 3; configuration.timeoutIntervalForResource = 3
        return configuration
    }
    private func redirectResult(session: URLSession) async -> RedirectResult {
        let completed = expectation(description: "URL loading redirect completes within its resource timeout")
        let result = RedirectResult()
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!, timeoutInterval: 3)
        request.setValue("Bearer \(TestProviderSecrets.value)", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: request) { data, response, error in
            result.complete(data: data, response: response, error: error)
            completed.fulfill()
        }
        task.resume()
        await fulfillment(of: [completed], timeout: 8)
        task.cancel()
        return result
    }

}

@MainActor private final class CountingModelCatalog: ProviderModelLoading {
    var calls = 0
    @MainActor func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel] { calls += 1; return [FakeModelCatalog.fixture] }
}
@MainActor private final class SuspendedModelCatalog: ProviderModelLoading {
    var calls = 0
    var continuation: CheckedContinuation<[ProviderModel], Error>?
    var observedCancellation = false
    @MainActor func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel] {
        calls += 1
        defer { observedCancellation = Task.isCancelled }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
}

@MainActor private final class PageBoundaryCatalog: ProviderModelLoading {
    let catalog: ProviderModelCatalog
    var checks = 0
    var afterPageOne: (() -> Void)?
    var afterPageTwoGate: ((Bool) -> Void)?
    var observedCancellation = false
    init(catalog: ProviderModelCatalog) { self.catalog = catalog }
    @MainActor func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel] {
        defer { observedCancellation = Task.isCancelled }
        return try await catalog.models(key: key, shouldContinue: {
            self.checks += 1
            if self.checks == 2 { self.afterPageOne?() }
            let allowed = shouldContinue()
            if self.checks == 2 { self.afterPageTwoGate?(allowed) }
            return allowed
        })
    }
}

private final class RecordingCatalogDecoder: JSONDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [Bool] = []
    var mainThreadDecodes: [Bool] { lock.lock(); defer { lock.unlock() }; return records }
    override func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        lock.lock(); records.append(Thread.isMainThread); lock.unlock()
        return try super.decode(type, from: data)
    }
}
private final class RedirectResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var storedResponse: URLResponse?
    private var storedError: Error?
    var data: Data? { lock.lock(); defer { lock.unlock() }; return storedData }
    var response: URLResponse? { lock.lock(); defer { lock.unlock() }; return storedResponse }
    var error: Error? { lock.lock(); defer { lock.unlock() }; return storedError }
    func complete(data: Data?, response: URLResponse?, error: Error?) {
        lock.lock(); defer { lock.unlock() }
        storedData = data; storedResponse = response; storedError = error
    }
}
/// Both modes emit URLSession's redirect event. Refuse mode then completes the original 302 load;
/// use it only with a refusing session so a followed load cannot race those completion events.
private final class RedirectingProviderStub: URLProtocol, @unchecked Sendable {
    enum Mode { case follow, refuse }
    static let redirectBody = Data("redirect refused".utf8)
    private static let lock = NSLock()
    private static var recordedHosts: [String: [String]] = [:]
    private static var modes: [String: Mode] = [:]
    static func install(token: String, mode: Mode) { lock.lock(); defer { lock.unlock() }; recordedHosts[token] = []; modes[token] = mode }
    static func remove(token: String) { lock.lock(); defer { lock.unlock() }; recordedHosts[token] = nil; modes[token] = nil }
    static func hosts(token: String) -> [String] { lock.lock(); defer { lock.unlock() }; return recordedHosts[token] ?? [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Recap-Test") ?? ""
        Self.lock.lock()
        let mode = Self.modes[token]
        let installed = mode != nil
        if installed { Self.recordedHosts[token]?.append(request.url?.host ?? "") }
        Self.lock.unlock()
        guard installed, let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        if url.host == "openrouter.ai" {
            let destination = URL(string: "https://redirect-fixture.invalid/models")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": destination.absoluteString])!
            var redirected = request; redirected.url = destination
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            if mode == .refuse {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Self.redirectBody)
            }
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("redirect destination".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { }
}

private final class RedirectEventTrace: NSObject, URLProtocolClient {
    var events: [String] = []
    func urlProtocol(_ protocol: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) { events.append("redirect:\((redirectResponse as? HTTPURLResponse)?.statusCode ?? 0)") }
    func urlProtocol(_ protocol: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) { events.append("cached") }
    func urlProtocol(_ protocol: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) { events.append("response:\((response as? HTTPURLResponse)?.statusCode ?? 0)") }
    func urlProtocol(_ protocol: URLProtocol, didLoad data: Data) { events.append("data") }
    func urlProtocolDidFinishLoading(_ protocol: URLProtocol) { events.append("finish") }
    func urlProtocol(_ protocol: URLProtocol, didFailWithError error: Error) { events.append("error") }
    func urlProtocol(_ protocol: URLProtocol, didReceive challenge: URLAuthenticationChallenge) { events.append("challenge") }
    func urlProtocol(_ protocol: URLProtocol, didCancel challenge: URLAuthenticationChallenge) { events.append("cancel") }
}

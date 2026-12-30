import XCTest
import GRDB
@testable import Recap

final class ClaudeFixtureKeys: ProviderKeyStoring {
    var values: [String: String] = ["1": "fixture-one", "2": "fixture-two"]
    var providers: [ProcessingProvider: String] = [.openrouter: "fixture-router"]
    func save(_ key: String, for provider: ProcessingProvider) throws { providers[provider] = try ProviderKeyValidation.normalized(key) }
    func read(for provider: ProcessingProvider) throws -> String? { providers[provider] }
    func contains(_ provider: ProcessingProvider) throws -> Bool { providers[provider] != nil }
    func delete(for provider: ProcessingProvider) throws { providers[provider] = nil }
    func saveClaude(_ key: String, account: String) throws { values[account] = try ProviderKeyValidation.normalized(key) }
    func readClaude(account: String) throws -> String? { values[account] }
    func containsClaude(account: String) throws -> Bool { values[account] != nil }
    func deleteClaude(account: String) throws { values[account] = nil }
}

/// A Keychain that is locked (before first unlock): every read throws.
struct LockedKeys: ProviderKeyStoring {
    func save(_ key: String, for provider: ProcessingProvider) throws { throw KeyStoreError.unavailable(-25308) }
    func read(for provider: ProcessingProvider) throws -> String? { throw KeyStoreError.unavailable(-25308) }
    func contains(_ provider: ProcessingProvider) throws -> Bool { throw KeyStoreError.unavailable(-25308) }
    func delete(for provider: ProcessingProvider) throws { throw KeyStoreError.unavailable(-25308) }
    func containsClaude(account: String) throws -> Bool { throw KeyStoreError.unavailable(-25308) }
}

final class ClaudeProviderTests: XCTestCase {
    let adapter = ClaudeProviderAdapter()
    func request(_ kind: ProcessingRequestKind = .extract) -> StructuredRequest {
        .init(model: ClaudeAPI.models[0], system: "Static instructions", input: "Variable fixture", schemaName: "fixture",
            schema: .object(["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)]), kind: kind)
    }
    static func response(_ stop: String = "end_turn", content: [[String: Any]] = [["type": "text", "text": "{}"]], model: String = ClaudeAPI.models[0]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["id": "msg_fixture", "type": "message", "role": "assistant", "model": model, "stop_reason": stop, "content": content,
            "usage": ["input_tokens": 100, "cache_read_input_tokens": 200, "cache_creation_input_tokens": 50, "output_tokens": 20]])
    }
    func parse(_ data: Data, status: Int = 200) throws -> StructuredResult {
        try adapter.parse(status: status, data: data, headers: ["X-Recap-Account": "2"], request: request(), batch: false, now: Date())
    }
    func testEveryCallKindUsesMessagesAndExplicitEffortWithoutLegacyParameters() throws {
        for kind in [ProcessingRequestKind.extract, .day, .week] {
            for model in ClaudeAPI.models {
                for effort in ClaudeAPI.efforts {
                    var input = request(kind); input.model = model; input.effort = effort
                    let wire = try adapter.request(for: input, key: "fixture")
                    let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: wire.httpBody!) as? [String: Any])
                    XCTAssertEqual(wire.url?.absoluteString, "https://api.anthropic.com/v1/messages")
                    XCTAssertEqual(wire.value(forHTTPHeaderField: "x-api-key"), "fixture")
                    XCTAssertEqual(wire.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
                    XCTAssertNil(wire.value(forHTTPHeaderField: "Authorization"))
                    let config = try XCTUnwrap(body["output_config"] as? [String: Any])
                    XCTAssertEqual(config["effort"] as? String, effort.rawValue)
                    XCTAssertEqual((config["format"] as? [String: Any])?["type"] as? String, "json_schema")
                    for key in ["thinking", "temperature", "top_p", "top_k", "output_format"] { XCTAssertNil(body[key]) }
                    let system = try XCTUnwrap(body["system"] as? [[String: Any]])
                    XCTAssertEqual((system[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
                    XCTAssertEqual(system[0]["text"] as? String, input.system)
                    XCTAssertEqual((body["messages"] as? [[String: Any]])?.first?["content"] as? String, input.input)
                    if model == ClaudeAPI.models[0] { XCTAssertEqual((body["fallbacks"] as? [[String:String]])?.first?["model"], "claude-opus-4-8") }
                    else if model == ClaudeAPI.models[1] { XCTAssertEqual((body["fallbacks"] as? [[String:String]])?.first?["model"], "claude-sonnet-5") }
                    else { XCTAssertNil(body["fallbacks"]) }
                    XCTAssertFalse(String(describing: body["fallbacks"]).contains("default"))
                    XCTAssertFalse(String(describing: body["fallbacks"]).contains("claude-fable"))
                }
            }
        }
    }
    func testDefaultsAndPickerAreExactlyTheApprovedModelsAndEfforts() throws {
        XCTAssertEqual(ClaudeAPI.models, ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2"])
        XCTAssertEqual(ClaudeAPI.titles, ["Opus 5.5", "Sonnet 5.5", "Haiku 5.5", "Fable 5.2"])
        XCTAssertEqual(ClaudeAPI.efforts.map(\.rawValue), ["low", "medium", "high", "xhigh", "max"])
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        XCTAssertEqual(ClaudePreferences.effort(store, ask: false), .medium)
        XCTAssertEqual(ClaudePreferences.effort(store, ask: true), .high)
        var input = request(); input.model = "claude-fable-5-2"
        XCTAssertNoThrow(try adapter.request(for: input, key: "fixture"))
        input.model = "claude-mythos-5-2"
        XCTAssertThrowsError(try adapter.request(for: input, key: "fixture"))
    }
    func testRefusalAndTruncationBeforeJSONDecodeKeepPaidUsage() throws {
        XCTAssertThrowsError(try parse(Self.response("refusal", content: [["type": "text", "text": "not JSON"]]))) { error in
            let failure = error as? ProviderFailure
            XCTAssertEqual(failure?.error, .rejected(status: 200)); XCTAssertEqual(failure?.usage.inputTokens, 350)
            XCTAssertNotNil(failure?.cost.microUSD)
        }
        let partial = try parse(Self.response("max_tokens", content: [["type": "text", "text": "{"]]))
        XCTAssertEqual(partial.outcome, .incomplete); XCTAssertNil(partial.json)
        XCTAssertEqual(partial.usage.accountID, "2")
        let context = try parse(Self.response("model_context_window_exceeded", content: [["type":"text","text":"{"]]))
        XCTAssertEqual(context.outcome,.incomplete);XCTAssertNil(context.json)
    }
    func testUsageCostCacheWritesAndHaikuTier() throws {
        let result = try parse(Self.response())
        XCTAssertEqual(result.usage.inputTokens, 350); XCTAssertEqual(result.usage.cachedTokens, 200)
        XCTAssertEqual(result.usage.cacheWriteTokens, 50); XCTAssertEqual(result.cost.microUSD, 1090)
        XCTAssertEqual(result.cost.source, .priceTable)
        let usage = ProviderUsage(inputTokens: 1_000_000, outputTokens: 1_000_000)
        XCTAssertEqual(ClaudeAPI.cost(model: ClaudeAPI.models[0], usage: usage).microUSD, 24_000_000)
        XCTAssertEqual(ClaudeAPI.cost(model: ClaudeAPI.models[1], usage: usage).microUSD, 12_000_000)
        XCTAssertEqual(ClaudeAPI.cost(model: ClaudeAPI.models[2], usage: usage).microUSD, 3_000_000)
        XCTAssertEqual(ClaudeAPI.cost(model: ClaudeAPI.models[2], usage: .init(inputTokens: 100_000, outputTokens: 100_000)).microUSD, 60_000)
        // A refusal's server-side fallback is billed at the fallback model's price, never left unknown.
        XCTAssertEqual(ClaudeAPI.cost(model: "claude-opus-4-8", usage: usage).microUSD, 30_000_000)
        XCTAssertEqual(ClaudeAPI.cost(model: "claude-sonnet-5", usage: usage).microUSD, 12_000_000)
    }
    func status(_ code: Int, _ type: String? = nil) -> (Data, Int) {
        (type.map { Data("{\"error\":{\"type\":\"\($0)\"}}".utf8) } ?? Self.response(), code)
    }
    func send(_ accounts: ClaudeAccounts, _ replies: [(Data, Int)], requests: inout [URLRequest]) async throws -> HTTPURLResponse {
        var sent: [URLRequest] = []
        let (_, response) = try await accounts.send(body: adapter.body(for: request())) { wire in
            sent.append(wire)
            let reply = replies[min(sent.count - 1, replies.count - 1)]
            return (reply.0, HTTPURLResponse(url: wire.url!, statusCode: reply.1, httpVersion: nil, headerFields: [:])!)
        }
        requests = sent
        return response
    }
    func testBillingMovesToTheNextAccountAndAttributesThePayingAccount() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        let body = try adapter.body(for: request())
        var requests: [URLRequest] = []
        let (data, response) = try await ClaudeAccounts(defaults: defaults, keys: keys).send(body: body) { wire in
            requests.append(wire)
            let first = requests.count == 1
            return (first ? Data(#"{"error":{"type":"billing_error"}}"#.utf8) : Self.response(), HTTPURLResponse(url: wire.url!, statusCode: first ? 402 : 200, httpVersion: nil, headerFields: [:])!)
        }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-one", "fixture-two"])
        XCTAssertEqual(requests[0].httpBody, requests[1].httpBody)
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        XCTAssertEqual(accounts.active, "2")
        XCTAssertEqual(accounts.all.map(\.status), [.outOfCredit, .working])
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
        let result = try adapter.parse(status: 200, data: data, headers: headers, request: request(), batch: false, now: Date())
        XCTAssertEqual(result.usage.accountID, "2")
        XCTAssertTrue((defaults.object(forKey: "processing.claude.activity") as? [String])?.contains("Account 1 is out of credit; switched to Account 2.") == true)
        XCTAssertEqual(accounts.activity().first?.text, "Account 1 is out of credit; switched to Account 2.")
    }
    func testRefusedKeyMovesDownAListOfAnyLengthOncePerAccount() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        keys.values["third"] = "fixture-three"
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        XCTAssertTrue(accounts.setOrder(["1", "2"]))
        _ = try accounts.add(name: "Side Project", key: "fixture-three", status: .unknown, id: "third")
        XCTAssertEqual(accounts.ids, ["1", "2", "third"])
        var requests: [URLRequest] = []
        let response = try await send(accounts, [status(401, "authentication_error"), status(402, "billing_error"), status(200)], requests: &requests)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-one", "fixture-two", "fixture-three"])
        XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Account"), "third")
        XCTAssertEqual(accounts.all.map(\.status), [.keyRejected, .outOfCredit, .working])
        XCTAssertEqual(accounts.inUse, "third")
        // Everything failing walks the list once, starting from the account in use and wrapping.
        let dead = try AccountSettings(database: RecapDatabase(path: ":memory:")), all = ClaudeAccounts(defaults: dead, keys: keys)
        _ = all.ids; _ = try all.add(name: "Side Project", key: "fixture-three", status: .unknown, id: "third")
        XCTAssertTrue(all.setStatus(.outOfCredit, for: "1"))
        try await _ = send(all, [status(402, "billing_error")], requests: &requests)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-two", "fixture-three", "fixture-one"])
    }
    func testSwitchAutomaticallyOffStaysOnTheFirstAccount() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        XCTAssertTrue(accounts.switchAutomatically, "on by default")
        accounts.setSwitchAutomatically(false)
        var requests: [URLRequest] = []
        _ = try await send(accounts, [status(402, "billing_error")], requests: &requests)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(accounts.status("1"), .outOfCredit)
        XCTAssertEqual(accounts.inUse, "1", "the first account stays in use until it is moved")
    }
    func testRateLimitsAndInvalidRequestsNeverSwitchAccounts() async throws {
        for (status, type) in [(429,"rate_limit_error"), (400,"invalid_request_error"), (529,"overloaded_error")] {
            let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
            var calls = 0
            _ = try await ClaudeAccounts(defaults: defaults, keys: keys).send(body: adapter.body(for: request())) { wire in
                calls += 1
                return (Data("{\"error\":{\"type\":\"\(type)\"}}".utf8), HTTPURLResponse(url: wire.url!, statusCode: status, httpVersion: nil, headerFields: [:])!)
            }
            XCTAssertEqual(calls, 1); XCTAssertEqual(ClaudeAccounts(defaults: defaults, keys: keys).active, "1")
            XCTAssertEqual(ClaudeAccounts(defaults: defaults, keys: keys).status("1"), .unknown, type)
        }
    }
    func testBillingTriesEachAccountOnceWhenAllAreEmpty() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")); var calls = 0
        _ = try await ClaudeAccounts(defaults: defaults, keys: ClaudeFixtureKeys()).send(body: adapter.body(for: request())) { wire in
            calls += 1
            return (Data(#"{"error":{"type":"billing_error"}}"#.utf8), HTTPURLResponse(url: wire.url!, statusCode: 402, httpVersion: nil, headerFields: [:])!)
        }
        XCTAssertEqual(calls, 2)
    }
    func testExternalFallbackRequiresOptInAndSendsTheSameClaudeModel() async throws {
        for enabled in [false, true] {
            let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")); defaults.set(enabled, forKey: "processing.claude.openrouterFallback")
            defaults.set("x-ai/grok-4.7", forKey: "processing.model.openrouter")
            let keys = ClaudeFixtureKeys(); keys.values["2"] = nil
            var requests: [URLRequest] = []
            let (_, response) = try await ClaudeAccounts(defaults: defaults, keys: keys).send(body: adapter.body(for: request())) { wire in
                requests.append(wire)
                return (Data(#"{"error":{"type":"authentication_error"}}"#.utf8), HTTPURLResponse(url: wire.url!, statusCode: requests.count == 1 ? 401 : 200, httpVersion: nil, headerFields: [:])!)
            }
            XCTAssertEqual(requests.count, enabled ? 2 : 1)
            XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Provider"), enabled ? "openrouter" : "anthropic")
            if enabled {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[1].httpBody)) as? [String: Any])
                XCTAssertEqual(body["model"] as? String, "anthropic/claude-opus-5.5")
                XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Model"), "anthropic/claude-opus-5.5")
                XCTAssertEqual(requests[1].url?.host, "openrouter.ai")
            }
        }
        XCTAssertEqual(ClaudeAPI.openRouterModels, ["anthropic/claude-opus-5.5", "anthropic/claude-sonnet-5.5", "anthropic/claude-haiku-5.5", "anthropic/claude-fable-5.2"]) // FABLE1 (#191) appended Fable 5.2
    }
    func testTwoSlotsMigrateOnceInOrderWithNamesKeysAndStableIDs() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        defaults.set("2", forKey: "processing.claude.active")
        defaults.set("Personal", forKey: "processing.claude.name.1"); defaults.set("Work", forKey: "processing.claude.name.2")
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        XCTAssertEqual(accounts.all.map(\.id), ["2", "1"], "the active slot comes first")
        XCTAssertEqual(accounts.all.map(\.name), ["Work", "Personal"])
        XCTAssertEqual(try keys.readClaude(account: "2"), "fixture-two")
        XCTAssertEqual(accounts.inUse, "2")
        // Once: the saved list wins over the old slots from now on.
        defaults.set("1", forKey: "processing.claude.active")
        XCTAssertEqual(ClaudeAccounts(defaults: defaults, keys: keys).ids, ["2", "1"])
        // Only slots with a key become accounts; a locked Keychain decides nothing yet.
        let one = try AccountSettings(database: RecapDatabase(path: ":memory:")), onlyFirst = ClaudeFixtureKeys(); onlyFirst.values["2"] = nil
        XCTAssertEqual(ClaudeAccounts(defaults: one, keys: onlyFirst).ids, ["1"])
        let locked = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        XCTAssertEqual(ClaudeAccounts(defaults: locked, keys: LockedKeys()).ids, ["1", "2"])
        XCTAssertNil(locked.object(forKey: ClaudeAccounts.listKey))
        let fresh = try AccountSettings(database: RecapDatabase(path: ":memory:")), none = ClaudeFixtureKeys(); none.values = [:]
        XCTAssertEqual(ClaudeAccounts(defaults: fresh, keys: none).all, [])
        XCTAssertNil(ClaudeAccounts(defaults: fresh, keys: none).inUse)
    }
    /// Moving an account to the top makes it the default, and turning Switch Automatically back on
    /// keeps it there: the old two-slot selector must not bring back the previous default.
    func testReorderedFirstAccountStaysInUseWhenSwitchAutomaticallyTurnsBackOn() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        defaults.set("1", forKey: "processing.claude.active")
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        XCTAssertEqual(accounts.ids, ["1", "2"])
        XCTAssertEqual(accounts.inUse, "1")
        XCTAssertTrue(accounts.setOrder(["2", "1"]))
        accounts.setSwitchAutomatically(false)
        XCTAssertEqual(accounts.inUse, "2")
        accounts.setSwitchAutomatically(true)
        XCTAssertEqual(accounts.inUse, "2", "the account moved to the top stays the default")
        XCTAssertEqual(accounts.sendOrder, ["2", "1"], "switching still falls back to the other account")
        // Falling back on a failure never reorders the owner's choice.
        accounts.setStatus(.outOfCredit, for: "2")
        XCTAssertEqual(accounts.inUse, "1")
        XCTAssertEqual(accounts.ids, ["2", "1"])
        accounts.setStatus(.working, for: "2")
        XCTAssertEqual(accounts.inUse, "2")
    }
    @MainActor func testAddingKeyWithoutPermissionSaysCheckPermissionsNotPasteAgain() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        keys.values = [:]
        let http = ClaudeStatusHTTP([(Data(#"{"error":{"type":"permission_error"}}"#.utf8), 403)])
        let settings = ClaudeSettings(defaults: defaults, keys: keys, http: http, database: { throw CancellationError() })
        let problem = await settings.addAccount(name: "Restricted", key: "sk-ant-fixture-restricted")
        XCTAssertEqual(problem, "This key can’t use Claude. Check its permissions in the Anthropic Console.")
        XCTAssertEqual(settings.accounts, [])
        XCTAssertTrue(keys.values.isEmpty, "nothing is saved for a key without permission")
    }
    @MainActor func testAccountsAddReorderRenameAndDeleteKeepSecretsInKeychainOnly() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        keys.values = [:]
        let http = ClaudeStatusHTTP([(Self.response(model: ClaudeAPI.models[2]), 200), (Data(#"{"error":{"type":"billing_error"}}"#.utf8), 402),
                                     (Data(#"{"error":{"type":"authentication_error"}}"#.utf8), 401)])
        let settings = ClaudeSettings(defaults: defaults, keys: keys, http: http, database: { throw CancellationError() })
        XCTAssertEqual(settings.accounts, [])
        let work0 = await settings.addAccount(name: " Work ", key: " sk-ant-fixture-work ")
        XCTAssertNil(work0)
        let personal0 = await settings.addAccount(name: "Personal", key: "sk-ant-fixture-personal")
        XCTAssertNil(personal0, "a key with no credit is saved")
        let refused = await settings.addAccount(name: "Side", key: "sk-ant-fixture-side")
        XCTAssertEqual(refused, "Anthropic didn’t accept this key. Paste it again.")
        XCTAssertEqual(settings.accounts.map(\.name), ["Work", "Personal"])
        XCTAssertEqual(settings.accounts.map(\.status), [.working, .outOfCredit])
        XCTAssertEqual(keys.values.count, 2, "nothing is saved for a refused key")
        XCTAssertFalse(defaults.storedKeys.contains { (defaults.object(forKey: $0).map { "\($0)" } ?? "").contains("fixture") })
        let work = settings.accounts[0].id, personal = settings.accounts[1].id
        XCTAssertEqual(settings.inUse, work)
        settings.move(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(settings.accounts.map(\.id), [personal, work])
        XCTAssertEqual(settings.inUse, work, "the first account that works is in use")
        settings.rename(personal, to: "Home"); settings.rename(personal, to: "  ")
        XCTAssertEqual(settings.name(personal), "Home")
        settings.loadKeyHints()
        XCTAssertEqual(settings.keyHints[work], "sk-ant-…work")
        settings.delete(work)
        XCTAssertEqual(settings.accounts.map(\.id), [personal]); XCTAssertNil(try keys.readClaude(account: work))
        XCTAssertEqual(ClaudeAccounts(defaults: defaults, keys: keys).all.map(\.name), ["Home"])
        XCTAssertEqual(ProviderSettings(defaults: defaults, keys: keys).provider, .anthropic)
    }
    func testClaudeMigrationPreservesRunReferencesAndLedgerSplitsAccounts() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract','1',0,'anthropic','claude-opus-5-5',1,1,'cloud',1)")
            try db.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,cost_microusd,cost_source,account_id,paid_provider) VALUES('anthropic','claude-opus-5-5',1,100,'price_table','1','anthropic'),('anthropic','claude-opus-5-5',1,200,'price_table','2','anthropic')")
            XCTAssertEqual(try ClaudeLedger.accounts(db, start: 0, end: 10), ["1":100,"2":200])
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }
}

extension ClaudeProviderTests {
    func testRealProcessingQueueAppliesClaudeAndChangingChoicesDoesNotReextractCompletedConversation() async throws {
        let fixture = try QueueFixture(), defaults = try AccountSettings(database: fixture.database)
        fixture.settings = .init(provider:"anthropic",model:ClaudeAPI.models[0],effort:"medium")
        let id = try fixture.conversation([("Fixture plans",t0,t0+5000)])
        let http = FakeProcessingHTTP { _,_ in XCTFail("Claude uses Messages data transport");return (Data(),500,[:]) }
        http.probe = { wire in
            XCTAssertEqual(wire.url?.host,"api.anthropic.com")
            XCTAssertNotNil(wire.value(forHTTPHeaderField:"x-api-key"))
            return (Self.response(content:[["type":"text","text":extraction(items:[XItem(text:"Fixture fact")])]]),200)
        }
        let transport = ProcessingTransport(queue:fixture.queue,http:http,keys:ClaudeFixtureKeys(),pauses:fixture.pauses,isOnDeviceOnly:{false},defaults:defaults)
        try await transport.launch()
        XCTAssertEqual(try fixture.jobs(id).first?.state,"done")
        XCTAssertEqual(try fixture.items(id).map(\.text),["Fixture fact"])
        XCTAssertEqual(try fixture.rows("SELECT account_id FROM job_attempt").first?["account_id"] as String?,"1")
        fixture.settings.model = ClaudeAPI.models[1];fixture.settings.effort="max"
        XCTAssertEqual(try fixture.queue.replaceGenerations(settings:fixture.settings),0)
        XCTAssertEqual(try fixture.jobs(id).count,1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM run WHERE provider='anthropic'"),1)
    }
    func testClaudeSchemaMovesRejectedBoundsToDescriptionsAndKeepsEvidenceFirst() throws {
        let input=StructuredRequest(model:ClaudeAPI.models[0],system:ExtractionContract.prompt,input:"fixture",schemaName:"extract",schema:try JSONDecoder().decode(ProviderJSON.self,from:Data(ExtractionContract.schema.utf8)),schemaText:ExtractionContract.schema)
        let wire=try adapter.request(for:input,key:"fixture")
        let root=try JSONDecoder().decode(ProviderJSON.self,from:XCTUnwrap(wire.httpBody))
        let schema=try XCTUnwrap(root["output_config"]?["format"]?["schema"])
        XCTAssertNil(schema["properties"]?["title"]?["maxLength"])
        XCTAssertEqual(schema["properties"]?["title"]?["description"]?.string,"maxLength: 80")
        XCTAssertNil(schema["properties"]?["items"]?["maxItems"])
        let text=String(decoding:wire.httpBody!,as:UTF8.self)
        let evidence=try XCTUnwrap(text.range(of:"\"properties\":{\"evidence\":"))
        XCTAssertTrue(text[evidence.lowerBound...].contains("\"kind\":"))
    }
}

extension ClaudeProviderTests {
    @MainActor func testCheckAgainUsesInjectedHTTPAndDoesNotChangeTheAccountInUse() async throws {
        let database = try RecapDatabase(path:":memory:")
        let defaults = try AccountSettings(database:database)
        let http = AskFakeHTTP([Self.response(model:ClaudeAPI.models[2])])
        let settings = ClaudeSettings(defaults:defaults,keys:ClaudeFixtureKeys(),http:http,database:{ database })
        // GAP1: a working key is logged in Settings, never shown as a top banner.
        let quiet = expectation(forNotification:.claudeProviderNotice,object:nil) { note in
            (note.object as? String)?.contains("key checked, working") == true && note.userInfo?[ClaudeAccounts.bannerKey] as? Bool == false
        }
        await settings.check("2")
        await fulfillment(of:[quiet],timeout:2)
        XCTAssertTrue(ClaudeAccounts(defaults:defaults,keys:ClaudeFixtureKeys()).activity().contains { $0.text.contains("key checked, working") })
        XCTAssertEqual(settings.accounts.first { $0.id == "2" }?.status, .working); XCTAssertTrue(settings.checking.isEmpty)
        XCTAssertEqual(ClaudeAccounts(defaults:defaults,keys:ClaudeFixtureKeys()).active,"1")
        let requests=await http.all();XCTAssertEqual(requests.count,1)
        let body=try JSONDecoder().decode(ProviderJSON.self,from:XCTUnwrap(requests.first?.httpBody))
        XCTAssertEqual(body["max_tokens"]?.integer,8)
        XCTAssertEqual(body["model"]?.string,ClaudeAPI.models[2])
        XCTAssertEqual(body["output_config"]?["effort"]?.string,"low")
        try await database.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db,sql:"SELECT account_id FROM ask_attempt"),"2")
            XCTAssertEqual(try String.fetchOne(db,sql:"SELECT purpose FROM ask_attempt"),"key_test")
            let month=try SpendLedger.month(db,now:Int64(Date().timeIntervalSince1970*1000),timeZone:.current,batchUsable:false)
            XCTAssertEqual(month.askMicroUSD,0);XCTAssertEqual(month.keyTestMicroUSD,28)
            XCTAssertEqual(month.totalMicroUSD,28);XCTAssertEqual(month.claudeAccounts["2"],28)
        }
        XCTAssertEqual(settings.monthSpend["2"],28)
        defaults.set(true,forKey:"processing.onDeviceOnly");await settings.check("2")
        let after=await http.all();XCTAssertEqual(after.count,1)
        XCTAssertEqual(settings.checkMessages["2"],"Turn off On-Device Only in Privacy to check keys.")
    }
    func testTopicSummaryRepeatedFakeHTTPPreservesStaticPrefixAndBooksCacheHits() async throws {
        let defaults=try AccountSettings(database:RecapDatabase(path:":memory:"))
        let http=AskFakeHTTP([Self.response(),Self.response()])
        let client=CloudTopicSummaryClient(keys:ClaudeFixtureKeys(),http:http,defaults:defaults)
        var input=request();input.provider = .anthropic;input.effort = .medium
        let first=try await client.summarize(input)
        input.input="Different variable topic data"
        let repeated=try await client.summarize(input)
        XCTAssertGreaterThan(repeated.usage.cachedTokens ?? 0,0)
        XCTAssertEqual(first.usage.accountID,"1");XCTAssertEqual(repeated.usage.accountID,"1")
        let requests=await http.all()
        let bodies=try requests.map{try JSONDecoder().decode(ProviderJSON.self,from:XCTUnwrap($0.httpBody))}
        XCTAssertEqual(bodies[0]["system"],bodies[1]["system"])
        XCTAssertEqual(bodies[0]["output_config"],bodies[1]["output_config"])
        XCTAssertNotEqual(bodies[0]["messages"],bodies[1]["messages"])
    }
}

extension ClaudeProviderTests {
    func testUpgradePreservesExistingRunReferencesTriggersAndContentSequence() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let path=root.appendingPathComponent("fixture.sqlite").path
        let old=try RecapDatabase(path:path,stopAfter:"spk1-voice-clusters")
        let sequence=try old.queue.write{db in
            try db.execute(sql:"INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(91,'extract','fixture',0,'xai','grok-4.7',1,1,'cloud',1)")
            try db.execute(sql:"INSERT INTO person(id,name,run_id) VALUES(91,'Fixture',91)")
            return try Int64.fetchOne(db,sql:"SELECT value FROM change_seq")
        }
        try old.queue.close()
        let upgraded=try RecapDatabase(path:path)
        try upgraded.queue.write{db in
            XCTAssertEqual(try Int64.fetchOne(db,sql:"SELECT run_id FROM person WHERE id=91"),91)
            XCTAssertEqual(try Int64.fetchOne(db,sql:"SELECT value FROM change_seq"),sequence)
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT COUNT(*) FROM sqlite_master WHERE tbl_name='run' AND type='trigger'"),3)
            try db.execute(sql:"UPDATE run SET model='fixture-updated' WHERE id=91")
            XCTAssertEqual(try Int64.fetchOne(db,sql:"SELECT value FROM change_seq"),sequence.map{$0+1})
            XCTAssertTrue(try Row.fetchAll(db,sql:"PRAGMA foreign_key_check").isEmpty)
        }
    }
}

extension ClaudeProviderTests {
    @MainActor func testModelRowsShowThePerRecapEstimateFromTheLedgersAverageTokens() throws {
        let fixture=try QueueFixture(),defaults=try AccountSettings(database:fixture.database)
        let settings=ClaudeSettings(defaults:defaults,keys:ClaudeFixtureKeys(),database:{ fixture.database })
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[0]),"Default")
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[3]),"Most Capable")
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[0], firstRecap: true), "Most Thorough")
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[1], firstRecap: true), "Default")
        let conversation=try fixture.conversation([("Fixture plans",t0,t0+5000)])
        let job=try XCTUnwrap(fixture.jobs(conversation).first)
        try fixture.write{db in try db.execute(sql:"INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,output_tokens) VALUES(?,1,2,'ok',1000,1000)",arguments:[job.id])}
        settings.refresh()
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[0]),"Default · about 2¢ a recap")
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[1]),"Faster · about 1¢ a recap")
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[2]),"Fastest · under 1¢ a recap")
        XCTAssertEqual(settings.modelDetail(ClaudeAPI.models[3]),"Most Capable · about 5¢ a recap")
        // LIVE1: a model Recap has no caption or estimate for shows its price line, or "Price not known".
        XCTAssertEqual(settings.modelDetail("future-model"), "Price not known")
        XCTAssertEqual(ClaudeSettings.perRecap(1_234_000),"about $1.23 a recap")
    }
}

extension ClaudeProviderTests {
    func testClaudeIsTheOnlyProviderWhateverTheOldPickerSaved() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let path=root.appendingPathComponent("fixture.sqlite").path
        let old=try RecapDatabase(path:path,stopAfter:"spk1-voice-clusters")
        let oldDefaults=try AccountSettings(database:old)
        oldDefaults.set("xai",forKey:"processing.provider");oldDefaults.set("kept-model",forKey:"processing.model.openrouter")
        try old.queue.close()
        let upgraded=try RecapDatabase(path:path),defaults=try AccountSettings(database:upgraded)
        for saved in ["xai","openrouter","anthropic"] {
            defaults.set(saved,forKey:"processing.provider")
            XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults:defaults).provider,"anthropic")
            XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults:defaults).model,ClaudeAPI.models[0])
        }
        defaults.set(ClaudeAPI.models[1],forKey:"processing.model.anthropic"); defaults.set("high",forKey:"processing.effort.anthropic")
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults:defaults),.init(provider:"anthropic",model:ClaudeAPI.models[1],effort:"high"))
        XCTAssertEqual(ClaudePreferences.askModel(defaults),ClaudeAPI.models[1],"questions default to Same as Recaps")
        defaults.set(ClaudeAPI.models[2],forKey:"ask.model.anthropic")
        XCTAssertEqual(ClaudePreferences.askModel(defaults),ClaudeAPI.models[2])
    }
}

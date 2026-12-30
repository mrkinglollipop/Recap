import XCTest
@testable import Recap

/// Per-account OpenAI keys, separate from Claude's (GPT1).
final class OpenAIFixtureKeys: ProviderKeyStoring {
    var claude: [String: String] = [:]
    var openAI: [String: String] = [:]
    var google: [String: String] = [:]
    var providers: [ProcessingProvider: String] = [:]
    func save(_ key: String, for provider: ProcessingProvider) throws { providers[provider] = key }
    func read(for provider: ProcessingProvider) throws -> String? { providers[provider] }
    func contains(_ provider: ProcessingProvider) throws -> Bool { providers[provider] != nil }
    func delete(for provider: ProcessingProvider) throws { providers[provider] = nil }
    func saveClaude(_ key: String, account: String) throws { claude[account] = key }
    func readClaude(account: String) throws -> String? { claude[account] }
    func containsClaude(account: String) throws -> Bool { claude[account] != nil }
    func deleteClaude(account: String) throws { claude[account] = nil }
    func saveOpenAI(_ key: String, account: String) throws { openAI[account] = key }
    func readOpenAI(account: String) throws -> String? { openAI[account] }
    func containsOpenAI(account: String) throws -> Bool { openAI[account] != nil }
    func deleteOpenAI(account: String) throws { openAI[account] = nil }
    func saveGoogle(_ key: String, account: String) throws { google[account] = key }
    func readGoogle(account: String) throws -> String? { google[account] }
    func containsGoogle(account: String) throws -> Bool { google[account] != nil }
    func deleteGoogle(account: String) throws { google[account] = nil }
}

final class OpenAIProviderTests: XCTestCase {
    private func settings() throws -> AccountSettings { try AccountSettings(database: RecapDatabase(path: ":memory:")) }
    private func request(_ model: String = "gpt-6.2-sol") throws -> StructuredRequest {
        var request = StructuredRequest(model: model, system: "Static instructions", input: "Variable fixture", schemaName: "recap",
                                        schema: try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8)),
                                        effort: .medium)
        request.schemaText = ExtractionContract.schema
        return request
    }
    private func response(_ status: String = "completed", text: String = #"{"ok":true}"#, usage: String = #"{"input_tokens":1000,"input_tokens_details":{"cached_tokens":200,"cache_write_tokens":300},"output_tokens":100}"#) -> Data {
        Data(#"{"id":"resp_1","model":"gpt-6.2-sol","status":"\#(status)","output":[{"type":"reasoning","id":"rs_1"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":\#(String(decoding: try! JSONEncoder().encode(text), as: UTF8.self))}]}],"usage":\#(usage)}"#.utf8)
    }

    func testRecapRequestUsesResponsesWithStrictSchemaAndEffort() throws {
        let wire = try OpenAIProviderAdapter().request(for: request(), key: "sk-proj-fixture")
        XCTAssertEqual(wire.url, URL(string: "https://api.openai.com/v1/responses"))
        XCTAssertEqual(wire.value(forHTTPHeaderField: "Authorization"), "Bearer sk-proj-fixture")
        XCTAssertNil(wire.value(forHTTPHeaderField: "x-api-key"))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gpt-6.2-sol")
        XCTAssertEqual(body["instructions"] as? String, "Static instructions")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
        let format = try XCTUnwrap(((body["text"] as? [String: Any])?["format"]) as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        XCTAssertEqual(format["strict"] as? Bool, true)
        XCTAssertNotNil(format["schema"] as? [String: Any])
        XCTAssertEqual(body["max_output_tokens"] as? Int, 16000)
        // The schema keeps its written key order (OFL 4).
        let text = String(decoding: try XCTUnwrap(wire.httpBody), as: UTF8.self)
        XCTAssertTrue(text.contains(ExtractionContract.schema))
    }

    func testRequestRefusesUnknownModelsAndNone() throws {
        XCTAssertThrowsError(try OpenAIProviderAdapter().request(for: request("gpt-4o"), key: "sk-fixture"))
        var none = try request(); none.effort = ProcessingEffort.none
        XCTAssertThrowsError(try OpenAIProviderAdapter().request(for: none, key: "sk-fixture"))
    }

    func testParseCompletedIncompleteAndRefusal() throws {
        let adapter = OpenAIProviderAdapter()
        let done = try adapter.parse(status: 200, data: response(), headers: ["X-Recap-Account": "acct"], request: request())
        XCTAssertEqual(done.outcome, .completed)
        XCTAssertEqual(done.json?["ok"], .bool(true))
        XCTAssertEqual(done.usage.accountID, "acct")
        XCTAssertEqual(done.usage.paidProvider, "openai")
        XCTAssertEqual(done.usage.cachedTokens, 200)
        XCTAssertEqual(done.usage.cacheWriteTokens, 300)
        let cut = try adapter.parse(status: 200, data: response("incomplete"), request: request())
        XCTAssertEqual(cut.outcome, .incomplete)
        let refusal = Data(#"{"id":"r","status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"no"}]}]}"#.utf8)
        XCTAssertThrowsError(try adapter.parse(status: 200, data: refusal, request: request())) {
            XCTAssertEqual(($0 as? ProviderFailure)?.error, .rejected(status: 200))
        }
    }

    func testOutOfQuotaMovesAccountsButRateLimitWaits() {
        let quota = ProviderJSON.object(["error": .object(["code": .string("insufficient_quota"), "type": .string("insufficient_quota")])])
        XCTAssertEqual(OpenAIAPI.error(status: 429, root: quota), .credits)
        XCTAssertEqual(ClaudeAccountStatus.failure(status: 429, error: .credits), .outOfCredit)
        let busy = ProviderJSON.object(["error": .object(["code": .string("rate_limit_exceeded")])])
        XCTAssertEqual(OpenAIAPI.error(status: 429, root: busy), .retry(after: nil))
        XCTAssertEqual(OpenAIAPI.error(status: 401, root: .object([:])), .authentication)
        XCTAssertNil(OpenAIAPI.error(status: 200, root: .object(["id": .string("r")])))
    }

    func testCostFollowsTheListedPrices() {
        // Sol: 500 ordinary × $2 + 200 cached × $0.10 + 300 writes × $2.50 + 100 output × $10, per million.
        let usage = ProviderUsage(inputTokens: 1000, cachedTokens: 200, outputTokens: 100, reasoningTokens: nil, cacheWriteTokens: 300)
        XCTAssertEqual(OpenAIAPI.cost(model: "gpt-6.2-sol", usage: usage).microUSD, 2770)
        // Astra is four times Sol; a dated snapshot prices as its model.
        XCTAssertEqual(OpenAIAPI.cost(model: "gpt-6.2-astra-2026-11-01", usage: usage).microUSD, 11080)
        XCTAssertEqual(OpenAIAPI.cost(model: "gpt-4o", usage: usage), .unknown)
    }

    func testDefaultFollowsClaudeDefaultAndChatGPTChoicesRoute() throws {
        let defaults = try settings()
        let claudeDefault = ClaudePreferences.model(defaults)
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: defaults),
                       .init(provider: "anthropic", model: claudeDefault, effort: ClaudePreferences.effort(defaults, ask: false).rawValue))
        XCTAssertTrue(AIPreferences.setModel("gpt-6.2-astra", defaults: defaults))
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: defaults).provider, "openai")
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: defaults).model, "gpt-6.2-astra")
        // Claude's own key still holds the last Claude choice for Claude-only paths.
        XCTAssertEqual(ClaudePreferences.model(defaults), claudeDefault)
        // Questions follow recaps until given their own model.
        XCTAssertEqual(AIPreferences.askVendor(defaults), .openai)
        XCTAssertTrue(AIPreferences.setAskModel("claude-sonnet-5-5", defaults: defaults))
        XCTAssertEqual(AIPreferences.askModel(defaults), "claude-sonnet-5-5")
        XCTAssertTrue(AIPreferences.setAskModel(nil, defaults: defaults))
        // Astra costs more than Opus, so questions that follow it run on the vendor's standard model (LIVE1: Sol).
        XCTAssertEqual(AIPreferences.askModel(defaults), "gpt-6.2-sol")
        XCTAssertFalse(AIPreferences.setModel("gpt-4o", defaults: defaults))
    }

    func testImplicitImproveAndItsConsumersFollowTheOnlyProviderWithAKey() throws {
        for (vendor, first) in [(ProcessingProvider.openai, "gpt-6.2-sol"), (.google, "gemini-4-neon")] {
            let defaults = try settings(), keys = OpenAIFixtureKeys()
            let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor)
            _ = try accounts.add(name: "Fixture", key: "fixture", status: .working)
            AIPreferences.setFirstRecapModel(first, defaults: defaults)

            let inherited = AIPreferences.inherited(first)
            XCTAssertEqual(AIPreferences.model(defaults, keys: keys), inherited, vendor.rawValue)
            XCTAssertEqual(AIPreferences.model(for: .summaries, defaults, keys: keys), inherited, vendor.rawValue)
            XCTAssertEqual(AIPreferences.model(for: .links, defaults, keys: keys), inherited, vendor.rawValue)
            XCTAssertEqual(AIPreferences.askModel(defaults, keys: keys), inherited, vendor.rawValue)
            XCTAssertNil(defaults.object(forKey: AIPreferences.modelKey), "An automatic default is not a choice")
        }
    }

    func testClaudeKeyKeepsExistingRoutesAndEffortsWhenAnotherVendorIsAvailable() throws {
        let defaults = try settings(), keys = OpenAIFixtureKeys()
        _ = try ClaudeAccounts(defaults: defaults, keys: keys).add(name: "Fixture", key: "fixture", status: .working)
        try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .google).add(name: "Fixture", key: "fixture", status: .working)
        AIPreferences.setFirstRecapModel("gemini-4-neon", defaults: defaults)
        let opus = ClaudePreferences.model(defaults)
        XCTAssertEqual(AIPreferences.model(defaults, keys: keys), opus)
        XCTAssertEqual(AIPreferences.model(for: .summaries, defaults, keys: keys), opus)
        XCTAssertEqual(AIPreferences.askModel(defaults, keys: keys), opus)
        XCTAssertEqual(AIPreferences.model(for: .links, defaults, keys: keys), "claude-sonnet-5-5")
        XCTAssertEqual(AIPreferences.firstRecapModel(defaults), "gemini-4-neon")

        AIPreferences.setModel("gemini-4-hydrogen", defaults: defaults)
        AIPreferences.setAskModel("claude-sonnet-5-5", defaults: defaults)
        XCTAssertEqual(AIPreferences.model(defaults, keys: keys), "gemini-4-hydrogen")
        XCTAssertEqual(AIPreferences.model(for: .summaries, defaults, keys: keys), "gemini-4-hydrogen")
        XCTAssertEqual(AIPreferences.model(for: .links, defaults, keys: keys), "claude-sonnet-5-5")
        XCTAssertEqual(AIPreferences.askModel(defaults, keys: keys), "claude-sonnet-5-5")
        XCTAssertEqual(AIPreferences.effort(for: .links, defaults, keys: keys), .medium)
    }

    func testExplicitAndLegacyImproveChoicesNeverFollowFirstRecap() throws {
        let defaults = try settings(), keys = OpenAIFixtureKeys()
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai).add(name: "Fixture", key: "fixture", status: .working)
        AIPreferences.setFirstRecapModel("gpt-6.2-sol", defaults: defaults)

        AIPreferences.setModel("claude-opus-5-5", defaults: defaults)
        XCTAssertEqual(AIPreferences.model(defaults, keys: keys), "claude-opus-5-5", "Keep an explicit choice even without its key")
        AIPreferences.setModel("gemini-4-neon", for: .links, defaults: defaults)
        XCTAssertEqual(AIPreferences.model(for: .links, defaults, keys: keys), "gemini-4-neon")

        defaults.removeObject(forKey: AIPreferences.modelKey)
        defaults.set("claude-sonnet-5-5", forKey: "processing.model.anthropic")
        XCTAssertEqual(AIPreferences.model(defaults, keys: keys), "claude-sonnet-5-5", "Keep an older explicit choice too")
        XCTAssertEqual(AIPreferences.askModel(defaults, keys: keys), "claude-sonnet-5-5")
    }

    func testOpenAIAccountsAreSeparateFromClaude() throws {
        let defaults = try settings(), keys = OpenAIFixtureKeys()
        let claude = ClaudeAccounts(defaults: defaults, keys: keys)
        let openAI = ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai)
        let personal = try claude.add(name: "Personal", key: "sk-ant-fixture", status: .working)
        let work = try openAI.add(name: "Work", key: "sk-proj-fixture", status: .working)
        XCTAssertEqual(claude.ids, [personal.id])
        XCTAssertEqual(openAI.ids, [work.id])
        XCTAssertEqual(keys.openAI[work.id], "sk-proj-fixture")
        XCTAssertNil(keys.claude[work.id])
        XCTAssertEqual(openAI.inUse, work.id)
        XCTAssertFalse(openAI.fallbackEnabled)
        openAI.notice("Work: key checked, working.", banner: false)
        XCTAssertEqual(openAI.activity().map(\.text), ["Work: key checked, working."])
        XCTAssertTrue(claude.activity().isEmpty)
    }

    /// Claude Activity shows today's events and, under Earlier, the kept events from other days by day, newest first,
    /// so an overnight failover is still visible in the morning.
    func testEarlierActivityKeepsOtherDaysByDayNewestFirst() throws {
        let accounts = ClaudeAccounts(defaults: try settings(), keys: OpenAIFixtureKeys())
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 9)))
        let hour: TimeInterval = 3600
        accounts.notice("Two days ago", at: now.addingTimeInterval(-50 * hour))
        accounts.notice("Last night: switched", at: now.addingTimeInterval(-11 * hour))
        accounts.notice("Last night: key refused", at: now.addingTimeInterval(-10 * hour))
        accounts.notice("This morning", at: now.addingTimeInterval(-1 * hour))
        XCTAssertEqual(accounts.activity(on: now, calendar: calendar).map(\.text), ["This morning"])
        let earlier = accounts.earlierActivity(than: now, calendar: calendar)
        XCTAssertEqual(earlier.map(\.day), [calendar.startOfDay(for: now.addingTimeInterval(-24 * hour)),
                                             calendar.startOfDay(for: now.addingTimeInterval(-48 * hour))])
        XCTAssertEqual(earlier.map { $0.items.map(\.text) }, [["Last night: key refused", "Last night: switched"], ["Two days ago"]])
    }

    func testOpenAIOutOfCreditSwitchesToTheNextOpenAIAccount() async throws {
        let defaults = try settings(), keys = OpenAIFixtureKeys()
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai)
        let first = try accounts.add(name: "One", key: "sk-one", status: .working)
        let second = try accounts.add(name: "Two", key: "sk-two", status: .working)
        var sent: [String] = []
        let (_, response) = try await accounts.send(body: Data("{}".utf8)) { wire in
            let auth = wire.value(forHTTPHeaderField: "Authorization") ?? ""
            sent.append(auth)
            XCTAssertEqual(wire.url, OpenAIAPI.endpoint)
            let status = auth == "Bearer sk-one" ? 429 : 200
            let body = status == 429 ? #"{"error":{"code":"insufficient_quota"}}"# : #"{"id":"r","status":"completed","output":[]}"#
            return (Data(body.utf8), HTTPURLResponse(url: wire.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(sent, ["Bearer sk-one", "Bearer sk-two"])
        XCTAssertEqual(accounts.status(first.id), .outOfCredit)
        XCTAssertEqual(accounts.status(second.id), .working)
        XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Account"), second.id)
        XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Provider"), "openai")
    }

    func testAskRoundGoesToOpenAIWithEncryptedReasoningAndLooseFunctions() throws {
        var input = AskWireRequest(model: "gpt-6.2-sol", instructions: "Answer.", input: "Question")
        input.provider = .openai; input.effort = .high
        let tool = ProviderToolDefinition(name: "search", description: "Search", parameters: .object(["type": .string("object")]))
        let wire = try AskProviderAdapter(provider: .openai).request(for: input, round: .init(tools: [tool], serverTools: [], priorTurns: []), key: "sk-fixture", streaming: true)
        XCTAssertEqual(wire.url, OpenAIAPI.endpoint)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
        XCTAssertNil(body["provider"])
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "high")
        XCTAssertEqual(body["include"] as? [String], ["reasoning.encrypted_content"])
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.first?["strict"] as? Bool, false)
        // Audit 2 #19: hosted web search only on AskWebSearch's own request.
        XCTAssertFalse(tools.contains { $0["type"] as? String == "web_search" })
        let search = try AskProviderAdapter(provider: .openai).request(for: input, round: .init(tools: [], serverTools: AskServerTools.web(model: input.model), priorTurns: []), key: "sk-fixture", streaming: false)
        let searchTools = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(search.httpBody)) as? [String: Any])["tools"] as? [[String: Any]]
        XCTAssertTrue(searchTools?.contains { $0["type"] as? String == "web_search" } == true)
    }

    func testIncompleteRetryDoublesOpenAIOutputBudgetWithinTheModelLimit() throws {
        let body = Data(#"{"max_output_tokens":16000,"model":"gpt-6.2-sol"}"#.utf8)
        let doubled = try ProcessingQueue.doubledBody(body, provider: .openai, cap: 16000)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: doubled) as? NSDictionary, ["max_output_tokens": 32000, "model": "gpt-6.2-sol"])
        let capped = try ProcessingQueue.doubledBody(body, provider: .openai, cap: 100_000)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: capped) as? [String: Any])?["max_output_tokens"] as? Int, OpenAIAPI.maxOutputTokens)
    }

}

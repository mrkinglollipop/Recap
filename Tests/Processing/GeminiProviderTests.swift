import XCTest
@testable import Recap

/// GEM1: Gemini through Google's OpenAI-compatible endpoint, and LIVE1's live model list.
final class GeminiProviderTests: XCTestCase {
    func testPhoneAppliesGoogleFirstRecapToRunAndSummary() throws {
        let fixture = try QueueFixture()
        let provider = ProcessingProvider.google
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let conversation = try fixture.conversation([("Save the lease", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        let prepared = try fixture.prepare(job)
        XCTAssertEqual(prepared.provider, .google)
        let body = try JSONSerialization.data(withJSONObject: [
            "id": "gemini-fixture", "choices": [["finish_reason": "stop", "message": ["content": extraction(items: [])]]],
            "usage": ["prompt_tokens": 100, "completion_tokens": 50]
        ])
        XCTAssertEqual(try fixture.queue.receive(prepared, .response(status: 200, data: body, headers: [:]), pauses: fixture.pauses), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(try fixture.count("""
            SELECT COUNT(*) FROM run r JOIN summary s ON s.run_id=r.id
            WHERE r.job_id=? AND r.provider='google' AND r.applied=1 AND r.via_batch=0
              AND s.scope='conversation' AND s.scope_key=?
            """, [job.id, String(conversation)]), 1)
    }

    private func settings() throws -> AccountSettings { try AccountSettings(database: RecapDatabase(path: ":memory:")) }
    private func request(_ model: String = "gemini-4-hydrogen", effort: ProcessingEffort = .medium) throws -> StructuredRequest {
        var request = StructuredRequest(model: model, system: "Static instructions", input: "Variable fixture", schemaName: "recap",
                                        schema: try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8)),
                                        effort: effort)
        request.schemaText = ExtractionContract.schema
        return request
    }
    private func json(_ text: String) throws -> ProviderJSON { try JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) }

    func testRequestUsesFixedEndpointBearerKeyStrictSchemaAndEffort() throws {
        let wire = try GoogleProviderAdapter().request(for: request(effort: .max), key: "AIzaFixtureKey")
        XCTAssertEqual(wire.url, GeminiAPI.endpoint)
        XCTAssertEqual(wire.value(forHTTPHeaderField: "Authorization"), "Bearer AIzaFixtureKey")
        XCTAssertFalse(wire.url!.absoluteString.contains("AIza"), "The key never goes in the URL.")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gemini-4-hydrogen")
        XCTAssertEqual(body["reasoning_effort"] as? String, "high", "Max goes to the nearest level Gemini takes.")
        let format = try XCTUnwrap(body["response_format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        XCTAssertNotNil((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])
        XCTAssertTrue(String(decoding: try XCTUnwrap(wire.httpBody), as: UTF8.self).contains(ExtractionContract.schema))
        XCTAssertThrowsError(try GoogleProviderAdapter().request(for: request("gpt-6.2-sol"), key: "AIzaFixtureKey"))
    }

    func testParseCompletedIncompleteAndCost() throws {
        let ok = Data(#"{"id":"g1","model":"gemini-4-hydrogen","choices":[{"finish_reason":"stop","message":{"content":"{\"ok\":true}"}}],"usage":{"prompt_tokens":1000,"completion_tokens":100,"total_tokens":1300}}"#.utf8)
        let result = try GoogleProviderAdapter().parse(status: 200, data: ok, request: request(), now: Date(timeIntervalSince1970: 1_790_000_000))
        XCTAssertEqual(result.json, .object(["ok": .bool(true)]))
        XCTAssertEqual(result.usage.outputTokens, 300, "Thinking counted only in the total is billed as output.")
        // 1000 × $1.50 + 300 × $7.50 per million = $0.00375.
        XCTAssertEqual(result.cost.microUSD, 3750)
        let cut = Data(#"{"choices":[{"finish_reason":"length","message":{"content":"{"}}]}"#.utf8)
        XCTAssertEqual(try GoogleProviderAdapter().parse(status: 200, data: cut, request: request()).outcome, .incomplete)
    }

    func testErrorsMapBadKeyBillingAndMissingModel() throws {
        let badKey = try json(#"[{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#)
        XCTAssertEqual(GeminiAPI.error(status: 400, root: badKey), .authentication)
        let billing = try json(#"{"error":{"code":429,"message":"Your prepayment credits are depleted.","status":"RESOURCE_EXHAUSTED"}}"#)
        XCTAssertEqual(GeminiAPI.error(status: 429, root: billing), .credits)
        XCTAssertEqual(GeminiAPI.error(status: 404, root: try json(#"{"error":{"status":"NOT_FOUND"}}"#)), .rejected(status: 404))
        XCTAssertNil(GeminiAPI.error(status: 200, root: try json(#"{"choices":[]}"#)))
    }

    func testPricesFollowTheirDates() {
        XCTAssertEqual(GeminiAPI.rates(model: "gemini-4-carbon", at: Date(timeIntervalSince1970: 1_796_083_199))?.input, 2)
        XCTAssertEqual(GeminiAPI.rates(model: "gemini-4-carbon", at: Date(timeIntervalSince1970: 1_796_083_200))?.input, 4)
        XCTAssertEqual(GeminiAPI.rates(model: "models/gemini-4-neon")?.output, 15)
        XCTAssertNil(GeminiAPI.rates(model: "gemini-9-unknown"))
        XCTAssertEqual(AIModels.priceLine(model: "gemini-9-unknown"), "Price not known")
    }

    // MARK: Live model list

    func testCatalogFiltersEachVendorToModelsThatCanWriteARecap() throws {
        let claude = try json(#"{"id":"claude-sonnet-5-6","display_name":"Claude Sonnet 5.6","max_tokens":64000,"capabilities":{"structured_outputs":{"supported":true},"thinking":{"types":{"adaptive":{"supported":true}}},"effort":{"supported":true,"low":{"supported":true},"medium":{"supported":true},"high":{"supported":true},"max":{"supported":false}}}}"#)
        let model = try XCTUnwrap(ModelCatalog.claude(claude))
        XCTAssertEqual(model.name, "Sonnet 5.6")
        XCTAssertEqual(model.efforts, [.low, .medium, .high])
        XCTAssertNil(ModelCatalog.claude(try json(#"{"id":"claude-old-3","capabilities":{"structured_outputs":{"supported":false}}}"#)))
        XCTAssertNotNil(ModelCatalog.openAI(try json(#"{"id":"gpt-6.3-sol"}"#)))
        for skipped in ["gpt-4o", "gpt-6.2-sol-pro", "gpt-realtime-2", "gpt-6.2-sol-2026-11-01", "gpt-image-3", "gpt-6.2-codex"] {
            XCTAssertNil(ModelCatalog.openAI(try json(#"{"id":"\#(skipped)"}"#)), skipped)
        }
        let gemini = try json(#"{"name":"models/gemini-4-xenon","displayName":"Gemini 4 Xenon","outputTokenLimit":65536,"thinking":true,"supportedGenerationMethods":["generateContent","countTokens"]}"#)
        XCTAssertEqual(ModelCatalog.google(gemini)?.id, "gemini-4-xenon")
        XCTAssertNil(ModelCatalog.google(try json(#"{"name":"models/gemini-embedding-2","thinking":false,"supportedGenerationMethods":["embedContent"]}"#)))
        XCTAssertNil(ModelCatalog.google(try json(#"{"name":"models/gemini-4-hydrogen-image","thinking":true,"supportedGenerationMethods":["generateContent"]}"#)))
    }

    func testRefreshKeepsKeyInHeaderAndAFailureKeepsTheOldList() async throws {
        let defaults = try settings()
        let page = Data(#"{"models":[{"name":"models/gemini-4-xenon","displayName":"Gemini 4 Xenon","thinking":true,"supportedGenerationMethods":["generateContent"]}]}"#.utf8)
        let http = AskFakeHTTP([page])
        let models = try await ModelCatalog.refresh(.google, key: "AIzaFixtureKey", defaults: defaults) { try await http.send($0) }
        XCTAssertEqual(models.map(\.id), ["gemini-4-xenon"])
        let requests = await http.requests
        let sent = try XCTUnwrap(requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-goog-api-key"), "AIzaFixtureKey")
        XCTAssertFalse(sent.url!.absoluteString.contains("AIza"))
        XCTAssertEqual(AIModels.vendor(of: "gemini-4-xenon", defaults: defaults), .google)
        XCTAssertEqual(ModelCatalog.title("gemini-4-xenon", vendor: .google, defaults: defaults), "Gemini 4 Xenon")
        let failing = AskFakeHTTP([])
        do { _ = try await ModelCatalog.refresh(.google, key: "AIzaFixtureKey", defaults: defaults) { try await failing.send($0) }; XCTFail("Expected a failure") } catch {}
        XCTAssertEqual(ModelCatalog.fetched(.google, defaults: defaults).map(\.id), ["gemini-4-xenon"], "A failed refresh keeps the list.")
    }

    func testFollowedStepsNeverLandOnAPricierOrUnpricedModel() {
        XCTAssertEqual(AIPreferences.inherited("claude-fable-5-2"), ProcessingProvider.anthropic.defaultModel)
        XCTAssertEqual(AIPreferences.inherited("gpt-6.2-astra"), ProcessingProvider.openai.defaultModel)
        XCTAssertEqual(AIPreferences.inherited("gemini-4-hydrogen"), "gemini-4-hydrogen")
        XCTAssertEqual(AIPreferences.inherited("claude-opus-5-5"), "claude-opus-5-5")
    }

    func testFavoritesToggleAndShortMenus() {
        XCTAssertEqual(ModelCatalog.toggled("gemini-4-neon", in: "claude-opus-5-5"), "claude-opus-5-5,gemini-4-neon")
        XCTAssertEqual(ModelCatalog.toggled("claude-opus-5-5", in: "claude-opus-5-5,gemini-4-neon"), "gemini-4-neon")
        XCTAssertEqual(ModelCatalog.spelled("gpt-6.1-sol"), "GPT-6.1 Sol")
    }

    /// The wand lists only favorites with keys and keeps the Improve With default. No favorites means no built-in list.
    func testWandListsImproveModelThenFavoritesOnly() throws {
        let defaults = try settings()
        let usable = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "gpt-6.2-sol", "gpt-6.2-astra"]
        XCTAssertEqual(AIModels.wand(usable, improve: "claude-opus-5-5", defaults: defaults), ["claude-opus-5-5"])
        XCTAssertTrue(defaults.set("gpt-6.2-sol,gemini-4-neon,claude-opus-5-5,claude-haiku-5-5", forKey: ModelCatalog.favoritesKey))
        XCTAssertEqual(AIModels.wand(usable, improve: "claude-opus-5-5", defaults: defaults),
                       ["claude-opus-5-5", "gpt-6.2-sol", "claude-haiku-5-5"])
        XCTAssertEqual(AIModels.wand(usable, improve: "gemini-4-neon", defaults: defaults),
                       ["gpt-6.2-sol", "claude-opus-5-5", "claude-haiku-5-5"])
    }

    // MARK: GEM2: questions and related links on Gemini

    /// Gemini works for questions and links, keeps the key out of the URL and returns the required thought signatures
    /// on a tool round.
    func testQuestionsRunOnGeminiWithToolRoundsReplayedWhole() throws {
        let defaults = try settings()
        XCTAssertTrue(AIPreferences.setAskModel("gemini-4-neon", defaults: defaults))
        XCTAssertEqual(AIPreferences.askVendor(defaults), .google)
        XCTAssertTrue(AIPreferences.setModel("gemini-4-neon", for: .links, defaults: defaults))
        XCTAssertEqual(AIPreferences.askable("gemini-4-hydrogen", defaults), "gemini-4-hydrogen")

        var input = AskWireRequest(model: "gemini-4-neon", instructions: "Answer from Recap.", input: "What did Dana say?")
        input.provider = .google; input.effort = .max
        let modelTurn = Data(#"{"role":"model","parts":[{"functionCall":{"id":"f1","name":"search","args":{"query":"Dana"}},"thoughtSignature":"sig-1"}]}"#.utf8)
        let tool = ProviderToolDefinition(name: "search", description: "Search Recap", parameters: .object(["type": .string("object")]))
        let wire = try GeminiAskAdapter().request(for: input, round: .init(tools: [tool], serverTools: [], priorTurns: [
            .init(rawOutputs: [modelTurn], outputs: [.init(callID: "f1", output: "Dana said hello")])]), key: "AIzaFixtureKey")
        XCTAssertEqual(wire.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-neon:generateContent")
        XCTAssertEqual(wire.value(forHTTPHeaderField: "x-goog-api-key"), "AIzaFixtureKey")
        XCTAssertNil(wire.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.map { $0["role"] as? String }, ["user", "model", "user"])
        let replayed = try XCTUnwrap((contents[1]["parts"] as? [[String: Any]])?.first)
        XCTAssertEqual(replayed["thoughtSignature"] as? String, "sig-1", "The model turn goes back as Google sent it.")
        let answer = try XCTUnwrap(((contents[2]["parts"] as? [[String: Any]])?.first)?["functionResponse"] as? [String: Any])
        XCTAssertEqual(answer["id"] as? String, "f1"); XCTAssertEqual(answer["name"] as? String, "search")
        XCTAssertEqual(((body["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String, "high")
        XCTAssertNil(body["toolConfig"], "Google Search is only on the web search request.")

        let reply = Data(#"{"responseId":"r1","candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"text":"thinking","thought":true},{"text":"Dana said hello."},{"functionCall":{"id":"f2","name":"open","args":{"id":3}},"thoughtSignature":"sig-2"}]}}],"usageMetadata":{"promptTokenCount":1000,"candidatesTokenCount":100,"thoughtsTokenCount":200}}"#.utf8)
        let round = try GeminiAskAdapter().parseToolRound(status: 200, data: reply, request: input)
        XCTAssertEqual(round.text, "Dana said hello.", "Thought summaries are not the answer.")
        XCTAssertEqual(round.calls, [.init(callID: "f2", name: "open", arguments: #"{"id":3}"#)])
        XCTAssertEqual(round.usage.outputTokens, 300)
        XCTAssertTrue(String(decoding: try XCTUnwrap(round.rawOutputs.first), as: UTF8.self).contains("sig-2"))
        let blocked = Data(#"{"candidates":[{"finishReason":"SAFETY","content":{"role":"model","parts":[]}}]}"#.utf8)
        XCTAssertThrowsError(try GeminiAskAdapter().parseToolRound(status: 200, data: blocked, request: input))
    }

    /// Catches: a Gemini links reply saving a page Google Search never returned, or a redirect shown as the link.
    func testRelatedLinksOnGeminiKeepOnlyPagesGoogleSearchFound() async throws {
        let body = try RelatedLinks.geminiBody(model: "gemini-4-hydrogen", effort: .low, recap: "Title: Deck plans")
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let tools = try XCTUnwrap(root["tools"] as? [[String: Any]])
        XCTAssertNotNil(tools.first?["googleSearch"])
        XCTAssertEqual(((tools.last?["functionDeclarations"] as? [[String: Any]])?.first)?["name"] as? String, "save_links")
        XCTAssertEqual((root["toolConfig"] as? [String: Any])?["includeServerSideToolInvocations"] as? Bool, true)

        let redirect = "https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc"
        let reply = try json(#"""
            {"candidates":[{"finishReason":"STOP","groundingMetadata":{"webSearchQueries":["trex decking"],
             "groundingChunks":[{"web":{"uri":"\#(redirect)","title":"trex.com"}}]},
             "content":{"role":"model","parts":[{"functionCall":{"id":"s1","name":"save_links","args":{"links":[
              {"kind":"web","title":"Trex decking","why":"The boards they picked","url":"\#(redirect)","maps_query":"","anchor":"","detail":false},
              {"kind":"web","title":"Made up","why":"Never searched","url":"https://invented.example/page","maps_query":"","anchor":"","detail":false}]}}}]}}],
             "usageMetadata":{"promptTokenCount":1000,"candidatesTokenCount":100}}
            """#)
        var asked: [URLRequest] = []
        let pages = await GeminiNative.resolve(GeminiNative.pages(reply).map(\.uri)) { request in
            asked.append(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://www.trex.com/products/"])!)
        }
        XCTAssertEqual(asked.map { $0.url?.host }, ["vertexaisearch.cloud.google.com"], "Only Google is asked; the page itself is never fetched.")
        XCTAssertNil(asked.first?.value(forHTTPHeaderField: "x-goog-api-key"))
        let found = try XCTUnwrap(RelatedLinks.parseGemini(reply, pages: pages))
        XCTAssertEqual(found.map(\.url), ["https://www.trex.com/products/"], "The redirect is shown as its page; an unsearched page is dropped.")
        // $1.50/M in + $7.50/M out, plus one $0.014 search query.
        let usage = GeminiNative.usage(reply)
        XCTAssertEqual(GeminiNative.cost(reply, model: "gemini-4-hydrogen", usage: usage, at: Date(timeIntervalSince1970: 1_790_000_000)).microUSD, 1500 + 750 + 14_000)
        XCTAssertNil(RelatedLinks.parseGemini(try json(#"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"role":"model","parts":[]}}]}"#), pages: [:]))
    }
}

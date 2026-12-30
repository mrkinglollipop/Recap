import XCTest
import GRDB
@testable import Recap

final class ClaudeAskTests: XCTestCase {
    func input() -> AskWireRequest { .init(model: ClaudeAPI.models[0], instructions: "Use local tools", input: "Find fixture", provider: .anthropic, effort: .high) }
    func testMessagesToolsRoundTripAndThinkingReplay() throws {
        let adapter = AskProviderAdapter(provider: .anthropic), input = input()
        let raw = ClaudeProviderTests.response("tool_use", content: [
            ["type": "thinking", "thinking": "fixture", "signature": "signed-fixture"],
            ["type": "tool_use", "id": "tool1", "name": "read", "input": AskToolFixture.read]])
        let result = try adapter.parseToolRound(status: 200, data: raw, request: input)
        XCTAssertEqual(result.calls.count, 1); XCTAssertEqual(result.calls[0].callID, "tool1")
        XCTAssertFalse(result.incomplete)
        let wire = try adapter.request(for: input, round: .init(tools: AskTools.cloudDefinitions, serverTools: [], priorTurns: [.init(rawOutputs: result.rawOutputs, outputs: [.init(callID: "tool1", output: "fixture evidence")])]), key: "fixture", streaming: true)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: wire.httpBody!) as? [String: Any])
        XCTAssertNotNil(wire.httpBody?.range(of: result.rawOutputs[0]))
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["max_tokens"] as? Int, 128000)
        XCTAssertEqual((body["output_config"] as? [String: String])?["effort"], "high")
        XCTAssertEqual((body["tool_choice"] as? [String: String])?["type"], "auto")
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        // Claude rejects a request with more than 20 strict tools (Ask once sent 81 and failed every question).
        let strict = Set(tools.filter { $0["strict"] as? Bool == true }.compactMap { $0["name"] as? String })
        XCTAssertLessThanOrEqual(strict.count, AskTools.maxStrictTools)
        XCTAssertEqual(AskTools.maxStrictTools, 20)
        XCTAssertEqual(strict, AskTools.strictTools)
        XCTAssertTrue(AskTools.strictTools.isSubset(of: Set(AskTools.cloudDefinitions.map(\.name))))
        // Audit 2 #19: no hosted web tool on a request that holds Recap's data; Ask's own web_search instead.
        XCTAssertEqual(tools.count, AskTools.cloudDefinitions.count)
        XCTAssertFalse(tools.contains { ($0["type"] as? String)?.hasPrefix("web_") == true })
        XCTAssertTrue(strict.contains(AskWebSearch.name))
        let search = try adapter.request(for: input, round: .init(tools: [], serverTools: AskServerTools.web(model: input.model), priorTurns: []), key: "fixture", streaming: false)
        let searchTools = try XCTUnwrap(try JSONSerialization.jsonObject(with: search.httpBody!) as? [String: Any])["tools"] as? [[String: Any]]
        XCTAssertEqual(searchTools?.first { $0["type"] as? String == "web_search_20260209" }?["max_uses"] as? Int, AskWebSearch.maxSearches)
        XCTAssertTrue(searchTools?.contains { $0["type"] as? String == "web_fetch_20260209" } == true)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 3)
        let assistant = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(assistant[0]["signature"] as? String, "signed-fixture")
        XCTAssertEqual((messages[2]["content"] as? [[String: Any]])?[0]["tool_use_id"] as? String, "tool1")
        let latest = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
        XCTAssertEqual((latest.last?["cache_control"] as? [String:String])?["type"], "ephemeral")
        func breakpoints(_ value: Any) -> Int {
            if let dictionary=value as? [String:Any] { return (dictionary["cache_control"] == nil ? 0 : 1) + dictionary.values.reduce(0) { $0 + breakpoints($1) } }
            if let array=value as? [Any] { return array.reduce(0) { $0 + breakpoints($1) } }
            return 0
        }
        XCTAssertLessThanOrEqual(breakpoints(body),4)
    }
    func testEveryPickerModelUsesItsDeclaredOutputMaximum() throws {
        for model in ClaudeAPI.models {
            var request = input(); request.model = model
            let wire = try AskProviderAdapter(provider: .anthropic).request(for: request, round: .init(tools: [], serverTools: [], priorTurns: []), key: "fixture", streaming: true)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
            XCTAssertEqual(body["max_tokens"] as? Int, ClaudeAPI.maxOutputTokens[model])
        }
        XCTAssertEqual(Set(ClaudeAPI.maxOutputTokens.keys), Set(ClaudeAPI.models))
        var limited = input()
        limited.snapshot = ProviderModel(id: limited.model, name: "64K fixture", supportedParameters: [],
            price: .init(prompt: nil, completion: nil, cached: nil, fetchedAt: Date(timeIntervalSince1970: 0)), contextLength: 64_000)
        let limitedWire = try AskProviderAdapter(provider: .anthropic).request(for: limited, round: .init(tools: [], serverTools: [], priorTurns: []), key: "fixture", streaming: true)
        let limitedBody = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(limitedWire.httpBody)) as? [String: Any])
        XCTAssertEqual(limitedBody["max_tokens"] as? Int, 64_000)
    }
    func testThinkingBindingRecoveryUsesRequiredBetaControl() throws {
        let wire = try AskProviderAdapter(provider: .anthropic).request(for: input(), round: .init(tools: [], serverTools: [], priorTurns: []), key: "fixture", streaming: true, dropMismatchedThinking: true)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
        let thinking = try XCTUnwrap(body["thinking"] as? [String: Any])
        XCTAssertEqual((thinking["block_binding"] as? [String: String])?["prefix_mismatch_behavior"], "drop_block")
        XCTAssertEqual(thinking["type"] as? String, "adaptive")
        let betas = Set((wire.value(forHTTPHeaderField: "anthropic-beta") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        XCTAssertTrue(betas.contains("thinking-binding-controls-2026-08-01"))
        if body["fallbacks"] != nil { XCTAssertTrue(betas.contains(ClaudeAPI.fallbackBeta)) }
    }
    func testCondensedHistoryDropsThinkingButKeepsEvidenceBlocks() throws {
        let raw = try JSONSerialization.data(withJSONObject: ["role":"assistant", "content":[
            ["type":"thinking", "thinking":"private", "signature":"bound"],
            ["type":"redacted_thinking", "data":"opaque"],
            ["type":"tool_use", "id":"read-1", "name":"read", "input":["page":1]],
            ["type":"text", "text":"continuing"]]])
        let stripped = try AskProviderAdapter.droppingThinking(from: raw)
        let message = try XCTUnwrap(try JSONSerialization.jsonObject(with: stripped) as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.compactMap { $0["type"] as? String }, ["tool_use", "text"])
    }
    func testCacheBreakpointStaysOnNewestUserMessage() throws {
        let assistant = try JSONSerialization.data(withJSONObject: ["role":"assistant","content":[["type":"thinking","thinking":"still working","signature":"signed"]]])
        let wire = try AskProviderAdapter(provider:.anthropic).request(for:input(),round:.init(tools:[],serverTools:[],priorTurns:[.init(rawOutputs:[assistant],outputs:[])]),key:"fixture",streaming:false)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:wire.httpBody!) as? [String:Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String:Any]])
        let user = try XCTUnwrap(messages[0]["content"] as? [[String:Any]])
        let replayedAssistant = try XCTUnwrap(messages[1]["content"] as? [[String:Any]])
        XCTAssertEqual((user.last?["cache_control"] as? [String:String])?["type"],"ephemeral")
        XCTAssertNil(replayedAssistant.last?["cache_control"])
    }
    func testRealToolLoopUsesClaudeAndStoresAccountCost() async throws {
        let fixture = try AskToolFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let http = AskFakeHTTP([
            ClaudeProviderTests.response("tool_use", content: [["type": "tool_use", "id": "tool1", "name": "read", "input": AskToolFixture.read]]),
            ClaudeProviderTests.response(content: [["type": "text", "text": "Read fixture [s1]"]])])
        let loop = AskToolLoop(database: fixture.database, asks: fixture.asks, tools: fixture.tools, http: http, keys: ClaudeFixtureKeys(), defaults: defaults)
        let outcome = await loop.run(exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, request: input())
        guard case .answered = outcome.state else { return XCTFail("Expected Claude tool loop answer") }
        try fixture.service(http).apply(outcome, exchange: fixture.exchange, engine: "cloud")
        XCTAssertTrue(outcome.text.contains("Read fixture"))
        let requests = await http.all()
        XCTAssertEqual(requests.count, 2); XCTAssertEqual(requests[0].url?.host, "api.anthropic.com")
        try fixture.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT account_id FROM ask_attempt ORDER BY id"), ["1", "1"])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(cost_microusd) FROM ask_attempt"), 2180)
        }
    }
    func testSSEParsesSplitUTF8ToolArgumentsAndFinalUsage() throws {
        let events: [[String: Any]] = [
            ["type":"message_start", "message":["id":"msg_fixture", "role":"assistant", "model":ClaudeAPI.models[0], "usage":["input_tokens":100,"cache_read_input_tokens":200]]],
            ["type":"content_block_start","index":0,"content_block":["type":"text","text":""]],
            ["type":"content_block_delta","index":0,"delta":["type":"text_delta","text":"Hello 🐙"]],
            ["type":"content_block_stop","index":0],
            ["type":"content_block_start","index":1,"content_block":["type":"tool_use","id":"tool1","name":"read","input":[:]]],
            ["type":"content_block_delta","index":1,"delta":["type":"input_json_delta","partial_json":"{\"id\":"]],
            ["type":"content_block_delta","index":1,"delta":["type":"input_json_delta","partial_json":"\"1\"}"]],
            ["type":"content_block_stop","index":1],
            ["type":"message_delta","delta":["stop_reason":"tool_use"],"usage":["output_tokens":20]],
            ["type":"message_stop"]]
        var bytes = Data()
        for event in events { bytes.append(Data("data: ".utf8)); bytes.append(try JSONSerialization.data(withJSONObject:event)); bytes.append(Data("\n\n".utf8)) }
        var decoder = AskSSEDecoder(), stream = AskResponseStream()
        for byte in bytes { for payload in try decoder.append(Data([byte])) { try stream.accept(payload) } }
        XCTAssertEqual(stream.text, "Hello 🐙"); XCTAssertTrue(stream.terminal)
        let result = try AskProviderAdapter(provider:.anthropic).parseToolRound(status:200,data:XCTUnwrap(stream.response),request:input())
        XCTAssertEqual(result.calls.first?.arguments, #"{"id":"1"}"#)
        XCTAssertEqual(result.usage.cachedTokens,200); XCTAssertEqual(result.usage.outputTokens,20)
    }
    func testTruncatedToolArgumentsNeverRunAndRefusalNeverBecomesAnAnswer() throws {
        let adapter = AskProviderAdapter(provider:.anthropic)
        let partial = try adapter.parseToolRound(status:200,data:ClaudeProviderTests.response("max_tokens",content:[["type":"tool_use","id":"tool1","name":"read","input":[:]]]),request:input())
        XCTAssertTrue(partial.incomplete); XCTAssertTrue(partial.calls.isEmpty)
        XCTAssertThrowsError(try adapter.parseToolRound(status:200,data:ClaudeProviderTests.response("refusal"),request:input()))
    }
    func testLongSyntheticLectureReplayPairsEveryToolAndDropsEmptyText() throws {
        let lecture = (0..<(90 * 60 / 5)).map { "Synthetic minute \($0 / 12), passage \($0): lesson and example." }.joined(separator: "\n")
        var turns: [ProviderToolTurn] = []
        for page in 0..<4 {
            let raw = ClaudeProviderTests.response("tool_use", content: [
                ["type":"text", "text":""],
                ["type":"tool_use", "id":"page-\(page)", "name":"read", "input":["page":"\(page)"]]])
            let parsed = try AskProviderAdapter(provider:.anthropic).parseToolRound(status:200,data:raw,request:input())
            turns.append(.init(rawOutputs:parsed.rawOutputs,outputs:[.init(callID:"page-\(page)",output:lecture)]))
        }
        let pause = ClaudeProviderTests.response("pause_turn", content:[
            ["type":"server_tool_use", "id":"web-1", "name":"web_search", "input":["query":"synthetic lecture context"]],
            ["type":"web_search_tool_result", "tool_use_id":"web-1", "content":[]]])
        let parsedPause = try AskProviderAdapter(provider:.anthropic).parseToolRound(status:200,data:pause,request:input())
        turns.append(.init(rawOutputs:parsedPause.rawOutputs,outputs:[]))
        let wire = try AskProviderAdapter(provider:.anthropic).request(for:input(),round:.init(tools:AskTools.definitions,serverTools:[],priorTurns:turns),key:"fixture",streaming:true)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:wire.httpBody!) as? [String:Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String:Any]])
        var toolUses = Set<String>(), results = Set<String>(), emptyText = 0
        for message in messages {
            for block in message["content"] as? [[String:Any]] ?? [] {
                if block["type"] as? String == "tool_use", let id = block["id"] as? String { toolUses.insert(id) }
                if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String { results.insert(id) }
                if block["type"] as? String == "text", (block["text"] as? String ?? "").isEmpty { emptyText += 1 }
            }
        }
        XCTAssertEqual(toolUses, results); XCTAssertEqual(emptyText, 0)
        XCTAssertTrue(messages.contains { message in (message["content"] as? [[String:Any]])?.contains { $0["type"] as? String == "web_search_tool_result" } == true })
    }
    func testPagedRoundsKeepEveryEarlierMessageByteStableExceptCacheMarkers() throws {
        let adapter = AskProviderAdapter(provider: .anthropic), request = input()
        var turns: [ProviderToolTurn] = [], requests: [[[String: Any]]] = []
        for page in 1...3 {
            let raw = ClaudeProviderTests.response("tool_use", content: [
                ["type":"thinking", "thinking":"page \(page)", "signature":"signature-\(page)"],
                ["type":"tool_use", "id":"page-\(page)", "name":"read", "input":["page":page]]])
            let parsed = try adapter.parseToolRound(status: 200, data: raw, request: request)
            turns.append(.init(rawOutputs: parsed.rawOutputs, outputs: [.init(callID: "page-\(page)", output: "Synthetic lecture page \(page)")]))
            let wire = try adapter.request(for: request, round: .init(tools: AskTools.definitions, serverTools: [], priorTurns: turns), key: "fixture", streaming: true)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
            requests.append(try XCTUnwrap(body["messages"] as? [[String: Any]]))
        }
        func withoutCacheControl(_ value: Any) throws -> Data {
            func clean(_ value: Any) -> Any {
                if let dictionary = value as? [String: Any] {
                    return dictionary.filter { $0.key != "cache_control" }.mapValues(clean)
                }
                if let array = value as? [Any] { return array.map(clean) }
                return value
            }
            return try JSONSerialization.data(withJSONObject: clean(value), options: [.sortedKeys])
        }
        for round in 0..<(requests.count - 1) {
            for index in requests[round].indices {
                XCTAssertEqual(try withoutCacheControl(requests[round][index]), try withoutCacheControl(requests[round + 1][index]))
            }
        }
    }
    func testFallbackResponseIsReplayedWithoutDroppingSignedPrefix() throws {
        let content: [[String: Any]] = [
            ["type":"thinking", "thinking":"bound", "signature":"signed-prefix"],
            ["type":"tool_use", "id":"old-call", "name":"read", "input":["page":1]],
            ["type":"fallback", "from":["model":"claude-opus-5-5"], "to":["model":"claude-opus-4-8"]],
            ["type":"text", "text":"continued"]]
        let parsed = try AskProviderAdapter(provider: .anthropic).parseToolRound(status: 200, data: ClaudeProviderTests.response("end_turn", content: content), request: input())
        let message = try JSONDecoder().decode(ProviderJSON.self, from: XCTUnwrap(parsed.rawOutputs.first))
        XCTAssertEqual(message["content"]?.array?.compactMap { $0["type"]?.string }, ["thinking", "tool_use", "fallback", "text"])
    }
}

actor ClaudeStatusHTTP: AskHTTP {
    var responses: [(Data,Int)]
    var requests: [URLRequest] = []
    init(_ responses:[(Data,Int)]) { self.responses=responses }
    func send(_ request:URLRequest) async throws -> (Data,HTTPURLResponse) {
        requests.append(request)
        guard !responses.isEmpty else { throw ProviderError.transport }
        let (data,status)=responses.removeFirst()
        return (data,HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:[:])!)
    }
    func all()->[URLRequest] { requests }
}

extension ClaudeAskTests {
    func testClaudeErrorDetailIsStoredOnAskAttempt() async throws {
        let fixture = try AskToolFixture(), defaults = try AccountSettings(database:fixture.database)
        let error = Data(#"{"error":{"type":"invalid_request_error","message":"prompt is too long for this model"}}"#.utf8)
        let http = ClaudeStatusHTTP([(error,400)])
        let loop = AskToolLoop(database:fixture.database,asks:fixture.asks,tools:fixture.tools,http:http,keys:ClaudeFixtureKeys(),defaults:defaults)
        let result = await loop.run(exchangeID:fixture.exchange.id,exchangeUID:fixture.exchange.uid,request:input())
        guard case .failed = result.state else { return XCTFail("Expected provider failure") }
        let detail = try fixture.read { try String.fetchOne($0,sql:"SELECT error_detail FROM ask_attempt ORDER BY id DESC LIMIT 1") }
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(XCTUnwrap(detail).utf8)) as? [String:String])
        XCTAssertEqual(fields["type"],"invalid_request_error"); XCTAssertEqual(fields["message"],"prompt is too long for this model")
    }
    func testPermissionFailureTriesSavedClaudeKeysBeforeAskBackup() async throws {
        let fixture = try AskToolFixture(), defaults = try AccountSettings(database: fixture.database)
        defaults.set(true, forKey: ClaudeAccounts.fallbackKey)
        let keys = ClaudeFixtureKeys()
        let http = ClaudeStatusHTTP([
            (Data(#"{"error":{"type":"permission_error"}}"#.utf8), 403),
            (ClaudeProviderTests.response(content: [["type": "text", "text": "Done"]]), 200)
        ])
        let loop = AskToolLoop(database: fixture.database, asks: fixture.asks, tools: fixture.tools,
                               http: http, keys: keys, defaults: defaults)
        let outcome = await loop.run(exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, request: input())
        guard case .answered = outcome.state else { return XCTFail("Ask must try the remaining Claude key") }
        let requests = await http.all()
        XCTAssertEqual(requests.map { $0.url?.host }, ["api.anthropic.com", "api.anthropic.com"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-one", "fixture-two"])
        XCTAssertEqual(ClaudeAccounts(defaults: defaults, keys: keys).status("1"), .keyRejected)
    }

    func testAskSwitchingOffDoesNotSpendOnBackupWithUntriedKeys() async throws {
        let fixture = try AskToolFixture(), defaults = try AccountSettings(database: fixture.database)
        defaults.set(true, forKey: ClaudeAccounts.fallbackKey)
        defaults.set(false, forKey: ClaudeAccounts.switchKey)
        let http = ClaudeStatusHTTP([(Data(#"{"error":{"type":"authentication_error"}}"#.utf8), 401)])
        let loop = AskToolLoop(database: fixture.database, asks: fixture.asks, tools: fixture.tools,
                               http: http, keys: ClaudeFixtureKeys(), defaults: defaults)
        let outcome = await loop.run(exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, request: input())
        guard case .failed(.authentication) = outcome.state else { return XCTFail("Preserve the original Claude error") }
        let requests = await http.all()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.host, "api.anthropic.com")
    }

    func testBillingSwitchesWithinAskAndClosesEachAttemptWithItsAccount() async throws {
        let fixture=try AskToolFixture(),defaults=try AccountSettings(database:fixture.database)
        let http=ClaudeStatusHTTP([(Data(#"{"error":{"type":"billing_error"}}"#.utf8),402),(ClaudeProviderTests.response(content:[["type":"text","text":"Done"]]),200)])
        let loop=AskToolLoop(database:fixture.database,asks:fixture.asks,tools:fixture.tools,http:http,keys:ClaudeFixtureKeys(),defaults:defaults)
        let outcome=await loop.run(exchangeID:fixture.exchange.id,exchangeUID:fixture.exchange.uid,request:input())
        guard case .answered=outcome.state else { return XCTFail("Ask must retry on the other Claude account") }
        try fixture.service(AskFakeHTTP()).apply(outcome,exchange:fixture.exchange,engine:"cloud")
        XCTAssertEqual(ClaudeAccounts(defaults:defaults,keys:ClaudeFixtureKeys()).active,"2")
        let requests=await http.all();XCTAssertEqual(requests.count,2)
        XCTAssertEqual(requests.map{$0.value(forHTTPHeaderField:"x-api-key")},["fixture-one","fixture-two"])
        try fixture.read{db in
            XCTAssertEqual(try String.fetchAll(db,sql:"SELECT account_id FROM ask_attempt ORDER BY id"),["1","2"])
            XCTAssertEqual(try String.fetchAll(db,sql:"SELECT outcome FROM ask_attempt ORDER BY id"),["error","ok"])
        }
    }
    func testLegacyResponseReplayIsBytePreservedByTheProviderRouter() throws {
        let raw=Data(#"{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Already said this"}]}"#.utf8)
        let prior=ProviderToolTurn(rawOutputs:[raw],outputs:[])
        let input=AskWireRequest(model:"x-ai/grok-4.7",instructions:"fixture",input:"fixture")
        let wire=try AskProviderAdapter(provider:.openrouter).request(for:input,round:.init(tools:AskTools.definitions,serverTools:[],priorTurns:[prior]),key:"fixture",streaming:true)
        XCTAssertNotNil(wire.httpBody?.range(of:raw))
    }
    func testXAIRemainsAnAskAlternativeOnItsOwnResponsesEndpoint() throws {
        let input=AskWireRequest(model:"grok-4.7",instructions:"fixture",input:"fixture",provider:.xai)
        let wire=try AskProviderAdapter(provider:.xai).request(for:input,round:.init(tools:AskTools.definitions,serverTools:[],priorTurns:[]),key:"fixture",streaming:true)
        XCTAssertEqual(wire.url?.absoluteString,"https://api.x.ai/v1/responses")
        let body=try JSONDecoder().decode(ProviderJSON.self,from:XCTUnwrap(wire.httpBody))
        XCTAssertNil(body["provider"]);XCTAssertEqual(body["stream"],.bool(true))
        XCTAssertFalse(body["tools"]?.array?.contains{$0["type"]?.string=="web_search"} == true)
        let search=try AskProviderAdapter(provider:.xai).request(for:input,round:.init(tools:[],serverTools:AskServerTools.web(model:input.model),priorTurns:[]),key:"fixture",streaming:false)
        let searchBody=try JSONDecoder().decode(ProviderJSON.self,from:XCTUnwrap(search.httpBody))
        XCTAssertTrue(searchBody["tools"]?.array?.contains{$0["type"]?.string=="web_search"} == true)
        let round=try AskProviderAdapter(provider:.xai).parseToolRound(status:200,data:xai("Done"),request:input)
        XCTAssertEqual(round.text,"Done");XCTAssertEqual(round.cost.source,.provider)
    }
    func testServerToolPauseContinuesWithinTheExistingToolLoop() async throws {
        let fixture=try AskToolFixture(),defaults=try AccountSettings(database:fixture.database)
        let http=AskFakeHTTP([ClaudeProviderTests.response("pause_turn",content:[["type":"text","text":"Searching"]]),ClaudeProviderTests.response(content:[["type":"text","text":"Found it"]])])
        let loop=AskToolLoop(database:fixture.database,asks:fixture.asks,tools:fixture.tools,http:http,keys:ClaudeFixtureKeys(),defaults:defaults)
        let outcome=await loop.run(exchangeID:fixture.exchange.id,exchangeUID:fixture.exchange.uid,request:input())
        guard case .answered=outcome.state else {return XCTFail("Server tools must resume")}
        let requests=await http.all();XCTAssertEqual(requests.count,2)
        XCTAssertTrue(outcome.text.contains("Found it"))
    }
    /// Audit 2 #19 review: a paused hosted search continues by replaying its turn, like the main loop.
    func testPausedWebSearchContinuesBeforeReturningResults() async throws {
        let fixture=try AskToolFixture(),defaults=try AccountSettings(database:fixture.database)
        let call=ClaudeProviderTests.response("tool_use",content:[["type":"tool_use","id":"w1","name":"web_search","input":["query":"Cedar Point opening hours"]]])
        let paused=ClaudeProviderTests.response("pause_turn",content:[["type":"text","text":"Let me search"],["type":"server_tool_use","id":"srv1","name":"web_search","input":["query":"Cedar Point opening hours"]]])
        let resumed=ClaudeProviderTests.response(content:[["type":"text","text":"Opens at 10"]])
        let http=AskFakeHTTP([call,paused,resumed,ClaudeProviderTests.response(content:[["type":"text","text":"Done"]])])
        let loop=AskToolLoop(database:fixture.database,asks:fixture.asks,tools:fixture.tools,http:http,keys:ClaudeFixtureKeys(),defaults:defaults)
        let outcome=await loop.run(exchangeID:fixture.exchange.id,exchangeUID:fixture.exchange.uid,request:input())
        guard case .answered=outcome.state else {return XCTFail("Ask should answer")}
        // The loop hands its last attempt back open; applying the answer closes it, as AskService does in the app.
        try fixture.service(http).apply(outcome,exchange:fixture.exchange,engine:"cloud")
        let bodies=await http.all().map{String(decoding:$0.httpBody ?? Data(),as:UTF8.self)}
        XCTAssertEqual(bodies.count,4)
        XCTAssertTrue(bodies[2].contains("srv1"),"The paused search turn is replayed")
        XCTAssertTrue(bodies[2].contains("web_search_20260209"))
        XCTAssertTrue(bodies[3].contains("Let me search")&&bodies[3].contains("Opens at 10"),"The tool result holds the resumed search")
        XCTAssertEqual(try fixture.read{try Int.fetchOne($0,sql:"SELECT COUNT(*) FROM ask_attempt")},4)
        XCTAssertEqual(try fixture.read{try Int.fetchOne($0,sql:"SELECT COUNT(*) FROM ask_attempt WHERE account_id IS NULL")},0,"Search attempts count toward the Claude account")
    }
}

extension ClaudeAskTests {
    func testAskRateLimitRetriesTheSameAccount() async throws {
        let fixture=try AskToolFixture(),defaults=try AccountSettings(database:fixture.database)
        let http=ClaudeStatusHTTP([(Data(#"{"error":{"type":"rate_limit_error"}}"#.utf8),429),(ClaudeProviderTests.response(content:[["type":"text","text":"Done"]]),200)])
        let loop=AskToolLoop(database:fixture.database,asks:fixture.asks,tools:fixture.tools,http:http,keys:ClaudeFixtureKeys(),defaults:defaults)
        let outcome=await loop.run(exchangeID:fixture.exchange.id,exchangeUID:fixture.exchange.uid,request:input())
        guard case .answered=outcome.state else {return XCTFail("Rate limit should retry")}
        let requests=await http.all();XCTAssertEqual(requests.count,2)
        XCTAssertEqual(requests.map{$0.value(forHTTPHeaderField:"x-api-key")},["fixture-one","fixture-one"])
        XCTAssertEqual(ClaudeAccounts(defaults:defaults,keys:ClaudeFixtureKeys()).active,"1")
    }
    func testPDFIsSentAndUnsupportedBinaryAttachmentIsNeverSilentlyDropped() throws {
        var input=input();input.attachments=[.init(name:"fixture.pdf",mimeType:"application/pdf",bytes:Data([0,1,2]))]
        let adapter=AskProviderAdapter(provider:.anthropic)
        let wire=try adapter.request(for:input,round:.init(tools:[],serverTools:[],priorTurns:[]),key:"fixture",streaming:true)
        let body=try JSONDecoder().decode(ProviderJSON.self,from:XCTUnwrap(wire.httpBody))
        let block=body["messages"]?.array?.first?["content"]?.array?.last
        XCTAssertEqual(block?["type"]?.string,"document")
        XCTAssertEqual(block?["source"]?["media_type"]?.string,"application/pdf")
        input.attachments=[.init(name:"fixture.bin",mimeType:"application/octet-stream",bytes:Data([255,254]))]
        XCTAssertThrowsError(try adapter.request(for:input,round:.init(tools:[],serverTools:[],priorTurns:[]),key:"fixture",streaming:true)) {XCTAssertEqual($0 as? ProviderError,.unsupportedAttachment)}
    }
}

final class AskPlainErrorTests: XCTestCase {
    func exchange(_ type: String, _ message: String) throws -> AskStore.Exchange {
        let detail = String(decoding: try JSONSerialization.data(withJSONObject: ["type": type, "message": message, "request_id": "req"]), as: UTF8.self)
        return .init(id: 1, uid: "u", threadID: 1, scopeKind: "all", scopeStart: nil, scopeEnd: nil, scopeTopicID: nil, scopePersonID: nil,
                     scopeLabel: "", question: "q", answer: "", state: "failed", engine: "cloud", sentLines: 0, askedAt: 0, answeredAt: nil,
                     sources: [], errorDetail: detail)
    }
    func testARejectedKeyNamesTheProviderThatActuallyReceivedTheQuestion() async throws {
        for (provider, name, host) in [(ProcessingProvider.openai, "OpenAI", "api.openai.com"),
                                      (.google, "Gemini", "generativelanguage.googleapis.com")] {
            let fixture = try AskToolFixture(), defaults = try AccountSettings(database: fixture.database)
            let keys = OpenAIFixtureKeys()
            _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: provider).add(name: "Fixture", key: "fixture", status: .working)
            AIPreferences.setAskModel(provider.defaultModel, defaults: defaults)
            let error = Data(#"{"error":{"message":"Key rejected","type":"invalid_request_error"}}"#.utf8)
            let http = ClaudeStatusHTTP([(error, 401)])
            let service = AskService(database: fixture.database, asks: fixture.asks, http: http, keys: keys, defaults: defaults)
            guard case .failed(.authentication) = await service.run(fixture.exchange, question: "Tell me", scope: .everything) else {
                return XCTFail("Expected a rejected key from \(name)")
            }
            let requests = await http.all()
            XCTAssertEqual(requests.map { $0.url?.host }, [host])
            // The failed question keeps its own vendor even if the settings change after it.
            AIPreferences.setAskModel("claude-opus-5-5", defaults: defaults)
            let exchange = try XCTUnwrap(fixture.asks.exchanges(threadID: fixture.exchange.threadID).first)
            XCTAssertTrue(exchange.plainError?.contains(name) == true, exchange.plainError ?? "No error shown")
            XCTAssertFalse(exchange.plainError?.contains("Claude") == true)
        }
    }

    func testProviderErrorsReadPlainly() throws {
        let strict = try exchange("invalid_request_error", "Too many strict tools (81). The maximum number of strict tools supported is 20.")
        XCTAssertEqual(strict.plainError, "Recap sent a request Claude couldn't accept. This is a Recap problem, not your question.")
        XCTAssertFalse(strict.plainError!.contains("strict"))
        XCTAssertEqual(try exchange("overloaded_error", "Overloaded").plainError, "Claude is busy right now. Try again in a minute.")
        XCTAssertEqual(try exchange("invalid_request_error", "prompt is too long: 1200000 tokens").plainError,
                       "This question needs more than Claude can read at once. Ask about a shorter span.")
        XCTAssertNil(try exchange("refusal", "").plainError)
    }
}

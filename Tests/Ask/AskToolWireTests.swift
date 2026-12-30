import XCTest
@testable import Recap

final class AskToolWireTests: XCTestCase {
    static let server = #"{ "type":"web_search_call", "id":"ws_1","status":"completed","action":{"query":"test"} }"#
    static let function = #"{"type":"function_call", "call_id":"c1","name":"read","arguments":"{\"what\":\"conversation\",\"id\":\"1\",\"parts\":[],\"page\":\"\"}"}"#
    static let reasoning = #"{"type":"reasoning","encrypted_content":"KEEP\/\u0041"}"#
    func testResponsesToolsAndReplayWithURLProtocol() async throws {
        let data = AskToolFixture.response(calls: [], extra: [Self.server, Self.function, Self.reasoning])
        AskWireStub.output = data
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [AskWireStub.self]
        let http = URLSessionAskHTTP(configuration: configuration), adapter = OpenRouterProviderAdapter()
        let input = AskWireRequest(model: "x-ai/grok-4.7", instructions: "prompt", input: "question")
        let request = try adapter.request(for: input, round: .init(tools: AskTools.definitions, serverTools: AskServerTools.tools(model: input.model), priorTurns: []), key: "placeholder")
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/responses")
        let body = try AskToolFixture.object(request.httpBody!)
        XCTAssertNil(body["text"]); XCTAssertNil(body["max_output_tokens"]); XCTAssertEqual(body["tool_choice"] as? String, "auto")
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "high")
        XCTAssertEqual((body["provider"] as? [String: Any])?["data_collection"] as? String, "deny")
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), Set(["search", "list", "read", "sql", "save_file", "create_reminder", "create_event", "redo_recap", "separate_conversation", "combine_conversations", "add_person", "rename_person", "alias_person", "merge_people", "name_speaker", "correct_speaker", "confirm_speaker", "reject_speaker", "remove_voice_clip", "forget_voice", "create_topic", "rename_topic", "pin_topic", "unpin_topic", "hide_topic", "show_topic", "merge_topics", "delete_topic", "add_conversation_topic", "remove_conversation_topic", "set_conversation_topics", "set_local_preference", "create_recording_rule", "edit_recording_rule", "set_recording_rule_enabled", "reorder_recording_rules", "delete_recording_rule", "delete_recording_rule_history", "pause_recording", "resume_recording", "add_pendant_bookmark", "remove_pendant_bookmark", "read_capture_rules", "rename_file", "delete_file", "place_import", "delete_person", "delete_recording", "delete_import", "save_recap_template", "update_recap", "add_note", "update_item", "delete_item", "create_follow_up", "update_follow_up", "delete_follow_up", "fix_transcript", "update_person", "set_topics"] + AskScreenRoute.allCases.map(\.rawValue)))
        // Audit 2 #19: no hosted web search or fetch (nor Fusion, whose panel searches) next to Recap's data.
        XCTAssertEqual(tools.filter { ($0["type"] as? String)?.hasPrefix("openrouter:") == true }.count, 7)
        XCTAssertFalse(tools.contains { ["openrouter:web_search", "openrouter:web_fetch", "openrouter:fusion"].contains($0["type"] as? String ?? "") })
        let (received, response) = try await http.send(request)
        let round = try adapter.parseToolRound(status: response.statusCode, data: received, request: input)
        XCTAssertEqual(round.calls.count, 1)
        XCTAssertEqual(round.rawOutputs, [Data(Self.server.utf8), Data(Self.function.utf8), Data(Self.reasoning.utf8)])
        let next = try adapter.request(for: input, round: .init(tools: AskTools.definitions, serverTools: AskServerTools.tools(model: input.model), priorTurns: [.init(rawOutputs: round.rawOutputs, outputs: [.init(callID: "c1", output: "{}")])]), key: "placeholder")
        for raw in round.rawOutputs { XCTAssertNotNil(next.httpBody!.range(of: raw)) }
    }
    func testReasoningFollowsSavedModelCapabilitiesAndSupportedEfforts() throws {
        let adapter = OpenRouterProviderAdapter()
        let round = ProviderToolRequest(tools: AskTools.definitions, serverTools: [], priorTurns: [])
        let price = ProviderPriceSnapshot(prompt: nil, completion: nil, cached: nil, fetchedAt: .now)
        var input = AskWireRequest(model: "fixture/tools-only", instructions: "", input: "")
        input.snapshot = ProviderModel(id: input.model, name: "Tools only", supportedParameters: ["tools"], price: price)
        let without = try AskToolFixture.object(adapter.request(for: input, round: round, key: "placeholder").httpBody!)
        XCTAssertNil(without["reasoning"]); XCTAssertNil(without["include"])
        XCTAssertEqual((without["provider"] as? [String: Any])?["require_parameters"] as? Bool, true)
        input.snapshot = ProviderModel(id: input.model, name: "Reasoning", supportedParameters: ["tools", "reasoning"], reasoning: .init(supportedEfforts: [.low, .medium], mandatory: true), price: price)
        let supported = try AskToolFixture.object(adapter.request(for: input, round: round, key: "placeholder").httpBody!)
        XCTAssertEqual((supported["reasoning"] as? [String: String])?["effort"], "medium")
        XCTAssertEqual((supported["provider"] as? [String: Any])?["require_parameters"] as? Bool, true)
        let defaultModel = AskWireRequest(model: "x-ai/grok-4.7", instructions: "", input: "")
        let high = try AskToolFixture.object(adapter.request(for: defaultModel, round: round, key: "placeholder").httpBody!)
        XCTAssertEqual((high["reasoning"] as? [String: String])?["effort"], "high")
        XCTAssertEqual(high["include"] as? [String], ["reasoning.encrypted_content"])
    }
    func testAnnotationsImageFilesAndFallbackCost() throws {
        let adapter = OpenRouterProviderAdapter(), input = AskWireRequest(model: "x-ai/grok-4.7", instructions: "", input: "")
        let image = #"{"type":"image_generation_call","result":"AAECAw=="}"#
        let shell = #"{"type":"shell_call","output":{"container_id":"container","files":[{"path":"/workspace/home/chart.png"}]}}"#
        let message = #"{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Apple","annotations":[{"type":"url_citation","url":"https://apple.com","title":"Apple","start_index":0,"end_index":5}]}]}"#
        let round = try adapter.parseToolRound(status: 200, data: AskToolFixture.response(extra: [image, shell, message]), request: input)
        XCTAssertEqual(round.images, [Data([0,1,2,3])]); XCTAssertEqual(round.files.first?.containerID, "container"); XCTAssertEqual(round.annotations.first?.url, "https://apple.com")
        let root: ProviderJSON = .object(["usage": .object(["server_tool_use_details": .object(["web_search": .number(1)])])])
        XCTAssertEqual(ProviderCostParser.askCost(root: root, model: input.model, tokens: .init(inputTokens: 100, outputTokens: 10), snapshot: nil).microUSD, 5260)
    }
}
private final class AskWireStub: URLProtocol, @unchecked Sendable {
    static var output = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.output); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

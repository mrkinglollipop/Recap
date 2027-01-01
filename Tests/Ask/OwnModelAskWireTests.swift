import XCTest
@testable import Recap

final class OwnModelAskWireTests: XCTestCase {
    func testToolRepliesStayPairedAndReplayOriginalArguments() throws {
        let call = OwnModelClient.ChatChoice.ToolCall(id: "fixture-call", type: "function",
                                                      function: .init(name: "read", arguments: #"{"what":"conversation","id":"42"}"#))
        let request = AskWireRequest(model: "not-the-selected-model", instructions: "Fixture", input: "What did we agree?")
        let tool = ProviderToolDefinition(name: "read", description: "Read fixture", parameters: .object(["type": .string("object")]))
        let prior = [OwnModelAskWire.Turn(text: nil, calls: [call], outputs: [.init(callID: call.id, output: "A fixture result")])]
        let body = try OwnModelAskWire.body(request: request, selectedModel: "personal-fixture", context: 16384, tools: [tool], prior: prior)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(body["model"] as? String, "personal-fixture")
        XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["system", "user", "assistant", "tool"])
        XCTAssertEqual(messages.last?["tool_call_id"] as? String, call.id)
        let returned = try XCTUnwrap((messages[2]["tool_calls"] as? [[String: Any]])?.first?["function"] as? [String: String])
        XCTAssertEqual(returned["arguments"], call.function.arguments)
    }

    func testQuestionAndToolEvidenceAreNotSilentlyCutToFit() {
        let request = AskWireRequest(model: "fixture", instructions: "Fixture", input: String(repeating: "🙂", count: 300))
        XCTAssertThrowsError(try OwnModelAskWire.body(request: request, selectedModel: "fixture", context: 1024, tools: [], prior: [])) {
            XCTAssertEqual($0 as? OwnModelError, .contextLimit)
        }
    }
}
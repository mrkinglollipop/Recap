import XCTest
@testable import Recap

final class OwnModelToolCheckTests: XCTestCase {
    func testUnknownCapabilityUsesOnlyMadeUpTextInTheProbe() async throws {
        let endpoint = try OwnModelEndpoint("https://computer.example.com")
        let client = OwnModelClient { request, _, _ in
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, "fixture")
            XCTAssertNil(body["response_format"])
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages[0]["content"]?.contains("recap_tool_check") == true)
            return (200, Data(#"{"choices":[{"message":{"content":null,"tool_calls":[{"id":"test","type":"function","function":{"name":"recap_tool_check","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#.utf8))
        }
        try await client.checkTools(endpoint, key: nil, model: .init(id: "fixture"))
    }

    func testExplicitLackOfToolsDoesNotSendATestRequest() async throws {
        let endpoint = try OwnModelEndpoint("https://computer.example.com")
        let client = OwnModelClient { _, _, _ in
            XCTFail("Do not send anything when model metadata says it cannot use tools")
            throw OwnModelError.unreachable
        }
        do {
            try await client.checkTools(endpoint, key: nil, model: .init(id: "fixture", toolCalls: false))
            XCTFail("Ask requires tool calls")
        } catch let error as OwnModelError {
            XCTAssertEqual(error, .doesNotUseTools)
        }
    }

    func testPlainTextPretendingToInvokeAToolIsNotACapability() async throws {
        let endpoint = try OwnModelEndpoint("https://computer.example.com")
        let client = OwnModelClient { _, _, _ in
            (200, Data(#"{"choices":[{"message":{"content":"recap_tool_check()"},"finish_reason":"stop"}]}"#.utf8))
        }
        do {
            try await client.checkTools(endpoint, key: nil, model: .init(id: "fixture"))
            XCTFail("A plain text reply does not establish callable tools")
        } catch let error as OwnModelError {
            XCTAssertEqual(error, .doesNotUseTools)
        }
    }
}
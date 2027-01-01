import XCTest
import GRDB
@testable import Recap

@MainActor final class OwnModelAskLoopTests: XCTestCase {
    func testSupportedModelCanReadACitedLineWithoutSendingItInTheProbe() async throws {
        let fixture = try QueueFixture()
        let text = "A fixture line for the successful tool round"
        let conversation = try fixture.conversation([(text, t0, t0 + 5_000)])
        let asks = AskStore(database: fixture.database)
        let ids = try await fixture.database.queue.write { db in
            try asks.beginExchange(db, threadID: nil, question: "What did we say?", scope: .everything, scopeLabel: "Library")
        }
        let endpoint = try OwnModelEndpoint("https://computer.example.com/proxy")
        let profile = OwnModelProfile(id: UUID(), endpoint: endpoint, model: .init(id: "fixture", context: 32768), key: nil)
        let client = OwnModelClient { request, _, _ in
            XCTAssertEqual(request.url?.absoluteString, "https://computer.example.com/proxy/v1/chat/completions")
            let raw = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, "fixture")
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let last = try XCTUnwrap(messages.last)
            func completion(_ content: [String: Any], reason: String) throws -> (Int, Data) {
                (200, try JSONSerialization.data(withJSONObject: ["choices": [["message": content, "finish_reason": reason]]]))
            }
            func toolCall(_ name: String, arguments: String) throws -> (Int, Data) {
                try completion(["tool_calls": [["id": "tool-fixture", "type": "function",
                                                 "function": ["name": name, "arguments": arguments]]]], reason: "tool_calls")
            }
            if (last["content"] as? String)?.contains("recap_tool_check") == true {
                XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("What did we say?"))
                XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains(text))
                return try toolCall("recap_tool_check", arguments: "{}")
            }
            if last["role"] as? String == "tool" {
                XCTAssertEqual(last["tool_call_id"] as? String, "tool-fixture")
                XCTAssertTrue((last["content"] as? String)?.contains(text) == true)
                return try completion(["content": "A fixture answer [[s1]]"], reason: "stop")
            }
            XCTAssertEqual(last["content"] as? String, "What did we say?")
            return try toolCall("read", arguments: #"{"what":"conversation","id":"\#(conversation)","parts":["transcript"],"page":""}"#)
        }
        let loop = OwnModelAskLoop(database: fixture.database, asks: asks, tools: AskTools(database: fixture.database, asks: asks),
                                   profile: profile, client: client)
        let result = await loop.run(exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                    request: .init(model: "other", instructions: "Test", input: "What did we say?"))
        XCTAssertEqual(result.state, .answered)
        XCTAssertEqual(result.refs["s1"]?.quote, text)
        let paidAttempts = try fixture.count("SELECT count(*) FROM ask_attempt WHERE cost_microusd > 0")
        XCTAssertEqual(paidAttempts, 0)
    }
    func testAnUnsupportedPersonalModelLeavesTheQuestionOnThePhone() async throws {
        let fixture = try QueueFixture()
        let asks = AskStore(database: fixture.database)
        let ids = try await fixture.database.queue.write { db in
            try asks.beginExchange(db, threadID: nil, question: "A fixture question that must not be sent", scope: .everything, scopeLabel: "Library")
        }
        let endpoint = try OwnModelEndpoint("https://computer.example.com/proxy")
        let profile = OwnModelProfile(id: UUID(), endpoint: endpoint, model: .init(id: "fixture", toolCalls: false), key: nil)
        let client = OwnModelClient { _, _, _ in
            XCTFail("An unsupported model must not receive the question or its attachments.")
            throw OwnModelError.unreachable
        }
        let loop = OwnModelAskLoop(database: fixture.database, asks: asks, tools: AskTools(database: fixture.database, asks: asks),
                                   profile: profile, client: client)
        let result = await loop.run(exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                    request: .init(model: "anything", instructions: "Test", input: "A private fixture question"))
        XCTAssertEqual(result.state, .failed(.doesNotUseTools))
        let stored = try await fixture.database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT question FROM ask_exchange WHERE id=?", arguments: [ids.exchangeID])
        }
        XCTAssertEqual(stored, "A fixture question that must not be sent")
    }
}

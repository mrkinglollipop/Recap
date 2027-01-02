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

    func testTextualReadCallDefaultsOptionalFieldsReplaysPairAndPersistsRealSource() async throws {
        let fixture = try QueueFixture()
        let text = "A fixture line for the textual reader source"
        let conversation = try fixture.conversation([(text, t0, t0 + 5_000)])
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com/proxy"),
                               model: .init(id: "fixture", context: 32768), key: nil)
        let asks = AskStore(database: fixture.database)
        let sends = Box(0)
        let client = OwnModelClient { request, _, _ in
            if let reply = fixtureToolCheckReply(request) { return reply }
            sends.value += 1
            let raw = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let last = try XCTUnwrap(messages.last)
            func completion(_ content: String, _ reason: String) throws -> (Int, Data) {
                (200, try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content], "finish_reason": reason]]]))
            }
            if sends.value == 1 {
                let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
                let names = Set(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
                XCTAssertTrue(names.contains("read")); XCTAssertTrue(names.contains("save_file"))
                XCTAssertFalse(names.contains("create_reminder")); XCTAssertFalse(names.contains("update_recap"))
                XCTAssertEqual(last["role"] as? String, "user")
                let content = "{\"name\":\"read\",\"parameters\":{\"what\":\"conversation\",\"id\":\"\(conversation)\"}}"
                return try completion(content, "stop")
            }
            XCTAssertEqual(last["role"] as? String, "tool")
            XCTAssertEqual(last["tool_call_id"] as? String, "own-text-1")
            XCTAssertTrue((last["content"] as? String)?.contains(text) == true)
            let assistant = try XCTUnwrap(messages.dropLast().last)
            XCTAssertEqual(assistant["role"] as? String, "assistant")
            XCTAssertTrue(assistant["content"] is NSNull)
            let calls = try XCTUnwrap(assistant["tool_calls"] as? [[String: Any]])
            XCTAssertEqual(calls.first?["id"] as? String, "own-text-1")
            let function = try XCTUnwrap(calls.first?["function"] as? [String: Any])
            XCTAssertEqual(function["name"] as? String, "read")
            return try completion("Read it [s1]", "stop")
        }
        let service = AskService(database: fixture.database, asks: asks, http: NeverCloudHTTP(), keys: FakeKeys(),
                                 defaults: defaults, ownModel: selection, ownModelClient: client)
        let question = "What did we say?"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        let state = await service.run(exchange, question: question, scope: .everything)
        guard case .answered = state else { return XCTFail("Expected the textual reader call to answer: \(state)") }
        let row = try XCTUnwrap(asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertTrue(row.answer.contains("[a1]")); XCTAssertFalse(row.answer.contains("\"name\""))
        XCTAssertEqual(row.sources.count, 1)
        XCTAssertEqual(row.sources.first?.quote, text)
        XCTAssertEqual(row.sources.first?.segmentID, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_input WHERE exchange_id=? AND kind='context' AND segment_id=1", [exchange.id]), 1,
                       "Own-model Ask records its tool input as context")
    }

    func testTextualReadCallOnLengthStillRunsTheReaderAndAnswers() async throws {
        let fixture = try QueueFixture()
        let text = "A fixture line for a length textual call"
        let conversation = try fixture.conversation([(text, t0, t0 + 5_000)])
        let asks = AskStore(database: fixture.database)
        let ids = try await fixture.database.queue.write { db in
            try asks.beginExchange(db, threadID: nil, question: "What did we say?", scope: .everything, scopeLabel: "Library")
        }
        let endpoint = try OwnModelEndpoint("https://computer.example.com/proxy")
        let profile = OwnModelProfile(id: UUID(), endpoint: endpoint, model: .init(id: "fixture", context: 32768), key: nil)
        let sends = Box(0)
        let client = OwnModelClient { request, _, _ in
            if let reply = fixtureToolCheckReply(request) { return reply }
            sends.value += 1
            func completion(_ content: String, _ reason: String) throws -> (Int, Data) {
                (200, try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content], "finish_reason": reason]]]))
            }
            if sends.value == 1 {
                return try completion("{\"name\":\"read\",\"arguments\":{\"what\":\"conversation\",\"id\":\"\(conversation)\"}}", "length")
            }
            return try completion("Read it [s1]", "stop")
        }
        let loop = OwnModelAskLoop(database: fixture.database, asks: asks, tools: AskTools(database: fixture.database, asks: asks),
                                   profile: profile, client: client)
        let result = await loop.run(exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                    request: .init(model: "other", instructions: "Test", input: "What did we say?"))
        XCTAssertEqual(result.state, .answered)
        XCTAssertEqual(result.text, "Read it [s1]")
        XCTAssertEqual(result.refs["s1"]?.quote, text)
        XCTAssertEqual(sends.value, 2)
    }

    func testLeakedToolLikeTextFailsOnStopAndLengthWithoutAnswerContent() async throws {
        let fixture = try QueueFixture()
        let asks = AskStore(database: fixture.database)
        let endpoint = try OwnModelEndpoint("https://computer.example.com/proxy")
        let profile = OwnModelProfile(id: UUID(), endpoint: endpoint, model: .init(id: "fixture", context: 32768), key: nil)
        let cases: [(String, [String: String], OwnModelError)] = [
            ("stop", ["content": "I was unable to find it. {\"name\":\"search\",\"parameters\":{\"query\":\"x\"}}"], .invalidReply),
            ("length", ["content": "{\"name\":\"search\",\"parameters\":{\"query\":\"x\""], .invalidReply),
            ("stop", ["content": "{\"name\":\"read\",\"arguments\":{}} {\"name\":\"search\",\"parameters\":{}}"], .invalidReply),
            ("length", ["content": "{\"name\":\"frobnicate\",\"arguments\":{}}"], .invalidReply),
            ("stop", ["content": "{\"name\":\"save_file\",\"arguments\":{}}"], .invalidReply),
            ("length", ["content": "{\"name\":\"read\",\"arguments\":{\"what\":\"conversation\",\"id\":\"1\"},\"extra\":true}"], .invalidReply),
            ("length", ["content": "", "reasoning": "Fixture reasoning, not an answer"], .thinkingOnly)
        ]
        for (reason, message, expected) in cases {
            let ids = try await fixture.database.queue.write { db in
                try asks.beginExchange(db, threadID: nil, question: "Leak?", scope: .everything, scopeLabel: "Library")
            }
            let client = OwnModelClient { request, _, _ in
                if let reply = fixtureToolCheckReply(request) { return reply }
                return (200, try JSONSerialization.data(withJSONObject: ["choices": [["message": message, "finish_reason": reason]]]))
            }
            let loop = OwnModelAskLoop(database: fixture.database, asks: asks, tools: AskTools(database: fixture.database, asks: asks),
                                       profile: profile, client: client)
            let result = await loop.run(exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                        request: .init(model: "other", instructions: "Test", input: "What did we say?"))
            XCTAssertEqual(result.state, .failed(expected), "\(message)")
            XCTAssertEqual(result.text, "", "\(message)")
        }
    }

    func testImmediateSideEffectToolsAreNotOfferedOrExecutedForPersonalModels() async throws {
        let fixture = try QueueFixture()
        let asks = AskStore(database: fixture.database)
        let ids = try await fixture.database.queue.write { db in
            try asks.beginExchange(db, threadID: nil, question: "Make a reminder?", scope: .everything, scopeLabel: "Library")
        }
        let endpoint = try OwnModelEndpoint("https://computer.example.com/proxy")
        let profile = OwnModelProfile(id: UUID(), endpoint: endpoint, model: .init(id: "fixture", context: 32768), key: nil)
        let client = OwnModelClient { request, _, _ in
            if let reply = fixtureToolCheckReply(request) { return reply }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
            let names = Set(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
            XCTAssertFalse(names.contains("create_reminder"))
            let call: [String: Any] = ["id": "native-write", "type": "function",
                                       "function": ["name": "create_reminder", "arguments": "{\"title\":\"Call Dan\"}"]]
            return (200, try JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["tool_calls": [call]], "finish_reason": "tool_calls"]]
            ]))
        }
        let loop = OwnModelAskLoop(database: fixture.database, asks: asks, tools: AskTools(database: fixture.database, asks: asks),
                                   profile: profile, client: client)
        let result = await loop.run(exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                    request: .init(model: "other", instructions: "Test", input: "Make a reminder?"))
        XCTAssertEqual(result.state, .failed(.invalidReply))
        XCTAssertEqual(result.text, "")
    }
}

private func fixtureToolCheckReply(_ request: URLRequest) -> (Int, Data)? {
    guard let body = request.httpBody,
          String(decoding: body, as: UTF8.self).contains("recap_tool_check") else { return nil }
    return (200, Data(#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"fixture-check","type":"function","function":{"name":"recap_tool_check","arguments":"{}"}}]}}]}"#.utf8))
}

private struct NeverCloudHTTP: AskHTTP {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        XCTFail("A personal Ask must not call a hosted or cloud endpoint")
        throw OwnModelError.unreachable
    }
}

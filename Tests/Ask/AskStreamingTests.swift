import XCTest
import GRDB
@testable import Recap

final class AskStreamingTests: XCTestCase {
    static func event(_ object: [String: Any]) throws -> Data {
        var bytes = Data("data: ".utf8)
        bytes.append(try JSONSerialization.data(withJSONObject: object))
        bytes.append(contentsOf: "\r\n\r\n".utf8)
        return bytes
    }
    static func delta(_ text: String) throws -> Data {
        try event(["type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": text])
    }
    static func terminal(_ text: String) throws -> Data {
        let root = try AskToolFixture.object(AskToolFixture.response(text: text))
        return try event(["type": "response.completed", "response": root])
    }
    func testEveryByteBoundaryPreservesWordsEmojiAndMultilineSSE() throws {
        let wire = Data(": keep-alive\r\n\r\nevent: response.output_text.delta\r\ndata: {\"type\":\"response.output_text.delta\",\r\ndata: \"delta\":\"café 👩🏽‍🚀 hello\"}\r\n\r\ndata: [DONE]\r\n\r\n".utf8)
        for split in 0...wire.count {
            var decoder = AskSSEDecoder(), stream = AskResponseStream()
            for chunk in [Data(wire.prefix(split)), Data(wire.dropFirst(split))] {
                for payload in try decoder.append(chunk) { try stream.accept(payload) }
            }
            for payload in try decoder.finish() { try stream.accept(payload) }
            XCTAssertEqual(stream.text, "café 👩🏽‍🚀 hello", "split \(split)")
            XCTAssertTrue(decoder.done)
        }
        var decoder = AskSSEDecoder(), stream = AskResponseStream()
        for byte in wire { for payload in try decoder.append(Data([byte])) { try stream.accept(payload) } }
        XCTAssertEqual(stream.text, "café 👩🏽‍🚀 hello")
    }
    func testToolArgumentDeltasUsageAndRawReplayAcrossRounds() async throws {
        let f = try AskToolFixture()
        let arguments = try AskTools.json(AskToolFixture.read)
        let cut = arguments.index(arguments.startIndex, offsetBy: arguments.count / 2)
        let added = try Self.event(["type": "response.output_item.added", "output_index": 0,
                                   "item": ["type": "function_call", "id": "fc", "call_id": "c", "name": "read", "arguments": ""]])
        let a = try Self.event(["type": "response.function_call_arguments.delta", "output_index": 0, "delta": String(arguments[..<cut])])
        let b = try Self.event(["type": "response.function_call_arguments.delta", "output_index": 0, "delta": String(arguments[cut...])])
        // OpenRouter's metadata-only terminal: arguments must be assembled locally.
        let done = try Self.event(["type": "response.done", "response": ["id": "r1", "status": "completed", "usage": ["input_tokens": 40, "output_tokens": 8, "cost": 0.002]]])
        let http = ByteHTTP(rounds: [[added, a, b, done], [try Self.delta("Read "), try Self.delta("it [s1]."), try Self.terminal("Read it [s1].")]])
        let phases = Phases()
        guard case .answered = await f.service(http).run(f.exchange, question: "Tell", scope: .everything, progress: { await phases.append($0) }) else { return XCTFail("Expected answer") }
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.answer, "Read it [a1]."); XCTAssertEqual(exchange.sources.count, 1)
        let requests = await http.all()
        XCTAssertEqual(requests.count, 2)
        let body = try AskToolFixture.object(try XCTUnwrap(requests.last?.httpBody))
        XCTAssertEqual(body["stream"] as? Bool, true)
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.first(where: { $0["type"] as? String == "function_call" })?["arguments"] as? String, arguments)
        XCTAssertNotNil(input.first(where: { $0["type"] as? String == "function_call_output" }))
        try f.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(cost_microusd) FROM ask_attempt"), 3000)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT outcome FROM ask_attempt ORDER BY id"), ["ok", "ok"])
        }
        let values = await phases.values
        XCTAssertTrue(values.contains { $0.isStreaming })
        XCTAssertFalse(try XCTUnwrap(values.last).isStreaming)
    }
    func testCancelMidStreamKeepsLatestUnthrottledTextAndStopsTransport() async throws {
        let f = try AskToolFixture()
        let http = ByteHTTP(rounds: [[try Self.delta("First "), try Self.delta("café 👋")]], ending: .wait)
        let start = MadeFixture.t1 - 60_000, end = MadeFixture.t1 + 1_200_000
        let run = Task { await f.service(http).run(f.exchange, question: "Tell", scope: .conversation(start: start, end: end)) }
        while !(await http.waiting) { try await Task.sleep(for: .milliseconds(1)) }
        let during = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertFalse(during.answer.isEmpty)
        let checkpointInputs = try f.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM ask_exchange_input
                WHERE exchange_id=? AND kind='context' AND start_time=? AND end_time=?
                """, arguments: [f.exchange.id, start, end])
        }
        XCTAssertEqual(checkpointInputs, 1, "The pending stream already has its initial prompt evidence.")
        run.cancel()
        guard case .cancelled = await run.value else { return XCTFail("Expected cancelled") }
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "cancelled"); XCTAssertEqual(exchange.answer, "First café 👋")
        let stopped = await http.stopped; XCTAssertTrue(stopped)
        XCTAssertEqual(try f.read { try String.fetchOne($0, sql: "SELECT outcome FROM ask_attempt") }, "cancelled")
    }
    func testNetworkDropAndCleanTruncationKeepPartialAndFail() async throws {
        for ending in [ByteHTTP.Ending.drop, .finish] {
            let f = try AskToolFixture(), http = ByteHTTP(rounds: [[try Self.delta("Partial **answer")]], ending: ending)
            guard case .failed = await f.service(http).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail("Expected failed") }
            let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
            XCTAssertEqual(exchange.state, "failed"); XCTAssertEqual(exchange.answer, "Partial **answer")
            XCTAssertNil(try f.read { try Int.fetchOne($0, sql: "SELECT cost_microusd FROM ask_attempt") })
        }
    }
    func testFallbackOnlyForExplicitStreamRejectionAndStaysForLaterRounds() async throws {
        let f = try AskToolFixture()
        let http = ByteHTTP(rounds: [[], [AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)])], [AskToolFixture.response(text: "Fallback [s1]")]], rejectFirst: true)
        guard case .answered = await f.service(http).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail("Expected fallback answer") }
        let bodies = try await http.all().map { try AskToolFixture.object($0.httpBody!) }
        XCTAssertEqual(bodies.map { $0["stream"] as? Bool }, [true, false, false])
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.answer, "Fallback [a1]")
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT SUM(cost_microusd) FROM ask_attempt") }, 2000)
        XCTAssertFalse(AskResponseStream.rejectsStreaming(status: 401, data: Data(#"{"error":{"message":"stream unsupported"}}"#.utf8)))
        XCTAssertFalse(AskResponseStream.rejectsStreaming(status: 400, data: Data(#"{"error":{"message":"invalid tool arguments"}}"#.utf8)))
    }
    func testTerminalUsageCompletesWithoutWaitingForSocketClose() async throws {
        let f = try AskToolFixture()
        let http = ByteHTTP(rounds: [[try Self.delta("Complete"), try Self.terminal("Complete")]], ending: .wait)
        guard case .answered = await f.service(http).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail("Expected terminal response to finish") }
        let waiting = await http.waiting; XCTAssertFalse(waiting)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT cost_microusd FROM ask_attempt") }, 1000)
    }
    @MainActor func testCoordinatorStreamsThenCancelKeepsPartialAndDraft() async throws {
        let f = try AskToolFixture()
        let http = ByteHTTP(rounds: [[try Self.delta("Visible partial answer")]], ending: .wait)
        let choices = AskModelSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: AskToolFixture.Keys())
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices)
        model.submit("Tell me")
        while !(await http.waiting) { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(model.iconPhase, .streaming)
        XCTAssertEqual(model.exchanges.last?.answer, "Visible partial answer")
        model.draft = "My next question"
        model.cancel(); await model.settle()
        XCTAssertFalse(model.running)
        XCTAssertEqual(model.exchanges.last?.state, "cancelled")
        XCTAssertEqual(model.exchanges.last?.answer, "Visible partial answer")
        XCTAssertEqual(model.draft, "My next question")
    }
    func testMetadataOnlyDonePreservesRawServerAndReasoningItems() throws {
        let raw = #"{ "type":"reasoning", "id":"r", "encrypted_content":"opaque\u002fvalue" }"#
        var stream = AskResponseStream()
        try stream.accept(Data((#"{"type":"response.output_item.done","output_index":0,"item":"# + raw + "}").utf8))
        try stream.accept(try JSONSerialization.data(withJSONObject: ["type": "response.done", "response": ["id": "r", "status": "completed", "usage": ["cost": 0.1]]]))
        let output = try XCTUnwrap(ProviderRawJSON.arrayElements(try XCTUnwrap(stream.response), key: "output"))
        XCTAssertEqual(output, [Data(raw.utf8)])
    }
    actor Phases {
        var values: [AskToolLoop.Progress] = []
        func append(_ value: AskToolLoop.Progress) { values.append(value) }
    }
}

actor ByteHTTP: AskHTTP {
    enum Ending { case finish, drop, wait }
    let rounds: [[Data]]
    let ending: Ending
    let rejectFirst: Bool
    var requests: [URLRequest] = []
    var waiting = false
    var stopped = false
    init(rounds: [[Data]], ending: Ending = .finish, rejectFirst: Bool = false) {
        self.rounds = rounds; self.ending = ending; self.rejectFirst = rejectFirst
    }
    func all() -> [URLRequest] { requests }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw ProviderError.transport }
    func stream(_ request: URLRequest, receive: (HTTPURLResponse, Data) async throws -> Void) async throws -> HTTPURLResponse {
        requests.append(request)
        defer { stopped = true }
        let index = requests.count - 1
        guard rounds.indices.contains(index) else { throw URLError(.networkConnectionLost) }
        if rejectFirst && index == 0 {
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            try await receive(response, Data(#"{"error":{"message":"Streaming is not supported","param":"stream"}}"#.utf8))
            return response
        }
        let streaming = try AskToolFixture.object(request.httpBody!)["stream"] as? Bool == true
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": streaming ? "text/event-stream" : "application/json"])!
        for chunk in rounds[index] {
            // One byte at a time exercises the real SSE decoder, rather than a delta-only mock.
            for byte in chunk { try Task.checkCancellation(); try await receive(response, Data([byte])) }
        }
        if index == rounds.count - 1 {
            if ending == .drop { throw URLError(.networkConnectionLost) }
            if ending == .wait { waiting = true; try await Task.sleep(for: .seconds(60)) }
        }
        return response
    }
}

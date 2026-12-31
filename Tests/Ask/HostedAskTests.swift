import XCTest
import GRDB
@testable import Recap

/// Hosted Ask through a fake relay: phone tools and privacy stay local; the relay only returns model rounds.
final class HostedAskTests: XCTestCase {
    private let configInfo: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    private func route(_ store: HostedCloudMembershipStore) throws -> HostedAskRoute {
        HostedAskRoute(configuration: try XCTUnwrap(HostedCloudConfiguration(info: configInfo)), membershipStore: store)
    }

    private func joined(_ active: Bool = true, at joinedAt: Int64 = 4_500, items: FakeArchiveSecItems = FakeArchiveSecItems()) throws -> HostedCloudMembershipStore {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: configInfo))
        let store = HostedCloudMembershipStore(items: items)
        try store.save(HostedCloudMembership(origin: configuration.origin,
            session: AccountSession(token: "hosted-token", accountID: "fixture-account", appleUser: "fixture-user", created: true),
            joinedAt: joinedAt, active: active))
        return store
    }

    private func service(_ fixture: AskToolFixture, _ http: any AskHTTP, _ route: HostedAskRoute,
                         onDevice: @escaping @Sendable () -> Bool = { false }) -> AskService {
        AskService(database: fixture.database, asks: fixture.asks, http: http, keys: AskToolFixture.Keys(),
                   provider: .openrouter, isOnDeviceOnly: onDevice, hosted: route)
    }

    private func textResult(_ text: String) throws -> HostedAskFakeServer.Round {
        .init(chunks: [try HostedAskFakeServer.delta(text), try HostedAskFakeServer.finish("stop"), HostedAskFakeServer.done])
    }

    private func toolRound(_ call: String, _ arguments: String) throws -> HostedAskFakeServer.Round {
        var chunks: [Data] = []
        let half = arguments.index(arguments.startIndex, offsetBy: arguments.count / 2)
        chunks.append(try HostedAskFakeServer.event(["choices": [["index": 0, "delta": ["reasoning_content": "fixture thinking", "tool_calls": [["index": 0, "id": "call_fixture", "type": "function", "function": ["name": call, "arguments": String(arguments[..<half])]]]], "finish_reason": NSNull()]]]))
        chunks.append(try HostedAskFakeServer.event(["choices": [["index": 0, "delta": ["tool_calls": [["index": 0, "function": ["arguments": String(arguments[half...])]]]], "finish_reason": NSNull()]]]))
        chunks.append(try HostedAskFakeServer.finish("tool_calls"))
        chunks.append(HostedAskFakeServer.done)
        return .init(chunks: chunks)
    }

    // MARK: - Tool rounds, one exchange ID, one unit

    func testToolRoundsUseOneExchangeIdAndKeepPhoneToolsSourcesAndConfirmations() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined()
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)), try textResult("Read fixture [s1]")]
        let service = service(fixture, server, try route(store))
        let exchange = try service.start(question: "What did the fixture say?", scope: .everything, label: "Everything")
        guard case .answered = await service.run(exchange, question: "What did the fixture say?", scope: .everything) else {
            return XCTFail("Expected hosted answer")
        }
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).first { $0.uid == exchange.uid })
        XCTAssertEqual(saved.state, "answered")
        XCTAssertEqual(saved.engine, "hosted")
        XCTAssertEqual(saved.answer, "Read fixture [a1].")
        XCTAssertEqual(saved.sources.count, 1)
        XCTAssertEqual(server.putPaths.count, 2)
        XCTAssertTrue(server.putPaths.allSatisfy { $0.contains("/v1/hosted/ask/\(exchange.uid)/rounds/") })
        XCTAssertEqual(server.putPaths.map { $0.split(separator: "/").last.map(String.init) ?? "" }, ["0", "1"])
        XCTAssertEqual(server.usageReads, 1)
        XCTAssertEqual(server.ackOutcomes, ["applied"])
        XCTAssertTrue(server.requests.allSatisfy { $0.url?.host == "cloud.example.com" }, "No personal provider is called")
        let first = try XCTUnwrap(server.putBodies.first)
        XCTAssertEqual((first["messages"] as? [[String: Any]])?.compactMap { $0["role"] as? String }, ["system", "user"])
        let names = try XCTUnwrap((first["tools"] as? [[String: Any]])?.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        XCTAssertTrue(names.contains("read")); XCTAssertTrue(names.contains("save_file"))
        XCTAssertFalse(names.contains(AskWebSearch.name), "Hosted v1 does not offer Ask web search")
        let second = try XCTUnwrap(server.putBodies.last)
        let messages = try XCTUnwrap(second["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user", "assistant", "tool"])
        let assistant = try XCTUnwrap(messages[2]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual((assistant.first?["function"] as? [String: Any])?["name"] as? String, "read")
        XCTAssertEqual(messages[2]["reasoning_content"] as? String, "fixture thinking")
        XCTAssertTrue((messages[3]["content"] as? String)?.contains("banana") == true)
        XCTAssertEqual(second["max_tokens"] as? Int, 16_000)
    }

    // MARK: - Limits and pauses

    func testExhaustedQuestionsShowTheExistingNoticeWithResetAndNeverUseOwnKey() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let reset: Int64 = 1_800_000_000_000
        server.usageJSON = HostedAskFakeServer.usage(askUsed: 300, reset: reset)
        let service = service(fixture, server, try route(try joined()))
        let exchange = try service.start(question: "Question at the limit", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Question at the limit", scope: .everything) else {
            return XCTFail("Expected hosted limit failure")
        }
        let notice = HostedCloudUsageNotice.paused(.ask, resetAt: reset)
        XCTAssertEqual(failure.notice, notice)
        XCTAssertEqual(failure.message, "\(notice.title). \(notice.detail)")
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).first)
        XCTAssertEqual(saved.state, "failed")
        XCTAssertEqual(saved.plainError, "\(notice.title). \(notice.detail)")
        XCTAssertEqual(server.putPaths.count, 0, "At the limit nothing is sent")
        XCTAssertEqual(server.ackOutcomes, [])
        XCTAssertTrue(server.requests.allSatisfy { $0.url?.path == "/v1/hosted/usage" })
        XCTAssertEqual(server.ackOutcomes, [])
    }

    func testServerWidePauseUsesTheExistingPausedWordingAndSendsNothing() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.usageJSON = HostedAskFakeServer.usage(stop: "spending-paused")
        let service = service(fixture, server, try route(try joined()))
        let exchange = try service.start(question: "Paused question", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Paused question", scope: .everything) else {
            return XCTFail("Expected hosted pause")
        }
        XCTAssertEqual(failure.notice, HostedCloudUsageNotice.servicePaused())
        XCTAssertEqual(server.putPaths.count, 0)
        XCTAssertTrue(server.requests.allSatisfy { $0.url?.path == "/v1/hosted/usage" })
    }

    @MainActor func testCoordinatorShowsTheHostedLimitNoticeComponent() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let reset: Int64 = 1_800_000_000_000
        server.usageJSON = HostedAskFakeServer.usage(askUsed: 300, reset: reset)
        let choices = AskModelSettings(defaults: try AccountSettings(database: try RecapDatabase(path: ":memory:")), keys: AskToolFixture.Keys())
        let model = AskCoordinator(database: fixture.database, service: service(fixture, server, try route(try joined())), choices: choices)
        model.open(); model.draft = "Paused from the sheet"; model.submit(); await model.settle()
        XCTAssertEqual(model.exchanges.last?.state, "failed")
        XCTAssertEqual(model.hostedNotice, HostedCloudUsageNotice.paused(.ask, resetAt: reset))
        XCTAssertNil(model.message)
        XCTAssertEqual(server.putPaths.count, 0)
    }

    func testServerQuotaRefusalBeforeHeadersShowsResetAndDoesNotRetryItself() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let reset: Int64 = 1_800_000_000_000
        server.rounds = [.init(status: 429, json: ["error": "quota-exceeded", "feature": "ask", "reset_at_ms": reset])]
        let service = service(fixture, server, try route(try joined()))
        let exchange = try service.start(question: "Question refused by quota", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Question refused by quota", scope: .everything) else {
            return XCTFail("Expected quota failure")
        }
        let notice = HostedCloudUsageNotice.paused(.ask, resetAt: reset)
        XCTAssertEqual(failure.notice, notice)
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).first)
        XCTAssertEqual(saved.plainError, "\(notice.title). \(notice.detail)")
        XCTAssertEqual(server.putPaths.count, 1, "Ask never resubmits the same exchange automatically")
        XCTAssertEqual(server.ackOutcomes, ["discarded"])
    }

    // MARK: - Privacy gates

    func testOnDeviceOnlyTurnedOnMidExchangeStopsBeforeTheToolAnswerAndNextSend() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined()
        final class Gate: @unchecked Sendable { var onDevice = false }
        let gate = Gate()
        var round = try toolRound("read", try AskTools.json(AskToolFixture.read))
        round.after = { gate.onDevice = true }
        server.rounds = [round, try textResult("Must not be sent")]
        let service = service(fixture, server, try route(store), onDevice: { gate.onDevice })
        let exchange = try service.start(question: "Turn on-device only during this", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Turn on-device only during this", scope: .everything) else {
            return XCTFail("Expected stopped exchange")
        }
        XCTAssertEqual(failure.message, "On-Device Only was turned on. Your question was stopped.")
        XCTAssertEqual(server.putPaths.count, 1, "No further hosted send after On-Device Only turns on")
        XCTAssertEqual(server.ackOutcomes, ["discarded"])
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).first)
        XCTAssertEqual(saved.plainError, failure.message)
    }

    func testLeavingRecapCloudMidExchangeStopsNewSendsAtOnce() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined()
        var round = try toolRound("read", try AskTools.json(AskToolFixture.read))
        round.after = { try? store.leave() }
        server.rounds = [round, try textResult("Must not be sent")]
        let service = service(fixture, server, try route(store))
        let exchange = try service.start(question: "Leave during this", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Leave during this", scope: .everything) else {
            return XCTFail("Expected stopped exchange")
        }
        XCTAssertEqual(failure.message, "Recap Cloud is off. Your question was stopped.")
        XCTAssertEqual(server.putPaths.count, 1)
        XCTAssertEqual(server.ackOutcomes, ["discarded"])
    }

    func testKeptPrivateAndPrivateConversationsStayOutOfHostedToolAnswers() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        // The fixture conversation 1 spans t1 - 60 s ... t1 + 20 min; a private rule covers it.
        try fixture.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAIOrClaude',0)",
                           arguments: [MadeFixture.t1 - 60_000, MadeFixture.t1 + 1_200_000])
        }
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)), try textResult("Nothing shared")]
        let service = service(fixture, server, try route(try joined()))
        let exchange = try service.start(question: "What was private?", scope: .everything, label: "Everything")
        _ = await service.run(exchange, question: "What was private?", scope: .everything)
        let second = try XCTUnwrap(server.putBodies.last)
        let messages = try XCTUnwrap(second["messages"] as? [[String: Any]])
        let toolOutput = try XCTUnwrap(messages.last?["content"] as? String)
        XCTAssertTrue(toolOutput.contains("Conversation not found"))
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: second), as: UTF8.self).contains("banana"),
                       "Kept-private transcript words never reach the hosted relay")
    }

    func testAudioAttachmentBytesNeverTravelAndTextAttachmentsDo() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try textResult("Read it")]
        let service = service(fixture, server, try route(try joined()))
        let audio = AskAttachment(name: "memo.m4a", mimeType: "audio/mp4", bytes: Data([0x01, 0x02, 0xFF, 0xFE]))
        let notes = AskAttachment(name: "notes.txt", mimeType: "text/plain", bytes: Data("Fixture note text".utf8))
        let exchange = try service.start(question: "Read attachments", scope: .everything, label: "Everything", attachments: [audio, notes])
        _ = await service.run(exchange, question: "Read attachments", scope: .everything)
        let first = try XCTUnwrap(server.putBodies.first)
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: first), as: UTF8.self)
        XCTAssertTrue(wire.contains("Fixture note text"))
        XCTAssertFalse(wire.contains(audio.bytes.base64EncodedString()))
        XCTAssertFalse(wire.contains("data:audio"))
    }

    // MARK: - Pre-join and personal-key history

    func testPreJoinAndPersonalKeyThreadHistoryIsNotSentToHostedRelay() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try textResult("Hosted follow-up")]
        let threadID = fixture.exchange.threadID
        try fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE ask_exchange SET asked_at=4000, engine='cloud', state='answered', answer='Personal-key prior secret' WHERE id=?", arguments: [fixture.exchange.id])
        }
        let service = service(fixture, server, try route(try joined(at: 4_500)))
        let exchange = try service.start(question: "New hosted question", scope: .everything, label: "Everything", threadID: threadID)
        _ = await service.run(exchange, question: "New hosted question", scope: .everything)
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: try XCTUnwrap(server.putBodies.first)), as: UTF8.self)
        XCTAssertTrue(wire.contains("New hosted question"))
        XCTAssertFalse(wire.contains("Personal-key prior secret"), "A chat begun with a personal key never sends its history to hosted")
    }

    func testHostedFollowUpKeepsHostedHistoryOnly() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try textResult("Hosted first answer fixture"), try textResult("Hosted second answer")]
        let service = service(fixture, server, try route(try joined(at: 4_500)))
        let first = try service.start(question: "First hosted question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(first, question: "First hosted question", scope: .everything) else { return XCTFail("Expected first answer") }
        let second = try service.start(question: "Second hosted question", scope: .everything, label: "Everything", threadID: first.threadID)
        guard case .answered = await service.run(second, question: "Second hosted question", scope: .everything) else { return XCTFail("Expected second answer") }
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: try XCTUnwrap(server.putBodies[1])), as: UTF8.self)
        XCTAssertTrue(wire.contains("Hosted first answer fixture"))
    }

    func testLeavingReturnsNewQuestionsToTheExistingPersonalPath() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined(active: false)
        let personal = AskFakeHTTP([AskToolFixture.response(text: "Personal path answer")])
        let service = AskService(database: fixture.database, asks: fixture.asks, http: personal, keys: AskToolFixture.Keys(),
                                 provider: .openrouter, hosted: try route(store))
        let exchange = try service.start(question: "Not a member now", scope: .everything, label: "Everything")
        guard case .answered = await service.run(exchange, question: "Not a member now", scope: .everything) else {
            return XCTFail("Expected personal answer")
        }
        XCTAssertEqual(server.requests.count, 0)
        let personalCount = await personal.count()
        XCTAssertEqual(personalCount, 1)
        XCTAssertEqual(try fixture.asks.exchanges(threadID: exchange.threadID).first?.engine, "cloud")
    }

    // MARK: - Lost answers and asking again

    func testLostStreamIsNotRetriedUnderAnotherIdAndPersonCanAskAgain() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [.init(chunks: [try HostedAskFakeServer.delta("Partial fixture answer")])]
        let service = service(fixture, server, try route(try joined()))
        let first = try service.start(question: "First interrupted question", scope: .everything, label: "Everything")
        guard case .hostedFailed = await service.run(first, question: "First interrupted question", scope: .everything) else {
            return XCTFail("A stream without [DONE] is not a final answer")
        }
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first)
        XCTAssertEqual(saved.state, "failed")
        XCTAssertEqual(saved.answer, "Partial fixture answer")
        XCTAssertEqual(server.putPaths.count, 1, "Ask is never resubmitted under a new ID by itself")
        XCTAssertEqual(server.ackOutcomes, ["discarded"])
        XCTAssertEqual(try fixture.asks.exchanges(threadID: first.threadID).count, 1)

        server.rounds = [try textResult("Fresh hosted answer")]
        let second = try service.start(question: "Second question after failure", scope: .everything, label: "Everything")
        guard case .answered = await service.run(second, question: "Second question after failure", scope: .everything) else {
            return XCTFail("Person can ask again")
        }
        XCTAssertNotEqual(second.uid, first.uid)
        XCTAssertEqual(server.putPaths.count, 2)
        XCTAssertTrue(server.putPaths[1].contains(second.uid))
        XCTAssertEqual(server.ackOutcomes, ["discarded", "applied"])
    }

    func testLostConnectionBeforeHeadersShowsPlainMessageAndFreshRetryHasNewExchangeId() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [.init(throwError: URLError(.networkConnectionLost))]
        let service = service(fixture, server, try route(try joined()))
        let first = try service.start(question: "Connection dropped question", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(first, question: "Connection dropped question", scope: .everything) else {
            return XCTFail("Expected interrupted exchange")
        }
        XCTAssertEqual(failure.message, "The connection dropped before Recap Cloud finished. Try again.")
        XCTAssertEqual(server.putPaths.count, 1)
        XCTAssertEqual(server.ackOutcomes, ["discarded"])

        server.rounds = [try textResult("Answer after retry")]
        let second = try service.start(question: "Connection dropped question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(second, question: "Connection dropped question", scope: .everything) else {
            return XCTFail("Expected fresh answer")
        }
        XCTAssertNotEqual(second.uid, first.uid)
        XCTAssertEqual(server.putPaths.count, 2)
        XCTAssertEqual(server.ackOutcomes, ["discarded", "applied"])
    }

    func testStreamErrorFrameFailsWithoutCommittingItsContent() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [.init(chunks: [try HostedAskFakeServer.delta("Almost"), try HostedAskFakeServer.event(["error": "provider-refused"])])]
        let service = service(fixture, server, try route(try joined()))
        let exchange = try service.start(question: "Error frame", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Error frame", scope: .everything) else {
            return XCTFail("Expected error frame failure")
        }
        XCTAssertEqual(failure.message, "Recap Cloud’s AI provider declined this request. Try again.")
        XCTAssertEqual(server.putPaths.count, 1)
    }
}

/// A relay fake for Ask: usage, SSE rounds (one scripted reply per PUT), and acknowledgement receipts.
final class HostedAskFakeServer: AskHTTP, @unchecked Sendable {
    struct Round {
        var status = 200
        var chunks: [Data] = []
        var json: [String: Any]? = nil
        var throwError: Error? = nil
        var after: (() -> Void)? = nil
    }
    var usageJSON = HostedAskFakeServer.usage()
    var rounds: [Round] = []
    var requests: [URLRequest] = []
    var putPaths: [String] = []
    var putBodies: [[String: Any]] = []
    var ackOutcomes: [String] = []
    var usageReads = 0
    private let lock = NSLock()

    static let done = Data("data: [DONE]\n\n".utf8)
    static func event(_ object: [String: Any]) throws -> Data {
        var data = Data("data: ".utf8)
        data.append(try JSONSerialization.data(withJSONObject: object))
        data.append(contentsOf: "\n\n".utf8)
        return data
    }
    static func delta(_ text: String) throws -> Data {
        try event(["choices": [["index": 0, "delta": ["content": text], "finish_reason": NSNull()]]])
    }
    static func finish(_ reason: String) throws -> Data {
        try event(["choices": [["index": 0, "delta": [String: Any](), "finish_reason": reason]]])
    }
    static func usage(askUsed: Int = 0, reset: Int64? = 1_800_000_000_000, stop: String? = nil) -> String {
        let resetJSON = reset.map(String.init) ?? "null"
        let stopJSON = stop.map { "\"\($0)\"" } ?? "null"
        return """
        {"features":["audio","recap","ask","summary"],"stop_reason":\(stopJSON),
        "request_limits":{"ask":{"max_body_bytes":1000000,"max_part_bytes":524288,"max_input_tokens":131072,"max_output_tokens":32768,"max_parts":1},
        "summary":{"max_body_bytes":1000000,"max_part_bytes":65536,"max_input_tokens":16384,"max_output_tokens":16384,"max_parts":1}},
        "audio":{"used":0,"reserved":0,"limit":216000000,"reset_at_ms":\(resetJSON)},
        "recap":{"used":0,"reserved":0,"limit":300,"reset_at_ms":\(resetJSON)},
        "ask":{"used":\(askUsed),"reserved":0,"limit":300,"reset_at_ms":\(resetJSON)},
        "summary":{"used":0,"reserved":0,"limit":400,"reset_at_ms":null}}
        """
    }

    private func response(_ request: URLRequest, status: Int, type: String) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let path = request.url?.path ?? ""
        if path == "/v1/hosted/usage" {
            usageReads += 1
            return (Data(usageJSON.utf8), response(request, status: 200, type: "application/json"))
        }
        if path.hasSuffix("/ack") {
            let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            ackOutcomes.append(body?["outcome"] as? String ?? "")
            return (Data(), response(request, status: 204, type: "application/json"))
        }
        throw URLError(.unsupportedURL)
    }

    func stream(_ request: URLRequest, receive: (HTTPURLResponse, Data) async throws -> Void) async throws -> HTTPURLResponse {
        requests.append(request)
        let path = request.url?.path ?? ""
        putPaths.append(path)
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
        putBodies.append(body)
        let roundIndex = putPaths.count - 1
        guard rounds.indices.contains(roundIndex) else { throw URLError(.badServerResponse) }
        let round = rounds[roundIndex]
        if let error = round.throwError {
            round.after?(); throw error
        }
        let type = round.status == 200 ? "text/event-stream" : "application/json"
        let http = response(request, status: round.status, type: type)
        if round.status != 200 {
            let data = try JSONSerialization.data(withJSONObject: round.json ?? [:])
            try await receive(http, data)
            round.after?()
            return http
        }
        for chunk in round.chunks {
            for byte in chunk {
                try Task.checkCancellation()
                try await receive(http, Data([byte]))
            }
        }
        round.after?()
        return http
    }
}

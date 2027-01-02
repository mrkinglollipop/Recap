import XCTest
@testable import Recap

final class OwnModelClientTests: XCTestCase {
    func testCheckOnlySendsTheKeyToTheEnteredModelsEndpoint() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com/openai")
        let client = OwnModelClient { request, _, _ in
            XCTAssertEqual(request.url?.absoluteString, "https://models.example.com/openai/v1/models")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            return (200, Data(#"{"object":"list","data":[{"id":"model-a","object":"model"},{"id":"model-a","object":"model"}]}"#.utf8))
        }
        let models = try await client.check(endpoint, key: "fixture-token")
        XCTAssertEqual(models.map(\.id), ["model-a"])
    }

    func testCheckDistinguishesPermissionOfflineKeyEmptyAndWrongServer() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let cases: [(Int, String, OwnModelError)] = [
            (401, "arbitrary upstream message", .authentication), (403, "", .authentication),
            (200, #"{"data":[]}"#, .noModels), (200, "<html>Not a model server</html>", .wrongServer),
            (307, "", .wrongServer), (404, "", .wrongServer)
        ]
        for (status, body, expected) in cases {
            let client = OwnModelClient { _, _, _ in (status, Data(body.utf8)) }
            await expect(expected) { _ = try await client.check(endpoint, key: nil) }
        }
        for failure in [OwnModelError.unreachable, .localNetworkDenied] {
            let client = OwnModelClient { _, _, _ in throw failure }
            await expect(failure) { _ = try await client.check(endpoint, key: nil) }
        }
    }

    func testContextLimitRefusesTheWholePromptBeforeSendingIt() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let client = OwnModelClient { _, _, _ in
            XCTFail("Do not upload part of the conversation or an overlong prompt")
            throw OwnModelError.unreachable
        }
        await expect(.contextLimit) {
            _ = try await client.recap(endpoint, key: nil, model: "model-a", context: 1024,
                                       system: "Summarize", input: String(repeating: "fixture context ", count: 100),
                                       schema: #"{"type":"object"}"#, outputCap: 512)
        }
    }

    func testRecapUsesTextJSONInstructionsAndRejectsTruncationEvenWithValidJSON() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let client = OwnModelClient { request, _, _ in
            XCTAssertEqual(request.url?.absoluteString, "https://models.example.com/v1/chat/completions")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let data = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(object["response_format"])
            XCTAssertNil(object["tools"])
            let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
            XCTAssertTrue(messages.first?["content"]?.contains(#"{"type":"object"}"#) == true)
            XCTAssertEqual(messages.last?["content"], "Entire fixture conversation")
            return (200, Data(#"{"choices":[{"finish_reason":"length","message":{"content":"{\"name\":\"Fixture\"}"}}]}"#.utf8))
        }
        await expect(.outputLimit) {
            _ = try await client.recap(endpoint, key: nil, model: "model-a", context: nil, system: "Summarize",
                                       input: "Entire fixture conversation", schema: #"{"type":"object"}"#, outputCap: 512)
        }
    }

    func testPlainTextIsNotARecapAndFencedJSONCanBeParsed() throws {
        XCTAssertThrowsError(try OwnModelClient.recapObject("This is not a JSON object.")) {
            XCTAssertEqual($0 as? OwnModelError, .invalidReply)
        }
        let object = try OwnModelClient.recapObject("```json\n{\"name\":\"Fixture\"}\n```")
        let decoded = try JSONSerialization.jsonObject(with: object) as? [String: String]
        XCTAssertEqual(decoded, ["name": "Fixture"])
    }

    func testThinkingOnlyOllamaLengthIsDistinctAndActionable() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        for (finish, content) in [("length", ""), ("length", "  \n"), ("stop", "")] {
            let reply = try Self.chatResponse(finish: finish, content: content,
                                              reasoning: String(repeating: "thinking ", count: 50))
            let client = OwnModelClient { _, _, _ in (200, reply) }
            await expect(.thinkingOnly) {
                _ = try await client.recap(endpoint, key: nil, model: "fixture", context: 8192, system: "Summarize",
                                           input: "Entire fixture conversation", schema: #"{"type":"object"}"#, outputCap: 512)
            }
        }
        let message = try XCTUnwrap(OwnModelError.thinkingOnly.errorDescription)
        XCTAssertNotEqual(message, OwnModelError.outputLimit.errorDescription)
        XCTAssertNotEqual(message, OwnModelError.invalidReply.errorDescription)
        XCTAssertTrue(message.localizedCaseInsensitiveContains("thinking"))
        XCTAssertTrue(message.localizedCaseInsensitiveContains("non-thinking"))
    }

    func testReasoningContentAliasIsAlsoDetectedAsThinkingOnly() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let reply = try Self.chatResponse(finish: "length", content: "", reasoningContent: "A long chain of thought")
        let client = OwnModelClient { _, _, _ in (200, reply) }
        await expect(.thinkingOnly) {
            _ = try await client.recap(endpoint, key: nil, model: "fixture", context: 8192, system: "Summarize",
                                       input: "Entire fixture conversation", schema: #"{"type":"object"}"#, outputCap: 512)
        }
    }

    func testReasoningWithJSONTextStillKeepsTrueLengthRetry() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let reply = try Self.chatResponse(finish: "length", content: #"{"name":"Fixture"}"#, reasoning: "Some thinking")
        let client = OwnModelClient { _, _, _ in (200, reply) }
        await expect(.outputLimit) {
            _ = try await client.recap(endpoint, key: nil, model: "fixture", context: 8192, system: "Summarize",
                                       input: "Entire fixture conversation", schema: #"{"type":"object"}"#, outputCap: 512)
        }
    }

    func testWarmupStillAcceptsAThinkingOnlyReplyAndReadsTheWindow() async throws {
        actor Requests {
            var paths: [String] = []
            func add(_ path: String) -> Int { paths.append(path); return paths.count }
        }
        let calls = Requests()
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let client = OwnModelClient { request, _, _ in
            let path = request.url?.path ?? ""
            let call = await calls.add(path)
            switch path {
            case "/api/v1/models":
                return (404, Data())
            case "/api/ps":
                let body = call < 4 ? #"{"models":[]}"# : #"{"models":[{"name":"fixture","context_length":16384}]}"#
                return (200, Data(body.utf8))
            case "/v1/chat/completions":
                return (200, try Self.chatResponse(finish: "length", content: "", reasoning: "Warm-up thinking"))
            default:
                XCTFail("Unexpected request path")
                return (404, Data())
            }
        }
        let model = try await client.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil, allowWarmup: true)
        XCTAssertEqual(model.context, 16384)
    }

    func testCheckMapsGatewayStatusesToUnreachableAndKeepsKeyAndWrongServerErrors() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        for status in [502, 503] {
            let client = OwnModelClient { _, _, _ in (status, Data("bad gateway".utf8)) }
            await expect(.unreachable) { _ = try await client.check(endpoint, key: nil) }
        }
        let cases: [(Int, String, OwnModelError)] = [
            (401, "", .authentication), (403, "", .authentication),
            (404, "", .wrongServer), (200, "<html>Not a model server</html>", .wrongServer)
        ]
        for (status, body, expected) in cases {
            let client = OwnModelClient { _, _, _ in (status, Data(body.utf8)) }
            await expect(expected) { _ = try await client.check(endpoint, key: nil) }
        }
    }

    func testOptionalMetadataGatewayStatusesAreUnreachableButMissingRoutesStayOptional() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        for status in [502, 503] {
            for failingPath in ["/api/v1/models", "/api/ps"] {
                let client = OwnModelClient { request, _, _ in
                    request.url?.path == failingPath ? (status, Data()) : (404, Data())
                }
                await expect(.unreachable) {
                    _ = try await client.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil)
                }
            }
        }
        let optional = OwnModelClient { _, _, _ in (404, Data()) }
        let model = try await optional.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil)
        XCTAssertEqual(model.id, "fixture")
        XCTAssertNil(model.context)
    }

    func testChatMapsGatewayStatusesToUnreachable() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        for status in [502, 503] {
            let client = OwnModelClient { _, _, _ in (status, Data()) }
            await expect(.unreachable) {
                _ = try await client.chat(endpoint, key: nil, body: ["model": "fixture"])
            }
        }
    }

    func testHTTPTransportMapsGatewayStatusesFromAnInjectedSender() async throws {
        let endpoint = try OwnModelEndpoint("http://127.0.0.1:1234")
        let probe: OwnModelHTTP.Probe = { _, _ in "127.0.0.1" }
        for status in [502, 503] {
            let sender: OwnModelHTTP.Sender = { request in
                (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            let client = OwnModelClient.withTransport { request, endpoint, purpose, recheck in
                try await OwnModelHTTP.transmit(request, endpoint, purpose, recheck: recheck, probe: probe, sender: sender)
            }
            await expect(.unreachable) { _ = try await client.check(endpoint, key: nil) }
        }
        let sender: OwnModelHTTP.Sender = { request in
            (Data(#"{"object":"list","data":[{"id":"fixture"}]}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        let client = OwnModelClient.withTransport { request, endpoint, purpose, recheck in
            try await OwnModelHTTP.transmit(request, endpoint, purpose, recheck: recheck, probe: probe, sender: sender)
        }
        await expect(.authentication) { _ = try await client.check(endpoint, key: nil) }
    }

    func testOllamaMetadataAddsReasoningEffortNoneToWarmupCheckToolsAndRecap() async throws {
        actor Requests {
            var paths: [String] = []
            func add(_ path: String) -> Int { paths.append(path); return paths.count }
        }
        let calls = Requests()
        let bodies = Box<[[String: Any]]>([])
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let client = OwnModelClient { request, _, _ in
            let path = request.url?.path ?? ""
            let call = await calls.add(path)
            switch path {
            case "/api/v1/models":
                return (404, Data())
            case "/api/ps":
                let body = call < 3 ? #"{"models":[]}"# : #"{"models":[{"name":"fixture","context_length":16384}]}"#
                return (200, Data(body.utf8))
            case "/v1/chat/completions":
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                bodies.value.append(object)
                if object["tools"] != nil {
                    return (200, Data(#"{"choices":[{"finish_reason":"tool_calls","message":{"content":null,"tool_calls":[{"id":"test","type":"function","function":{"name":"recap_tool_check","arguments":"{}"}}]}}]}"#.utf8))
                }
                if object["max_tokens"] as? Int == 1 {
                    return (200, try Self.chatResponse(finish: "stop", content: "OK"))
                }
                return (200, try Self.chatResponse(finish: "stop", content: #"{"name":"Fixture"}"#))
            default:
                XCTFail("Unexpected request path")
                return (404, Data())
            }
        }
        let model = try await client.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil, allowWarmup: true)
        XCTAssertEqual(model.runtime, .ollama)
        XCTAssertEqual(model.context, 16384)
        try await client.checkTools(endpoint, key: nil, model: model)
        _ = try await client.recap(endpoint, key: nil, model: model.id, context: model.context,
                                   system: "Summarize", input: "Entire fixture conversation",
                                   schema: #"{"type":"object"}"#, outputCap: 512, runtime: model.runtime)
        let sent = bodies.value
        XCTAssertEqual(sent.count, 3)
        XCTAssertTrue(sent.allSatisfy { $0["reasoning_effort"] as? String == "none" },
                      "Detected Ollama gets reasoning_effort none for warm-up, checkTools and recap")
    }

    func testLMStudioAndUnknownServersGetNoReasoningEffortControl() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let bodies = Box<[[String: Any]]>([])
        let lm = OwnModelClient { request, _, _ in
            switch request.url?.path {
            case "/api/v1/models":
                return (200, Data(#"{"models":[{"key":"fixture","type":"llm","loaded_instances":[{"id":"fixture","config":{"context_length":16384}}]}]}"#.utf8))
            case "/v1/chat/completions":
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                bodies.value.append(object)
                return (200, try Self.chatResponse(finish: "stop", content: #"{"name":"Fixture"}"#))
            case "/api/ps":
                XCTFail("LM Studio metadata must not send an Ollama probe")
                return (404, Data())
            default: return (404, Data())
            }
        }
        let lmModel = try await lm.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil)
        XCTAssertNil(lmModel.runtime)
        _ = try await lm.recap(endpoint, key: nil, model: lmModel.id, context: lmModel.context,
                               system: "Summarize", input: "Entire fixture conversation",
                               schema: #"{"type":"object"}"#, outputCap: 512, runtime: lmModel.runtime)
        let unknown = OwnModelClient { request, _, _ in
            switch request.url?.path {
            case "/v1/chat/completions":
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                bodies.value.append(object)
                return (200, try Self.chatResponse(finish: "stop", content: #"{"name":"Fixture"}"#))
            default: return (404, Data())
            }
        }
        let unknownModel = try await unknown.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil)
        XCTAssertNil(unknownModel.runtime)
        _ = try await unknown.recap(endpoint, key: nil, model: unknownModel.id, context: unknownModel.context,
                                    system: "Summarize", input: "Entire fixture conversation",
                                    schema: #"{"type":"object"}"#, outputCap: 512, runtime: unknownModel.runtime)
        let sent = bodies.value
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.allSatisfy { $0["reasoning_effort"] == nil })
    }

    func testOllamaReasoningControlStillHandlesRecordedTerminalReasoningReply() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let body = Box<[String: Any]?>(nil)
        let recorded = Data(#"{"choices":[{"finish_reason":"length","message":{"content":"","reasoning":"A recorded thinking trace"}}]}"#.utf8)
        let client = OwnModelClient { request, _, _ in
            body.value = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            return (200, recorded)
        }
        await expect(.thinkingOnly) {
            _ = try await client.recap(endpoint, key: nil, model: "fixture", context: 8192, system: "Summarize",
                                       input: "Entire fixture conversation", schema: #"{"type":"object"}"#, outputCap: 512,
                                       runtime: .ollama)
        }
        XCTAssertEqual(body.value?["reasoning_effort"] as? String, "none")
    }

    func testRuntimeIsTransientInSavedModelEncoding() throws {
        let model = OwnModelDescription(id: "fixture", context: 8192, toolCalls: true, runtime: .ollama)
        let data = try JSONEncoder().encode(model)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("runtime"))
        let decoded = try JSONDecoder().decode(OwnModelDescription.self, from: data)
        XCTAssertEqual(decoded, OwnModelDescription(id: "fixture", context: 8192, toolCalls: true))
        XCTAssertNil(decoded.runtime)
    }

    private static func chatResponse(finish: String, content: String?,
                                     reasoning: String? = nil, reasoningContent: String? = nil) throws -> Data {
        var message: [String: Any] = [:]
        if let content { message["content"] = content } else { message["content"] = NSNull() }
        if let reasoning { message["reasoning"] = reasoning }
        if let reasoningContent { message["reasoning_content"] = reasoningContent }
        return try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": finish, "message": message]]
        ])
    }


    func testOllamaWarmupUsesOnlyTheSelectedModelAndReadsItsEffectiveWindow() async throws {
        actor Requests {
            var paths: [String] = []
            func add(_ path: String) -> Int { paths.append(path); return paths.count }
        }
        let calls = Requests()
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let client = OwnModelClient { request, _, _ in
            let path = request.url?.path ?? ""
            let call = await calls.add(path)
            switch path {
            case "/api/v1/models":
                return (404, Data())
            case "/api/ps":
                let body = call < 4 ? #"{"models":[]}"# : #"{"models":[{"name":"fixture","context_length":16384}]}"#
                return (200, Data(body.utf8))
            case "/v1/chat/completions":
                let decoded = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
                XCTAssertEqual(decoded?["model"] as? String, "fixture")
                XCTAssertEqual(decoded?["max_tokens"] as? Int, 1)
                return (200, Data(#"{"choices":[{"message":{"content":"OK"},"finish_reason":"length"}]}"#.utf8))
            default:
                XCTFail("Unexpected request path")
                return (404, Data())
            }
        }
        let model = try await client.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil, allowWarmup: true)
        XCTAssertEqual(model.context, 16384)
        let paths = await calls.paths
        XCTAssertEqual(paths.filter { $0 == "/v1/chat/completions" }.count, 1)
    }
    func testAtWindowLimitIsNotAcceptedAsACompletedRecap() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        let client = OwnModelClient { _, _, _ in
            (200, Data(#"{"usage":{"prompt_tokens":4000},"choices":[{"message":{"content":"{\"title\":\"Fixture\"}"},"finish_reason":"stop"}]}"#.utf8))
        }
        await expect(.contextLimit) {
            _ = try await client.recap(endpoint, key: nil, model: "fixture", context: 4096, system: "Summarize",
                                       input: "A synthetic sample", schema: #"{"type":"object"}"#, outputCap: 512)
        }
    }

    func testARevokedRouteStopsLaterMetadataAndWarmupRequests() async throws {
        let endpoint = try OwnModelEndpoint("https://models.example.com")
        actor Requests {
            var count = 0
            func record() { count += 1 }
        }
        let requests = Requests()
        let revoked = Revocation()
        let client = OwnModelClient { _, _, _ in
            await requests.record()
            revoked.close()
            return (404, Data())
        }.gated { revoked.isOpen }
        do {
            _ = try await client.metadata(.init(id: "fixture"), endpoint: endpoint, key: nil, allowWarmup: true)
            XCTFail("The cancelled route should not send a second request")
        } catch is CancellationError {
            let count = await requests.count
            XCTAssertEqual(count, 1)
        }
    }

    func testLocalProbeRechecksGateBeforeSendingModelContent() async throws {
        let endpoint = try OwnModelEndpoint("https://192.168.1.20:1234")
        let gate = Flag(); gate.value = true
        let sent = Box<[URLRequest]>([])
        let sender: OwnModelHTTP.Sender = { request in
            sent.value.append(request)
            let data = Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"summary\":\"ok\"}"}}]}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let probe: OwnModelHTTP.Probe = { _, _ in
            gate.value = false
            return "192.168.1.20"
        }
        let client = OwnModelClient.withTransport { request, endpoint, purpose, recheck in
            try await OwnModelHTTP.transmit(request, endpoint, purpose, recheck: recheck, probe: probe, sender: sender)
        }.gated { gate.value }
        do {
            _ = try await client.recap(endpoint, key: nil, model: "fixture", context: 8192, system: "Summarize",
                                       input: "Private fixture words", schema: #"{"type":"object"}"#, outputCap: 256)
            XCTFail("The closed gate must stop the request after the probe")
        } catch is CancellationError {}
        XCTAssertTrue(sent.value.isEmpty, "No model content may be sent after the gate closes during the local probe")
    }

    func testCancellationDuringLocalProbeStopsRequestBeforeSending() async throws {
        let endpoint = try OwnModelEndpoint("https://192.168.1.20:1234")
        let sent = Box(0)
        let (signals, continuation) = AsyncStream<Void>.makeStream()
        let probe: OwnModelHTTP.Probe = { _, _ in
            continuation.yield(())
            try? await Task.sleep(for: .seconds(5))
            return "192.168.1.20"
        }
        let sender: OwnModelHTTP.Sender = { request in
            sent.value += 1
            let data = Data(#"{"object":"list","data":[{"id":"model-a"}]}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = OwnModelClient.withTransport { request, endpoint, purpose, recheck in
            try await OwnModelHTTP.transmit(request, endpoint, purpose, recheck: recheck, probe: probe, sender: sender)
        }.gated { true }
        let task = Task { try await client.check(endpoint, key: nil) }
        var iterator = signals.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation during the probe must stop the request")
        } catch is CancellationError {}
        XCTAssertEqual(sent.value, 0, "The sender must not run after cancellation during the probe")
    }

    private final class Revocation: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        var isOpen: Bool { lock.withLock { !closed } }
        func close() { lock.withLock { closed = true } }
    }
    private func expect(_ error: OwnModelError, _ operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected \(error)", file: file, line: line)
        } catch let received as OwnModelError {
            XCTAssertEqual(received, error, file: file, line: line)
        } catch {
            XCTFail("Unexpected error type", file: file, line: line)
        }
    }
}
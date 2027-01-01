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
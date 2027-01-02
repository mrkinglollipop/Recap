import Foundation
import XCTest
@testable import Recap

final class OwnModelSummaryTests: XCTestCase {
    private static let schema: ProviderJSON = .object([
        "type": .string("object"), "additionalProperties": .bool(false),
        "required": .array([.string("summary")]),
        "properties": .object(["summary": .object(["type": .string("string")])])
    ])

    private func paidRequest() -> StructuredRequest {
        var request = StructuredRequest(model: ClaudeAPI.models[1], system: "Summarize from the input.",
                                       input: "A fixture summary input.", schemaName: "topic_summary", schema: Self.schema)
        request.provider = .anthropic
        request.effort = .low
        return request
    }

    private struct OtherRoute: TopicSummaryClient {
        let called: Box<Int>
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            called.value += 1
            return .init(json: .object(["summary": .string("Cloud fixture")]), usage: .init(),
                         cost: .unknown, responseID: nil, outcome: .completed)
        }
        func hostedSummaryActive(schemaName: String) async -> Bool { true }
    }

    func testSummaryUsesOnlyTheBoundEndpointWhileOtherSummaryRoutesAreAvailable() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let id = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com/proxy"),
                                        model: .init(id: "fixture", context: 8192), key: nil)
        let nextCalls = Box(0), ownCalls = Box(0)
        let client = OwnModelClient { request, _, _ in
            ownCalls.value += 1
            XCTAssertEqual(request.url?.absoluteString, "https://desk.example.com/proxy/v1/chat/completions")
            let body = try XCTUnwrap(request.httpBody)
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("A fixture summary input."))
            return (200, Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"summary\":\"A fixture summary\"}"}}]}"#.utf8))
        }
        let router = OwnModelSummaryRouter(next: OtherRoute(called: nextCalls), selection: selection,
                                           onDeviceOnly: { false }, client: client)
        var requested = StructuredRequest(model: OwnModelSelection.modelID(id), system: "Summarize from the input.",
                                          input: "A fixture summary input.", schemaName: "topic_summary", schema: .object([:]))
        requested.provider = .ownModel
        let active = await router.hostedSummaryActive(schemaName: "topic_summary")
        XCTAssertFalse(active)
        let first = try await router.summarize(requested)
        XCTAssertEqual(first.json?["summary"]?.string, "A fixture summary")
        XCTAssertEqual(first.cost.microUSD, 0)
        XCTAssertEqual(ownCalls.value, 1)
        XCTAssertEqual(nextCalls.value, 0)

        try selection.deactivate()
        do {
            _ = try await router.summarize(requested)
            XCTFail("A formerly selected route must not fall through")
        } catch OwnModelError.selectionChanged {}
        XCTAssertEqual(ownCalls.value, 1)
        XCTAssertEqual(nextCalls.value, 0)

        requested.provider = .anthropic
        requested.model = "cloud-fixture"
        let ordinary = try await router.summarize(requested)
        XCTAssertEqual(ordinary.json?["summary"]?.string, "Cloud fixture")
        XCTAssertEqual(nextCalls.value, 1)
    }

    func testSummaryThinkingOnlySurfacesItsOwnErrorWithoutRetryingAsIncomplete() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let id = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com/proxy"),
                                        model: .init(id: "fixture", context: 8192), key: nil)
        let calls = Box(0)
        let client = OwnModelClient { request, _, _ in
            calls.value += 1
            XCTAssertEqual(request.url?.absoluteString, "https://desk.example.com/proxy/v1/chat/completions")
            return (200, try JSONSerialization.data(withJSONObject: [
                "choices": [["finish_reason": "length", "message": ["content": "", "reasoning": "A long thought"]]]
            ]))
        }
        let router = OwnModelSummaryRouter(next: OtherRoute(called: Box(0)), selection: selection,
                                           onDeviceOnly: { false }, client: client)
        var requested = StructuredRequest(model: OwnModelSelection.modelID(id), system: "Summarize from the input.",
                                          input: "A fixture summary input.", schemaName: "topic_summary", schema: .object([:]))
        requested.provider = .ownModel
        do {
            _ = try await router.summarize(requested)
            XCTFail("Thinking-only output must not be treated as an incomplete max_tokens reply")
        } catch let error as OwnModelError {
            XCTAssertEqual(error, .thinkingOnly)
        }
        XCTAssertEqual(calls.value, 1)
    }

    func testSummaryFromDetectedOllamaSendsReasoningEffortNone() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let id = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"),
                                        model: .init(id: "fixture"), key: nil)
        let bodies = Box<[[String: Any]]>([])
        let client = OwnModelClient { request, _, _ in
            switch request.url?.path {
            case "/api/ps":
                return (200, Data(#"{"models":[{"name":"fixture","context_length":32768}]}"#.utf8))
            case "/v1/chat/completions":
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                bodies.value.append(object)
                return (200, Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"summary\":\"Fixture\"}"}}]}"#.utf8))
            default: return (404, Data())
            }
        }
        let router = OwnModelSummaryRouter(next: OtherRoute(called: Box(0)), selection: selection,
                                           onDeviceOnly: { false }, client: client)
        var requested = StructuredRequest(model: OwnModelSelection.modelID(id), system: "Summarize from the input.",
                                          input: "A fixture summary input.", schemaName: "topic_summary", schema: .object([:]))
        requested.provider = .ownModel
        let result = try await router.summarize(requested)
        XCTAssertEqual(result.json?["summary"]?.string, "Fixture")
        XCTAssertEqual(bodies.value.count, 1)
        XCTAssertEqual(bodies.value.first?["reasoning_effort"] as? String, "none")
    }

    func testSummaryVisibleJSONCutByLengthStillReturnsIncompleteForRetry() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let id = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com/proxy"),
                                        model: .init(id: "fixture", context: 8192), key: nil)
        let client = OwnModelClient { _, _, _ in
            (200, Data(#"{"choices":[{"finish_reason":"length","message":{"content":"{\"summary\":\"Fixture\"}"}}]}"#.utf8))
        }
        let router = OwnModelSummaryRouter(next: OtherRoute(called: Box(0)), selection: selection,
                                           onDeviceOnly: { false }, client: client)
        var requested = StructuredRequest(model: OwnModelSelection.modelID(id), system: "Summarize from the input.",
                                          input: "A fixture summary input.", schemaName: "topic_summary", schema: .object([:]))
        requested.provider = .ownModel
        let result = try await router.summarize(requested)
        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(result.stopReason, "max_tokens")
    }

    func testActivatingOwnModelDuringFirstPaidResponseStopsPaidRetryAndFallback() async throws {
        for fallback in [false, true] {
            let fixture = try QueueFixture()
            let defaults = try AccountSettings(database: fixture.database)
            let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
            let keys = ClaudeFixtureKeys()
            defaults.set(fallback, forKey: ClaudeAccounts.fallbackKey)
            if fallback { keys.values["2"] = nil }
            let success = ClaudeProviderTests.response(content: [["type": "text", "text": #"{"summary":"Paid fixture"}"#]],
                                                       model: ClaudeAPI.models[1])
            let http = SummaryFixtureHTTP(during: { count in
                if count == 1 {
                    _ = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"),
                                               model: .init(id: "fixture"), key: nil)
                }
            }, respond: { count, request in
                if count == 1 {
                    return (Data(#"{"error":{"type":"authentication_error"}}"#.utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                }
                return (success, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            let personal = CloudTopicSummaryClient(keys: keys, http: http, defaults: defaults)
            let router = OwnModelSummaryRouter(next: personal, selection: selection, onDeviceOnly: { false })
            do {
                _ = try await router.summarize(paidRequest())
                XCTFail("Selecting a personal model during the response must stop the paid retry (fallback \(fallback))")
            } catch let error as HostedSummaryError {
                XCTAssertEqual(error, .routeChanged)
            }
            XCTAssertEqual(http.requests.count, 1, "No second account or fallback call may be sent (fallback \(fallback))")
        }
    }

    func testPaidAccountRetryStillRunsWhenSelectionDoesNotChange() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let keys = ClaudeFixtureKeys()
        defaults.set(false, forKey: ClaudeAccounts.fallbackKey)
        let success = ClaudeProviderTests.response(content: [["type": "text", "text": #"{"summary":"Paid fixture"}"#]],
                                                   model: ClaudeAPI.models[1])
        let http = SummaryFixtureHTTP(respond: { count, request in
            if count == 1 {
                return (Data(#"{"error":{"type":"authentication_error"}}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            return (success, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let personal = CloudTopicSummaryClient(keys: keys, http: http, defaults: defaults)
        let router = OwnModelSummaryRouter(next: personal, selection: selection, onDeviceOnly: { false })
        let result = try await router.summarize(paidRequest())
        XCTAssertEqual(result.json?["summary"]?.string, "Paid fixture")
        XCTAssertEqual(http.requests.count, 2)
        XCTAssertEqual(http.requests.map { $0.value(forHTTPHeaderField: "x-api-key") }, ["fixture-one", "fixture-two"])
    }

    func testRollupAndTopicSettingsUsePersonalSelectionWithoutChangingIndependentLanes() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let links = ConversationBuilder.JobSettings.forUse(.links, defaults: defaults)
        let id = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"),
                                        model: .init(id: "fixture"), key: nil)
        let settings = ConversationBuilder.JobSettings.current(defaults: defaults)
        for kind in ["day", "week"] {
            let rollup = settings.forKind(kind)
            XCTAssertEqual(rollup.provider, "own_model")
            XCTAssertEqual(rollup.model, OwnModelSelection.modelID(id))
            XCTAssertEqual(rollup.effort, ProcessingEffort.none.rawValue)
        }
        XCTAssertEqual(ConversationBuilder.JobSettings.forUse(.topics, defaults: defaults).model, OwnModelSelection.modelID(id))
        XCTAssertEqual(ConversationBuilder.JobSettings.forUse(.links, defaults: defaults), links)
    }
}

private final class SummaryFixtureHTTP: AskHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []
    private let during: (Int) throws -> Void
    private let respond: (Int, URLRequest) -> (Data, HTTPURLResponse)

    init(during: @escaping (Int) throws -> Void = { _ in },
         respond: @escaping (Int, URLRequest) -> (Data, HTTPURLResponse)) {
        self.during = during
        self.respond = respond
    }

    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock()
        stored.append(request)
        let count = stored.count
        lock.unlock()
        try during(count)
        return respond(count, request)
    }
}
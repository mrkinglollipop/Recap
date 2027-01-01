import Foundation
import XCTest
@testable import Recap

final class OwnModelSummaryTests: XCTestCase {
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
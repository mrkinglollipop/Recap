import XCTest
@testable import Recap

final class OwnModelQueueTests: XCTestCase {
    func testUnavailableComputerLeavesLocalJobQueuedAndDoesNotBuyACloudRequest() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let route = try selection.activate(endpoint: OwnModelEndpoint("https://computer.example.com"),
                                           model: .init(id: "fixture-model", context: 8192), key: nil)
        let settings = ConversationBuilder.JobSettings(provider: "own_model", model: OwnModelSelection.modelID(route), effort: "none")
        fixture.settings = settings
        let conversation = try fixture.conversation([("Synthetic meeting", t0, t0 + 5_000)])
        let cloud = FakeProcessingHTTP { _, _ in XCTFail("Personal-model jobs must not use any cloud key"); return (Data(), 500, [:]) }
        let client = OwnModelClient { _, _, _ in throw OwnModelError.unreachable }
        let transport = ProcessingTransport(queue: fixture.queue, http: cloud, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now },
                                            defaults: defaults, ownModel: selection, ownModelClient: client)
        try await transport.launch()
        let queued = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(queued.state, "queued")
        XCTAssertEqual(queued.error?.split(separator: ";").first, "own_model_waiting")
        XCTAssertEqual(queued.attempts, 0)
        XCTAssertGreaterThan(queued.nextAttemptAt, fixture.now)
        XCTAssertTrue(cloud.uploads.isEmpty)
    }

    func testOnDeviceOnlyDoesNotPrepareOrReachPersonalModel() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let route = try selection.activate(endpoint: OwnModelEndpoint("https://computer.example.com"),
                                           model: .init(id: "fixture-model"), key: nil)
        fixture.settings = .init(provider: "own_model", model: OwnModelSelection.modelID(route), effort: "none")
        let conversation = try fixture.conversation([("Synthetic meeting", t0, t0 + 5_000)])
        let cloud = FakeProcessingHTTP { _, _ in XCTFail("Privacy switch must block cloud requests"); return (Data(), 500, [:]) }
        let client = OwnModelClient { _, _, _ in
            XCTFail("Privacy switch must block personal requests too")
            throw OwnModelError.unreachable
        }
        let transport = ProcessingTransport(queue: fixture.queue, http: cloud, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { true }, now: { fixture.now },
                                            defaults: defaults, ownModel: selection, ownModelClient: client)
        try await transport.launch()
        let queued = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(queued.state, "queued")
        XCTAssertNil(queued.requestBody)
    }
}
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
        try fixture.write { db in
            try db.execute(sql: "UPDATE job SET error='invalid_schema;malformed=1' WHERE target=?", arguments: [String(conversation)])
        }
        let cloud = FakeProcessingHTTP { _, _ in XCTFail("Personal-model jobs must not use any cloud key"); return (Data(), 500, [:]) }
        let available = Flag()
        let client = OwnModelClient { request, _, _ in
            guard available.value else { throw OwnModelError.unreachable }
            switch request.url?.path {
            case "/api/v1/models":
                return (200, Data(#"{"models":[{"key":"fixture-model","type":"llm","loaded_instances":[{"id":"fixture-model","config":{"context_length":32768}}]}]}"#.utf8))
            case "/v1/chat/completions":
                XCTAssertEqual(request.url?.host(), "computer.example.com")
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Synthetic meeting"))
                let content = extraction(items: [XItem(text: "A recovered recap")])
                return (200, try JSONSerialization.data(withJSONObject: [
                    "choices": [["message": ["content": content], "finish_reason": "stop"]]
                ]))
            default: return (404, Data())
            }
        }
        let transport = ProcessingTransport(queue: fixture.queue, http: cloud, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now },
                                            defaults: defaults, ownModel: selection, ownModelClient: client)
        try await transport.launch()
        let queued = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(queued.state, "queued")
        XCTAssertEqual(queued.error, "own_model_waiting;malformed=1")
        XCTAssertEqual(queued.attempts, 0)
        XCTAssertGreaterThan(queued.nextAttemptAt, fixture.now)
        XCTAssertTrue(cloud.uploads.isEmpty)

        available.value = true
        await transport.ownModelForegrounded()
        try await transport.launch()
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["A recovered recap"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE provider='own_model'"), 1)
        XCTAssertTrue(cloud.uploads.isEmpty)
    }

    func testConversationMadePrivateBeforeSendDoesNotProbeComputer() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let route = try selection.activate(endpoint: OwnModelEndpoint("https://computer.example.com"),
                                           model: .init(id: "fixture-model"), key: nil)
        fixture.settings = .init(provider: "own_model", model: OwnModelSelection.modelID(route), effort: "none")
        let conversation = try fixture.conversation([("Synthetic meeting", t0, t0 + 5_000)])
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES(?,?,?,?,?)",
                           arguments: [UUID().uuidString, t0, t0 + 10_000, RulePrivateLevel.noCloudAI.rawValue, 0])
        }
        let cloud = FakeProcessingHTTP { _, _ in XCTFail("A kept-private recap must not reach cloud"); return (Data(), 500, [:]) }
        let client = OwnModelClient { _, _, _ in
            XCTFail("A kept-private recap must not reach the personal model")
            throw OwnModelError.unreachable
        }
        let transport = ProcessingTransport(queue: fixture.queue, http: cloud, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now },
                                            defaults: defaults, ownModel: selection, ownModelClient: client)
        try await transport.launch()
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "failed")
        XCTAssertEqual(job.error, "Kept private")
        XCTAssertNil(job.requestBody)
    }
    func testPersonalModelBlocksNewServerRecapSendsWithoutChangingTheTranscriptionMode() throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let session = AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false)
        fixture.testPilot.value = .on
        XCTAssertTrue(defaults.set(ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey))
        func enabled() throws -> Bool {
            try fixture.database.queue.read { try ServerFirstRecapPolicy.dispatchEnabled($0, session: { session }) }
        }
        XCTAssertTrue(try enabled())
        try selection.activate(endpoint: OwnModelEndpoint("https://computer.example.com"), model: .init(id: "fixture"), key: nil)
        XCTAssertFalse(try enabled())
        XCTAssertEqual(try fixture.database.queue.read { try ServerProcessingEngine.modeInForce($0, session: { session }) }, .serverOnly)
        try selection.deactivate()
        XCTAssertTrue(try enabled())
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

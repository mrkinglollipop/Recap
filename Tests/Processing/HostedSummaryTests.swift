import XCTest
import GRDB
@testable import Recap

/// Hosted summary routing: every background summary writer uses summary jobs with the 400/24 h allowance
/// while a membership is active, and keeps the existing personal-key path otherwise.
final class HostedSummaryTests: XCTestCase {
    private let configInfo: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    private static let schema: ProviderJSON = .object([
        "type": .string("object"), "additionalProperties": .bool(false),
        "required": .array([.string("summary")]),
        "properties": .object(["summary": .object(["type": .string("string")])])
    ])

    private func request(_ schemaName: String = "topic_summary", input: String = "Fixture input.", system: String = "Fixture system.") -> StructuredRequest {
        var request = StructuredRequest(model: "fixture-model", system: system, input: input, schemaName: schemaName, schema: Self.schema)
        request.hostedSourceCheck = { _ in } // Only synthetic, explicitly supplied text in transport tests.
        return request
    }

    private func changedUsage(used: Int = 0, reset: Int64? = nil, stop: String? = nil, limit: [String: Any]? = nil) throws -> String {
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        var summary = try XCTUnwrap(usage["summary"] as? [String: Any])
        summary["used"] = used
        summary["reset_at_ms"] = reset.map { $0 as Any } ?? NSNull()
        usage["summary"] = summary
        usage["stop_reason"] = stop.map { $0 as Any } ?? NSNull()
        if let limit {
            var limits = try XCTUnwrap(usage["request_limits"] as? [String: Any])
            limits["summary"] = limit
            usage["request_limits"] = limits
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
    }

    private final class Harness {
        let config: HostedCloudConfiguration
        let items = FakeArchiveSecItems()
        let store: HostedCloudMembershipStore
        let root: URL
        let jobs: HostedJobStore
        let server = FakeHostedServer()
        let personal = RecordingSummaryClient()
        let router: HostedSummaryRouter
        init(info: [String: Any], active: Bool = true, joinedAt: Int64 = 0, now: @escaping () -> Int64 = { 1_800_000_000_000 },
             onDeviceOnly: @escaping @Sendable () -> Bool = { false },
             transport: ((FakeHostedServer) -> AccountHTTPTransport)? = nil) throws {
            config = try XCTUnwrap(HostedCloudConfiguration(info: info))
            store = HostedCloudMembershipStore(items: items)
            try store.save(HostedCloudMembership(origin: config.origin,
                session: AccountSession(token: "hosted-token", accountID: "fixture-account", appleUser: "fixture-user", created: true),
                joinedAt: joinedAt, active: active))
            root = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-summary-\(UUID().uuidString)", isDirectory: true)
            jobs = HostedJobStore(root: root)
            let executor = HostedSummaryExecutor(configuration: config, membershipStore: store, jobStore: jobs,
                                                 http: transport?(server) ?? server,
                                                 now: now, onDeviceOnly: onDeviceOnly, pollInterval: .milliseconds(5), timeout: .seconds(2))
            router = HostedSummaryRouter(personal: personal, hosted: executor, configuration: config, membershipStore: store,
                                         onDeviceOnly: onDeviceOnly, now: now)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func join(active: Bool = true, joinedAt: Int64 = 0) throws {
            try store.save(HostedCloudMembership(origin: config.origin,
                session: AccountSession(token: "hosted-token", accountID: "fixture-account", appleUser: "fixture-user", created: true),
                joinedAt: joinedAt, active: active))
        }
    }

    // MARK: - Routing


    func testEndedMembershipOrAServerWithoutSummaryLeavesSummariesToThePersonalRoute() throws {
        let h = try Harness(info: configInfo, now: { 1_800_000_000_000 })
        var member = try XCTUnwrap(try h.store.read())
        if case .hosted = h.router.claimSummaryRoute(schemaName: "topic_summary") {} else {
            XCTFail("An active membership with unknown offers routes summaries to Recap Cloud.")
        }
        member.endsAt = 1_800_000_000_000  // Exactly the end moment.
        try h.store.save(member)
        XCTAssertEqual(h.router.claimSummaryRoute(schemaName: "topic_summary"), .personal)
        XCTAssertEqual(h.router.claimSummaryRoute(schemaName: "profile_facts"), .personal)

        member.endsAt = nil
        member.offeredFeatures = ["audio"]
        try h.store.save(member)
        XCTAssertEqual(h.router.claimSummaryRoute(schemaName: "topic_summary"), .personal)

        member.offeredFeatures = ["audio", "summary"]
        try h.store.save(member)
        if case .hosted = h.router.claimSummaryRoute(schemaName: "topic_summary") {} else {
            XCTFail("A server that offers summary still routes summaries to Recap Cloud.")
        }
    }

    func testActiveMembershipSendsEachSummaryWriterKindAsAHostedSummaryJobWithoutPersonalClient() async throws {
        let h = try Harness(info: configInfo, now: { 1_800_000_000_000 })
        h.server.dayResult = #"{"summary":"Hosted fixture summary."}"#
        let names = ["topic_summary", "profile_facts", "profile_sections", "template_result", "template_idea", "topic_groups"]
        for (index, name) in names.enumerated() {
            let result = try await h.router.summarize(request(name, input: "Fixture input \(index)."))
            XCTAssertEqual(result.json?["summary"]?.string, "Hosted fixture summary.")
        }
        XCTAssertEqual(h.server.putKinds, Array(repeating: "summary", count: names.count))
        XCTAssertEqual(h.server.ackOutcomes, Array(repeating: "applied", count: names.count))
        XCTAssertTrue(h.personal.requests.isEmpty, "No summary writer may spend the person's own key while hosted is active")
        let put = try XCTUnwrap(h.server.putRequests.first)
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer hosted-token")
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(put.httpBody)) as? [String: Any])
        XCTAssertEqual(envelope["kind"] as? String, "summary")
        let requests = try XCTUnwrap(envelope["requests"] as? [[String: Any]])
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(Set(requests[0].keys), ["messages", "max_tokens", "response_format"])
        XCTAssertEqual((requests[0]["messages"] as? [[String: Any]])?.compactMap { $0["role"] as? String }, ["system", "user"])
        XCTAssertNil(requests[0]["reasoning_effort"])
    }

    func testTopicTidyAndInactiveMembershipKeepThePersonalKeyPath() async throws {
        let h = try Harness(info: configInfo)
        h.personal.result = StructuredResult(json: .object(["summary": .string("Personal")]), usage: ProviderUsage(),
                                             cost: ProviderCost(microUSD: 1, source: .provider), responseID: nil, outcome: .completed)
        _ = try await h.router.summarize(request("topic_tidy"))
        XCTAssertEqual(h.personal.requests.count, 1)
        XCTAssertTrue(h.server.putRequests.isEmpty, "Whole-library Topic Tidy is outside hosted v1")
        try h.join(active: false)
        _ = try await h.router.summarize(request("topic_summary"))
        XCTAssertEqual(h.personal.requests.count, 2)
        XCTAssertTrue(h.server.putRequests.isEmpty, "Leaving returns summary writers to the existing path")
    }

    func testFactoryKeepsOrdinaryBuildsUnchangedAndWrapsHostedBuilds() throws {
        let fixture = try QueueFixture(onDisk: true)
        let defaults = try AccountSettings(database: fixture.database)
        let plain = RecordingSummaryClient()
        let ordinary = HostedSummaryRouter.wrap(plain, database: fixture.database, defaults: defaults, info: [:])
        XCTAssertTrue(ordinary is OwnModelSummaryRouter)
        let root = try XCTUnwrap(fixture.database.storageRoot)
        defer { try? FileManager.default.removeItem(at: root.appendingPathComponent("hosted-summary-jobs", isDirectory: true)) }
        let hosted = HostedSummaryRouter.wrap(plain, database: fixture.database, defaults: defaults, info: configInfo)
        XCTAssertTrue(hosted is OwnModelSummaryRouter)
        XCTAssertTrue((hosted as? OwnModelSummaryRouter)?.next is HostedSummaryRouter)
    }

    func testHostedTopicClaimDoesNotFallBackToPersonalAfterLeaving() async throws {
        let fixture = try QueueFixture()
        let topics = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let topic = try topics.createTopic(title: "Fixture")
        let defaults = try AccountSettings(database: fixture.database)
        let h = try Harness(info: configInfo, now: { fixture.now })
        let service = TopicSummaryService(database: fixture.database, defaults: defaults, client: h.router,
                                          now: { fixture.now }, beforeSend: { try! h.store.leave() })
        do {
            _ = try await service.regenerate(topic: topic, automatic: true)
            XCTFail("A hosted claim must stop when the membership ends")
        } catch let error as HostedSummaryError {
            XCTAssertTrue(error.unsent)
        }
        XCTAssertTrue(h.server.putRequests.isEmpty)
        XCTAssertTrue(h.personal.requests.isEmpty)
        let attempts = try await fixture.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM topic_summary_attempt") }
        XCTAssertEqual(attempts, 0)
    }

    func testOnDeviceOnlyDoesNotSendToPersonalClientWithoutMembership() async throws {
        let h = try Harness(info: configInfo, active: false, onDeviceOnly: { true })
        do {
            _ = try await h.router.summarize(request())
            XCTFail("On-Device Only must stop personal requests too")
        } catch let error as HostedSummaryError {
            XCTAssertTrue(error.unsent)
        }
        XCTAssertTrue(h.server.putRequests.isEmpty)
        XCTAssertTrue(h.personal.requests.isEmpty)
    }
    func testSelectingOwnModelDuringHostedSummaryStopsTheNextHostedCall() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        let h = try Harness(info: configInfo, transport: { server in
            HostedSummaryHook(server: server) {
                _ = try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"),
                                           model: .init(id: "fixture"), key: nil)
            }
        })
        let router = OwnModelSummaryRouter(next: h.router, selection: selection, onDeviceOnly: { false })
        do {
            _ = try await router.summarize(request())
            XCTFail("Selecting a personal model during a hosted job must stop the next hosted call")
        } catch let error as HostedSummaryError {
            XCTAssertEqual(error, .routeChanged)
        }
        XCTAssertEqual(h.server.putKinds, ["summary"])
        XCTAssertEqual(h.server.putIDs.count, 1)
        XCTAssertEqual(h.server.requests.compactMap { $0.httpMethod }, ["GET", "PUT"], "No lookup or result call after the selection changes")
        XCTAssertTrue(h.personal.requests.isEmpty)
    }

    // MARK: - Limits

    func testPausedSummaryAllowanceUsesExistingWordingAndSendsNothing() async throws {
        let reset: Int64 = 1_799_971_200_000
        let h = try Harness(info: configInfo)
        h.server.usageJSON = try changedUsage(used: 400, reset: reset)
        do {
            _ = try await h.router.summarize(request())
            XCTFail("Expected paused summary allowance")
        } catch let error as HostedSummaryError {
            let notice = HostedCloudUsageNotice.paused(.summary, resetAt: reset)
            XCTAssertEqual(error.message, "\(notice.title). \(notice.detail)")
            XCTAssertTrue(error.unsent, "A paused allowance rolls the writer's attempt back")
        }
        XCTAssertTrue(h.server.putRequests.isEmpty)
        XCTAssertTrue(h.personal.requests.isEmpty, "It never switches to the own paid key")
    }

    func testQuotaRaceUsesResetFromSummaryAdmissionRefusal() async throws {
        let h = try Harness(info: configInfo)
        let reset: Int64 = 1_800_043_200_000
        h.server.putRefusal = (429, "quota-exceeded")
        h.server.putRefusalResetAt = reset
        do {
            _ = try await h.router.summarize(request())
            XCTFail("Expected a quota refusal")
        } catch let error as HostedSummaryError {
            let notice = HostedCloudUsageNotice.paused(.summary, resetAt: reset)
            XCTAssertEqual(error.message, "\(notice.title). \(notice.detail)")
        }
        XCTAssertTrue(h.personal.requests.isEmpty)
    }
    func testServerPauseAlsoSendsNothingAndRollsBack() async throws {
        let h = try Harness(info: configInfo)
        h.server.usageJSON = try changedUsage(stop: "spending-paused")
        do {
            _ = try await h.router.summarize(request())
            XCTFail("Expected server pause")
        } catch let error as HostedSummaryError {
            let notice = HostedCloudUsageNotice.servicePaused()
            XCTAssertEqual(error.message, "\(notice.title). \(notice.detail)")
            XCTAssertTrue(error.unsent)
        }
        XCTAssertTrue(h.server.putRequests.isEmpty)
        XCTAssertTrue(h.personal.requests.isEmpty)
    }

    // MARK: - Bounding to the summary caps

    func testOversizedSummaryInputsAreBoundedToTheAdvertisedLimits() throws {
        let limits = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 65_536, maxInputTokens: 1_500, maxOutputTokens: 1_000, maxParts: 1)
        let conversations = (0..<200).map { index in ["id": String(index), "title": "Fixture topic \(index)", "summary": String(repeating: "fixture summary detail ", count: 30)] }
        let conversationInput = try String(decoding: JSONSerialization.data(withJSONObject: ["topic": "Fixture", "conversations": conversations], options: [.sortedKeys]), as: UTF8.self)
        let fittedConversations = try XCTUnwrap(HostedSummaryFitting.body(for: request("topic_summary", input: conversationInput), limits: limits))
        let firstBody = try XCTUnwrap(JSONSerialization.jsonObject(with: fittedConversations) as? [String: Any])
        XCTAssertEqual(firstBody["max_tokens"] as? Int, 1_000)
        let userText = try XCTUnwrap((firstBody["messages"] as? [[String: Any]])?.last?["content"] as? String)
        let parsed = try JSONSerialization.jsonObject(with: Data(userText.utf8)) as? [String: Any]
        XCTAssertEqual(parsed?["topic"] as? String, "Fixture")
        let kept = try XCTUnwrap(parsed?["conversations"] as? [[String: Any]])
        XCTAssertFalse(kept.isEmpty); XCTAssertLessThan(kept.count, conversations.count)
        XCTAssertLessThanOrEqual(fittedConversations.count, limits.maxPartBytes)

        let topics = (0..<500).map { index in ["id": String(index), "title": "Fixture topic \(index)", "summary": String(repeating: "fixture summary detail ", count: 20)] }
        let topicsInput = try String(decoding: JSONSerialization.data(withJSONObject: ["topics": topics], options: [.sortedKeys]), as: UTF8.self)
        let fittedTopics = try XCTUnwrap(HostedSummaryFitting.body(for: request("topic_groups", input: topicsInput), limits: limits))
        let topicsBody = try XCTUnwrap(JSONSerialization.jsonObject(with: fittedTopics) as? [String: Any])
        let topicsText = try XCTUnwrap((topicsBody["messages"] as? [[String: Any]])?.last?["content"] as? String)
        let parsedTopics = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(topicsText.utf8)) as? [String: Any])
        let keptTopics = try XCTUnwrap(parsedTopics["topics"] as? [[String: Any]])
        XCTAssertFalse(keptTopics.isEmpty); XCTAssertLessThan(keptTopics.count, topics.count)
        XCTAssertTrue(keptTopics.allSatisfy { $0["summary"] == nil }, "Organize trims summaries before dropping topics")

        let longText = String(repeating: "Fixture transcript line.\n", count: 2_000)
        let fittedText = try XCTUnwrap(HostedSummaryFitting.body(for: request("template_result", input: longText), limits: limits))
        let textBody = try XCTUnwrap(JSONSerialization.jsonObject(with: fittedText) as? [String: Any])
        let textInput = try XCTUnwrap((textBody["messages"] as? [[String: Any]])?.last?["content"] as? String)
        XCTAssertFalse(textInput.isEmpty); XCTAssertLessThan(textInput.count, longText.count)
        XCTAssertLessThanOrEqual(fittedText.count, limits.maxPartBytes)
    }

    // MARK: - Duplicates and lost replies

    func testLostAdmissionReplyRecoversTheSameHostedJobIdWithoutSendingTwice() async throws {
        let h = try Harness(info: configInfo)
        h.server.dayResult = #"{"summary":"Recovered hosted summary."}"#
        h.server.putBehavior = .storeThenLoseReply
        do {
            _ = try await h.router.summarize(request())
            XCTFail("A lost PUT reply is not a completed summary")
        } catch let error as HostedSummaryError {
            XCTAssertFalse(error.unsent, "The server may have admitted the job")
        }
        XCTAssertEqual(h.server.putIDs.count, 1)
        let result = try await h.router.summarize(request())
        XCTAssertEqual(result.json?["summary"]?.string, "Recovered hosted summary.")
        XCTAssertEqual(h.server.putIDs.count, 1, "The same hosted job ID is followed, never resubmitted under a new one")
        XCTAssertEqual(h.server.ackOutcomes, ["applied"])
        XCTAssertTrue(h.personal.requests.isEmpty)
    }

    func testFailedHostedJobShowsPlainFailureAndIsNotReplacedAutomatically() async throws {
        let h = try Harness(info: configInfo)
        h.server.terminalFailure = "output-truncated"
        do {
            _ = try await h.router.summarize(request())
            XCTFail("Expected failed job")
        } catch let error as HostedSummaryError {
            XCTAssertFalse(error.unsent)
            XCTAssertTrue(error.message.contains("too long") || error.message.contains("Recap Cloud"))
        }
        XCTAssertEqual(h.server.putIDs.count, 1, "A failed unread summary is never replaced automatically")
        XCTAssertTrue(h.personal.requests.isEmpty)
    }

    func testLostAcknowledgementReopensSavedSummaryWithoutRepurchasing() async throws {
        let h = try Harness(info: configInfo)
        h.server.dayResult = #"{"summary":"Keep this result."}"#
        h.server.loseAcknowledgementOnce = true
        do {
            _ = try await h.router.summarize(request())
        } catch {
            XCTAssertTrue(h.personal.requests.isEmpty)
        }
        h.server.usageJSON = try changedUsage(used: 400)
        let saved = try await h.router.summarize(request())
        XCTAssertEqual(saved.json?["summary"]?.string, "Keep this result.")
        XCTAssertEqual(h.server.putIDs.count, 1)
        XCTAssertEqual(h.server.requests.filter { $0.url?.path.hasSuffix("/result/1") == true }.count, 1)
        XCTAssertEqual(h.server.ackOutcomes, ["applied", "applied"])
    }

    func testRetryAfterLongerThanBackgroundBudgetYieldsWithoutPolling() async throws {
        let h = try Harness(info: configInfo)
        h.server.retryAfterOnAdmission = "60"
        do {
            _ = try await h.router.summarize(request())
            XCTFail("Should leave the summary pending until Retry-After")
        } catch let error as HostedSummaryError {
            XCTAssertFalse(error.unsent, "The original summary was admitted")
        }
        XCTAssertEqual(h.server.putIDs.count, 1)
        XCTAssertEqual(h.server.requests.filter { $0.httpMethod == "GET" && $0.url?.path.hasPrefix("/v1/hosted/jobs/") == true }.count, 0)
    }
    // MARK: - Writer integration

    func testTopicSummaryWriterUsesHostedSummaryAndRollsBackWhenPaused() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Cedar for the deck fixture", t0, t0 + 10_000)])
        try fixture.extract(conversation, extraction(title: "Deck boards", gist: "Cedar costs $4,800", items: []))
        let store = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let topic = try store.createTopic(title: "Deck")
        let defaults = try AccountSettings(database: fixture.database)
        defaults.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic")
        let h = try Harness(info: configInfo, now: { fixture.now })
        h.server.dayResult = #"{"summary":"Hosted topic line."}"#
        let service = TopicSummaryService(database: fixture.database, defaults: defaults, client: h.router, now: { fixture.now })
        let updated = try await service.regenerate(topic: topic)
        XCTAssertTrue(updated)
        XCTAssertEqual(try store.topic(topic)?.summary, "Hosted topic line.")
        XCTAssertEqual(h.server.putKinds, ["summary"])
        XCTAssertTrue(h.personal.requests.isEmpty)

        let paused = try Harness(info: configInfo, now: { fixture.now })
        paused.server.usageJSON = try changedUsage(used: 400, reset: 1_799_971_200_000)
        let pausedService = TopicSummaryService(database: fixture.database, defaults: defaults, client: paused.router, now: { fixture.now })
        let pausedTopic = try store.createTopic(title: "Fixture paused topic")
        do { _ = try await pausedService.regenerate(topic: pausedTopic); XCTFail("Expected paused summary") }
        catch let error as HostedSummaryError { XCTAssertTrue(error.unsent) }
        XCTAssertTrue(paused.server.putRequests.isEmpty)
        XCTAssertTrue(paused.personal.requests.isEmpty)
    }

    func testTopicSummaryOmitsPreJoinRecapButStillSendsPostJoinRecap() async throws {
        let fixture = try QueueFixture()
        let later = t0 + 86_400_000
        let old = try fixture.conversation([("Old fixture", t0, t0 + 10_000)])
        let current = try fixture.conversation([("New fixture", later, later + 10_000)])
        try fixture.extract(old, extraction(title: "Old topic title", gist: "Older-only fixture words", items: []))
        try fixture.extract(current, extraction(title: "New topic title", gist: "Eligible fixture words", items: []))
        let topics = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let topic = try topics.createTopic(title: "Topic fixture")
        try topics.add(conversation: old, toTopic: topic)
        try topics.add(conversation: current, toTopic: topic)
        let defaults = try AccountSettings(database: fixture.database)
        let h = try Harness(info: configInfo, joinedAt: t0 + 60_000, now: { fixture.now })
        h.server.dayResult = #"{"summary":"Summary of the newer recording."}"#
        let service = TopicSummaryService(database: fixture.database, defaults: defaults, client: h.router, now: { fixture.now })

        let saved = try await service.regenerate(topic: topic)
        XCTAssertTrue(saved)
        let wire = String(decoding: try XCTUnwrap(h.server.putRequests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(wire.contains("Eligible fixture words"))
        XCTAssertFalse(wire.contains("Older-only fixture words"))
        XCTAssertEqual(try topics.topic(topic)?.summary,
                       "Summary of the newer recording. Conversations from before you joined Recap Cloud aren’t included.")
    }
    func testHostedTemplateSendsTheOwnersOutlineAndStillRechecksPrivacy() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("New recording fixture", t0, t0 + 10_000)])
        let h = try Harness(info: configInfo, now: { fixture.now })
        h.server.dayResult = #"{"intro":"Fixture intro.","sections":[],"visuals":[]}"#
        let service = TemplateResultService(database: fixture.database, defaults: try AccountSettings(database: fixture.database),
                                            client: h.router, now: { fixture.now })
        let template = RecapTemplate(uid: "template-fixture", name: "Fixture template",
                                     outline: "Synthetic heading · Follow-ups", role: nil)
        let record = try await service.generate(conversationID: conversation, template: template)
        XCTAssertEqual(record.outline, template.outline)
        XCTAssertEqual(h.server.putKinds, ["summary"])
        let wire = String(decoding: try XCTUnwrap(h.server.putRequests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(wire.contains("Synthetic heading"), wire)
        XCTAssertTrue(h.personal.requests.isEmpty)

        let privateFixture = try QueueFixture()
        let privateConversation = try privateFixture.conversation([("Forgotten recording fixture", t0, t0 + 10_000)])
        try privateFixture.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)",
                           arguments: [t0, t0 + 10_000])
        }
        let h2 = try Harness(info: configInfo, now: { privateFixture.now })
        let service2 = TemplateResultService(database: privateFixture.database, defaults: try AccountSettings(database: privateFixture.database),
                                             client: h2.router, now: { privateFixture.now })
        do {
            _ = try await service2.generate(conversationID: privateConversation, template: template)
            XCTFail("Expected the private conversation to stay on this phone")
        } catch let error as HostedSummaryError {
            XCTAssertTrue(error.unsent)
        }
        XCTAssertTrue(h2.server.putRequests.isEmpty)
        XCTAssertTrue(h2.personal.requests.isEmpty)
    }

    func testHostedTemplateIncludesCurrentSpeakerNamesOnEligibleLines() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Synthetic cinnamon note.", t0, t0 + 5_000)])
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Avery',1)")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [t0, t0 + 5_000, t0, id])
        }
        let eligibility = HostedConversationEligibility(joinedAt: t0 - 1)
        let hosted = try fixture.database.queue.read { db in
            try XCTUnwrap(TemplateResultService.input(db, database: fixture.database, conversationID: conversation,
                                                      outline: "Fixture headings", hosted: eligibility))
        }
        XCTAssertTrue(hosted.text.contains("Avery: Synthetic cinnamon note."), hosted.text)
        XCTAssertFalse(hosted.text.contains("RECAP:"), "Hosted template input carries no cached recap or historical facts")
        let own = try fixture.database.queue.read { db in
            try XCTUnwrap(TemplateResultService.input(db, database: fixture.database, conversationID: conversation, outline: "Fixture headings"))
        }
        XCTAssertTrue(own.text.contains("SPEAKERS:") && own.text.contains("Avery"), own.text)
        XCTAssertTrue(own.text.contains("Avery: Synthetic cinnamon note."), own.text)
    }

    func testHostedTemplateRechecksPrivacyBeforeBuildingInput() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Synthetic private line.", t0, t0 + 5_000)])
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAI',0)",
                           arguments: [t0 - 1, t0 + 6_000])
        }
        let eligibility = HostedConversationEligibility(joinedAt: t0 - 86_400_000)
        XCTAssertThrowsError(try fixture.database.queue.read { db in
            try TemplateResultService.input(db, database: fixture.database, conversationID: conversation,
                                            outline: "Fixture headings", hosted: eligibility)
        }) { error in
            XCTAssertEqual((error as? HostedSummaryError)?.unsent, true)
        }
    }

    func testHostedProfileLearningKeepsCurrentSpeakerNamesWithEligibleLines() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("I always add cinnamon to my morning oats.", t0, t0 + 5_000)])
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Avery',1)")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [t0, t0 + 5_000, t0, id])
        }
        let eligibility = HostedConversationEligibility(joinedAt: t0 - 1)
        let hosted = try fixture.database.queue.read { db in
            try XCTUnwrap(ProfileLearning.input(db, database: fixture.database, conversationID: conversation,
                                                timeZone: TimeZone(secondsFromGMT: 0)!, hosted: eligibility))
        }
        XCTAssertTrue(hosted.text.contains("[c1] Avery: I always add cinnamon"), hosted.text)
        XCTAssertTrue(hosted.candidates.contains { $0.name == "Avery" }, "The current speaker name may identify a candidate even when unspoken")
    }

    func testHostedOrganizeSendsOnlyOwnerTopicsWithEligibleMembers() throws {
        let fixture = try QueueFixture()
        let day: Int64 = 86_400_000
        let old = try fixture.conversation([("Synthetic old line.", t0 - day, t0 - day + 5_000)])
        let eligible = try fixture.conversation([("Synthetic eligible line.", t0, t0 + 5_000)])
        let privateConversation = try fixture.conversation([("Synthetic private line.", t0 + day, t0 + day + 5_000)])
        let forgotten = try fixture.conversation([("Synthetic forgotten line.", t0 + 2 * day, t0 + 2 * day + 5_000)])
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAI',0)",
                           arguments: [t0 + day - 1, t0 + day + 6_000])
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)",
                           arguments: [t0 + 2 * day, t0 + 2 * day + 5_000])
        }
        let store = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        _ = try store.createTopic(title: "Zero member fixture")
        let eligibleTopic = try store.createTopic(title: "Eligible member fixture")
        try store.add(conversation: eligible, toTopic: eligibleTopic)
        let kept = try store.createTopic(title: "Kept title fixture")
        try store.add(conversation: old, toTopic: kept)
        _ = try store.remove(conversation: old, fromTopic: kept)
        try store.add(conversation: eligible, toTopic: kept)
        let oldOnly = try store.createTopic(title: "Old only fixture")
        try store.add(conversation: old, toTopic: oldOnly)
        let privateOnly = try store.createTopic(title: "Private only fixture")
        try store.add(conversation: privateConversation, toTopic: privateOnly)
        let forgottenOnly = try store.createTopic(title: "Forgotten only fixture")
        try store.add(conversation: forgotten, toTopic: forgottenOnly)
        let mixed = try store.createTopic(title: "Mixed member fixture")
        try store.add(conversation: eligible, toTopic: mixed)
        try store.add(conversation: old, toTopic: mixed)

        let input = try fixture.database.queue.read { db in
            try TopicGrouper.input(db, hosted: HostedConversationEligibility(joinedAt: t0 - 1))
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: input.data) as? [String: Any])
        let rows = try XCTUnwrap(object["topics"] as? [[String: Any]])
        let titles = Set(rows.compactMap { $0["title"] as? String })
        XCTAssertEqual(titles, Set(["Eligible member fixture", "Kept title fixture"]))
        XCTAssertTrue(rows.allSatisfy { $0["summary"] == nil })
    }

    func testHostedOrganizeRechecksMemberEligibilityBeforeTransmit() async throws {
        let fixture = try QueueFixture()
        let day: Int64 = 86_400_000
        let first = try fixture.conversation([("Synthetic first line.", t0, t0 + 5_000)])
        let rest = try fixture.conversation([("Synthetic other line.", t0 + day, t0 + day + 5_000)])
        let store = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let membership = HostedCloudMembership(origin: URL(string: "https://cloud.example.com")!,
            session: AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "fixture-user", created: true),
            joinedAt: t0 - 1, active: true)
        let fake = HostedOrganizeClient(membership: membership)
        let firstTopic = try store.createTopic(title: "Fixture first topic")
        try store.add(conversation: first, toTopic: firstTopic)
        for index in 0..<8 {
            let topic = try store.createTopic(title: "Fixture topic \(index)")
            try store.add(conversation: rest, toTopic: topic)
        }
        fake.beforeCheck = {
            try fixture.write { db in
                try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAI',0)",
                               arguments: [t0 - 1, t0 + 6_000])
            }
        }
        let grouper = TopicGrouper(database: fixture.database, defaults: try AccountSettings(database: fixture.database),
                                   client: fake, now: { fixture.now })
        do {
            _ = try await grouper.proposal()
            XCTFail("Expected the transmit-time recheck to refuse changed sources")
        } catch let error as HostedSummaryError {
            XCTAssertTrue(error.unsent)
            XCTAssertEqual(error.message, HostedSummaryError.unverifiableSource.message)
        }
        XCTAssertEqual(fake.requests.count, 1)
    }
    func testTopicGrouperOrganizeRoutesToHostedSummary() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Synthetic organize fixture line.", t0, t0 + 5_000)])
        let store = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let titles = ["Seed starting", "Herb garden", "Planter boxes", "Orion charging", "Orion dashboard", "Model P roof rack", "Pottery class", "Glaze mixing", "Credit card payoff"]
        var ids: [String: Int64] = [:]
        for title in titles {
            ids[title] = try store.createTopic(title: title)
            try store.add(conversation: conversation, toTopic: ids[title]!)
        }
        let topics = titles.compactMap { ids[$0] }.map { String($0) }
        let carTitles = ["Orion charging", "Orion dashboard", "Model P roof rack"]
        let carTopics = carTitles.compactMap { ids[$0] }.map { String($0) }
        let gardenTopics = topics.filter { !carTopics.contains($0) }
        let reply: [String: Any] = ["groups": [["name": "Garden", "topics": gardenTopics], ["name": "Cars", "topics": carTopics]], "merge": []]
        let h = try Harness(info: configInfo, now: { fixture.now })
        h.server.dayResult = String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
        let grouper = TopicGrouper(database: fixture.database, defaults: try AccountSettings(database: fixture.database),
                                   client: h.router, now: { fixture.now })
        let proposal = try await grouper.proposal()
        XCTAssertEqual(h.server.putKinds, ["summary"])
        XCTAssertEqual(Set(proposal.groups.flatMap(\.topics)), Set(topics.compactMap { Int64($0) }))
        XCTAssertTrue(h.personal.requests.isEmpty)
    }
}

private final class HostedOrganizeClient: TopicSummaryClient, @unchecked Sendable {
    let membership: HostedCloudMembership
    var beforeCheck: () throws -> Void = {}
    var requests: [StructuredRequest] = []
    init(membership: HostedCloudMembership) { self.membership = membership }
    func claimSummaryRoute(schemaName: String) -> SummaryRoute { .hosted(membership) }
    func summarize(_ request: StructuredRequest, route: SummaryRoute) async throws -> StructuredResult {
        try await summarize(request)
    }
    func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
        requests.append(request)
        try beforeCheck()
        try request.hostedSourceCheck?(HostedConversationEligibility(joinedAt: membership.joinedAt))
        return StructuredResult(json: .object(["groups": .array([]), "merge": .array([])]), usage: ProviderUsage(),
                                cost: ProviderCost(microUSD: 0, source: .priceTable), responseID: "fixture", outcome: .completed)
    }
}

private final class HostedSummaryHook: AccountHTTPTransport, @unchecked Sendable {
    private let server: FakeHostedServer
    private let activate: () throws -> Void
    private var activated = false

    init(server: FakeHostedServer, activate: @escaping () throws -> Void) {
        self.server = server
        self.activate = activate
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let result = try await server.data(for: request)
        if request.httpMethod == "PUT", !activated {
            activated = true
            try activate()
        }
        return result
    }
}

final class RecordingSummaryClient: TopicSummaryClient, @unchecked Sendable {
    var requests: [StructuredRequest] = []
    var result = StructuredResult(json: .object(["summary": .string("Personal")]), usage: ProviderUsage(),
                                  cost: ProviderCost(microUSD: 0, source: .priceTable), responseID: nil, outcome: .completed)
    var error: Error?
    func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
        requests.append(request)
        if let error { throw error }
        return result
    }
}

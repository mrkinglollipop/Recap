import XCTest
import GRDB
import Security
@testable import Recap

/// End-to-end phone-side hosted submission against a fake relay. No real hostname or credential is used.
@MainActor final class HostedRecapRuntimeTests: XCTestCase {
    private let configInfo: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    func testNewConversationRecapUsesTheHostedWireAndAppliesThroughThePhoneQueueWithoutTouchingPersonalKeys() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let owned = await sandbox.runtime.owns(job)
        XCTAssertTrue(owned)
        let processing = FakeProcessingHTTP { _, _ in XCTFail("A hosted recap must not touch the personal-key upload path"); return (Data(), 500, [:]) }
        let transport = ProcessingTransport(queue: fixture.queue, http: processing, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now }, hostedRecaps: sandbox.runtime)
        try await transport.launch()
        XCTAssertEqual(server.putIDs.count, 1)
        XCTAssertEqual(server.ackOutcomes, [])
        try await transport.launch()
        XCTAssertEqual(server.putIDs.count, 1)
        XCTAssertEqual(server.ackOutcomes, ["applied"])
        XCTAssertTrue(processing.uploads.isEmpty)
        let jobs = try fixture.jobs(conversation)
        XCTAssertEqual(jobs.map(\.state), ["done"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Hosted fixture recap"])
        let detail = try await fixture.database.queue.read { db in
            try fixture.store.recapDetail(db, conversationID: conversation, importID: nil, startTime: t0, endTime: t0 + 5_000)
        }
        XCTAssertEqual(detail.writtenBy, "Written by Recap Cloud")
        XCTAssertEqual(detail.writtenBy?.contains("Claude"), false)
        let stored = try await fixture.database.queue.read { try Data.fetchOne($0, sql: "SELECT request_body FROM job WHERE id=?", arguments: [jobs[0].id]) }
        XCTAssertNil(stored, "The phone clears the stored request after apply.")
        let put = try XCTUnwrap(server.putRequests.first)
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer hosted-token")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(put.httpBody)) as? [String: Any])
        XCTAssertEqual(wire["kind"] as? String, "recap")
        let requests = try XCTUnwrap(wire["requests"] as? [[String: Any]])
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(Set(requests[0].keys), ["messages", "max_tokens", "response_format"])
        XCTAssertEqual((requests[0]["messages"] as? [[String: Any]])?.map { $0["role"] as? String }, ["system", "user"])
        XCTAssertEqual(requests[0]["max_tokens"] as? Int, 8000)
        let format = try XCTUnwrap(requests[0]["response_format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        let jobID = try XCTUnwrap(UUID(uuidString: server.putIDs[0]))
        XCTAssertEqual(jobID.uuidString.lowercased(), server.putIDs[0])
    }

    func testRequestLimitsFromUsageBoundEachSplitPartBeforeUpload() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let schema = try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8))
        let framing = try HostedChatWire.framingTokens(system: ExtractionContract.prompt, schemaName: ProcessingQueue.schemaName,
                                                       schema: schema)
        let limit = framing + 300
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        var limits = try XCTUnwrap(usage["request_limits"] as? [String: Any])
        var recap = try XCTUnwrap(limits["recap"] as? [String: Any])
        recap["max_input_tokens"] = limit
        recap["max_parts"] = 20
        limits["recap"] = recap
        usage["request_limits"] = limits
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
        let text = String(repeating: "word ", count: 100)
        let chunks = (0..<8).map { index -> (String, Int64, Int64) in
            let start = t0 + Int64(index) * 1_000
            return ("fixture line \(index) " + text, start, start + 900)
        }
        let conversation = try fixture.conversation(chunks)
        try sandbox.join(joinedAt: t0 - 1_000)
        let jobs = try fixture.jobs(conversation)
        let initial = try XCTUnwrap(jobs.first { $0.state == "queued" && $0.part == 1 })
        try await sandbox.runtime.submit(initial, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        let body = try XCTUnwrap(server.putRequests.first?.httpBody)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let requests = try XCTUnwrap(envelope["requests"] as? [[String: Any]])
        XCTAssertGreaterThan(requests.count, 1, "The smaller usage limits must split the recap before upload.")
        let rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.count, requests.count)
        XCTAssertTrue(rows.allSatisfy { $0.parts == requests.count })
        for request in requests {
            XCTAssertEqual(Set(request.keys), ["messages", "max_tokens", "response_format"])
            let messages = try XCTUnwrap(request["messages"] as? [[String: Any]])
            let contentBytes = messages.reduce(0) { $0 + ((($1["content"] as? String)?.utf8.count) ?? 0) }
            let formatBytes = try HostedChatWire.encodedByteCount(XCTUnwrap(request["response_format"]))
            let estimate = 256 + 16 * messages.count + (contentBytes + formatBytes + 2) / 3
            XCTAssertLessThanOrEqual(estimate, limit)
            XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]).count, 524_288)
        }
        XCTAssertLessThanOrEqual(body.count, 1_000_000)
    }

    func testTerminalOutputTruncatedFailsTheQueueWithoutResending() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        server.terminalFailure = "output-truncated"
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        await sandbox.runtime.reconcile()
        var rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["failed"])
        XCTAssertEqual(rows.map(\.error), ["output-truncated"])
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 1, "A cut-off hosted reply is not retried automatically.")
        rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["failed"])
    }

    func testOutputRunawayRetriesOnceWithAFreshIDAndApplies() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        server.transientFailure = "output-runaway"
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 1, "The failed receipt only queues the fresh-ID retry.")
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 2)
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.ackOutcomes, ["applied"])
        XCTAssertNotEqual(server.putIDs[0], server.putIDs[1])
        XCTAssertEqual(server.putRequests[0].httpBody, server.putRequests[1].httpBody)
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Hosted fixture recap"])
        let retried = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.putRequests[1].httpBody)) as? [String: Any])
        XCTAssertNil(retried["replaces_expired_job_id"])
    }

    func testOlderConversationOnDeviceOnlyAndWrongHostStayWithTheEarlierPath() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("Before joining", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 + 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let owned = await sandbox.runtime.owns(job)
        XCTAssertFalse(owned, "A conversation that started before joining is never uploaded.")
        let onDevice = HostedRecapRuntime(queue: fixture.queue, configuration: sandbox.configuration, membershipStore: sandbox.membership,
                                          jobStore: sandbox.jobs, http: server, now: { fixture.now }, onDeviceOnly: { true })
        let ownedOnDevice = await onDevice.owns(job)
        XCTAssertFalse(ownedOnDevice)
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testHostedRecapExcludesPreviousRecapAndPauseWordsFromBeforeEnrollment() async throws {
        for olderContextAllowed in [false, true] {
            let fixture = try QueueFixture()
            let server = FakeHostedServer()
            let sandbox = try Sandbox(fixture: fixture, server: server)
            let before = try fixture.conversation([("Earlier transcript fixture", t0, t0 + 10_000)])
            try fixture.extract(before, extraction(title: "Earlier recap fixture", items: []))
            let after = try fixture.conversation([("Current transcript fixture", t0 + 250_000, t0 + 260_000)])
            try sandbox.join(joinedAt: t0 + (olderContextAllowed ? -1_000 : 20_000))
            let job = try XCTUnwrap(try fixture.desired(after).first)
            let owned = await sandbox.runtime.submit(job, settings: { fixture.settings })
            XCTAssertTrue(owned)
            let body = try XCTUnwrap(server.putRequests.first?.httpBody)
            let wire = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(wire.contains("Current transcript fixture"))
            XCTAssertEqual(wire.contains("Earlier recap fixture"), olderContextAllowed)
            XCTAssertEqual(wire.contains("Earlier transcript fixture"), olderContextAllowed)
        }
    }

    func testSavedHostedRequestWithPreEnrollmentContextIsNotReplayed() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        _ = try fixture.conversation([("Earlier transcript fixture", t0, t0 + 10_000)])
        let after = try fixture.conversation([("Current transcript fixture", t0 + 250_000, t0 + 260_000)])
        try sandbox.join(joinedAt: t0 + 20_000)
        let job = try XCTUnwrap(try fixture.desired(after).first)
        let id = UUID()
        let limit = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
                                                  maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        // Simulate pending bytes saved by a build that did not pass the enrollment cutoff.
        let (_, prepared) = try XCTUnwrap(try fixture.queue.prepareHosted(job, limits: limit, hostedID: id, gate: { _ in true }))
        let envelope = try HostedChatWire.envelope(kind: .recap, requestBodies: prepared.map(\.body))
        XCTAssertTrue(String(decoding: envelope, as: UTF8.self).contains("Earlier transcript fixture"))
        let scope = HostedJobScope(origin: sandbox.configuration.origin, accountID: "fixture-account")
        let stored = try await sandbox.jobs.prepare(scope: scope, target: .init(key: "extract:\(job.target)", version: job.generation),
                                                    kind: .recap, body: envelope, id: id)
        _ = try await sandbox.jobs.beginSubmission(stored.id, scope: scope, now: fixture.now)
        await sandbox.runtime.reconcile()
        XCTAssertTrue(server.putRequests.isEmpty)
        XCTAssertEqual(try fixture.desired(after).first?.state, "queued")
    }

    func testSavedHostedRequestBecomesIneligibleWhenOneInputIsForgotten() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Current fixture words", t0, t0 + 10_000)])
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        let limit = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
                                                  maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        let cutoff = t0 - 60_000
        _ = try XCTUnwrap(fixture.queue.prepareHosted(job, limits: limit, hostedID: UUID(), joinedAfter: cutoff, gate: { _ in true }))
        try fixture.database.queue.read { db in
            XCTAssertTrue(try ProcessingQueue.storedHostedInputsAreAfter(db, generation: job.generation, cutoff: cutoff))
        }
        try fixture.write { db in
            let segment = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment ORDER BY id LIMIT 1"))
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(?,?,?)",
                           arguments: [segment, t0, t0 + 5_000])
        }
        try fixture.database.queue.read { db in
            XCTAssertFalse(try ProcessingQueue.storedHostedInputsAreAfter(db, generation: job.generation, cutoff: cutoff))
        }
    }
    func testSummaryJobForNewConversationsUsesSummaryAllowanceAndApplies() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let recap = try XCTUnwrap(try fixture.jobs(conversation).first)
        try await sandbox.runtime.submit(recap, settings: { fixture.settings })
        try await sandbox.runtime.reconcile()
        let itemIDs = try await fixture.database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM item ORDER BY id") }
        let itemRef = "i\(try XCTUnwrap(itemIDs.first))"
        server.dayResult = "{\"paragraph\":\"Fixture day.\",\"remember\":[],\"sections\":[{\"title\":\"Fixture\",\"lines\":[{\"text\":\"A hosted day line.\",\"items\":[\"\(itemRef)\"]}]}]}"
        let dayValue = try await fixture.database.queue.read { try String.fetchOne($0, sql: "SELECT day FROM conversation WHERE id=?", arguments: [conversation]) }
        let day: String = try XCTUnwrap(dayValue)
        let revision = try await fixture.database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [day]) ?? 0
        }
        try await fixture.database.queue.write { db in
            try ExtractionJobs.queue(db, kind: "day", target: day, rev: revision, reason: "stale", settings: fixture.settings.forKind("day"), now: fixture.now)
        }
        let dayJobValue = try await fixture.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM job WHERE kind='day' AND target=? AND state='queued'", arguments: [day]).map(ProcessingQueue.Job.init).first
        }
        let dayJob = try XCTUnwrap(dayJobValue)
        let ownsDay = await sandbox.runtime.owns(dayJob)
        XCTAssertTrue(ownsDay)
        try await sandbox.runtime.submit(dayJob, settings: { fixture.settings })
        try await sandbox.runtime.reconcile()
        XCTAssertEqual(server.ackOutcomes, ["applied", "applied"])
        XCTAssertTrue(server.putKinds.contains("summary"))
        let summaryValue = try await fixture.database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='day' AND scope_key=?", arguments: [day])
        }
        let summary = try XCTUnwrap(summaryValue)
        XCTAssertTrue(summary.contains("A hosted day line."))
    }

    func testALostPutReplyIsRecoveredByTheSameIDWithoutResending() async throws {
        let fixture = try QueueFixture(onDisk: true)
        let server = FakeHostedServer()
        server.putBehavior = .storeThenLoseReply
        let sandbox = try Sandbox(fixture: fixture, server: server, onDisk: true)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        if server.putIDs.isEmpty {
            let failure = await sandbox.runtime.lastFailure ?? "none"
            let paths = server.requests.compactMap { $0.url?.path }
            XCTFail("No hosted PUT. failure=\(failure) paths=\(paths) job=\(String(describing: try? fixture.jobs(conversation).map { $0.state }))")
        }
        XCTAssertEqual(server.putIDs.count, 1)
        XCTAssertEqual(server.ackOutcomes, [])
        // A new process loads the same reservation from disk and looks up the original ID.
        let reopened = HostedJobStore(root: sandbox.jobRoot)
        let resumed = HostedRecapRuntime(queue: fixture.queue, configuration: sandbox.configuration, membershipStore: sandbox.membership,
                                         jobStore: reopened, http: server, now: { fixture.now })
        await resumed.reconcile()
        XCTAssertEqual(server.putIDs.count, 1, "A lost admission reply never starts a second ID.")
        XCTAssertEqual(server.ackOutcomes, ["applied"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Hosted fixture recap"])
    }

    func testOnlyTheAPIsProperNotFoundAllowsTheSameIDBytesToBeSentAgainAfterBackoff() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        server.putBehavior = .loseWithoutAdmission
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 1, "Lookup is required before any replay, and the same-ID backoff has not elapsed.")
        fixture.now += 16_000
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 2)
        XCTAssertEqual(server.putIDs[0], server.putIDs[1])
        XCTAssertEqual(server.putRequests[0].httpBody, server.putRequests[1].httpBody, "The stored request bytes are identical.")
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 2)
        XCTAssertEqual(server.ackOutcomes, ["applied"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Hosted fixture recap"])
    }

    func testAGeneric404DoesNotResendTheJobAndIsNotTreatedAsAdmissionAbsence() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        server.putBehavior = .loseWithoutAdmission
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        server.lookupBehavior = .proxy404
        fixture.now += 16_000
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 1, "A proxy 404 only leads to lookup, never a second PUT.")
        server.lookupBehavior = .normal
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs.count, 2, "The proper API 404 then allows the same ID after the backoff.")
    }

    func testOnDeviceOnlyStopsRecoveryResubmission() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        server.putBehavior = .loseWithoutAdmission
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        fixture.now += 16_000
        let localOnly = HostedRecapRuntime(queue: fixture.queue, configuration: sandbox.configuration,
                                           membershipStore: sandbox.membership, jobStore: sandbox.jobs, http: server,
                                           now: { fixture.now }, onDeviceOnly: { true })
        await localOnly.reconcile()
        XCTAssertEqual(server.putIDs.count, 1, "On-Device Only must stop a lost-reply recovery PUT.")
        XCTAssertEqual(server.requests.filter { $0.url?.path.hasPrefix("/v1/hosted/jobs/") == true }.count, 1)
    }

    func testPendingSuccessorMappingRecoversAfterSaveBeforeRebind() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        let membership = try XCTUnwrap(try sandbox.membership.read())
        let scope = HostedJobScope(origin: sandbox.configuration.origin, accountID: membership.session.accountID)
        let originalID = try XCTUnwrap(UUID(uuidString: server.putIDs[0]))
        let storedOriginal = try await sandbox.jobs.read(originalID, scope: scope)
        let original = try XCTUnwrap(storedOriginal)
        let storedSuccessor = try await sandbox.jobs.replacement(for: originalID, scope: scope, current: original.target,
                                                                 serverState: .expired, serverError: "result-expired")
        let successor = try XCTUnwrap(storedSuccessor)
        let resumed = HostedRecapRuntime(queue: fixture.queue, configuration: sandbox.configuration,
                                         membershipStore: sandbox.membership, jobStore: sandbox.jobs, http: server,
                                         now: { fixture.now })
        await resumed.reconcile()
        XCTAssertEqual(server.putIDs.count, 2)
        XCTAssertEqual(server.putIDs[1], successor.id.uuidString.lowercased())
        XCTAssertNotNil(try fixture.queue.hostedNeed(forHostedID: successor.id))
    }

    func testClosedTerminalOutboxRecordFinishesQueueTransitionOnReconcile() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let hostedID = UUID()
        let limit = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
                                                  maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        _ = try XCTUnwrap(try fixture.queue.prepareHosted(job, limits: limit, hostedID: hostedID, gate: { _ in true }))
        let scope = HostedJobScope(origin: sandbox.configuration.origin, accountID: "fixture-account")
        let stored = try await sandbox.jobs.prepare(scope: scope, target: HostedJobTarget(key: "extract:\(job.target)", version: job.generation),
                                                    kind: .recap, body: Data("{}".utf8), id: hostedID)
        try await sandbox.jobs.close(stored.id, scope: scope, terminalFailure: "fixture-terminal")
        await sandbox.runtime.reconcile()
        let row = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(row.state, "failed")
        XCTAssertEqual(row.error, "fixture-terminal")
        let mappings = try fixture.rows("SELECT key FROM setting WHERE key LIKE 'hosted.%'", [])
        XCTAssertTrue(mappings.isEmpty)
    }

    func testInvalidHostedResultAcknowledgesDiscardedAndFailsRows() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        server.invalidResult = true
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        fixture.now += 31_000
        await sandbox.runtime.reconcile()
        let row = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(row.state, "failed")
        XCTAssertEqual(row.error, "hosted_invalid_result")
        XCTAssertEqual(server.ackOutcomes, ["discarded"])
        let mappings = try fixture.rows("SELECT key FROM setting WHERE key LIKE 'hosted.%'", [])
        XCTAssertTrue(mappings.isEmpty)
    }

    func testBusyRetriesTheSameHostedIDAndTooLargeFailsVisibly() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        server.putRefusal = (503, "busy")
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        let id = try XCTUnwrap(server.putIDs.first)
        let rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["sending"])
        XCTAssertGreaterThan(try XCTUnwrap(rows.first?.nextAttemptAt), fixture.now)

        fixture.now += 61_000
        server.putRefusal = (413, "too-large")
        await sandbox.runtime.reconcile()
        XCTAssertEqual(server.putIDs, [id, id], "The server's busy response must not mint a fresh ID.")
        let failed = try fixture.jobs(conversation)
        XCTAssertEqual(failed.map(\.state), ["failed"])
        XCTAssertEqual(failed.map(\.error), ["too-large"])
    }

    func testHostedRecapRunsWhenPersonalProviderIsPausedForAMissingKey() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        if let provider = ProcessingProvider(rawValue: fixture.settings.provider) {
            fixture.pauses.pauseProviderForMissingKey(provider)
        }
        let processing = FakeProcessingHTTP { _, _ in XCTFail("A hosted recap must not touch the personal path"); return (Data(), 500, [:]) }
        let transport = ProcessingTransport(queue: fixture.queue, http: processing, keys: NoProviderKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now }, hostedRecaps: sandbox.runtime)
        try await transport.launch()
        XCTAssertEqual(server.putIDs.count, 1)
        XCTAssertTrue(processing.uploads.isEmpty)
    }

    func testPausedUsageCapsHostedDelayAtOneHourAndLeavingClearsIt() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        var recap = try XCTUnwrap(usage["recap"] as? [String: Any])
        recap["used"] = 300
        recap["reset_at_ms"] = 1_800_000_000_000
        usage["recap"] = recap
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        var rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["queued"])
        let retryAt = try XCTUnwrap(rows.first?.nextAttemptAt)
        XCTAssertGreaterThan(retryAt, fixture.now)
        XCTAssertLessThanOrEqual(retryAt, fixture.now + 3_600_000, "A lifted limit is noticed within an hour.")

        try fixture.queue.deferHosted(generation: job.generation, until: fixture.now + 30 * 86_400_000)
        let membership = try XCTUnwrap(try sandbox.membership.read())
        try sandbox.membership.save(HostedCloudMembership(origin: membership.origin, session: membership.session,
                                                          joinedAt: membership.joinedAt, active: false))
        await sandbox.runtime.reconcile()
        rows = try fixture.jobs(conversation)
        XCTAssertLessThanOrEqual(try XCTUnwrap(rows.first?.nextAttemptAt), fixture.now, "Leaving clears a hosted wait.")
    }

    func testReleasingOrFailingAHostedJobClearsHostedWireFields() async throws {
        let fixture = try QueueFixture()
        let sandbox = try Sandbox(fixture: fixture, server: FakeHostedServer())
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let limit = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
                                                  maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        _ = try XCTUnwrap(try fixture.queue.prepareHosted(job, limits: limit, hostedID: UUID(), gate: { _ in true }))
        try fixture.queue.releaseUnsentHosted(generation: job.generation)
        var rows = try fixture.rows("SELECT state,request_body,source_map,output_cap FROM job WHERE target=?", [String(conversation)])
        XCTAssertEqual(rows.first?["state"] as String?, "queued")
        XCTAssertNil(rows.first?["request_body"] as Data?)
        XCTAssertNil(rows.first?["source_map"] as String?)
        XCTAssertNil(rows.first?["output_cap"] as Int?)
        let again = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = try XCTUnwrap(try fixture.queue.prepareHosted(again, limits: limit, hostedID: UUID(), gate: { _ in true }))
        try fixture.queue.failHosted(generation: job.generation, reason: "fixture")
        rows = try fixture.rows("SELECT state,request_body,source_map,output_cap FROM job WHERE target=?", [String(conversation)])
        XCTAssertEqual(rows.first?["state"] as String?, "failed")
        XCTAssertNil(rows.first?["request_body"] as Data?)
        XCTAssertNil(rows.first?["source_map"] as String?)
        XCTAssertNil(rows.first?["output_cap"] as Int?)
        _ = sandbox
    }

    func testClosedHostedJobRequeuesExpiredRequestAndRetiresObsoleteRows() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        server.terminalExpired = "request-expired"
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        await sandbox.runtime.reconcile()
        var rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["queued"])
        XCTAssertEqual(rows.map(\.requestBody), [nil])

        let fixture2 = try QueueFixture()
        let server2 = FakeHostedServer()
        let sandbox2 = try Sandbox(fixture: fixture2, server: server2)
        let conversation2 = try fixture2.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox2.join(joinedAt: t0 - 1_000)
        let job2 = try XCTUnwrap(try fixture2.jobs(conversation2).first)
        _ = await sandbox2.runtime.submit(job2, settings: { fixture2.settings })
        try await fixture2.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation2])
        }
        await sandbox2.runtime.reconcile()
        rows = try fixture2.jobs(conversation2)
        XCTAssertEqual(rows.map(\.state), ["superseded"])
    }

    func testKeychainReadErrorKeepsHostedOwnershipAndDoesNotReleaseJobs() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let first = try fixture.conversation([("The first hosted talk", t0, t0 + 5_000)])
        let queued = try fixture.conversation([("A later hosted talk", t0 + 300_000, t0 + 305_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let sent = try XCTUnwrap(try fixture.jobs(first).first)
        _ = await sandbox.runtime.submit(sent, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        sandbox.items.statuses["copyMatching"] = Array(repeating: errSecInteractionNotAllowed, count: 20)
        let waiting = try XCTUnwrap(try fixture.jobs(queued).first)
        let owned = await sandbox.runtime.owns(waiting)
        XCTAssertTrue(owned, "A locked Keychain is not proof the hosted membership was deleted.")
        let handled = await sandbox.runtime.submit(waiting, settings: { fixture.settings })
        XCTAssertTrue(handled)
        XCTAssertEqual(server.putIDs.count, 1, "No new hosted request is sent while membership cannot be read.")
        let deferred = try XCTUnwrap(try fixture.jobs(queued).first)
        XCTAssertEqual(deferred.state, "queued")
        XCTAssertGreaterThan(deferred.nextAttemptAt, fixture.now)
        await sandbox.runtime.reconcile()
        let stillSent = try XCTUnwrap(try fixture.jobs(first).first)
        XCTAssertEqual(stillSent.state, "sending", "Reconcile must not hand a hosted job back on a Keychain read error.")
        let pending = try await sandbox.jobs.allPendingIDs()
        XCTAssertEqual(pending.count, 1)
    }

    func testBuildWithoutHostedAddressReturnsPreparedHostedJobToOrdinaryPath() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let limit = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
                                                  maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        _ = try XCTUnwrap(try fixture.queue.prepareHosted(job, limits: limit, hostedID: UUID(), gate: { _ in true }))
        try fixture.queue.deferHosted(generation: job.generation, until: fixture.now + 86_400_000)
        let processing = FakeProcessingHTTP { _, _ in (xai(extraction(items: [])), 200, [:]) }
        let transport = ProcessingTransport(queue: fixture.queue, http: processing, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now })
        try await transport.launch()
        XCTAssertEqual(processing.uploads.count, 1, "A build without a hosted address must not strand the row.")
        let stored = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(stored.state, "done")
    }

    func testBusyWeekSummaryTrimsInputToTheHostedLimitAndStillApplies() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        server.dayResult = #"{"summary":"A hosted week.","themes":[]}"#
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture week has a very busy schedule", t0, t0 + 5_000)])
        let long = String(repeating: "fixture detail ", count: 12)
        let items = (0..<120).map { XItem(kind: "fact", text: "item \($0) " + long, chunks: ["c1"]) }
        try fixture.extract(conversation, extraction(title: "Fixture week talk", gist: "Fixture gist", items: items))
        let material = try await fixture.database.queue.read { db in
            try RollupInputBuilder.collect(db, key: "2026-W46", timeZone: fixture.queue.store.timeZone)
        }
        let savedItemCount = try XCTUnwrap(material).items.count
        XCTAssertGreaterThan(savedItemCount, 1)
        let schema = try JSONDecoder().decode(ProviderJSON.self, from: Data(RollupContract.schema("week").utf8))
        let framing = try HostedChatWire.framingTokens(system: RollupContract.prompt("week"),
                                                       schemaName: RollupContract.schemaName("week"), schema: schema)
        // Set the cap from persisted items, not the candidate count before extraction accepts and deduplicates them.
        // Sixty bytes per item is below even the 20-character lines with their required metadata.
        let limit = framing + savedItemCount * 20
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        var limits = try XCTUnwrap(usage["request_limits"] as? [String: Any])
        var summaryLimit = try XCTUnwrap(limits["summary"] as? [String: Any])
        summaryLimit["max_input_tokens"] = limit
        limits["summary"] = summaryLimit
        usage["request_limits"] = limits
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage), as: UTF8.self)
        let scheduler = RollupScheduler(queue: fixture.queue, settings: { fixture.settings }, now: { fixture.now })
        XCTAssertTrue(try scheduler.requestWeek("2026-W46"))
        let week = try XCTUnwrap(try fixture.rows("SELECT * FROM job WHERE kind='week' AND target=?", ["2026-W46"])
            .map(ProcessingQueue.Job.init).last)
        try sandbox.join(joinedAt: t0 - 1_000)
        _ = await sandbox.runtime.submit(week, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1, "The oversized week summary must be trimmed and sent, not failed.")
        XCTAssertEqual(server.putKinds, ["summary"])
        let body = try XCTUnwrap(server.putRequests.first?.httpBody)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let requests = try XCTUnwrap(envelope["requests"] as? [[String: Any]])
        let messages = try XCTUnwrap(requests[0]["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.last?["content"] as? String)
        let format = try XCTUnwrap(requests[0]["response_format"])
        let formatBytes = try HostedChatWire.encodedByteCount(format)
        let estimate = HostedChatWire.inputTokenEstimate(system: RollupContract.prompt("week"), input: content,
                                                          responseFormatBytes: formatBytes)
        XCTAssertLessThanOrEqual(estimate, limit)
        XCTAssertLessThan(content.components(separatedBy: "\n").filter { $0.contains("item ") }.count, savedItemCount)
        XCTAssertTrue(content.contains("item "), "Trimming should keep some summary items.")
        XCTAssertFalse(content.contains(String(long.prefix(30))), "Remaining items must retain their shortened fields after trimming.")
        fixture.now += 31 * 60_000
        XCTAssertFalse(try scheduler.requestWeek("2026-W46"), "An unchanged trimmed summary must not buy another generation.")
        let current = try XCTUnwrap(try fixture.rows("SELECT desired,state FROM job WHERE generation=?", [week.generation]).first)
        XCTAssertEqual(current["desired"] as Int?, 1)
        XCTAssertEqual(current["state"] as String?, "sending")
        fixture.now += 31_000
        await sandbox.runtime.reconcile()
        let stored = try XCTUnwrap(try fixture.rows("SELECT state FROM job WHERE kind='week' AND target=?", ["2026-W46"]).last)
        XCTAssertEqual(stored["state"] as String?, "done")
        let summary = try await fixture.database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='week' AND scope_key=?", arguments: ["2026-W46"])
        }
        XCTAssertTrue(try XCTUnwrap(summary).contains("A hosted week."))
        fixture.now += 31 * 60_000
        XCTAssertFalse(try scheduler.requestWeek("2026-W46"), "Finishing a compacted request must not forget its full-source fingerprint.")
        try await fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE item SET text = text || ' updated' WHERE id=(SELECT min(id) FROM item)")
        }
        XCTAssertTrue(try scheduler.requestWeek("2026-W46"), "A real change to the underlying items still needs a new summary.")
    }

    func testHostedBatchRouteJobIsPickedBeforePersonalBatchFilter() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        try await fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE job SET route='batch' WHERE id=?", arguments: [job.id])
        }
        fixture.queue.batchRouteLive = { _ in false }
        let processing = FakeProcessingHTTP { _, _ in
            XCTFail("A hosted batch-route job must not use the personal batch or key path")
            return (Data(), 500, [:])
        }
        let transport = ProcessingTransport(queue: fixture.queue, http: processing, keys: FakeKeys(), pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now }, hostedRecaps: sandbox.runtime)
        try await transport.launch()
        XCTAssertEqual(server.putIDs.count, 1)
        XCTAssertTrue(processing.uploads.isEmpty)
    }

    func testPersonalBatchAdmissionSkipsHostedOwnedGeneration() async throws {
        let fixture = try QueueFixture()
        let sandbox = try Sandbox(fixture: fixture, server: FakeHostedServer())
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        try await fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE job SET route='batch' WHERE id=?", arguments: [job.id])
        }
        let ownership = HostedOwnership(queue: fixture.queue, configuration: sandbox.configuration,
                                        membershipStore: sandbox.membership, onDeviceOnly: { false })
        fixture.queue.isHostedOwned = { ownership.owns($0, $1) }
        let submission: Int64 = try await fixture.database.queue.write { db in
            try db.execute(sql: "INSERT INTO batch_submission(name,state,created_at) VALUES('fixture-batch','creating',?)", arguments: [fixture.now])
            return db.lastInsertedRowID
        }
        let prepared: [Int64] = try await fixture.database.queue.write { db in
            try fixture.queue.prepareBatch(db, submission: submission, provider: .xai, settings: { fixture.settings }, now: fixture.now)
        }
        XCTAssertTrue(prepared.isEmpty, "A hosted-owned generation stays out of personal batch admission.")
    }

    func testDisabledCalendarRetiresSavedHostedRequestBeforeReplay() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let hostedID = UUID()
        let limit = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
                                                  maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        _ = try XCTUnwrap(try fixture.queue.prepareHosted(job, limits: limit, hostedID: hostedID, gate: { _ in true }))
        let row = try XCTUnwrap(try fixture.rows("SELECT id,request_body FROM job WHERE generation=? AND part=1", [job.generation]).first)
        let jobID: Int64 = row["id"]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(row["request_body"] as Data?)) as? [String: Any])
        var messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        let last = messages.count - 1
        messages[last]["content"] = (messages[last]["content"] as? String ?? "") + "\nCALENDAR: \"Fixture\" 9:00-10:00"
        object["messages"] = messages
        let calendarBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try await fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE job SET request_body=? WHERE id=?", arguments: [calendarBody, jobID])
        }
        let scope = HostedJobScope(origin: sandbox.configuration.origin, accountID: "fixture-account")
        let stored = try await sandbox.jobs.prepare(scope: scope, target: HostedJobTarget(key: "extract:\(job.target)", version: job.generation),
                                                    kind: .recap, body: HostedChatWire.envelope(kind: .recap, requestBodies: [calendarBody]), id: hostedID)
        _ = try await sandbox.jobs.beginSubmission(stored.id, scope: scope, now: fixture.now)
        fixture.now += 16_000
        let settings = try AccountSettings(database: fixture.database)
        settings.set(false, forKey: CalendarPreferences.enabledKey)
        await sandbox.runtime.reconcile()
        XCTAssertTrue(server.putIDs.isEmpty, "No saved calendar bytes may be replayed after Use Calendar is off.")
        let old = try XCTUnwrap(try fixture.rows("SELECT state,desired,request_body FROM job WHERE generation=?", [job.generation]).first)
        XCTAssertEqual(old["state"] as String?, "superseded")
        XCTAssertNil(old["request_body"] as Data?)
        let queued = try fixture.rows("SELECT reason FROM job WHERE target=? AND generation!=? AND desired=1", [String(conversation), job.generation])
        XCTAssertEqual(queued.compactMap { $0["reason"] as String? }, ["stale"])
    }

    func testAmbiguousPutFailureKeepsHostedIDForLookupAndSameIDReplay() async throws {
        for status in [502, 503, 504] {
            let fixture = try QueueFixture()
            let server = FakeHostedServer()
            let sandbox = try Sandbox(fixture: fixture, server: server)
            let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
            try sandbox.join(joinedAt: t0 - 1_000)
            let job = try XCTUnwrap(try fixture.jobs(conversation).first)
            server.putRefusal = (status, "")
            _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
            let firstID = try XCTUnwrap(server.putIDs.first)
            XCTAssertEqual(server.putIDs.count, 1)
            let membership = try XCTUnwrap(try sandbox.membership.read())
            let scope = HostedJobScope(origin: sandbox.configuration.origin, accountID: membership.session.accountID)
            let pending = try await sandbox.jobs.pendingIDs(scope: scope)
            XCTAssertEqual(pending.count, 1, "HTTP \(status) may have committed; keep the hosted ID and outbox record.")
            XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["sending"])
            server.putRefusal = nil
            fixture.now += 16_000
            await sandbox.runtime.reconcile()
            XCTAssertEqual(server.putIDs.count, 2)
            XCTAssertEqual(server.putIDs[1], firstID, "Recovery after the API's own 404 replays the same ID.")
        }
    }

    func testHostedRecapSendsOnlyEligibleTopicsAndCurrentNamesWithoutRelationship() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let day: Int64 = 86_400_000
        let join = t0 - 1_000
        let old = try fixture.conversation([("Synthetic old line.", t0 - day, t0 - day + 5_000)])
        let eligible = try fixture.conversation([("Eligible synthetic cinnamon line.", t0, t0 + 5_000)])
        let privateConversation = try fixture.conversation([("Private synthetic line.", t0 + day, t0 + day + 5_000)])
        let forgotten = try fixture.conversation([("Forgotten synthetic line.", t0 + 2 * day, t0 + 2 * day + 5_000)])
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO person(name,aliases,owner_named,contact_id,contact_linked_by) VALUES('Avery','[\"Avi\"]',1,'fixture-contact','owner')")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [t0, t0 + 5_000, t0, id])
            try db.execute(sql: "INSERT INTO person(name,aliases,owner_named) VALUES('Dana | p1x','[]',0)")
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAI',0)",
                           arguments: [t0 + day - 1, t0 + day + 6_000])
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)",
                           arguments: [t0 + 2 * day, t0 + 2 * day + 5_000])
        }
        let settings = try AccountSettings(database: fixture.database)
        settings.set(true, forKey: ContactsPreferences.enabledKey)
        ContactDirectory.shared.publish([ContactCard(id: "fixture-contact", givenName: "Avery", familyName: "Fixture", nickname: "Avi", relation: "partner")])
        defer {
            ContactDirectory.shared.clear()
            settings.set(false, forKey: ContactsPreferences.enabledKey)
        }
        let topics = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let eligibleTopic = try topics.createTopic(title: "Eligible fixture topic")
        try topics.add(conversation: eligible, toTopic: eligibleTopic)
        let pipeTopic = try topics.createTopic(title: "Planning | t2027 roadmap")
        try topics.add(conversation: eligible, toTopic: pipeTopic)
        let oldTopic = try topics.createTopic(title: "Old fixture topic")
        try topics.add(conversation: old, toTopic: oldTopic)
        let mixedTopic = try topics.createTopic(title: "Mixed fixture topic")
        try topics.add(conversation: eligible, toTopic: mixedTopic)
        try topics.add(conversation: old, toTopic: mixedTopic)
        let privateTopic = try topics.createTopic(title: "Private fixture topic")
        try topics.add(conversation: privateConversation, toTopic: privateTopic)
        let forgottenTopic = try topics.createTopic(title: "Forgotten fixture topic")
        try topics.add(conversation: forgotten, toTopic: forgottenTopic)
        try sandbox.join(joinedAt: join)
        let job = try XCTUnwrap(try fixture.jobs(eligible).first { $0.state == "queued" })
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        let body = try XCTUnwrap(server.putRequests.first?.httpBody)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let requests = try XCTUnwrap(envelope["requests"] as? [[String: Any]])
        let messages = try XCTUnwrap(requests.first?["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.last?["content"] as? String)
        XCTAssertTrue(content.contains("Eligible fixture topic"), content)
        XCTAssertTrue(content.contains("Planning | t2027 roadmap"), content)
        XCTAssertTrue(content.contains("Dana | p1x"), content)
        XCTAssertTrue(content.contains("Mixed fixture topic"), content)
        XCTAssertFalse(content.contains("Old fixture topic"), content)
        XCTAssertFalse(content.contains("Private fixture topic"), content)
        XCTAssertFalse(content.contains("Forgotten fixture topic"), content)
        XCTAssertTrue(content.contains("Avery"), content)
        XCTAssertFalse(content.contains("[partner]"), content)
        XCTAssertTrue(content.contains("Avery: Eligible synthetic cinnamon line."), content)
    }

    func testLegacyHostedRecapBodyWithUnfilteredContextIsNotReplayed() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let day: Int64 = 86_400_000
        let join = t0 - 1_000
        let old = try fixture.conversation([("Synthetic old line.", t0 - day, t0 - day + 5_000)])
        let eligible = try fixture.conversation([("Eligible synthetic line.", t0, t0 + 5_000)])
        let topics = PeopleTopicsStore(database: fixture.database, now: { fixture.now })
        let oldTopic = try topics.createTopic(title: "Old fixture topic")
        try topics.add(conversation: old, toTopic: oldTopic)
        try sandbox.join(joinedAt: join)
        let job = try XCTUnwrap(try fixture.jobs(eligible).first { $0.state == "queued" })
        let limits = HostedCloudUsage.RequestLimit(maxBodyBytes: 1_000_000, maxPartBytes: 524_288,
            maxInputTokens: 131_072, maxOutputTokens: 65_536, maxParts: 64)
        let legacyID = UUID()
        let prepared = try XCTUnwrap(try fixture.queue.prepareHosted(job, limits: limits, hostedID: legacyID, joinedAfter: join, gate: { _ in true }))
        let original = prepared.1[0].body
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        let last = messages.count - 1
        let text = try XCTUnwrap(messages[last]["content"] as? String)
        let legacyText = text.components(separatedBy: "\n").map { line -> String in
            line.hasPrefix("THREADS: ") ? "THREADS: t\(oldTopic) Old fixture topic" : line
        }.joined(separator: "\n")
        messages[last]["content"] = legacyText
        object["messages"] = messages
        let legacyBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try fixture.write { db in
            try db.execute(sql: "UPDATE job SET request_body=? WHERE id=?", arguments: [legacyBody, prepared.1[0].jobID])
        }
        let scope = HostedJobScope(origin: sandbox.configuration.origin, accountID: "fixture-account")
        let stored = try await sandbox.jobs.prepare(scope: scope, target: HostedJobTarget(key: "extract:\(job.target)", version: job.generation),
                                                    kind: .recap, body: HostedChatWire.envelope(kind: .recap, requestBodies: [legacyBody]), id: legacyID)
        _ = try await sandbox.jobs.beginSubmission(stored.id, scope: scope, now: fixture.now)
        await sandbox.runtime.reconcile()
        XCTAssertTrue(server.putIDs.isEmpty, "A legacy body with an unfiltered topic is not replayed")
        let after = try XCTUnwrap(try fixture.jobs(eligible).first)
        XCTAssertEqual(after.state, "queued")
        XCTAssertNil(after.requestBody)
        fixture.now += 1_000
        let queued = try XCTUnwrap(try fixture.jobs(eligible).first { $0.state == "queued" })
        _ = await sandbox.runtime.submit(queued, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        let body = try XCTUnwrap(server.putRequests.first?.httpBody)
        let wire = String(decoding: body, as: UTF8.self)
        XCTAssertFalse(wire.contains("Old fixture topic"), wire)
    }

    func testEndedOrRecaplessMembershipReturnsRecapsToThePhone() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        let ownership = HostedOwnership(queue: fixture.queue, configuration: sandbox.configuration,
                                        membershipStore: sandbox.membership, onDeviceOnly: { false }, now: { fixture.now })
        XCTAssertTrue(await sandbox.runtime.owns(job))
        let ownedBefore = try await fixture.database.queue.read { db in ownership.owns(db, job) }
        XCTAssertTrue(ownedBefore)

        var member = try XCTUnwrap(try sandbox.membership.read())
        member.endsAt = fixture.now  // Exactly the end moment.
        try sandbox.membership.save(member)
        let ended = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertFalse(await sandbox.runtime.owns(ended))
        let ownedAfter = try await fixture.database.queue.read { db in ownership.owns(db, ended) }
        XCTAssertFalse(ownedAfter)

        member.endsAt = fixture.now + 60_000
        member.offeredFeatures = ["audio"]
        try sandbox.membership.save(member)
        let raceless = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertFalse(await sandbox.runtime.owns(raceless),
                       "Cards must not wait for a hosted recap the server does not offer.")
    }

    func testServerMembershipEndRefusalReleasesTheRecapToThePhone() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        server.putRefusal = (403, "membership-ended")
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertEqual(server.putIDs.count, 1)
        XCTAssertTrue(server.ackOutcomes.isEmpty)
        let member = try XCTUnwrap(try sandbox.membership.read())
        XCTAssertTrue(member.ended(at: fixture.now))
        let rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["queued"])
        let released = try XCTUnwrap(rows.first)
        XCTAssertFalse(await sandbox.runtime.owns(released))
    }

    func testUsageEndedBeforeUploadReleasesTheRecapWithoutSending() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        usage["stop_reason"] = "membership-ended"
        usage["membership_ends_at_ms"] = 1_799_000_000_000
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertTrue(server.putIDs.isEmpty)
        XCTAssertTrue(try XCTUnwrap(try sandbox.membership.read()).ended(at: fixture.now))
        let rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["queued"])
        let released = try XCTUnwrap(rows.first)
        XCTAssertFalse(await sandbox.runtime.owns(released))
    }

    func testTemporaryStopKeepsHostedRecapsWaitingInsteadOfUsingThePersonalKey() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        var member = try XCTUnwrap(try sandbox.membership.read())
        member.offeredFeatures = ["audio", "recap", "ask", "summary"]
        try sandbox.membership.save(member)
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        usage["features"] = []
        usage["stop_reason"] = "hosted-disabled"
        usage["membership_ends_at_ms"] = fixture.now + 86_400_000
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertTrue(server.putIDs.isEmpty)
        let rows = try fixture.jobs(conversation)
        XCTAssertEqual(rows.map(\.state), ["queued"])
        let waiting = try XCTUnwrap(rows.first)
        XCTAssertGreaterThan(try XCTUnwrap(waiting.nextAttemptAt), fixture.now, "A stopped server keeps the work waiting, not on a personal key")
        XCTAssertTrue(await sandbox.runtime.owns(waiting))
        let stored = try XCTUnwrap(try sandbox.membership.read())
        XCTAssertEqual(stored.offeredFeatures, Set(["audio", "recap", "ask", "summary"]))
        XCTAssertEqual(stored.endsAt, fixture.now + 86_400_000)
    }

    func testFirstReplyThatIsOnlyATemporaryStopLeavesOffersUnknownAndWaits() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        usage["features"] = []
        usage["stop_reason"] = "hosted-disabled"
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertTrue(server.putIDs.isEmpty)
        let waiting = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertGreaterThan(try XCTUnwrap(waiting.nextAttemptAt), fixture.now)
        XCTAssertNil(try XCTUnwrap(try sandbox.membership.read()).offeredFeatures)
        XCTAssertTrue(await sandbox.runtime.owns(waiting))
    }

    func testGenuinelyMissingRecapOfferReleasesTheRecapToThePhone() async throws {
        let fixture = try QueueFixture()
        let server = FakeHostedServer()
        let sandbox = try Sandbox(fixture: fixture, server: server)
        let conversation = try fixture.conversation([("The fixture deck needs new footings", t0, t0 + 5_000)])
        try sandbox.join(joinedAt: t0 - 1_000)
        var usage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(FakeHostedServer.defaultUsageJSON.utf8)) as? [String: Any])
        usage["features"] = ["audio"]
        usage["stop_reason"] = NSNull()
        server.usageJSON = String(decoding: try JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]), as: UTF8.self)
        let job = try XCTUnwrap(try fixture.jobs(conversation).first)
        _ = await sandbox.runtime.submit(job, settings: { fixture.settings })
        XCTAssertTrue(server.putIDs.isEmpty)
        let released = try XCTUnwrap(try fixture.jobs(conversation).first)
        XCTAssertEqual(released.state, "queued")
        XCTAssertLessThanOrEqual(try XCTUnwrap(released.nextAttemptAt), fixture.now)
        XCTAssertEqual(try XCTUnwrap(try sandbox.membership.read()).offeredFeatures, Set(["audio"]))
        XCTAssertFalse(await sandbox.runtime.owns(released))
    }

    @MainActor private final class Sandbox {
        let configuration: HostedCloudConfiguration
        let membership: HostedCloudMembershipStore
        let items: FakeArchiveSecItems
        let jobs: HostedJobStore
        let jobRoot: URL
        let runtime: HostedRecapRuntime
        let fixture: QueueFixture
        init(fixture: QueueFixture, server: FakeHostedServer, onDisk: Bool = false) throws {
            configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
                "RecapHostedURL": "https://cloud.example.com", "RecapHostedProcessingDisclosure": "Synthetic disclosure.", "RecapSignInWithApple": true]))
            let items = FakeArchiveSecItems()
            self.items = items
            membership = HostedCloudMembershipStore(items: items)
            jobRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-jobs-\(UUID().uuidString)", isDirectory: true)
            jobs = HostedJobStore(root: jobRoot)
            self.fixture = fixture
            runtime = HostedRecapRuntime(queue: fixture.queue, configuration: configuration, membershipStore: membership,
                                         jobStore: jobs, http: server, now: { fixture.now })
        }
        deinit { try? FileManager.default.removeItem(at: jobRoot) }
        func join(joinedAt: Int64) throws {
            try membership.save(HostedCloudMembership(origin: configuration.origin,
                session: AccountSession(token: "hosted-token", accountID: "fixture-account", appleUser: "fixture-sub", created: true),
                joinedAt: joinedAt, active: true))
        }
    }
}

struct NoProviderKeys: ProviderKeyStoring {
    func save(_ key: String, for provider: ProcessingProvider) throws {}
    func read(for provider: ProcessingProvider) throws -> String? { nil }
    func contains(_ provider: ProcessingProvider) throws -> Bool { false }
    func delete(for provider: ProcessingProvider) throws {}
}

final class FakeHostedServer: AccountHTTPTransport, @unchecked Sendable {
    enum PutBehavior { case normal, storeThenLoseReply, loseWithoutAdmission }
    enum LookupBehavior { case normal, proxy404 }
    var putBehavior: PutBehavior = .normal
    var lookupBehavior: LookupBehavior = .normal
    var terminalFailure: String?
    var terminalExpired: String?
    var putRefusal: (status: Int, code: String)?
    var putRefusalResetAt: Int64?
    var invalidResult = false
    var loseAcknowledgementOnce = false
    var retryAfterOnAdmission: String?
    var transientFailure: String?
    var putIDs: [String] = []
    var putRequests: [URLRequest] = []
    var putKinds: [String] = []
    var ackOutcomes: [String] = []
    private var jobs: [String: (body: Data, kind: String, state: String, result: String)] = [:]
    var dayResult = #"{"paragraph":"Fixture day.","remember":[],"sections":[]}"#
    var requests: [URLRequest] = []
    private let lock = NSLock()

    private func capped(_ request: URLRequest, status: Int, body: String, type: String = "application/json", retryAfter: String? = nil) -> (Data, URLResponse) {
        var headers = ["Content-Type": type]
        headers["Retry-After"] = retryAfter
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (Data(body.utf8), response)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url!.path
        let method = request.httpMethod ?? "GET"
        requests.append(request)
        if path == "/v1/hosted/usage" {
            return capped(request, status: 200, body: usageJSON)
        }
        if path.hasPrefix("/v1/hosted/jobs/") {
            let pieces = path.split(separator: "/").map(String.init)
            let id = pieces[3]
            if method == "PUT" {
                putIDs.append(id); putRequests.append(request)
                let body = request.httpBody ?? Data()
                let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let kind = object?["kind"] as? String ?? ""
                putKinds.append(kind)
                if let refusal = putRefusal {
                    let reset = putRefusalResetAt.map(String.init) ?? "null"
                    return capped(request, status: refusal.status, body: "{\"error\":\"\(refusal.code)\",\"reset_at_ms\":\(reset)}")
                }
                switch putBehavior {
                case .loseWithoutAdmission:
                    putBehavior = .normal
                    throw URLError(.timedOut)
                case .storeThenLoseReply:
                    putBehavior = .normal
                    if jobs[id] == nil { jobs[id] = (body, kind, "queued", kind == "recap" ? recapResult : dayResult) }
                    throw URLError(.networkConnectionLost)
                case .normal:
                    if let existing = jobs[id] {
                        guard existing.body == body else { return capped(request, status: 409, body: #"{"error":"idempotency-conflict"}"#) }
                        return capped(request, status: 200, body: jobJSON(id: id, kind: existing.kind, state: "queued"))
                    }
                    jobs[id] = (body, kind, "queued", kind == "recap" ? recapResult : dayResult)
                    return capped(request, status: 202, body: jobJSON(id: id, kind: kind, state: "queued"), retryAfter: retryAfterOnAdmission)
                }
            }
            if method == "GET", pieces.count == 4 {
                guard let job = jobs[id] else {
                    if lookupBehavior == .proxy404 { return capped(request, status: 404, body: "Not Found", type: "text/html") }
                    return capped(request, status: 404, body: #"{"error":"hosted-job-not-found"}"#)
                }
                if let terminalFailure {
                    jobs[id]?.state = "failed"
                    return capped(request, status: 200, body: jobJSON(id: id, kind: job.kind, state: "failed", error: terminalFailure))
                }
                if let terminalExpired {
                    jobs[id]?.state = "expired"
                    return capped(request, status: 200, body: jobJSON(id: id, kind: job.kind, state: "expired", error: terminalExpired))
                }
                if let transientFailure {
                    self.transientFailure = nil
                    jobs[id]?.state = "failed"
                    return capped(request, status: 200, body: jobJSON(id: id, kind: job.kind, state: "failed", error: transientFailure))
                }
                jobs[id]?.state = "ready"
                return capped(request, status: 200, body: jobJSON(id: id, kind: job.kind, state: "ready"))
            }
            if method == "GET", pieces.count == 6, pieces[4] == "result", pieces[5] == "1" {
                guard let job = jobs[id], job.state == "ready" else { return capped(request, status: 409, body: #"{"error":"result-not-ready"}"#) }
                if invalidResult {
                    return capped(request, status: 200, body: #"{"choices":[{"message":{"content":""},"finish_reason":"stop"}]}"#)
                }
                let escaped = String(decoding: try JSONEncoder().encode(job.result), as: UTF8.self)
                return capped(request, status: 200, body: #"{"choices":[{"message":{"content":\#(escaped)},"finish_reason":"stop"}]}"#)
            }
            if method == "POST", pieces.count == 5, pieces[4] == "ack" {
                let object = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                ackOutcomes.append(object?["outcome"] as? String ?? "")
                if loseAcknowledgementOnce {
                    loseAcknowledgementOnce = false
                    jobs[id]?.state = "acknowledged"
                    throw URLError(.networkConnectionLost)
                }
                return capped(request, status: 204, body: "")
            }
            if method == "DELETE" {
                return capped(request, status: 200, body: "{\"job\":{\"job_id\":\"\(id)\",\"kind\":null,\"state\":\"cancelled\",\"part_count\":0,\"error\":null,\"expires_at_ms\":null}}")
            }
        }
        return capped(request, status: 404, body: #"{"error":"not-found"}"#)
    }

    private var recapResult: String {
        extraction(items: [XItem(text: "Hosted fixture recap")])
    }
    var usageJSON = FakeHostedServer.defaultUsageJSON
    static let defaultUsageJSON = #"{"features":["audio","recap","ask","summary"],"stop_reason":null,"request_limits":{"recap":{"max_body_bytes":1000000,"max_part_bytes":524288,"max_input_tokens":131072,"max_output_tokens":65536,"max_parts":64},"summary":{"max_body_bytes":1000000,"max_part_bytes":65536,"max_input_tokens":16384,"max_output_tokens":16384,"max_parts":1}},"audio":{"used":0,"reserved":0,"limit":216000000,"reset_at_ms":1800000000000},"recap":{"used":0,"reserved":0,"limit":300,"reset_at_ms":1800000000000},"ask":{"used":0,"reserved":0,"limit":300,"reset_at_ms":1800000000000},"summary":{"used":0,"reserved":0,"limit":400,"reset_at_ms":null}}"#
    private func jobJSON(id: String, kind: String, state: String, error: String? = nil) -> String {
        let failure = error.map { "\"\($0)\"" } ?? "null"
        return "{\"job\":{\"job_id\":\"\(id)\",\"kind\":\"\(kind)\",\"state\":\"\(state)\",\"part_count\":1,\"error\":\(failure),\"expires_at_ms\":1900000000000}}"
    }
}

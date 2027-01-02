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

    private func makeService(_ fixture: AskToolFixture, _ http: any AskHTTP, _ route: HostedAskRoute,
                         onDevice: @escaping @Sendable () -> Bool = { false }) -> AskService {
        AskService(database: fixture.database, asks: AskStore(database: fixture.database), http: http, keys: AskToolFixture.Keys(),
                   provider: .openrouter, isOnDeviceOnly: onDevice, hosted: route)
    }

    private func textResult(_ text: String) throws -> HostedAskFakeServer.Round {
        .init(chunks: [try HostedAskFakeServer.delta(text), try HostedAskFakeServer.finish("stop"), HostedAskFakeServer.done])
    }

    private func partialResult(_ text: String) throws -> HostedAskFakeServer.Round {
        .init(chunks: [try HostedAskFakeServer.delta(text), try HostedAskFakeServer.finish("length"), HostedAskFakeServer.done])
    }

    private func userContent(_ body: [String: Any]) throws -> String {
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.first { $0["role"] as? String == "user" }?["content"] as? String)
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

    // MARK: - Real migrations, upgrades and backups

    func testUpgradeAndOldBackupKeepExistingAskAnswersAndStoreTheHostedMark() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-ask-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library.sqlite").path
        let backupPath = directory.appendingPathComponent("backup.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "pendant-rest-tail")
        try old.queue.write { db in
            XCTAssertFalse(try db.columns(in: "ask_exchange").map(\.name).contains("hosted"))
            try db.execute(sql: "INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Old Ask',10,10)")
            try db.execute(sql: """
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,answer,state,engine,asked_at,answered_at) VALUES
                  (1,'11111111-1111-4111-8111-111111111111',1,'everything','Old personal question','Old personal answer fixture','answered','cloud',10,11),
                  (2,'22222222-2222-4222-8222-222222222222',1,'everything','Old device question','Old device answer fixture','answered','device',12,13);
                INSERT INTO segment(id,start_time,uid) VALUES(7,1,'fixture-segment');
                INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote)
                  VALUES(1,'a1',7,1000,2000,'Old source fixture');
                INSERT INTO ask_action(uid,exchange_id,kind,title) VALUES('fixture-action',2,'reminder','Old action fixture');
                """)
        }
        try old.backup(to: URL(fileURLWithPath: backupPath))
        try old.queue.close()

        var statements: [String] = []
        let traced = try RecapDatabase(path: path, onStatement: { statements.append($0) }, stopAfter: "hosted-ask-exchanges")
        XCTAssertFalse(statements.contains { $0.lowercased().contains("foreign_key_check") },
                       "An additive migration should not validate every existing foreign key")
        try traced.queue.close()
        let upgraded = try RecapDatabase(path: path)
        try upgraded.queue.read { db in
            XCTAssertTrue(try db.columns(in: "ask_exchange").map(\.name).contains("hosted"))
            let rows = try Row.fetchAll(db, sql: "SELECT answer,engine,hosted FROM ask_exchange ORDER BY id")
            XCTAssertEqual(rows.map { $0["answer"] as String }, ["Old personal answer fixture", "Old device answer fixture"])
            XCTAssertEqual(rows.map { $0["engine"] as String }, ["cloud", "device"])
            XCTAssertEqual(rows.map { $0["hosted"] as Int64 }, [0, 0])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM ask_exchange ORDER BY id"), [1, 2])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT quote FROM ask_exchange_source WHERE exchange_id=1"), "Old source fixture")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT title FROM ask_action WHERE exchange_id=2"), "Old action fixture")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        let asks = AskStore(database: upgraded, now: { 100 }, makeUID: { "33333333-3333-4333-8333-333333333333" })
        try upgraded.queue.write { db in
            let ids = try asks.beginExchange(db, threadID: 1, question: "Hosted question", scope: .everything, scopeLabel: "", engine: "cloud", hosted: true)
            XCTAssertTrue(try asks.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                                  answer: "Hosted answer fixture", sources: [], engine: "cloud"))
        }
        let exchanges = try asks.exchanges(threadID: 1)
        XCTAssertEqual(exchanges.map(\.question), ["Old personal question", "Old device question", "Hosted question"])
        XCTAssertEqual(exchanges.map(\.hosted), [false, false, true])
        XCTAssertEqual(exchanges.last?.engine, "cloud")
        XCTAssertEqual(exchanges.last?.modelLabel, "Recap Cloud")
        XCTAssertEqual(try upgraded.queue.read { try Int.fetchAll($0, sql: "SELECT hosted FROM ask_exchange ORDER BY id") }, [0, 0, 1])

        let restored = try RecapDatabase(path: backupPath)
        try restored.queue.read { db in
            XCTAssertTrue(try db.columns(in: "ask_exchange").map(\.name).contains("hosted"))
            let rows = try Row.fetchAll(db, sql: "SELECT answer,engine,hosted FROM ask_exchange ORDER BY id")
            XCTAssertEqual(rows.map { $0["answer"] as String }, ["Old personal answer fixture", "Old device answer fixture"])
            XCTAssertEqual(rows.map { $0["hosted"] as Int64 }, [0, 0])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM ask_exchange ORDER BY id"), [1, 2])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT quote FROM ask_exchange_source WHERE exchange_id=1"), "Old source fixture")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT title FROM ask_action WHERE exchange_id=2"), "Old action fixture")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange WHERE hosted=1"), 0)
        }
        try upgraded.queue.close(); try restored.queue.close()
    }

    // MARK: - Tool rounds, one exchange ID, one unit

    func testToolRoundsUseOneExchangeIdAndKeepPhoneToolsSourcesAndConfirmations() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined()
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)), try textResult("Read fixture [s1].")]
        let service = makeService(fixture, server, try route(store))
        let exchange = try service.start(question: "What did the fixture say?", scope: .everything, label: "Everything")
        guard case .answered = await service.run(exchange, question: "What did the fixture say?", scope: .everything) else {
            return XCTFail("Expected hosted answer")
        }
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).first { $0.uid == exchange.uid })
        XCTAssertEqual(saved.state, "answered")
        XCTAssertEqual(saved.engine, "cloud")
        XCTAssertTrue(saved.hosted)
        XCTAssertEqual(saved.modelLabel, "Recap Cloud")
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
        let system = try XCTUnwrap((first["messages"] as? [[String: Any]])?.first?["content"] as? String)
        XCTAssertTrue(system.contains("Time zone:"))
        XCTAssertFalse(system.contains("DATABASE:"), "Hosted v1 has no sql tool, so its schema stays off the wire")
        XCTAssertFalse(system.contains("sqlite_master"))
        XCTAssertFalse(system.contains("Times are wall-clock milliseconds"))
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
        let service = makeService(fixture, server, try route(try joined()))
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
        let service = makeService(fixture, server, try route(try joined()))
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
        let model = AskCoordinator(database: fixture.database, service: makeService(fixture, server, try route(try joined())), choices: choices)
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
        let service = makeService(fixture, server, try route(try joined()))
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
        let service = makeService(fixture, server, try route(store), onDevice: { gate.onDevice })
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
        let service = makeService(fixture, server, try route(store))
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
        try await fixture.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAIOrClaude',0)",
                           arguments: [MadeFixture.t1 - 60_000, MadeFixture.t1 + 1_200_000])
        }
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)), try textResult("Nothing shared")]
        let service = makeService(fixture, server, try route(try joined()))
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
        let service = makeService(fixture, server, try route(try joined()))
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

    func testUnknownImportTimeDoesNotBecomeProofItWasRecordedAfterJoining() throws {
        let fixture = try AskToolFixture()
        let gate = HostedConversationEligibility(joinedAt: MadeFixture.t1 - 100_000)
        try fixture.database.queue.read { db in
            XCTAssertTrue(try gate.includes(db, conversation: 1), "A known, eligible recording still works")
            XCTAssertFalse(try gate.includes(db, conversation: 3), "A time-unknown import stays on the phone")
        }
    }

    func testAskFromPreJoinConversationExplainsWithoutSending() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let span = try await fixture.database.queue.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=1"))
            return (row["start_time"] as Int64, row["end_time"] as Int64)
        }
        let scope = AskStore.Scope.conversation(start: span.0, end: span.1)
        let service = makeService(fixture, server, try route(try joined(at: span.1 + 1)))
        server.rounds = [try textResult("Must not be sent")]
        let exchange = try service.start(question: "What is it about?", scope: scope, label: "Private fixture title")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "What is it about?", scope: scope) else {
            return XCTFail("Expected local notice before any send")
        }
        XCTAssertEqual(failure.message, "Conversations from before you joined Recap Cloud aren’t included.")
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testEverythingToolCannotReadPreJoinConversation() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let joinedAt = try await fixture.database.queue.read { db in
            try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT end_time FROM conversation WHERE id=1")) + 1
        }
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)), try textResult("No matching records")]
        let service = makeService(fixture, server, try route(try joined(at: joinedAt)))
        let exchange = try service.start(question: "What do you have?", scope: .everything, label: "Everything")
        _ = await service.run(exchange, question: "What do you have?", scope: .everything)
        XCTAssertEqual(server.putBodies.count, 2)
        let bytes = try JSONSerialization.data(withJSONObject: XCTUnwrap(server.putBodies.last))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("banana"))
        let answer = try XCTUnwrap(fixture.asks.exchanges(threadID: exchange.threadID).last?.answer)
        XCTAssertTrue(answer.contains("Conversations from before you joined Recap Cloud aren’t included."))
    }
    func testPreJoinAndPersonalKeyThreadHistoryIsNotSentToHostedRelay() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try textResult("Hosted follow-up")]
        let threadID = fixture.exchange.threadID
        try await fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE ask_exchange SET asked_at=4000, engine='cloud', state='answered', answer='Personal-key prior secret' WHERE id=?", arguments: [fixture.exchange.id])
        }
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let exchange = try service.start(question: "New hosted question", scope: .everything, label: "Everything", threadID: threadID)
        _ = await service.run(exchange, question: "New hosted question", scope: .everything)
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: try XCTUnwrap(server.putBodies.first)), as: UTF8.self)
        XCTAssertTrue(wire.contains("New hosted question"))
        XCTAssertFalse(wire.contains("Personal-key prior secret"), "A chat begun with a personal key never sends its history to hosted")
    }

    func testHostedFollowUpReplaysAnEarlierAnswerWithoutCitations() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try textResult("Hosted first answer fixture"), try textResult("Hosted second answer")]
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let first = try service.start(question: "First hosted question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(first, question: "First hosted question", scope: .everything) else { return XCTFail("Expected first answer") }
        let second = try service.start(question: "Second hosted question", scope: .everything, label: "Everything", threadID: first.threadID)
        guard case .answered = await service.run(second, question: "Second hosted question", scope: .everything) else { return XCTFail("Expected second answer") }
        let wire = try userContent(XCTUnwrap(server.putBodies[1]))
        XCTAssertTrue(wire.contains("Assistant: Hosted first answer fixture"))
        XCTAssertEqual(try fixture.asks.exchanges(threadID: first.threadID).first?.answer, "Hosted first answer fixture")
    }

    func testEndedMembershipReturnsNewQuestionsToThePersonalPathAndUsesTheEndedNotice() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined()
        var member = try XCTUnwrap(try store.read())
        member.endsAt = 1_000  // Long past; the test runs in 2026 or later.
        try store.save(member)
        let personal = AskFakeHTTP([AskToolFixture.response(text: "Personal path answer")])
        let service = AskService(database: fixture.database, asks: fixture.asks, http: personal, keys: AskToolFixture.Keys(),
                                 provider: .openrouter, hosted: try route(store))
        let exchange = try service.start(question: "After the free month", scope: .everything, label: "Everything")
        guard case .answered = await service.run(exchange, question: "After the free month", scope: .everything) else {
            return XCTFail("Expected a personal answer after the free month ended")
        }
        XCTAssertEqual(server.requests.count, 0)
        let personalCount = await personal.count()
        XCTAssertEqual(personalCount, 1)
        let failure = HostedAskWire.failure(status: 403, code: "membership-ended")
        XCTAssertEqual(failure.notice, .membershipEnded)
        XCTAssertEqual(failure.message, "Your free month of Recap Cloud has ended. Your conversations are on this iPhone. Recordings stay on the test server until you delete them.")
        let transcriptionOnly = try joined()
        member = try XCTUnwrap(try transcriptionOnly.read())
        member.offeredFeatures = ["audio"]
        try transcriptionOnly.save(member)
        let serviceOnly = makeService(fixture, server, try route(transcriptionOnly))
        let second = try serviceOnly.start(question: "No Ask offered", scope: .everything, label: "Everything")
        _ = await serviceOnly.run(second, question: "No Ask offered", scope: .everything)
        XCTAssertEqual(server.putPaths.count, 0, "A server that does not advertise Ask never receives a hosted question")
    }

    func testLeavingReturnsNewQuestionsToTheExistingPersonalPath() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        let store = try joined(false)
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
        let service = makeService(fixture, server, try route(try joined()))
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
        let service = makeService(fixture, server, try route(try joined()))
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
        let service = makeService(fixture, server, try route(try joined()))
        let exchange = try service.start(question: "Error frame", scope: .everything, label: "Everything")
        guard case .hostedFailed(let failure) = await service.run(exchange, question: "Error frame", scope: .everything) else {
            return XCTFail("Expected error frame failure")
        }
        XCTAssertEqual(failure.message, "Recap Cloud’s AI provider declined this request. Try again.")
        XCTAssertEqual(server.putPaths.count, 1)
    }

    // MARK: - Hosted chat context, current speakers and recap titles

    func testHostedFollowUpReplaysEarlierQuestionAndEligibleAnswer() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)),
                         try textResult("First hosted answer [s1]."), try textResult("An answer about the attachment"),
                         try textResult("Second hosted answer")]
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let first = try service.start(question: "First hosted question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(first, question: "First hosted question", scope: .everything) else {
            return XCTFail("Expected first hosted answer")
        }
        let pasted = AskAttachment(name: "old.txt", mimeType: "text/plain", bytes: Data("Old pasted hosted text".utf8))
        let attached = try service.start(question: "Read my attachment", scope: .everything, label: "Everything",
                                         threadID: first.threadID, attachments: [pasted])
        guard case .answered = await service.run(attached, question: "Read my attachment", scope: .everything) else {
            return XCTFail("Expected hosted answer for a current attachment")
        }
        XCTAssertTrue(try userContent(XCTUnwrap(server.putBodies[2])).contains("Old pasted hosted text"))
        let second = try service.start(question: "Second hosted question", scope: .everything, label: "Everything", threadID: first.threadID)
        guard case .answered = await service.run(second, question: "Second hosted question", scope: .everything) else {
            return XCTFail("Expected second hosted answer")
        }
        let wire = try userContent(XCTUnwrap(server.putBodies[3]))
        XCTAssertTrue(wire.contains("First hosted question"), "A prior hosted question in the same chat is replayable")
        XCTAssertTrue(wire.contains("First hosted answer"), "An answer with persisted eligible sources travels with the follow-up")
        XCTAssertTrue(wire.contains("Second hosted question"))
        XCTAssertFalse(wire.contains("[a1]"), "Citation markers are stripped from history")
        XCTAssertFalse(wire.contains("Old pasted hosted text"), "Only the current exchange's attachments travel with a hosted follow-up")
        XCTAssertFalse(wire.contains("An answer about the attachment"), "An answer derived from an earlier attachment is not replayed")
    }

    func testHostedContinueAfterCutOffSendsOriginalQuestionAndEligiblePartialResponse() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)),
                         try partialResult("Partial hosted answer [s1]."), try textResult("Finished hosted answer")]
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let first = try service.start(question: "Cut off question", scope: .everything, label: "Everything")
        guard case .incomplete = await service.run(first, question: "Cut off question", scope: .everything) else {
            return XCTFail("Expected a cut-off answer")
        }
        let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first { $0.uid == first.uid })
        XCTAssertEqual(saved.state, "incomplete")
        let continued = try service.start(question: "Continue", scope: .everything, label: "Everything", threadID: first.threadID)
        guard case .answered = await service.run(continued, question: "Continue", scope: .everything) else {
            return XCTFail("Expected continued hosted answer")
        }
        let wire = try userContent(XCTUnwrap(server.putBodies[2]))
        XCTAssertTrue(wire.contains("Cut off question"))
        XCTAssertTrue(wire.contains("Partial hosted answer"))
        XCTAssertTrue(wire.contains("Owner: Continue"))
        let old = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first { $0.uid == first.uid })
        XCTAssertEqual(old.state, "incomplete", "Continue leaves the cut-off exchange as it was")
        let new = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first { $0.uid == continued.uid })
        XCTAssertNotEqual(new.id, old.id)
        XCTAssertEqual(new.state, "answered")
    }

    func testHostedTranscriptAndSearchIncludeCurrentSpeakerNames() throws {
        let fixture = try AskToolFixture()
        try fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE person SET name='Dana' WHERE id=2")
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence)
                VALUES(1,?,? ,?,'S1',2,'owner',1)
                """, arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000, MadeFixture.t1])
        }
        var tools = fixture.tools
        tools.hostedEligibility = HostedConversationEligibility(joinedAt: 4_500)
        var state = AskTools.State()
        let readText = try tools.run(call: .init(callID: "c", name: "read", arguments: try AskTools.json(AskToolFixture.read)),
                                     exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, state: &state)
        let lines = try XCTUnwrap(try AskToolFixture.object(Data(readText.utf8))["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.first?["speaker"] as? String, "Dana", "The owner's current speaker name travels, not a cached label")
        XCTAssertTrue((lines.first?["text"] as? String)?.contains("Dana:") == true)
        let searchText = try tools.run(call: .init(callID: "s", name: "search",
                                                   arguments: try AskTools.json(["query": "banana", "kinds": [], "from": "", "to": "", "page": ""])),
                                       exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, state: &state)
        let hits = try XCTUnwrap(try AskToolFixture.object(Data(searchText.utf8))["hits"] as? [[String: Any]])
        let hit = try XCTUnwrap(hits.first { ($0["kind"] as? String) == "transcript" })
        XCTAssertEqual(hit["speaker"] as? String, "Dana")
        XCTAssertTrue((hit["snippet"] as? String)?.contains("Dana:") == true)
    }

    func testHostedListAndSearchReturnRecapTitleOnlyForEligibleRecordedRun() throws {
        let fixture = try AskToolFixture()
        try fixture.database.queue.write { db in
            try db.execute(sql: "UPDATE run SET target='1', input_rev=0 WHERE id=1")
            try db.execute(sql: """
                INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES(2,NULL,'extract','999',0,'apple_fm','fm',1,1,'device',0);
                UPDATE summary SET run_id=2 WHERE scope='conversation' AND scope_key='2';
                """)
        }
        var tools = fixture.tools
        tools.hostedEligibility = HostedConversationEligibility(joinedAt: 4_500)
        var state = AskTools.State()
        let listArgs: [String: Any] = ["what": "conversations", "query": "", "from": "", "to": "", "person_id": "",
                                       "topic_id": "", "collection_id": "", "place_id": "", "page": ""]
        let listText = try tools.run(call: .init(callID: "l", name: "list", arguments: try AskTools.json(listArgs)),
                                     exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, state: &state)
        let conversations = try XCTUnwrap(try AskToolFixture.object(Data(listText.utf8))["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.first { ($0["id"] as? Int64) == 1 }?["title"] as? String, "Deck planning")
        XCTAssertNil(conversations.first { ($0["id"] as? Int64) == 2 }?["title"])
        XCTAssertTrue(state.hostedSummaryRuns.contains(1), "A returned title is tracked for the round recheck")

        let searchText = try tools.run(call: .init(callID: "s", name: "search",
                                                   arguments: try AskTools.json(["query": "Deck", "kinds": ["summary"], "from": "", "to": "", "page": ""])),
                                       exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, state: &state)
        let hits = try XCTUnwrap(try AskToolFixture.object(Data(searchText.utf8))["hits"] as? [[String: Any]])
        XCTAssertTrue(hits.contains { ($0["kind"] as? String) == "summary" && ($0["title"] as? String) == "Deck planning" })
        let missingText = try tools.run(call: .init(callID: "s2", name: "search",
                                                    arguments: try AskTools.json(["query": "Footings", "kinds": ["summary"], "from": "", "to": "", "page": ""])),
                                        exchangeID: fixture.exchange.id, exchangeUID: fixture.exchange.uid, state: &state)
        let missing = try XCTUnwrap(try AskToolFixture.object(Data(missingText.utf8))["hits"] as? [[String: Any]])
        XCTAssertTrue(missing.isEmpty, "A recap title from an unknown recorded run stays out of hosted search")
    }

    func testHostedOlderHistoryNoticeAppearsOnlyOnFirstAnsweredMessage() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        try await fixture.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(99,1000,2000,'2026-01-01','closed')")
        }
        server.rounds = [try textResult("First hosted reply"), try textResult("Second hosted reply")]
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let first = try service.start(question: "First notice question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(first, question: "First notice question", scope: .everything) else {
            return XCTFail("Expected first hosted answer")
        }
        let firstSaved = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first { $0.uid == first.uid })
        XCTAssertTrue(firstSaved.answer.contains(HostedConversationEligibility.beforeJoinNotice))
        let second = try service.start(question: "Second notice question", scope: .everything, label: "Everything", threadID: first.threadID)
        guard case .answered = await service.run(second, question: "Second notice question", scope: .everything) else {
            return XCTFail("Expected second hosted answer")
        }
        let secondSaved = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first { $0.uid == second.uid })
        XCTAssertEqual(secondSaved.answer, "Second hosted reply")
    }

    func testForgottenOrPrivateSourceBetweenHostedQuestionsKeepsEarlierAnswerOffTheWire() async throws {
        for (forget, citation) in [(true, " [s1]"), (false, " [s1]"), (true, ""), (false, "")] {
            let fixture = try AskToolFixture(), server = HostedAskFakeServer()
            server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)),
                             try textResult("Earlier marker answer\(citation)."),
                             try toolRound("read", try AskTools.json(AskToolFixture.read)),
                             try textResult("Follow-up answer")]
            let service = makeService(fixture, server, try route(try joined(at: 4_500)))
            let first = try service.start(question: "First marker question", scope: .everything, label: "Everything")
            guard case .answered = await service.run(first, question: "First marker question", scope: .everything) else {
                return XCTFail("Expected first hosted answer")
            }
            let saved = try XCTUnwrap(fixture.asks.exchanges(threadID: first.threadID).first { $0.uid == first.uid })
            XCTAssertEqual(saved.sources.count, citation.isEmpty ? 0 : 1)
            try await fixture.database.queue.write { db in
                if forget {
                    try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,?,?,'none')",
                                   arguments: [MadeFixture.t1, MadeFixture.t1 + 5_000])
                } else {
                    try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAIOrClaude',0)",
                                   arguments: [MadeFixture.t1 - 60_000, MadeFixture.t1 + 1_200_000])
                }
            }
            let second = try service.start(question: "Second marker question", scope: .everything, label: "Everything", threadID: first.threadID)
            guard case .answered = await service.run(second, question: "Second marker question", scope: .everything) else {
                return XCTFail("Expected follow-up hosted answer")
            }
            let wire = try userContent(XCTUnwrap(server.putBodies[2]))
            let secondRound = String(decoding: try JSONSerialization.data(withJSONObject: XCTUnwrap(server.putBodies[3])), as: UTF8.self)
            XCTAssertTrue(wire.contains("First marker question"), "Questions stay replayable after their source is forgotten or private")
            XCTAssertFalse(wire.contains("Earlier marker answer"), "The earlier answer must not leave when one of its sources is gone")
            XCTAssertFalse(secondRound.contains("banana"), "The forgotten or private line must not leave through tools either")
        }
    }

    func testHostedMultiHopInheritedEvidenceStaysOffTheWireAfterSourceIsPrivateOrMissing() async throws {
        for missing in [false, true] {
            let fixture = try AskToolFixture(), server = HostedAskFakeServer()
            try await fixture.database.queue.write { db in
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,1793783100,1793783105,'maple second source','fixture')")
            }
            server.rounds = [
                try toolRound("read", try AskTools.json(AskToolFixture.read)),
                try textResult("Alpha answer marker [s1]."),
                try toolRound("read", try AskTools.json(["what": "conversation", "id": "2", "parts": [], "page": ""])),
                try textResult("Beta derivative marker."),
                try textResult("Gamma answer marker")
            ]
            let service = makeService(fixture, server, try route(try joined(at: 4_500)))
            let a = try service.start(question: "Alpha question", scope: .everything, label: "Everything")
            guard case .answered = await service.run(a, question: "Alpha question", scope: .everything) else {
                return XCTFail("Expected A hosted answer")
            }
            let b = try service.start(question: "Beta question", scope: .everything, label: "Everything", threadID: a.threadID)
            guard case .answered = await service.run(b, question: "Beta question", scope: .everything) else {
                return XCTFail("Expected B hosted answer")
            }
            let savedB = try XCTUnwrap(fixture.asks.exchanges(threadID: a.threadID).first { $0.uid == b.uid })
            XCTAssertTrue(savedB.sources.isEmpty, "B depends on evidence it did not cite")
            let before = try AskPrompt(database: fixture.database).hostedRequest(
                question: "Check history", scope: .everything, threadID: a.threadID, joinedAt: 4_500)
            XCTAssertTrue(before.request.input.contains("Beta derivative marker"))
            try await fixture.database.queue.write { db in
                let inherited = try XCTUnwrap(Int.fetchOne(db, sql: "SELECT count(*) FROM ask_exchange_input WHERE exchange_id=? AND kind='context' AND segment_id=1", arguments: [savedB.id]))
                XCTAssertEqual(inherited, 1, "B persists the inherited A span in ask_exchange_input, not ask_exchange_source")
                if missing {
                    // Import deletion removes segment-linked inputs for both A's source and B's inherited row; the marker stays.
                    try db.execute(sql: "DELETE FROM ask_exchange_source WHERE exchange_id=? AND segment_id=1", arguments: [a.id])
                    try db.execute(sql: "DELETE FROM ask_exchange_input WHERE exchange_id=? AND segment_id=1", arguments: [savedB.id])
                } else {
                    try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAIOrClaude',0)",
                                   arguments: [MadeFixture.t1 - 60_000, MadeFixture.t1 + 1_200_000])
                }
            }
            let c = try service.start(question: "Gamma question", scope: .everything, label: "Everything", threadID: a.threadID)
            guard case .answered = await service.run(c, question: "Gamma question", scope: .everything) else {
                return XCTFail("Expected C hosted answer")
            }
            let wire = try userContent(XCTUnwrap(server.putBodies[4]))
            XCTAssertTrue(wire.contains("Alpha question"))
            XCTAssertTrue(wire.contains("Beta question"))
            XCTAssertTrue(wire.contains("Gamma question"))
            XCTAssertFalse(wire.contains("Alpha answer marker"), "A stops replaying once its source is private or missing")
            XCTAssertFalse(wire.contains("Beta derivative marker"), "B stops replaying when its inherited evidence is private or missing")
        }
    }

    func testHostedAnswerWithoutRecordedProvenanceIsNotReplayedEvenWithACitation() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [try toolRound("read", try AskTools.json(AskToolFixture.read)),
                         try textResult("Unproven answer marker [s1]."), try textResult("Follow-up answer")]
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let first = try service.start(question: "First marker question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(first, question: "First marker question", scope: .everything) else {
            return XCTFail("Expected first hosted answer")
        }
        try await fixture.database.queue.write { db in
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [HostedAskProvenance.key(first.uid)])
            try db.execute(sql: "DELETE FROM ask_exchange_input WHERE exchange_id=? AND kind='context'", arguments: [first.id])
        }
        let second = try service.start(question: "Follow-up question", scope: .everything, label: "Everything", threadID: first.threadID)
        _ = await service.run(second, question: "Follow-up question", scope: .everything)
        let wire = try userContent(XCTUnwrap(server.putBodies[2]))
        XCTAssertFalse(wire.contains("Unproven answer marker"))
    }

    func testHostedHistoryEvidenceSentEarlierIsStillRecheckedAfterRebuildDropsIt() async throws {
        let fixture = try AskToolFixture(), server = HostedAskFakeServer()
        server.rounds = [
            try toolRound("read", try AskTools.json(AskToolFixture.read)),
            try textResult("Alpha answer [s1]."),
            try toolRound("search", try AskTools.json(["query": "no-such-fixture-word", "kinds": [], "from": "", "to": "", "page": ""])),
            try textResult("Must not be sent")
        ]
        final class Gate: @unchecked Sendable {
            let database: RecapDatabase
            private let lock = NSLock()
            private var reads = 0
            private var fired = false
            init(_ database: RecapDatabase) { self.database = database }
            func makePrivateOnSecondCall() async {
                lock.lock()
                reads += 1
                let fire = reads == 2 && !fired
                if fire { fired = true }
                lock.unlock()
                guard fire else { return }
                try? await database.queue.write { db in
                    try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('fixture-private',?,?,'noCloudAIOrClaude',0)",
                                   arguments: [MadeFixture.t1 - 60_000, MadeFixture.t1 + 1_200_000])
                }
            }
        }
        let gate = Gate(fixture.database)
        let service = makeService(fixture, server, try route(try joined(at: 4_500)))
        let a = try service.start(question: "Alpha question", scope: .everything, label: "Everything")
        guard case .answered = await service.run(a, question: "Alpha question", scope: .everything) else {
            return XCTFail("Expected A hosted answer")
        }
        let b = try service.start(question: "Beta question", scope: .everything, label: "Everything", threadID: a.threadID)
        let result = await service.run(b, question: "Beta question", scope: .everything, progress: { update in
            guard update.phrase == "Searching Recap" else { return }
            await gate.makePrivateOnSecondCall()
        })
        guard case .hostedFailed(let failure) = result else {
            return XCTFail("Expected Beta question to stop before another send")
        }
        XCTAssertEqual(failure.message, "A conversation changed. Your question was stopped.")
        XCTAssertEqual(server.putBodies.count, 3, "A used two sends and Beta only one before its sent history source became private")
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
        guard !rounds.isEmpty else { throw URLError(.badServerResponse) }
        let round = rounds.removeFirst()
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

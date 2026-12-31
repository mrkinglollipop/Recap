import Foundation
import GRDB
import XCTest
@testable import Recap

final class OwnModelAskRoutingTests: XCTestCase {
    private struct NeverCloud: AskHTTP {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            XCTFail("A personal Ask must not call a hosted or cloud endpoint")
            throw OwnModelError.unreachable
        }
    }

    func testOnDeviceOnlyOverridesThePersonalSelectionForAsk() async throws {
        struct Device: AskDeviceEngine {
            func respond(request: AskWireRequest, tools: [ProviderToolDefinition],
                         call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
                "Fixture on-phone answer"
            }
        }
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"), model: .init(id: "fixture"), key: nil)
        let client = OwnModelClient { _, _, _ in
            XCTFail("On-Device Only must not reach the selected personal model")
            throw OwnModelError.unreachable
        }
        let asks = AskStore(database: fixture.database)
        let service = AskService(database: fixture.database, asks: asks, http: NeverCloud(), keys: FakeKeys(),
                                 defaults: defaults, device: Device(), isOnDeviceOnly: { true },
                                 ownModel: selection, ownModelClient: client)
        let question = "A fixture on-device question"
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .answered = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("Expected the on-phone answer")
        }
        let row = try XCTUnwrap(asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertNil(row.ownModelSelection)
        XCTAssertEqual(row.engine, "device")
        XCTAssertTrue(row.answer.contains("Fixture on-phone answer"))
    }
    func testOlderHostedAndDeviceRowsKeepTheirEngineWhenPersonalMarkIsAdded() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("fixture.sqlite").path
        do {
            let old = try RecapDatabase(path: path, stopAfter: "own-model-run-provider")
            try old.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Fixture',1,1);
                    INSERT INTO ask_exchange(uid,thread_id,scope_kind,question,answer,state,engine,hosted,asked_at)
                    VALUES ('fixture-cloud',1,'everything','Cloud?','Hosted answer','answered','cloud',1,1),
                           ('fixture-device',1,'everything','Device?','Device answer','answered','device',0,2);
                    """)
            }
        }
        let upgraded = try RecapDatabase(path: path)
        let asks = AskStore(database: upgraded)
        let prior = try asks.exchanges(threadID: 1)
        XCTAssertEqual(prior.map(\.engine), ["cloud", "device"])
        XCTAssertEqual(prior.map(\.answer), ["Hosted answer", "Device answer"])
        XCTAssertEqual(prior.map(\.hosted), [true, false])
        XCTAssertTrue(prior.allSatisfy { $0.ownModelSelection == nil })
        XCTAssertTrue(try upgraded.queue.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check").isEmpty })
    }
    func testPersonalChoiceTakesPrecedenceOverHostedAndPreservesUnsupportedQuestion() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let items = FakeArchiveSecItems()
        let selection = OwnModelSelection(defaults: defaults, items: items)
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com", "RecapHostedProcessingDisclosure": "Fixture.",
            "RecapSignInWithApple": true
        ]))
        let membership = HostedCloudMembershipStore(items: items)
        try membership.save(.init(origin: configuration.origin,
                                  session: .init(token: "fixture", accountID: "fixture", appleUser: "fixture", created: true),
                                  joinedAt: 10, active: true))
        let endpoint = try OwnModelEndpoint("https://desk.example.com")
        let selected = try selection.activate(endpoint: endpoint, model: .init(id: "fixture", toolCalls: false), key: nil)
        let asks = AskStore(database: fixture.database)
        let client = OwnModelClient { _, _, _ in
            XCTFail("A model known not to support tools must not receive a request")
            throw OwnModelError.unreachable
        }
        let service = AskService(database: fixture.database, asks: asks, http: NeverCloud(), keys: FakeKeys(), defaults: defaults,
                                 hosted: .init(configuration: configuration, membershipStore: membership),
                                 ownModel: selection, ownModelClient: client)
        let question = "Will my question stay here?"
        let first = try service.start(question: question, scope: .everything, label: "")
        guard case .ownModelFailed(.doesNotUseTools) = await service.run(first, question: question, scope: .everything) else {
            return XCTFail("Expected the personal model’s tool warning")
        }
        let second = try service.start(question: question, scope: .everything, label: "", threadID: first.threadID)
        try selection.activate(endpoint: OwnModelEndpoint("https://other.example.com"), model: .init(id: "other"), key: nil)
        guard case .ownModelFailed(.selectionChanged) = await service.run(second, question: question, scope: .everything) else {
            return XCTFail("An exchange must not be sent to the replacement model")
        }
        let rows = try asks.exchanges(threadID: first.threadID)
        XCTAssertEqual(rows.map(\.question), [question, question])
        XCTAssertEqual(rows.map(\.state), ["failed", "failed"])
        XCTAssertEqual(rows.map(\.engine), ["cloud", "cloud"])
        XCTAssertEqual(rows.map(\.hosted), [false, false])
        XCTAssertEqual(rows.map(\.ownModelSelection), [selected.uuidString, selected.uuidString])
        XCTAssertEqual(rows.first?.plainError, OwnModelError.doesNotUseTools.errorDescription)
    }

    func testKeepPrivateChangeBeforeASecondRoundBlocksTheToolAndRetainsTheQuestion() async throws {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com/proxy"),
                               model: .init(id: "fixture", context: 32768), key: nil)
        let asks = AskStore(database: fixture.database)
        let sendCount = Box(0)
        let client = OwnModelClient { request, _, _ in
            sendCount.value += 1
            XCTAssertEqual(request.url?.absoluteString, "https://desk.example.com/proxy/v1/chat/completions")
            let tool: String
            if sendCount.value == 1 {
                tool = "recap_tool_check"
            } else {
                XCTAssertEqual(sendCount.value, 2)
                try fixture.write { db in
                    try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES(?,?,?,?,?)",
                                   arguments: [UUID().uuidString, t0, t0 + 1500, RulePrivateLevel.noCloudAI.rawValue, 0])
                }
                tool = "read"
            }
            let call: [String: Any] = ["id": "fixture", "type": "function", "function": ["name": tool, "arguments": "{}"]]
            return (200, try JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["tool_calls": [call]], "finish_reason": "tool_calls"]]
            ]))
        }
        let service = AskService(database: fixture.database, asks: asks, http: NeverCloud(), keys: FakeKeys(),
                                 defaults: defaults, ownModel: selection, ownModelClient: client)
        let question = "A fixture question while a privacy rule changes."
        let exchange = try service.start(question: question, scope: .everything, label: "")
        guard case .ownModelFailed(.privacyChanged) = await service.run(exchange, question: question, scope: .everything) else {
            return XCTFail("Expected the changed privacy rule to block another turn")
        }
        XCTAssertEqual(sendCount.value, 2)
        XCTAssertEqual(try asks.exchanges(threadID: exchange.threadID).last?.question, question)
    }
    func testHistoryContainsOnlyTheSamePersonalEndpointAndNoKeptPrivateSpans() throws {
        let fixture = try QueueFixture()
        let asks = AskStore(database: fixture.database)
        let personal = UUID(), other = UUID()
        _ = try fixture.conversation([("Cited fixture line", t0, t0 + 1_000)])
        let (threadID, id) = try fixture.database.queue.write { db in
            let initial = try asks.beginExchange(db, threadID: nil, question: "Legacy question fixture.",
                                                 scope: .everything, scopeLabel: "", engine: "cloud")
            let history: [(String, UUID?, Bool, AskStore.Scope)] = [
                ("Same endpoint fixture", personal, false, .everything),
                ("Other endpoint fixture", other, false, .everything),
                ("Hosted fixture", nil, true, .everything),
                ("Kept-private fixture", personal, false, .conversation(start: t0, end: t0 + 1000))
            ]
            for (marker, selection, hosted, scope) in history {
                let row = try asks.beginExchange(db, threadID: initial.threadID, question: marker, scope: scope, scopeLabel: "",
                                                 engine: "cloud", hosted: hosted, ownModelSelection: selection)
                _ = try asks.finishExchange(db, exchangeID: row.exchangeID, exchangeUID: row.exchangeUID,
                                            answer: "Answer: " + marker, sources: [], engine: "cloud")
            }
            let cited = try asks.beginExchange(db, threadID: initial.threadID, question: "Cited fixture history",
                                               scope: .everything, scopeLabel: "", engine: "cloud", ownModelSelection: personal)
            let segment = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment"))
            _ = try asks.finishExchange(db, exchangeID: cited.exchangeID, exchangeUID: cited.exchangeUID, answer: "Cited fixture history [a1]",
                                        sources: [.init(segmentID: segment, startTime: t0, endTime: t0 + 1000, quote: "Cited fixture line")],
                                        engine: "cloud")
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES(?,?,?,?,?)",
                           arguments: [UUID().uuidString, t0, t0 + 1500, RulePrivateLevel.noCloudAI.rawValue, 0])
            let current = try asks.beginExchange(db, threadID: initial.threadID, question: "New fixture?", scope: .everything,
                                                 scopeLabel: "", engine: "cloud", ownModelSelection: personal)
            return (current.threadID, current.exchangeID)
        }
        let prompt = AskPrompt(database: fixture.database)
        let own = try prompt.request(question: "New fixture?", scope: .everything, threadID: threadID, excluding: id, ownModelSelection: personal)
        XCTAssertTrue(own.input.contains("Answer: Same endpoint fixture"))
        for marker in ["Legacy question fixture.", "Other endpoint fixture", "Hosted fixture", "Kept-private fixture", "Cited fixture history"] {
            XCTAssertFalse(own.input.contains(marker), marker)
        }
        let ordinary = try prompt.request(question: "New fixture?", scope: .everything, threadID: threadID)
        XCTAssertTrue(ordinary.input.contains("Legacy question fixture."))
        XCTAssertFalse(ordinary.input.contains("Same endpoint fixture"))
    }
}
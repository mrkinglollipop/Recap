import XCTest
import GRDB
@testable import Recap

final class AskToolLoopTests: XCTestCase {
    func testSixToolRoundsThenAnswerWithCitationsAndFiles() async throws {
        let f = try AskToolFixture()
        var rounds: [Data] = []
        for i in 1...6 {
            let call = i == 2 ? AskToolFixture.function("save_file", AskToolFixture.save) : AskToolFixture.function("read", AskToolFixture.read)
            rounds.append(AskToolFixture.response(calls: [call], extra: i == 3 ? [AskToolWireTests.server] : []))
        }
        rounds.append(AskToolFixture.response(text: "# Answer\nIt is in the plan [s1]."))
        let http = AskFakeHTTP(rounds), service = f.service(http)
        let result = await service.run(f.exchange, question: "Tell me", scope: .everything)
        guard case .answered = result else { return XCTFail("Expected answer") }
        let count = await http.count(); XCTAssertEqual(count, 7)
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "answered"); XCTAssertTrue(exchange.answer.contains("[a1]")); XCTAssertFalse(exchange.answer.contains("[s1]"))
        XCTAssertEqual(exchange.sources.count, 1)
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        try f.confirmFiles()
        let files = try f.asks.madeItems(); XCTAssertEqual(files.count, 1); XCTAssertEqual(files[0].exchangeID, exchange.id)
        XCTAssertTrue(files[0].spec.contains("[a1]")); XCTAssertEqual(files[0].sources.count, 1)
        try f.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT outcome FROM ask_attempt ORDER BY id"), Array(repeating: "ok", count: 7))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(cost_microusd) FROM ask_attempt"), 7000)
        }
        let requests = await http.all()
        XCTAssertNotNil(requests.last!.httpBody!.range(of: Data(AskToolWireTests.server.utf8)))
    }
    func testImageAndShellFilesSavedBeforeTheNextRound() async throws {
        let f = try AskToolFixture()
        let initial = AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)], extra: [#"{"type":"image_generation_call","result":"AAECAw=="}"#, #"{"type":"shell_call","output":{"files":[{"container_id":"c1","path":"/workspace/home/data.csv"}]}}"#])
        let http = AskFakeHTTP([initial, Data("A,B\n1,2".utf8), AskToolFixture.response(text: "Files ready")])
        guard case .answered = await f.service(http).run(f.exchange, question: "Make files", scope: .everything) else { return XCTFail() }
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        try f.confirmFiles()
        let files = try f.asks.madeItems(); XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(files.map(\.format)), ["png", "csv"])
        XCTAssertEqual(files.first(where: { $0.format == "png" })?.content, Data([0,1,2,3]))
        let requests = await http.all(); XCTAssertEqual(requests[1].url?.path, "/api/v1/containers/c1/files")
    }
    func testCancelMidRoundKeepsFinishedAttemptsTextAndSavedFile() async throws {
        let f = try AskToolFixture()
        let http = AskFakeHTTP([AskToolFixture.response(text: "Work kept", calls: [AskToolFixture.function("save_file", AskToolFixture.save)])], waitAtEnd: true)
        let task = Task { await f.service(http).run(f.exchange, question: "Make", scope: .everything) }
        while !(await http.isWaiting()) { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        guard case .cancelled = await task.value else { return XCTFail("Expected cancelled") }
        let count = await http.count(); XCTAssertEqual(count, 2)
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "cancelled"); XCTAssertEqual(exchange.answer, "Work kept"); XCTAssertEqual(try f.asks.madeItems().count, 0)
        try f.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT outcome FROM ask_attempt ORDER BY id"), ["ok", "cancelled"])
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT cost_microusd FROM ask_attempt ORDER BY id LIMIT 1"), 1000)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT cost_microusd FROM ask_attempt ORDER BY id DESC LIMIT 1"))
        }
    }
    func testIncompleteKeepsTextAndClosesAttempt() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP([AskToolFixture.response(text: "Partial", status: "incomplete")])
        guard case .incomplete = await f.service(http).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail() }
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.state, "incomplete"); XCTAssertEqual(exchange.answer, "Partial")
        XCTAssertEqual(try f.read { try String.fetchOne($0, sql: "SELECT outcome FROM ask_attempt") }, "incomplete")
    }
    func testKilledInFlightRecoveredAtLaunchAndFileKept() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        _ = try f.call("save_file", AskToolFixture.save, state: &state)
        try f.write { db in _ = try f.asks.beginAttempt(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, provider: "openrouter", model: "x-ai/grok-4.7") }
        try f.service(AskFakeHTTP()).recoverAtLaunch()
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.state, "failed")
        XCTAssertEqual(try f.asks.madeItems().count, 0)
        XCTAssertEqual(try f.read { try String.fetchOne($0, sql: "SELECT outcome FROM ask_attempt") }, "unknown")
    }
    func testDeviceCallsSameToolsAndCreatesNoURLRequestOrAttempt() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP()
        guard case .answered = await f.service(http, onDevice: true, device: Device()).run(f.exchange, question: "Tell", scope: .everything) else { return XCTFail() }
        let count = await http.count(); XCTAssertEqual(count, 0)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_attempt") }, 0)
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.engine, "device"); XCTAssertEqual(exchange.answer, AskService.deviceDisclosure + "\n\nRead it [a1]")
    }
    struct Device: AskDeviceEngine {
        func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
            XCTAssertEqual(tools.count, AskTools.definitions.count)
            let output = try await call(.init(callID: "d", name: "read", arguments: AskTools.json(AskToolFixture.read)))
            XCTAssertTrue(output.contains("s1"))
            return "Read it [s1]"
        }
    }
    func testStaleUIDCannotApplyAnAnswerOrFiles() throws {
        let f = try AskToolFixture(), service = f.service(AskFakeHTTP())
        let stale = AskService.ExchangeID(threadID: f.exchange.threadID, id: f.exchange.id, uid: "other")
        let result = AskToolLoop.Outcome(state: .answered, text: "Wrong", refs: [:], finalAttempt: nil)
        try service.apply(result, exchange: stale, engine: "cloud")
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.state, "asking")
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.answer, "")
    }
    func testFullThreadHistoryAndRuntimeSchema() throws {
        let f = try AskToolFixture()
        var state = AskTools.State(); _ = try f.call("save_file", AskToolFixture.save, state: &state)
        try f.confirmFiles()
        let history = String(repeating: "Long history ", count: 10_000) + "Tail [a1]"
        try f.write { db in
            try f.asks.finishExchange(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, answer: history, sources: [], engine: "cloud")
            try db.execute(sql: "ALTER TABLE person ADD COLUMN fixture_extra TEXT")
        }
        let request = try AskPrompt(database: f.database).request(question: "Next", scope: .everything, threadID: f.exchange.threadID)
        XCTAssertTrue(request.input.contains("Tail")); XCTAssertFalse(request.input.contains("[a1]")); XCTAssertTrue(request.input.contains("File: "))
        XCTAssertTrue(request.instructions.contains("fixture_extra TEXT"))
        // Audit 2 #19: only what sql can read, and never coordinates.
        XCTAssertTrue(request.instructions.contains("place(id INTEGER, name TEXT, created_at INTEGER"))
        XCTAssertFalse(request.instructions.contains("lat REAL")); XCTAssertFalse(request.instructions.contains("place_fix("))
    }
}

extension AskToolLoopTests {
    /// Audit 2 #19: web search privacy is enforced in code. A query naming a person never leaves the
    /// iPhone, and an allowed query goes alone to the only request that has hosted web search.
    func testWebSearchChecksTheQueryAndSendsItAlone() async throws {
        let f = try AskToolFixture()
        let first = AskToolFixture.response(calls: [AskToolFixture.function("web_search", ["query": "Dan bakery hours"], id: "w1"),
                                                    AskToolFixture.function("web_search", ["query": "Cedar Point opening hours"], id: "w2")])
        let http = AskFakeHTTP([first, AskToolFixture.response(text: "Opens at 10."), AskToolFixture.response(text: "Done")])
        guard case .answered = await f.service(http).run(f.exchange, question: "When does Cedar Point open?", scope: .everything) else { return XCTFail("Ask should answer") }
        let requests = await http.all()
        XCTAssertEqual(requests.count, 3, "The refused query is never sent")
        let bodies = requests.map { String(decoding: $0.httpBody ?? Data(), as: UTF8.self) }
        XCTAssertTrue(bodies[1].contains("Cedar Point opening hours")); XCTAssertTrue(bodies[1].contains("openrouter:web_search"))
        XCTAssertFalse(bodies[1].contains("When does Cedar Point open")); XCTAssertFalse(bodies[1].contains("Dan"))
        XCTAssertFalse(bodies[1].contains("\"name\":\"read\""), "The search request has no Recap tools")
        for main in [bodies[0], bodies[2]] { XCTAssertFalse(main.contains("openrouter:web_search")); XCTAssertFalse(main.contains("openrouter:web_fetch")) }
        XCTAssertTrue(bodies[2].contains("Not searched")); XCTAssertTrue(bodies[2].contains("Opens at 10."))
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_attempt") }, 3, "The search request is a paid attempt too")
    }
    func testCOST1RepeatedProviderToolRoundsStopAfterTwelvePaidRequests() async throws {
        let f = try AskToolFixture()
        let round = AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)])
        let http = AskFakeHTTP(Array(repeating: round, count: 20))
        guard case .incomplete = await f.service(http).run(f.exchange, question: "Find this", scope: .everything) else { return XCTFail("Runaway tool rounds must stop") }
        let count = await http.count()
        XCTAssertEqual(count, 12)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_attempt WHERE ended_at IS NOT NULL") }, 12)
        // Opening/launch recovery has no route back into paid work.
        for _ in 0..<10 { try AskService.recoverAtLaunch(database: f.database) }
        let after = await http.count()
        XCTAssertEqual(after, 12)
    }
}

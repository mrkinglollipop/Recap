import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor
final class SiriAskingTests: XCTestCase {
    private func choices() -> AskModelSettings {
        let name = "siri5." + UUID().uuidString
        let defaults = AccountSettings(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys(), catalog: AskUIModelTests.Catalog())
    }
    func testColdInboxDeliversOnceInEverythingScope() async throws {
        let f = try AskToolFixture(), inbox = SiriAsking()
        let http = AskFakeHTTP([AskToolFixture.response(text: "Dana chose cedar.")])
        inbox.ask("What did Dana choose?")
        XCTAssertFalse(inbox.deliver(to: nil))
        let unavailable = AskCoordinator(database: nil, service: nil, choices: choices())
        XCTAssertFalse(inbox.deliver(to: unavailable))
        XCTAssertEqual(inbox.pending.count, 1)
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        model.open(scope: .person(id: 2), hint: "Dan")
        XCTAssertTrue(inbox.deliver(to: model))
        XCTAssertTrue(model.presented); XCTAssertTrue(model.running)
        XCTAssertFalse(inbox.deliver(to: model))
        await model.settle()
        XCTAssertEqual(model.exchanges.count, 1)
        XCTAssertEqual(model.exchanges.first?.question, "What did Dana choose?")
        XCTAssertEqual(model.exchanges.first?.scope, .everything)
        XCTAssertEqual(model.exchanges.first?.scopeLabel, "")
        let count = await http.count(); XCTAssertEqual(count, 1)
    }
    func testFastAnswerReturnsTextAndKeepsNormalThreadAndReceipt() async throws {
        let f = try AskToolFixture(), inbox = SiriAsking()
        let http = AskFakeHTTP([AskToolFixture.response(text: "Cedar, on Friday.")])
        let answer = try await SiriQuestionRun.respond(question: "When?", service: f.service(http), choices: choices(), seconds: 1, inbox: inbox) {
            XCTFail("A fast answer must stay in Siri")
        }
        XCTAssertEqual(answer, "Cedar, on Friday."); XCTAssertTrue(inbox.pending.isEmpty)
        let thread = try XCTUnwrap(f.asks.threads(limit: 10).first { $0.title == "When?" })
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: thread.id).first)
        XCTAssertEqual(exchange.scope, .everything); XCTAssertEqual(exchange.state, "answered")
        XCTAssertEqual(exchange.answer, answer)
        let receipt = try f.read { try Row.fetchOne($0, sql: "SELECT * FROM ask_attempt WHERE exchange_id=?", arguments: [exchange.id]) }
        XCTAssertEqual(receipt?["outcome"] as String?, "ok")
        XCTAssertEqual(receipt?["cost_microusd"] as Int64?, 1000)
    }
    func testSlowAnswerHandsOffExistingTaskAndFinishesInSheet() async throws {
        let f = try AskToolFixture(), inbox = SiriAsking(), http = HeldHTTP()
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        var handedOff = false
        let answer = try await SiriQuestionRun.respond(question: "A slow question", service: f.service(http), choices: choices(), seconds: 0.02, inbox: inbox) {
            handedOff = true
            guard case .running(let run) = inbox.pending.first else { return XCTFail("Missing running thread") }
            XCTAssertFalse(run.task.isCancelled)
            XCTAssertEqual(try f.asks.exchanges(threadID: run.exchange.threadID).first?.state, "asking")
            XCTAssertTrue(inbox.deliver(to: model))
            XCTAssertTrue(model.presented); XCTAssertTrue(model.running)
            XCTAssertEqual(model.exchanges.first?.question, "A slow question")
        }
        XCTAssertTrue(handedOff); XCTAssertEqual(answer, "Question is running in Recap.")
        await http.release()
        await model.settle()
        // The coordinator completion observer and the service share the same task.
        for _ in 0..<100 where model.running { await Task.yield() }
        XCTAssertFalse(model.running)
        XCTAssertEqual(model.exchanges.first?.state, "answered")
        XCTAssertEqual(model.exchanges.first?.answer, "Finished after hand-off.")
        let count = await http.count(); XCTAssertEqual(count, 1, "Hand-off must not submit a second request")
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_exchange WHERE question='A slow question'") }, 1)
    }
    func testCancelAfterHandoffKeepsFinishedRoundAndFile() async throws {
        let f = try AskToolFixture(), inbox = SiriAsking()
        let http = AskFakeHTTP([AskToolFixture.response(text: "Kept progress", calls: [AskToolFixture.function("save_file", AskToolFixture.save)])], waitAtEnd: true)
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        _ = try await SiriQuestionRun.respond(question: "Make notes", service: f.service(http), choices: choices(), seconds: 0.02, inbox: inbox) {
            XCTAssertTrue(inbox.deliver(to: model))
        }
        for _ in 0..<200 {
            if await http.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await http.isWaiting(); XCTAssertTrue(waiting)
        model.cancel(); await model.settle()
        for _ in 0..<100 where model.running { await Task.yield() }
        XCTAssertEqual(model.exchanges.first?.state, "cancelled")
        XCTAssertEqual(model.exchanges.first?.answer, "Kept progress")
        XCTAssertEqual(model.files.count, 0)
        let proposal = try XCTUnwrap(model.actions.first { $0.kind == "save_file" && $0.state == "proposed" })
        await model.addAction(proposal)
        XCTAssertEqual(model.files.count, 1)
        await model.addAction(proposal)
        XCTAssertEqual(model.files.count, 1)
    }
    func testBusySheetRetainsNextQuestion() async throws {
        let f = try AskToolFixture(), inbox = SiriAsking(), http = HeldHTTP()
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        model.open(); model.submit("First")
        inbox.ask("Second")
        XCTAssertFalse(inbox.deliver(to: model)); XCTAssertEqual(inbox.pending.count, 1)
        await http.release(); await model.settle()
        XCTAssertTrue(inbox.deliver(to: model)); await model.settle()
        XCTAssertEqual(model.exchanges.first?.question, "Second")
        XCTAssertEqual(model.exchanges.count, 1, "A voice question starts its own everything thread")
    }
    func testMountedInboxShowsRunningQuestionOnce() async throws {
        let f = try AskToolFixture(), inbox = SiriAsking(), http = HeldHTTP()
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        inbox.ask("What did Dana say about cedar?")
        let host = QuestionHost(model: model, inbox: inbox)
        try await LiveAccessibility.host(host, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(model.presented); XCTAssertTrue(model.running)
            XCTAssertTrue(inbox.pending.isEmpty)
            let window = try XCTUnwrap(view.window)
            let labels = LiveAccessibility.elements(in: window).map(\.label).joined(separator: " ")
            XCTAssertTrue(labels.contains("What did Dana say about cedar?"), labels)
            XCTAssertTrue(labels.contains("Cancel"), labels)
            let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/siri5-shots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("question-running.png"))
            await http.release(); await model.settle()
            XCTAssertEqual(model.exchanges.count, 1)
        }
    }

    private struct QuestionHost: View {
        // AskRoot owns an observed coordinator. The presenting view must observe it too,
        // so the sheet's binding is re-evaluated after the inbox changes presentation.
        @ObservedObject var model: AskCoordinator
        let inbox: SiriAsking
        var body: some View {
            Text("Recap").modifier(SiriQuestionDelivery(model: model, inbox: inbox))
                .sheet(isPresented: Binding(get: { model.presented }, set: { model.presented = $0 })) { AskSheet(model: model) }
        }
    }

    private actor HeldHTTP: AskHTTP {
        private var released = false
        private var gate: CheckedContinuation<Void, Never>?
        private var requests = 0
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests += 1
            if !released { await withCheckedContinuation { gate = $0 } }
            try Task.checkCancellation()
            return (AskToolFixture.response(text: "Finished after hand-off."), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        func release() { released = true; gate?.resume(); gate = nil }
        func count() -> Int { requests }
    }
}

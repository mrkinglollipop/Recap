import XCTest
import GRDB
@testable import Recap

final class AskAttachmentTests: XCTestCase {
    static let image = AskAttachment(name: "photo.png", mimeType: "image/png", bytes: Data([0, 1, 2]))
    static let pdf = AskAttachment(name: "plan.pdf", mimeType: "application/pdf", bytes: Data([0x25, 0x50, 0x44, 0x46, 0xff]))
    static let text = AskAttachment(name: "notes.txt", mimeType: "text/plain", bytes: Data("Cedar costs $4,800.".utf8))
    private func user(_ attachments: [AskAttachment]) throws -> [String: Any] {
        let input = AskWireRequest(model: "fixture/tools", instructions: "prompt", input: "Question", attachments: attachments)
        let wire = try OpenRouterProviderAdapter().request(for: input, round: .init(tools: [], serverTools: [], priorTurns: []), key: "placeholder")
        return try XCTUnwrap((AskToolFixture.object(wire.httpBody!)["input"] as? [[String: Any]])?.first)
    }
    func testImageIsAnInputImageBeforeUTF8Detection() throws {
        let parts = try XCTUnwrap(user([Self.image])["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0]["text"] as? String, "Question")
        XCTAssertEqual(parts[1]["type"] as? String, "input_image")
        XCTAssertEqual(parts[1]["image_url"] as? String, "data:image/png;base64,AAEC")
    }
    func testPDFAndOtherBinaryBecomeInputFiles() throws {
        let binary = AskAttachment(name: "archive.zip", mimeType: "application/zip", bytes: Data([0xff, 0xfe]))
        let parts = try XCTUnwrap(user([Self.pdf, binary])["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[1]["type"] as? String, "input_file")
        XCTAssertEqual(parts[1]["filename"] as? String, "plan.pdf")
        XCTAssertEqual(parts[1]["file_data"] as? String, Self.pdf.dataURL)
        XCTAssertEqual(parts[2]["file_data"] as? String, binary.dataURL)
    }
    func testTextAndUTF8FilesInlineWithTheirNames() throws {
        let unknown = AskAttachment(name: "data.custom", mimeType: "application/octet-stream", bytes: Data("Hello 👋".utf8))
        let parts = try XCTUnwrap(user([Self.text, unknown])["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0]["type"] as? String, "input_text")
        XCTAssertEqual(parts[0]["text"] as? String, "Question\n\nFile: notes.txt\nCedar costs $4,800.\n\nFile: data.custom\nHello 👋")
    }
    func testNoAttachmentsKeepsOriginalStringAndBytes() throws {
        XCTAssertEqual(try user([])["content"] as? String, "Question")
        let request = AskWireRequest(model: "fixture/tools", instructions: "prompt", input: "Question")
        let wire = try OpenRouterProviderAdapter().request(for: request, round: .init(tools: [], serverTools: [], priorTurns: []), key: "placeholder")
        XCTAssertNotNil(wire.httpBody?.range(of: Data(#"[{"content":"Question","role":"user"}]"#.utf8)))
    }
    func testMigrationAfterAskAgentKeepsOldRowsAndRoundTripsBytesOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("attachments.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "ask-agent"), oldStore = AskStore(database: old)
        let id = try old.queue.write { try oldStore.beginExchange($0, threadID: nil, question: "Old question", scope: .everything, scopeLabel: "") }
        let rows = try old.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM ask_exchange") }
        try old.queue.close()
        let db = try RecapDatabase(path: path), store = AskStore(database: db)
        let oldColumns = rows[0].columnNames.map { "\"\($0)\"" }.joined(separator: ",")
        try db.queue.read { connection in
            XCTAssertEqual(try Row.fetchAll(connection, sql: "SELECT \(oldColumns) FROM ask_exchange"), rows)
            XCTAssertEqual(try Int.fetchAll(connection, sql: "SELECT hosted FROM ask_exchange"), [0])
            try MigrationTestOrder.assertTail(String.fetchAll(connection, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "ask-agent")
            XCTAssertEqual(try connection.columns(in: "ask_attachment").map(\.name), ["exchange_id", "position", "uid", "name", "mime_type", "bytes"])
        }
        let files = [Self.image, Self.pdf, Self.text]
        _ = try db.queue.write { try store.beginExchange($0, threadID: id.threadID, question: "New question", scope: .everything, scopeLabel: "", attachments: files) }
        XCTAssertEqual(try store.exchanges(threadID: id.threadID).last?.attachments, files)
        try db.queue.close()
        let reopened = try RecapDatabase(path: path), readStore = AskStore(database: reopened)
        defer { try? reopened.queue.close() }
        XCTAssertEqual(try readStore.exchanges(threadID: id.threadID).last?.attachments, files)
        try reopened.queue.write { connection in
            try connection.execute(sql: "DELETE FROM ask_exchange WHERE thread_id=?", arguments: [id.threadID])
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM ask_attachment"), 0)
            XCTAssertTrue(try Row.fetchAll(connection, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }
    func testLaterTurnResendsEarlierAndCurrentAttachmentsButNotAnotherThread() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP([AskToolFixture.response(text: "First"), AskToolFixture.response(text: "Second")])
        let service = f.service(http)
        let first = try service.start(question: "Read this", scope: .everything, label: "", attachments: [Self.pdf, Self.text])
        _ = await service.run(first, question: "Read this", scope: .everything)
        _ = try service.start(question: "Other", scope: .everything, label: "", attachments: [Self.image])
        let second = try service.start(question: "Compare", scope: .everything, label: "", threadID: first.threadID, attachments: [Self.image])
        _ = await service.run(second, question: "Compare", scope: .everything)
        let request = try AskPrompt(database: f.database).request(question: "Compare", scope: .everything, threadID: first.threadID, excluding: second.id)
        XCTAssertEqual(request.attachments, [Self.pdf, Self.text, Self.image])
        XCTAssertTrue(request.input.contains("Attachments: plan.pdf (attachment_id: \(Self.pdf.id)), notes.txt (attachment_id: \(Self.text.id))"))
        XCTAssertTrue(request.input.contains("attachment_id: \(Self.image.id)"))
        let sent = await http.all()
        let content = try XCTUnwrap((AskToolFixture.object(sent[1].httpBody!)["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 3)
        XCTAssertEqual(content[1]["filename"] as? String, "plan.pdf")
        XCTAssertEqual(content[2]["image_url"] as? String, Self.image.dataURL)
        XCTAssertTrue((content[0]["text"] as? String)?.contains("File: notes.txt") == true)
    }
    func testStopDuringFirstRequestKeepsAttachmentsAlreadySaved() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP(waitAtEnd: true), service = f.service(http)
        let exchange = try service.start(question: "Read", scope: .everything, label: "", attachments: [Self.pdf])
        XCTAssertEqual(try f.asks.exchanges(threadID: exchange.threadID).last?.attachments, [Self.pdf])
        let task = Task { await service.run(exchange, question: "Read", scope: .everything) }
        for _ in 0..<1000 { if await http.isWaiting() { break }; try await Task.sleep(for: .milliseconds(1)) }
        let waiting = await http.isWaiting(); XCTAssertTrue(waiting)
        task.cancel(); _ = await task.value
        let kept = try XCTUnwrap(f.asks.exchanges(threadID: exchange.threadID).last)
        XCTAssertEqual(kept.state, "cancelled"); XCTAssertEqual(kept.attachments, [Self.pdf])
    }
    func testDeviceEngineReceivesOnlyInlinedText() async throws {
        let f = try AskToolFixture(), device = Device(), service = f.service(AskFakeHTTP(), onDevice: true, device: device)
        let exchange = try service.start(question: "Read", scope: .everything, label: "", attachments: [Self.image, Self.pdf, Self.text])
        _ = await service.run(exchange, question: "Read", scope: .everything)
        XCTAssertTrue(device.input.contains("File: notes.txt\nCedar costs $4,800.")); XCTAssertTrue(device.attachments.isEmpty)
        XCTAssertFalse(device.input.contains(Self.pdf.dataURL)); XCTAssertFalse(device.input.contains(Self.image.dataURL))
    }
    final class Device: AskDeviceEngine {
        var input = "", attachments: [AskAttachment] = []
        func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
            input = request.input; attachments = request.attachments; return "Done"
        }
    }
}

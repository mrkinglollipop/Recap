import XCTest
import GRDB
@testable import Recap

@MainActor final class OwnModelAskLoopTests: XCTestCase {
    func testAnUnsupportedPersonalModelLeavesTheQuestionOnThePhone() async throws {
        let fixture = try QueueFixture()
        let asks = AskStore(database: fixture.database)
        let ids = try fixture.database.queue.write { db in
            try asks.beginExchange(db, question: "A fixture question that must not be sent", scope: .everything, scopeLabel: "Library")
        }
        let endpoint = try OwnModelEndpoint("https://computer.example.com/proxy")
        let profile = OwnModelProfile(id: UUID(), endpoint: endpoint, model: .init(id: "fixture", toolCalls: false), key: nil)
        let client = OwnModelClient { _, _, _ in
            XCTFail("An unsupported model must not receive the question or its attachments.")
            throw OwnModelError.unreachable
        }
        let loop = OwnModelAskLoop(database: fixture.database, asks: asks, tools: AskTools(database: fixture.database, asks: asks),
                                   profile: profile, client: client)
        let result = await loop.run(exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID,
                                    request: .init(model: "anything", instructions: "Test", input: "A private fixture question"))
        XCTAssertEqual(result.state, .failed(.doesNotUseTools))
        let stored = try fixture.database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT question FROM ask_exchange WHERE id=?", arguments: [ids.exchangeID])
        }
        XCTAssertEqual(stored, "A fixture question that must not be sent")
    }
}
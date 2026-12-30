import XCTest
import SwiftUI
@testable import Recap

@MainActor final class AskRecapCardTests: XCTestCase {
    // Deleted: this host-dependent render/size assertion pinned presentation details rather than user behavior.
    /// The Ask card's Split here and Undo wake the Recaps list and Day view like the owner's own Separate.
    func testAskSplitAndUndoRefreshRecapsLikeOwnerSeparate() async throws {
        let f = try AskRecapActionsTests.Fixture()
        let id = try f.queue.conversation([("first",t0,t0+10_000),("hello again",t0+50_000,t0+60_000)])
        let split = try f.action(.separate, ["conversation_id": String(id), "line": "2"])
        let model = AskCoordinator(database: f.queue.database, service: nil, choices: AskModelSettings(defaults: f.defaults, keys: AskToolFixture.Keys()), recapActions: f.registry)
        let applied = expectation(forNotification: TranscriptsModel.didDrain, object: nil)
        await model.addAction(split)
        XCTAssertEqual(try f.queue.store.conversations().count, 2)
        await fulfillment(of: [applied], timeout: 1)
        let undone = expectation(forNotification: TranscriptsModel.didDrain, object: nil)
        model.undoAction(try f.saved(split))
        XCTAssertEqual(try f.queue.store.conversations().count, 1)
        await fulfillment(of: [undone], timeout: 1)
    }
}

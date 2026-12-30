import XCTest
import GRDB
import SwiftUI
@testable import Recap

final class AskTopicActionsTests: XCTestCase {
    struct World {
        let f: AskRecapActionsTests.Fixture
        let store: PeopleTopicsStore
        let one: Int64
        let two: Int64
        let conversation: Int64
        init() throws {
            f = try .init(); store = .init(database: f.queue.database)
            conversation = try f.completed()
            one = try store.createTopic(title: "Gardening")
            two = try store.createTopic(title: "Flowers")
            try store.renameTopic(id: two, to: "Roses")
            try store.add(conversation: conversation, toTopic: two)
            try store.setHidden(id: two, true)
            try store.setPinned(id: two, true)
        }
        func args(_ action: AskRecapAction) -> [String: String] {
            switch action {
            case .createTopic: return ["title": "original fact"]
            case .renameTopic: return ["topic_id": String(two), "title": "Rose garden"]
            case .mergeTopics: return ["keep_id": String(one), "remove_id": String(two)]
            case .addTopic: return ["conversation_id": String(conversation), "topic_id": String(one)]
            case .removeTopic: return ["conversation_id": String(conversation), "topic_id": String(two)]
            case .setTopics: return ["conversation_id": String(conversation), "topic_ids": String(one)]
            default: return ["topic_id": String(two)]
            }
        }
        func snapshot() throws -> TopicActionSnapshot {
            try f.queue.database.queue.read { try TopicActionSnapshot.capture($0, topics: [one,two, max(one,two)+1], conversation: conversation,
                names: ["Gardening", "Flowers", "Roses", "Rose garden", "original fact"]) }
        }
    }
    func testEveryTopicActionCancelApplyOnceAndDurableUndoExactlyRestore() throws {
        for action in AskRecapAction.allCases where action.isTopic {
            let w = try World(), before = try w.snapshot()
            let cancelled = try w.f.action(action, w.args(action))
            XCTAssertEqual(try w.snapshot(), before, action.rawValue)
            try AskActionStore(database: w.f.queue.database).finish(uid: cancelled.uid, state: "cancelled")
            try w.f.registry.apply(uid: cancelled.uid)
            XCTAssertEqual(try w.snapshot(), before, action.rawValue)
            let card = try w.f.action(action, w.args(action))
            XCTAssertTrue(card.detail.contains("Before:")); XCTAssertTrue(card.detail.contains("After:"))
            try w.f.registry.apply(uid: card.uid)
            XCTAssertEqual(try w.f.saved(card).state, "added", action.rawValue)
            let applied = try w.snapshot()
            try w.f.registry.apply(uid: card.uid)
            XCTAssertEqual(try w.snapshot(), applied, action.rawValue)
            // A new registry has no in-memory undo closure: the receipt must survive reload.
            try AskRecapActions(database: w.f.queue.database).undo(uid: card.uid)
            XCTAssertEqual(try w.snapshot(), before, action.rawValue)
            XCTAssertEqual(try w.f.saved(card).state, "undone")
            try w.f.registry.undo(uid: card.uid)
            XCTAssertEqual(try w.snapshot(), before)
            XCTAssertTrue(try w.f.queue.rows("PRAGMA foreign_key_check").isEmpty)
        }
    }
    func testAllExistingTargetActionsRefuseChangedOrVanishedTarget() throws {
        for action in AskRecapAction.allCases where action.isTopic && action != .createTopic {
            for vanished in [false,true] {
                let w = try World(), card = try w.f.action(action, w.args(action))
                if vanished { _ = try w.store.deleteTopic(id: w.two) }
                else { try w.store.renameTopic(id: w.two, to: "Changed since plan") }
                let changed = try w.snapshot()
                XCTAssertThrowsError(try w.f.registry.apply(uid: card.uid), action.rawValue)
                XCTAssertEqual(try w.snapshot(), changed)
                XCTAssertEqual(try w.f.saved(card).state, "proposed")
            }
        }
    }
    func testCreateStaleMatchesAndDuplicateNameRefuseAndEmptySetRestores() throws {
        let w = try World()
        let card = try w.f.action(.createTopic, ["title": "original fact"])
        _ = try w.store.createTopic(title: "Another topic")
        XCTAssertThrowsError(try w.f.registry.apply(uid: card.uid))
        let clear = try w.f.action(.setTopics, ["conversation_id": String(w.conversation), "topic_ids": ""])
        let before = try w.snapshot()
        try w.f.registry.apply(uid: clear.uid)
        XCTAssertEqual(try w.store.topics(conversation: w.conversation), [])
        try w.f.registry.undo(uid: clear.uid)
        XCTAssertEqual(try w.snapshot(), before)
    }
    func testUndoRefusesNewerEditsAndLeavesUnrelatedTopicsAlone() throws {
        let w = try World()
        let unrelated = try w.store.createTopic(title: "Unrelated")
        let card = try w.f.action(.mergeTopics, w.args(.mergeTopics))
        try w.f.registry.apply(uid: card.uid)
        try w.f.registry.undo(uid: card.uid)
        XCTAssertNotNil(try w.store.topic(unrelated))
        let pin = try w.f.action(.pinTopic, ["topic_id": String(w.one)])
        try w.f.registry.apply(uid: pin.uid)
        try w.store.renameTopic(id: w.one, to: "New owner edit")
        XCTAssertThrowsError(try w.f.registry.undo(uid: pin.uid))
        XCTAssertEqual(try w.store.topic(w.one)?.title, "New owner edit")
    }
    /// aska5-audit: a membership change marks the topic summary dirty, and the next processing pass
    /// (every transcript drain or foreground kicks one) rewrites the summary bookkeeping on the topic row.
    /// That automatic refresh is not an owner edit; Undo must still restore the prior topic state.
    @MainActor func testUndoSurvivesAutomaticTopicSummaryPass() async throws {
        for action in AskRecapAction.allCases where action.isTopic {
            let w = try World()
            try await w.f.queue.database.queue.write { try $0.execute(sql: "UPDATE thread SET summary_dirty=0") }
            let before = try w.snapshot()
            let card = try w.f.action(action, w.args(action))
            try w.f.registry.apply(uid: card.uid)
            let summaries = TopicSummaryService(database: w.f.queue.database, defaults: w.f.defaults, client: TopicSummaryTests.Fake())
            await summaries.refreshPending()
            XCTAssertNoThrow(try w.f.registry.undo(uid: card.uid), action.rawValue)
            XCTAssertEqual(try w.f.saved(card).state, "undone", action.rawValue)
            XCTAssertEqual(try w.snapshot(), before, action.rawValue)
        }
    }
    func testMergeAndDeleteRestoreTopicInputReferences() throws {
        for action in [AskRecapAction.mergeTopics, .deleteTopic] {
            let w = try World()
            try w.f.queue.database.queue.write { db in
                try db.execute(sql: "UPDATE ask_exchange SET scope_topic_id=? WHERE id=?", arguments: [w.two,w.f.exchange.id])
                try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,topic_id) VALUES(?,?)", arguments: [w.f.exchange.id,w.two])
            }
            let before = try w.snapshot(), card = try w.f.action(action, w.args(action))
            try w.f.registry.apply(uid: card.uid)
            try w.f.registry.undo(uid: card.uid)
            XCTAssertEqual(try w.snapshot(), before)
        }
    }
    @MainActor func testTopicTapAndUndoNeverKickCloudProcessingOrQueueJobs() async throws {
        for action in AskRecapAction.allCases where action.isTopic {
            let w = try World()
            let choices = AskModelSettings(defaults: w.f.defaults, keys: AskToolFixture.Keys())
            let model = AskCoordinator(database: w.f.queue.database, service: nil, choices: choices, recapActions: w.f.registry)
            var kicks = 0
            model.kickProcessing = { kicks += 1 }
            let before = try w.snapshot(), jobs = try w.f.queue.count("SELECT count(*) FROM job")
            let card = try w.f.action(action, w.args(action))
            await model.addAction(card)
            XCTAssertEqual(try w.f.saved(card).state, "added", action.rawValue)
            model.undoAction(try w.f.saved(card))
            XCTAssertEqual(try w.f.saved(card).state, "undone", action.rawValue)
            XCTAssertEqual(try w.snapshot(), before, action.rawValue)
            XCTAssertEqual(try w.f.queue.count("SELECT count(*) FROM job"), jobs, action.rawValue)
            XCTAssertEqual(kicks, 0, action.rawValue)
        }
    }
    @MainActor func testRenderEveryTopicCardFoldedUnfoldedLightDark() async throws {
        let w = try World()
        let choices = AskModelSettings(defaults: w.f.defaults, keys: AskToolFixture.Keys())
        let model = AskCoordinator(database: w.f.queue.database, service: nil, choices: choices)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/aska5-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for action in AskRecapAction.allCases where action.isTopic {
            let card = try w.f.action(action, w.args(action))
            for (name, size, sizeClass) in [("folded", CGSize(width: 466,height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951,height: 669), .regular)] {
                for (mode, scheme) in [("light",ColorScheme.light),("dark",.dark)] {
                    let root = NavigationStack { ScrollView { AskActionCard(action: card, model: model).padding() } }.preferredColorScheme(scheme)
                    try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                        let labels = LiveAccessibility.elements(in: view).map(\.label).joined(separator: "\n")
                        for expected in ["Before:", "After:", "Confirm", "Cancel"] { XCTAssertTrue(labels.contains(expected), labels) }
                        let image = UIGraphicsImageRenderer(size: size).image { _ in view.drawHierarchy(in: CGRect(origin:.zero,size:size),afterScreenUpdates:true) }
                        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("\(action.rawValue)-\(name)-\(mode).png"))
                    }
                }
            }
        }
    }
}

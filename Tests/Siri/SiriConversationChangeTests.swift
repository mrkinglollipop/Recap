import XCTest
import GRDB
@testable import Recap

/// SIRI273-8: Redo, Combine and Separate by voice run Ask's own actions, so each leaves an Ask card.
/// The fixture's registry has stub keys and no AI is called: Redo is only queued, never sent.
final class SiriConversationChangeTests: XCTestCase {
    private typealias Fixture = AskRecapActionsTests.Fixture

    private func entity(_ id: Int64, _ title: String) -> ConversationEntity {
        ConversationEntity(id: String(id), title: title, gist: "", day: "", place: "", people: [], startMs: 0, endMs: 0, subtitle: "")
    }

    private func cards(_ f: Fixture) throws -> [String] {
        try f.queue.database.queue.read { db in try String.fetchAll(db, sql: "SELECT kind||':'||state FROM ask_action ORDER BY rowid") }
    }

    func testSplitAndCombineAreAskCardsAndUndoThatReversesTheCombine() async throws {
        let f = try Fixture()
        let id = try f.queue.conversation([("first", t0, t0 + 10_000), ("hello again", t0 + 50_000, t0 + 60_000)])
        let original = try f.queue.store.conversations().map { [$0.startTime, $0.endTime] }
        let talk = entity(id, "Talk")
        let moment = MomentEntity(id: "\(t0 + 50_000)-\(t0 + 60_000)", text: "hello again", conversationTitle: "Talk")
        let separate = SeparateConversationIntent(conversation: talk, moment: moment, database: f.queue.database, registry: f.registry)

        let preview = await separate.validate()
        guard case .ready(_, _, let count) = preview else { return XCTFail("\(preview)") }
        XCTAssertEqual(count, 1)
        let none = try cards(f)
        XCTAssertEqual(none, [], "checking before the confirmation writes nothing")

        let split = await separate.edit()
        XCTAssertEqual(split, .done("Split “Talk” into two conversations. Recap is writing their recaps."))
        XCTAssertTrue(split.spoken.contains("undo that"))
        let halves = try f.queue.store.conversations()
        XCTAssertEqual(halves.count, 2)
        let afterSplit = try cards(f)
        XCTAssertEqual(afterSplit, ["separate_conversation:added"])

        let right = try XCTUnwrap(halves.last).id
        let combine = CombineConversationsIntent(conversation: talk, other: entity(right, "Later"), database: f.queue.database, registry: f.registry)
        let combined = await combine.edit()
        XCTAssertEqual(combined, .done("Combined “Talk” and “Later”. Recap is writing the new recap."))
        let joined = try f.queue.store.conversations().map { [$0.startTime, $0.endTime] }
        XCTAssertEqual(joined, original)

        let undone = await UndoLastChangeIntent(database: f.queue.database).edit()
        XCTAssertEqual(undone, .done("Undid combining those conversations."))
        let ids = try f.queue.store.conversations().map(\.id)
        XCTAssertEqual(ids, [id, right])
        let states = try cards(f)
        XCTAssertEqual(states, ["separate_conversation:added", "combine_conversations:undone"])
    }

    func testSeparateRefusesTheFirstLineOrALineNotInTheConversation() async throws {
        let f = try Fixture()
        let id = try f.queue.conversation([("first", t0, t0 + 10_000), ("hello again", t0 + 50_000, t0 + 60_000)])
        let talk = entity(id, "Talk")
        let first = MomentEntity(id: "\(t0)-\(t0 + 10_000)", text: "first", conversationTitle: "Talk")
        let atStart = await SeparateConversationIntent(conversation: talk, moment: first, database: f.queue.database, registry: f.registry).validate()
        XCTAssertEqual(atStart, .refused("That's where the conversation starts, so there's nothing to split there."))

        let elsewhere = MomentEntity(id: "\(t0 + 900_000)-\(t0 + 910_000)", text: "elsewhere", conversationTitle: "Other")
        let missing = await SeparateConversationIntent(conversation: talk, moment: elsewhere, database: f.queue.database, registry: f.registry).edit()
        XCTAssertEqual(missing, .refused("I couldn't find that line in “Talk”. Nothing changed."))
        let none = try cards(f)
        XCTAssertEqual(none, [])
        let ids = try f.queue.store.conversations().map(\.id)
        XCTAssertEqual(ids, [id], "a refused split changes nothing")
    }

    /// A refusal from the registry's planner reaches Siri as words, before and after the confirmation,
    /// and leaves no card that could still be tapped.
    func testCombineRefusesTheSameOrAMissingConversationWithAReason() async throws {
        let f = try Fixture()
        let id = try f.queue.conversation([("first", t0, t0 + 10_000)])
        let talk = entity(id, "Talk")
        let same = await CombineConversationsIntent(conversation: talk, other: talk, database: f.queue.database, registry: f.registry).validate()
        XCTAssertEqual(same, .refused("That's the same conversation, so nothing changed."))

        let gone = CombineConversationsIntent(conversation: talk, other: entity(9_999, "Gone"), database: f.queue.database, registry: f.registry)
        let early = await gone.validate()
        XCTAssertEqual(early, .refused("That conversation isn't in Recap any more."))
        let late = await gone.edit()
        XCTAssertEqual(late, .refused("That conversation isn't in Recap any more."))
        let proposed = try f.queue.count("SELECT count(*) FROM ask_action WHERE state='proposed'")
        XCTAssertEqual(proposed, 0)
        let ids = try f.queue.store.conversations().map(\.id)
        XCTAssertEqual(ids, [id])
    }

    func testRedoQueuesAnAskCardThatUndoThatLeavesToTheApp() async throws {
        let f = try Fixture()
        let id = try f.completed()
        let redo = RedoRecapIntent(conversation: entity(id, "Deck call"), database: f.queue.database, registry: f.registry)

        let preview = await redo.validate()
        guard case .ready(_, _, let count) = preview else { return XCTFail("\(preview)") }
        XCTAssertEqual(count, 1)
        let queuedBefore = try f.queue.desired(id).count
        XCTAssertEqual(queuedBefore, 0, "checking before the confirmation queues nothing")

        let outcome = await redo.edit()
        XCTAssertEqual(outcome, .done(RedoRecapIntent.started("Deck call")))
        XCTAssertFalse(outcome.text.contains("undo that"))
        let running = try cards(f)
        XCTAssertEqual(running, ["redo_recap:running"])
        let queued = try f.queue.desired(id)
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.reason, "ask")

        // Ask keeps Redo out of "Undo that": the card's own Undo in Recap is the way back.
        let undo = await UndoLastChangeIntent(database: f.queue.database).edit()
        XCTAssertEqual(undo, .refused("Your last change, the recap redo, is still running or didn't finish. Open Recap to undo it."))
        let still = try cards(f)
        XCTAssertEqual(still, ["redo_recap:running"])
        let queuedAfter = try f.queue.desired(id).count
        XCTAssertEqual(queuedAfter, 1)
    }

    func testRedoRefusesWhenTheCostChangedSinceTheQuestion() async throws {
        let f = try Fixture()
        let id = try f.completed()
        let redo = RedoRecapIntent(conversation: entity(id, "Deck call"), database: f.queue.database, registry: f.registry)
        let heard = SiriConversationChange.Preview.ready(title: "Deck call", cost: "about $42.00", conversations: 1)
        let outcome = await redo.edit(confirmed: heard)
        XCTAssertEqual(outcome, .refused(RedoRecapIntent.costChanged))
        XCTAssertEqual(try cards(f), [])
        XCTAssertEqual(try f.queue.desired(id).count, 0)
        // The same estimate the owner heard goes through.
        let preview = await redo.validate()
        let done = await redo.edit(confirmed: preview)
        XCTAssertEqual(done, .done(RedoRecapIntent.started("Deck call")))
    }

    func testRedoRefusesWithoutCloudProcessingAndNeverTakesADay() async throws {
        let f = try Fixture()
        let id = try f.completed()
        var registry = f.registry
        registry.onDeviceOnly = { true }
        let local = await RedoRecapIntent(conversation: entity(id, "Deck call"), database: f.queue.database, registry: registry).validate()
        XCTAssertEqual(local, .refused("Redo needs cloud processing; On-device only is on."))

        let day = ConversationEntity(id: "day:2026-11-11", title: "Today", gist: "", day: "", place: "", people: [], startMs: 0, endMs: 0, subtitle: "")
        let wholeDay = await RedoRecapIntent(conversation: day, database: f.queue.database, registry: f.registry).edit()
        XCTAssertEqual(wholeDay, .refused("That conversation can't be redone from Siri."))
        let none = try cards(f)
        XCTAssertEqual(none, [])
    }
}

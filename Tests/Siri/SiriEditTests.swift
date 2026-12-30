import XCTest
import GRDB
@testable import Recap

/// Siri edits run Ask's own actions, so each one leaves an Ask card that "Undo that" (and Ask's Undo) reverses.
final class SiriEditTests: XCTestCase {
    private func fixture() throws -> (f: SearchFixture, conversation: ConversationEntity) {
        let f = try SearchFixture()
        try f.chunk("We talked about the deck", f.t(0))
        try f.drain()
        let id = try f.conversationIDs()[0]
        try f.summary(id, body: #"{"title":"Deck call","gist":"About the deck."}"#)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1),(3,'Dan',1)")
            try db.execute(sql: """
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,person_id,due_date,confidence,owner_state,dup_of)
                VALUES(1,'p-1',?,1,'promise','Send Dana the deck.','i_owe',2,'2026-11-12','high','none',NULL)
                """, arguments: [id])
        }
        let entity = ConversationEntity(id: String(id), title: "Deck call", gist: "About the deck.", day: "", place: "", people: [], startMs: 0, endMs: 0, subtitle: "")
        return (f, entity)
    }

    func testNoteIsAnAskCardAndUndoThatReversesIt() async throws {
        let (f, conversation) = try fixture()
        let nothing = await UndoLastChangeIntent(database: f.database).edit()
        XCTAssertEqual(nothing, .refused("Nothing recent to undo."))

        let outcome = await AddNoteIntent(conversation: conversation, text: "Call the vet Friday", database: f.database).edit()
        XCTAssertEqual(outcome, .done("Added your note to “Deck call”."))
        XCTAssertTrue(outcome.spoken.contains("undo that"))
        let notes = try await f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM item WHERE kind='fact' AND text='Call the vet Friday'") }
        XCTAssertEqual(notes, 1)
        let cards = try await f.database.queue.read { db in try String.fetchAll(db, sql: "SELECT kind||':'||state FROM ask_action") }
        XCTAssertEqual(cards, ["add_note:added"])

        let undone = await UndoLastChangeIntent(database: f.database).edit()
        XCTAssertEqual(undone, .done("Undid the note."))
        let after = try await f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM item WHERE kind='fact' AND text='Call the vet Friday'") }
        XCTAssertEqual(after, 0)
        let again = await UndoLastChangeIntent(database: f.database).edit()
        XCTAssertEqual(again, .refused("Your last change is already undone."))
    }

    func testUndoThatIgnoresChangesOlderThanFifteenMinutes() async throws {
        let (f, conversation) = try fixture()
        let added = await AddNoteIntent(conversation: conversation, text: "Old note", database: f.database).edit()
        XCTAssertTrue(added.isDone)
        try await f.database.queue.write { db in try db.execute(sql: "UPDATE ask_action SET applied_at=applied_at-1000000") }
        let late = await UndoLastChangeIntent(database: f.database).edit()
        XCTAssertEqual(late, .refused("Nothing recent to undo."))
        let kept = try await f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM item WHERE text='Old note'") }
        XCTAssertEqual(kept, 1)
    }

    func testDropFollowUpMarksItDroppedAndUndoRestoresIt() async throws {
        let (f, _) = try fixture()
        let followUp = FollowUpEntity(id: "p-1", words: "Send Dana the deck.", person: "Dana", day: "", saidDate: "2026-11-12")
        let outcome = await DropFollowUpIntent(followUp: followUp, database: f.database).edit()
        XCTAssertTrue(outcome.isDone)
        let dropped = try await f.database.queue.read { db in try String.fetchOne(db, sql: "SELECT owner_state FROM item WHERE uid='p-1'") }
        XCTAssertEqual(dropped, "dropped")

        let undone = await UndoLastChangeIntent(database: f.database).edit()
        XCTAssertEqual(undone, .done("Undid dropping that follow-up."))
        let restored = try await f.database.queue.read { db in try String.fetchOne(db, sql: "SELECT owner_state FROM item WHERE uid='p-1'") }
        XCTAssertEqual(restored, "none")
    }

    func testRenamePersonAndUndoThat() async throws {
        let (f, _) = try fixture()
        let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")
        let outcome = await RenamePersonIntent(person: dana, newName: "Danielle", database: f.database).edit()
        XCTAssertEqual(outcome, .done("Renamed Dana to Danielle."))
        let renamed = try await f.database.queue.read { db in try String.fetchOne(db, sql: "SELECT name FROM person WHERE id=2") }
        XCTAssertEqual(renamed, "Danielle")

        let undone = await UndoLastChangeIntent(database: f.database).edit()
        XCTAssertEqual(undone, .done("Undid the rename."))
        let back = try await f.database.queue.read { db in try String.fetchOne(db, sql: "SELECT name FROM person WHERE id=2") }
        XCTAssertEqual(back, "Dana")
    }

    func testMergeRefusesTheSamePersonBeforeAskingForConfirmation() async throws {
        let (f, _) = try fixture()
        let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")
        let refusal = await MergePeopleIntent(source: dana, target: dana, database: f.database).validate()
        XCTAssertEqual(refusal, .refused("Those are the same one, so nothing changed."))
        let dan = PersonEntity(id: "3", name: "Dan", lastMentioned: "")
        let fine = await MergePeopleIntent(source: dan, target: dana, database: f.database).validate()
        XCTAssertNil(fine)
        let cards = try await f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_action") }
        XCTAssertEqual(cards, 0)
    }

    func testMergingAPersonWithAPetIsRefusedInWordsBeforeAsking() async throws {
        let (f, _) = try fixture()
        try await f.database.queue.write { db in try db.execute(sql: "UPDATE person SET kind='pet' WHERE id=3") }
        let pet = PersonEntity(id: "3", name: "Dan", lastMentioned: "")
        let dana = PersonEntity(id: "2", name: "Dana", lastMentioned: "")
        let refusal = await MergePeopleIntent(source: pet, target: dana, database: f.database).validate()
        XCTAssertEqual(refusal, .refused("One is a pet and one is a person, so Recap can't merge them. Nothing changed."))
        let cards = try await f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_action") }
        XCTAssertEqual(cards, 0)
    }

    func testRefusedEditLeavesNoTappableCard() async throws {
        let (f, conversation) = try fixture()
        let blank = await AddNoteIntent(conversation: conversation, text: "   ", database: f.database).edit()
        XCTAssertEqual(blank, .refused("The note was empty, so nothing changed."))
        let gone = FollowUpEntity(id: "missing", words: "Nothing", person: "", day: "", saidDate: "")
        let outcome = await DropFollowUpIntent(followUp: gone, database: f.database).edit()
        XCTAssertEqual(outcome, .refused("The follow-up no longer exists on this iPhone."))
        let proposed = try await f.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_action WHERE state='proposed'") }
        XCTAssertEqual(proposed, 0)
    }

    /// Ask proposes a card before the owner confirms it, so "Undo that" follows when each card was
    /// applied: an older card confirmed after a newer one is the last change, even when it was
    /// proposed more than 15 minutes ago.
    func testUndoThatReversesTheCardAppliedLastNotTheOneProposedLast() throws {
        let (f, _) = try fixture()
        let asks = AskStore(database: f.database)
        let registry = AskRecapActions(database: f.database)
        func card(_ question: String, _ arguments: [String: String]) throws -> String {
            let begun = try f.database.queue.write { db in
                try asks.beginExchange(db, threadID: nil, question: question, scope: .everything, scopeLabel: "", engine: "device")
            }
            return try registry.propose(.renamePerson, arguments: arguments, exchangeID: begun.exchangeID, exchangeUID: begun.exchangeUID)
        }
        let older = try card("Rename Dana to Mara", ["person_id": "2", "name": "Mara"])
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE ask_exchange SET asked_at=asked_at-1000000 WHERE id=(SELECT exchange_id FROM ask_action WHERE uid=?)", arguments: [older])
        }
        let newer = try card("Rename Dan to Theo", ["person_id": "3", "name": "Theo"])
        try registry.apply(uid: newer)
        // Both applies can land in the same millisecond here, which ties `applied_at` (a person can't confirm two
        // cards that fast). Move the first apply 5 ms back so "applied last" is unambiguous.
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE ask_action SET applied_at=applied_at-5 WHERE uid=?", arguments: [newer])
        }
        try registry.apply(uid: older)
        let applied = try f.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT uid||':'||state||':'||(applied_at IS NOT NULL) FROM ask_action ORDER BY rowid")
        }
        XCTAssertEqual(applied, [older + ":added:1", newer + ":added:1"])

        XCTAssertEqual(SiriEdit(database: f.database).undoNewest(), .done("Undid the rename."))
        let names = try f.database.queue.read { db in try String.fetchAll(db, sql: "SELECT name FROM person WHERE id IN (2,3) ORDER BY id") }
        XCTAssertEqual(names, ["Dana", "Theo"])
        let states = try f.database.queue.read { db in try String.fetchAll(db, sql: "SELECT state FROM ask_action ORDER BY rowid") }
        XCTAssertEqual(states, ["undone", "added"])
    }
}

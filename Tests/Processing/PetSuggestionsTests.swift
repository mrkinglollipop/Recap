import XCTest
import GRDB
@testable import Recap

/// PRF3: pets Recap keeps hearing about. A name needs two shown conversations, never matches someone already in People,
/// goes with its conversation's words, and Add makes a pet and reads those conversations again; Not a Pet holds, with Undo.
final class PetSuggestionsTests: XCTestCase {
    private struct World {
        let database: RecapDatabase
        let people: PeopleTopicsStore
        let profiles: ProfileStore
        let one: Int64, two: Int64
    }

    private func world() throws -> World {
        let database = try RecapDatabase(path: ":memory:")
        let (one, two) = try database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1000000,1060000,'2026-11-16','closed')")
            let one = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(9000000,9060000,'2026-11-17','closed')")
            return (one, db.lastInsertedRowID)
        }
        return World(database: database, people: PeopleTopicsStore(database: database, now: { 5_000 }),
                     profiles: ProfileStore(database: database, now: { 5_000 }), one: one, two: two)
    }

    private func record(_ w: World, _ conversation: Int64, _ mentions: [(String, String)]) throws {
        try w.database.queue.write { db in
            try PetSuggestions.record(db, conversationID: conversation, mentions: mentions.map { .init(name: $0.0, species: $0.1) })
        }
    }

    private func suggestions(_ w: World) throws -> [PetSuggestions.Suggestion] {
        try w.database.queue.read { try PetSuggestions.suggestions($0) }
    }

    func testANameHeardInTwoConversationsIsSuggestedWithItsSpecies() throws {
        let w = try world()
        try record(w, w.one, [("Pepper", ""), ("Juniper", "cat")])
        XCTAssertTrue(try suggestions(w).isEmpty, "one conversation is not enough")
        try record(w, w.two, [("pepper", "Dog")])
        let found = try suggestions(w)
        XCTAssertEqual(found.map(\.name), ["pepper"], "the newest conversation's spelling")
        XCTAssertEqual(found.first?.species, "dog")
        XCTAssertEqual(Set(found.first?.conversations ?? []), [w.one, w.two])
        XCTAssertEqual(found.first?.subtitle, "Dog · heard in 2 conversations")
    }

    func testSomeoneAlreadyInPeopleIsNeverSuggested() throws {
        let w = try world()
        try record(w, w.one, [("Grok", ""), ("Pepper", "")])
        try record(w, w.two, [("Grok", ""), ("Pepper", "")])
        try w.people.addPerson(name: "Grok")
        XCTAssertEqual(try suggestions(w).map(\.name), ["Pepper"])
    }

    /// Biscuit and Biscut are counted as one pet; a name on file under either spelling hides the suggestion.
    func testSpellingsOfOneNameCountTogetherAndANameOnFileHidesThem() throws {
        let w = try world()
        try record(w, w.one, [("Biscuit", "cat")])
        try record(w, w.two, [("Biscut", "")])
        let found = try suggestions(w)
        XCTAssertEqual(found.count, 1, "two spellings, one animal")
        XCTAssertEqual(Set(found.first?.conversations ?? []), [w.one, w.two])
        XCTAssertEqual(found.first?.species, "cat")
        XCTAssertTrue(PetSuggestions.sameName("Mickey", "Micky"))
        XCTAssertFalse(PetSuggestions.sameName("Max", "Mia"), "short names are not guessed at")
        try w.people.addPerson(name: "Biscut")
        XCTAssertTrue(try suggestions(w).isEmpty)
    }

    func testAForgottenOrHiddenConversationTakesItsMentions() throws {
        let w = try world()
        try record(w, w.one, [("Pepper", "dog")])
        try record(w, w.two, [("Pepper", "dog")])
        try w.database.queue.write { db in try PetSuggestions.forget(db, conversationID: w.two) }
        XCTAssertTrue(try suggestions(w).isEmpty)
        try record(w, w.two, [("Pepper", "dog")])
        try w.database.queue.write { db in try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [w.two]) }
        XCTAssertTrue(try suggestions(w).isEmpty, "a hidden conversation does not count")
    }

    func testAddMakesAPetWithItsSpeciesAndQueuesItsConversationsAgain() throws {
        let w = try world()
        try record(w, w.one, [("Pepper", "dog")])
        try record(w, w.two, [("Pepper", "dog")])
        try w.database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            for id in [w.one, w.two] {
                try db.execute(sql: "INSERT INTO profile_learning_job(conversation_id,transcript_rev,state,created_at,updated_at) VALUES(?,0,'done',1,1)",
                               arguments: [id])
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"T\",\"gist\":\"G\"}',0,1)",
                               arguments: [String(id)])
            }
        }
        let suggestion = try XCTUnwrap(try suggestions(w).first)
        let added = try w.database.queue.write { db in try PetSuggestions.add(db, suggestion, people: w.people, profiles: w.profiles, now: 7_000) }
        let id = try XCTUnwrap(added)
        let kind = try w.database.queue.read { try String.fetchOne($0, sql: "SELECT kind FROM person WHERE id=?", arguments: [id]) }
        XCTAssertEqual(kind, "pet")
        XCTAssertEqual(try w.profiles.facts(person: id).map(\.displayValue), ["Dog"])
        let states = try w.database.queue.read { try String.fetchAll($0, sql: "SELECT state FROM profile_learning_job ORDER BY conversation_id") }
        XCTAssertEqual(states, ["queued", "queued"], "the conversations that named it are read again")
        let rereads = try w.database.queue.read { try Int64.fetchAll($0, sql: "SELECT reread FROM profile_learning_job ORDER BY conversation_id") }
        XCTAssertEqual(rereads, [1, 1], "read again without forgetting what they taught until the new reply is in")
        let linked = try w.database.queue.read { try Int64.fetchAll($0, sql: "SELECT conversation_id FROM conversation_person WHERE person_id=? ORDER BY 1", arguments: [id]) }
        XCTAssertEqual(linked, [w.one, w.two], "the pet's page lists the conversations that named it")

        XCTAssertTrue(try suggestions(w).isEmpty, "a pet with that name exists now")

        // Undo: the pet goes and the re-reads not sent yet are called off.
        try w.people.deletePeople(ids: [id])
        try w.database.queue.write { db in try PetSuggestions.cancelRereads(db, conversations: suggestion.conversations) }
        let after = try w.database.queue.read { try Row.fetchAll($0, sql: "SELECT state,reread FROM profile_learning_job ORDER BY conversation_id") }
        XCTAssertEqual(after.map { $0["state"] as String }, ["done", "done"])
        XCTAssertEqual(after.map { $0["reread"] as Int64 }, [0, 0])

        // Two pets from the same talks: undoing one leaves the other's re-read.
        try record(w, w.one, [("Pepper", "dog"), ("Biscuit", "cat")])
        try record(w, w.two, [("Pepper", "dog"), ("Biscuit", "cat")])
        let both = try suggestions(w)
        let pepper = try XCTUnwrap(both.first { $0.name == "Pepper" }), biscuit = try XCTUnwrap(both.first { $0.name == "Biscuit" })
        let first = try XCTUnwrap(try w.database.queue.write { db in try PetSuggestions.add(db, pepper, people: w.people, profiles: w.profiles, now: 8_000) })
        _ = try w.database.queue.write { db in try PetSuggestions.add(db, biscuit, people: w.people, profiles: w.profiles, now: 8_000) }
        try w.people.deletePeople(ids: [first])
        try w.database.queue.write { db in try PetSuggestions.cancelRereads(db, conversations: pepper.conversations) }
        let kept = try w.database.queue.read { try Int64.fetchAll($0, sql: "SELECT reread FROM profile_learning_job ORDER BY conversation_id") }
        XCTAssertEqual(kept, [1, 1], "Biscuit still needs those conversations read")
    }

    /// A row left on screen after the owner added that name as a person never turns the person into a pet.
    func testAddNeverTurnsAnExistingPersonIntoAPet() throws {
        let w = try world()
        try record(w, w.one, [("Pepper", "dog")])
        try record(w, w.two, [("Pepper", "dog")])
        let suggestion = try XCTUnwrap(try suggestions(w).first)
        let person = try w.people.addPerson(name: "Pepper")
        let added = try w.database.queue.write { db in try PetSuggestions.add(db, suggestion, people: w.people, profiles: w.profiles, now: 7_000) }
        XCTAssertNil(added)
        let kind = try w.database.queue.read { try String.fetchOne($0, sql: "SELECT kind FROM person WHERE id=?", arguments: [person]) }
        XCTAssertNotEqual(kind, "pet")
    }

    func testNotAPetHoldsUntilUndone() throws {
        let w = try world()
        try record(w, w.one, [("Pepper", "")])
        try record(w, w.two, [("Pepper", "")])
        let key = try XCTUnwrap(try suggestions(w).first?.key)
        try w.database.queue.write { db in try PetSuggestions.dismiss(db, key: key, now: 7_000) }
        XCTAssertTrue(try suggestions(w).isEmpty)
        try w.database.queue.write { db in try PetSuggestions.undoDismiss(db, key: key) }
        XCTAssertEqual(try suggestions(w).map(\.name), ["Pepper"])
    }
}

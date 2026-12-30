import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 3: Ask reads a profile and corrects it through update_person's profile operations, applied at once
/// with an exact Undo, without a new tool.
final class AskProfileActionsTests: XCTestCase {
    private struct World {
        let f: AskRecapActionsTests.Fixture
        let profiles: ProfileStore
        let biscuit: Int64
        let dan: Int64
        let food: Int64
        init() throws {
            f = try .init()
            let people = PeopleTopicsStore(database: f.queue.database)
            biscuit = try people.addPerson(name: "Biscuit")
            dan = try people.addPerson(name: "Dan")
            profiles = ProfileStore(database: f.queue.database)
            try profiles.setKind(person: biscuit, .pet)
            food = try XCTUnwrap(profiles.addOwnerFact(person: biscuit, field: "Food", value: "Salmon kibble").factID)
        }
        func values(_ person: Int64) throws -> [String] { try profiles.facts(person: person).map(\.displayValue).sorted() }
        func run(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
            var state = AskTools.State()
            let tools = AskTools(database: f.queue.database, asks: AskStore(database: f.queue.database), recapActions: f.registry)
            let output = try tools.run(call: .init(callID: "test", name: name, arguments: AskTools.json(args)), exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)
            return try AskToolFixture.object(Data(output.utf8))
        }
    }

    func testReadPersonListsDetailsWithTheirIDs() throws {
        let w = try World()
        let read = try w.run("read", ["what": "person", "id": String(w.biscuit), "page": "", "parts": [String]()])
        let profile = try XCTUnwrap(read["profile"] as? [[String: Any]])
        XCTAssertEqual(profile.count, 1)
        XCTAssertEqual((profile[0]["fact_id"] as? NSNumber)?.int64Value, w.food)
        XCTAssertEqual(profile[0]["field"] as? String, "food")
        XCTAssertEqual(profile[0]["author"] as? String, "owner")
    }

    func testRemoveAppliesAtOnceAndUndoRestoresIt() throws {
        let w = try World()
        let card = try w.f.action(.editPerson, ["person_id": String(w.biscuit), "field": "remove_detail", "value": "{\"fact_id\":\"\(w.food)\"}"])
        XCTAssertEqual(card.state, "added")
        XCTAssertEqual(try w.values(w.biscuit), [])
        // A new registry has no in-memory state: the receipt must survive reload.
        try AskRecapActions(database: w.f.queue.database).undo(uid: card.uid)
        XCTAssertEqual(try w.values(w.biscuit), ["Salmon kibble"])
        XCTAssertEqual(try w.f.saved(card).state, "undone")
    }

    func testMoveGoesToTheNamedPersonAndUndoBringsItBack() throws {
        let w = try World()
        let card = try w.f.action(.editPerson, ["person_id": String(w.biscuit), "field": "move_detail",
                                                "value": "{\"fact_id\":\"\(w.food)\",\"to_person_id\":\"\(w.dan)\"}"])
        XCTAssertEqual(try w.values(w.biscuit), [])
        XCTAssertEqual(try w.values(w.dan), ["Salmon kibble"])
        try w.f.registry.undo(uid: card.uid)
        XCTAssertEqual(try w.values(w.biscuit), ["Salmon kibble"])
        XCTAssertEqual(try w.values(w.dan), [])
    }

    func testAnotherPersonsDetailIsRefusedAndNothingChanges() throws {
        let w = try World()
        let result = try w.run("update_person", ["person_id": String(w.dan), "field": "remove_detail", "value": "{\"fact_id\":\"\(w.food)\"}"])
        XCTAssertNotNil(result["error"], "\(result)")
        XCTAssertEqual(try w.values(w.biscuit), ["Salmon kibble"])
        XCTAssertEqual(try w.f.queue.count("SELECT count(*) FROM ask_action WHERE kind='update_person'"), 0)
    }
}

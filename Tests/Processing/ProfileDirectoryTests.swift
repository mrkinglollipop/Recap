import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 3: what the People list and the speaker pickers read once pets exist.
final class ProfileDirectoryTests: XCTestCase {
    func testPeopleRowsCarryKindAndTheRelationshipDetail() throws {
        let database = try RecapDatabase(path: ":memory:")
        let people = PeopleTopicsStore(database: database), profiles = ProfileStore(database: database)
        let petra = try people.addPerson(name: "Petra"), biscuit = try people.addPerson(name: "Biscuit")
        try profiles.setKind(person: biscuit, .pet)
        try profiles.addOwnerFact(person: petra, field: "Relationship", value: "Cousin")
        try profiles.addOwnerFact(person: petra, field: "Tea", value: "Jasmine")

        let rows = try people.people()
        let her = try XCTUnwrap(rows.first { $0.id == petra }), dog = try XCTUnwrap(rows.first { $0.id == biscuit })
        XCTAssertEqual(her.kind, .person)
        XCTAssertEqual(her.relationship, "Cousin")
        XCTAssertTrue(dog.isPet)
        XCTAssertNil(dog.relationship)
    }

    func testSpeakerPickersNeverListAPet() throws {
        let database = try RecapDatabase(path: ":memory:")
        let people = PeopleTopicsStore(database: database), profiles = ProfileStore(database: database)
        let dan = try people.addPerson(name: "Dan"), biscuit = try people.addPerson(name: "Biscuit")
        try profiles.setKind(person: biscuit, .pet)

        let choices = try SpeakerStore(database: database).people().map(\.id)
        XCTAssertTrue(choices.contains(dan))
        XCTAssertFalse(choices.contains(biscuit))

        let receipt = try profiles.setKind(person: biscuit, .person)
        XCTAssertTrue(try SpeakerStore(database: database).people().map(\.id).contains(biscuit))
        try profiles.undo(receipt)
        XCTAssertFalse(try SpeakerStore(database: database).people().map(\.id).contains(biscuit))
    }
}

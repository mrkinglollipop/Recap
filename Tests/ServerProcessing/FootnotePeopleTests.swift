import XCTest
import GRDB
@testable import Recap

/// Footnote voices on the phone: a voice named in Footnote becomes a person in People, and the phone's links (not the
/// server's guess) say whose it is, through delete, merge and their Undo.
final class FootnotePeopleTests: XCTestCase {
    private var database: RecapDatabase!
    private var server: FakeProcessingServer!
    private var defaults: UserDefaults!
    private var now: Int64 = 9_000_000_000_000

    override func setUpWithError() throws {
        database = try RecapDatabase(path: ":memory:")
        server = FakeProcessingServer()
        defaults = UserDefaults(suiteName: "FootnotePeopleTests." + UUID().uuidString)
        try database.queue.write { db in
            // The schema already holds the owner's own person (id 1, "Me"); the fixture names them Marcus.
            try db.execute(sql: "UPDATE person SET name='Marcus',owner_named=1 WHERE id=1 AND is_self=1")
            XCTAssertEqual(db.changesCount, 1, "the owner's own person is id 1")
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(14,'Ivy',1)")
        }
    }

    private var people: PeopleTopicsStore { PeopleTopicsStore(database: database, now: { 9_000_000_000_000 }) }
    @discardableResult private func pass(force: Bool = true) async throws -> [FootnotePeople.Added] {
        try await FootnotePeople.pass(database: database, api: server, defaults: defaults, account: "a1", now: now, force: force)
    }
    /// Voice id to person id, as the phone holds them.
    private func links() throws -> [String: String] { try database.queue.read { try FootnotePeople.links($0).mapValues(\.person) } }
    /// The link sets the server was sent, voice id to person id.
    private var sets: [[String: String]] { server.footnoteSets.map { $0.mapValues(\.person) } }
    private func id(_ name: String) throws -> Int64? {
        try database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE name=?", arguments: [name]) }
    }
    private func offer(_ voice: String, _ name: String, person: String? = nil, linked: Bool = false) {
        server.footnoteOffered.append(.init(voiceId: voice, name: name, personKey: person, linked: linked))
    }

    func testANewNameBecomesAPersonInPeopleAndTheLinkGoesBack() async throws {
        offer("fv_1", "  Sam  ")
        let added = try await pass()
        let sam = try XCTUnwrap(try id("Sam"))
        XCTAssertEqual(added, [.init(personID: sam, name: "Sam")])
        XCTAssertEqual(try links(), ["fv_1": String(sam)])
        XCTAssertEqual(server.footnoteSets, [["fv_1": .init(person: String(sam), name: "Sam")]])
        XCTAssertEqual(server.footnoteDrops, [[]])
        let row = try XCTUnwrap(try people.people().first { $0.id == sam })
        XCTAssertTrue(row.footnote)
        XCTAssertEqual(PeopleView.subtitle(row), "Named in Footnote")
        XCTAssertEqual(FootnotePeople.toastText(added), "Sam added from Footnote")
        let again = try await pass()
        XCTAssertEqual(again, [], "taken once")
        XCTAssertEqual(server.footnoteSets.count, 1, "an unchanged set is not sent again")
    }

    func testSomeoneRecapHasIsLinkedWithoutANewPerson() async throws {
        try await database.queue.write { try $0.execute(sql: "UPDATE person SET owner_named=0 WHERE id=14") }
        offer("fv_1", "Ivy", person: "14")
        offer("fv_2", "ivy")
        let added = try await pass()
        XCTAssertEqual(added, [])
        XCTAssertEqual(try links(), ["fv_1": "14", "fv_2": "14"])
        XCTAssertEqual(PeopleView.subtitle(try XCTUnwrap(try people.people().first { $0.id == 14 })), "Named in Footnote")
        let kept = try await database.queue.read { try Bool.fetchOne($0, sql: "SELECT owner_named FROM person WHERE id=14") }
        XCTAssertEqual(kept, true, "the owner named this voice: the person is not swept with a conversation")
    }

    func testAReusedPersonIdIsNeverTrusted() async throws {
        offer("fv_1", "Sam", person: "14")  // 14 is Ivy now: Footnote's pick was someone deleted since
        let added = try await pass()
        XCTAssertEqual(added.map(\.name), ["Sam"])
        XCTAssertNotEqual(try links()["fv_1"], "14")
    }

    func testAPetsNameIsNeverGivenAVoice() async throws {
        try await database.queue.write { try $0.execute(sql: "INSERT INTO person(id,name,owner_named,kind) VALUES(20,'Max',1,'pet')") }
        offer("fv_1", "Max")
        let added = try await pass()
        XCTAssertEqual(added, [])
        XCTAssertEqual(try links(), [:])
        XCTAssertEqual(server.footnoteSets, [], "an account with no links sends nothing")
    }

    func testDeleteLetsTheVoiceGoAndUndoBringsItBack() async throws {
        offer("fv_1", "Sam")
        try await pass()
        let sam = try XCTUnwrap(try id("Sam"))
        let undo = try people.deletePeople(ids: [sam])
        XCTAssertEqual(try links(), [:])
        try await pass(force: false)
        XCTAssertEqual(sets.last, [:], "a changed set goes at once, inside the 10 minutes")
        XCTAssertEqual(server.footnoteDrops.last, ["fv_1"], "let go by name, never by leaving it out")
        try people.undo(undo)
        XCTAssertEqual(try links(), ["fv_1": String(sam)])
        try await pass(force: false)
        XCTAssertEqual(sets.last, ["fv_1": String(sam)])
    }

    func testMergeMovesTheVoiceAndUndoMovesItBack() async throws {
        offer("fv_1", "Sam")
        try await pass()
        let sam = try XCTUnwrap(try id("Sam"))
        let undo = try people.mergePeople(keep: 14, remove: sam)
        XCTAssertEqual(try links(), ["fv_1": "14"])
        try await pass(force: false)
        XCTAssertEqual(server.footnoteSets.last, ["fv_1": FootnotePeople.Link(person: "14", name: "Ivy")], "the name goes with the link")
        try people.undo(undo)
        XCTAssertEqual(try links(), ["fv_1": String(sam)])
    }

    func testAVoiceTheServerNoLongerHasIsLetGo() async throws {
        offer("fv_1", "Sam")
        server.footnoteUnknown = ["fv_1"]
        try await pass()
        XCTAssertEqual(try links(), [:])
        XCTAssertNotNil(try id("Sam"), "the person stays; only the link goes")
    }

    func testAPassWaitsTenMinutesUnlessALinkChanged() async throws {
        try await pass(force: false)
        try await pass(force: false)
        XCTAssertEqual(server.footnoteGets, 1)
        now += FootnotePeople.passEvery
        try await pass(force: false)
        XCTAssertEqual(server.footnoteGets, 2)
    }

    func testARestoredOrNewDatabaseLetsNothingGoAndTakesBackWhatItLost() async throws {
        offer("fv_1", "Sam")
        try await pass()
        let sam = try XCTUnwrap(try id("Sam"))
        // Restored from a snapshot taken before Sam: no link, no person.
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM footnote_link")
            try db.execute(sql: "DELETE FROM person WHERE id=?", arguments: [sam])
        }
        FootnotePeople.forget(defaults: defaults, account: "a1")
        server.footnoteOffered = [.init(voiceId: "fv_1", name: "Sam", personKey: String(sam), linked: true)]
        let added = try await pass(force: false)
        XCTAssertEqual(server.footnoteDrops.last, [], "a restore never lets a voice go")
        XCTAssertEqual(added.map(\.name), ["Sam"], "the voice the server still holds comes back")
        XCTAssertEqual(try links().keys.sorted(), ["fv_1"])
    }

    func testAnotherLibraryOnThisIPhoneLetsNothingGo() async throws {
        offer("fv_1", "Sam")
        try await pass()
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM footnote_link")
            try db.execute(sql: "INSERT OR REPLACE INTO server_library(id,library_id) VALUES(1,'another-library')")
        }
        server.footnoteOffered = []
        try await pass(force: false)
        XCTAssertTrue(server.footnoteDrops.allSatisfy(\.isEmpty), "sent from another database: nothing to let go")
    }

    func testFootnoteNamingAVoiceAgainIsAnsweredWithThisIPhonesPerson() async throws {
        offer("fv_1", "Sam")
        try await pass()
        let sam = try XCTUnwrap(try id("Sam"))
        server.footnoteOffered = [.init(voiceId: "fv_1", name: "Ivy", personKey: "14", linked: false)]
        try await pass()
        XCTAssertEqual(try links(), ["fv_1": String(sam)], "this iPhone's person wins")
        XCTAssertEqual(server.footnoteSets.count, 2, "said again, so the server holds it as this iPhone does")
        server.footnoteOffered = [.init(voiceId: "fv_1", name: "Sam", personKey: String(sam), linked: true)]
        try await pass()
        XCTAssertEqual(server.footnoteSets.count, 2, "held the same way: nothing to say")
    }

    func testARenameIsSentAndMarkingAPetLetsTheVoiceGo() async throws {
        offer("fv_1", "Sam")
        try await pass()
        let sam = try XCTUnwrap(try id("Sam"))
        try await database.queue.write { try $0.execute(sql: "UPDATE person SET name='Samuel' WHERE id=?", arguments: [sam]) }
        try await pass(force: false)
        XCTAssertEqual(server.footnoteSets.last?["fv_1"]?.name, "Samuel")
        let receipt = try ProfileStore(database: database).setKind(person: sam, .pet)
        XCTAssertEqual(try links(), [:], "a pet keeps no voice")
        try await pass(force: false)
        XCTAssertEqual(server.footnoteDrops.last, ["fv_1"])
        try ProfileStore(database: database).undo(receipt)
        XCTAssertEqual(try links(), ["fv_1": String(sam)], "Undo brings the voice back")
    }
}

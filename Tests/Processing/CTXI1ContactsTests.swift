import XCTest
import GRDB
@testable import Recap

/// CTXI1: contact matching, the person link and what reaches the PEOPLE line.
final class CTXI1ContactsTests: XCTestCase {
    private let start: Int64 = 1_794_405_720_000

    private let danSmith = ContactCard(id: "c-dan-smith", givenName: "Dan", familyName: "Smith", nickname: "",
                                       emails: ["Dan@Example.com"], phones: ["+1 (555) 123-4567"])
    private let danJones = ContactCard(id: "c-dan-jones", givenName: "Dan", familyName: "Jones", nickname: "",
                                       phones: ["555 987 6543"])
    private let elena = ContactCard(id: "c-elena", givenName: "Elena", familyName: "Brooks", nickname: "Lena")
    private let jose = ContactCard(id: "c-jose", givenName: "José", familyName: "Ortíz", nickname: "")
    private let owner = ContactCard(id: "c-owner", givenName: "Alex", familyName: "Brooks", nickname: "")

    func testUniqueNameLinksAndAmbiguousNameNeverDoes() {
        let index = ContactMatcher.Index([danSmith, danJones, elena, jose])
        XCTAssertEqual(index.match(names: ["Elena"])?.id, "c-elena")
        XCTAssertEqual(index.match(names: ["  jose ortiz "])?.id, "c-jose", "case, accents and spaces don't matter")
        XCTAssertNil(index.match(names: ["Dan"]), "two contacts called Dan: no automatic link")
        XCTAssertEqual(index.match(names: ["Dan Smith"])?.id, "c-dan-smith", "a full name picks one of them")
        XCTAssertEqual(index.match(names: ["Dan", "Dan Smith"])?.id, "c-dan-smith", "a matching full name outranks the single name")
        XCTAssertNil(index.match(names: ["Priya"]))
    }

    func testNicknameMatches() {
        let index = ContactMatcher.Index([danSmith, elena])
        XCTAssertEqual(index.match(names: ["Lena"])?.id, "c-elena")
        XCTAssertEqual(index.match(names: ["Lena Brooks"])?.id, "c-elena")
    }

    func testOwnerLinkAndOwnerUnlinkAlwaysStand() {
        let owned = ContactLink(contactID: "c-dan-jones", linkedBy: .owner)
        XCTAssertNil(ContactMatcher.autoLink(current: owned, match: "c-dan-smith"), "an owner link wins")
        let unlinked = ContactLink(contactID: nil, linkedBy: .owner)
        XCTAssertNil(ContactMatcher.autoLink(current: unlinked, match: "c-dan-smith"), "an owner unlink is remembered")
        XCTAssertEqual(ContactMatcher.autoLink(current: .unlinked, match: "c-elena"), ContactLink(contactID: "c-elena", linkedBy: .auto))
        XCTAssertNil(ContactMatcher.autoLink(current: ContactLink(contactID: "c-elena", linkedBy: .auto), match: "c-elena"))
        XCTAssertEqual(ContactMatcher.autoLink(current: ContactLink(contactID: "c-elena", linkedBy: .auto), match: nil), ContactLink.unlinked,
                       "an automatic link that no longer matches one contact goes")
    }

    func testMigrationAddsNullableLinkColumns() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            let columns = try db.columns(in: "person").map(\.name)
            XCTAssertTrue(columns.contains("contact_id"))
            XCTAssertTrue(columns.contains("contact_linked_by"))
            // A new database already holds the owner as person 1 ("Me"); the fixture people start at 11.
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(11,'Dan')")
            XCTAssertEqual(try PersonContactLinks.link(db, person: 11), ContactLink.unlinked)
            XCTAssertThrowsError(try db.execute(sql: "UPDATE person SET contact_linked_by='claude' WHERE id=11"))
        }
    }

    func testAutomaticPassRespectsOwnerChoicesAndAmbiguity() throws {
        let database = try RecapDatabase(path: ":memory:")
        let index = ContactMatcher.Index([danSmith, danJones, elena, jose])
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO person(id,name) VALUES(11,'Dan'),(12,'Elena');
                INSERT INTO person(id,name,aliases) VALUES(13,'Joe','["José Ortiz"]');
                INSERT INTO person(id,name) VALUES(14,'Lena'),(15,'Dan Smith')
                """)
            try PersonContactLinks.setOwnerLink(db, person: 14, contactID: nil)
            try PersonContactLinks.setOwnerLink(db, person: 15, contactID: "c-dan-jones")
            XCTAssertEqual(try PersonContactLinks.autoLink(db, index: index), 2)
            XCTAssertEqual(try PersonContactLinks.link(db, person: 11), ContactLink.unlinked, "ambiguous Dan stays unlinked")
            XCTAssertEqual(try PersonContactLinks.link(db, person: 12), ContactLink(contactID: "c-elena", linkedBy: .auto))
            XCTAssertEqual(try PersonContactLinks.link(db, person: 13), ContactLink(contactID: "c-jose", linkedBy: .auto), "aliases match too")
            XCTAssertEqual(try PersonContactLinks.link(db, person: 14), ContactLink(contactID: nil, linkedBy: .owner))
            XCTAssertEqual(try PersonContactLinks.link(db, person: 15), ContactLink(contactID: "c-dan-jones", linkedBy: .owner))
            XCTAssertEqual(try PersonContactLinks.link(db, person: 1), ContactLink.unlinked, "the owner's own row (\"Me\") links to nothing")
            XCTAssertEqual(try PersonContactLinks.autoLink(db, index: index), 0, "a second pass changes nothing")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT aliases FROM person WHERE id=12"), "[]", "a link never writes aliases")
        }
    }

    /// M2 (release review): the automatic pass after the next drain links a person the action changed. That is not
    /// an owner change, so Undo still works; an owner link made since still refuses it.
    func testAnAutomaticLinkAfterAPeopleActionKeepsItsUndo() throws {
        let database = try RecapDatabase(path: ":memory:")
        let people = PeopleTopicsStore(database: database)
        let index = ContactMatcher.Index([elena, jose])
        let elenaID = try people.addPerson(name: "Elena"), other = try people.addPerson(name: "Elena S")
        func rows() throws -> [Row] {
            try database.queue.read { try Row.fetchAll($0, sql: "SELECT id,name,aliases,owner_named FROM person ORDER BY id") }
        }
        let before = try rows()

        let merge = try people.mergePeople(keep: elenaID, remove: other)
        try database.queue.write { db in _ = try PersonContactLinks.autoLink(db, index: index) }
        let linked = try database.queue.read { try PersonContactLinks.link($0, person: elenaID) }
        XCTAssertEqual(linked, ContactLink(contactID: "c-elena", linkedBy: .auto))
        try people.undo(merge)
        XCTAssertEqual(try rows(), before, "Undo works after the automatic pass linked the merged person")

        let again = try people.mergePeople(keep: elenaID, remove: other)
        try database.queue.write { db in try PersonContactLinks.setOwnerLink(db, person: elenaID, contactID: "c-jose") }
        XCTAssertThrowsError(try people.undo(again), "an owner link since is a newer change")
    }

    func testPeopleStampSeesSameLengthRename() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { try $0.execute(sql: "INSERT INTO person(id,name) VALUES(11,'Dan')") }
        let before = try database.queue.read(ContactsSource.peopleStamp)
        try database.queue.write { try $0.execute(sql: "UPDATE person SET name='Sam' WHERE id=11") }
        let renamed = try database.queue.read(ContactsSource.peopleStamp)
        XCTAssertNotEqual(before, renamed)
        try database.queue.write { try $0.execute(sql: "UPDATE person SET contact_id='c-1',contact_linked_by='auto' WHERE id=11") }
        XCTAssertNotEqual(renamed, try database.queue.read(ContactsSource.peopleStamp))
    }

    func testRelationsComeFromTheOwnersCard() {
        let cards = ContactMatcher.applyRelations([ContactRelation(label: "Partner", name: "Elena"), ContactRelation(label: "brother", name: "Dan")],
                                                  ownerCardID: "c-owner", to: [owner, elena, danSmith, danJones])
        XCTAssertEqual(cards.first { $0.id == "c-elena" }?.relation, "Partner")
        XCTAssertNil(cards.first { $0.id == "c-dan-smith" }?.relation, "an ambiguous related name relates nobody")
        XCTAssertNil(cards.first { $0.id == "c-owner" }?.relation)
        XCTAssertEqual(ContactMatcher.relationText(" Partner [x]\n"), "partner x")
    }

    func testPeopleLineIsUnchangedWithoutContacts() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,aliases) VALUES(2,'Elena','[\"Lena\"]')")
            try PersonContactLinks.setOwnerLink(db, person: 2, contactID: "c-elena")
        }
        let people = [ExtractionPerson(id: 2, name: "Elena", aliases: ["Lena"], lastSeen: start)]
        let baseline = try input(people)
        // Contacts off (or not granted): the directory is empty and the people come back as they were.
        let off = try database.queue.read { try PersonContactLinks.decorate($0, people: people, directory: ContactDirectory()) }
        XCTAssertEqual(off, people)
        XCTAssertEqual(try input(off), baseline)
        XCTAssertTrue(baseline.contains("\nPEOPLE: p2 Elena (Lena)\n"))
        // On, but this person is not linked: still the same bytes.
        let unlinked = try database.queue.write { db -> [ExtractionPerson] in
            try PersonContactLinks.setOwnerLink(db, person: 2, contactID: nil)
            return try PersonContactLinks.decorate(db, people: people, directory: ContactDirectory(cards: [elena]))
        }
        XCTAssertEqual(try input(unlinked), baseline)
    }

    func testLinkedContactAddsNamesAndRelationToPeopleLineOnly() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,aliases) VALUES(2,'Elena','[\"lena\"]')")
            try PersonContactLinks.setOwnerLink(db, person: 2, contactID: "c-elena")
        }
        var card = elena
        card.relation = "Partner"
        let directory = ContactDirectory(cards: [card, danSmith])
        let people = [ExtractionPerson(id: 2, name: "Elena", aliases: ["lena"], lastSeen: start)]
        let decorated = try database.queue.read { try PersonContactLinks.decorate($0, people: people, directory: directory) }
        XCTAssertEqual(decorated.first?.contactAliases, ["Elena Brooks"], "Lena is already an alias (any case)")
        XCTAssertTrue(try input(decorated).contains("\nPEOPLE: p2 Elena (lena; Elena Brooks) [partner]\n"))
        let stored = try database.queue.read { try String.fetchOne($0, sql: "SELECT aliases FROM person WHERE id=2") }
        XCTAssertEqual(stored, "[\"lena\"]", "person.aliases is never written")
        // Unlinking undoes it completely.
        let after = try database.queue.write { db -> [ExtractionPerson] in
            try PersonContactLinks.setOwnerLink(db, person: 2, contactID: nil)
            return try PersonContactLinks.decorate(db, people: people, directory: directory)
        }
        XCTAssertEqual(after, people)
    }

    func testCalendarAddressResolvesOnlyToOneContact() throws {
        let directory = ContactDirectory(cards: [danSmith, danJones, ContactCard(id: "c-other", givenName: "Ann", familyName: "Lee", nickname: "", phones: ["555-987-6543"])])
        XCTAssertEqual(directory.name(forAttendee: URL(string: "mailto:dan@example.com")), "Dan Smith")
        XCTAssertEqual(directory.name(forAttendee: URL(string: "tel:+15551234567")), "Dan Smith")
        XCTAssertNil(directory.name(forAttendee: URL(string: "tel:5559876543")), "two contacts share this number")
        XCTAssertNil(directory.name(forAttendee: URL(string: "mailto:someone@example.com")))
        XCTAssertNil(ContactDirectory().name(forAttendee: URL(string: "mailto:dan@example.com")), "Contacts off resolves nothing")
    }

    private func input(_ people: [ExtractionPerson]) throws -> String {
        let context = ExtractionInputBuilder.Context(
            startTime: start, endTime: start + 60_000, timeZone: TimeZone(secondsFromGMT: 0)!, placeName: nil, previous: nil,
            people: people, threads: [], keep: [], dropped: [],
            lines: [.init(segmentID: 1, segmentUID: "segment-1", startTime: start + 1_000, endTime: start + 3_000, text: "Hi Lena.")])
        let parts = try ExtractionInputBuilder().build(context, identity: .init(target: "1", inputRevision: 1, provider: "xai", model: "grok-4.7", effort: "low"))
        return try XCTUnwrap(parts.first).input
    }
}

import Combine
import XCTest
import GRDB
@testable import Recap

@MainActor final class PersonContactLinkTests: XCTestCase {
    func testUnlinkReturnsWhileWriterIsHeldAndUpdatesAfterCommit() async throws {
        let database = try RecapDatabase(path: ":memory:")
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,contact_id,contact_linked_by) VALUES(2,'Fixture','fixture-card','owner')")
        }
        let contact = PersonContactLink(personID: 2, database: database, contacts: ContactsSource(preference: { false }))
        await contact.load()
        XCTAssertTrue(contact.linked)

        let locked = expectation(description: "writer held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        database.queue.asyncWrite({ _ in
            locked.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 3), .success, "Unlink blocked the main thread")
        }, completion: { _, _ in })
        await fulfillment(of: [locked], timeout: 5)

        let applied = expectation(description: "committed unlink published")
        let subscription = contact.$link.dropFirst().sink { link in
            if link == ContactLink(contactID: nil, linkedBy: .owner) { applied.fulfill() }
        }
        contact.unlink()
        XCTAssertTrue(contact.linked)
        release.signal()
        await fulfillment(of: [applied], timeout: 5)
        let stored = try await database.queue.read { try PersonContactLinks.link($0, person: 2) }
        XCTAssertEqual(stored, contact.link)
        withExtendedLifetime(subscription) {}
    }
    func testLastQuickChoiceWinsAndFailedSaveLeavesCommittedChoiceVisible() async throws {
        let database = try RecapDatabase(path: ":memory:")
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(2,'Fixture')")
        }
        let contact = PersonContactLink(personID: 2, database: database, contacts: ContactsSource(preference: { false }))
        let final = expectation(description: "last choice committed")
        let saved = contact.$link.dropFirst().sink { link in
            if link.contactID == "fixture-last" { final.fulfill() }
        }
        contact.save(contactID: "fixture-first", pickedName: "First")
        contact.unlink()
        contact.save(contactID: "fixture-last", pickedName: "Last")
        await fulfillment(of: [final], timeout: 5)
        let last = try await database.queue.read { try PersonContactLinks.link($0, person: 2) }
        XCTAssertEqual(last.contactID, "fixture-last")
        XCTAssertEqual(contact.name, "Last")

        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_contact_edit BEFORE UPDATE OF contact_id ON person BEGIN
                    SELECT RAISE(ABORT, 'fixture');
                END;
                """)
        }
        let failed = expectation(description: "failed edit reported")
        let errors = contact.$saveFailed.sink { if $0 { failed.fulfill() } }
        contact.unlink()
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(contact.link, last)
        XCTAssertEqual(contact.name, "Last")
        withExtendedLifetime((saved, errors)) {}
    }
}

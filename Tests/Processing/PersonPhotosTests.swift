import XCTest
import GRDB
@testable import Recap

/// PPH1: a person's or pet's photo: set, remove and their Undo, and how a photo follows merge, delete, backup and a
/// support export. Data safety only; nothing here pins sizes or pixels.
final class PersonPhotosTests: XCTestCase {
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4])
    private let other = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 9])

    private func world() throws -> (RecapDatabase, PeopleTopicsStore) {
        let database = try RecapDatabase(path: ":memory:")
        return (database, PeopleTopicsStore(database: database, now: { 5_000 }))
    }

    private func photos(_ database: RecapDatabase) throws -> [Int64: Data?] { try database.queue.read(PersonPhotos.all) }

    func testSetReplaceRemoveAndUndoPutBackExactlyWhatWasThere() throws {
        let (database, people) = try world()
        let dan = try people.addPerson(name: "Dan")
        let first = try database.queue.write { try PersonPhotos.set($0, person: dan, image: self.jpeg, at: 1) }
        XCTAssertNil(first.row)
        let second = try database.queue.write { try PersonPhotos.set($0, person: dan, image: self.other, at: 2) }
        XCTAssertEqual(try photos(database)[dan], .some(other))
        try database.queue.write { try PersonPhotos.restore($0, second) }
        XCTAssertEqual(try photos(database)[dan], .some(jpeg), "Undo of a change brings the earlier photo back")

        let removed = try database.queue.write { try PersonPhotos.remove($0, person: dan, at: 3) }
        XCTAssertNil(try photos(database)[dan], "a removed photo leaves no row")
        try database.queue.write { try PersonPhotos.restore($0, removed) }
        XCTAssertEqual(try photos(database)[dan], .some(jpeg))

        // Linked to a contact: Remove keeps the contact's picture off too, from the stored link alone.
        try database.queue.write { try $0.execute(sql: "UPDATE person SET contact_id='c-1' WHERE id=?", arguments: [dan]) }
        try database.queue.write { _ = try PersonPhotos.remove($0, person: dan, at: 4) }
        XCTAssertEqual(try photos(database)[dan], .some(nil), "a linked person's Remove keeps a row with no image")
        try database.queue.write { _ = try PersonPhotos.useContactPhoto($0, person: dan) }
        XCTAssertNil(try photos(database)[dan], "Use Contact Photo leaves no row, so the contact's picture shows")
        try database.queue.write { _ = try PersonPhotos.set($0, person: dan, image: self.jpeg, at: 5) }
        try database.queue.write { try PersonPhotos.restore($0, first) }
        XCTAssertNil(try photos(database)[dan], "Undo of the first photo leaves nothing")
    }

    func testRejectsEmptyOversizedAndUnknownPeopleAndChangesNothing() throws {
        let (database, people) = try world()
        let dan = try people.addPerson(name: "Dan")
        XCTAssertThrowsError(try database.queue.write { try PersonPhotos.set($0, person: dan, image: Data(), at: 1) })
        XCTAssertThrowsError(try database.queue.write {
            try PersonPhotos.set($0, person: dan, image: Data(repeating: 1, count: PersonPhotos.maxBytes + 1), at: 1)
        })
        XCTAssertThrowsError(try database.queue.write { try PersonPhotos.set($0, person: 9_999, image: self.jpeg, at: 1) })
        XCTAssertEqual(try photos(database), [:])
    }

    func testAPhotoKeepsAnUnnamedPersonAndSchedulesABackup() throws {
        let (database, _) = try world()
        let id = try database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Theo',0)")
            return db.lastInsertedRowID
        }
        let before = try database.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq")! }
        try database.queue.write { _ = try PersonPhotos.set($0, person: id, image: self.jpeg, at: 1) }
        try database.queue.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT owner_named FROM person WHERE id=?", arguments: [id]), true)
            XCTAssertGreaterThan(try Int64.fetchOne(db, sql: "SELECT value FROM change_seq")!, before)
        }
    }

    func testMergeKeepsTheKeptChoiceOrBringsTheOtherPhotoAndUndoSeparatesThem() throws {
        let (database, people) = try world()
        let dan = try people.addPerson(name: "Dan"), daniel = try people.addPerson(name: "Daniel")
        try database.queue.write { _ = try PersonPhotos.set($0, person: daniel, image: self.jpeg, at: 1) }
        let undo = try people.mergePeople(keep: dan, remove: daniel)
        XCTAssertEqual(try photos(database), [dan: .some(jpeg)], "the removed person's photo comes along; theirs cascades away")
        try people.undo(undo)
        XCTAssertEqual(try photos(database), [daniel: .some(jpeg)], "Undo puts the photo back on Daniel only")

        try database.queue.write { _ = try PersonPhotos.set($0, person: dan, image: self.other, at: 2) }
        _ = try people.mergePeople(keep: dan, remove: daniel)
        XCTAssertEqual(try photos(database), [dan: .some(other)], "the kept person's own photo wins")

        // A removed person's "contact picture off" is about their contact; it never hides the kept person's.
        let sam = try people.addPerson(name: "Sam"), samuel = try people.addPerson(name: "Samuel")
        try database.queue.write { db in
            try db.execute(sql: "UPDATE person SET contact_id='c-2' WHERE id=?", arguments: [samuel])
            _ = try PersonPhotos.remove(db, person: samuel, at: 3)
        }
        _ = try people.mergePeople(keep: sam, remove: samuel)
        XCTAssertNil(try photos(database)[sam])
    }

    func testDeletingAPersonTakesTheirPhotoAndUndoBringsItBack() throws {
        let (database, people) = try world()
        let dan = try people.addPerson(name: "Dan")
        try database.queue.write { _ = try PersonPhotos.set($0, person: dan, image: self.jpeg, at: 1) }
        let undo = try people.deletePeople(ids: [dan])
        XCTAssertEqual(try photos(database), [:])
        try people.undo(undo)
        XCTAssertEqual(try photos(database), [dan: .some(jpeg)])
    }

    func testBackupCopyKeepsPhotosAndSupportExportStripsThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pph1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let database = try RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path)
        let people = PeopleTopicsStore(database: database, now: { 5_000 })
        let dan = try people.addPerson(name: "Dan")
        try database.queue.write { _ = try PersonPhotos.set($0, person: dan, image: self.jpeg, at: 1) }

        let copy = root.appendingPathComponent("snapshot.sqlite")
        try database.backup(to: copy)
        let restored = try RecapDatabase(path: copy.path)
        XCTAssertEqual(try restored.queue.read(PersonPhotos.all), [dan: .some(jpeg)], "Restore brings the photo back")
        try restored.queue.close()

        let export = try SupportDataExport.create(database: database, temporaryDirectory: root)
        defer { export.remove() }
        let shared = try DatabaseQueue(path: export.url.path)
        defer { try? shared.close() }
        XCTAssertEqual(try shared.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM person_photo") }, 0)
    }
}

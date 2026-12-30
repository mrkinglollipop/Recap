import Foundation
import GRDB

/// PPH1: a photo the owner chooses for a person or a pet, shown in place of initials or a paw print
/// wherever their round face appears (Today's people bubbles, People, the person page).
///
/// One row per person (`person_photo`), cascading with the person. `image` is a small square JPEG the app made from
/// the owner's pick (`maxBytes` caps it, so a photo can never bloat the database or its backups). A row whose `image`
/// is NULL means the owner removed the contact's photo for this person: their linked contact's picture, which shows
/// by default while "Use my contacts" is on, stays off. Contact pictures are never copied here; the app reads them
/// from Contacts each time, so they follow the contact and vanish when Contacts is turned off.
///
/// Where photos go: the account snapshot is a copy of the whole database, so photos travel with the encrypted
/// backup and come back with Restore (the table has change_seq triggers, so a photo change schedules a snapshot).
/// They are never sent to the Recap server's mirror or the connector, and a support export strips them
/// (`VoicePrivacy.strip`).
enum PersonPhotos {
    static let tables: [String] = ["person_photo"]
    /// Far above what the app writes (a 300 px JPEG is about 25 KB), well below anything that could slow a snapshot.
    static let maxBytes = 256 * 1024

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE person_photo (
              person_id INTEGER PRIMARY KEY REFERENCES person(id) ON DELETE CASCADE,
              image BLOB CHECK(image IS NULL OR length(image) BETWEEN 1 AND \(maxBytes)),  -- NULL: contact photo turned off
              updated_at INTEGER NOT NULL);
            """)
        for table in tables {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }

    enum PhotoError: Error, Equatable { case notFound, tooLarge, empty }

    /// What a person's row held before a change, for Undo. `nil` row: there was none.
    struct Previous: Equatable {
        let personID: Int64
        let row: Saved?
        struct Saved: Equatable { let image: Data?; let updatedAt: Int64 }
    }

    /// Every row: the owner's photo, or nil where the contact photo is turned off.
    static func all(_ db: Database) throws -> [Int64: Data?] {
        var result: [Int64: Data?] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT person_id,image FROM person_photo") {
            result[row["person_id"]] = .some(row["image"] as Data?)
        }
        return result
    }

    /// Cheap check of whether anything changed since the last read: ids, times and whether each holds a photo.
    static func stamp(_ db: Database) throws -> String {
        try String.fetchOne(db, sql: """
            SELECT group_concat(person_id || ':' || updated_at || ':' || (image IS NULL), ',')
            FROM (SELECT person_id,updated_at,image FROM person_photo ORDER BY person_id)
            """) ?? ""
    }

    /// The owner's photo for a person or pet. Choosing one is owner input, so the person is kept like a named one.
    @discardableResult static func set(_ db: Database, person: Int64, image: Data, at stamp: Int64) throws -> Previous {
        guard !image.isEmpty else { throw PhotoError.empty }
        guard image.count <= maxBytes else { throw PhotoError.tooLarge }
        let previous = try read(db, person: person)
        try db.execute(sql: """
            INSERT INTO person_photo(person_id,image,updated_at) VALUES(?,?,?)
            ON CONFLICT(person_id) DO UPDATE SET image=excluded.image,updated_at=excluded.updated_at
            """, arguments: [person, image, stamp])
        try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=? AND owner_named=0", arguments: [person])
        return previous
    }

    /// Remove Photo: the face goes back to initials. For a person linked to a contact, a NULL row keeps the contact's
    /// picture off too (decided from the stored link, never from whether its picture has loaded yet).
    @discardableResult static func remove(_ db: Database, person: Int64, at stamp: Int64) throws -> Previous {
        let previous = try read(db, person: person)
        let linked = try Bool.fetchOne(db, sql: "SELECT contact_id IS NOT NULL FROM person WHERE id=?", arguments: [person]) ?? false
        if linked {
            try db.execute(sql: """
                INSERT INTO person_photo(person_id,image,updated_at) VALUES(?,NULL,?)
                ON CONFLICT(person_id) DO UPDATE SET image=NULL,updated_at=excluded.updated_at
                """, arguments: [person, stamp])
        } else {
            try db.execute(sql: "DELETE FROM person_photo WHERE person_id=?", arguments: [person])
        }
        return previous
    }

    /// Use Contact Photo: the owner's own choice goes, so the linked contact's picture shows.
    @discardableResult static func useContactPhoto(_ db: Database, person: Int64) throws -> Previous {
        let previous = try read(db, person: person)
        try db.execute(sql: "DELETE FROM person_photo WHERE person_id=?", arguments: [person])
        return previous
    }

    /// Undo: the row as it was. A person deleted since has nothing to restore.
    static func restore(_ db: Database, _ previous: Previous) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [previous.personID]) == true else {
            throw PhotoError.notFound
        }
        if let row = previous.row {
            try db.execute(sql: """
                INSERT INTO person_photo(person_id,image,updated_at) VALUES(?,?,?)
                ON CONFLICT(person_id) DO UPDATE SET image=excluded.image,updated_at=excluded.updated_at
                """, arguments: [previous.personID, row.image, row.updatedAt])
        } else {
            try db.execute(sql: "DELETE FROM person_photo WHERE person_id=?", arguments: [previous.personID])
        }
    }

    /// A merge keeps the kept person's own choice; when they had none, the removed person's photo comes along. A
    /// removed person's "contact picture off" never carries over: it was about their contact, not the kept person's.
    /// Runs before the removed row goes (its own row cascades with it).
    static func merge(_ db: Database, keep: Int64, remove: Int64) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO person_photo(person_id,image,updated_at)
            SELECT ?,image,updated_at FROM person_photo WHERE person_id=? AND image IS NOT NULL
            """, arguments: [keep, remove])
    }

    /// The rows a person's deletion removes, for its byte-exact Undo receipt.
    static func deletionScopes(person id: Int64) -> [(String, String)] { [("person_photo", "person_id=\(id)")] }

    private static func read(_ db: Database, person: Int64) throws -> Previous {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [person]) == true else {
            throw PhotoError.notFound
        }
        let row = try Row.fetchOne(db, sql: "SELECT image,updated_at FROM person_photo WHERE person_id=?", arguments: [person])
        return Previous(personID: person, row: row.map { Previous.Saved(image: $0["image"], updatedAt: $0["updated_at"]) })
    }
}

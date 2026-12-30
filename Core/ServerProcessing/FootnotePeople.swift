import Foundation
import GRDB

/// A voice named in Footnote (the server's `footnote_voices.py`) shows up in People as an ordinary person: Footnote's
/// pick if it still matches, otherwise a person by that name, otherwise a new person. The phone keeps each voice's
/// person link (`footnote_link`) and sends the full set with current names and any released voices, so deletes, merges,
/// renames and their Undo all reach the server as row changes. A person id can be reused after a delete, so a link is
/// never kept by id alone: the row goes with its person (`ON DELETE CASCADE`), comes back with Undo (`PeopleDeletion`,
/// `PeopleVoiceActionState`) and moves with a merge (`PeopleTopicsStore.mergePeopleRows`).
enum FootnotePeople {
    static let migration = "fn1-footnote-links"
    /// In the account snapshot (change_seq triggers, as `PersonPhotos`), so Restore brings the links back: a phone that
    /// came back without them would send an empty set and the server would let every Footnote voice go.
    static let tables: [String] = ["footnote_link"]
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE footnote_link(
              voice_id TEXT PRIMARY KEY NOT NULL,
              person_id INTEGER NOT NULL REFERENCES person(id) ON DELETE CASCADE,
              added_at INTEGER NOT NULL);
            CREATE INDEX footnote_link_person ON footnote_link(person_id);
            """)
        for table in tables {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }

    /// At most this often, unless a link changed: one small GET, and a PUT only when the set changed.
    static let passEvery: Int64 = 10 * 60_000
    static func lastPassKey(_ account: String) -> String { "footnotePeople.lastPass." + account }
    static func sentKey(_ account: String) -> String { "footnotePeople.sent." + account }
    /// After a restore the database is another one: what this iPhone sent before says nothing about it, and a voice
    /// missing from it must not be sent as let go (`ArchiveRestore.resetDeviceState`).
    static func forget(defaults: UserDefaults, account: String) {
        defaults.removeObject(forKey: sentKey(account))
        defaults.removeObject(forKey: lastPassKey(account))
    }

    typealias Link = ServerProcessingWire.FootnoteLink
    struct Added: Equatable { let personID: Int64; let name: String }
    /// Posted on the main queue after a pass made new people; `userInfo["added"]` is `[Added]`.
    static let addedNotification = Notification.Name("FootnotePeople.added")

    /// One pass. What changed here goes first (a voice let go is dropped before the server can offer it back), then
    /// the phone takes what the server offers and sends its set again when that changed it, or when the server holds
    /// a voice differently from this iPhone (Footnote named it again): this iPhone's person wins.
    @discardableResult
    static func pass(database: RecapDatabase, api: ServerProcessingAPI, defaults: UserDefaults, account: String, now: Int64,
                     force: Bool = false) async throws -> [Added] {
        let (set, library) = try await database.queue.read { (try links($0), try ServerProcessingSchema.libraryID($0)) }
        let changed = set != sent(defaults, account, library)
        if !force, !changed, let last = (defaults.object(forKey: lastPassKey(account)) as? NSNumber)?.int64Value,
           now - last < passEvery { return [] }
        if changed { try await send(set, library, database: database, api: api, defaults: defaults, account: account) }
        let offered = try await api.footnotePeople()
        var added: [Added] = []
        if !offered.isEmpty {
            added = try await database.queue.write { db in try offered.compactMap { try take(db, $0, now: now) } }
        }
        let current = try await database.queue.read { try links($0) }
        let differs = offered.contains { offer in
            current[offer.voiceId].map { !(offer.linked && offer.personKey == $0.person && offer.name == $0.name) } ?? false
        }
        if current != sent(defaults, account, library) || differs {
            try await send(current, library, database: database, api: api, defaults: defaults, account: account)
        }
        defaults.set(NSNumber(value: now), forKey: lastPassKey(account))
        return added
    }

    /// Sends the whole set and what left it since the last send. Only a voice this iPhone sent before and no longer
    /// holds is let go: a set from a restore or a new iPhone drops nothing.
    private static func send(_ set: [String: Link], _ library: String?, database: RecapDatabase, api: ServerProcessingAPI,
                             defaults: UserDefaults, account: String) async throws {
        let dropped = Set(sent(defaults, account, library).keys).subtracting(set.keys).sorted()
        let unknown = Set(try await api.footnoteLinks(set, dropped: dropped))
        if !unknown.isEmpty {
            // Gone from the server (swept, or another account's): the phone lets those links go too.
            try await database.queue.write { db in
                for id in unknown { try db.execute(sql: "DELETE FROM footnote_link WHERE voice_id=?", arguments: [id]) }
            }
        }
        defaults.set(try JSONEncoder().encode(Sent(library: library, links: set.filter { !unknown.contains($0.key) })),
                     forKey: sentKey(account))
    }

    /// Each link with its person's name here now, so a rename or a merge reaches the server and the server never
    /// trusts a person id whose name moved on (ids are reused after a delete).
    static func links(_ db: Database) throws -> [String: Link] {
        var found: [String: Link] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT l.voice_id,l.person_id,p.name FROM footnote_link l JOIN person p ON p.id=l.person_id") {
            let name = String(clean(row["name"] as String).unicodeScalars.prefix(200)).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            found[row["voice_id"] as String] = Link(person: String(row["person_id"] as Int64), name: name)
        }
        return found
    }
    private static func clean(_ name: String) -> String { name.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    /// What was last sent, from this library (this database). Never sent, or sent from another library (a new
    /// database on this iPhone), counts as an empty set: nothing is let go that this database never held.
    private struct Sent: Codable { var library: String?; var links: [String: Link] }
    private static func sent(_ defaults: UserDefaults, _ account: String, _ library: String?) -> [String: Link] {
        guard let last = defaults.data(forKey: sentKey(account)).flatMap({ try? JSONDecoder().decode(Sent.self, from: $0) }),
              last.library == library else { return [:] }
        return last.links
    }

    /// One offered voice: linked to a person, made when needed. Nil when nobody new was made (or a pet has the name).
    static func take(_ db: Database, _ offered: ServerProcessingWire.FootnotePerson, now: Int64) throws -> Added? {
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM footnote_link WHERE voice_id=?)", arguments: [offered.voiceId]) == true {
            return nil  // Already the phone's: its person wins over a later name from Footnote.
        }
        let name = clean(offered.name)
        guard !PeopleTopicsStore.key(name).isEmpty else { return nil }
        var person: Int64?
        // The person picked (Footnote's pick, or this iPhone's own before a restore), while that id is still someone
        // by that name (ids are reused after a delete).
        if let key = offered.personKey, let id = Int64(key), let row = try Row.fetchOne(db, sql: "SELECT name,aliases FROM person WHERE id=?", arguments: [id]) {
            let aliases = (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String).utf8))) ?? []
            if ([row["name"] as String] + aliases).contains(where: { PeopleTopicsStore.key($0) == PeopleTopicsStore.key(name) }) { person = id }
        }
        if person == nil { person = try PeopleTopicsStore.person(db, matching: name) }
        var added: Added?
        if let id = person {
            // A pet by that name has no voice: the voice waits until a person has the name.
            if try String.fetchOne(db, sql: "SELECT kind FROM person WHERE id=?", arguments: [id]) == ProfileStore.Kind.pet.rawValue { return nil }
            // The owner named this voice: the person is kept like any the owner named, not swept with a conversation.
            try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=? AND owner_named=0", arguments: [id])
        } else {
            // Named in Footnote by the owner: an earlier delete of that name does not hold it back.
            try db.execute(sql: "DELETE FROM entity_block WHERE kind='person' AND key=?", arguments: [PeopleTopicsStore.key(name)])
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name])
            person = db.lastInsertedRowID
            added = Added(personID: db.lastInsertedRowID, name: name)
        }
        try db.execute(sql: "INSERT INTO footnote_link(voice_id,person_id,added_at) VALUES(?,?,?)", arguments: [offered.voiceId, person, now])
        return added
    }

    /// The toast's words for what one pass added.
    static func toastText(_ added: [Added]) -> String {
        added.count == 1 ? "\(added[0].name) added from Footnote" : "\(added.count) people added from Footnote"
    }
}

import Foundation
import GRDB

/// Owner-managed membership. Processing never writes these tables.
final class CollectionsStore {
    enum EditError: Error { case emptyName, nameTaken, notFound }
    struct Collection: Identifiable, Equatable, Hashable {
        let id: Int64
        let uid: String
        let name: String
        let createdAt: Int64
        /// Shown conversations in it, by hand or by its colour.
        let conversations: Int
        /// Organize part 1: the folder's one colour tag. Everything tagged it is in this folder, live.
        var color: ColorTag? = nil
        /// The last hand filing here (`collection_item.added_at`), for the picker's "Recent first".
        var lastFiledAt: Int64? = nil
    }
    /// A hand-filed link (`collection_item`). Colour membership is derived (`FilingIndex`), never stored.
    struct Membership: Equatable {
        let collectionID: Int64
        let conversationID: Int64
    }
    struct Tagging: Equatable {
        let conversationID: Int64
        let tag: ColorTag
    }
    struct Snapshot: Equatable {
        let collections: [Collection]
        let memberships: [Membership]
        var tags: [Tagging] = []
        var tagNames: [ColorTag: String] = [:]
        var filing: FilingIndex {
            FilingIndex(folders: collections.map { FilingIndex.Folder(id: $0.id, name: $0.name, color: $0.color, createdAt: $0.createdAt, lastFiledAt: $0.lastFiledAt) },
                        filed: memberships.map { (folder: $0.collectionID, conversation: $0.conversationID) },
                        tags: tags.map { (conversation: $0.conversationID, tag: $0.tag) }, names: TagNames(tagNames))
        }
    }
    /// A folder's contents: hand-filed links, and every conversation tagged the folder's colour. UNION, so a
    /// conversation both filed and tagged counts once.
    static let membershipSQL = """
        SELECT collection_id,conversation_id FROM collection_item
        UNION SELECT k.collection_id,t.conversation_id FROM collection_color k JOIN conversation_color t ON t.color=k.color
        """
    /// `membershipSQL`'s rows, one per folder and conversation, with when each joined: its hand-filing time, else when it
    /// was tagged the folder's colour. For readers outside the app (the mirror, Ask's sql). `schema` qualifies every table
    /// ("main." inside Ask's sandbox views, whose own names shadow the tables).
    static func datedMembershipSQL(schema: String = "") -> String {
        """
        SELECT collection_id,conversation_id,added_at FROM \(schema)collection_item
        UNION ALL SELECT k.collection_id,t.conversation_id,t.added_at FROM \(schema)collection_color k
          JOIN \(schema)conversation_color t ON t.color=k.color
          WHERE NOT EXISTS (SELECT 1 FROM \(schema)collection_item i WHERE i.collection_id=k.collection_id AND i.conversation_id=t.conversation_id)
        """
    }
    let database: RecapDatabase
    private let now: () -> Int64
    init(database: RecapDatabase, now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.database = database; self.now = now
    }
    static func list(_ db: Database) throws -> [Collection] {
        try Row.fetchAll(db, sql: """
            SELECT f.id,f.uid,f.name,f.created_at,k.color AS color,
              (SELECT MAX(added_at) FROM collection_item WHERE collection_id=f.id) AS last_filed_at,
              COUNT(c.id) AS conversations FROM collection f
            LEFT JOIN collection_color k ON k.collection_id=f.id
            LEFT JOIN (\(membershipSQL)) m ON m.collection_id=f.id
            LEFT JOIN conversation c ON c.id=m.conversation_id AND c.state!='merged' AND \(ConversationOperations.shownSQL)
            GROUP BY f.id ORDER BY f.created_at DESC,f.id DESC
            """).map { row -> Collection in
                let color: String? = row["color"]
                return Collection(id: row["id"], uid: row["uid"], name: row["name"], createdAt: row["created_at"], conversations: row["conversations"],
                                  color: color.flatMap(ColorTag.init(rawValue:)), lastFiledAt: row["last_filed_at"])
            }
    }
    static func snapshot(_ db: Database) throws -> Snapshot {
        let memberships = try Row.fetchAll(db, sql: "SELECT collection_id,conversation_id FROM collection_item ORDER BY collection_id,conversation_id").map {
            Membership(collectionID: $0["collection_id"], conversationID: $0["conversation_id"])
        }
        let collections = try list(db)
        let tags = try taggings(db)
        let names = try tagNames(db)
        return Snapshot(collections: collections, memberships: memberships, tags: tags, tagNames: names)
    }
    /// OBS1: read this separately. It touches `segment`, so including it in the folder snapshot would re-run
    /// every folder query on a capture commit.
    static func bookmarkCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation c WHERE c.state!='merged' AND \(ConversationOperations.shownSQL) AND \(ConversationBookmarks.effectiveSQL)") ?? 0
    }
    /// OBS1: wakes only on conversation and pendant-bookmark commits, never on `segment` (several a second while recording).
    static var bookmarkCountObservation: ValueObservation<ValueReducers.Fetch<Int>> {
        ValueObservation.tracking(regions: [Table("conversation"), Table("bookmark")], fetch: bookmarkCount)
    }
    static func taggings(_ db: Database) throws -> [Tagging] {
        try Row.fetchAll(db, sql: "SELECT conversation_id,color FROM conversation_color ORDER BY conversation_id,color").compactMap { row -> Tagging? in
            let raw: String = row["color"]
            guard let tag = ColorTag(rawValue: raw) else { return nil }
            return Tagging(conversationID: row["conversation_id"], tag: tag)
        }
    }
    static func tagNames(_ db: Database) throws -> [ColorTag: String] {
        var names: [ColorTag: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT color,name FROM color_tag_name") {
            let raw: String = row["color"]
            if let tag = ColorTag(rawValue: raw) { names[tag] = row["name"] }
        }
        return names
    }
    func list() throws -> [Collection] { try database.queue.read(Self.list) }
    /// Every folder the conversation is in, by hand or by colour.
    func collections(conversation id: Int64) throws -> [Collection] {
        try database.queue.read { db in
            let ids = Set(try Int64.fetchAll(db, sql: "SELECT collection_id FROM (\(Self.membershipSQL)) WHERE conversation_id=?", arguments: [id]))
            return try Self.list(db).filter { ids.contains($0.id) }
        }
    }
    /// The folder's contents, by hand or by colour.
    func members(collection id: Int64) throws -> [Int64] {
        try database.queue.read { try Int64.fetchAll($0, sql: "SELECT conversation_id FROM (\(Self.membershipSQL)) WHERE collection_id=? ORDER BY conversation_id", arguments: [id]) }
    }
    /// Only what was filed by hand.
    func filed(collection id: Int64) throws -> [Int64] {
        try database.queue.read { try Int64.fetchAll($0, sql: "SELECT conversation_id FROM collection_item WHERE collection_id=? ORDER BY conversation_id", arguments: [id]) }
    }
    private static func clean(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw EditError.emptyName }
        return name
    }
    private static func checkName(_ db: Database, _ name: String, excluding: Int64? = nil) throws {
        // Swift's Unicode case folding also catches names beyond SQLite NOCASE's ASCII alphabet.
        let duplicate = try list(db).contains { $0.id != excluding && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if duplicate { throw EditError.nameTaken }
    }
    @discardableResult func create(name raw: String, adding conversation: Int64? = nil) throws -> Int64 {
        let name = try Self.clean(raw)
        return try database.queue.write { db in
            try Self.checkName(db, name)
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES(?,?,?)", arguments: [UUID().uuidString, name, now()])
            let id = db.lastInsertedRowID
            if let conversation { try Self.add(db, conversation: conversation, to: id, at: now()) }
            return id
        }
    }
    func rename(_ id: Int64, to raw: String) throws {
        let name = try Self.clean(raw)
        try database.queue.write { db in
            guard try Int.fetchOne(db, sql: "SELECT id FROM collection WHERE id=?", arguments: [id]) != nil else { throw EditError.notFound }
            try Self.checkName(db, name, excluding: id)
            try db.execute(sql: "UPDATE collection SET name=? WHERE id=?", arguments: [name, id])
        }
    }
    func delete(_ id: Int64) throws {
        try database.queue.write { db in
            RecapDatabase.checkpointAfterCommit(db)
            try db.execute(sql: "DELETE FROM collection WHERE id=?", arguments: [id])
        }
    }
    private static func add(_ db: Database, conversation: Int64, to collection: Int64, at: Int64) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO collection_item(collection_id,conversation_id,added_at) VALUES(?,?,?)", arguments: [collection, conversation, at])
    }
    func add(conversation: Int64, to collection: Int64) throws {
        try database.queue.write { try Self.add($0, conversation: conversation, to: collection, at: now()) }
    }
    /// The timestamp is the complete undo payload; collection and conversation remain in place.
    @discardableResult func remove(conversation: Int64, from collection: Int64) throws -> Int64? {
        try database.queue.write { db in
            let at = try Int64.fetchOne(db, sql: "SELECT added_at FROM collection_item WHERE collection_id=? AND conversation_id=?", arguments: [collection, conversation])
            try db.execute(sql: "DELETE FROM collection_item WHERE collection_id=? AND conversation_id=?", arguments: [collection, conversation])
            return at
        }
    }
    func restore(conversation: Int64, to collection: Int64, addedAt: Int64) throws {
        try database.queue.write { try Self.add($0, conversation: conversation, to: collection, at: addedAt) }
    }
    /// Only changed links enter the undo payload. A pre-existing member is never removed by Undo.
    @discardableResult func add(conversations: Set<Int64>, to collection: Int64) throws -> [Int64: Int64] {
        try database.queue.write { db in try Self.add(db, conversations: conversations, to: collection, at: now()) }
    }
    private static func add(_ db: Database, conversations: Set<Int64>, to collection: Int64, at: Int64) throws -> [Int64: Int64] {
        var changed: [Int64: Int64] = [:]
        for id in conversations.sorted() {
            try add(db, conversation: id, to: collection, at: at)
            if db.changesCount > 0 { changed[id] = at }
        }
        return changed
    }
    func create(name raw: String, adding conversations: Set<Int64>) throws -> (Int64, [Int64: Int64]) {
        let name = try Self.clean(raw)
        return try database.queue.write { db in
            try Self.checkName(db, name)
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES(?,?,?)", arguments: [UUID().uuidString, name, now()])
            let id = db.lastInsertedRowID
            return (id, try Self.add(db, conversations: conversations, to: id, at: now()))
        }
    }
    @discardableResult func remove(conversations: Set<Int64>, from collection: Int64) throws -> [Int64: Int64] {
        try database.queue.write { db in
            var changed: [Int64: Int64] = [:]
            for id in conversations.sorted() {
                if let at = try Int64.fetchOne(db, sql: "SELECT added_at FROM collection_item WHERE collection_id=? AND conversation_id=?", arguments: [collection, id]) {
                    changed[id] = at
                    try db.execute(sql: "DELETE FROM collection_item WHERE collection_id=? AND conversation_id=?", arguments: [collection, id])
                }
            }
            return changed
        }
    }
    func undoMembership(_ changed: [Int64: Int64], in collection: Int64, added: Bool) throws {
        try database.queue.write { db in
            for (id, at) in changed {
                if added {
                    try db.execute(sql: "DELETE FROM collection_item WHERE collection_id=? AND conversation_id=? AND added_at=?", arguments: [collection, id, at])
                } else {
                    try Self.add(db, conversation: id, to: collection, at: at)
                }
            }
        }
    }
    /// Called inside the builder's transaction for both new and resurrected split identities. Colour tags travel the
    /// same way (Separate copies them to both halves, Combine keeps the union), so colour membership follows too.
    static func copyMembership(_ db: Database, from source: Int64, to target: Int64) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO collection_item(collection_id,conversation_id,added_at) SELECT collection_id,?,added_at FROM collection_item WHERE conversation_id=?", arguments: [target, source])
        try db.execute(sql: "INSERT OR IGNORE INTO conversation_color(conversation_id,color,added_at) SELECT ?,color,added_at FROM conversation_color WHERE conversation_id=?", arguments: [target, source])
    }
    /// A row merged into another keeps no membership or tags of its own (Combine copies them to the survivor first).
    static func clearMembership(_ db: Database, conversation: Int64) throws {
        try db.execute(sql: "DELETE FROM collection_item WHERE conversation_id=?", arguments: [conversation])
        try db.execute(sql: "DELETE FROM conversation_color WHERE conversation_id=?", arguments: [conversation])
    }

    // MARK: - Colour tags (Organize part 1)

    func tags(conversation id: Int64) throws -> [ColorTag] {
        let found = try Set(database.queue.read { try String.fetchAll($0, sql: "SELECT color FROM conversation_color WHERE conversation_id=?", arguments: [id]) })
        return ColorTag.allCases.filter { found.contains($0.rawValue) }
    }
    /// Adds or takes off one colour on each conversation. Only changed links enter the undo payload (conversation →
    /// added_at), so Undo never touches a conversation that already had, or never had, the colour.
    @discardableResult func setTag(_ tag: ColorTag, _ on: Bool, conversations: Set<Int64>) throws -> [Int64: Int64] {
        let at = now()
        return try database.queue.write { db in
            var changed: [Int64: Int64] = [:]
            for id in conversations.sorted() {
                if on {
                    try db.execute(sql: "INSERT OR IGNORE INTO conversation_color(conversation_id,color,added_at) VALUES(?,?,?)", arguments: [id, tag.rawValue, at])
                    if db.changesCount > 0 { changed[id] = at }
                } else if let was = try Int64.fetchOne(db, sql: "SELECT added_at FROM conversation_color WHERE conversation_id=? AND color=?", arguments: [id, tag.rawValue]) {
                    try db.execute(sql: "DELETE FROM conversation_color WHERE conversation_id=? AND color=?", arguments: [id, tag.rawValue])
                    changed[id] = was
                }
            }
            return changed
        }
    }
    func undoTag(_ changed: [Int64: Int64], tag: ColorTag, added: Bool) throws {
        try database.queue.write { db in
            for (id, at) in changed {
                if added {
                    try db.execute(sql: "DELETE FROM conversation_color WHERE conversation_id=? AND color=? AND added_at=?", arguments: [id, tag.rawValue, at])
                } else {
                    try db.execute(sql: "INSERT OR IGNORE INTO conversation_color(conversation_id,color,added_at) VALUES(?,?,?)", arguments: [id, tag.rawValue, at])
                }
            }
        }
    }
    /// The folder's one colour, or none. Returns the previous colour, for Undo. Membership follows at once: what carried
    /// the old colour leaves (unless it was also filed by hand), what carries the new one is in.
    @discardableResult func setColor(_ tag: ColorTag?, collection id: Int64) throws -> ColorTag? {
        try database.queue.write { db in
            guard try Int.fetchOne(db, sql: "SELECT id FROM collection WHERE id=?", arguments: [id]) != nil else { throw EditError.notFound }
            let raw = try String.fetchOne(db, sql: "SELECT color FROM collection_color WHERE collection_id=?", arguments: [id])
            let previous = raw.flatMap(ColorTag.init(rawValue:))
            guard previous != tag else { return previous }
            if let tag {
                try db.execute(sql: "INSERT INTO collection_color(collection_id,color) VALUES(?,?) ON CONFLICT(collection_id) DO UPDATE SET color=excluded.color", arguments: [id, tag.rawValue])
            } else {
                try db.execute(sql: "DELETE FROM collection_color WHERE collection_id=?", arguments: [id])
            }
            return previous
        }
    }
    /// The owner's name for a tag. An empty name, or the colour's own, calls it by its colour again.
    func renameTag(_ tag: ColorTag, to raw: String) throws {
        try database.queue.write { db in
            if let name = try TagNames(Self.tagNames(db)).validated(raw, for: tag) {
                try db.execute(sql: "INSERT INTO color_tag_name(color,name) VALUES(?,?) ON CONFLICT(color) DO UPDATE SET name=excluded.name", arguments: [tag.rawValue, name])
            } else {
                try db.execute(sql: "DELETE FROM color_tag_name WHERE color=?", arguments: [tag.rawValue])
            }
        }
    }
}

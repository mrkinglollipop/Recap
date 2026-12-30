import Foundation
import GRDB

/// PRF3: Recap offers a profile for a pet it keeps hearing about. The profile job reads each recapped
/// conversation and lists the animals named there that have no profile (`ProfileExtractionContract.Pet`).
/// Each mention is kept per conversation, so a forgotten, merged or hidden conversation takes its mentions
/// with it. A name heard in `minimumConversations` conversations appears in People's Pets section until
/// the owner adds it (then the conversations that named it are read again for details) or dismisses it.
enum PetSuggestions {
    static let minimumConversations = 2
    /// At most this many show at once, most heard first.
    static let shown = 2

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE pet_mention (
              conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
              name_key TEXT NOT NULL,            -- PeopleTopicsStore.key(name)
              name TEXT NOT NULL,                -- as said, for the row
              species TEXT NOT NULL DEFAULT '',  -- dog, cat...; empty when not said
              PRIMARY KEY (conversation_id, name_key));
            CREATE INDEX pet_mention_name ON pet_mention(name_key);
            CREATE TABLE pet_dismissed (name_key TEXT PRIMARY KEY, dismissed_at INTEGER NOT NULL);
            -- 1: read the conversation again, keeping what it taught until the new reply replaces it (`ProfileLearning.reread`).
            ALTER TABLE profile_learning_job ADD COLUMN reread INTEGER NOT NULL DEFAULT 0;
            """)
    }

    struct Mention: Equatable {
        var name: String
        var species: String
    }

    struct Suggestion: Identifiable, Equatable {
        let key: String
        let name: String
        let species: String
        let conversations: [Int64]
        var id: String { key }
        /// "Dog · heard in 3 conversations".
        var subtitle: String {
            let heard = "heard in \(conversations.count.formatted()) conversations"
            return species.isEmpty ? heard.prefix(1).uppercased() + heard.dropFirst() : species.prefix(1).uppercased() + species.dropFirst() + " · " + heard
        }
    }

    /// The reply's pets for one conversation replace what it said before.
    static func record(_ db: Database, conversationID id: Int64, mentions: [Mention]) throws {
        try db.execute(sql: "DELETE FROM pet_mention WHERE conversation_id=?", arguments: [id])
        for mention in mentions {
            let name = mention.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let key = PeopleTopicsStore.key(name)
            guard !key.isEmpty else { continue }
            let species = mention.species.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            try db.execute(sql: "INSERT OR IGNORE INTO pet_mention(conversation_id,name_key,name,species) VALUES(?,?,?,?)",
                           arguments: [id, key, name, species])
        }
    }

    /// The conversation's words went (Forget, a new transcript, hidden): so do its mentions.
    static func forget(_ db: Database, conversationID id: Int64) throws {
        try db.execute(sql: RecapVersionStore.lineageSQL + " DELETE FROM pet_mention WHERE conversation_id IN (SELECT id FROM lineage)",
                       arguments: [id])
    }

    /// Every person's name and alias, keyed.
    private static func taken(_ db: Database) throws -> Set<String> {
        var taken = Set<String>()
        for row in try Row.fetchAll(db, sql: "SELECT name,aliases FROM person") {
            taken.insert(PeopleTopicsStore.key(row["name"] as String))
            let aliases = (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String? ?? "[]").utf8))) ?? []
            for alias in aliases { taken.insert(PeopleTopicsStore.key(alias)) }
        }
        return taken
    }

    /// Two spellings of an animal's name in transcripts ("Biscuit" and "Biscut"). Looser than
    /// `PersonNameMatcher.likelySame` on purpose: it only groups suggestions and hides one for a name already on file,
    /// and never merges anyone.
    static func sameName(_ lhs: String, _ rhs: String) -> Bool {
        let a = PeopleTopicsStore.key(lhs), b = PeopleTopicsStore.key(rhs)
        if a == b || PersonNameMatcher.likelySame(lhs, rhs) { return true }
        guard a.count >= 5, b.count >= 5, a.first == b.first, abs(a.count - b.count) <= 1, max(a.count, b.count) <= 40 else { return false }
        return PersonNameMatcher.editDistance(a, b) <= 1
    }

    /// Names heard in enough shown conversations, not dismissed and not already someone's name or alias, a name's
    /// spellings counted together under the one heard most.
    static func suggestions(_ db: Database) throws -> [Suggestion] {
        var names: [String] = []
        for row in try Row.fetchAll(db, sql: "SELECT name,aliases FROM person") {
            names.append(row["name"])
            names += (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String? ?? "[]").utf8))) ?? []
        }
        let dismissed = Set(try String.fetchAll(db, sql: "SELECT name_key FROM pet_dismissed"))
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.name_key,m.name,m.species,m.conversation_id FROM pet_mention m JOIN conversation c ON c.id=m.conversation_id
            WHERE c.state!='merged' AND \(ConversationOperations.shownSQL)
            ORDER BY c.start_time DESC,m.conversation_id DESC
            """)
        struct Group { var spellings: [String: (name: String, count: Int)] = [:]; var species = ""; var conversations: [Int64] = [] }
        var groups: [Group] = []
        for row in rows {
            let key: String = row["name_key"], name: String = row["name"], said: String = row["species"]
            let found = groups.firstIndex { group in group.spellings.values.contains { sameName($0.name, name) } }
            let index: Int
            if let found { index = found } else { groups.append(Group()); index = groups.count - 1 }
            groups[index].spellings[key, default: (name, 0)].count += 1
            groups[index].conversations.append(row["conversation_id"])
            if groups[index].species.isEmpty, !said.isEmpty { groups[index].species = said }
        }
        return groups.compactMap { group -> Suggestion? in
            guard Set(group.conversations).count >= minimumConversations,
                  // Any spelling dismissed, or close to a name on file, hides the whole group.
                  !group.spellings.keys.contains(where: dismissed.contains),
                  !group.spellings.values.contains(where: { spelling in names.contains { sameName($0, spelling.name) } }),
                  let top = group.spellings.max(by: { $0.value.count < $1.value.count || ($0.value.count == $1.value.count && $0.key > $1.key) })
            else { return nil }
            return Suggestion(key: top.key, name: top.value.name, species: group.species, conversations: Array(Set(group.conversations)).sorted())
        }
        .sorted { $0.conversations.count > $1.conversations.count }
        .prefix(shown).map { $0 }
    }

    /// Add: a pet named as heard, its species as the owner's own detail when it was said, and the conversations that
    /// named it read again so their details land on it. Returns the new pet's id, or nil when someone already has the
    /// name (a row left on screen after the owner added them another way): an existing person is never turned into a pet.
    /// The conversations are read again without forgetting what they taught anyone else until the new reply is in.
    @discardableResult static func add(_ db: Database, _ suggestion: Suggestion, people: PeopleTopicsStore, profiles: ProfileStore,
                                       now: Int64) throws -> Int64? {
        let taken = try taken(db)
        guard !taken.contains(suggestion.key), !taken.contains(where: { sameName($0, suggestion.name) }) else { return nil }
        let id = try people.addPerson(db, name: suggestion.name)
        try db.execute(sql: "UPDATE person SET kind='pet' WHERE id=? AND is_self=0", arguments: [id])
        if !suggestion.species.isEmpty {
            try profiles.addOwnerFact(db, person: id, field: "pet_species",
                                      value: suggestion.species.prefix(1).uppercased() + suggestion.species.dropFirst())
        }
        for conversation in Set(suggestion.conversations) {
            // The pet's page lists the conversations that named it (the owner's own link, so a Redo keeps it).
            try db.execute(sql: """
                INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id,owner_added)
                SELECT ?,?,run_id,1 FROM summary WHERE scope='conversation' AND scope_key=CAST(? AS TEXT)
                """, arguments: [conversation, id, conversation])
            try ProfileLearning.reread(db, conversationID: conversation, now: now)
        }
        return id
    }

    /// Undo of Add, after the pet is deleted: a re-read not sent yet is called off (unless another pet added from that
    /// conversation still needs it), so the conversations keep what they
    /// taught as it was. A reply in flight is dropped (new generation); one already applied was a fresh read of the same words.
    static func cancelRereads(_ db: Database, conversations: [Int64]) throws {
        for id in Set(conversations) {
            try db.execute(sql: """
                UPDATE profile_learning_job SET reread=0,state='done',generation=generation+1,claim=NULL,started_at=NULL
                WHERE conversation_id=? AND reread=1 AND state='queued'
                  -- Another pet added from the same talk still needs the read.
                  AND NOT EXISTS(SELECT 1 FROM conversation_person cp JOIN person p ON p.id=cp.person_id
                    WHERE cp.conversation_id=? AND cp.owner_added=1 AND p.kind='pet')
                """, arguments: [id, id])
        }
    }

    static func dismiss(_ db: Database, key: String, now: Int64) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO pet_dismissed(name_key,dismissed_at) VALUES(?,?)", arguments: [key, now])
    }

    static func undoDismiss(_ db: Database, key: String) throws {
        try db.execute(sql: "DELETE FROM pet_dismissed WHERE name_key=?", arguments: [key])
    }
}

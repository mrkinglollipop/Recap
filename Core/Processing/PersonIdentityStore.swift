import Foundation
import GRDB

extension PeopleTopicsStore {
    /// Owner choices and this conversation's actual voices outrank stale model spellings.
    static func extractionPeople(_ db: Database, conversationID: Int64? = nil) throws -> [ExtractionPerson] {
        let tagged = conversationID.map { id in
            "EXISTS(SELECT 1 FROM conversation c WHERE c.id=\(id) AND \(PersonConversationLinks.voice()))"
        } ?? "0"
        return try Row.fetchAll(db, sql: "SELECT p.id,p.name,p.aliases,p.last_seen,p.owner_named,\(tagged) AS tagged FROM person p ORDER BY p.id").map { row in
            ExtractionPerson(id: row["id"], name: row["name"],
                aliases: (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String).utf8))) ?? [],
                lastSeen: row["last_seen"], ownerNamed: row["owner_named"], voiceTagged: row["tagged"])
        }
    }

    /// One default for list selection, the person-page picker and duplicate suggestions.
    /// An owner voice/tag beats extraction volume; explicit names win the remaining ties.
    func preferredMergePerson(among ids: [Int64]) throws -> Int64? {
        try database.queue.read { try preferredMergePerson($0, among: ids) }
    }

    private func preferredMergePerson(_ db: Database, among ids: [Int64]) throws -> Int64? {
        guard !ids.isEmpty else { return nil }
        return try Int64.fetchOne(db, sql: """
            SELECT p.id FROM person p WHERE p.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
            ORDER BY p.is_self DESC,
              (EXISTS(SELECT 1 FROM voice_profile v WHERE v.person_id=p.id)
                OR EXISTS(SELECT 1 FROM speaker_turn t WHERE t.person_id=p.id AND t.assignment='owner')) DESC,
              p.owner_named DESC,
              (SELECT COUNT(*) FROM conversation c WHERE c.state!='merged' AND \(PersonConversationLinks.any())) DESC,
              p.id
            LIMIT 1
            """, arguments: StatementArguments(ids))
    }

    struct DuplicateSuggestion: Equatable {
        let other: PersonRow
        let keepID: Int64
    }

    /// Read-only advice; only the existing Merge sheet can join records.
    func duplicateSuggestion(person id: Int64) throws -> DuplicateSuggestion? {
        try database.queue.read { db in
            let candidates = try Self.extractionPeople(db)
            guard let person = candidates.first(where: { $0.id == id }),
                  try Bool.fetchOne(db, sql: "SELECT is_self FROM person WHERE id=?", arguments: [id]) == false else { return nil }
            let selfIDs = Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE is_self=1"))
            // PRF1: a person and a pet are never suggested as one; they cannot be merged.
            let pets = Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE kind='pet'"))
            let others = candidates.filter { $0.id != id && !selfIDs.contains($0.id) && pets.contains($0.id) == pets.contains(id) }
            guard let other = PersonNameMatcher.suggestedMatch(person.name, among: others) else { return nil }
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation c WHERE c.state!='merged' AND \(PersonConversationLinks.any(person: String(other.id)))") ?? 0
            let row = PersonRow(id: other.id, name: other.name, aliases: other.aliases, isSelf: false, conversations: count)
            return DuplicateSuggestion(other: row, keepID: try preferredMergePerson(db, among: [id, other.id]) ?? id)
        }
    }
}

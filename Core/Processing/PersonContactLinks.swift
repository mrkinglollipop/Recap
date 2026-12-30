import Foundation
import GRDB

/// CTXI1: a person's link to one of the owner's contacts (`person.contact_id`,
/// `person.contact_linked_by`). The link only adds names and a relationship to the extraction
/// input; it never writes `person.aliases`, so unlinking undoes it completely.
enum PersonContactLinks {
    /// Pets never link to a contact.
    static func isPet(_ db: Database, person id: Int64) throws -> Bool {
        // PRF1: pets have no contact.
        try String.fetchOne(db, sql: "SELECT kind FROM person WHERE id=?", arguments: [id]) == "pet"
    }

    static func link(_ db: Database, person id: Int64) throws -> ContactLink {
        guard let row = try Row.fetchOne(db, sql: "SELECT contact_id,contact_linked_by FROM person WHERE id=?", arguments: [id]) else { return .unlinked }
        return stored(row)
    }

    private static func stored(_ row: Row) -> ContactLink {
        let contactID: String? = row["contact_id"], linkedBy: String? = row["contact_linked_by"]
        return ContactLink(contactID: contactID, linkedBy: linkedBy.flatMap(ContactLinkedBy.init(rawValue:)))
    }

    /// The owner's choice on the person page: a contact, or nil for Unlink. Either one stands
    /// against the automatic pass.
    static func setOwnerLink(_ db: Database, person id: Int64, contactID: String?) throws {
        try db.execute(sql: "UPDATE person SET contact_id=?,contact_linked_by='owner' WHERE id=?", arguments: [contactID, id])
    }

    /// Links each person whose name or aliases match exactly one contact, and drops an automatic
    /// link that no longer matches one. Owner links and unlinks are left alone. Returns how many
    /// people changed.
    @discardableResult
    static func autoLink(_ db: Database, index: ContactMatcher.Index) throws -> Int {
        var changed = 0
        for row in try Row.fetchAll(db, sql: "SELECT id,name,aliases,contact_id,contact_linked_by FROM person ORDER BY id") {
            let id: Int64 = row["id"]
            let current = stored(row)
            guard current.linkedBy != .owner, try !isPet(db, person: id) else { continue }
            let aliases = (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String).utf8))) ?? []
            let match = index.isEmpty ? nil : index.match(names: [row["name"] as String] + aliases)?.id
            guard let next = ContactMatcher.autoLink(current: current, match: match) else { continue }
            try db.execute(sql: "UPDATE person SET contact_id=?,contact_linked_by=? WHERE id=?",
                           arguments: [next.contactID, next.linkedBy?.rawValue, id])
            changed += 1
        }
        return changed
    }

    /// The PEOPLE line's extra names and relationship for each linked person. With no contacts in
    /// the directory (Contacts off or not granted) the people come back unchanged.
    static func decorate(_ db: Database, people: [ExtractionPerson], directory: ContactDirectory = .shared) throws -> [ExtractionPerson] {
        guard !directory.isEmpty else { return people }
        var linked: [Int64: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,contact_id FROM person WHERE contact_id IS NOT NULL") {
            let id: Int64 = row["id"], contactID: String = row["contact_id"]
            linked[id] = contactID
        }
        guard !linked.isEmpty else { return people }
        return try people.map { person in
            guard let contactID = linked[person.id], let card = directory.card(for: contactID),
                  try !isPet(db, person: person.id) else { return person }
            var person = person
            person.contactAliases = ContactMatcher.extraAliases(name: person.name, aliases: person.aliases, card: card)
            person.relation = ContactMatcher.relationText(card.relation)
            return person
        }
    }
}

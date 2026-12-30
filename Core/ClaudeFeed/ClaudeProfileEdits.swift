import Foundation
import GRDB

/// PRF1 slice 5: the connector's typed profile corrections (`update_person` with `profile`). Each one calls the same
/// `ProfileStore` operation the person page and Ask use, in the feed's transaction, and returns that operation's
/// exact Undo receipt. A fact operation applies only while the fact is still this person's current detail at the
/// revision Claude read in the mirror; otherwise the feed reports a conflict and nothing changes.
enum ClaudeProfileEdits {
    static func apply(_ edit: ClaudeFeedProfileEdit, person: Int64, baseRevision: Int64?, db: Database, database: RecapDatabase) throws -> ProfileStore.Receipt {
        let profiles = ProfileStore(database: database)
        func detail() throws -> ProfileStore.Fact {
            guard let id = edit.fact_id.flatMap(Int64.init),
                  let found = try ProfileStore.facts(db, person: person).first(where: { $0.id == id }) else {
                throw ClaudeFeedRejection(reason: "This detail is no longer on this person on this iPhone. Ask Claude to read the person again.")
            }
            if let expected = edit.revision ?? baseRevision, found.updatedAt != expected {
                throw ClaudeFeedRejection(reason: "This detail changed on this iPhone after Claude read it, so the correction wasn’t applied. Ask Claude to look again.")
            }
            return found
        }
        do {
            switch edit.op {
            case "add":
                return try profiles.addOwnerFact(db, person: person, field: ClaudeEdits.require(edit.field), value: ClaudeEdits.require(edit.value))
            case "edit":
                let fact = try detail()
                return try profiles.editFact(db, id: fact.id, value: ClaudeEdits.require(edit.value))
            case "remove":
                let fact = try detail()
                return try profiles.removeFact(db, id: fact.id)
            case "move":
                let fact = try detail()
                guard let target = try ClaudeEdits.person(db, edit.to_person) else {
                    throw ClaudeFeedRejection(reason: "Choose an existing person to move this detail to.")
                }
                return try profiles.moveFact(db, id: fact.id, to: target)
            case "stop_learning":
                return try profiles.stopLearning(db, person: person, field: ClaudeEdits.require(edit.field))
            case "set_kind":
                guard let kind = edit.kind.flatMap(ProfileStore.Kind.init(rawValue:)) else {
                    throw ClaudeFeedRejection(reason: "A profile type is person or pet.")
                }
                return try profiles.setKind(db, person: person, kind)
            default:
                throw ClaudeFeedRejection(reason: "This profile change isn’t supported on this iPhone.")
            }
        } catch let error as ProfileStore.ProfileError {
            throw ClaudeFeedRejection(reason: reason(error))
        }
    }

    static func reason(_ error: ProfileStore.ProfileError) -> String {
        switch error {
        case .emptyValue: return "Give the detail a field and a value."
        case .isSelf: return "The owner can’t be marked as a pet."
        case .sameEntity: return "That detail is already on this person."
        case .kindsDiffer: return "Mark both as people or both as pets first."
        case .petHasNoVoice: return "A pet has no voice."
        case .notFound: return "This person or detail is no longer on this iPhone."
        case .changed: return "You changed this after Claude did, so Recap left it as you made it."
        }
    }
}

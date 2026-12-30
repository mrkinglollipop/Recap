import Foundation
import GRDB

/// Durable, byte-preserving domain undo for person edits and learned voices. No audio is copied.
/// Only rows changed by the edit are restored; intervening edits to those rows refuse undo.
struct PeopleVoiceActionState: Codable, Equatable {
    enum Value: Codable, Hashable {
        case null, integer(Int64), real(Double), text(String), blob(Data)
        init(_ value: DatabaseValue) {
            switch value.storage {
            case .null: self = .null
            case .int64(let v): self = .integer(v)
            case .double(let v): self = .real(v)
            case .string(let v): self = .text(v)
            case .blob(let v): self = .blob(v)
            }
        }
        var sql: DatabaseValue {
            switch self {
            case .null: return .null
            case .integer(let v): return v.databaseValue
            case .real(let v): return v.databaseValue
            case .text(let v): return v.databaseValue
            case .blob(let v): return v.databaseValue
            }
        }
    }
    struct Record: Codable, Equatable {
        var table: String
        var keys: [String]
        var columns: [String]
        var values: [Value]
        struct Key: Hashable { var table: String; var values: [Value] }
        var key: Key { Key(table: table, values: identity) }
        var identity: [Value] { keys.map { values[columns.firstIndex(of: $0)!] } }
        func sameKey(_ other: Record) -> Bool { table == other.table && identity == other.identity }
        var predicate: String { keys.map { "\($0) IS ?" }.joined(separator: " AND ") }
        func current(_ db: Database) throws -> Record? {
            try Row.fetchOne(db, sql: "SELECT \(columns.joined(separator: ",")) FROM \(table) WHERE \(predicate)", arguments: StatementArguments(identity.map(\.sql))).map {
                Record(table: table, keys: keys, columns: columns, values: $0.databaseValues.map(Value.init))
            }
        }
        func put(_ db: Database) throws {
            if try current(db) != nil {
                let indexes = columns.indices.filter { !keys.contains(columns[$0]) }
                guard !indexes.isEmpty else { return }
                try db.execute(sql: "UPDATE \(table) SET \(indexes.map { columns[$0] + "=?" }.joined(separator: ",")) WHERE \(predicate)", arguments: StatementArguments(indexes.map { values[$0].sql } + identity.map(\.sql)))
            } else {
                try db.execute(sql: "INSERT INTO \(table)(\(columns.joined(separator: ","))) VALUES(\(columns.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(values.map(\.sql)))
            }
        }
    }
    var rows: [Record]
    static func capture(_ db: Database) throws -> Self {
        // References are projections: undo must not overwrite an item's unrelated text/status.
        let tables: [(String, String, [String], String)] = [
            ("person", "*", ["id"], "1"),
            ("voice_profile", "*", ["id"], "1"),
            ("speaker_turn", "*", ["id"], "1"),
            ("voice_sample", "*", ["id"], "1"),
            ("voice_rejection", "*", ["turn_id", "person_id"], "1"),
            ("conversation_person", "*", ["conversation_id", "person_id"], "1"),
            ("item", "id,person_id", ["id"], "1"),
            ("job_input", "rowid,*", ["rowid"], "person_id IS NOT NULL"),
            ("ask_exchange_input", "rowid,*", ["rowid"], "person_id IS NOT NULL"),
            ("made_item_input", "rowid,*", ["rowid"], "person_id IS NOT NULL"),
            ("ask_exchange", "id,scope_person_id", ["id"], "1"),
            ("made_item", "id,origin_person_id", ["id"], "1"),
            ("entity_block", "*", ["kind", "key"], "kind='person'"),
            // PRF1: a merge joins profiles; Undo puts each detail, source and rule back where it was.
            ("profile_fact", "*", ["id"], "1"),
            ("profile_fact_evidence", "*", ["id"], "1"),
            ("profile_owner_rule", "*", ["id"], "1"),
            // PPH1: a merge can carry the removed person's photo to the kept one; Undo puts it back.
            ("person_photo", "*", ["person_id"], "1"),
            // Footnote voices: a merge moves them to the kept person; Undo puts each back.
            ("footnote_link", "*", ["voice_id"], "1"),
            ("setting", "*", ["key"], "key='dz1.owner_voice_learning' OR key LIKE 'voice.settled.%'")]
        return Self(rows: try tables.flatMap { table, columns, keys, filter in try records(db, table, columns: columns, keys: keys, where: filter) })
    }
    static func records(_ db: Database, _ table: String, columns: String, keys: [String], where filter: String, _ arguments: [any DatabaseValueConvertible] = []) throws -> [Record] {
        try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table) WHERE \(filter) ORDER BY \(keys.joined(separator: ","))", arguments: StatementArguments(arguments)).map {
            Record(table: table, keys: keys, columns: Array($0.columnNames), values: $0.databaseValues.map(Value.init))
        }
    }
    struct Change: Codable {
        var before: Record?
        var after: Record?
    }
    /// Whether a row is still as the action left it. The automatic Contacts pass (`PersonContactLinks.autoLink`, on
    /// every drain) links and unlinks people by itself; a person row that differs only in an automatic link was not
    /// changed by the owner, so it does not refuse Undo. An owner link or unlink on either side still does.
    static func unchanged(_ current: Record?, since expected: Record?) -> Bool {
        if current == expected { return true }
        guard let current, let expected, current.table == "person", expected.table == "person", current.columns == expected.columns,
              let by = current.columns.firstIndex(of: "contact_linked_by"),
              current.values[by] != .text(ContactLinkedBy.owner.rawValue), expected.values[by] != .text(ContactLinkedBy.owner.rawValue) else { return false }
        let link: Set<String> = ["contact_id", "contact_linked_by"]
        return current.columns.indices.allSatisfy { link.contains(current.columns[$0]) || current.values[$0] == expected.values[$0] }
    }
    func changes(to after: Self) -> [Change] {
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        let next = Dictionary(uniqueKeysWithValues: after.rows.map { ($0.key, $0) })
        return rows.compactMap { before in
            let updated = next[before.key]
            return updated == before ? nil : Change(before: before, after: updated)
        } + after.rows.filter { previous[$0.key] == nil }.map { Change(before: nil, after: $0) }
    }
}

extension PeopleTopicsStore {
    /// Runs inside the same transaction as the Ask receipt. All restoration belongs to the domain.
    func undoPeopleVoiceAction(_ db: Database, changes: [PeopleVoiceActionState.Change], speakers: SpeakerStore) throws {
        for change in changes {
            let row = change.after ?? change.before!
            guard try PeopleVoiceActionState.unchanged(row.current(db), since: change.after) else {
                throw AskRecapError.reason("This person or voice changed after the action. Undo is unavailable; your newer changes were kept.")
            }
        }
        // PRF1: a profile source comes back only while its words do (Forget removed them otherwise).
        guard try ProfileStore.restorableEvidence(db, changes: changes) else {
            throw AskRecapError.reason("A conversation behind these details was forgotten after the action. Undo is unavailable; your newer changes were kept.")
        }
        // Undoing an add/name must not cascade-delete links or samples learned afterwards.
        let createdParents = changes.compactMap { $0.before == nil ? $0.after : nil }.filter { ["person", "voice_profile"].contains($0.table) }
        if !createdParents.isEmpty {
            let current = try PeopleVoiceActionState.capture(db)
            for parent in createdParents {
                let id = parent.identity[0]
                let columns = parent.table == "person" ? ["person_id", "scope_person_id", "origin_person_id"] : ["profile_id", "suppressed_profile_id"]
                let references: (PeopleVoiceActionState.Record) -> Bool = { row in
                    row.columns.enumerated().contains { columns.contains($0.element) && row.values[$0.offset] == id }
                }
                let expected = changes.compactMap(\.after).filter(references)
                let actual = current.rows.filter(references)
                guard actual.count == expected.count, actual.allSatisfy({ expected.contains($0) }) else {
                    throw AskRecapError.reason("This person or voice has newer links or learned samples. Undo is unavailable; your newer changes were kept.")
                }
            }
        }
        try speakers.changingLabels(db) {
            // Parents first, then their samples/links. Delete newly created rows in reverse order.
            let order = ["person", "voice_profile", "speaker_turn", "voice_sample", "voice_rejection", "conversation_person",
                         "profile_fact", "profile_fact_evidence", "profile_owner_rule"]
            for change in changes.filter({ $0.before != nil }).sorted(by: {
                (order.firstIndex(of: $0.before!.table) ?? 99) < (order.firstIndex(of: $1.before!.table) ?? 99)
            }) { try change.before!.put(db) }
            for change in changes.reversed() where change.before == nil {
                let row = change.after!
                try db.execute(sql: "DELETE FROM \(row.table) WHERE \(row.predicate)", arguments: StatementArguments(row.identity.map(\.sql)))
            }
        }
        // Cloud stage 1: a recording this brought back (Forget voice, a pet kind change, a merge) takes back its unsent forget.
        try ServerForgetOutbox.withdrawUnsentEnrollmentForgets(db)
        // PRF1: a pet has no voice; an Undo that would leave one voice-tagged is refused (the transaction rolls back).
        guard try !ProfileStore.petHoldsVoice(db) else {
            throw AskRecapError.reason("This person is now a pet, and a pet has no voice. Undo is unavailable; your newer changes were kept.")
        }
    }
}

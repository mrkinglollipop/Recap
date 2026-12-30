import Foundation
import GRDB

extension PeopleTopicsStore {
    enum DeletionError: LocalizedError {
        case changed(String)
        var errorDescription: String? { if case .changed(let text) = self { return text }; return nil }
    }

    /// Durable, byte-preserving receipt for the rows affected by deleting one person.
    /// SQL literals come only from SQLite's quote(), including BLOBs, embedded NULs in text and exact integers.
    struct PersonDeletion: Codable, Equatable {
        struct Record: Codable, Equatable {
            let table: String
            let columns: [String]
            let key: String
            let before: [String]?
            var after: [String]?
            func read(_ db: Database) throws -> [String]? {
                try Row.fetchOne(db, sql: "SELECT \(columns.map { PersonDeletion.literal($0) }.joined(separator: ",")) FROM \(table) WHERE \(key)")
                    .map { row in row.map { String.fromDatabaseValue($0.1)! } }
            }
        }
        static func literal(_ column: String) -> String {
            "CASE WHEN typeof(\(column))='text' THEN 'CAST(' || quote(CAST(\(column) AS BLOB)) || ' AS TEXT)' ELSE quote(\(column)) END"
        }
        let id: Int64
        let names: [String]
        let nameConflicts: [String: [Int64]]
        let name: String
        var records: [Record]
        var applied = false
    }

    static func planPersonDeletion(_ db: Database, id: Int64) throws -> PersonDeletion {
        guard let person = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id=?", arguments: [id]) else { throw DeletionError.changed("This person is no longer available. Ask again before deleting.") }
        guard !(person["is_self"] as Bool) else { throw DeletionError.changed("Me cannot be deleted.") }
        let profile = "SELECT id FROM voice_profile WHERE person_id=\(id)"
        var records: [PersonDeletion.Record] = []
        // Parents precede children when restoring. Every FK effect is retained, including
        // evidence links removed by CASCADE and speaker labels cleared by SET NULL.
        // PRF1: the profile's details, their sources and the owner's rules go with the person and come back with Undo.
        var scopes: [(String, String)] = [("person", "id=\(id)")]
        scopes += ProfileStore.deletionScopes(person: id)
        // PPH1: the person's photo goes with them and comes back with Undo.
        scopes += PersonPhotos.deletionScopes(person: id)
        // Footnote voices: the person's voices named in Footnote go (the server then drops them) and come back with Undo.
        scopes.append(("footnote_link", "person_id=\(id)"))
        scopes += [
            ("voice_profile", "person_id=\(id)"),
            ("conversation_person", "person_id=\(id)"), ("item", "person_id=\(id)"),
            ("job_input", "person_id=\(id)"), ("ask_exchange_input", "person_id=\(id)"),
            ("made_item_input", "person_id=\(id)"), ("ask_exchange", "scope_person_id=\(id)"),
            ("made_item", "origin_person_id=\(id)"),
            ("speaker_turn", "person_id=\(id) OR suppressed_profile_id IN (\(profile))"),
            ("voice_sample", "profile_id IN (\(profile))"), ("voice_rejection", "person_id=\(id)"),
            // VT1 (Bugbot on #528): the questions a confirmation settled (`SpeakerStore.settledKey`) go and come back with the person.
            // NA1: so does "Name Automatically" being off.
            ("setting", "key IN ('\(SpeakerStore.settledKey(id))','\(SpeakerStore.namingOffKey(id))')")
        ]
        for (table, filter) in scopes {
            let info = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))")
            // The active Ask exchange finishes after a tool proposal. Retain only the
            // scope column deletion changes, so finishing an answer does not stale its card.
            var columns: [String] = table == "ask_exchange" ? ["id", "scope_person_id"] : info.map { $0["name"] }
            var keys: [String] = info.filter { ($0["pk"] as Int) > 0 }.map { $0["name"] }
            if keys.isEmpty { columns.insert("rowid", at: 0); keys = ["rowid"] }
            for row in try Row.fetchAll(db, sql: "SELECT \(columns.map { "\(PersonDeletion.literal($0)) AS \($0)" }.joined(separator: ",")) FROM \(table) WHERE \(filter) ORDER BY \(keys.joined(separator: ","))") {
                records.append(.init(table: table, columns: columns, key: keys.map { "\($0)=\(row[$0] as String)" }.joined(separator: " AND "), before: columns.map { row[$0] as String }))
            }
        }
        let aliases = (try? JSONDecoder().decode([String].self, from: Data((person["aliases"] as String).utf8))) ?? []
        for key in Set(([person["name"] as String] + aliases).map(Self.key)).sorted() where !key.isEmpty {
            let literal = "'" + key.replacingOccurrences(of: "'", with: "''") + "'"
            var record = PersonDeletion.Record(table: "entity_block", columns: ["kind", "key"], key: "kind='person' AND key=\(literal)", before: nil)
            record = .init(table: record.table, columns: record.columns, key: record.key, before: try record.read(db))
            records.append(record)
        }
        let names = [person["name"] as String] + aliases
        return .init(id: id, names: names, nameConflicts: try deletionNameConflicts(db, names: names, excluding: id), name: person["name"], records: records)
    }

    private static func deletionNameConflicts(_ db: Database, names: [String], excluding id: Int64) throws -> [String: [Int64]] {
        let wanted = Set(names.map(key))
        var conflicts: [String: [Int64]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,name,aliases FROM person WHERE id!=? ORDER BY id", arguments: [id]) {
            let aliases = (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String).utf8))) ?? []
            for name in Set(([row["name"] as String] + aliases).map(key)).intersection(wanted) {
                conflicts[name, default: []].append(row["id"])
            }
        }
        return conflicts
    }

    func applyPersonDeletion(_ db: Database, plan: inout PersonDeletion) throws {
        guard !plan.applied, try Self.planPersonDeletion(db, id: plan.id) == plan else {
            throw DeletionError.changed("This person changed. Ask again before deleting.")
        }
        // The same domain operation as the People screen, sharing the receipt transaction.
        _ = try deletePerson(db, id: plan.id)
        for index in plan.records.indices { plan.records[index].after = try plan.records[index].read(db) }
        plan.applied = true
    }

    func undoPersonDeletion(_ db: Database, plan: PersonDeletion) throws {
        guard plan.applied else { return }
        for record in plan.records {
            guard Self.ownedColumns(record, try record.read(db)) == Self.ownedColumns(record, record.after) else {
                throw DeletionError.changed("Related content changed after deletion. Undo cannot safely restore this person.")
            }
            // PRF1: a profile source comes back only while its words do; Forget or a conversation delete since refuses.
            if record.table == "profile_fact_evidence", record.after == nil, let values = record.before {
                let column = { (name: String) -> Int64? in record.columns.firstIndex(of: name).flatMap { Int64(values[$0]) } }
                guard try ProfileStore.restorableEvidence(db, conversationID: column("conversation_id"), transcriptRev: column("transcript_rev")) else {
                    throw DeletionError.changed("A conversation behind this person's details was forgotten. Undo cannot safely restore this person.")
                }
            }
        }
        let conflicts = try Self.deletionNameConflicts(db, names: plan.names, excluding: plan.id)
        for (name, ids) in conflicts {
            guard Set(ids).isSubset(of: Set(plan.nameConflicts[name] ?? [])) else {
                throw DeletionError.changed("A person now uses this name. Undo cannot safely restore it.")
            }
        }
        for record in plan.records {
            if let values = record.before {
                if record.after != nil {
                    let updates = zip(record.columns, values).map { "\($0)=\($1)" }.joined(separator: ",")
                    try db.execute(sql: "UPDATE \(record.table) SET \(updates) WHERE \(record.key)")
                } else {
                    try db.execute(sql: "INSERT INTO \(record.table)(\(record.columns.joined(separator: ","))) VALUES(\(values.joined(separator: ",")))")
                }
            } else { try db.execute(sql: "DELETE FROM \(record.table) WHERE \(record.key)") }
        }
        // Cloud stage 1: Undo brings the recordings back, so a forget the deletion queued and did not send yet is withdrawn.
        try ServerForgetOutbox.withdrawUnsentEnrollmentForgets(db)
    }

    /// Deleting a person frees their turns, and the automatic clusterer (every diarized batch, every Ask
    /// read/search) gives them a "Voice N" within seconds. That is not an owner change; restoring the
    /// person writes the prior cluster back. Every other column must still be untouched.
    private static func ownedColumns(_ record: PersonDeletion.Record, _ values: [String]?) -> [String]? {
        guard record.table == "speaker_turn", let index = record.columns.firstIndex(of: "voice_cluster") else { return values }
        return values.map { var owned = $0; owned[index] = ""; return owned }
    }
}

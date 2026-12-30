import Foundation
import GRDB

/// The tag's exact row changes, including samples pruning evicted and rejections tagging removed.
/// Only changed rows are retained for the toast's lifetime; unrelated later writes are left alone.
struct VoiceTagUndo: Equatable {
    struct Entry: Equatable {
        let table: String
        let key: [String: DatabaseValue]
        let before: [String: DatabaseValue]?
        let after: [String: DatabaseValue]?
    }
    let entries: [Entry]
    private static let tables = ["person", "voice_profile", "speaker_turn", "voice_sample", "voice_rejection", "setting"]
    struct State {
        let rows: [String: [[String: DatabaseValue]]]
        init(_ db: Database) throws {
            var rows: [String: [[String: DatabaseValue]]] = [:]
            for table in VoiceTagUndo.tables {
                // Tags only change these turn fields. Forgetting audio must never resurrect a turn.
                let columns = table == "speaker_turn" ? "id,person_id,assignment,confidence,voice_cluster,suppressed_profile_id,suppression_owned,owner_confirmed,training_blocked,mixed_clip,mixed_original" : "*"
                rows[table] = try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table)").map { row in Dictionary(uniqueKeysWithValues: row.map { ($0.0, $0.1) }) }
            }
            self.rows = rows
        }
    }
    private static func key(_ row: [String: DatabaseValue], table: String) -> [String: DatabaseValue] {
        let columns = table == "voice_rejection" ? ["turn_id", "person_id"] : table == "setting" ? ["key"] : ["id"]
        return row.filter { columns.contains($0.key) }
    }
    init(before: State, after: State) {
        var entries: [Entry] = []
        for table in Self.tables {
            let old = Dictionary(uniqueKeysWithValues: (before.rows[table] ?? []).map { (Self.key($0, table: table), $0) })
            let new = Dictionary(uniqueKeysWithValues: (after.rows[table] ?? []).map { (Self.key($0, table: table), $0) })
            for key in Set(old.keys).union(new.keys) where old[key] != new[key] {
                entries.append(Entry(table: table, key: key, before: old[key], after: new[key]))
            }
        }
        self.entries = entries
    }
    func restore(_ db: Database) throws {
        // VF1: a recap's follow-up that took the name of a person this tag created lets go of them before they go.
        try VoiceFill.release(db, people: entries.filter { $0.table == "person" && $0.before == nil }
            .compactMap { $0.key["id"].flatMap { Int64.fromDatabaseValue($0) } })
        // Delete children before newly created profiles/people; restore parents before samples.
        for entry in entries.reversed() where entry.before == nil {
            let keys = entry.key.keys.sorted()
            try db.execute(sql: "DELETE FROM \(entry.table) WHERE \(keys.map { "\($0)=?" }.joined(separator: " AND "))",
                           arguments: StatementArguments(keys.map { entry.key[$0]! }))
        }
        for entry in entries {
            guard var row = entry.before else { continue }
            // PRF1: a pet has no voice. A line that named one comes back as unassigned speech, its profile stays gone,
            // and samples of a profile that is gone stay gone.
            if entry.table == "speaker_turn" || entry.table == "voice_profile",
               let person = row["person_id"].flatMap({ Int64.fromDatabaseValue($0) }), try ProfileStore.isPet(db, person) {
                if entry.table == "voice_profile" { continue }
                row["person_id"] = .null
                row["confidence"] = .null
                row["assignment"] = "none".databaseValue
            }
            if entry.table == "voice_sample", let profile = row["profile_id"],
               try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_profile WHERE id=?)", arguments: [profile]) != true { continue }
            let keys = entry.key.keys.sorted(), columns = row.keys.sorted()
            let condition = keys.map { "\($0)=?" }.joined(separator: " AND ")
            let exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(entry.table) WHERE \(condition))", arguments: StatementArguments(keys.map { entry.key[$0]! })) ?? false
            if exists {
                // Restore only columns the action touched, preserving unrelated edits to the same person.
                let changed = columns.filter { entry.after?[$0] != row[$0] && !keys.contains($0) }
                if !changed.isEmpty {
                    try db.execute(sql: "UPDATE \(entry.table) SET \(changed.map { "\($0)=?" }.joined(separator: ",")) WHERE \(condition)",
                                   arguments: StatementArguments(changed.map { row[$0]! } + keys.map { entry.key[$0]! }))
                }
            } else if entry.table != "speaker_turn" {
                try db.execute(sql: "INSERT INTO \(entry.table)(\(columns.joined(separator: ","))) VALUES(\(columns.map { _ in "?" }.joined(separator: ",")))",
                               arguments: StatementArguments(columns.map { row[$0]! }))
            }
        }
    }
}

extension SpeakerStore {
    /// MRGM2: naming groups as an existing person uses VRA's `assign(_:to:now:)` (one snapshot, one Undo).
    @discardableResult
    func assign(_ speakers: [ConversationSpeaker], to personID: Int64) throws -> [SpeakerTagChange] {
        try assign(speakers, to: personID, now: nowMilliseconds())
    }
    @discardableResult
    func assign(_ speakers: [ConversationSpeaker], toNewPersonNamed name: String) throws -> [SpeakerTagChange] {
        try assignGroups(speakers, personID: nil, newName: name)
    }
    private func assignGroups(_ speakers: [ConversationSpeaker], personID: Int64?, newName: String?) throws -> [SpeakerTagChange] {
        guard !speakers.isEmpty else { return [] }
        return try editingVoice { db in
            try changingLabels(db, paidTurnIDs: speakers.flatMap(\.turnIDs)) {
                let beforeAll = try VoiceTagUndo.State(db)
                var before = beforeAll
                let target: Int64
                var created = false
                if let personID { target = personID } else {
                    let name = (newName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { throw StoreError.unknownPerson }
                    // An existing name is reused, and a reused person is not "created" (so Undo never deletes it; from 0f7b5bb2).
                    let existing = try PeopleTopicsStore.person(db, matching: name)
                    target = try existing ?? PeopleTopicsStore(database: database).addPerson(db, name: name)
                    created = existing == nil
                }
                var changes: [SpeakerTagChange] = []
                var covered = Set<Int64>()
                for speaker in speakers {
                    let (whole, samples) = try clusterTag(db, speaker, for: target)
                    guard !Set(whole.turnIDs).isSubset(of: covered) else { continue }
                    try tag(db, turnIDs: whole.turnIDs, as: target, samples: samples.map(Set.init))
                    let after = try VoiceTagUndo.State(db)
                    var change = SpeakerTagChange(turnIDs: whole.turnIDs, previousPersonID: speaker.personID,
                        createdPersonID: created && changes.isEmpty ? target : nil, personID: target, since: nowMilliseconds(), sampleTurnIDs: samples, editedTurnIDs: speaker.turnIDs)
                    change.exactUndo = VoiceTagUndo(before: before, after: after)
                    changes.append(change); before = after; covered.formUnion(whole.turnIDs)
                }
                guard !changes.isEmpty else { throw StoreError.emptySpeaker }
                try rematch(db)
                // Automatic learning and its backfilled assignments belong to the same Undo.
                for index in changes.indices { changes[index].exactUndo = nil }
                changes[0].exactUndo = VoiceTagUndo(before: beforeAll, after: try VoiceTagUndo.State(db))
                return changes
            }
        }
    }
}

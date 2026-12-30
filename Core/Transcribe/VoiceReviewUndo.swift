import GRDB

/// Only the rows changed by one edit live for the lifetime of its Undo toast. In particular this
/// retains samples evicted by profile pruning, and distinguishes owner tags from auto matches.
struct VoiceReviewUndo: Equatable, Sendable {
    /// Immutable values can safely cross from the database worker to the toast on the main actor.
    struct Record: Hashable, Sendable {
        let fields: [String: DatabaseValue]
        init(_ row: Row) { fields = Dictionary(uniqueKeysWithValues: row.map { ($0.0, $0.1) }) }
        var columnNames: [String] { fields.keys.sorted() }
        subscript<T: DatabaseValueConvertible>(_ column: String) -> T {
            T.fromDatabaseValue(fields[column] ?? .null)!
        }
    }
    struct Table: Equatable, Sendable {
        let name: String
        let keys: [String]
        let before: [Record]
        let after: [Record]
    }
    let tables: [Table]

    static func capture(_ db: Database) throws -> [Table] {
        try [("person", ["id"], "id,owner_named"),
             ("voice_profile", ["id"], "*"), ("voice_sample", ["id"], "*"),
             ("voice_rejection", ["turn_id", "person_id"], "*"),
             ("speaker_turn", ["id"], "id,person_id,assignment,confidence,voice_cluster,suppressed_profile_id,suppression_owned,owner_confirmed,training_blocked,mixed_clip,mixed_original"),
             ("setting", ["key"], "*")].map { name, keys, columns in
            // VT1: a confirmation's settled questions (`SpeakerStore.settledKey`) undo with it.
            let filter = name == "setting" ? " WHERE key='dz1.owner_voice_learning' OR key LIKE 'voice.settled.%'" : ""
            return Table(name: name, keys: keys, before: try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(name)\(filter)").map(Record.init), after: [])
        }
    }
    static func difference(_ before: [Table], _ after: [Table]) -> Self {
        Self(tables: zip(before, after).map { old, new in
            // Hashed membership: every edit snapshots whole tables, so a linear `contains` per row
            // made each tag quadratic in the library's speaker turns (seconds per tap at a few thousand).
            let oldRows = Set(old.before), newRows = Set(new.before)
            return Table(name: old.name, keys: old.keys, before: old.before.filter { !newRows.contains($0) },
                         after: new.before.filter { !oldRows.contains($0) })
        })
    }
    func restoreTurns(_ db: Database) throws {
        for table in tables where table.name == "speaker_turn" {
            for row in table.before {
                let person: Int64? = row["person_id"]
                // PRF1: a gone person or a pet (no voice) comes back as unassigned speech.
                let exists = try person.map { try ProfileStore.voiceEligiblePerson(db, $0) != nil } ?? true
                let fields = row.columnNames.filter { $0 != "id" }
                let values: [DatabaseValue] = fields.map { field in
                    if !exists && (field == "person_id" || field == "confidence") { return .null }
                    if !exists && field == "assignment" { return "none".databaseValue }
                    return row[field]
                }
                try db.execute(sql: "UPDATE speaker_turn SET \(fields.map { "\($0)=?" }.joined(separator: ",")) WHERE id=?",
                               arguments: StatementArguments(values) + [row["id"] as Int64])
            }
        }
    }
    func restore(_ db: Database) throws {
        // VF1: a recap's follow-up that took the name of a person this edit created lets go of them before they go.
        let created: [Int64] = tables.filter { $0.name == "person" }.flatMap { table in
            table.after.filter { row in !table.before.contains { ($0["id"] as Int64) == (row["id"] as Int64) } }.map { $0["id"] as Int64 }
        }
        try VoiceFill.release(db, people: created)
        // Remove rows the edit inserted, children first. Updates are restored below.
        for table in tables.reversed() where table.name != "speaker_turn" {
            for row in table.after where !table.before.contains(where: { original in table.keys.allSatisfy { original[$0] as DatabaseValue == row[$0] as DatabaseValue } }) {
                try db.execute(sql: "DELETE FROM \(table.name) WHERE \(table.keys.map { "\($0)=?" }.joined(separator: " AND "))",
                               arguments: StatementArguments(table.keys.map { row[$0] as DatabaseValue }))
            }
        }
        for table in tables where table.name != "speaker_turn" {
            for row in table.before {
                let columns = Array(row.columnNames)
                let values = columns.map { row[$0] as DatabaseValue }
                let condition = table.keys.map { "\($0)=?" }.joined(separator: " AND ")
                let keyValues = StatementArguments(table.keys.map { row[$0] as DatabaseValue })
                if table.name == "person" {
                    // Forget/delete wins over a pending Undo: never resurrect private audio or a person.
                    let fields = columns.filter { !table.keys.contains($0) }
                    try db.execute(sql: "UPDATE \(table.name) SET \(fields.map { "\($0)=?" }.joined(separator: ",")) WHERE \(condition)",
                                   arguments: StatementArguments(fields.map { row[$0] as DatabaseValue }) + keyValues)
                } else {
                    if table.name == "voice_sample", let turn: Int64 = row["turn_id"],
                       try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM speaker_turn WHERE id=?)", arguments: [turn])! { continue }
                    if table.name == "voice_rejection",
                       try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM speaker_turn WHERE id=?)", arguments: [row["turn_id"] as Int64])! { continue }
                    if table.name == "voice_profile", let person: Int64 = row["person_id"],
                       try ProfileStore.voiceEligiblePerson(db, person) == nil { continue }
                    if table.name == "voice_sample",
                       try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_profile WHERE id=?)", arguments: [row["profile_id"] as Int64])! { continue }
                    let fields = columns.filter { !table.keys.contains($0) }
                    try db.execute(sql: "INSERT INTO \(table.name)(\(columns.joined(separator: ","))) VALUES(\(columns.map { _ in "?" }.joined(separator: ","))) ON CONFLICT(\(table.keys.joined(separator: ","))) DO UPDATE SET \(fields.isEmpty ? table.keys.map { "\($0)=excluded.\($0)" }.joined(separator: ",") : fields.map { "\($0)=excluded.\($0)" }.joined(separator: ","))", arguments: StatementArguments(values))
                }
            }
        }
        try restoreTurns(db)
    }
}

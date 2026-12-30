import GRDB

extension RecapDatabase {
    static func migrateAskDeletion(_ db: Database) throws {
        let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
        let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
        let body = String(sql[sql.firstIndex(of: "(")!...])
            .replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations','delete_person','delete_recording','delete_import','delete_file'")
        try db.execute(sql: "CREATE TABLE aska9_action " + body)
        try db.execute(sql: "INSERT INTO aska9_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska9_action RENAME TO ask_action")
        for object in objects { try db.execute(sql: object) }
    }

    /// AIQ3: Ask's immediate local edits are recorded in `ask_action` (Done · Undo), so its kind
    /// check must allow them. Same rebuild pattern as aska9.
    static let askEditKinds = ["update_recap","add_note","update_item","delete_item","create_follow_up","update_follow_up","delete_follow_up","fix_transcript","update_person","set_topics"]
    static func migrateAskEditKinds(_ db: Database) throws {
        let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
        let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
        var body = String(sql[sql.firstIndex(of: "(")!...])
        // Build from whatever action schema the upgrade actually has. Some 5.3.6 databases
        // have already received later Ask rebuilds, so replacing one exact historical list can
        // silently leave the CHECK unchanged.
        let missing = askEditKinds.filter { !body.contains("'\($0)'") }
        if !missing.isEmpty, let marker = body.range(of: ")", range: body.range(of: "CHECK(kind IN (")!.upperBound..<body.endIndex) {
            body.insert(contentsOf: "," + missing.map { "'\($0)'" }.joined(separator: ","), at: marker.lowerBound)
        }
        try db.execute(sql: "CREATE TABLE aiq3_action " + body)
        try db.execute(sql: "INSERT INTO aiq3_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aiq3_action RENAME TO ask_action")
        for object in objects { try db.execute(sql: object) }
    }
}

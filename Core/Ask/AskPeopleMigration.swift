import GRDB

extension RecapDatabase {
    /// Append this slice's action names, preserving other slices' entries and existing receipts.
    static func migrateAskPeopleActions(_ db: Database) throws {
        let schema = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
        let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
        let entries = AskPeopleAction.allCases.map { "'" + $0.rawValue + "'" }.joined(separator: ",")
        let body = String(schema[schema.firstIndex(of: "(")!...]).replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations'," + entries)
        try db.execute(sql: "CREATE TABLE aska4_action " + body)
        try db.execute(sql: "INSERT INTO aska4_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska4_action RENAME TO ask_action")
        for object in objects { try db.execute(sql: object) }
    }
}

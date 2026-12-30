import GRDB

extension DatabaseMigrator {
    mutating func registerTopicActions() {
        registerMigration("aska5-topic-actions", foreignKeyChecks: .deferred) { db in
            // Extend ASK-R's receipt table without changing its existing migration or entries.
            let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
            let schema = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
            let additions = "'combine_conversations','create_topic','rename_topic','pin_topic','unpin_topic','hide_topic','show_topic','merge_topics','delete_topic','add_conversation_topic','remove_conversation_topic','set_conversation_topics'"
            let body = String(schema[schema.firstIndex(of: "(")!...]).replacingOccurrences(of: "'combine_conversations'", with: additions)
            try db.execute(sql: "CREATE TABLE aska5_action " + body)
            try db.execute(sql: "INSERT INTO aska5_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska5_action RENAME TO ask_action")
            for object in objects { try db.execute(sql: object) }
        }
    }
}

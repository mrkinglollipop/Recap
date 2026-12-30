import Foundation
import GRDB

/// Owner edits are held independently; generated fields continue to refresh.
enum OwnerCorrections {
    static let summaryFields = [("title", "title_owner_edited"), ("gist", "gist_owner_edited"), ("summary_sections", "sections_owner_edited")]

    static func summaryBody(_ db: Database, conversation: Int64, generated: [String: Any]) throws -> String {
        var body = generated
        if let saved = try Row.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversation)]),
           let previous = try JSONSerialization.jsonObject(with: Data((saved["body"] as String).utf8)) as? [String: Any] {
            // Read each ownership bit through SQLite rather than a dynamically typed Row value.
            // Recovery and owner-update jobs can arrive through different adapters, but they all
            // must use this same correction path before replacing a summary.
            for (field, column) in summaryFields where try Int.fetchOne(db, sql: "SELECT \(column) FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversation)]) == 1 {
                body[field] = previous[field]
            }
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), as: UTF8.self)
    }

    /// EDT1 audit: Claude edits applied before these columns existed. A field is marked only while it
    /// still shows Claude's value and the edit is not undone; anything a re-extraction already replaced
    /// stays automatic. Unreadable journal rows are skipped and never fail the open.
    static func backfill(_ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.payload,a.undo_json FROM owner_action o
            JOIN claude_feed_application a ON o.uid='claude:'||a.account_id||':'||a.change_id
            WHERE a.state='applied' AND a.undone=0 AND a.kind IN ('update_recap','fix_transcript') AND a.undo_json IS NOT NULL
            ORDER BY o.id
            """)
        for row in rows {
            guard let object = (try? JSONSerialization.jsonObject(with: Data((row["payload"] as String).utf8))) as? [String: Any],
                  object[ForgetSteps.forgottenEditKey] == nil, let raw = object["mcp4"] as? String,
                  let item = try? JSONDecoder().decode(ClaudeFeedItem.self, from: Data(raw.utf8)),
                  let undo = try? JSONDecoder().decode(ClaudeEditUndo.self, from: Data((row["undo_json"] as String).utf8)) else { continue }
            if item.kind == "update_recap", let cid = undo.conversationID, let changes = item.payload.changes,
               let saved = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(cid)]),
               let body = try? JSONDecoder().decode([String: ClaudeJSON].self, from: Data(saved.utf8)) {
                for (field, column) in summaryFields where changes[field] != nil && body[field] == changes[field] {
                    try db.execute(sql: "UPDATE summary SET \(column)=1 WHERE scope='conversation' AND scope_key=?", arguments: [String(cid)])
                }
            } else if item.kind == "fix_transcript", let text = item.payload.text,
                      let id = undo.statements.lazy.compactMap({ snapshotID($0, table: "transcript_chunk") }).first,
                      let current = try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk WHERE id=?", arguments: [id]),
                      current == text || current.hasSuffix(": " + text) {
                try db.execute(sql: "UPDATE transcript_chunk SET owner_edited=1,words=NULL WHERE id=?", arguments: [id])
            }
        }
    }

    /// Runs an Undo snapshot. One written before EDT1 has no ownership columns, and its pre-edit row was
    /// unowned, so the restored row is released too; otherwise it would hold the old automatic text forever.
    static func runUndo(_ db: Database, _ statements: [ClaudeSQL]) throws {
        for statement in statements {
            try statement.run(db)
            guard !statement.sql.contains("owner_edited") else { continue }
            if let id = snapshotID(statement, table: "summary") {
                try db.execute(sql: "UPDATE summary SET title_owner_edited=0,gist_owner_edited=0,sections_owner_edited=0 WHERE id=?", arguments: [id])
            } else if let id = snapshotID(statement, table: "transcript_chunk") {
                try db.execute(sql: "UPDATE transcript_chunk SET owner_edited=0 WHERE id=?", arguments: [id])
            }
        }
    }

    /// The row id in a `ClaudeEditUndo.save` snapshot statement for `table`.
    static func snapshotID(_ statement: ClaudeSQL, table: String) -> DatabaseValue? {
        let prefix = "INSERT INTO \(table)("
        guard statement.sql.hasPrefix(prefix), let close = statement.sql.firstIndex(of: ")") else { return nil }
        let names = statement.sql[statement.sql.index(statement.sql.startIndex, offsetBy: prefix.count)..<close].split(separator: ",").map(String.init)
        guard let index = names.firstIndex(of: "id"), index < statement.values.count else { return nil }
        return statement.values[index].sql
    }
}

import Foundation
import GRDB

/// Before/after pairs are captured inside the edit transaction. Only its changed values get inverses.
struct ClaudeUndoSnapshot: Codable {
    let table: String
    let filter: String
    let values: [ClaudeJSON]
    let rows: [[String:ClaudeJSON]]
    var after: [[String:ClaudeJSON]]?
}

extension ClaudeEditUndo {
    mutating func capture(_ db: Database, table: String, filter: String, values: [ClaudeJSON]) throws {
        let rows = try Row.fetchAll(db,sql:"SELECT * FROM \(table) WHERE \(filter)",arguments:StatementArguments(values.map(\.sql)))
        snapshots = (snapshots ?? []) + [ClaudeUndoSnapshot(table:table,filter:filter,values:values,rows:try rows.map(Self.values))]
    }

    private static func values(_ row: Row) throws -> [String:ClaudeJSON] {
        try Dictionary(uniqueKeysWithValues:row.columnNames.map { ($0,try ClaudeJSON(row[$0] as DatabaseValue)) })
    }

    /// Freeze provisional item values before an external permission prompt can yield to owner edits.
    mutating func freezeCapture(_ db: Database, table: String) throws {
        snapshots = try snapshots?.map { snapshot in
            guard snapshot.table == table else { return snapshot }
            var frozen = snapshot
            frozen.after = try Row.fetchAll(db,sql:"SELECT * FROM \(table) WHERE \(snapshot.filter)",arguments:StatementArguments(snapshot.values.map(\.sql))).map(Self.values)
            return frozen
        }
    }

    /// Whether an owner changed a frozen row while an external permission sheet was open.
    func frozenCaptureChanged(_ db: Database, table: String) throws -> Bool {
        for snapshot in snapshots ?? [] where snapshot.table == table {
            guard let frozen = snapshot.after else { continue }
            let current = try Row.fetchAll(db,sql:"SELECT * FROM \(table) WHERE \(snapshot.filter)",arguments:StatementArguments(snapshot.values.map(\.sql))).map(Self.values)
            if current != frozen { return true }
        }
        return false
    }

    mutating func finishCapture(_ db: Database) throws {
        for snapshot in (snapshots ?? []).reversed() {
            let after = try snapshot.after ?? Row.fetchAll(db,sql:"SELECT * FROM \(snapshot.table) WHERE \(snapshot.filter)",arguments:StatementArguments(snapshot.values.map(\.sql))).map(Self.values)
            if snapshot.table == "conversation_thread" {
                topicAfter = after.compactMap { row in
                    guard case let .number(id)? = row["thread_id"] else { return nil }
                    return Int64(id)
                }.sorted()
            }
            let keys = ["conversation_thread","topic_membership"].contains(snapshot.table) ? ["conversation_id","thread_id"]
                : snapshot.table == "conversation_person" ? ["conversation_id","person_id"] : ["id"]
            func sameKey(_ a: [String:ClaudeJSON], _ b: [String:ClaudeJSON]) -> Bool { keys.allSatisfy { a[$0] == b[$0] } }
            let filter = keys.map { "\($0) IS ?" }.joined(separator:" AND ")
            for before in snapshot.rows {
                let keyValues = keys.map { before[$0] ?? .null }
                guard let current = after.first(where:{ sameKey(before,$0) }) else {
                    let names = before.keys.sorted()
                    statements.append(ClaudeSQL(sql:"INSERT OR IGNORE INTO \(snapshot.table)(\(names.joined(separator:","))) VALUES(\(names.map { _ in "?" }.joined(separator:",")))",values:names.map { before[$0] ?? .null }))
                    continue
                }
                // A membership is one owner choice (state and when): restore it only while the whole
                // row is still Claude's, so a later owner move (even back to the same state) stands.
                if snapshot.table == "topic_membership" {
                    if before != current {
                        let names = current.keys.sorted()
                        statements.append(ClaudeSQL(sql:"UPDATE topic_membership SET \(names.map { "\($0)=?" }.joined(separator:",")) WHERE \(names.map { "\($0) IS ?" }.joined(separator:" AND "))",values:names.map { before[$0] ?? .null } + names.map { current[$0] ?? .null }))
                    }
                    continue
                }
                // Ownership/provenance flags follow the whole row. Reverting them after a later
                // owner edit could make that edit look machine-owned to subsequent processing.
                let metadata = ["owner_state","owner_at","owner_named","run_id"].filter { before[$0] != current[$0] }
                if !metadata.isEmpty {
                    let names = current.keys.sorted()
                    statements.append(ClaudeSQL(sql:"UPDATE \(snapshot.table) SET \(metadata.map { "\($0)=?" }.joined(separator:",")) WHERE \(names.map { "\($0) IS ?" }.joined(separator:" AND "))",values:metadata.map { before[$0] ?? .null } + names.map { current[$0] ?? .null }))
                }
                for name in before.keys.sorted() where !keys.contains(name) && !metadata.contains(name) {
                    let old = before[name] ?? .null, new = current[name] ?? .null
                    guard old != new else { continue }
                    if snapshot.table == "summary", name == "body" {
                        try restoreBody(before:old.string ?? "{}",after:new.string ?? "{}",filter:filter,keyValues:keyValues)
                    } else {
                        statements.append(ClaudeSQL(sql:"UPDATE \(snapshot.table) SET \(name)=? WHERE \(filter) AND \(name) IS ?",values:[old]+keyValues+[new]))
                    }
                }
            }
            // Deleting a Claude-created row is safe only while it still has Claude's values.
            for row in after where !snapshot.rows.contains(where:{ sameKey($0,row) }) {
                if snapshot.table == "summary", let body = row["body"]?.string {
                    try restoreBody(before:"{}",after:body,filter:filter,keyValues:keys.map { row[$0] ?? .null })
                }
                // IPL1: a recap's person link an item edit made goes only while no item still shown names that person,
                // the restored item included (links are captured first, so their inverses run after the item's). Its
                // `run_id` is not compared: a Redo relinks the people of held items under its own run, which is not an
                // owner change; one the owner made to the link itself (`owner_added`) still keeps it.
                let isLink = snapshot.table == "conversation_person"
                let names = row.keys.sorted().filter { !isLink || $0 != "run_id" }
                let unnamed = isLink
                    ? " AND NOT EXISTS(SELECT 1 FROM item WHERE item.conversation_id=conversation_person.conversation_id AND item.person_id=conversation_person.person_id AND item.owner_state!='dropped')" : ""
                statements.append(ClaudeSQL(sql:"DELETE FROM \(snapshot.table) WHERE \(names.map { "\($0) IS ?" }.joined(separator:" AND "))" + unnamed,values:names.map { snapshot.table == "summary" && $0 == "body" ? .string("{}") : row[$0] ?? .null }))
            }
        }
        snapshots = nil
        fieldwise = true
    }

    /// A topic list is one owner field. Decide once before any inverse changes its associations.
    /// Keep this check in the encoded undo's executor so journal replay has the same protection.
    @discardableResult func run(_ db: Database, requiredChangePrefix: String? = nil) throws -> Bool {
        if let topicAfter, let cid = conversationID {
            let current = try Int64.fetchAll(db,sql:"SELECT thread_id FROM conversation_thread WHERE conversation_id=? ORDER BY thread_id",arguments:[cid])
            // Owner-added links are independent and survive the inverse. If an association
            // Claude installed is gone, however, the owner replaced the field: restore nothing.
            guard Set(topicAfter).isSubset(of: Set(current)) else { return false }
        }
        var changed = false
        var requiredChanged = requiredChangePrefix == nil
        for statement in statements {
            try statement.run(db)
            changed = changed || db.changesCount > 0
            if let requiredChangePrefix, statement.sql.hasPrefix(requiredChangePrefix), db.changesCount > 0 {
                requiredChanged = true
            }
        }
        return changed && requiredChanged
    }

    /// Journal restore replays the edit immediately before its undo. JSONEncoder may have
    /// canonicalized that replay's key order, so the byte guard captured on the phone no longer
    /// matches even though the value does. Restore the captured bytes before running the ordinary
    /// guarded inverse; later owner changes still fail this semantic comparison and use the
    /// fieldwise merge below.
    @discardableResult func runReplay(_ db: Database) throws -> Bool {
        for statement in statements where statement.sql.hasPrefix("UPDATE summary SET body=?") && statement.values.count >= 3 {
            guard let before = statement.values.first?.string,
                  let after = statement.values.last?.string,
                  case let .number(rawID) = statement.values[1],
                  let current = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE id=?", arguments: [Int64(rawID)]),
                  let currentValue = try? JSONDecoder().decode([String: ClaudeJSON].self, from: Data(current.utf8)),
                  let afterValue = try? JSONDecoder().decode([String: ClaudeJSON].self, from: Data(after.utf8)),
                  currentValue == afterValue else { continue }
            try db.execute(sql: "UPDATE summary SET body=? WHERE id=?", arguments: [before, Int64(rawID)])
        }
        return try run(db)
    }

    private mutating func restoreBody(before: String, after: String, filter: String, keyValues: [ClaudeJSON]) throws {
        let oldBody = try JSONDecoder().decode([String:ClaudeJSON].self,from:Data(before.utf8))
        let newBody = try JSONDecoder().decode([String:ClaudeJSON].self,from:Data(after.utf8))
        // Preserve the original JSON bytes when the owner has not changed the body at all.
        // Otherwise the per-field inverses below merge around the owner's later values.
        if before != after {
            statements.append(ClaudeSQL(sql:"UPDATE summary SET body=? WHERE \(filter) AND body IS ?",values:[.string(before)]+keyValues+[.string(after)]))
        }
        for field in Set(oldBody.keys).union(newBody.keys).sorted() where oldBody[field] != newBody[field] {
            let path = "$.\"\(field)\""
            let previous = try oldBody[field].map { String(decoding:try JSONEncoder().encode($0),as:UTF8.self) }
            let update = previous == nil ? "json_remove(body,?)" : "json_set(body,?,json(?))"
            var values: [ClaudeJSON] = [.string(path)]
            if let previous { values.append(.string(previous)) }
            values += keyValues + [.string(before),.string(path),.string(after),.string(path),.string(path),.string(after),.string(path)]
            // The exact-body inverse above runs first. Fieldwise inverses are only a fallback when
            // a later owner edit made that whole-body compare fail; otherwise json_set would
            // immediately reserialize the restored bytes and lose their original key order.
            statements.append(ClaudeSQL(sql:"UPDATE summary SET body=\(update) WHERE \(filter) AND body IS NOT ? AND json_extract(body,?) IS json_extract(?,?) AND json_type(body,?) IS json_type(?,?)",values:values))
        }
    }

}

import Foundation
import GRDB

/// A local topic receipt. SQLite's quote() preserves integers and text exactly, including
/// aliases, membership timestamps and nullable provenance. No model supplies SQL.
struct TopicActionSnapshot: Codable, Equatable {
    struct Table: Codable, Equatable {
        let name: String
        let columns: [String]
        let rows: [[String]]
    }
    let tables: [Table]

    static func capture(_ db: Database, topics: [Int64], conversation: Int64? = nil, names: [String] = [], retaining: Self? = nil) throws -> Self {
        let ids = topics.isEmpty ? "NULL" : topics.map(String.init).joined(separator: ",")
        let cid = conversation.map(String.init) ?? "NULL"
        let specs: [(String, String, [String]?)] = [
            ("thread", "id IN (\(ids))", nil),
            ("conversation_thread", "thread_id IN (\(ids)) OR conversation_id=\(cid)", nil),
            ("topic_membership", "thread_id IN (\(ids)) OR conversation_id=\(cid)", nil),
            ("item", "thread_id IN (\(ids)) OR conversation_id=\(cid)", ["id", "thread_id"]),
            ("job_input", "thread_id IN (\(ids))", nil),
            ("ask_exchange_input", "topic_id IN (\(ids))", nil),
            ("made_item_input", "topic_id IN (\(ids))", nil),
            ("ask_exchange", "scope_topic_id IN (\(ids))", ["id", "scope_topic_id"]),
            ("made_item", "origin_topic_id IN (\(ids))", ["id", "origin_topic_id"])
        ]
        var tables: [Table] = []
        for (name, filter, selected) in specs {
            let columns = try selected ?? db.columns(in: name).map(\.name)
            let retained = retaining?.tables.first(where: { $0.name == name })?.rows.map { $0[0] }.joined(separator: ",") ?? ""
            let retainedFilter = retained.isEmpty ? "" : " OR rowid IN (\(retained))"
            let rows = try Row.fetchAll(db, sql: "SELECT quote(rowid)," + columns.map { "quote(\($0))" }.joined(separator: ",") + " FROM \(name) WHERE (\(filter))\(retainedFilter) ORDER BY rowid")
            tables.append(.init(name: name, columns: columns, rows: rows.map { row in (0..<row.count).map { row[$0] as String } }))
        }
        // Only the names this action can unblock/block belong to this receipt.
        let keys = Set(names.map(PeopleTopicsStore.key)).sorted()
        var rows: [[String]] = []
        for key in keys {
            rows += try Row.fetchAll(db, sql: "SELECT quote(key),quote(kind),quote(key) FROM entity_block WHERE kind='topic' AND key=?", arguments: [key]).map { row in (0..<row.count).map { row[$0] as String } }
        }
        tables.append(.init(name: "entity_block", columns: ["kind", "key"], rows: rows))
        return .init(tables: tables)
    }

    /// The receipt without a topic's summary bookkeeping. A membership change marks the summary
    /// dirty and the next processing pass rewrites these columns; that is not an owner edit, so it
    /// must not block Undo. `restore` still writes the prior summary state back in full.
    var withoutSummaryState: Self {
        .init(tables: tables.map { table in
            guard table.name == "thread" else { return table }
            let derived = Set(table.columns.indices.filter { table.columns[$0] == "topic_summary" || table.columns[$0].hasPrefix("summary_") }.map { $0 + 1 })
            return .init(name: table.name, columns: table.columns, rows: table.rows.map { row in row.indices.map { derived.contains($0) ? "" : row[$0] } })
        })
    }

    /// Restore only rows changed by the action. Later unrelated edits remain intact.
    func restore(_ db: Database, replacing after: Self) throws {
        // Restore missing parent rows first; restore their derived summary state last,
        // after membership triggers have run.
        if let before = tables.first, let applied = after.tables.first {
            let existing = Set(applied.rows.map { $0[0] })
            for row in before.rows where !existing.contains(row[0]) {
                try db.execute(sql: "INSERT INTO thread(rowid,\(before.columns.joined(separator: ","))) VALUES(\(row.joined(separator: ",")))")
            }
        }
        for (before, applied) in zip(tables.dropFirst(), after.tables.dropFirst()) {
            if before.name == "entity_block" {
                let old = Set(before.rows.map { $0[0] }), new = Set(applied.rows.map { $0[0] })
                for row in before.rows where !new.contains(row[0]) {
                    try db.execute(sql: "INSERT OR IGNORE INTO entity_block(kind,key) VALUES(\(row[1]),\(row[2]))")
                }
                for row in applied.rows where !old.contains(row[0]) {
                    try db.execute(sql: "DELETE FROM entity_block WHERE kind=\(row[1]) AND key=\(row[2])")
                }
                continue
            }
            let old = Dictionary(uniqueKeysWithValues: before.rows.map { ($0[0], $0) })
            let new = Dictionary(uniqueKeysWithValues: applied.rows.map { ($0[0], $0) })
            // REPLACE can give an existing membership a new rowid. Remove that
            // replacement before reinserting its original composite key.
            for row in applied.rows where old[row[0]] == nil {
                try db.execute(sql: "DELETE FROM \(before.name) WHERE rowid=\(row[0])")
            }
            for row in before.rows where new[row[0]] != row {
                if let appliedRow = new[row[0]] {
                    let changes = before.columns.enumerated().compactMap { i, column in
                        row[i+1] == appliedRow[i+1] ? nil : "\(column)=\(row[i+1])"
                    }
                    if !changes.isEmpty { try db.execute(sql: "UPDATE \(before.name) SET \(changes.joined(separator: ",")) WHERE rowid=\(row[0])") }
                } else {
                    try db.execute(sql: "INSERT INTO \(before.name)(rowid,\(before.columns.joined(separator: ","))) VALUES(\(row.joined(separator: ",")))")
                }
            }
        }
        if let before = tables.first, let applied = after.tables.first {
            let ids = Set(before.rows.map { $0[0] })
            for row in applied.rows where !ids.contains(row[0]) { try db.execute(sql: "DELETE FROM thread WHERE rowid=\(row[0])") }
            for row in before.rows {
                let updates = before.columns.enumerated().map { "\($0.element)=\(row[$0.offset+1])" }
                try db.execute(sql: "UPDATE thread SET \(updates.joined(separator: ",")) WHERE rowid=\(row[0])")
            }
        }
    }
}

extension PeopleTopicsStore {
    /// Durable counterpart to the existing merge/remove undo tokens, shared by Ask.
    func undoTopics(_ db: Database, before: TopicActionSnapshot, after: TopicActionSnapshot) throws {
        try before.restore(db, replacing: after)
    }
}

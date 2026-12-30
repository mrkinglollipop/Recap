import Foundation
import GRDB

/// Connection-local row delta. Used on the private voice-edit snapshot, never on the live queue.
/// BEFORE INSERT also records the existing identity, including INSERT OR REPLACE.
struct VoiceEditRows {
    struct Table {
        let name: String
        let columns: [String]
        let keys: [String]
    }
    let tables: [Table]
    let prefix = "db1_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    static func quote(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    init(_ db: Database, names: [String]? = nil) throws {
        let names = try names ?? String.fetchAll(db, sql: "SELECT m.name FROM sqlite_master m JOIN pragma_table_list p ON p.name=m.name AND p.schema='main' WHERE p.type='table' AND m.name NOT LIKE 'sqlite_%' ORDER BY m.rowid")
        tables = try names.map { name in
            let keys = try db.primaryKey(name).columns
            let columns = try db.columns(in: name).map(\.name)
            return Table(name: name, columns: keys.filter { !columns.contains($0) } + columns, keys: keys)
        }
        for (i, table) in tables.enumerated() {
            let q = Self.quote, old = "\(prefix)_old\(i)", key = "\(prefix)_key\(i)"
            let slots = table.keys.indices.map { "k\($0)" }
            try db.execute(sql: "CREATE TEMP TABLE \(old)(\(table.columns.map(q).joined(separator: ","))); CREATE TEMP TABLE \(key)(\(slots.joined(separator: ",")),PRIMARY KEY(\(slots.joined(separator: ",")))) WITHOUT ROWID")
            func seen(_ row: String) -> String {
                "EXISTS(SELECT 1 FROM \(key) WHERE " + zip(slots, table.keys).map { "\($0) IS \(row).\(q($1))" }.joined(separator: " AND ") + ")"
            }
            func note(_ row: String) -> String {
                "INSERT INTO \(key) SELECT " + table.keys.map { "\(row).\(q($0))" }.joined(separator: ",") + " WHERE " + table.keys.map { "\(row).\(q($0)) IS NOT NULL" }.joined(separator: " AND ") + " AND NOT \(seen(row));"
            }
            let keepOld = "INSERT INTO \(old) SELECT \(table.columns.map { "OLD.\(q($0))" }.joined(separator: ",")) WHERE NOT \(seen("OLD"));"
            let predicate = table.keys.map { "\(q($0)) IS NEW.\(q($0))" }.joined(separator: " AND ")
            let keepExisting = "INSERT INTO \(old) SELECT \(table.columns.map(q).joined(separator: ",")) FROM \(q(table.name)) WHERE \(predicate) AND NOT \(seen("NEW"));"
            let changed = table.columns.map { "OLD.\(q($0)) IS NOT NEW.\(q($0)) OR typeof(OLD.\(q($0)))<>typeof(NEW.\(q($0)))" }.joined(separator: " OR ")
            try db.execute(sql: """
                CREATE TEMP TRIGGER \(prefix)_bu\(i) BEFORE UPDATE ON \(q(table.name)) WHEN \(changed) BEGIN \(keepOld) \(note("OLD")) \(keepExisting) \(note("NEW")) END;
                CREATE TEMP TRIGGER \(prefix)_bd\(i) BEFORE DELETE ON \(q(table.name)) BEGIN \(keepOld) \(note("OLD")) END;
                CREATE TEMP TRIGGER \(prefix)_bi\(i) BEFORE INSERT ON \(q(table.name)) BEGIN \(keepExisting) \(note("NEW")) END;
                CREATE TEMP TRIGGER \(prefix)_ai\(i) AFTER INSERT ON \(q(table.name)) BEGIN \(note("NEW")) END;
                """)
        }
    }
    func changes(_ db: Database) throws -> [PeopleVoiceActionState.Change] {
        var before: [PeopleVoiceActionState.Record] = [], after: [PeopleVoiceActionState.Record] = []
        for (i, table) in tables.enumerated() {
            func records(_ sql: String) throws -> [PeopleVoiceActionState.Record] {
                try Row.fetchAll(db, sql: sql).map { .init(table: table.name, keys: table.keys, columns: table.columns, values: $0.databaseValues.map(PeopleVoiceActionState.Value.init)) }
            }
            let keys = table.keys.map(Self.quote).joined(separator: ",")
            before += try records("SELECT * FROM \(prefix)_old\(i) ORDER BY \(keys)")
            let predicate = zip(table.keys, table.keys.indices).map { "t.\(Self.quote($0)) IS k.k\($1)" }.joined(separator: " AND ")
            after += try records("SELECT \(table.columns.map { "t.\(Self.quote($0))" }.joined(separator: ",")) FROM \(Self.quote(table.name)) t WHERE EXISTS(SELECT 1 FROM \(prefix)_key\(i) k WHERE \(predicate)) ORDER BY \(keys)")
        }
        return PeopleVoiceActionState(rows: before).changes(to: .init(rows: after))
    }
    func drop(_ db: Database) throws {
        for i in tables.indices {
            for kind in ["bu", "bd", "bi", "ai"] { try db.execute(sql: "DROP TRIGGER IF EXISTS temp.\(prefix)_\(kind)\(i)") }
            try db.execute(sql: "DROP TABLE IF EXISTS temp.\(prefix)_old\(i); DROP TABLE IF EXISTS temp.\(prefix)_key\(i)")
        }
    }
}

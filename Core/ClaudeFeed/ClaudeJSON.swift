import Foundation
import GRDB

/// Keeps patch omission distinct from an explicit JSON null.
enum ClaudeJSON: Codable, Equatable {
    case null, string(String), number(Double), bool(Bool), array([ClaudeJSON]), object([String:ClaudeJSON])
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([ClaudeJSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String:ClaudeJSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var string: String? { if case .string(let v) = self { return v }; return nil }
    var strings: [String]? { if case .array(let v) = self, v.allSatisfy({ $0.string != nil }) { return v.compactMap(\.string) }; return nil }
    var displayText: String {
        switch self {
        case .string(let v): return v
        case .array(let v): return v.map(\.displayText).joined(separator:"\n")
        case .object(let v): return v.sorted { $0.key < $1.key }.map { $0.key+": "+$0.value.displayText }.joined(separator:"\n")
        case .null: return ""
        case .number(let v): return String(v)
        case .bool(let v): return String(v)
        }
    }
    var sql: DatabaseValue {
        switch self {
        case .null: return .null
        case .string(let v): return v.databaseValue
        case .number(let v): return v.databaseValue
        case .bool(let v): return v.databaseValue
        default: return String(decoding:(try? JSONEncoder().encode(self)) ?? Data(),as:UTF8.self).databaseValue
        }
    }
    init(_ value: DatabaseValue) throws {
        switch value.storage {
        case .null: self = .null
        case .int64(let v): self = .number(Double(v))
        case .double(let v): self = .number(v)
        case .string(let v): self = .string(v)
        case .blob: throw ClaudeFeedRejection(reason:"This value cannot be edited by Claude.")
        }
    }
}

struct ClaudeSQL: Codable {
    let sql: String
    let values: [ClaudeJSON]
    func run(_ db: Database) throws { try db.execute(sql:sql,arguments:StatementArguments(values.map(\.sql))) }
}
struct ClaudeEditUndo: Codable {
    var statements: [ClaudeSQL] = []
    var conversationID: Int64?
    var day: String?
    var externalID: String?
    var externalKind: String?
    var audio: [ClaudeAudioEvidence]?
    var recapTitleChanged: Bool?
    var topicAfter: [Int64]?
    var ownerChangedDuringExternalApply: Bool?
    var fieldwise: Bool?
    var snapshots: [ClaudeUndoSnapshot]?
    var externalRemovalPending: Bool?
    /// PRF1 slice 5: a profile correction's exact Undo, the same receipt the person page's toast keeps.
    var profile: ProfileStore.Receipt?
    mutating func save(_ db: Database, table: String, filter: String, values: [ClaudeJSON], clear: Bool = false) throws {
        let rows = try Row.fetchAll(db,sql:"SELECT * FROM \(table) WHERE \(filter)",arguments:StatementArguments(values.map(\.sql)))
        if clear || rows.isEmpty { statements.append(ClaudeSQL(sql:"DELETE FROM \(table) WHERE \(filter)",values:values)) }
        for row in rows {
            let names = Array(row.columnNames)
            let keys = ["conversation_thread":["conversation_id","thread_id"], "conversation_person":["conversation_id","person_id"], "item_source":["item_id","segment_id","start_time"], "transcription_progress":["segment_id"]]
            let key = names.contains("id") ? ["id"] : keys[table] ?? [names[0]]
            let update = names.filter { !key.contains($0) }.map { "\($0)=excluded.\($0)" }.joined(separator:",")
            statements.append(ClaudeSQL(sql:"INSERT INTO \(table)(\(names.joined(separator:","))) VALUES(\(names.map { _ in "?" }.joined(separator:","))) ON CONFLICT(\(key.joined(separator:","))) DO UPDATE SET \(update)",values:try names.map { try ClaudeJSON(row[$0] as DatabaseValue) }))
        }
    }
}

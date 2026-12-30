import Foundation
import GRDB

extension AskStore {
    /// Full-row fingerprint includes the blob, spec, dates, dependencies and citations.
    /// Undo never replaces a newer owner edit.
    func fileFingerprint(_ db: Database, uid: String) throws -> String? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM made_item WHERE uid=?", arguments: [uid]) else { return nil }
        let id: Int64 = row["id"]
        var bytes = Data()
        for (table, filter, args) in [("made_item", "id=?", [id]), ("made_item_source", "made_item_id=?", [id]), ("made_item_input", "made_item_id=?", [id])] {
            for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table) WHERE \(filter) ORDER BY rowid", arguments: StatementArguments(args)) {
                // Length-prefix every value: text and blob boundaries must not collide.
                for value in row.databaseValues {
                    let data: Data
                    switch value.storage {
                    case .null: data = Data("null".utf8)
                    case .int64(let n): data = Data("i\(n)".utf8)
                    case .double(let n): data = Data("d\(n)".utf8)
                    case .string(let text): data = Data("s".utf8) + Data(text.utf8)
                    case .blob(let blob): data = Data("b".utf8) + blob
                    }
                    bytes.append(Data("\(data.count):".utf8)); bytes.append(data)
                }
            }
        }
        return AskLocalActions.hash(bytes)
    }
    func retainFile(_ db: Database, uid: String, until: Int64) throws {
        guard try madeItem(db, uid: uid) != nil else { throw StoreError.notFound }
        try db.execute(sql: "UPDATE made_item SET retained_until=? WHERE uid=? AND retained_until IS NULL", arguments: [until, uid])
    }
    func restoreRetainedFile(_ db: Database, uid: String) throws {
        guard try Bool.fetchOne(db, sql: "SELECT 1 FROM made_item WHERE uid=? AND retained_until IS NOT NULL", arguments: [uid]) == true else { throw StoreError.notFound }
        try db.execute(sql: "UPDATE made_item SET retained_until=NULL WHERE uid=?", arguments: [uid])
    }
    func restoreFileName(_ db: Database, uid: String, title: String, renamedAt: Int64?) throws {
        guard let item = try madeItem(db, uid: uid) else { throw StoreError.notFound }
        try db.execute(sql: "UPDATE made_item SET title=?,renamed_at=? WHERE uid=?", arguments: [title, renamedAt, uid])
        try localFileJournal(db, kind: "made-rename", uid: uid, sources: item.sources, title: title)
    }
    private func localFileJournal(_ db: Database, kind: String, uid: String, sources: [Source], title: String? = nil) throws {
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        var payload: [String: Any] = ["made_uid": uid, "sources": sources.map { ["segment_uid": $0.segmentUID, "start_time": $0.startTime, "end_time": $0.endTime] }]
        if let title { payload["title"] = title }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES(?,?,?,?,?)", arguments: [UUID().uuidString.lowercased(), kind, at, json, at])
    }
    /// Retained rows keep their files out of the sweep's purge list until undo expires.
    func expireRetainedFiles(at: Int64) throws {
        // VT1: Ask's reload runs this on the main actor. Look first, so it never waits for the writer
        // (a voice edit holds it for its whole run) when nothing has expired.
        guard try database.queue.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM made_item WHERE retained_until<=?)", arguments: [at]) }) == true else { return }
        try database.queue.write { db in
            for uid in try String.fetchAll(db, sql: "SELECT uid FROM made_item WHERE retained_until<=?", arguments: [at]) {
                try delete(db, uid: uid)
            }
        }
    }
}

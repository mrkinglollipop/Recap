import Foundation
import GRDB

extension ImportStore {
    /// Fingerprint only imported content, not the conversation builder's derived indexes.
    func placementFingerprint(_ db: Database, uid: String) throws -> String? {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM outside_import WHERE uid=? AND state='ready'", arguments: [uid]) else { return nil }
        var parts: [String] = []
        for (table, filter) in [("outside_import", "id=?"), ("segment", "import_id=?"), ("transcript_chunk", "segment_id IN (SELECT id FROM segment WHERE import_id=?)")] {
            parts += try Row.fetchAll(db, sql: "SELECT * FROM \(table) WHERE \(filter) ORDER BY rowid", arguments: [id]).map(\.description)
        }
        // Imported audio stays in its domain folder. Include bytes, so undo refuses a changed recording.
        let folder = repository.root.appendingPathComponent("audio/external").appendingPathComponent(uid)
        if FileManager.default.fileExists(atPath: folder.path) {
            for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                parts.append(url.lastPathComponent + ":" + (try AskLocalActions.hash(Data(contentsOf: url))))
            }
        }
        return AskLocalActions.hash(Data(parts.joined(separator: "\n").utf8))
    }
    func undoPlacement(uid: String, fingerprint: String?, temporaryRoot: URL, receipt: (Database) throws -> Void) throws {
        guard let id = try repository.database.queue.read({ try Int64.fetchOne($0, sql: "SELECT id FROM outside_import WHERE uid=?", arguments: [uid]) }) else { throw AskRecapError.reason("This import vanished. Nothing changed.") }
        try OutsideAudioPlacement(repository: repository, temporaryRoot: temporaryRoot).delete(id: id, prepareRows: { db in
            guard let fingerprint, try placementFingerprint(db, uid: uid) == fingerprint else { throw AskRecapError.reason("This import changed. Undo refused; your newer changes were kept.") }
            try receipt(db)
        })
    }
    /// The owner's tap in Imports, the screen the Ask scope routes processing to: the placement joins
    /// the ordinary pipeline. Audio enters transcription; text's ordinary `added` change queues its recap.
    func startProcessing(id: Int64) throws {
        try repository.database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM outside_import WHERE id=? AND state='ready' AND local_only=1", arguments: [id]) == true else { return }
            try db.execute(sql: "UPDATE outside_import SET local_only=0 WHERE id=?", arguments: [id])
            // Text's conversation already closed with no job; the builder queues its recap from this change.
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) SELECT id,'added',CAST(ROUND(start_time*1000) AS INTEGER),CAST(ROUND(end_time*1000) AS INTEGER),? FROM segment WHERE import_id=? AND kind='text'", arguments: [Int64(Date().timeIntervalSince1970 * 1000), id])
        }
    }
}

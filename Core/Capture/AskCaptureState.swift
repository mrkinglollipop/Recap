import Foundation
import GRDB

/// Local pendant bookmarks use the same rows as capture; these methods never contact the pendant.
struct CaptureBookmarkStore {
    struct Mark: Codable, Equatable {
        var id: Int64
        var segment: Int64?
        var time: Double
        var label: String
    }
    static func read(_ db: Database, id: Int64) throws -> Mark? {
        try Row.fetchOne(db, sql: "SELECT * FROM bookmark WHERE id=?", arguments: [id]).map {
            Mark(id: $0["id"], segment: $0["segment_id"], time: $0["time"], label: $0["label"])
        }
    }
    @discardableResult static func add(_ db: Database, at milliseconds: UInt64, label: String) throws -> Mark {
        try db.execute(sql: "INSERT INTO bookmark(time,label) VALUES(?,?)", arguments: [Double(milliseconds) / 1000, label])
        return try read(db, id: db.lastInsertedRowID)!
    }
    static func remove(_ db: Database, mark: Mark) throws {
        RecapDatabase.checkpointAfterCommit(db)
        guard try read(db, id: mark.id) == mark else { throw AskRecapError.reason("The bookmark changed. Ask again.") }
        try db.execute(sql: "DELETE FROM bookmark WHERE id=?", arguments: [mark.id])
    }
    static func restore(_ db: Database, mark: Mark) throws {
        guard try read(db, id: mark.id) == nil else { throw AskRecapError.reason("The bookmark changed. Ask again.") }
        try db.execute(sql: "INSERT INTO bookmark(id,segment_id,time,label) VALUES(?,?,?,?)", arguments: [mark.id, mark.segment, mark.time, mark.label])
    }
}


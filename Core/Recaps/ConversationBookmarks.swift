import Foundation
import GRDB

/// Conversation bookmarks are independent of the pendant's audio-point bookmark table.
enum ConversationBookmarks {
    // Both clocks are wall time: bookmark.time is seconds, conversation spans are milliseconds.
    static let pendantSQL = """
        (c.import_id IS NULL AND EXISTS(SELECT 1 FROM bookmark b
          WHERE b.time*1000>=c.start_time AND b.time*1000<=c.end_time
          AND (b.segment_id IS NULL OR EXISTS(SELECT 1 FROM segment bs
            WHERE bs.id=b.segment_id AND bs.import_id IS NULL
              AND bs.start_time*1000<=c.end_time AND COALESCE(bs.end_time*1000,c.end_time)>=c.start_time))))
        """
    static let effectiveSQL = "COALESCE(c.bookmark_override, \(pendantSQL))"

    static func set(_ value: Bool, conversation id: Int64, database: RecapDatabase) throws {
        try database.queue.write { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) == 1 else {
                throw ConversationOperations.OperationError.missingConversation
            }
            try db.execute(sql: "UPDATE conversation SET bookmark_override=? WHERE id=? AND bookmark_override IS NOT ?", arguments: [value, id, value])
        }
    }
}

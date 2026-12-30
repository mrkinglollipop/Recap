import Foundation
import GRDB

enum ReminderRecapLink {
    struct Target {
        let conversation: ConversationEntity
        let anchor: RollupStore.Anchor?
    }
    static func target(url: URL, database: RecapDatabase) throws -> Target? {
        guard let uid = RemindersHandoff.itemUID(in: url) else { return nil }
        let source: (Int64, RollupStore.Anchor?)? = try database.queue.read { db in
            // Current item first; retained handoff anchors also survive ordinary re-extraction.
            if let row = try Row.fetchOne(db, sql: """
                SELECT i.conversation_id,s.segment_id,s.start_time,s.end_time FROM item i
                LEFT JOIN item_source s ON s.item_id=i.id WHERE i.uid=? ORDER BY s.start_time LIMIT 1
                """, arguments: [uid]) {
                let segment: Int64? = row["segment_id"]
                return (row["conversation_id"], segment.map { RollupStore.Anchor(segmentID: $0, startTime: row["start_time"], endTime: row["end_time"]) })
            }
            guard let row = try Row.fetchOne(db, sql: """
                SELECT c.id,s.segment_id,s.start_time,s.end_time FROM handoff h
                JOIN handoff_source s ON s.handoff_id=h.id JOIN segment seg ON seg.id=s.segment_id
                JOIN conversation c ON c.import_id IS seg.import_id AND c.start_time<s.end_time AND c.end_time>s.start_time
                WHERE h.item_uid=? AND h.destination='reminders' AND c.state!='merged'
                ORDER BY s.start_time,c.start_time LIMIT 1
                """, arguments: [uid]) else { return nil }
            return (row["id"], RollupStore.Anchor(segmentID: row["segment_id"], startTime: row["start_time"], endTime: row["end_time"]))
        }
        guard let source, let entity = try SiriEntityStore(database: database).conversations(identifiers: [String(source.0)]).first else { return nil }
        return Target(conversation: entity, anchor: source.1)
    }
    @MainActor @discardableResult static func open(_ url: URL) -> Bool {
        guard RemindersHandoff.itemUID(in: url) != nil else { return false }
        Task {
            let value = await Task.detached {
                guard let storage = try? RecapStorage.shared.get() else { return nil as Target? }
                return try? target(url: url, database: storage.database)
            }.value
            if let value { SiriOpening.shared.open(.conversation(value.conversation), at: value.anchor) }
        }
        return true
    }
}

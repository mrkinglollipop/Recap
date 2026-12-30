import Foundation
import GRDB

/// Arrival-clock evidence, separate from packet-id loss and disconnected time.
struct MicSleepSpan: Equatable {
    let id: String
    let start: UInt64
    var end: UInt64?
    var observedUntil: UInt64

    func milliseconds(from lower: UInt64, to upper: UInt64) -> UInt64 {
        let a = max(start, lower), b = min(end ?? observedUntil, upper)
        return b > a ? b - a : 0
    }
}

enum MicSleepStore {
    static let schema = """
        CREATE TABLE mic1_sleep_span (
          id TEXT PRIMARY KEY NOT NULL,
          start_ms INTEGER NOT NULL,
          end_ms INTEGER,
          observed_until_ms INTEGER NOT NULL,
          CHECK(observed_until_ms >= start_ms),
          CHECK(end_ms IS NULL OR end_ms >= start_ms));
        CREATE INDEX mic1_sleep_time ON mic1_sleep_span(start_ms);
        """

    static func save(_ span: MicSleepSpan, database: RecapDatabase) throws {
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO mic1_sleep_span(id,start_ms,end_ms,observed_until_ms) VALUES(?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET end_ms=excluded.end_ms, observed_until_ms=excluded.observed_until_ms
                """, arguments: [span.id, Int64(clamping: span.start), span.end.map { Int64(clamping: $0) }, Int64(clamping: span.observedUntil)])
        }
    }

    static func spans(database: RecapDatabase, from lower: UInt64, to upper: UInt64) throws -> [MicSleepSpan] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM mic1_sleep_span WHERE start_ms < ? AND coalesce(end_ms,observed_until_ms) > ? ORDER BY start_ms
                """, arguments: [Int64(clamping: upper), Int64(clamping: lower)]).map {
                let end: Int64? = $0["end_ms"]
                return MicSleepSpan(id: $0["id"], start: UInt64($0["start_ms"] as Int64),
                                    end: end.map(UInt64.init), observedUntil: UInt64($0["observed_until_ms"] as Int64))
            }
        }
    }
}

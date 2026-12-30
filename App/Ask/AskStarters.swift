import Foundation
import GRDB

/// Audit F4: Ask offers up to three questions before anything is typed, based on available data.
/// Each runs on tap. None shows when there is nothing to answer from.
enum AskStarters {
    static func questions(_ db: Database, now: Date, timeZone: TimeZone) throws -> [String] {
        let today = DayLine.dayKey(for: now, timeZone: timeZone)
        let weekStart = DayLine.dayKey(daysBefore: 6, of: now, timeZone: timeZone)
        func talked(since day: String) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE state!='merged' AND ambient=0 AND day>=?)",
                              arguments: [day]) ?? false
        }
        var result: [String] = []
        if try !DayCommitments.said(db, today: today, timeZone: timeZone).isEmpty { result.append("What did I commit to today?") }
        if try talked(since: today) { result.append("Catch me up on today") }
        if try talked(since: weekStart) { result.append("What happened this week?") }
        return result
    }
}

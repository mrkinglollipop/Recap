import XCTest
import GRDB
@testable import Recap

/// Recent Activity must show ordinary Claude use, not only switches and failures.
final class ClaudeRecentActivityTests: XCTestCase {
    @MainActor func testRecentActivityCountsTodaysClaudeRequestsWithoutAnyNotice() throws {
        let database = try RecapDatabase(path: ":memory:"), defaults = try AccountSettings(database: database)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let now = calendar.date(bySettingHour: 13, minute: 30, second: 0, of: Date())!
        let day = ClaudeSettings.dayBounds(now, calendar: calendar)
        let morning = day.start + 9 * 3_600_000, yesterday = day.start - 3_600_000
        try database.queue.write { db in
            let insert = "INSERT INTO ask_attempt(provider,model,started_at,ended_at,outcome,account_id,paid_provider,purpose) VALUES('anthropic','m',?,?,'ok',?,?,?)"
            try db.execute(sql: insert, arguments: [morning, morning + 1, "a", "anthropic", "ask"])
            try db.execute(sql: insert, arguments: [morning + 5, morning + 6, "a", "anthropic", "ask"])
            try db.execute(sql: insert, arguments: [morning + 9, morning + 10, "b", "anthropic", "key_test"])
            try db.execute(sql: insert, arguments: [yesterday, yesterday + 1, "a", "anthropic", "ask"])     // yesterday: left out
            try db.execute(sql: insert, arguments: [morning, morning + 1, nil, "openrouter", "ask"])       // not Claude: left out
        }
        let settings = ClaudeSettings(defaults: defaults, keys: ClaudeFixtureKeys(), database: { database }, now: { now })
        XCTAssertTrue(settings.todayActivity.isEmpty, "No switch or failure was logged")
        XCTAssertEqual(settings.todayUsage, [.init(kind: "Ask", account: "a", count: 2), .init(kind: "Key checks", account: "b", count: 1)])
    }

    func testDayBoundsFollowTheLocalDayNotUTC() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!
        // 9 PM Eastern on Nov 17 is already Nov 18 in UTC; it still belongs to the Eastern Nov 17.
        let evening = ISO8601DateFormatter().date(from: "2026-11-18T02:00:00Z")!
        let day = ClaudeSettings.dayBounds(evening, calendar: calendar)
        XCTAssertEqual(day.start, Int64(ISO8601DateFormatter().date(from: "2026-11-17T05:00:00Z")!.timeIntervalSince1970 * 1000))
        XCTAssertEqual(day.end, Int64(ISO8601DateFormatter().date(from: "2026-11-18T05:00:00Z")!.timeIntervalSince1970 * 1000))
    }
}

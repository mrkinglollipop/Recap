import XCTest
import GRDB
@testable import Recap

/// Audit F4: the first questions Ask offers come from what is there, and none show on an empty library.
final class AskStartersTests: XCTestCase {
    func testStartersFollowTheLibrary() throws {
        let db = try RecapDatabase(path: ":memory:")
        let zone = TimeZone(identifier: "America/New_York")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func starters() throws -> [String] { try db.queue.read { try AskStarters.questions($0, now: now, timeZone: zone) } }
        XCTAssertEqual(try starters(), [])
        let threeDaysAgo = DayLine.dayKey(daysBefore: 3, of: now, timeZone: zone)
        try db.queue.write { try $0.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,?,'closed')", arguments: [threeDaysAgo]) }
        XCTAssertEqual(try starters(), ["What happened this week?"])
        let today = DayLine.dayKey(for: now, timeZone: zone)
        try db.queue.write { try $0.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(3,4,?,'closed')", arguments: [today]) }
        XCTAssertEqual(try starters(), ["Catch me up on today", "What happened this week?"])
    }
}

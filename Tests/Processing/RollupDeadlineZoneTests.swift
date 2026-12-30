import XCTest
import GRDB
@testable import Recap

/// A day's pending summary deadline is local 21:00 in the zone the phone is in now (R50), so an edit after a trip moves it;
/// a deadline that has already passed is kept, so an edit never pushes a due write back.
final class RollupDeadlineZoneTests: XCTestCase {
    private let day = "2026-12-02"

    private final class Zone { var value: TimeZone; init(_ value: TimeZone) { self.value = value } }
    private func calendar(_ zone: Zone) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = zone.value; return c }
    private func due(_ database: RecapDatabase, _ key: String) throws -> Int64? {
        try database.queue.read { try Int64.fetchOne($0, sql: "SELECT due_at FROM rollup_input WHERE scope_key=?", arguments: [key]) }
    }

    func testAPendingDayDeadlineFollowsTheZoneAfterATrip() throws {
        let database = try RecapDatabase(path: ":memory:")
        let zone = Zone(try XCTUnwrap(TimeZone(identifier: "America/New_York")))
        let store = ProcessingStore(database: database, calendar: self.calendar(zone), now: { 0 })
        try database.queue.write { try store.bumpScopes($0, day: day) }
        let york = try XCTUnwrap(RollupScopes.scopes(day: day, timeZone: zone.value)).dayDue
        XCTAssertEqual(try due(database, day), york)

        zone.value = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        try database.queue.write { try store.bumpScopes($0, day: day) }
        let london = try XCTUnwrap(RollupScopes.scopes(day: day, timeZone: zone.value)).dayDue
        XCTAssertNotEqual(london, york)
        XCTAssertEqual(try due(database, day), london, "21:00 London, not five hours late")
    }

    func testAPassedDeadlineIsNotPushedBack() throws {
        let database = try RecapDatabase(path: ":memory:")
        let zone = Zone(try XCTUnwrap(TimeZone(identifier: "Europe/London")))
        let store = ProcessingStore(database: database, calendar: self.calendar(zone), now: { 4_000_000_000_000 })
        try database.queue.write { try store.bumpScopes($0, day: day) }
        let london = try XCTUnwrap(RollupScopes.scopes(day: day, timeZone: zone.value)).dayDue
        XCTAssertLessThan(london, 4_000_000_000_000)
        zone.value = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        try database.queue.write { try store.bumpScopes($0, day: day) }
        XCTAssertEqual(try due(database, day), london, "a deadline that has passed stays put")
    }
}

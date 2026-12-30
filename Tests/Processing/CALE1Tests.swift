import XCTest
import GRDB
@testable import Recap

/// CALE1: calendar times hint at a conversation's end rather than cutting it directly.
/// Moving or deleting an event after its recap closed changes only the link.
final class CALE1Tests: XCTestCase {
    private var h14: Int64 { t0 - 120_000 }
    private func at(_ minutes: Double) -> Int64 { h14 + Int64(minutes * 60_000) }

    override func tearDown() { UpgradeAim.current = .unknown; super.tearDown() }

    /// Lines of 8 s every 10 s from `from` while they end by `to`: talk with no pause of 30 s or more.
    private func talk(_ f: QueueFixture, _ from: Int64, _ to: Int64, _ label: String = "Instructor: shape the clay") throws {
        var start = from
        while start + 8_000 <= to { try f.chunk("\(label) \(start)", start, start + 8_000); start += 10_000 }
    }
    private func store(_ f: QueueFixture, _ records: [ConversationHints.CalendarRecord]) throws {
        try f.write { db in
            if try ConversationHints.storeCalendar(db, records, from: at(-24 * 60), to: at(24 * 60)) {
                try ConversationHints.relink(db, from: at(-24 * 60), to: at(24 * 60))
            }
        }
    }
    private func potteryClass(_ start: Int64, _ end: Int64) -> ConversationHints.CalendarRecord {
        ConversationHints.CalendarRecord(id: "pottery", occurrence: at(0), title: "Pottery class", start: start, end: end, others: 1, attendees: ["Nora Morgan"])
    }
    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state,calendar_event_id FROM conversation WHERE state!='merged' AND import_id IS NULL ORDER BY start_time")
    }
    private func settling(_ f: QueueFixture) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none }
        return ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings }, tuning: .init(brief: nil, settle: settle))
    }

    /// The class is booked from minute 0 to 60. It runs 15 min over, with a 35 s pause 3 min after the
    /// booked end, then a 90 s break before the chatter that follows.
    private func classThatRunsOver(_ f: QueueFixture) throws {
        try talk(f, at(0), at(63))
        try talk(f, at(63) + 35_000, at(75))
        try talk(f, at(76.5), at(90), "Me: I liked the blue glaze")
    }

    func testAClassThatRunsFifteenMinutesOverEndsAtItsRealBreak() throws {
        let f = try QueueFixture()
        try store(f, [potteryClass(at(0), at(60))])
        try classThatRunsOver(f)
        try f.builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["start_time"] as Int64 }, [at(0), at(76.5)],
                       "Not cut at the short pause just after the booked end; cut at the 90 s break 15 min later")
        let event: Int64 = try XCTUnwrap(try f.rows("SELECT id FROM calendar_event").first?["id"])
        XCTAssertEqual(rows.map { $0["calendar_event_id"] as Int64? }, [event, nil], "The whole class keeps the event; the chatter after the break does not")
    }

    func testWithTheSettleRuleTheOverrunIsStillOneRecap() throws {
        let f = try QueueFixture(), builder = settling(f)
        try store(f, [potteryClass(at(0), at(60))])
        try classThatRunsOver(f)
        f.now = at(90) + 3_600_000
        try builder.drain()
        XCTAssertEqual(try live(f).map { $0["start_time"] as Int64 }, [at(0), at(76.5)])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 2, "One recap each, no extra call")
    }

    /// Bugbot on #679: a long lull just before the booked end must not cut a talk that then runs on
    /// past it; the break after the end wins.
    func testALullJustBeforeTheEndDoesNotBeatTheBreakAfterAnOverrun() throws {
        let f = try QueueFixture()
        try store(f, [potteryClass(at(0), at(60))])
        try talk(f, at(0), at(55))
        try talk(f, at(58), at(75)) // a 3 min lull ending 2 min before the booked end, then 15 min over
        try talk(f, at(76.5), at(90), "Me: I liked the blue glaze")
        try f.builder.drain()
        XCTAssertEqual(try live(f).map { $0["start_time"] as Int64 }, [at(0), at(76.5)])
    }

    func testStrengthFadesFasterInsideTheEventThanPastIt() {
        let edge = at(60)
        // The same 60 s pause, 5 min from the booked end: before it (inside the event) and after it.
        let inside = ConversationHints.edgeWeight(pause: 60_000, lo: at(54), hi: at(55), edge: edge, isEnd: true)
        let past = ConversationHints.edgeWeight(pause: 60_000, lo: at(65), hi: at(66), edge: edge, isEnd: true)
        XCTAssertLessThan(inside, past, "A lull before the booked end is more likely part of the event")
        XCTAssertEqual(ConversationHints.edgeWeight(pause: 60_000, lo: at(59), hi: at(61), edge: edge, isEnd: true), 60_000,
                       "A pause across the edge counts in full")
    }

    func testAMeetingThatEndsJustAfterItsBookedEndIsNotCutAtAnEarlierLull() throws {
        let f = try QueueFixture()
        try store(f, [potteryClass(at(0), at(60))])
        try talk(f, at(0), at(55))
        try talk(f, at(55) + 40_000, at(61)) // the talk simply stops a minute after the booked end
        try f.builder.drain()
        XCTAssertEqual(try live(f).count, 1, "The stretch's own end is nearer than the 40 s lull: nothing to cut")
    }

    // MARK: - Events changed or deleted after the recap closed

    private func closedClass(_ f: QueueFixture) throws -> [Int64] {
        let builder = settling(f)
        try store(f, [potteryClass(at(0), at(60))])
        try classThatRunsOver(f)
        f.now = at(90) + 3_600_000
        try builder.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["state"] as String }, ["closed", "closed"])
        return rows.map { $0["id"] as Int64 }
    }

    func testAnEventMovedAwayLaterDropsTheLinkButKeepsTheRecap() throws {
        let f = try QueueFixture()
        let ids = try closedClass(f)
        try store(f, [potteryClass(at(24 * 60 - 120), at(24 * 60 - 60))]) // moved to tomorrow
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["id"] as Int64 }, ids, "Same recaps, same boundaries")
        XCTAssertEqual(rows.map { $0["calendar_event_id"] as Int64? }, [nil, nil], "No recap points at a meeting it no longer overlaps")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 2, "Nothing is rewritten")
    }

    func testAnEventRetimedButStillOverlappingKeepsTheLink() throws {
        let f = try QueueFixture()
        let ids = try closedClass(f)
        try store(f, [potteryClass(at(10), at(70))])
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["id"] as Int64 }, ids)
        XCTAssertNotNil(rows.first?["calendar_event_id"] as Int64?)
    }

    func testADeletedEventDropsTheLinkButKeepsTheRecap() throws {
        let f = try QueueFixture()
        let ids = try closedClass(f)
        try store(f, [])
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["id"] as Int64 }, ids)
        XCTAssertEqual(rows.map { $0["calendar_event_id"] as Int64? }, [nil, nil])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 2)
    }

    func testAnEventAddedAfterTheRecapClosedLinksItWithoutRegrouping() throws {
        let f = try QueueFixture(), builder = settling(f)
        try classThatRunsOver(f)
        f.now = at(90) + 3_600_000
        try builder.drain()
        let ids = try live(f).map { $0["id"] as Int64 }
        try store(f, [potteryClass(at(0), at(60))])
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["id"] as Int64 }, ids, "No regrouping of closed recaps")
        XCTAssertNotNil(rows.first?["calendar_event_id"] as Int64?, "It gets its meeting")
    }
}

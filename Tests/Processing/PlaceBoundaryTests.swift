import XCTest
import GRDB
@testable import Recap

/// R36: long conversations need working place cues when speech never pauses for three minutes. The cue reads
/// `boundary_place_observation`, not an unwritten table. Timestamped fixtures; no provider or network.
final class PlaceBoundaryTests: XCTestCase {
    /// A builder with the settle rule on, as in the app (the test host's default leaves it off).
    private func settling(_ f: QueueFixture, coverage: @escaping () -> Int64? = { nil }) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none }
        return ConversationBuilder(store: f.store, coverage: { _ in coverage() }, now: { f.now }, settings: { f.settings },
                                   tuning: .init(brief: nil, settle: settle))
    }
    /// Talk that never pauses 3 min: a 20 s line every minute.
    private func talk(_ f: QueueFixture, from start: Int64, minutes: Int) throws {
        for k in 0..<minutes {
            let at = start + Int64(k) * 60_000
            try f.chunk("Me: and then the next thing, number \(k)", at, at + 20_000)
        }
    }
    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' ORDER BY start_time")
    }
    private func cuts(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT at_time,reason,origin,undone_at FROM conversation_adjustment WHERE kind='split' ORDER BY id")
    }

    func testLateSpeechFollowsPlaceCutWithoutRewritingThePublishedRecap() throws {
        let f = try QueueFixture(), b = settling(f)
        try talk(f, from: t0, minutes: 10)
        f.now = t0 + 21 * 60_000
        try b.drain()
        let id: Int64 = try XCTUnwrap(live(f).first)["id"]
        try f.extract(id, extraction(title: "Original recap", items: []))
        let original = try f.store.summary(scope: "conversation", key: String(id))

        let departure = t0 + 30 * 60_000
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40)
        try f.place(.visitDeparture, departure, lat: 40)
        try f.place(.visitArrival, departure + 300_000, lat: 40.01)
        try talk(f, from: t0 + 10 * 60_000, minutes: 50)
        f.now = t0 + 3_600_000
        try b.drain()

        let cards = try live(f)
        XCTAssertEqual(cards.map { $0["start_time"] as Int64 }, [t0, departure])
        XCTAssertEqual(cards.map { $0["state"] as String }, ["closed", "open"])
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id))?.body, original?.body)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 1)
        f.now += 11 * 60_000
        try b.drain()
        XCTAssertEqual(try f.rows("SELECT reason FROM job WHERE kind='extract' ORDER BY id").map { $0["reason"] as String }, ["new", "new"])
    }

    /// Catches the dead place cue: an hour of talk across a five-minute drive from home to a restaurant (iOS visits)
    /// is cut once, at the first line after leaving, and the part at home settles 3 min after its last line while the
    /// talk at the restaurant goes on.
    func testMovingWhileTalkingCutsOnceAndThePartBeforeSettles() throws {
        let f = try QueueFixture(), b = settling(f)
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_800_000, lat: 40.0)
        try f.place(.visitArrival, t0 + 2_100_000, lat: 40.01)
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        let recorded = try cuts(f)
        XCTAssertEqual(recorded.map { $0["at_time"] as Int64 }, [t0 + 1_800_000], "one move, one cut, at the line after leaving")
        XCTAssertEqual(recorded.first?["reason"] as String?, PlaceBoundary.reason)
        XCTAssertEqual(recorded.first?["origin"] as String?, "signal", "reversible: the owner's Combine and Undo win")
        let rows = try live(f)
        XCTAssertEqual(rows.map { [$0["start_time"] as Int64, $0["end_time"] as Int64] }, [[t0, t0 + 1_760_000], [t0 + 1_800_000, t0 + 3_560_000]])
        XCTAssertEqual(rows.map { $0["state"] as String }, ["closed", "open"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 1)

        try settling(f).drain()
        XCTAssertEqual(try cuts(f).count, 1, "a relaunch reads the same evidence and adds nothing")
        let joinable = try f.database.queue.read { ConversationOperations.joinable($0, after: t0 + 1_760_000, before: t0 + 1_800_000) }
        XCTAssertFalse(joinable, "the model's continues_previous never joins back across a place cut")
    }

    /// Catches one move becoming three conversations: a line transcribed late lands in a pause between leaving and
    /// the cut, which would make it the first pause after leaving; the move already has its cut, so nothing is added.
    func testLateLineNeverAddsASecondCutForTheSameMove() throws {
        let f = try QueueFixture(), b = settling(f, coverage: { t0 })
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_810_000, lat: 40.0)    // during the line at 30:00 to 30:20
        try f.place(.visitArrival, t0 + 2_100_000, lat: 40.01)
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [t0 + 1_860_000])
        try f.chunk("Me: one more thing before we go", t0 + 1_855_000, t0 + 1_858_000)
        try b.drain()
        XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [t0 + 1_860_000])
        XCTAssertEqual(try live(f).count, 2)
    }

    /// Catches a goodbye said walking out waiting the full 10 min: the owner left home during the talk's last line,
    /// so no line follows to cut at, and the talk settles 3 min after that line like any other departure.
    func testLeavingDuringTheLastLineSettlesAfterThreeMinutes() throws {
        let f = try QueueFixture(), b = settling(f)
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_750_000, lat: 40.0)    // during the last line, 29:00 to 29:20
        try f.place(.visitArrival, t0 + 1_980_000, lat: 40.01)
        try talk(f, from: t0, minutes: 30)
        try f.chunk("Them: right", t0 + 1_752_000, t0 + 1_755_000)    // overlaps it, starts after leaving, ends first
        f.now = t0 + 1_760_000 + 170_000
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["open"], "under 3 min after the last line")
        f.now = t0 + 1_760_000 + 180_000
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed"])
        XCTAssertEqual(try cuts(f).count, 0, "no line after leaving: nothing to cut")
    }

    /// Catches a last line longer than 10 min hiding the departure: the owner left home during a 12 min last line,
    /// which began before the 10 min up to its end, and the talk still settles 3 min after it.
    func testLeavingDuringALongLastLineSettlesAfterThreeMinutes() throws {
        let f = try QueueFixture(), b = settling(f)
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_800_000, lat: 40.0)    // during the last line, 20:00 to 32:00
        try f.place(.visitArrival, t0 + 2_040_000, lat: 40.01)
        try talk(f, from: t0, minutes: 20)
        try f.chunk("Me: and one long story to finish", t0 + 1_200_000, t0 + 1_920_000)
        f.now = t0 + 1_920_000 + 170_000
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["open"], "under 3 min after the last line")
        f.now = t0 + 1_920_000 + 180_000
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed"])
        XCTAssertEqual(try cuts(f).count, 0, "no line after leaving: nothing to cut")
    }

    /// Catches the cue needing iOS's visits: with significant-change fixes alone, a place counts once the owner has
    /// stayed there 10 min with no newer fix, so the same talk is cut at the first line after leaving home.
    func testFixesAloneShowTheMove() throws {
        let f = try QueueFixture(), b = settling(f)
        try f.place(.fix, t0 - 1_800_000, lat: 40.0)       // home
        try f.place(.fix, t0 + 1_800_000, lat: 40.02)      // 2.2 km out: left home
        try f.place(.fix, t0 + 1_980_000, lat: 40.04)      // three minutes later, and no fix since
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [t0 + 1_800_000])
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"])
    }

    /// Catches cutting talk on the move: significant-change fixes every five minutes, with a 15 min stop for fuel
    /// in the middle, are no move from one stop to another, so an hour of talk stays one conversation.
    func testTalkWhileDrivingNeverSplitsOnPlace() throws {
        let f = try QueueFixture(), b = settling(f, coverage: { t0 })
        for (minute, lat) in [(0, 40.0), (5, 40.03), (10, 40.06), (15, 40.09), (20, 40.12), (35, 40.15), (40, 40.18), (45, 40.21), (50, 40.24)] {
            try f.place(.fix, t0 + Int64(minute) * 60_000, lat: lat)
        }
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        XCTAssertEqual(try cuts(f).count, 0)
        XCTAssertEqual(try live(f).count, 1)
    }

    /// LEAVE1: a talk at a long stop ends when the owner leaves, even if the drive to the next stop takes 20 min.
    func testLeavingALongStayEndsTheTalkEvenOnALongDrive() throws {
        let f = try QueueFixture(), b = settling(f)
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_800_000, lat: 40.0)
        try f.place(.visitArrival, t0 + 3_000_000, lat: 40.1)
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [t0 + 1_800_000], "one cut, at the line after leaving")
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"])
    }

    /// Lingering near a long stop before driving away still ends the talk when the owner finally leaves (#681).
    func testLingerNearALongStayStillEndsTheTalkWhenTheyLeave() throws {
        let f = try QueueFixture(), b = settling(f)
        try f.place(.visitArrival, t0 - 2_400_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_200_000, lat: 40.0)
        try f.place(.visitArrival, t0 + 1_380_000, lat: 40.0005)
        try f.place(.visitDeparture, t0 + 2_100_000, lat: 40.0005)
        try f.place(.visitArrival, t0 + 3_000_000, lat: 40.1)
        try talk(f, from: t0, minutes: 55)
        f.now = t0 + 3_300_000
        try b.drain()
        XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [t0 + 2_100_000], "one cut, where they finally left")
    }

    /// Catches LEAVE1 cutting a trip at a short stop on the way: ten minutes for fuel, then 20 min on to somewhere
    /// else, is no move, so the talk in the car stays one conversation.
    func testShortStopOnALongDriveIsNoMove() throws {
        let f = try QueueFixture(), b = settling(f, coverage: { t0 })
        try f.place(.visitArrival, t0 + 600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_200_000, lat: 40.0)
        try f.place(.visitArrival, t0 + 2_400_000, lat: 40.1)
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        XCTAssertEqual(try cuts(f).count, 0)
        XCTAssertEqual(try live(f).count, 1)
    }

    /// Catches a place cut coming back after the owner undid it: a point already decided is never cut again.
    func testUndoneCutIsNeverMadeAgain() throws {
        let f = try QueueFixture(), b = settling(f, coverage: { t0 })
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 1_800_000, lat: 40.0)
        try f.place(.visitArrival, t0 + 2_100_000, lat: 40.01)
        try talk(f, from: t0, minutes: 60)
        f.now = t0 + 3_600_000
        try b.drain()
        XCTAssertEqual(try live(f).count, 2)
        try f.write { try $0.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE kind='split'", arguments: [f.now]) }
        try f.builder.rebuildAll()
        try b.drain()
        XCTAssertEqual(try live(f).count, 1)
        XCTAssertEqual(try cuts(f).count, 1)
    }

    /// The cut's place in a talk, from the move alone (pure).
    func testCutIsTheFirstPauseAfterLeavingWithinTenMinutes() {
        let lines = (0..<60).map { k in ConversationRules.Line(start: Int64(k) * 60_000, end: Int64(k) * 60_000 + 20_000) }
        let move = ConversationRules.Move(left: 1_810_000, arrived: 2_100_000)
        XCTAssertEqual(PlaceBoundary.point(move: move, start: 0, lines: lines), 1_860_000, "left during a line: the next line after a 30 s pause")
        XCTAssertNil(PlaceBoundary.point(move: move, start: 1_830_000, lines: lines), "talk that began after leaving is not cut on arrival")
        XCTAssertNil(PlaceBoundary.point(move: .init(left: 1_800_000, arrived: 2_100_000), start: 1_800_000, lines: lines),
                     "the part a cut at the departure began is not cut again for the same move")
        XCTAssertEqual(PlaceBoundary.point(move: .init(left: 1_810_000, arrived: 3_600_000), start: 0, lines: lines), 1_860_000,
                       "LEAVE1: a long drive still ends the talk where the owner left")
        let resumedLate = lines.filter { $0.start < 1_800_000 || $0.start >= 3_060_000 }
        XCTAssertNil(PlaceBoundary.point(move: move, start: 0, lines: resumedLate),
                     "the talk resumed more than 20 min after leaving: R36's window is not met")
        let close = (0..<60).map { k in ConversationRules.Line(start: Int64(k) * 60_000, end: Int64(k) * 60_000 + 40_000) }
        XCTAssertNil(PlaceBoundary.point(move: move, start: 0, lines: close), "pauses under 30 s never split on place")
    }
}

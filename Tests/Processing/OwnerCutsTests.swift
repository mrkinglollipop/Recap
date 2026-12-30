import XCTest
import GRDB
@testable import Recap

/// SEP5: Separate retracts a nearby automatic cut and applies the departure cut to the part after the owner's cut.
/// The fixture adds place evidence after grouping and has a 20 s line every minute.
final class OwnerCutsTests: XCTestCase {
    private let minute: Int64 = 60_000
    private func talk(_ f: QueueFixture, minutes: Int) throws {
        for k in 0..<minutes {
            let at = t0 + Int64(k) * minute
            try f.chunk("Me: and then the next thing, number \(k)", at, at + 20_000)
        }
    }
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }
    private func spans(_ f: QueueFixture) throws -> [[Int64]] {
        try f.rows("SELECT start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time")
            .map { [$0["start_time"] as Int64, $0["end_time"] as Int64] }
    }

    /// The owner separates at 15 min and leaves the place at 45 min. The later part ends at departure, and Undo
    /// removes that departure cut too.
    func testSeparateAppliesTheDepartureCutToTheLaterPart() throws {
        let f = try QueueFixture()
        try talk(f, minutes: 60)
        try f.builder.drain()
        let id = try XCTUnwrap(f.store.conversations().first).id
        try f.place(.visitArrival, t0 - 3_600_000, lat: 40.0)
        try f.place(.visitDeparture, t0 + 45 * minute, lat: 40.0)
        try f.place(.visitArrival, t0 + 50 * minute, lat: 40.01)
        f.now = t0 + 3 * 3_600_000

        let token = try operations(f).separate(id, atTime: t0 + 15 * minute)
        XCTAssertEqual(try spans(f).map(\.first), [t0, t0 + 15 * minute, t0 + 45 * minute])
        let place = try f.rows("SELECT reason,origin,undone_at FROM conversation_adjustment WHERE kind='split' AND origin='signal'")
        XCTAssertEqual(place.map { $0["reason"] as String? }, [ConversationOperations.separatePlaceReason(token)])

        try operations(f).undo(token)
        XCTAssertEqual(try spans(f).count, 1, "Undo puts the conversation back whole, place cut and all")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE origin='signal' AND undone_at IS NULL"), 0)
    }

    /// Separate retracts an automatic cut two minutes before the owner's cut. No new cut stands beside it,
    /// and Undo restores the original automatic cut.
    func testNoAutomaticCutStandsBesideTheOwnersCut() throws {
        let f = try QueueFixture()
        try talk(f, minutes: 60)
        try f.builder.drain()
        let ops = operations(f)
        let automatic = try f.database.queue.write { db in
            try ops.record(db, kind: "split", start: t0, end: t0 + 60 * minute, point: t0 + 13 * minute, reason: PlaceBoundary.reason, origin: .signal)
        }
        try f.database.queue.write { try ops.rebuild($0) }
        XCTAssertEqual(try spans(f).count, 2)

        let later = try XCTUnwrap(f.store.conversations().last).id
        let token = try ops.separate(later, atTime: t0 + 15 * minute)
        XCTAssertEqual(try spans(f).map(\.first), [t0, t0 + 15 * minute], "no 13 to 15 min sliver")
        try f.database.queue.read { db in
            XCTAssertTrue(try ContextBoundary.decided(db, at: t0 + 18 * minute), "nothing new beside the owner's cut")
            XCTAssertFalse(try ContextBoundary.decided(db, at: t0 + 25 * minute))
        }
        try ops.undo(token)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE id=? AND undone_at IS NULL", [automatic.id]), 1,
                       "Undo of Separate puts the automatic cut back")
        XCTAssertEqual(try spans(f).map(\.first), [t0, t0 + 13 * minute])
    }
}

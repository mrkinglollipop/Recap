import XCTest
import GRDB
@testable import Recap

/// Select's Combine joins several conversations in one operation over their combined span,
/// using fewer tokens than combining them two at a time.
final class CombineSeveralTests: ForgetTestCase {
    func testOneCombineOverTheSpanJoinsAllThreeWithOneRecapJob() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("Planning the trip.", t0, t0 + 1_000)])
        _ = try f.conversation([("Booking the flights.", t0 + 200_000, t0 + 201_000)], segment: 2)
        let third = try f.conversation([("Packing list.", t0 + 400_000, t0 + 401_000)], segment: 3)

        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now }).combineAny(first, third)

        let combined = try f.conversationID(at: t0)
        XCTAssertEqual(try f.conversationID(at: t0 + 200_000), combined, "the conversation between them joins too")
        XCTAssertEqual(try f.conversationID(at: t0 + 400_000), combined)
        XCTAssertEqual(try f.value("SELECT count(*) FROM conversation_adjustment WHERE kind='combine' AND undone_at IS NULL") as Int64?, 2,
                       "a join point at each card that joins, so Undo can put back every boundary")
        XCTAssertEqual(try f.value("SELECT count(DISTINCT created_at) FROM conversation_adjustment WHERE kind='combine' AND undone_at IS NULL") as Int64?, 1,
                       "one combine, so one Undo")
        XCTAssertEqual(try f.desired(combined).count, 1, "the merged conversation's recap is written once")
    }

    /// Catches Undo (Separate again) of a combine of three bringing back only the right-hand card: once the combined
    /// card had its recap, the middle one stayed joined to the first and never got its own card or recap back.
    func testUndoOfACombineOfThreeBringsBackAllThree() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("Planning the trip.", t0, t0 + 1_000)])
        let second = try f.conversation([("Booking the flights.", t0 + 200_000, t0 + 201_000)], segment: 2)
        let third = try f.conversation([("Packing list.", t0 + 400_000, t0 + 401_000)], segment: 3)
        for id in [first, second, third] { try f.extract(id, extraction(title: "Part", items: [])) }
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try op.combineAny(first, third)
        let combined = try f.conversationID(at: t0)
        try f.extract(combined, extraction(title: "The trip", items: []))
        XCTAssertEqual(try f.conversationID(at: t0 + 200_000), combined)

        let join = try XCTUnwrap(op.joins(start: t0, end: t0 + 401_000).last)
        try op.separateAgain(join)
        XCTAssertEqual(try f.conversationID(at: t0), first)
        XCTAssertEqual(try f.conversationID(at: t0 + 200_000), second, "the middle card comes back as itself")
        XCTAssertEqual(try f.conversationID(at: t0 + 400_000), third)
        XCTAssertTrue(try op.joins(start: t0, end: t0 + 401_000).isEmpty, "one Undo takes back the whole combine")
        XCTAssertFalse(try f.desired(second).isEmpty, "the middle card gets its own recap again")
    }
}

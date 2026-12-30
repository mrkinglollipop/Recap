import XCTest
@testable import Recap

/// SPL2: a short aside the one-read split cut out on its own joins the stretch around it and is judged as that stretch.
final class ShortPartsTests: XCTestCase {
    private let minute: Int64 = 60_000
    private func piece(_ at: Int64, _ kind: String, continues: Bool = false) -> (time: Int64, part: ExtractionResult.Part, continues: Bool) {
        (at * minute, ExtractionResult.Part(line: Int(at) + 1, title: "T\(at)", gist: "G\(at)", classification: kind), continues)
    }

    /// A split into nine parts includes short conversational asides between stretches of dictation.
    func testAsidesJoinTheStretchAroundThem() {
        let pieces = [piece(0, "conversation"), piece(6, "alone"), piece(17, "conversation"), piece(18, "alone"),
                      piece(20, "conversation"), piece(22, "alone"), piece(29, "conversation"), piece(34, "alone"), piece(42, "conversation")]
        let joined = ConversationOperations.joiningShortParts(pieces, end: 65 * minute)
        XCTAssertEqual(joined.kept, Set([0, 6, 22, 29, 34, 42].map { $0 * minute }), "the 1, 2 and 2 minute asides join the dictation before them")
        XCTAssertEqual(joined.kind[17 * minute], "alone", "a joined aside is judged as the stretch it joined")
        XCTAssertEqual(joined.kind[20 * minute], "alone")
        XCTAssertNil(joined.kind[29 * minute], "a part of three minutes or more keeps its own kind")
    }

    /// A short aside never joins TV or background audio. It joins the part after or stands alone.
    func testAsidesNeverJoinMedia() {
        let after = ConversationOperations.joiningShortParts([piece(0, "media"), piece(20, "conversation"), piece(21, "conversation")], end: 40 * minute)
        XCTAssertEqual(after.kept, [0, 20 * minute], "the 1 minute talk after TV joins the talk after it")
        XCTAssertEqual(after.kind[20 * minute], "conversation")
        let alone = ConversationOperations.joiningShortParts([piece(0, "media"), piece(20, "conversation"), piece(22, "media")], end: 40 * minute)
        XCTAssertEqual(alone.kept, [0, 20 * minute, 22 * minute], "a short talk between two stretches of TV stands as it is")
        XCTAssertNil(alone.kind[20 * minute], "it keeps its own kind")
    }

    /// A short first part joins the part after it; a long recording read as one part is untouched.
    func testShortFirstPartAndSinglePart() {
        let first = ConversationOperations.joiningShortParts([piece(0, "alone"), piece(1, "conversation")], end: 30 * minute)
        XCTAssertEqual(first.kept, [0])
        XCTAssertEqual(first.kind[0], "conversation")
        XCTAssertEqual(ConversationOperations.joiningShortParts([piece(0, "conversation")], end: minute).kept, [0])
    }

    /// Bugbot on #719: a part that starts near the end of one window and goes on in the next is not short. The next
    /// window's first piece continues it, so its length runs to the next real part.
    func testWindowEdgeDoesNotMakeAPartShort() {
        let pieces = [piece(0, "conversation"), piece(28, "alone"), piece(30, "alone", continues: true), piece(50, "conversation")]
        let joined = ConversationOperations.joiningShortParts(pieces, end: 60 * minute)
        XCTAssertEqual(joined.kept, [0, 28 * minute, 50 * minute], "the part from 28 runs on past the window edge at 30")
        XCTAssertTrue(joined.kind.isEmpty, "nothing joined, so every piece keeps its own kind")
    }
}

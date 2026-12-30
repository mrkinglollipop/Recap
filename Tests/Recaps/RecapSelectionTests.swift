import XCTest
@testable import Recap

final class RecapSelectionTests: XCTestCase {
    private func conversation(_ id: String, _ start: Int64, _ end: Int64) -> RecapConversation {
        RecapConversation(id: id, startMilliseconds: start, endMilliseconds: end, lines: [])
    }
    func testSameIdStaysSelected() {
        let list = [conversation("text-1", 0, 100_000), conversation("text-2", 500_000, 600_000)]
        let kept = RecapSelection.reconcile(id: "text-2", span: .init(start: 500_000, end: 600_000), in: list)
        XCTAssertEqual(kept?.id, "text-2")
    }
    func testAudioOnlySelectionFollowsItsTranscribedConversation() {
        // audio-7 covers 1:00 to 7:00; once transcribed, grouping names it text-70 and starts it a few seconds later.
        let audioOnly = conversation("audio-7", 60_000, 420_000)
        let after = [conversation("text-70", 65_000, 420_000), conversation("text-3", 900_000, 1_000_000)]
        let kept = RecapSelection.reconcile(id: audioOnly.id, span: .init(audioOnly), in: after)
        XCTAssertEqual(kept?.id, "text-70")
    }
    func testMergedConversationCoveringTheSpanKeepsSelection() {
        // Transcription also joined it to the conversation before it: the longer one covers the old span.
        let after = [conversation("text-40", 0, 700_000), conversation("text-9", 2_000_000, 2_100_000)]
        let kept = RecapSelection.reconcile(id: "audio-7", span: .init(start: 60_000, end: 420_000), in: after)
        XCTAssertEqual(kept?.id, "text-40")
    }
    func testPicksTheLargestOverlap() {
        let after = [conversation("text-a", 0, 100_000), conversation("text-b", 100_000, 400_000)]
        XCTAssertEqual(RecapSelection.reconcile(id: "audio-1", span: .init(start: 50_000, end: 350_000), in: after)?.id, "text-b")
    }
    func testClearsWhenNothingCoversTheSpan() {
        let after = [conversation("text-1", 0, 100_000)]
        XCTAssertNil(RecapSelection.reconcile(id: "audio-7", span: .init(start: 500_000, end: 900_000), in: after))
        XCTAssertNil(RecapSelection.reconcile(id: "audio-7", span: .init(start: 500_000, end: 900_000), in: []))
    }
    func testClearsWithoutAnIdOrSpan() {
        let list = [conversation("text-1", 0, 100_000)]
        XCTAssertNil(RecapSelection.reconcile(id: nil, span: .init(start: 0, end: 100_000), in: list))
        XCTAssertNil(RecapSelection.reconcile(id: "audio-7", span: nil, in: list))
    }
    func testZeroLengthAudioSegmentStillMatches() {
        let after = [conversation("text-1", 1_000, 5_000)]
        XCTAssertEqual(RecapSelection.reconcile(id: "audio-1", span: .init(start: 2_000, end: 2_000), in: after)?.id, "text-1")
    }
    func testTouchingConversationIsNeverPicked() {
        // The open recap vanished; its neighbours only touch its edges, so the selection clears instead of jumping.
        let after = [conversation("text-next", 200_000, 300_000), conversation("text-prev", 0, 100_000)]
        XCTAssertNil(RecapSelection.reconcile(id: "audio-5", span: .init(start: 100_000, end: 200_000), in: after))
        XCTAssertNil(RecapSelection.reconcile(id: "audio-5", span: .init(start: 100_000, end: 200_000), in: [conversation("text-next", 200_000, 300_000)]))
        XCTAssertNil(RecapSelection.reconcile(id: "audio-5", span: .init(start: 100_000, end: 200_000), in: [conversation("text-prev", 0, 100_000)]))
    }
    func testZeroLengthSpanAtABoundaryMatchesOnlyTheConversationThatStartsThere() {
        let after = [conversation("text-prev", 0, 100_000), conversation("text-next", 100_000, 200_000)]
        XCTAssertEqual(RecapSelection.reconcile(id: "audio-1", span: .init(start: 100_000, end: 100_000), in: after)?.id, "text-next")
        XCTAssertNil(RecapSelection.reconcile(id: "audio-1", span: .init(start: 200_000, end: 200_000), in: after))
    }
    func testExtremeTimesDoNotTrap() {
        let wide = [conversation("text-wide", -1, .max)]
        XCTAssertEqual(RecapSelection.reconcile(id: "audio-1", span: .init(start: -1, end: .max), in: wide)?.id, "text-wide")
        let low = [conversation("text-low", .min, 1)]
        XCTAssertEqual(RecapSelection.reconcile(id: "audio-1", span: .init(start: 0, end: 0), in: low)?.id, "text-low")
    }
    func testReconcileCannotJumpAcrossImportAndPendantLanes() {
        let imported = RecapConversation(id: "import-a", startMilliseconds: 0, endMilliseconds: 900_000, lines: [], importID: 1)
        let pendant = conversation("text-7", 100_000, 200_000)
        XCTAssertEqual(RecapSelection.reconcile(id: "audio-7", span: .init(start: 0, end: 400_000), in: [imported, pendant])?.id, pendant.id)
        XCTAssertNil(RecapSelection.reconcile(id: "import-deleted", span: .init(imported), in: [imported, pendant]))
        XCTAssertEqual(RecapSelection.reconcile(id: imported.id, span: .init(imported), in: [imported, pendant])?.id, imported.id)
        XCTAssertNil(RecapSelection.reconcile(id: "audio-7", span: .init(imported), in: [imported]))
    }

}

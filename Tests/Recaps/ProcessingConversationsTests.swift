import XCTest
@testable import Recap

/// Folded processing: what folds behind Home's one Processing row, and what stays in view.
final class ProcessingConversationsTests: XCTestCase {
    private func card(_ id: String, open: Bool = false, lines: Bool = true, title: String? = nil) -> RecapConversation {
        let chunk = TranscriptChunk(id: 1, segmentID: 1, start: 0, end: 10, text: "Words.", audioPath: "fixture")
        var card = RecapConversation(id: id, startMilliseconds: 0, endMilliseconds: 600_000, lines: lines ? [chunk] : [],
                                     conversationID: 1, aiTitle: title, aiGist: title.map { "\($0). It was settled." })
        card.isOpen = open
        return card
    }

    func testFinishedRecapsAndRedosStayWhileEverythingOnItsWayFolds() {
        var redo = card("redo", title: "Deck boards")
        redo.isRewriting = true
        var hidden = card("hidden")
        hidden.isAmbient = true
        let rows = [card("live", open: true), card("audio", lines: false), card("writing"), card("done", title: "Lumber"), redo, hidden]
        let split = ProcessingConversations.split(rows)
        XCTAssertEqual(split.folded.map(\.id), ["live", "audio", "writing"])
        XCTAssertEqual(split.shown.map(\.id), ["done", "redo", "hidden"])
    }

    func testALoneItemStaysUnlessTheQueuedRowJoinsIt() {
        let rows = [card("writing"), card("done", title: "Lumber")]
        XCTAssertTrue(ProcessingConversations.split(rows).folded.isEmpty)
        XCTAssertEqual(ProcessingConversations.split(rows, queued: true).folded.map(\.id), ["writing"])
    }

    func testTheOpenConversationIsNeverFolded() {
        let rows = [card("a"), card("b"), card("c")]
        let split = ProcessingConversations.split(rows, keep: ["b"])
        XCTAssertEqual(split.folded.map(\.id), ["a", "c"])
        XCTAssertEqual(split.shown.map(\.id), ["b"])
    }

    func testAFailedFirstRecapLeavesTheFoldAndSaysSo() {
        var failed = card("failed")
        failed.recapFailed = true
        let split = ProcessingConversations.split([card("a"), failed, card("b")])
        XCTAssertEqual(split.folded.map(\.id), ["a", "b"])
        XCTAssertEqual(split.shown.map(\.id), ["failed"])
        XCTAssertEqual(failed.writingNote, RecapConversation.recapFailedNote)
        XCTAssertEqual(card("a").writingNote, RecapConversation.writingRecapNote)
    }

    func testNoSpeechAndQuietWrittenRecapsKeepTheirOwnTreatment() {
        var noSpeech = card("no-speech", lines: false)
        noSpeech.importID = 1
        noSpeech.allSealed = true
        var quiet = card("quiet", title: "Lumber")
        quiet.ownerSignal = ConversationImportance.noise
        quiet.draftSpans = [.init(segmentID: 1, startMilliseconds: 0, endMilliseconds: 10_000, stopped: true)]
        let rows = [noSpeech, quiet, card("writing")]

        XCTAssertTrue(noSpeech.noSpeech)
        XCTAssertNil(noSpeech.draftNote)
        XCTAssertEqual(QuietConversations.split(rows).quiet.map(\.id), [quiet.id])
        XCTAssertEqual(ProcessingConversations.split(rows, queued: true).folded.map(\.id), ["writing"])
    }

    func testOnlyARunOverManyConversationsHoldsAnotherWrite() {
        var one = ImproveProgress(id: 1, total: 1, done: 0, pending: 1, route: "live", cancelled: false)
        one.conversations = 1
        XCTAssertTrue(one.running); XCTAssertFalse(one.blocksOtherWrites)
        var many = ImproveProgress(id: 2, total: 3, done: 0, pending: 3, route: "live", cancelled: false)
        many.conversations = 3
        XCTAssertTrue(many.blocksOtherWrites)
        many = ImproveProgress(id: 2, total: 3, done: 3, pending: 0, route: "live", cancelled: false)
        XCTAssertFalse(many.blocksOtherWrites)
    }

    func testTheRingMovesInFivePercentSteps() {
        XCTAssertNil(ProcessingConversations.fraction([]))
        let values = [TranscriptionProgress(completed: 37, total: 100), TranscriptionProgress(completed: 0, total: 100)]
        XCTAssertEqual(ProcessingConversations.fraction(values)!, 0.15, accuracy: 0.0001)
    }
}

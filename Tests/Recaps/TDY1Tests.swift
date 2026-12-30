import XCTest
import GRDB
@testable import Recap

/// TDY1: one ongoing talk is one steady card on Today, and Today's count agrees with it.
final class TDY1Tests: ForgetTestCase {
    private let today = "2026-11-11"

    private func line(_ id: Int64, _ start: Double, _ end: Double) -> TranscriptChunk {
        TranscriptChunk(id: id, segmentID: id, start: start, end: end, text: "words \(id)", audioPath: "a.cap")
    }
    private func open(_ id: String, row: Int64?, _ start: Int64, _ end: Int64, line lineID: Int64) -> RecapConversation {
        var card = RecapConversation(id: id, startMilliseconds: start, endMilliseconds: end,
                                     lines: [line(lineID, Double(start) / 1000, Double(end) / 1000)], conversationID: row)
        card.isOpen = true
        return card
    }

    /// Catches three "Writing recap…" placeholders for one talk the builder still holds as three open rows,
    /// plus the lines it has not drained yet: they are one card that keeps the earliest part's id.
    func testOpenPartsOfOneTalkFoldIntoOneCard() {
        let parts = [
            open("text-1", row: 10, 0, 1_920_000, line: 1),            // 2:21–2:53
            open("text-2", row: 11, 1_980_000, 3_120_000, line: 2),    // 2:54–3:13
            open("text-3", row: nil, 3_180_000, 3_480_000, line: 3)    // 3:14–3:19, not drained yet
        ]
        let cards = ConversationGrouping.foldOngoing(parts.reversed())
        XCTAssertEqual(cards.count, 1)
        let card = cards[0]
        XCTAssertEqual(card.id, "text-1", "selection and the row's place survive new parts")
        XCTAssertEqual(card.listKey, "conversation-10")
        XCTAssertEqual(card.startMilliseconds, 0)
        XCTAssertEqual(card.endMilliseconds, 3_480_000)
        XCTAssertEqual(card.lines.map(\.id), [1, 2, 3])
        XCTAssertEqual(card.foldedConversationIDs, [10, 11])
        XCTAssertTrue(card.canSeparate, "a folded talk of several lines can still be separated")
        XCTAssertEqual(card.ongoingParts.map(\.start), [0, 1_980_000, 3_180_000], "the card expands to its parts")
        XCTAssertEqual(card.ongoingParts.map(\.firstSegmentID), [1, 2, 3], "each part opens at its own first line")
        XCTAssertEqual(HomeTranscription.partMeta(card.ongoingParts[1]).hasSuffix(" · 19\u{00A0}min"), true)
        XCTAssertEqual(card.homeTitle, "In progress")
        XCTAssertTrue(card.accessibilityLabel.hasPrefix("In progress"))
    }

    /// Catches folding what is not ongoing: written or closed cards, imports, hidden rows and parts the
    /// hard gap separates each keep their own card.
    func testOnlyNeighbouringOngoingCardsFold() {
        var written = open("text-1", row: 1, 0, 60_000, line: 1)
        written.aiTitle = "Standup"; written.aiGist = "Short standup."
        var closed = open("text-2", row: 2, 120_000, 180_000, line: 2); closed.isOpen = false
        let after = open("text-3", row: 3, 240_000, 300_000, line: 3)
        let far = open("text-4", row: 4, 300_000 + ConversationRules.hardGap, 960_000, line: 4)
        var hidden = open("text-5", row: 5, 970_000, 980_000, line: 5); hidden.isAmbient = true
        let next = open("text-6", row: 6, 990_000, 1_000_000, line: 6)
        let cards = ConversationGrouping.foldOngoing([written, closed, after, far, hidden, next])
        XCTAssertEqual(cards.map(\.id), ["text-1", "text-2", "text-3", "text-4", "text-5"])
        XCTAssertEqual(cards[3].foldedConversationIDs, [4, 6], "a hidden row between two parts does not break the talk")
        XCTAssertEqual(cards[2].ongoingParts, [], "a card that holds one part has nothing to expand")
        XCTAssertEqual(written.homeTitle, "Standup")
        XCTAssertEqual(closed.homeTitle, "New conversation")
    }

    /// Catches one conversation with two titles: Home's row called a recap being written "Writing recap…" while the
    /// recap view called it "New conversation". Both read `homeTitle` (a placeholder, never a state), and the state is
    /// one note: under the recap view's title and in the row's gist slot.
    func testARecapBeingWrittenHasOneTitleAndOneNote() {
        var closed = open("text-1", row: 1, 0, 60_000, line: 1); closed.isOpen = false
        XCTAssertEqual(closed.homeTitle, "New conversation")
        XCTAssertEqual(closed.writingNote, "Writing recap…")
        XCTAssertEqual(closed.homeGist, "Writing recap…", "the row says what the recap view's footnote says")
        XCTAssertTrue(closed.accessibilityLabel.hasPrefix("New conversation"), closed.accessibilityLabel)

        let ongoing = open("text-2", row: 2, 0, 60_000, line: 2)
        XCTAssertEqual(ongoing.homeTitle, "In progress")
        XCTAssertNil(ongoing.writingNote, "a talk still going on is not being written yet")

        var transcribing = RecapConversation(id: "audio-3", startMilliseconds: 0, endMilliseconds: 60_000, lines: [])
        transcribing.isOpen = false
        XCTAssertEqual(transcribing.homeTitle, "New conversation")
        XCTAssertNil(transcribing.writingNote, "no words yet: its state is transcription progress, not writing")

        var written = closed; written.aiTitle = "Standup"; written.aiGist = "Short standup."
        XCTAssertEqual(written.homeTitle, "Standup")
        XCTAssertNil(written.writingNote)
        XCTAssertEqual(written.homeGist, "Short standup.")
        var updating = written; updating.isUpdating = true
        XCTAssertEqual(updating.homeTitle, "Standup", "a recap written again keeps its title")
        XCTAssertEqual(updating.homeGist, "Writing recap…")
        var redoing = written; redoing.isRewriting = true
        XCTAssertEqual(redoing.homeGist, "Short standup.", "a Redo keeps the current recap readable (REDO1)")
    }

    /// Catches a "Transcribing audio" row that restarts at 0% for audio that continues an ongoing talk: that
    /// audio is the talk's own, and its card's ring measures it.
    func testAudioContinuingAnOngoingTalkStaysOnItsCard() {
        let progress = TranscriptionProgress(completed: 10, total: 100)
        let card = open("text-1", row: 1, 0, 600_000, line: 1)
        let tail = SegmentTranscriptionProgress(segmentID: 7, importID: nil, start: 660_000, end: 900_000, progress: progress, pending: true)
        let later = SegmentTranscriptionProgress(segmentID: 8, importID: nil, start: 600_000 + ConversationRules.hardGap, end: 1_500_000,
                                                 progress: progress, pending: true)
        XCTAssertEqual(HomeTranscription.unlisted([tail, later], conversations: [card]).map(\.segmentID), [8])
        XCTAssertEqual(HomeTranscription.progressCard(card, [tail, later]).endMilliseconds, 900_000)
        var closed = card; closed.isOpen = false
        XCTAssertEqual(HomeTranscription.unlisted([tail], conversations: [closed]).map(\.segmentID), [7], "a settled talk is over")
        XCTAssertEqual(HomeTranscription.progressCard(closed, [tail]).endMilliseconds, 600_000)
    }

    /// Catches Today's count saying more conversations than the cards it shows: open rows of one talk count once.
    func testDayLineCountsAnOngoingTalkOnce() throws {
        let f = try ForgetFixture()
        for (index, start) in [Int64(0), 200, 400].enumerated() { try f.chunk("c\(index)", at(start), at(start + 60)) }
        try f.builder.drain()
        XCTAssertEqual(try DayLine.counts(store: f.store, day: today).conversations, 3, "closed rows are separate recaps")
        try f.write { try $0.execute(sql: "UPDATE conversation SET state='open'") }
        let counts = try DayLine.counts(store: f.store, day: today)
        XCTAssertEqual(counts.conversations, 1)
        XCTAssertEqual(counts.minutes, 3, "minutes still add each row's whole minutes")
        let cards = try ConversationGrouping.foldOngoing(f.repository.recapSnapshot().conversations)
        XCTAssertEqual(cards.count, counts.conversations)
        XCTAssertEqual(cards.first?.lines.count, 3)
        try f.write { try $0.execute(sql: "UPDATE conversation SET state='closed' WHERE start_time=?", arguments: [at(200)]) }
        XCTAssertEqual(try DayLine.counts(store: f.store, day: today).conversations, 3, "a closed row between ends the card")
    }

    /// Catches folding two talks the builder keeps apart (a confirmed cut or a place change makes separate
    /// settle chains), and folding across midnight, where Today and the day pages group by start day.
    func testDifferentChainsAndDaysNeverFold() {
        var meeting = open("text-1", row: 1, 0, 60_000, line: 1); meeting.ongoingChain = 1
        var dictation = open("text-2", row: 2, 60_000, 120_000, line: 2); dictation.ongoingChain = 2
        var undrained = open("text-3", row: nil, 130_000, 140_000, line: 3); undrained.ongoingChain = nil
        let cards = ConversationGrouping.foldOngoing([meeting, dictation, undrained])
        XCTAssertEqual(cards.map(\.id), ["text-1", "text-2"], "undrained lines continue the talk just before them")
        XCTAssertEqual(cards[1].ongoingParts.count, 2)

        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = Int64(calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000)).timeIntervalSince1970 * 1000)
        let late = open("text-4", row: 4, midnight - 120_000, midnight - 30_000, line: 4)
        let early = open("text-5", row: 5, midnight + 30_000, midnight + 90_000, line: 5)
        XCTAssertEqual(ConversationGrouping.foldOngoing([late, early], calendar: calendar).count, 2)
    }

    /// An ongoing card shows the latest part's place, keeping the earlier place only when the latest part has none.
    func testFoldedCardShowsWhereTheTalkIsNow() {
        var home = open("text-1", row: 1, 0, 60_000, line: 1); home.placeName = "Home"
        var cafe = open("text-2", row: 2, 120_000, 180_000, line: 2); cafe.placeName = "Cafe"
        let unknown = open("text-3", row: 3, 240_000, 300_000, line: 3)
        XCTAssertEqual(ConversationGrouping.foldOngoing([home, cafe]).first?.placeName, "Cafe")
        XCTAssertEqual(ConversationGrouping.foldOngoing([home, cafe, unknown]).first?.placeName, "Cafe", "a part with no place yet keeps the last known one")
        XCTAssertEqual(ConversationGrouping.foldOngoing([home, unknown]).first?.placeName, "Home")
        XCTAssertEqual(ConversationGrouping.foldOngoing([home, cafe]).first?.id, "text-1", "the card keeps the earliest part's id")
    }

    /// Catches the owner's Separate inside an ongoing talk folding straight back into one card.
    func testOwnerSeparateKeepsPartsApart() {
        var right = open("text-2", row: 2, 120_000, 180_000, line: 2); right.ownerSplitBefore = true
        XCTAssertEqual(ConversationGrouping.foldOngoing([open("text-1", row: 1, 0, 60_000, line: 1), right]).count, 2)
        XCTAssertTrue(ConversationRules.ownerSplit([120_000], after: 60_000, atOrBefore: 120_000))
        XCTAssertFalse(ConversationRules.ownerSplit([30_000], after: 60_000, atOrBefore: 120_000), "a split inside the earlier part is not between them")
    }

    /// Catches an action on a folded card reaching only its first part.
    func testFoldedCardActionsReachEveryPart() {
        let card = ConversationGrouping.foldOngoing([open("text-1", row: 10, 0, 60_000, line: 1),
                                                    open("text-2", row: 11, 120_000, 180_000, line: 2)])[0]
        XCTAssertEqual(card.rowIDs, [10, 11])
        XCTAssertEqual(card.rowID(at: 30_000), 10)
        XCTAssertEqual(card.rowID(at: 150_000), 11, "Separate at a later part's line acts on that part")
    }

    /// TDY2: catches a "Transcription waiting · Queued · 99%" row above an ongoing talk's card, and a ring that
    /// comes and goes on that card as each pass catches up to the live edge of the recording.
    func testLiveRecordingStaysInsideTheOngoingCard() {
        let card = open("text-1", row: 1, 0, 600_000, line: 1)
        let live = SegmentTranscriptionProgress(segmentID: 7, importID: nil, start: 300_000, end: 640_000,
                                                progress: TranscriptionProgress(completed: 99, total: 100), pending: true)
        XCTAssertTrue(HomeTranscription.continues(card, live), "the recording began inside the talk and runs past its last line")
        let early = SegmentTranscriptionProgress(segmentID: 8, importID: nil, start: -10_000, end: 900_000,
                                                 progress: TranscriptionProgress(completed: 60, total: 100), pending: true)
        XCTAssertTrue(HomeTranscription.continues(card, early), "a recording that began before the first line is the talk's too")
        XCTAssertEqual(HomeTranscription.progressCard(card, [early]).endMilliseconds, 900_000)
        XCTAssertEqual(HomeTranscription.unlisted([live], conversations: [card]), [])
        XCTAssertTrue(HomeTranscription.heldByOngoing([live], conversations: [card]), "no separate queue row")
        XCTAssertNil(HomeTranscription.cardProgress(card, [live]), "the live edge shows no ring")
        let backlog = SegmentTranscriptionProgress(segmentID: 7, importID: nil, start: 300_000, end: 640_000,
                                                   progress: TranscriptionProgress(completed: 40, total: 100), pending: true)
        XCTAssertEqual(HomeTranscription.cardProgress(card, [backlog])?.fraction, 0.4, "a real backlog still shows its ring")

        let wait = HomeTranscription.recordingWait + " Checking again in 30 sec."
        XCTAssertNil(HomeTranscription.cardWaitReason(card, wait))
        XCTAssertEqual(HomeTranscription.cardWaitReason(card, "No network. Retrying in 1 min."), "No network. Retrying in 1 min.")

        var closed = card; closed.isOpen = false
        XCTAssertEqual(HomeTranscription.cardProgress(closed, [live])?.fraction, 0.99, "a settled talk keeps its ring")
        XCTAssertEqual(HomeTranscription.cardWaitReason(closed, wait), wait)
        XCTAssertFalse(HomeTranscription.heldByOngoing([live], conversations: [closed]))
        let elsewhere = SegmentTranscriptionProgress(segmentID: 9, importID: nil, start: 5_000_000, end: 5_100_000,
                                                     progress: TranscriptionProgress(completed: 1, total: 100), pending: true)
        XCTAssertFalse(HomeTranscription.heldByOngoing([live, elsewhere], conversations: [card]), "other waiting audio keeps its row")
        XCTAssertTrue(HomeTranscription.isBusyStatus(HomeStatusWording.transcription(status: "", busy: true, seconds: 60) ?? ""))
        XCTAssertTrue(HomeTranscription.isBusyStatus(HomeStatusWording.transcription(status: "", busy: true, seconds: nil) ?? ""))
        XCTAssertFalse(HomeTranscription.isBusyStatus(HomeStatusWording.transcription(status: "Paused", busy: false, seconds: nil) ?? ""))
    }
}

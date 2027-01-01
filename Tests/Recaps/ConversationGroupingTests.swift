import XCTest
import GRDB
@testable import Recap

final class ConversationGroupingTests: XCTestCase {
    func testPresentationNeverFallsBackToTranscriptBeforeFinalRecap() {
        let line = chunk(1, 0, 30, "Confidential provisional transcript words")
        var conversation = RecapConversation(id: "pending", startMilliseconds: 0, endMilliseconds: 30_000, lines: [line])

        XCTAssertFalse(conversation.hasFinalRecap)
        XCTAssertEqual(conversation.presentedTitle, "Writing recap…")
        XCTAssertEqual(conversation.presentedSummary, "")
        XCTAssertFalse(conversation.accessibilityLabel.contains("Confidential"))
        // Playback, day-rollup proofs and other data-layer consumers keep the captured lines. The
        // title is never derived from transcript words (NX5: no provisional content anywhere), so
        // a caller that reads `title` instead of `presentedTitle` cannot leak them either.
        XCTAssertEqual(conversation.lines, [line])
        XCTAssertEqual(conversation.title, "Writing recap…")
        XCTAssertEqual(conversation.preview, "")

        conversation.aiGist = "Final summary."
        XCTAssertTrue(conversation.hasFinalRecap)
        XCTAssertEqual(conversation.presentedTitle, "Final summary")
        XCTAssertEqual(conversation.presentedSummary, "Final summary.")

        conversation.aiTitle = "Final title"
        XCTAssertEqual(conversation.presentedTitle, "Final title")
    }
    private func chunk(_ id: Int64, _ start: Double, _ end: Double, _ text: String = "A short sentence. The remaining words.") -> TranscriptChunk {
        TranscriptChunk(id: id, segmentID: id, start: start, end: end, text: text, audioPath: "")
    }
    func testExactGapAndJustBelow() {
        XCTAssertEqual(ConversationGrouping.group(chunks: [chunk(1, 0, 10), chunk(2, 129.999, 140)]).count, 1)
        XCTAssertEqual(ConversationGrouping.group(chunks: [chunk(1, 0, 10), chunk(2, 130, 140)]).count, 2)
        XCTAssertEqual(ConversationGrouping.group(chunks: [chunk(1, 0, 10), chunk(2, 130.001, 140)]).count, 2)
    }
    func testUnorderedAndOverlapping() {
        let grouped = ConversationGrouping.group(chunks: [chunk(3, 180, 200), chunk(2, 10, 20), chunk(1, 0, 100)])
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped[0].lines.map(\.id), [1, 2, 3])
        XCTAssertEqual(grouped[0].length, 200)
    }
    func testNoTextAndEmpty() {
        XCTAssertTrue(ConversationGrouping.group(chunks: []).isEmpty)
        let groups = ConversationGrouping.group(chunks: [chunk(2, 250, 260)], audioWithoutText: [RecapAudioSegment(id: 1, startMilliseconds: 0, endMilliseconds: 200_000)])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].startMilliseconds, 0)
        let empty = ConversationGrouping.group(chunks: [], audioWithoutText: [RecapAudioSegment(id: 1, startMilliseconds: 0, endMilliseconds: 1000)])[0]
        XCTAssertEqual(empty.title, "Writing recap…")
        XCTAssertEqual(empty.preview, "")
        XCTAssertTrue(empty.isTranscribing)
    }
    func testTranscriptIsNeverUsedAsAProvisionalTitleOrPreview() {
        let value = ConversationGrouping.group(chunks: [chunk(1, 0, 1, String(repeating: "word ", count: 100))])[0]
        XCTAssertEqual(value.title, "Writing recap…")
        XCTAssertEqual(value.preview, "")
        XCTAssertFalse(value.isTranscribing)
        let short = ConversationGrouping.group(chunks: [chunk(1, 0, 1, "Hello. A little more.")])[0]
        XCTAssertEqual(short.title, "Writing recap…")
        XCTAssertEqual(short.preview, "")
    }

    func testFortyCharacterFirstWordStaysWholeAndPreviewConsumesIt() {
        let word = String(repeating: "a", count: 40)
        let value = ConversationGrouping.group(chunks: [chunk(1, 0, 1, word + " remaining words")])[0]
        XCTAssertEqual(value.title, "Writing recap…")
        XCTAssertEqual(value.preview, "")
        XCTAssertEqual(ConversationGrouping.group(chunks: [chunk(1, 0, 1, word)])[0].title, "Writing recap…")
    }
    func testCardAccessibilityIncludesImportAndPendingOrEmptyStatus() {
        let pending = RecapConversation(id: "import-a", startMilliseconds: 0, endMilliseconds: 1000, lines: [], importID: 1, timeKnown: false)
        var empty = pending; empty.allSealed = true
        XCTAssertEqual(pending.importLabel, "Imported")
        var fromClaude = pending; fromClaude.fromClaude = true
        XCTAssertEqual(fromClaude.importLabel, "From Claude")
        XCTAssertTrue(pending.accessibilityLabel.contains("Imported"))
        XCTAssertTrue(pending.accessibilityLabel.contains("Transcribing"))
        XCTAssertTrue(empty.accessibilityLabel.contains("No speech found"))
        XCTAssertFalse(empty.accessibilityLabel.contains("Transcribing"))
        XCTAssertTrue(RecapConversation(id: "audio-1", startMilliseconds: 0, endMilliseconds: 1000, lines: []).accessibilityLabel.contains("Transcribing"))
    }
    func testLocalMidnightHeadings() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: -18_000)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 0, minute: 1))!
        XCTAssertEqual(ConversationGrouping.dayHeading(now, now: now, calendar: calendar), "Today")
        XCTAssertEqual(ConversationGrouping.dayHeading(now.addingTimeInterval(-120), now: now, calendar: calendar), "Yesterday")
        XCTAssertNotEqual(ConversationGrouping.dayHeading(now.addingTimeInterval(-172_800), now: now, calendar: calendar), "Yesterday")
    }
    func testStoredDayKeysUseReadableLocalizedHeadings() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        let locale = Locale(identifier: "en_NZ")
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 1))!

        XCTAssertEqual(ConversationGrouping.dayHeading("2026-11-21", now: now, calendar: calendar, locale: locale), "Today")
        XCTAssertEqual(ConversationGrouping.dayHeading("2026-11-20", now: now, calendar: calendar, locale: locale), "Yesterday")
        let older = ConversationGrouping.dayHeading("2026-11-19", now: now, calendar: calendar, locale: locale)
        XCTAssertEqual(older, "Thursday, 19 Nov")
        XCTAssertNotEqual(older, "2026-11-19")
        XCTAssertEqual(ConversationGrouping.dayHeading("not-a-day", now: now, calendar: calendar, locale: locale), "Day")
        XCTAssertEqual(ConversationGrouping.dayHeading("2026-02-30", now: now, calendar: calendar, locale: locale), "Day")
    }
    func testStoredDayKeysAreDecodedAsGregorianWithNonGregorianDisplayCalendar() {
        let timeZone = TimeZone(identifier: "Asia/Bangkok")!
        var gregorian = Calendar(identifier: .gregorian); gregorian.timeZone = timeZone
        var buddhist = Calendar(identifier: .buddhist); buddhist.timeZone = timeZone
        let now = gregorian.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 12))!

        XCTAssertEqual(ConversationGrouping.dayHeading("2026-11-21", now: now, calendar: buddhist,
                                                        locale: Locale(identifier: "th_TH")), "Today")
        XCTAssertEqual(ConversationGrouping.dayHeading("2026-11-20", now: now, calendar: buddhist,
                                                        locale: Locale(identifier: "th_TH")), "Yesterday")
        XCTAssertEqual(ConversationGrouping.dayHeading("2026-02-30", now: now, calendar: buddhist,
                                                        locale: Locale(identifier: "th_TH")), "Day")
    }
    func testNoTextAccessorReadsActualCapturedSpan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        let store = try CaptureStore(directory: root, rotationSeconds: 3600)
        for index in 0..<3 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: 1_000_000 + UInt64(index * 90_000), packetID: UInt16(index), source: .live, opus: Data([1])))
        }
        try store.close()
        // S2 rotates at the 90-second gaps in this fixture. Register every file;
        // FIX1: only the transcript span appears on Home; pending audio stays in progress.
        for url in store.segmentURLs() { try repository.register(url: url) }
        try repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(?,?)", arguments: [1200, "other"])
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,?)", arguments: [id, 1200, 1210, "Next conversation words", "test"])
        }
        let conversations = try repository.recapConversations()
        XCTAssertEqual(conversations.count, 1)
        XCTAssertEqual(conversations[0].startMilliseconds, 1_200_000)
        XCTAssertEqual(conversations[0].endMilliseconds, 1_210_000)
        XCTAssertEqual(conversations[0].lines.count, 1)
        try repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(?,?)", arguments: [2000, "missing.opuslog"])
        }
        let partial = try repository.recapSnapshot()
        XCTAssertEqual(partial.conversations.count, 1)
        XCTAssertEqual(partial.conversations[0].lines.count, 1)
        XCTAssertNotNil(partial.warning)
    }
    #if DEBUG
    func testMemorySampleLoadsWithoutStorage() {
        let sample = RecapSampleDay.conversations()
        XCTAssertEqual(sample.count, 5)
        let calendar = Calendar.current
        XCTAssertEqual(sample.map { calendar.component(.hour, from: $0.start) }, [15, 13, 13, 9, 17])
        XCTAssertEqual(sample.map { calendar.component(.minute, from: $0.start) }, [50, 15, 2, 40, 30])
        XCTAssertTrue(sample.prefix(4).allSatisfy { calendar.isDateInToday($0.start) })
        XCTAssertTrue(calendar.isDateInYesterday(sample[4].start))
        XCTAssertTrue(sample.allSatisfy { $0.lines.count >= 3 })
        XCTAssertEqual(sample.map { Int($0.length / 60) }, [6, 22, 9, 14, 18])
        XCTAssertEqual(sample[3].lines.map { Int($0.start - sample[3].start.timeIntervalSince1970) }, [41, 86, 178, 220, 255])
        XCTAssertTrue(sample.flatMap(\.lines).allSatisfy { $0.audioPath.isEmpty })
    }
    #endif
}

@MainActor
final class RecapPlayerTests: XCTestCase {
    private final class LoadingAudio: RecapAudioPlayback {
        var pending: CheckedContinuation<Void, Never>?
        var calls: [(Int64, Double, Float)] = []
        func stop() {}
        func play(_ chunk: TranscriptChunk, offset: TimeInterval, rate: Float) async throws {
            calls.append((chunk.id, offset, rate))
            await withCheckedContinuation { pending = $0 }
        }
        func finish() { pending?.resume(); pending = nil }
    }
    func testLoadingDoesNotAdvanceAndStaleCompletionCannotResume() async {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 0, end: 20, text: "Hello", audioPath: "")
        let conversation = RecapConversation(id: "test", startMilliseconds: 0, endMilliseconds: 60_000, lines: [line])
        let audio = LoadingAudio(), player = RecapPlayer(conversation: conversation, playback: audio)
        player.toggle(); await Task.yield()
        player.advance(seconds: 3)
        XCTAssertEqual(player.elapsed, 0)
        XCTAssertEqual(audio.calls.first?.0, 1)
        player.pause(); audio.finish(); await Task.yield()
        player.advance(seconds: 3)
        XCTAssertEqual(player.elapsed, 0)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.currentLine)
    }
    /// Audit 2 #13: an ongoing talk gains lines while its recap is open; tapping a new line plays that line.
    func testTapOnLineAddedAfterOpenPlaysThatLine() {
        let first = TranscriptChunk(id: 1, segmentID: 1, start: 0, end: 20, text: "Hello", audioPath: "")
        let added = TranscriptChunk(id: 2, segmentID: 1, start: 40, end: 50, text: "Later", audioPath: "")
        let opened = RecapConversation(id: "test", startMilliseconds: 0, endMilliseconds: 20_000, lines: [first])
        let grown = RecapConversation(id: "test", startMilliseconds: 0, endMilliseconds: 50_000, lines: [first, added])
        let player = RecapPlayer(conversation: opened, playback: nil)
        player.update(grown)
        player.tap(added)
        XCTAssertEqual(player.elapsed, 40)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentLine, 2)
    }
    func testShorterConversationStopsPlaybackPastItsEnd() {
        let first = TranscriptChunk(id: 1, segmentID: 1, start: 0, end: 20, text: "Hello", audioPath: "")
        let last = TranscriptChunk(id: 2, segmentID: 1, start: 40, end: 50, text: "Later", audioPath: "")
        let opened = RecapConversation(id: "test", startMilliseconds: 0, endMilliseconds: 50_000, lines: [first, last])
        let trimmed = RecapConversation(id: "test", startMilliseconds: 0, endMilliseconds: 20_000, lines: [first])
        let player = RecapPlayer(conversation: opened, playback: nil)
        player.play(from: 45)
        player.update(trimmed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.elapsed, 20)
    }
    func testMemoryControlsSeekPauseAndSpeed() {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 10, end: 20, text: "Hello", audioPath: "")
        let conversation = RecapConversation(id: "test", startMilliseconds: 0, endMilliseconds: 60_000, lines: [line])
        let player = RecapPlayer(conversation: conversation, playback: nil)
        player.seek(10); player.toggle(); XCTAssertEqual(player.currentLine, 1)
        player.advance(seconds: 2); XCTAssertEqual(player.elapsed, 12)
        player.cycleSpeed(); XCTAssertEqual(player.speed, 1.5)
        player.advance(seconds: 2); XCTAssertEqual(player.elapsed, 15)
        player.cycleSpeed(); XCTAssertEqual(player.speed, 2)
        player.cycleSpeed(); XCTAssertEqual(player.speed, 1)
        player.seek(60); XCTAssertEqual(player.elapsed, 60)
        XCTAssertFalse(player.isPlaying)
        player.toggle(); XCTAssertEqual(player.elapsed, 0)
        XCTAssertTrue(player.isPlaying)
        player.setSpeed(2); XCTAssertEqual(player.speed, 2); XCTAssertTrue(player.isPlaying)
        player.pause(); player.advance(seconds: 4); XCTAssertEqual(player.elapsed, 0)
        player.setSpeed(1.5); XCTAssertEqual(player.speed, 1.5); XCTAssertFalse(player.isPlaying)
    }
}

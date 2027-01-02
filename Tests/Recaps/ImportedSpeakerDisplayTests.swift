import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class ImportedSpeakerDisplayTests: XCTestCase {
    private func chunk(_ id: Int64, _ text: String, start: Double = 0, end: Double = 1, segment: Int64 = 1) -> TranscriptChunk {
        TranscriptChunk(id: id, segmentID: segment, start: start, end: end, text: text, audioPath: "")
    }

    private func textImport(_ source: String, hash: String) throws -> (ImportFixture, RecapConversation) {
        let f = try ImportFixture()
        let parsed = try TranscriptParser.parse(pastedText: source)
        let at = Int64((f.now.timeIntervalSince1970 * 1000).rounded())
        _ = try ImportStore(repository: f.repository, now: { f.now }).commitText(parsed, confirmedTime: f.now, door: "paste",
                                                                                 contentHash: hash, bytes: source.utf8.count)
        let builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database, now: { at }), coverage: { _ in nil }, now: { at })
        _ = try builder.drain()
        return (f, try XCTUnwrap(try f.repository.recapConversations().first))
    }

    func testImportedLinesFollowTheParserPrefixRuleAndRejectSparseLabels() {
        let accepted = SpeakerLabels.importedLines(["Nora: Hi.", "Kai: Hello.", "Nora: Bye."])
        XCTAssertEqual(accepted?.map(\.speaker), ["Nora", "Kai", "Nora"])
        XCTAssertEqual(accepted?.map(\.text), ["Hi.", "Hello.", "Bye."])
        // Exactly 60% is accepted; 50% keeps the lines as written.
        XCTAssertEqual(SpeakerLabels.importedLines(["A: one", "B: two", "C: three", "four", "five"])?.map(\.speaker), ["A", "B", "C", nil, nil])
        XCTAssertNil(SpeakerLabels.importedLines(["Nora: one", "Kai: two", "three", "four"]))
        // A line without a name keeps its words; empty lines do not count as unlabelled candidates.
        XCTAssertEqual(SpeakerLabels.importedLines(["Nora: hi", "plain line", "Kai: bye"])?.map(\.text), ["hi", "plain line", "bye"])
        XCTAssertEqual(SpeakerLabels.importedLines(["Nora: hi", "", "Kai: bye"])?.map(\.text), ["hi", "", "bye"])
        // 30 names are accepted; 31 are not.
        let thirty = (1...30).map { "Speaker \($0): line" }
        XCTAssertEqual(SpeakerLabels.importedLines(thirty)?.count, 30)
        XCTAssertNil(SpeakerLabels.importedLines(thirty + ["Speaker 31: line"]))
        XCTAssertNil(SpeakerLabels.importedLines(["No labels here.", "Just words."]))
    }

    func testTextImportGroupsHeadingsAndKeepsStoredTextUntouched() throws {
        let originals = [
            chunk(1, "Nora: Let's plan a picnic.", start: 1), chunk(2, "Nora: Bring sandwiches.", start: 2),
            chunk(3, "Kai: I'll bring a blanket.", start: 3), chunk(4, "Me: I'll check the weather.", start: 4),
            chunk(5, "An unlabelled aside.", start: 5), chunk(6, "Kai: See you Saturday.", start: 6)
        ]
        let display = try XCTUnwrap(ImportedSpeakerDisplay(lines: originals))
        XCTAssertEqual(display.starts, [1, 3, 4, 5, 6], "Consecutive lines by one person share a heading; an unlabelled line starts its own")
        XCTAssertEqual(display.lines[1]?.speaker, "Nora"); XCTAssertEqual(display.lines[2]?.speaker, "Nora")
        XCTAssertEqual(display.lines[2]?.text, "Bring sandwiches.")
        XCTAssertEqual(display.lines[3]?.speaker, "Kai"); XCTAssertEqual(display.lines[3]?.text, "I'll bring a blanket.")
        XCTAssertEqual(display.lines[4]?.speaker, "Me"); XCTAssertEqual(display.lines[4]?.text, "I'll check the weather.")
        XCTAssertNil(display.lines[5]?.speaker); XCTAssertEqual(display.lines[5]?.text, "An unlabelled aside.")
        XCTAssertEqual(originals.map(\.text), ["Nora: Let's plan a picnic.", "Nora: Bring sandwiches.", "Kai: I'll bring a blanket.",
                                                "Me: I'll check the weather.", "An unlabelled aside.", "Kai: See you Saturday."],
                       "Display never rewrites the stored lines")
        let nora = try XCTUnwrap(display.speaker(for: originals[0]))
        XCTAssertEqual(nora.displayLabel, "Nora"); XCTAssertFalse(nora.isOwner); XCTAssertNil(nora.personID); XCTAssertTrue(nora.turnIDs.isEmpty)
        let me = try XCTUnwrap(display.speaker(for: originals[3]))
        XCTAssertEqual(me.displayLabel, "Me"); XCTAssertTrue(me.isOwner); XCTAssertNil(me.personID); XCTAssertTrue(me.turnIDs.isEmpty)
        XCTAssertNil(display.speaker(for: originals[4]), "A line without a name keeps today's Unknown heading")
        // When the prefix rule rejects the transcript, the display keeps today's behavior.
        XCTAssertNil(ImportedSpeakerDisplay(lines: [chunk(1, "Nora: one"), chunk(2, "two"), chunk(3, "three"), chunk(4, "four")]))
        // Recordings and Claude imports take their own speaker path.
        let recording = RecapConversation(id: "r", startMilliseconds: 0, endMilliseconds: 4_000, lines: originals)
        XCTAssertNil(ImportedSpeakerDisplay(conversation: recording))
        var claude = recording; claude.isText = true; claude.fromClaude = true
        XCTAssertNil(ImportedSpeakerDisplay(conversation: claude))
        var text = recording; text.isText = true
        XCTAssertNotNil(ImportedSpeakerDisplay(conversation: text))
    }

    @MainActor func testTextImportTranscriptShowsEachNameOnceAsTheHeading() async throws {
        let lines = [
            TranscriptChunk(id: 1, segmentID: 1, start: 100, end: 105, text: "Nora: Let's plan a neighborhood picnic.", audioPath: ""),
            TranscriptChunk(id: 2, segmentID: 1, start: 106, end: 110, text: "Nora: Bring sandwiches and fruit.", audioPath: ""),
            TranscriptChunk(id: 3, segmentID: 1, start: 111, end: 115, text: "Kai: I'll bring a blanket.", audioPath: ""),
            TranscriptChunk(id: 4, segmentID: 1, start: 116, end: 120, text: "Me: I'll check the weather.", audioPath: "")
        ]
        let card = RecapConversation(id: "import-picnic", startMilliseconds: 100_000, endMilliseconds: 120_000, lines: lines, importID: 1, isText: true)
        let root = NavigationStack { RecapView(conversation: card, playback: nil, openMode: .transcript) }
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(400))
            let nodes = LiveAccessibility.elements(in: view)
            let labels = nodes.map(\.label)
            XCTAssertEqual(labels.filter { $0 == "Nora" }.count, 1, "Two Nora lines share one heading: \(labels)")
            XCTAssertEqual(labels.filter { $0 == "Kai" }.count, 1, labels.joined(separator: " | "))
            XCTAssertEqual(labels.filter { $0 == "Me" }.count, 1, labels.joined(separator: " | "))
            XCTAssertFalse(labels.contains("Unknown"), labels.joined(separator: " | "))
            XCTAssertTrue(nodes.contains { $0.isButton && $0.label.contains("Let's plan a neighborhood picnic.") }, labels.joined(separator: " | "))
            XCTAssertTrue(nodes.contains { $0.isButton && $0.label.contains("Bring sandwiches and fruit.") })
            XCTAssertTrue(nodes.contains { $0.isButton && $0.label.contains("I'll bring a blanket.") })
            XCTAssertTrue(nodes.contains { $0.isButton && $0.label.contains("I'll check the weather.") })
            XCTAssertFalse(labels.contains { $0.contains("Nora:") || $0.contains("Kai:") || $0.contains("Me:") },
                           "The name is not repeated in the line: \(labels)")
        }
    }

    @MainActor func testRecordingsAndClaudeKeepTheirExistingTranscript() async throws {
        let lines = [
            TranscriptChunk(id: 1, segmentID: 1, start: 100, end: 105, text: "Nora: A line as stored.", audioPath: "fixture"),
            TranscriptChunk(id: 2, segmentID: 1, start: 106, end: 110, text: "Kai: Another line.", audioPath: "fixture")
        ]
        let claude = RecapConversation(id: "claude-1", startMilliseconds: 100_000, endMilliseconds: 110_000, lines: lines, importID: 1, isText: true, fromClaude: true)
        let recording = RecapConversation(id: "audio-1", startMilliseconds: 100_000, endMilliseconds: 110_000, lines: lines)
        for card in [recording, claude] {
            let root = NavigationStack { RecapView(conversation: card, playback: nil, openMode: .transcript) }
            try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
                try await Task.sleep(for: .milliseconds(350))
                let labels = LiveAccessibility.elements(in: view).map(\.label)
                XCTAssertTrue(labels.contains("Unknown"), "\(card.id): \(labels)")
                XCTAssertTrue(labels.contains { $0.contains("Nora: A line as stored.") }, "\(card.id): \(labels)")
                XCTAssertTrue(labels.contains { $0.contains("Kai: Another line.") }, "\(card.id): \(labels)")
                XCTAssertFalse(labels.contains("Nora"), "\(card.id): \(labels)")
            }
        }
    }

    @MainActor func testSearchFocusAndSelectionHitTheRightTextImportLineWithoutPrefix() async throws {
        let lines = [
            TranscriptChunk(id: 1, segmentID: 7, start: 100, end: 105, text: "Nora: First line.", audioPath: ""),
            TranscriptChunk(id: 2, segmentID: 7, start: 106, end: 110, text: "Nora: Second line.", audioPath: ""),
            TranscriptChunk(id: 3, segmentID: 7, start: 111, end: 115, text: "Kai: The highlighted line.", audioPath: "")
        ]
        let card = RecapConversation(id: "import-focus", startMilliseconds: 100_000, endMilliseconds: 115_000, lines: lines, importID: 1, isText: true, estimated: true)
        let focus = RecapLineFocus(segmentID: 7, startMilliseconds: 111_000)
        XCTAssertEqual(SearchOpening.focusedLine(in: card.lines, focus: focus), 3)
        XCTAssertEqual(RecapLineSelection(anchor: 1, end: 3).lines(in: card.lines).map(\.id), [1, 2, 3], "Selection is by line id, not by visible text")
        XCTAssertEqual(RecapLineSelection(anchor: 1, end: 3).lines(in: card.lines).map(\.text), lines.map(\.text))
        let root = NavigationStack { RecapView(conversation: card, playback: nil, focus: focus) }
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(450))
            let nodes = LiveAccessibility.elements(in: view)
            let selected = nodes.filter { $0.isButton && $0.isSelected && $0.label != "Transcript" }
            XCTAssertEqual(selected.count, 1, selected.map(\.description).joined(separator: " | "))
            XCTAssertTrue(selected[0].label.contains("The highlighted line."), selected[0].label)
            XCTAssertFalse(selected[0].label.contains("Kai:") || selected[0].label.contains("Nora:"), selected[0].label)
            XCTAssertFalse(nodes.map(\.label).contains("Unknown"))
        }
    }

    @MainActor func testCorrectingATextImportLineKeepsTheHeadingAndPrefix() async throws {
        let f = try ImportFixture()
        let source = "Nora: Let's plan a picnic.\nKai: I'll bring a blanket."
        let parsed = try TranscriptParser.parse(pastedText: source)
        let at = Int64((f.now.timeIntervalSince1970 * 1000).rounded())
        _ = try ImportStore(repository: f.repository, now: { f.now }).commitText(parsed, confirmedTime: f.now, door: "paste",
                                                                                 contentHash: "first-run-correction", bytes: source.utf8.count)
        let builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database, now: { at }), coverage: { _ in nil }, now: { at })
        _ = try builder.drain()
        let before = try XCTUnwrap(try f.repository.recapConversations().first)
        XCTAssertTrue(before.isText)
        let conversationID = try XCTUnwrap(before.conversationID)
        let noraLine = before.lines[0]
        XCTAssertEqual(noraLine.text, "Nora: Let's plan a picnic.")
        XCTAssertEqual(ImportedSpeakerDisplay(conversation: before)?.lines[noraLine.id]?.text, "Let's plan a picnic.")

        try await f.storage.database.queue.write { db in
            try TranscriptCorrections.apply(db, conversation: conversationID, chunkID: noraLine.id, oldWords: "plan", newWords: "organize", scope: .line, now: at + 1)
        }
        let after = try XCTUnwrap(try f.repository.recapConversations().first)
        let corrected = after.lines[0]
        XCTAssertEqual(corrected.text, "Nora: Let's organize a picnic.", "The stored prefix stays, so the name is not lost")
        XCTAssertEqual(TranscriptCorrectionSheet.spokenText(corrected.text), "Let's organize a picnic.")
        let display = try XCTUnwrap(ImportedSpeakerDisplay(conversation: after))
        XCTAssertEqual(display.lines[corrected.id]?.speaker, "Nora")
        XCTAssertEqual(display.lines[corrected.id]?.text, "Let's organize a picnic.")
        XCTAssertTrue(display.starts.contains(corrected.id), "The corrected line still has its heading")
        XCTAssertEqual(display.lines[after.lines[1].id]?.speaker, "Kai")
        XCTAssertEqual(after.lines[1].text, "Kai: I'll bring a blanket.")
        // The sheet and the transcript both show the corrected words without the prefix.
        let root = NavigationStack { RecapView(conversation: after, playback: nil, openMode: .transcript) }
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(400))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains("Nora"), labels.joined(separator: " | "))
            XCTAssertTrue(labels.contains { $0.contains("Let's organize a picnic.") })
            XCTAssertFalse(labels.contains { $0.contains("Nora:") })
        }
    }

    @MainActor func testCorrectionPreviewOnlyStripsConfirmedImportedPrefix() async throws {
        let db = try RecapDatabase(path: ":memory:")
        let recording = TranscriptChunk(id: 1, segmentID: 1, start: 1, end: 2, text: "Reminder: bring the documents", audioPath: "fixture")
        let recordingSheet = TranscriptCorrectionSheet(line: recording, conversation: 1, database: db, speaker: nil, time: nil, play: {}, saved: {})
        try await LiveAccessibility.host(recordingSheet, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(350))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Reminder: bring the documents") }, "A recording keeps its colon text in the preview: \(labels.joined(separator: " | "))")
        }
        let importedLine = TranscriptChunk(id: 2, segmentID: 1, start: 1, end: 2, text: "Nora: Let's organize a picnic.", audioPath: "")
        let importedSheet = TranscriptCorrectionSheet(line: importedLine, displayText: "Let's organize a picnic.", conversation: 1, database: db, speaker: "Nora", time: nil, play: {}, saved: {})
        try await LiveAccessibility.host(importedSheet, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(350))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Let's organize a picnic.") }, labels.joined(separator: " | "))
            XCTAssertFalse(labels.contains { $0.contains("Nora:") }, labels.joined(separator: " | "))
        }
    }

    @MainActor func testTextImportSeparateModeKeepsWholeLinesBecauseSentencesSkipImports() async throws {
        let source = "Nora: First sentence here. Second sentence here.\nKai: Another line entirely."
        let (f, card) = try textImport(source, hash: "separate-two-lines")
        XCTAssertTrue(card.isText)
        XCTAssertEqual(card.lines.count, 2)
        XCTAssertFalse(card.canSeparate, "Import cards do not expose Separate: TranscriptRepository sets canSeparate only on pendant cards")
        let canCut = try await f.storage.database.queue.read { db in try TranscriptCut.canSeparate(db, lines: card.lines) }
        XCTAssertTrue(canCut, "TranscriptCut itself has a cut point between the two lines")
        let sentences = try await f.storage.database.queue.read { db in try TranscriptCut.sentences(db, lines: card.lines) }
        XCTAssertTrue(sentences.isEmpty, "Imports are never split into sentence rows, so each Separate row is one whole line")
        let root = NavigationStack { RecapView(conversation: card, playback: nil, openMode: .separate) }
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(400))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("First sentence here. Second sentence here.") }, labels.joined(separator: " | "))
            XCTAssertTrue(labels.contains { $0.contains("Another line entirely.") }, labels.joined(separator: " | "))
            XCTAssertFalse(labels.contains { $0.contains("Nora:") || $0.contains("Kai:") }, labels.joined(separator: " | "))
        }
        let (singleF, single) = try textImport("Nora: Only one line with two sentences. It stays whole.", hash: "separate-one-line")
        XCTAssertEqual(single.lines.count, 1)
        XCTAssertFalse(single.canSeparate, "A one-line text import is not offered Separate")
        let singleCanCut = try await singleF.storage.database.queue.read { db in try TranscriptCut.canSeparate(db, lines: single.lines) }
        XCTAssertFalse(singleCanCut, "A one-line import has no cut point")
    }

    @MainActor func testImportedNamesAreNotVoicesAndNeverOfferWhoSaidThis() throws {
        let display = try XCTUnwrap(ImportedSpeakerDisplay(lines: [chunk(1, "Nora: Hello."), chunk(2, "Kai: Hi.")]))
        let speaker = try XCTUnwrap(display.speaker(for: chunk(1, "Nora: Hello.")))
        XCTAssertNil(speaker.personID)
        XCTAssertFalse(speaker.hasCleanClip, "An imported name has no voice clip")
        XCTAssertFalse(RecapView.offersLineVoice(speaker: speaker, imported: true), "Imported names never offer Who Said This?")
        XCTAssertTrue(RecapView.offersLineVoice(speaker: speaker, imported: false), "The mixed-voice rule still applies to a real unnamed voice")
    }
}

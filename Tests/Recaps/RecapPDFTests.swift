import XCTest
import PDFKit
@testable import Recap

/// PDF1: the shared recap PDF carries the recap's content, shows bold without markers, and paginates.
final class RecapPDFTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!, us = Locale(identifier: "en_US")

    /// A card with its written recap: a title alone, without a gist, is still "Writing recap…" (`hasFinalRecap`).
    private func card(lineCount: Int = 2) -> RecapConversation {
        let start = Int64(1_794_000_000_000)
        let lines = (0..<lineCount).map { index in
            TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: Double(start) / 1000 + Double(index * 20),
                            end: Double(start) / 1000 + Double(index * 20 + 5),
                            text: index == 0 ? "Cedar boards cost $4,800." : "Line \(index) about the deck and the stairs we planned.", audioPath: "")
        }
        return RecapConversation(id: "c", startMilliseconds: start, endMilliseconds: start + Int64(max(120, lineCount * 20)) * 1000,
                                 lines: lines, conversationID: 1, aiTitle: "Deck plans", aiGist: "We chose cedar for the deck.")
    }
    private func item(_ n: Int, kind: String, text: String, person: String? = nil, topic: String? = nil, state: String = "open") -> ProcessingStore.Item {
        ProcessingStore.Item(id: Int64(n), uid: "u\(n)", conversationID: 1, runID: 1, kind: kind, text: text, evidence: "", direction: kind == "promise" ? "i_owe" : "none",
                             personID: person == nil ? nil : 1, personName: person, threadID: topic == nil ? nil : 1, threadTitle: topic, dueDate: "",
                             confidence: "high", ownerState: state, ownerAt: nil, lastSeenRunID: nil, dupOf: nil, sources: [])
    }
    private func text(_ data: Data) throws -> (pages: Int, text: String) {
        let document = try XCTUnwrap(PDFDocument(data: data))
        let joined = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }.joined(separator: "\n")
        // PDFKit may return any Unicode space between words; compare on single plain spaces.
        let flat = joined.unicodeScalars.map { $0.properties.isWhitespace ? " " : String($0) }.joined()
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return (document.pageCount, flat)
    }

    func testRecapAloneCarriesHeaderSummaryAndFollowUpsButNoTranscript() throws {
        let detail = ProcessingStore.RecapDetail(gist: "We chose **cedar** for the deck.", items: [
            item(1, kind: "fact", text: "Cedar costs $4,800.", person: "Dan", topic: "Cedar boards"),
            item(2, kind: "promise", text: "Send Dan photos.", person: "Dan"),
            item(3, kind: "fact", text: "Dropped one", state: "dropped")])
        let data = try RecapPDF.render(card(), detail: detail, timeZone: utc, locale: us)
        let result = try text(data)
        XCTAssertEqual(result.pages, 1)
        XCTAssertTrue(result.text.contains("Deck plans"))
        XCTAssertTrue(result.text.contains("We chose cedar for the deck."))
        XCTAssertFalse(result.text.contains("**"), "bold shows as bold, never as markers")
        XCTAssertTrue(result.text.contains("Cedar costs $4,800."))
        XCTAssertTrue(result.text.contains("Send Dan photos."), "the follow-up is a row of the table")
        XCTAssertTrue(result.text.contains("Dan"), "the header names the people")
        XCTAssertFalse(result.text.contains("RECAP"), "no label: the file is a recap")
        XCTAssertFalse(result.text.contains("Cedar boards cost $4,800."), "the transcript is off by default")
        XCTAssertFalse(result.text.contains("Dropped one"))
    }

    func testRecapWithTranscriptAddsTheAppendixOnItsOwnPageWithSpeakers() throws {
        let detail = ProcessingStore.RecapDetail(gist: "We chose cedar for the deck.", items: [])
        let conversation = card()
        let start = conversation.startMilliseconds
        let lines = [RecapPDFLayout.Line(speaker: "Priya", start: start, text: "Cedar boards cost $4,800."),
                     RecapPDFLayout.Line(speaker: "Priya", start: start + 20_000, text: "And the stairs too."),
                     RecapPDFLayout.Line(speaker: "Me", start: start + 40_000, text: "Agreed.")]
        let alone = try text(RecapPDF.render(conversation, detail: detail, timeZone: utc, locale: us))
        let data = try RecapPDF.render(conversation, detail: detail, options: .init(includeTranscript: true), transcript: lines, timeZone: utc, locale: us)
        let result = try text(data)
        XCTAssertEqual(result.pages, alone.pages + 1, "the appendix starts its own page")
        let document = try XCTUnwrap(PDFDocument(data: data))
        let appendix = try XCTUnwrap(document.page(at: document.pageCount - 1)?.string)
        XCTAssertTrue(appendix.contains("Transcript"))
        XCTAssertTrue(appendix.contains("Priya"))
        XCTAssertTrue(appendix.contains("Me"))
        XCTAssertTrue(result.text.contains("Cedar boards cost $4,800. And the stairs too."), "one turn per speaker, not one row per line")
    }

    func testPaperFollowsTheRegion() throws {
        let a4 = try XCTUnwrap(PDFDocument(data: RecapPDF.render(card(), detail: .init(gist: "Gist"), timeZone: utc, locale: Locale(identifier: "en_GB"))))
        let letter = try XCTUnwrap(PDFDocument(data: RecapPDF.render(card(), detail: .init(gist: "Gist"), timeZone: utc, locale: us)))
        XCTAssertEqual(a4.page(at: 0)?.bounds(for: .mediaBox).size.width ?? 0, 595.28, accuracy: 0.5)
        XCTAssertEqual(a4.page(at: 0)?.bounds(for: .mediaBox).size.height ?? 0, 841.89, accuracy: 0.5)
        XCTAssertEqual(letter.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 612, height: 792))
    }

    func testLongTranscriptFlowsOntoMorePages() throws {
        let data = try RecapPDF.render(card(lineCount: 400), detail: .init(), options: .init(includeTranscript: true), timeZone: utc, locale: us)
        let result = try text(data)
        XCTAssertGreaterThan(result.pages, 2)
        XCTAssertTrue(result.text.contains("Line 1 about the deck"))
        XCTAssertTrue(result.text.contains("Line 399 about the deck"), "nothing is cut at a page end")
    }

    func testLongFollowUpTableAndOneVeryLongTurnStayWhole() throws {
        let items = (1...80).map { item($0, kind: "promise", text: "Follow-up number \($0) for the deck.") }
        let conversation = card()
        let monologue = (1...900).map { "word\($0)" }.joined(separator: " ")
        let data = try RecapPDF.render(conversation, detail: .init(gist: "Gist", items: items), options: .init(includeTranscript: true),
                                       transcript: [RecapPDFLayout.Line(speaker: "Dan", start: conversation.startMilliseconds, text: monologue)],
                                       timeZone: utc, locale: us)
        let result = try text(data)
        XCTAssertTrue(result.text.contains("Follow-up number 1 for the deck."))
        XCTAssertTrue(result.text.contains("Follow-up number 80 for the deck."))
        XCTAssertTrue(result.text.contains("word1 "))
        XCTAssertTrue(result.text.contains("word900"), "a turn longer than a page continues on the next")
        XCTAssertGreaterThan(result.pages, 3)
    }

    func testOneFollowUpLongerThanAPageFlowsWithoutLosingText() throws {
        let words = (1...1_200).map { "taskword\($0)" }.joined(separator: " ")
        let data = try RecapPDF.render(card(), detail: .init(gist: "Gist", items: [item(1, kind: "promise", text: words)]),
                                      timeZone: utc, locale: us)
        let result = try text(data)
        XCTAssertGreaterThan(result.pages, 1)
        XCTAssertTrue(result.text.contains("taskword1 "))
        XCTAssertTrue(result.text.contains("taskword1200"), "a single follow-up continues in rows on later pages")
    }

    /// Preparing a second share must not delete the file a first share sheet or extension is still reading.
    func testPreparingASecondShareKeepsTheFirstShareFile() async throws {
        let detail = ProcessingStore.RecapDetail(gist: "We chose cedar for the deck.")
        let first = try await RecapPDFShare(conversation: card(), detail: detail).prepared()
        let second = try await RecapPDFShare(conversation: card(), detail: detail, includeTranscript: true).prepared()
        defer { try? FileManager.default.removeItem(at: first.deletingLastPathComponent()); try? FileManager.default.removeItem(at: second.deletingLastPathComponent()) }
        XCTAssertNotEqual(first.deletingLastPathComponent(), second.deletingLastPathComponent())
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testFileNameIsReadableAndSafe() {
        XCTAssertEqual(RecapPDF.fileName("Deck plans: 5/28"), "Deck plans 5 28.pdf")
        XCTAssertEqual(RecapPDF.fileName("  \n "), "Recap.pdf")
        XCTAssertLessThanOrEqual(RecapPDF.fileName(String(repeating: "a", count: 200)).count, 84)
    }
}

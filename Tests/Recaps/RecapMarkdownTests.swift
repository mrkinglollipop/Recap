import XCTest
@testable import Recap

final class RecapMarkdownTests: XCTestCase {
    private func card(estimated: Bool = false) -> RecapConversation {
        let start = Int64(1_794_000_000_000)
        let lines = [TranscriptChunk(id: 1, segmentID: 1, start: Double(start) / 1000, end: Double(start) / 1000 + 5, text: "Cedar boards cost $4,800.", audioPath: ""),
                     TranscriptChunk(id: 2, segmentID: 1, start: Double(start) / 1000 + 65, end: Double(start) / 1000 + 70, text: "I will send\nthe photos.", audioPath: "")]
        return RecapConversation(id: "c", startMilliseconds: start, endMilliseconds: start + 120_000, lines: lines,
                                 conversationID: 1, aiTitle: "Deck plans", estimated: estimated)
    }
    private func item(_ n: Int, kind: String, text: String, person: String? = nil, topic: String? = nil, state: String = "open", dup: Int64? = nil) -> ProcessingStore.Item {
        ProcessingStore.Item(id: Int64(n), uid: "u\(n)", conversationID: 1, runID: 1, kind: kind, text: text, evidence: "", direction: kind == "promise" ? "i_owe" : "none",
                             personID: person == nil ? nil : 1, personName: person, threadID: topic == nil ? nil : 1, threadTitle: topic, dueDate: "",
                             confidence: "high", ownerState: state, ownerAt: nil, lastSeenRunID: nil, dupOf: dup, sources: [])
    }
    private let utc = TimeZone(identifier: "UTC")!, us = Locale(identifier: "en_US")

    func testRecapHasEverySection() {
        let detail = ProcessingStore.RecapDetail(gist: "Boards and photos.", items: [
            item(1, kind: "fact", text: "Cedar costs $4,800.", person: "Dan", topic: "Cedar boards"),
            item(2, kind: "promise", text: "Send Dan photos.", person: "Dan"),
            item(3, kind: "decision", text: "Five-foot stairs."),
            item(4, kind: "fact", text: "Dropped one", state: "dropped"),
            item(5, kind: "fact", text: "Dup one", dup: 1)])
        let md = RecapMarkdown.recap(card(), detail: detail, timeZone: utc, locale: us)
        XCTAssertTrue(md.hasPrefix("# Writing recap…\n\n"))
        XCTAssertTrue(md.contains("Boards and photos."))
        XCTAssertTrue(md.contains("## Cedar boards\n\n- Cedar costs $4,800."))
        XCTAssertTrue(md.contains("## Commitments\n\n- Send Dan photos. (you)"))
        XCTAssertTrue(md.contains("## Decisions\n\n- Five-foot stairs."))
        XCTAssertTrue(md.contains("## People\n\n- Dan\n"))
        XCTAssertTrue(md.contains("## Topics\n\n- Cedar boards\n"))
        XCTAssertFalse(md.contains("Dropped one")); XCTAssertFalse(md.contains("Dup one"))
        XCTAssertTrue(md.contains("**9:20\u{202F}PM** Cedar boards cost $4,800."))
        XCTAssertTrue(md.contains("**9:21\u{202F}PM** I will send the photos."))
        XCTAssertTrue(md.contains("2:00"), "length in the date line")
        XCTAssertTrue(md.hasSuffix("\n"))
    }
    func testDateLineHasDayAndTime() {
        let md = RecapMarkdown.recap(card(), detail: .init(), timeZone: utc, locale: us)
        let date = md.components(separatedBy: "\n")[2]
        XCTAssertTrue(date.contains("2026") && (date.contains("AM") || date.contains("PM")), date)
    }
    func testNoSummaryStillGivesTitleAndTranscript() {
        let md = RecapMarkdown.recap(card(), detail: .init(), timeZone: utc, locale: us)
        XCTAssertFalse(md.contains("## People")); XCTAssertFalse(md.contains("## Topics"))
        XCTAssertTrue(md.contains("## Transcript"))
    }
    func testTextImportOmitsTimestamps() {
        let md = RecapMarkdown.recap(card(estimated: true), detail: .init(), timeZone: utc, locale: us)
        XCTAssertFalse(md.contains("**")); XCTAssertTrue(md.contains("Cedar boards cost $4,800."))
    }
    func testDay() {
        let page = DayPageContent(title: "Yesterday", meta: "3 conversations · 12 min", paragraph: "A busy day.",
                                  sections: [.init(title: "Deck", lines: [.init(text: "Chose stairs.", moment: nil)]), .init(title: "Empty", lines: [])])
        let md = RecapMarkdown.day(page)
        XCTAssertEqual(md, "# Yesterday\n\n*3 conversations · 12 min*\n\nA busy day.\n\n## Deck\n\n- Chose stairs.\n")
    }
    func testDayIncludesEveryAlsoNotedLineAfterThingsToRemember() {
        func note(_ text: String) -> DayPageContent.Remembered { .init(line: DayPageContent.Line(text: text, moment: nil), detail: "") }
        let page = DayPageContent(title: "Today", meta: "", paragraph: nil,
                                  sections: [.init(title: "Deck", lines: [.init(text: "Chose stairs.", moment: nil)])],
                                  remember: [note("Call the vet.")],
                                  alsoNoted: ["One", "Two", "Three", "Four"].map(note))
        XCTAssertEqual(RecapMarkdown.day(page),
                       "# Today\n\n## Things to Remember\n\n- Call the vet.\n\n## Also noted\n\n- One\n- Two\n- Three\n- Four\n\n## Deck\n\n- Chose stairs.\n")
    }
    func testFileName() {
        XCTAssertEqual(RecapMarkdown.fileName("Deck plans: 5/28!"), "deck-plans-5-28.md")
        XCTAssertEqual(RecapMarkdown.fileName("???"), "recap.md")
        XCTAssertTrue(RecapMarkdown.fileName(String(repeating: "a", count: 200)).count <= 63)
    }
    /// Two recaps with the same title share a file name; each share must still write its own file.
    func testTwoSharesWithTheSameTitleWriteSeparateFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = RecapMarkdown.fileName("Deck plans")
        let first = try MarkdownShare(text: "first recap", fileName: name).writeTemporaryFile(in: root)
        let second = try MarkdownShare(text: "second recap", fileName: name).writeTemporaryFile(in: root)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "deck-plans.md")
        XCTAssertEqual(second.lastPathComponent, "deck-plans.md")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first recap")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second recap")
    }
}

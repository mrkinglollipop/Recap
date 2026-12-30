import XCTest
@testable import Recap

/// Small additions G: the PDF's layout decisions, without drawing.
final class RecapPDFLayoutTests: XCTestCase {
    typealias Layout = RecapPDFLayout

    func testPaperFollowsTheRegion() {
        for region in ["US", "CA", "MX", "PH", "us"] { XCTAssertEqual(Layout.Paper.forRegion(region), .letter, region) }
        for region in ["GB", "DE", "FR", "AU", "JP", "IN", "BR"] { XCTAssertEqual(Layout.Paper.forRegion(region), .a4, region) }
        XCTAssertEqual(Layout.Paper.forRegion(nil), .a4)
        XCTAssertEqual(Layout.Paper.forLocale(Locale(identifier: "en_US")), .letter)
        XCTAssertEqual(Layout.Paper.forLocale(Locale(identifier: "en_GB")), .a4)
        XCTAssertEqual(Layout.Options(paper: .letter).paper(for: Locale(identifier: "de_DE")), .letter, "a caller's choice wins")
        XCTAssertEqual(Layout.Paper.a4.size.width, 595.28, accuracy: 0.01)
        XCTAssertEqual(Layout.Paper.letter.size, CGSize(width: 612, height: 792))
    }

    func testPartsPerShareItem() {
        let recap = Layout.parts(.init(), hasSummary: true, sectionCount: 2, hasFollowUps: true, hasTopics: false, hasTranscript: true)
        XCTAssertEqual(recap, [.header, .summary, .sections, .followUps, .disclaimer], "Recap: summary first, no transcript")
        let full = Layout.parts(.init(includeTranscript: true), hasSummary: true, sectionCount: 2, hasFollowUps: true, hasTopics: true, hasTranscript: true)
        XCTAssertEqual(full, [.header, .summary, .sections, .followUps, .topics, .disclaimer, .transcript], "Recap with Transcript: the appendix last")
        let unwritten = Layout.parts(.init(includeTranscript: true), hasSummary: false, sectionCount: 0, hasFollowUps: false, hasTopics: false, hasTranscript: true)
        XCTAssertEqual(unwritten, [.header, .transcript], "no recap text, no disclaimer")
        XCTAssertEqual(Layout.parts(.init(includeTranscript: true), hasSummary: true, sectionCount: 0, hasFollowUps: false, hasTopics: false, hasTranscript: false),
                       [.header, .summary, .disclaimer], "nothing to append when there is no transcript")
    }

    func testHeaderHasTheFourFactsThatAreKnown() {
        XCTAssertEqual(Layout.facts(date: "Thursday 20 November 2026", time: "2:14 – 2:52 PM · 38 min", place: "Home", people: ["Priya", "Jonah"]).map(\.label),
                       ["Date", "Time", "Place", "People"])
        let sparse = Layout.facts(date: "Thursday 20 November 2026", time: nil, place: "  ", people: ["Dan"])
        XCTAssertEqual(sparse, [.init(label: "Date", value: "Thursday 20 November 2026"), .init(label: "With", value: "Dan")])
    }

    func testTurnsJoinASpeakersLinesAndReadValidatedImportedLabels() {
        let turns = Layout.turns([
            .init(speaker: "Priya", start: 1, text: "The drawings came back."),
            .init(speaker: "Priya", start: 2, text: " This is the L-shape. "),
            .init(speaker: "Me", start: 3, text: "Agreed."),
            .init(speaker: nil, start: 4, text: "Jonah: How wide is it?"),
            .init(speaker: nil, start: 5, text: "Jonah: It is three metres."),
            .init(speaker: nil, start: 6, text: "Alex: That works.")])
        XCTAssertEqual(turns, [
            .init(speaker: "Priya", start: 1, text: "The drawings came back. This is the L-shape."),
            .init(speaker: "Me", start: 3, text: "Agreed."),
            .init(speaker: "Jonah", start: 4, text: "How wide is it? It is three metres."),
            .init(speaker: "Alex", start: 6, text: "That works.")])
    }

    func testTurnsPreservePrefixesWhenTheImportLabelRuleRejectsThem() {
        let turns = Layout.turns([
            .init(speaker: nil, start: 1, text: "We reviewed the revised budget."),
            .init(speaker: nil, start: 2, text: "Note: remember the revised budget."),
            .init(speaker: nil, start: 3, text: "Then we agreed on next steps.")])
        XCTAssertEqual(turns, [
            .init(speaker: nil, start: 1, text: "We reviewed the revised budget."),
            .init(speaker: nil, start: 2, text: "Note: remember the revised budget."),
            .init(speaker: nil, start: 3, text: "Then we agreed on next steps.")])
    }

    /// A long recap: a title kept with its header, sections whose headings are kept with their first point, a
    /// follow-up table longer than a page, and the transcript appendix.
    func testPaginationOfALongRecap() {
        var units: [Layout.Unit] = [.init(height: 34, keepWithNext: true), .init(height: 52, spaceBefore: 12), .init(height: 90, spaceBefore: 18)]
        for section in 0..<9 {
            units.append(.init(height: 18, spaceBefore: 20, keepWithNext: true))
            for point in 0..<(5 + section % 4) { units.append(.init(height: point % 3 == 0 ? 44 : 28, spaceBefore: 7)) }
        }
        units.append(.init(height: 18, spaceBefore: 20, keepWithNext: true))
        let header = units.count
        units.append(.init(height: 14, spaceBefore: 8, keepWithNext: true))
        for row in 0..<60 { units.append(.init(height: row % 5 == 0 ? 40 : 26, tableHeader: header)) }
        let appendix = units.count
        units.append(.init(height: 60, keepWithNext: true, pageBreakBefore: true))
        for turn in 0..<120 { units.append(.init(height: turn % 7 == 0 ? 250 : 36, spaceBefore: 9)) }
        let pageHeight = Layout.contentSize(.letter).height
        let pages = Layout.paginate(units, pageHeight: pageHeight)

        XCTAssertGreaterThan(pages.count, 8)
        // Every unit once, in order; only table headers repeat.
        XCTAssertEqual(pages.flatMap { $0.filter { !$0.repeated }.map(\.unit) }, Array(units.indices))
        XCTAssertTrue(pages.flatMap { $0 }.filter(\.repeated).allSatisfy { $0.unit == header })
        for (number, page) in pages.enumerated() {
            XCTAssertFalse(page.isEmpty, "page \(number + 1) is empty")
            // Nothing runs past the foot of the page, and nothing overlaps.
            for placement in page { XCTAssertLessThanOrEqual(placement.y + units[placement.unit].height, pageHeight + 0.001, "page \(number + 1)") }
            for (a, b) in zip(page, page.dropFirst()) { XCTAssertGreaterThanOrEqual(b.y, a.y + units[a.unit].height - 0.001) }
            // No heading, title or table header is the last thing on a page.
            if number < pages.count - 1, let last = page.last { XCTAssertFalse(units[last.unit].keepWithNext, "page \(number + 1) ends on a heading") }
            // A page the table continues on starts with its header row again.
            if let first = page.first, let owner = units[first.unit].tableHeader, first.unit != owner || !first.repeated {
                XCTAssertTrue(first.repeated && first.unit == owner, "page \(number + 1) continues the table without its header")
            }
            XCTAssertEqual(page.first?.y, 0, "space above the first unit is dropped at the top of a page")
        }
        // The appendix starts a page.
        XCTAssertTrue(pages.contains { $0.first?.unit == appendix })
    }

    func testKeptRunMovesWithItsUnitAndTallUnitGetsItsOwnPage() {
        let units: [Layout.Unit] = [.init(height: 600), .init(height: 20, spaceBefore: 10, keepWithNext: true), .init(height: 60, spaceBefore: 5),
                                    .init(height: 900), .init(height: 10)]
        let pages = Layout.paginate(units, pageHeight: 664)
        XCTAssertEqual(pages.map { $0.map(\.unit) }, [[0], [1, 2], [3], [4]])
        XCTAssertEqual(pages[1].map(\.y), [0, 25])
    }
}

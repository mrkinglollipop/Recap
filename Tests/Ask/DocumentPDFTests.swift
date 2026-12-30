import XCTest
import PDFKit
@testable import Recap

final class DocumentPDFTests: XCTestCase {
    /// The kind's own object, as F2 stores it: refs already `aN`, a top-level `sources`.
    private func spec(_ blocks: [[String: Any]], sources: [String]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["blocks": blocks, "sources": sources], options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
    private func block(_ style: String, _ text: String, _ sources: [String] = []) -> [String: Any] { ["style": style, "text": text, "sources": sources] }

    /// Collapses every run of Unicode whitespace (U+00A0 and U+202F included) into one space.
    private func collapse(_ text: String) -> String {
        var out = "", pending = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar == "\u{00A0}" || scalar == "\u{202F}" { pending = true; continue }
            if pending, !out.isEmpty { out.append(" ") }
            pending = false
            out.unicodeScalars.append(scalar)
        }
        return out
    }
    private func pages(_ data: Data) throws -> [String] {
        let document = try XCTUnwrap(PDFDocument(data: data))
        return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    private var goldenSpec: String {
        get throws {
            try spec([
                block("heading1", "Site visit summary", ["a1"]),
                block("paragraph", "The deck needs new footings. Accents: café, naïve, Zürich; Ελληνικά; Привет мир; ありがとう; 本語のテキスト.", ["a1", "a2"]),
                block("heading2", "Decisions"),
                block("numbered", "Order lumber"),
                block("numbered", "Book inspector", ["a2"]),
                block("paragraph", "Between the two runs."),
                block("numbered", "Pour footings"),
                block("numbered", "Backfill"),
                block("bullet", "Dan owns the permit [a3]", ["a3"]),
                block("quote", "Measure twice, pour once.", ["a1"]),
            ], sources: ["a1", "a2", "a3"])
        }
    }

    func testGoldenDocumentText() throws {
        let fixture = try MadeFixture()
        let spec = try goldenSpec
        let item = try fixture.item(try fixture.add(.document, title: "Site visit — Zürich", spec: spec, anchors: fixture.threeAnchors))
        let labels = try fixture.labeler.labels(for: item.sources)
        let data = try DocumentPDF.render(title: item.title, spec: try XCTUnwrap(decode(spec)), labels: labels, version: 1)
        let text = collapse(try pages(data).joined(separator: " "))
        XCTAssertEqual(text, golden)
        XCTAssertFalse(text.contains("MUST-NOT-APPEAR"), "a quote never reaches a file")
        XCTAssertFalse(text.contains("secret gist"), "only the title is read from a summary")
    }

    /// Taken from a first run and read against the fixture line by line: the title; the heading with its ref; the
    /// paragraph (accents, Greek, Cyrillic, Japanese) with its two appended refs; "Decisions"; a numbered run of two,
    /// a paragraph, a second run that restarts at 1; a bullet whose inline [a3] is not repeated; a quote with its
    /// ref; then the Sources lines in numeric order, the third from a time-unknown import.
    /// (PDFKit extracts 日 as the Kangxi radical U+2F47, so the fixture avoids that one character.)
    private let golden = "Site visit — Zürich Site visit summary [a1] The deck needs new footings. Accents: café, naïve, Zürich; Ελληνικά; Привет мир; ありがとう; 本語のテキスト. [a1][a2] Decisions 1. Order lumber 2. Book inspector [a2] Between the two runs. 1. Pour footings 2. Backfill • Dan owns the permit [a3] Measure twice, pour once. [a1] Sources a1 · Nov 3, 2026 · 3:15 PM · Deck planning a2 · Nov 4, 2026 · 9:05 AM · Footings review a3 · Time unknown · Pasted site notes"

    private func decode(_ spec: String) throws -> DocumentSpec? {
        if case .document(let document) = try MadeSpec.decode(kind: .document, spec: spec, specVersion: 1) { return document }
        return nil
    }

    func testPageSizeInfoAndOrder() throws {
        let fixture = try MadeFixture()
        let spec = try goldenSpec
        let uid = try fixture.add(.document, title: "Site visit — Zürich", spec: spec, anchors: fixture.threeAnchors)
        let item = try fixture.item(uid)
        let labels = try fixture.labeler.labels(for: item.sources)
        let data = try DocumentPDF.render(title: item.title, spec: try XCTUnwrap(decode(spec)), labels: labels, version: 1)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let box = try XCTUnwrap(document.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(box.size, CGSize(width: 612, height: 792))
        let attributes = document.documentAttributes ?? [:]
        XCTAssertEqual(attributes[PDFDocumentAttribute.titleAttribute] as? String, "Site visit — Zürich")
        XCTAssertEqual(attributes[PDFDocumentAttribute.creatorAttribute] as? String, "Recap")
        XCTAssertNil(attributes[PDFDocumentAttribute.authorAttribute])
        XCTAssertNil(attributes[PDFDocumentAttribute.subjectAttribute])
        XCTAssertNil(attributes[PDFDocumentAttribute.keywordsAttribute])
        print("F3 PDF document info (Core Graphics adds the producer and dates): \(attributes)")
        // Order: title, blocks, refs, Sources heading, then the lines.
        let text = collapse(try pages(data).joined(separator: " "))
        let order = ["Site visit — Zürich", "Site visit summary", "[a1]", "Decisions", "1. Order lumber", "2. Book inspector [a2]", "Between the two runs.",
                     "1. Pour footings", "2. Backfill", "• Dan owns the permit [a3]", "Measure twice, pour once. [a1]", "Sources",
                     "a1 · Nov 3, 2026 · 3:15 PM · Deck planning", "a2 · Nov 4, 2026 · 9:05 AM · Footings review", "a3 · Time unknown · Pasted site notes"]
        var cursor = text.startIndex
        for piece in order {
            guard let found = text.range(of: piece, range: cursor..<text.endIndex) else { return XCTFail("\(piece) not found in order after: \(text[cursor...].prefix(80))") }
            cursor = found.upperBound
        }
        XCTAssertEqual(text.components(separatedBy: "Dan owns the permit [a3]").count, 2, "an inline ref is not repeated")
    }

    /// `a9` is followed by `a10`, never `a10` before `a2`.
    func testTenOrMoreSourcesAreInNumericOrder() throws {
        let fixture = try MadeFixture()
        let spec = try spec([block("paragraph", "One", ["a10", "a2"]), block("paragraph", "Two", ["a1", "a9", "a11"])], sources: ["a12"])
        let uid = try fixture.add(.document, spec: spec, anchors: fixture.twelveAnchors)
        let item = try fixture.item(uid)
        let labels = try fixture.labeler.labels(for: item.sources)
        let data = try DocumentPDF.render(title: item.title, spec: try XCTUnwrap(decode(spec)), labels: labels, version: 1)
        let text = collapse(try pages(data).joined(separator: " "))
        let sources = try XCTUnwrap(text.range(of: "Sources"))
        let tail = String(text[sources.upperBound...])
        let refs = tail.split(separator: " ").filter { $0.hasPrefix("a") && Int($0.dropFirst()) != nil }.map(String.init)
        XCTAssertEqual(refs, ["a1", "a2", "a9", "a10", "a11", "a12"])
        XCTAssertTrue(text.contains("One [a2][a10]"), text)
        XCTAssertTrue(text.contains("Two [a1][a9][a11]"), text)
    }

    func testRefWithoutASourceRowIsLeftOut() throws {
        let fixture = try MadeFixture()
        let spec = try spec([block("paragraph", "Cites a ghost", ["a1", "a7"])], sources: ["a1", "a7"])
        let uid = try fixture.add(.document, spec: spec)
        let item = try fixture.item(uid)
        let data = try DocumentPDF.render(title: item.title, spec: try XCTUnwrap(decode(spec)), labels: try fixture.labeler.labels(for: item.sources), version: 1)
        let text = collapse(try pages(data).joined(separator: " "))
        XCTAssertTrue(text.contains("Cites a ghost [a1]"))
        XCTAssertFalse(text.contains("a7"))
    }

    /// The schema's limits: 200 blocks of 2,000 characters paginate, nothing cut, every block exactly once.
    func testDocumentAtTheSchemaLimitsPaginates() throws {
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet", "kilo", "lima"]
        var blocks: [[String: Any]] = [], texts: [String] = []
        for index in 0..<200 {
            var text = "B\(String(format: "%03d", index))<"
            var n = index
            while text.count < 1_990 { text += words[(n * 7 + 3) % words.count] + " "; n += 1 }
            text += ">E\(String(format: "%03d", index))"
            text = String(text.prefix(2_000))
            if !text.hasSuffix(">E\(String(format: "%03d", index))") { text = String(text.prefix(1_993)) + ">E\(String(format: "%03d", index))" }
            XCTAssertLessThanOrEqual(text.count, 2_000)
            texts.append(text); blocks.append(block(index % 5 == 0 ? "bullet" : "paragraph", text))
        }
        let spec = try spec(blocks, sources: [])
        let decoded = try XCTUnwrap(decode(spec))
        let started = Date()
        let data = try DocumentPDF.render(title: "Limits", spec: decoded, labels: [:], version: 1)
        let seconds = Date().timeIntervalSince(started)
        let pageTexts = try pages(data)
        print("F3 limits document: \(pageTexts.count) pages, \(String(format: "%.2f", seconds)) s, \(data.count) bytes")
        XCTAssertGreaterThan(pageTexts.count, 20)
        let all = collapse(pageTexts.joined(separator: " "))
        for (index, text) in texts.enumerated() {
            let hits = all.components(separatedBy: collapse(text)).count - 1
            XCTAssertEqual(hits, 1, "block \(index) appears exactly once")
        }
    }

    func testDecodingTheFourStoredShapes() throws {
        let document = #"{"blocks":[{"sources":["a1"],"style":"paragraph","text":"... [a1]"}],"sources":["a1"]}"#
        let sheet = #"{"columns":[{"name":"Item","type":"text"},{"name":"Count","type":"number"}],"rows":[{"cells":[{"key":"","result":"","text":"Deck"},{"key":"Dan","result":"r1","text":"4"}],"sources":["a2"]}],"sources":["a1"]}"#
        let chart = #"{"series":[{"name":"Mentions","points":[{"key":"2026-11-03","result":"r1","x":"Nov 3","y":4}]}],"sources":["a1"],"type":"bar","x_label":"","y_label":""}"#
        let diagram = #"{"lines":["flowchart LR","  A[Deck] --> B[Footings]"],"sources":["a1"]}"#
        guard case .document(let d) = try MadeSpec.decode(kind: .document, spec: document, specVersion: 1) else { return XCTFail() }
        XCTAssertEqual(d.blocks, [.init(style: .paragraph, text: "... [a1]", sources: ["a1"])]); XCTAssertEqual(d.sources, ["a1"])
        guard case .sheet(let s) = try MadeSpec.decode(kind: .sheet, spec: sheet, specVersion: 1) else { return XCTFail() }
        XCTAssertEqual(s.columns.map(\.type), [.text, .number]); XCTAssertEqual(s.rows[0].cells[1], .init(text: "4", result: "r1", key: "Dan")); XCTAssertEqual(s.rows[0].sources, ["a2"])
        guard case .chart(let c) = try MadeSpec.decode(kind: .chart, spec: chart, specVersion: 1) else { return XCTFail() }
        XCTAssertEqual(c.type, .bar); XCTAssertEqual(c.series[0].points, [.init(x: "Nov 3", y: 4, result: "r1", key: "2026-11-03")])
        guard case .diagram(let g) = try MadeSpec.decode(kind: .diagram, spec: diagram, specVersion: 1) else { return XCTFail() }
        XCTAssertEqual(g.lines.count, 2); XCTAssertEqual(g.sources, ["a1"])
        // Defaults when the keys are absent (a hand-built fixture).
        guard case .chart(let bare) = try MadeSpec.decode(kind: .chart, spec: #"{"type":"line","series":[{"name":"s","points":[{"x":"a","y":1.5}]}]}"#, specVersion: 1) else { return XCTFail() }
        XCTAssertEqual(bare.xLabel, ""); XCTAssertEqual(bare.sources, []); XCTAssertEqual(bare.series[0].points[0].result, "")
        // The four stored strings render too.
        let fixture = try MadeFixture()
        let labels = try fixture.labeler.labels(for: [fixture.threeAnchors[0]].enumerated().map { _, a in
            AskStore.Source(ref: "a1", segmentID: a.segmentID, segmentUID: "x", startTime: a.startTime, endTime: a.endTime, quote: "") })
        XCTAssertGreaterThan(try DocumentPDF.render(title: "T", spec: d, labels: labels, version: 1).count, 500)
        XCTAssertTrue(SheetCSV.render(spec: s, version: 1).starts(with: SheetCSV.bom))
        XCTAssertEqual(g.text, "flowchart LR\n  A[Deck] --> B[Footings]")
    }
}

extension DocumentPDFTests {
    func testAgentMarkdownTablesAndCSVInputs() throws {
        let markdown = "# Plan\n\nParagraph\n\n- First\n- Second\n\n1. Ordered\n\n> Quoted\n\n| Name | Count |\n| --- | --- |\n| Deck | 4 |"
        guard case .document(let document) = try MadeSpec.decode(kind: .document, spec: markdown, specVersion: 2) else { return XCTFail() }
        XCTAssertEqual(document.blocks.map(\.style), [.heading1, .paragraph, .bullet, .bullet, .numbered, .quote, .table])
        XCTAssertEqual(document.blocks.last?.table, [["Name", "Count"], ["Deck", "4"]])
        XCTAssertFalse(try DocumentPDF.render(title: "Plan", spec: document, labels: [:], version: 1).isEmpty)
        let sheet = try SheetSpec.csv("Name,Count,Date\r\n\"Deck, phase 1\",4,2026-11-03\r\n\"Two\"\" quotes\",5,2026-11-04\r\n")
        XCTAssertEqual(sheet.columns.map(\.type), [.text, .number, .date]); XCTAssertEqual(sheet.rows[0].cells[0].text, "Deck, phase 1")
        XCTAssertEqual(sheet.rows[1].cells[0].text, "Two\" quotes")
        XCTAssertThrowsError(try SheetSpec.csv("A,B\n1"))
    }
}

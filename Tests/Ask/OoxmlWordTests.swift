import XCTest
@testable import Recap

final class OoxmlWordTests: XCTestCase {
    func testPartsStylesNumberedRunsAndSourcesMatchPDF() throws {
        let fixture = try MadeFixture()
        let spec = OoxmlFixtures.document
        let uid = try fixture.add(.document, spec: OoxmlFixtures.json(spec), anchors: fixture.threeAnchors)
        let labels = try fixture.labeler.labels(for: fixture.item(uid).sources)
        XCTAssertTrue(try XCTUnwrap(labels["a3"]).contains("Time unknown"))
        let bytes = try OoxmlWord.render(title: OoxmlFixtures.title, spec: spec, labels: labels, version: 1)
        XCTAssertEqual(bytes, try OoxmlWord.render(title: OoxmlFixtures.title, spec: spec, labels: labels, version: 1))
        let read = try OoxmlReader(bytes)
        try read.checkPackage(expected: OoxmlFixtures.wordParts, roots: OoxmlFixtures.wordRoots)
        let document = try read.xml("word/document.xml"), paragraphs = document.nodes("p")
        XCTAssertEqual(paragraphs.count, spec.blocks.count + 5)
        XCTAssertEqual(paragraphs[0].wordText, OoxmlFixtures.title)
        XCTAssertEqual(paragraphs.map { $0.nodes("pStyle").first?.attr("val") }, ["Title", "Heading1", "Heading2", "Normal", "Quote", "ListParagraph", "ListParagraph", "ListParagraph", "Normal", "ListParagraph", "Normal", "Heading2", "Normal", "Normal", "Normal"])
        for (i, block) in spec.blocks.enumerated() {
            let expected = (block.text + DocumentPDF.refsSuffix(block, labels: labels)).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            XCTAssertEqual(paragraphs[i + 1].wordText, expected)
        }
        XCTAssertEqual(paragraphs[3].nodes("br").count, 3)
        XCTAssertEqual(paragraphs[3].nodes("tab").count, 1)
        XCTAssertTrue(paragraphs[10].nodes("r").isEmpty)
        XCTAssertEqual(paragraphs[11].wordText, "Sources")
        for i in 1...3 { XCTAssertEqual(paragraphs[11 + i].wordText, "a\(i) · \(labels["a\(i)"]!)") }
        let numberings = try read.xml("word/numbering.xml")
        XCTAssertEqual(numberings.children.map(\.name), ["abstractNum", "abstractNum", "abstractNum", "num", "num", "num"])
        let numbers = numberings.nodes("num")
        let ids = Set(numbers.map { $0.attr("numId") })
        for node in document.nodes("numId") { XCTAssertTrue(ids.contains(node.attr("val"))) }
        XCTAssertEqual(paragraphs[5].nodes("numId").first?.attr("val"), "1")
        let first = try XCTUnwrap(paragraphs[6].nodes("numId").first?.attr("val"))
        XCTAssertEqual(paragraphs[7].nodes("numId").first?.attr("val"), first)
        XCTAssertNotEqual(paragraphs[9].nodes("numId").first?.attr("val"), first)
        let abstracts = numberings.nodes("abstractNum")
        XCTAssertEqual(numbers[0].attr("numId"), "1")
        XCTAssertEqual(numbers[0].nodes("abstractNumId").first?.attr("val"), "0")
        XCTAssertEqual(abstracts[0].attr("abstractNumId"), "0")
        let numberedAbstractIDs = try numbers.dropFirst().map { number in
            XCTAssertEqual(number.children.map(\.name), ["abstractNumId"])
            return try XCTUnwrap(number.nodes("abstractNumId").first?.attr("val"))
        }
        XCTAssertEqual(numberedAbstractIDs, ["1", "2"])
        XCTAssertEqual(Set(numberedAbstractIDs).count, 2)
        XCTAssertEqual(abstracts.dropFirst().map { $0.attr("abstractNumId") }, numberedAbstractIDs)
        let nsids = try abstracts.dropFirst().map { abstract in
            XCTAssertEqual(abstract.children.map(\.name), ["nsid", "multiLevelType", "tmpl", "lvl"])
            XCTAssertEqual(abstract.nodes("start").map { $0.attr("val") }, ["1"])
            XCTAssertEqual(abstract.nodes("numFmt").first?.attr("val"), "decimal")
            let nsid = try XCTUnwrap(abstract.nodes("nsid").first?.attr("val"))
            XCTAssertEqual(abstract.nodes("tmpl").first?.attr("val"), nsid)
            return nsid
        }
        XCTAssertEqual(nsids, ["00000001", "00000002"])
        XCTAssertEqual(Set(nsids).count, 2)
        XCTAssertEqual(numberings.nodes("lvlText").map { $0.attr("val") }, ["•", "%1.", "%1."])
        let styles = try read.xml("word/styles.xml")
        XCTAssertEqual(styles.children.first?.name, "docDefaults")
        let definitions = styles.nodes("style"), styleIDs = Set(definitions.map { $0.attr("styleId") })
        XCTAssertEqual(styleIDs, ["Normal", "Title", "Heading1", "Heading2", "Quote", "ListParagraph"])
        XCTAssertEqual(definitions.map { $0.nodes("name").first?.attr("val") }, ["Normal", "Title", "heading 1", "heading 2", "Quote", "List Paragraph"])
        XCTAssertTrue(definitions.allSatisfy { $0.attr("type") == "paragraph" && $0.nodes("qFormat").count == 1 })
        XCTAssertEqual(definitions.first?.attr("default"), "1")
        for p in document.nodes("pStyle") { XCTAssertTrue(styleIDs.contains(p.attr("val"))) }
        for node in styles.nodes("basedOn") + styles.nodes("next") { XCTAssertTrue(styleIDs.contains(node.attr("val"))) }
        XCTAssertEqual(styles.nodes("outlineLvl").map { $0.attr("val") }, ["0", "1"])
        XCTAssertEqual(styles.nodes("sz").map { $0.attr("val") }, ["22", "48", "40", "32"])
        XCTAssertEqual(document.nodes("body").first?.children.last?.name, "sectPr")
        XCTAssertEqual(document.nodes("pgSz").first?.attr("w"), "12240")
        XCTAssertEqual(document.nodes("pgSz").first?.attr("h"), "15840")
        for side in ["top", "right", "bottom", "left"] { XCTAssertEqual(document.nodes("pgMar").first?.attr(side), "1080") }
        XCTAssertEqual(try read.xml("docProps/core.xml").nodes("title").first?.text, OoxmlFixtures.title)
        try assertSchemaOrder(read)
    }

    func testSourcesSortNumerically() throws {
        let fixture = try MadeFixture()
        let spec = DocumentSpec(blocks: [.init(style: .paragraph, text: "Cited [a1]", sources: ["a1", "a12", "a2"])], sources: (1...12).reversed().map { "a\($0)" })
        let uid = try fixture.add(.document, spec: OoxmlFixtures.json(spec), anchors: fixture.twelveAnchors)
        let labels = try fixture.labeler.labels(for: fixture.item(uid).sources)
        let read = try OoxmlReader(OoxmlWord.render(title: "T", spec: spec, labels: labels, version: 1))
        let p = try read.xml("word/document.xml").nodes("p")
        XCTAssertEqual(p[1].wordText, "Cited [a1] [a2][a12]")
        XCTAssertEqual(p.dropFirst(3).map { String($0.wordText.split(separator: " ")[0]) }, (1...12).map { "a\($0)" })
    }

    func testAwkwardTextIsOnlyTextAndIllegalScalarsAreDropped() throws {
        let blocks = [OoxmlFixtures.awkward, "=1+1", "{ FIELD x }", "https://example.invalid/", "", "\t\r\n"]
        let spec = DocumentSpec(blocks: blocks.map { .init(style: .paragraph, text: $0) })
        let read = try OoxmlReader(OoxmlWord.render(title: OoxmlFixtures.awkward, spec: spec, labels: [:], version: 1))
        try read.checkPackage(expected: OoxmlFixtures.wordParts, roots: OoxmlFixtures.wordRoots)
        let p = try read.xml("word/document.xml").nodes("p")
        XCTAssertEqual(p.count, blocks.count + 1)
        XCTAssertEqual(p[0].wordText, OoxmlFixtures.cleanAwkward)
        XCTAssertEqual(p[1].wordText, OoxmlFixtures.cleanAwkward)
        XCTAssertEqual(Array(p.dropFirst(2).dropLast()).map(\.wordText), Array(blocks.dropFirst().dropLast()))
        XCTAssertEqual(p.last?.wordText, "\t\n")
        XCTAssertEqual(try read.xml("docProps/core.xml").nodes("title").first?.text, OoxmlFixtures.cleanAwkward)
    }

    func testDocumentAtSchemaLimits() throws {
        let spec = OoxmlFixtures.documentLimits, start = Date()
        XCTAssertEqual(spec.blocks.count, 200)
        XCTAssertTrue(spec.blocks.allSatisfy { $0.text.count == 2000 })
        let data = try OoxmlWord.render(title: "Limits", spec: spec, labels: [:], version: 1)
        print("F7 Word limits: \(data.count) bytes, \(Date().timeIntervalSince(start)) seconds")
        let read = try OoxmlReader(data)
        try read.checkPackage(expected: OoxmlFixtures.wordParts, roots: OoxmlFixtures.wordRoots)
        let p = try read.xml("word/document.xml").nodes("p")
        XCTAssertEqual(p.count, 201)
        XCTAssertEqual(Array(p.dropFirst()).map(\.wordText), spec.blocks.map(\.text))
        XCTAssertEqual(Set(p.dropFirst().map(\.wordText)).count, 200)
    }

    private func assertSchemaOrder(_ read: OoxmlReader) throws {
        let orders: [String: [String]] = [
            "pPr": ["pStyle", "keepNext", "numPr", "spacing", "ind", "jc", "outlineLvl"],
            "numPr": ["ilvl", "numId"], "rPr": ["rFonts", "b", "i", "color", "sz", "szCs"],
            "abstractNum": ["nsid", "multiLevelType", "tmpl", "lvl"],
            "lvl": ["start", "numFmt", "lvlText", "lvlJc", "pPr", "rPr"],
            "style": ["name", "basedOn", "next", "uiPriority", "qFormat", "pPr", "rPr"]]
        for name in ["word/document.xml", "word/styles.xml", "word/numbering.xml"] {
            for node in try read.xml(name).all {
                guard let order = orders[node.name] else { continue }
                let indices = node.children.map { order.firstIndex(of: $0.name) ?? -1 }
                XCTAssertFalse(indices.contains(-1), node.name)
                XCTAssertEqual(indices, indices.sorted(), node.name)
            }
        }
    }
}

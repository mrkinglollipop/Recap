import XCTest
@testable import Recap

final class OoxmlExcelTests: XCTestCase {
    private func read(_ spec: SheetSpec, title: String = OoxmlFixtures.title) throws -> OoxmlReader {
        try OoxmlReader(OoxmlExcel.render(title: title, spec: spec, version: 1))
    }
    private func grid(_ read: OoxmlReader) throws -> [String: OoxmlNode] {
        Dictionary(uniqueKeysWithValues: try read.xml("xl/worksheets/sheet1.xml").nodes("c").map { ($0.attr("r"), $0) })
    }

    func testTypedCellsPartsStylesAndFrozenHeader() throws {
        let spec = OoxmlFixtures.sheet, read = try read(spec), cells = try grid(read)
        try read.checkPackage(expected: OoxmlFixtures.excelParts, roots: OoxmlFixtures.excelRoots)
        XCTAssertEqual(try OoxmlExcel.render(title: OoxmlFixtures.title, spec: spec, version: 1), try OoxmlExcel.render(title: OoxmlFixtures.title, spec: spec, version: 1))
        for (row, value) in [(2, "42"), (3, "1.25"), (4, "-5"), (5, "7"), (6, "0.5")] {
            XCTAssertEqual(cells["B\(row)"]?.attr("t"), "")
            XCTAssertEqual(cells["B\(row)"]?.nodes("v").first?.text, value)
        }
        for row in 7...11 { XCTAssertEqual(cells["B\(row)"]?.attr("t"), "inlineStr") }
        XCTAssertEqual(cells["B10"]?.text, "5\n")
        XCTAssertNil(cells["B12"])
        XCTAssertEqual(cells["B13"]?.attr("t"), "inlineStr")
        for row in 2...13 { XCTAssertEqual(cells["A\(row)"]?.attr("t"), "inlineStr") }
        XCTAssertEqual(cells["C2"]?.text, "46329")
        XCTAssertEqual(cells["C2"]?.attr("s"), "3")
        XCTAssertEqual(cells["C3"]?.text, "46329.6354166667")
        XCTAssertEqual(cells["C3"]?.attr("s"), "4")
        for row in 4...7 { XCTAssertEqual(cells["C\(row)"]?.attr("t"), "inlineStr") }
        for col in ["A", "B", "C"] { XCTAssertEqual(cells[col + "1"]?.attr("s"), "1") }
        let worksheet = try read.xml("xl/worksheets/sheet1.xml")
        XCTAssertEqual(worksheet.children.map(\.name), ["dimension", "sheetViews", "sheetFormatPr", "cols", "sheetData"])
        XCTAssertEqual(worksheet.nodes("dimension").first?.attr("ref"), "A1:C13")
        XCTAssertEqual(worksheet.nodes("pane").first?.attr("topLeftCell"), "A2")
        XCTAssertEqual(worksheet.nodes("pane").first?.attr("state"), "frozen")
        XCTAssertEqual(worksheet.nodes("pane").first?.attr("ySplit"), "1")
        XCTAssertEqual(worksheet.nodes("selection").first?.attr("pane"), "bottomLeft")
        let styles = try read.xml("xl/styles.xml")
        XCTAssertEqual(styles.children.map(\.name), ["numFmts", "fonts", "fills", "borders", "cellStyleXfs", "cellXfs", "cellStyles"])
        XCTAssertEqual(styles.nodes("numFmt").map { $0.attr("numFmtId") }, ["164", "165"])
        XCTAssertEqual(styles.nodes("numFmt").map { $0.attr("formatCode") }, ["yyyy-mm-dd", "yyyy-mm-dd hh:mm:ss"])
        XCTAssertEqual(styles.nodes("patternFill").map { $0.attr("patternType") }, ["none", "gray125"])
        let xfs = try XCTUnwrap(styles.nodes("cellXfs").first).children
        XCTAssertEqual(xfs.count, 6)
        XCTAssertTrue(xfs.allSatisfy { $0.attr("xfId") == "0" })
        XCTAssertEqual(xfs.map { $0.attr("fontId") }, ["0", "1", "0", "0", "0", "1"])
        XCTAssertEqual(xfs.map { $0.attr("quotePrefix") }, ["", "", "1", "", "", "1"])
        for i in [3, 4] { XCTAssertEqual(xfs[i].attr("applyNumberFormat"), "1") }
        for c in cells.values { XCTAssertTrue((0..<6).contains(Int(c.attr("s")) ?? 0)) }
        XCTAssertEqual(try read.xml("docProps/core.xml").nodes("title").first?.text, OoxmlFixtures.title)
    }

    func testDateAnchorsAndIndependentGregorianComputation() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let epoch = try XCTUnwrap(calendar.date(from: DateComponents(year: 1899, month: 12, day: 30)))
        let anchors = [(1900, 3, 1, 61), (2000, 1, 1, 36526), (2026, 11, 3, 46329), (9999, 12, 31, 2958465)]
        for (y, m, d, days) in anchors {
            let text = String(format: "%04d-%02d-%02d", y, m, d)
            XCTAssertEqual(OoxmlExcel.serial(text)?.value, String(days))
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: y, month: m, day: d)))
            XCTAssertEqual(calendar.dateComponents([.day], from: epoch, to: date).day, days)
        }
        XCTAssertEqual(OoxmlExcel.serial("2026-11-03T15:15")?.value, "46329.6354166667")
        XCTAssertEqual(OoxmlExcel.serial("2000-02-29T23:59:59")?.value, "36585.9999884259")
        XCTAssertEqual(OoxmlExcel.serial("2000-01-01T00:00:00")?.value, "36526")
        for text in ["1900-02-29", "1900-02-28", "2100-02-29", "2026-13-45", "2026-00-01", "2026-01-00", "2026-11-03T24:00", "2026-11-03T12:60", "2026-11-03T12:00:60", "2026-11-03Z", "2026-11-03T12:00+01:00", "2026-11-03\n", "10000-01-01", "２０２６-11-03"] {
            XCTAssertNil(OoxmlExcel.serial(text), text)
        }
        // Exercise actual cells for every serial anchor, not only the conversion helper.
        let spec = SheetSpec(columns: [.init(name: "Date", type: .date)], rows: anchors.map { y, m, d, _ in .init(cells: [.init(text: String(format: "%04d-%02d-%02d", y, m, d))]) })
        let values = try read(spec).xml("xl/worksheets/sheet1.xml").nodes("v").map(\.text)
        XCTAssertEqual(values, anchors.map { String($0.3) })
    }

    func testNumberBoundsAndOnlyASCIIWholeText() {
        for text in ["007", "00.5", "-007", "+00", "1234567890123456", "0.123456789012345", "5abc", "1,234", "5\n", "5\r", "５", "1e2", ".5", "5.", " 5"] { XCTAssertNil(OoxmlExcel.number(text), text) }
        for (text, expected) in [("123456789012345", "123456789012345"), ("0.12345678901234", "0.12345678901234"), ("+7", "7"), ("-0.5", "-0.5"), ("0", "0")] { XCTAssertEqual(OoxmlExcel.number(text), expected) }
    }

    func testFormulaLookingTextAndHeadersUseQuotePrefix() throws {
        let starts = ["=", "+", "-", "@", "\t", "\r"]
        let texts = starts.map { $0 + "x" }
        for text in texts { XCTAssertNotEqual(SheetCSV.neutralised(text), text) }
        let spec = SheetSpec(columns: texts.map { .init(name: $0, type: .text) } + [.init(name: "Number", type: .number)],
                             rows: [.init(cells: (texts + ["-5"]).map { .init(text: $0) }), .init(cells: (texts + ["-5abc"]).map { .init(text: $0) })])
        let read = try read(spec), cells = try grid(read)
        try read.checkPackage(expected: OoxmlFixtures.excelParts, roots: OoxmlFixtures.excelRoots)
        for i in 0..<6 {
            let letter = String(UnicodeScalar(65 + i)!)
            XCTAssertEqual(cells[letter + "1"]?.attr("s"), "5")
            XCTAssertEqual(cells[letter + "2"]?.attr("s"), "2")
            XCTAssertEqual(cells[letter + "2"]?.attr("t"), "inlineStr")
        }
        XCTAssertEqual(cells["G2"]?.nodes("v").first?.text, "-5")
        XCTAssertEqual(cells["G3"]?.attr("s"), "2")
        XCTAssertEqual(cells["G3"]?.attr("t"), "inlineStr")
        XCTAssertEqual(cells["F2"]?.text, "\nx")
        for text in ["safe", "\nstart", "", "'x"] { XCTAssertEqual(SheetCSV.neutralised(text), text) }
    }

    func testAwkwardTextLineBreaksAndCellLimit() throws {
        let long = String(repeating: "界", count: 32_768)
        let spec = SheetSpec(columns: [.init(name: OoxmlFixtures.awkward, type: .text)], rows: [OoxmlFixtures.awkward, "a\r\nb\rc\nd\te", long].map { .init(cells: [.init(text: $0)]) })
        let read = try read(spec), cells = try grid(read)
        try read.checkPackage(expected: OoxmlFixtures.excelParts, roots: OoxmlFixtures.excelRoots)
        XCTAssertEqual(cells["A1"]?.text, OoxmlFixtures.cleanAwkward)
        XCTAssertEqual(cells["A2"]?.text, OoxmlFixtures.cleanAwkward)
        XCTAssertEqual(cells["A3"]?.text, "a\nb\nc\nd\te")
        XCTAssertEqual(cells["A4"]?.text.count, 32_767)
    }

    func testSheetNameRulesAndSurrogateBoundary() throws {
        for (title, expected) in [(" ' [a]:*?/\\\tb\r\nc ' ", "a b c"), (String(repeating: "a", count: 80), String(repeating: "a", count: 31)), (String(repeating: "a", count: 30) + "😀z", String(repeating: "a", count: 30)), (String(repeating: "a", count: 29) + "😀z", String(repeating: "a", count: 29) + "😀"), ("hIsToRy", "Sheet1"), ("[]:*?/\\' ", "Sheet1"), ("\u{1}\u{FFFE}", "Sheet1"), (String(repeating: "a", count: 30) + " 'x", String(repeating: "a", count: 30))] {
            XCTAssertEqual(OoxmlExcel.sheetName(title), expected)
            let workbook = try read(.init(columns: [], rows: []), title: title).xml("xl/workbook.xml")
            XCTAssertEqual(workbook.nodes("sheet").first?.attr("name"), expected)
        }
    }

    func testEmptyShortLongRowsAndColumnWidths() throws {
        let columns = [SheetSpec.Column(name: "A", type: .text), .init(name: "B", type: .number)]
        let spec = SheetSpec(columns: columns, rows: [.init(cells: [.init(text: "one")]), .init(cells: [.init(text: ""), .init(text: ""), .init(text: "cut")]), .init(cells: [.init(text: "x\n" + String(repeating: "a", count: 80)), .init(text: "3")])])
        let read = try read(spec), cells = try grid(read)
        XCTAssertEqual(Set(cells.keys), ["A1", "B1", "A2", "A4", "B4"])
        XCTAssertEqual(try read.xml("xl/worksheets/sheet1.xml").nodes("col").map { $0.attr("width") }, ["60", "8"])
        let none = try self.read(.init(columns: [], rows: spec.rows)).xml("xl/worksheets/sheet1.xml")
        XCTAssertTrue(none.nodes("cols").isEmpty && none.nodes("row").isEmpty)
        XCTAssertEqual(none.nodes("dimension").first?.attr("ref"), "A1")
        let headers = try self.read(.init(columns: columns, rows: [])).xml("xl/worksheets/sheet1.xml")
        XCTAssertEqual(headers.nodes("row").count, 1)
        XCTAssertEqual(headers.nodes("dimension").first?.attr("ref"), "A1:B1")
        XCTAssertEqual(OoxmlExcel.columnName(19), "T")
        XCTAssertEqual(OoxmlExcel.columnName(25), "Z")
        XCTAssertEqual(OoxmlExcel.columnName(26), "AA")
        XCTAssertEqual(OoxmlExcel.columnName(701), "ZZ")
    }

    func testSheetAtSchemaLimitsAndAscendingReferences() throws {
        let spec = OoxmlFixtures.sheetLimits, start = Date()
        let bytes = try OoxmlExcel.render(title: "Limits", spec: spec, version: 1)
        print("F7 Excel limits: \(bytes.count) bytes, \(Date().timeIntervalSince(start)) seconds")
        let read = try OoxmlReader(bytes)
        try read.checkPackage(expected: OoxmlFixtures.excelParts, roots: OoxmlFixtures.excelRoots)
        let sheet = try read.xml("xl/worksheets/sheet1.xml")
        XCTAssertEqual(sheet.nodes("dimension").first?.attr("ref"), "A1:T257")
        XCTAssertEqual(sheet.nodes("row").count, 257)
        XCTAssertEqual(sheet.nodes("c").count, 257 * 20)
        for (i, row) in sheet.nodes("row").enumerated() {
            XCTAssertEqual(row.attr("r"), String(i + 1))
            XCTAssertEqual(row.children.map { $0.attr("r") }, (0..<20).map { String(UnicodeScalar(65 + $0)!) + String(i + 1) })
        }
    }
}

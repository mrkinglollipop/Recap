import XCTest
@testable import Recap

final class SheetCSVTests: XCTestCase {
    private func sheet(columns: [(String, SheetSpec.ColumnType)], rows: [[String]]) -> SheetSpec {
        SheetSpec(columns: columns.map { .init(name: $0.0, type: $0.1) }, rows: rows.map { .init(cells: $0.map { .init(text: $0) }) })
    }
    private func csv(_ spec: SheetSpec) -> Data { SheetCSV.render(spec: spec, version: 1) }
    private func text(_ data: Data) -> String { String(decoding: data.dropFirst(3), as: UTF8.self) }

    /// A small RFC 4180 reader, written here so the writer is not checked against itself.
    private func parse(_ input: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if quoted {
                if c == "\"" { if i + 1 < scalars.count, scalars[i + 1] == "\"" { field.unicodeScalars.append("\""); i += 1 } else { quoted = false } }
                else { field.unicodeScalars.append(c) }
            } else if c == "\"" { quoted = true }
            else if c == "," { row.append(field); field = "" }
            else if c == "\r", i + 1 < scalars.count, scalars[i + 1] == "\n" { row.append(field); rows.append(row); row = []; field = ""; i += 1 }
            else { field.unicodeScalars.append(c) }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    func testBytesStartWithBOMAndLinesEndWithCRLF() {
        let data = csv(sheet(columns: [("Name", .text), ("Count", .number)], rows: [["Dan", "4"], ["Zoë", "12"]]))
        XCTAssertEqual(Array(data.prefix(3)), [0xEF, 0xBB, 0xBF])
        XCTAssertEqual(text(data), "Name,Count\r\nDan,4\r\nZoë,12\r\n")
        // No bare LF anywhere.
        let body = Array(data.dropFirst(3))
        for (index, byte) in body.enumerated() where byte == 0x0A { XCTAssertEqual(body[index - 1], 0x0D) }
    }

    func testAccentedNamesAreByteExactUTF8() {
        let data = csv(sheet(columns: [("Prénom", .text)], rows: [["Zoë"], ["José Ángel"], ["日本語"]]))
        XCTAssertEqual(Array(data.dropFirst(3)), Array("Prénom\r\nZoë\r\nJosé Ángel\r\n日本語\r\n".utf8))
        XCTAssertTrue(Array(data).contains(0xC3), "é is the two bytes C3 A9")
    }

    func testFieldsWithSpecialCharactersRoundTrip() {
        let nasty = ["a,b", "say \"hi\"", "line1\nline2", "line1\r\nline2", "cr\rcr", "\"", ",", "", " leading and trailing ", "plain"]
        let spec = sheet(columns: [("Head, with comma", .text), ("Q\"uote", .text)], rows: nasty.map { [$0, "x"] })
        let rows = parse(text(csv(spec)))
        XCTAssertEqual(rows.count, nasty.count + 1)
        XCTAssertEqual(rows[0], ["Head, with comma", "Q\"uote"])
        for (index, value) in nasty.enumerated() { XCTAssertEqual(rows[index + 1], [value, "x"], "field \(index)") }

        // Fix 5: checked on the writer's raw output, not through the lenient reader above. Outside quotes there is
        // no bare CR or LF, and the CRLF record ends number exactly the header plus the rows.
        let raw = text(csv(spec))
        var records = 0, bare = 0, quoted = false
        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == "\"" { quoted.toggle() }
            else if !quoted, c == "\r", i + 1 < scalars.count, scalars[i + 1] == "\n" { records += 1; i += 1 }
            else if !quoted, c == "\r" || c == "\n" { bare += 1 }
            i += 1
        }
        XCTAssertFalse(quoted, "quotes are balanced")
        XCTAssertEqual(bare, 0, "no unquoted bare CR or LF")
        XCTAssertEqual(records, nasty.count + 1)
        XCTAssertTrue(raw.contains("\"line1\nline2\""), "a field with LF is quoted")
        XCTAssertTrue(raw.contains("\"cr\rcr\""), "a field with CR is quoted")
        XCTAssertTrue(raw.contains("\"line1\r\nline2\""), "a field with CRLF is quoted")
    }

    func testShortRowsPaddedAndLongRowsCut() {
        let spec = SheetSpec(columns: [.init(name: "A", type: .text), .init(name: "B", type: .text), .init(name: "C", type: .text)],
                             rows: [.init(cells: [.init(text: "1")]), .init(cells: [.init(text: "1"), .init(text: "2"), .init(text: "3"), .init(text: "4"), .init(text: "5")])])
        XCTAssertEqual(text(csv(spec)), "A,B,C\r\n1,,\r\n1,2,3\r\n")
    }

    func testFormulaNeutralisation() {
        let columns: [(String, SheetSpec.ColumnType)] = [("=HYPERLINK(\"x\")", .text), ("+sum", .number), ("Plain", .text)]
        let spec = sheet(columns: columns, rows: [
            ["=1+1", "-5", "@SUM(A1)"],
            ["+1", "-5abc", "-2"],
            ["\tTab", "+5.25", "\rCR"],
            ["5", "-0.5", "text"],
        ])
        let rows = parse(text(csv(spec)))
        // Header names are neutralised too, with no number exception.
        XCTAssertEqual(rows[0], ["'=HYPERLINK(\"x\")", "'+sum", "Plain"])
        XCTAssertEqual(rows[1], ["'=1+1", "-5", "'@SUM(A1)"], "a negative number in a number column is left alone")
        XCTAssertEqual(rows[2], ["'+1", "'-5abc", "'-2"], "a partial number in a number column is neutralised; a text column is not exempt")
        XCTAssertEqual(rows[3], ["'\tTab", "+5.25", "'\rCR"])
        XCTAssertEqual(rows[4], ["5", "-0.5", "text"])
    }

    func testIsDecimalIsAFullMatch() {
        for good in ["5", "-5", "+5", "0.5", "-12.75", "007"] { XCTAssertTrue(SheetCSV.isDecimal(good), good) }
        for bad in ["5abc", "-5abc", "1e5", "1,000", ".5", "5.", "--5", "", " 5", "5 ", "0x10"] { XCTAssertFalse(SheetCSV.isDecimal(bad), bad) }
    }
}

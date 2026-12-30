import Foundation

enum OoxmlExcel {
    static func render(title: String, spec: SheetSpec, version: Int) throws -> Data {
        let workbook = "<workbook xmlns=\"\(OoxmlNames.sheet)\" xmlns:r=\"\(OoxmlNames.officeRelationships)\"><sheets><sheet name=\"\(OoxmlXML.escape(sheetName(title)))\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>"
        return try OoxmlPackage.zip([
            OoxmlXML.part("[Content_Types].xml", OoxmlXML.contentTypes([
                ("xl/workbook.xml", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"),
                ("xl/worksheets/sheet1.xml", "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"),
                ("xl/styles.xml", "application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"),
                ("docProps/core.xml", OoxmlXML.coreContentType)])),
            OoxmlXML.part("_rels/.rels", OoxmlXML.relationships([
                ("rId1", OoxmlNames.officeDocument, "xl/workbook.xml"), ("rId2", OoxmlNames.coreProperties, "docProps/core.xml")])),
            OoxmlXML.part("xl/workbook.xml", workbook),
            OoxmlXML.part("xl/_rels/workbook.xml.rels", OoxmlXML.relationships([
                ("rId1", OoxmlNames.worksheet, "worksheets/sheet1.xml"), ("rId2", OoxmlNames.styles, "styles.xml")])),
            OoxmlXML.part("xl/worksheets/sheet1.xml", worksheet(spec)),
            OoxmlXML.part("xl/styles.xml", styles),
            OoxmlXML.part("docProps/core.xml", OoxmlXML.coreProperties(title: title))])
    }

    static func sheetName(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "[]:*?/\\")
        let ends = CharacterSet(charactersIn: " '")
        let cleaned = String(String.UnicodeScalarView(OoxmlXML.lineFeeds(title).unicodeScalars.filter {
            !forbidden.contains($0) && ($0.value >= 32 || $0 == "\t" || $0 == "\n") && $0.value != 0xFFFE && $0.value != 0xFFFF
        })).replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: ends)
        var name = "", length = 0
        for scalar in cleaned.unicodeScalars {
            let count = scalar.value > 0xFFFF ? 2 : 1
            if length + count > 31 { break }
            name.unicodeScalars.append(scalar); length += count
        }
        name = name.trimmingCharacters(in: ends)
        return name.isEmpty || name.lowercased() == "history" ? "Sheet1" : name
    }

    /// Zero-based column index, including columns beyond the schema's current twenty-column limit.
    static func columnName(_ index: Int) -> String {
        var number = index + 1, out = ""
        while number > 0 {
            number -= 1
            out = String(UnicodeScalar(65 + number % 26)!) + out
            number /= 26
        }
        return out
    }

    private static func worksheet(_ spec: SheetSpec) -> String {
        let count = spec.columns.count
        let dimension = count == 0 ? "A1" : "A1:\(columnName(count - 1))\(spec.rows.count + 1)"
        var xml = "<worksheet xmlns=\"\(OoxmlNames.sheet)\"><dimension ref=\"\(dimension)\"/><sheetViews><sheetView workbookViewId=\"0\"><pane ySplit=\"1\" topLeftCell=\"A2\" activePane=\"bottomLeft\" state=\"frozen\"/><selection pane=\"bottomLeft\" activeCell=\"A2\" sqref=\"A2\"/></sheetView></sheetViews><sheetFormatPr defaultRowHeight=\"15\"/>"
        if count > 0 {
            xml += "<cols>"
            for (i, column) in spec.columns.enumerated() {
                var longest = longestLine(column.name)
                for row in spec.rows where i < row.cells.count { longest = max(longest, longestLine(row.cells[i].text)) }
                xml += "<col min=\"\(i + 1)\" max=\"\(i + 1)\" width=\"\(min(60, max(8, longest + 2)))\" customWidth=\"1\"/>"
            }
            xml += "</cols>"
        }
        xml += "<sheetData>"
        if count > 0 {
            xml += "<row r=\"1\">"
            for (i, column) in spec.columns.enumerated() { xml += inline(column.name, reference: columnName(i) + "1", header: true) }
            xml += "</row>"
            for (i, row) in spec.rows.enumerated() {
                xml += "<row r=\"\(i + 2)\">"
                for (j, column) in spec.columns.enumerated() where j < row.cells.count {
                    let text = String(row.cells[j].text.prefix(32_767))
                    if text.isEmpty { continue }
                    let reference = columnName(j) + String(i + 2)
                    if column.type == .number, let value = number(text) {
                        xml += "<c r=\"\(reference)\"><v>\(value)</v></c>"
                    } else if column.type == .date, let date = serial(text) {
                        xml += "<c r=\"\(reference)\" s=\"\(date.hasTime ? 4 : 3)\"><v>\(date.value)</v></c>"
                    } else { xml += inline(text, reference: reference) }
                }
                xml += "</row>"
            }
        }
        return xml + "</sheetData></worksheet>"
    }

    private static func longestLine(_ text: String) -> Int {
        OoxmlXML.lineFeeds(text).split(separator: "\n", omittingEmptySubsequences: false).map(\.count).max() ?? 0
    }

    private static func inline(_ text: String, reference: String, header: Bool = false) -> String {
        // The CSV decision is taken before CR changes to LF. Parsed numbers and dates never come here.
        let quoted = SheetCSV.neutralised(text) != text
        let style = header ? (quoted ? 5 : 1) : (quoted ? 2 : 0)
        let value = OoxmlXML.escape(OoxmlXML.lineFeeds(String(text.prefix(32_767))))
        return "<c r=\"\(reference)\" s=\"\(style)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(value)</t></is></c>"
    }

    static func number(_ text: String) -> String? {
        // F3's pattern ends in $, which also accepts before a final LF. Require every scalar here too.
        guard SheetCSV.isDecimal(text), text.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || $0 == "+" || $0 == "-" || $0 == "." }),
              text.utf8.filter({ (48...57).contains($0) }).count <= 15 else { return nil }
        let unsigned = text.first == "+" || text.first == "-" ? text.dropFirst() : text[...]
        let integer = unsigned.split(separator: ".", omittingEmptySubsequences: false)[0]
        guard integer.count == 1 || integer.first != "0" else { return nil }
        return text.first == "+" ? String(text.dropFirst()) : text
    }

    /// Proleptic Gregorian integer arithmetic. The 1900 leap-day fiction is avoided by the March floor.
    static func serial(_ text: String) -> (value: String, hasTime: Bool)? {
        let bytes = Array(text.utf8)
        guard [10, 16, 19].contains(bytes.count), bytes[4] == 45, bytes[7] == 45 else { return nil }
        func digits(_ range: Range<Int>) -> Int? {
            var n = 0
            for i in range { guard (48...57).contains(bytes[i]) else { return nil }; n = n * 10 + Int(bytes[i] - 48) }
            return n
        }
        guard let y = digits(0..<4), let m = digits(5..<7), let d = digits(8..<10),
              (1900...9999).contains(y), (1...12).contains(m) else { return nil }
        let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[m - 1]).contains(d), y > 1900 || m >= 3 else { return nil }
        var seconds = 0
        if bytes.count > 10 {
            guard bytes[10] == 84, bytes[13] == 58, let h = digits(11..<13), let minute = digits(14..<16), h <= 23, minute <= 59 else { return nil }
            var second = 0
            if bytes.count == 19 { guard bytes[16] == 58, let s = digits(17..<19), s <= 59 else { return nil }; second = s }
            seconds = h * 3600 + minute * 60 + second
        }
        func priorYears(_ year: Int) -> Int { let n = year - 1; return n * 365 + n / 4 - n / 100 + n / 400 }
        let ordinal = priorYears(y) + lengths.prefix(m - 1).reduce(0, +) + d
        let epoch = priorYears(1899) + 334 + 30
        let days = ordinal - epoch
        let scaled = (Int64(seconds) * 10_000_000_000 + 43_200) / 86_400
        var fraction = String(format: "%010lld", scaled)
        while fraction.last == "0" { fraction.removeLast() }
        return (String(days) + (fraction.isEmpty ? "" : "." + fraction), bytes.count > 10)
    }

    /// cellXfs: 0 regular, 1 bold header, 2 quote-prefixed text, 3 date, 4 date-time,
    /// 5 bold quote-prefixed header. All refer to the one base style.
    private static var styles: String {
        func xf(_ font: Int = 0, format: Int = 0, extra: String = "") -> String {
            "<xf numFmtId=\"\(format)\" fontId=\"\(font)\" fillId=\"0\" borderId=\"0\" xfId=\"0\"\(extra)/>"
        }
        return "<styleSheet xmlns=\"\(OoxmlNames.sheet)\"><numFmts count=\"2\"><numFmt numFmtId=\"164\" formatCode=\"yyyy-mm-dd\"/><numFmt numFmtId=\"165\" formatCode=\"yyyy-mm-dd hh:mm:ss\"/></numFmts><fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font><font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs><cellXfs count=\"6\">" +
            xf() + xf(1, extra: " applyFont=\"1\"") + xf(extra: " quotePrefix=\"1\"") + xf(format: 164, extra: " applyNumberFormat=\"1\"") + xf(format: 165, extra: " applyNumberFormat=\"1\"") + xf(1, extra: " applyFont=\"1\" quotePrefix=\"1\"") +
            "</cellXfs><cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
    }
}

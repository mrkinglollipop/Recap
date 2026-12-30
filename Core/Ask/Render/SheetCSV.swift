import Foundation

/// A sheet spec to CSV (flow 4): RFC 4180 with CRLF line ends, UTF-8 with a leading byte-order mark so Excel
/// reads accents. A header row of column names, then the rows; a short row is padded with empty fields and a
/// long one cut to the column count. Cells are written as their text.
///
/// Formula neutralisation (F3 decision 8, the OWASP CSV-injection rule): a field whose first character is
/// `=`, `+`, `-`, `@`, a tab or a carriage return gets a leading `'`, header names included. The one
/// exception is a cell in a `number` column whose whole text is a decimal number (optional sign, digits,
/// optional fraction), tested as a full match: `Decimal(string:)` accepts a numeric prefix.
enum SheetCSV {
    static let bom: [UInt8] = [0xEF, 0xBB, 0xBF]

    static func render(spec: SheetSpec, version: Int) -> Data {
        var lines: [String] = []
        lines.append(spec.columns.map { field(neutralised($0.name)) }.joined(separator: ","))
        for row in spec.rows {
            var fields: [String] = []
            for (index, column) in spec.columns.enumerated() {
                let text = index < row.cells.count ? row.cells[index].text : ""
                fields.append(field(column.type == .number && isDecimal(text) ? text : neutralised(text)))
            }
            lines.append(fields.joined(separator: ","))
        }
        return Data(bom) + Data((lines.map { $0 + "\r\n" }.joined()).utf8)
    }

    static func isDecimal(_ text: String) -> Bool {
        text.range(of: #"^[+-]?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil
    }

    static func neutralised(_ text: String) -> String {
        guard let first = text.unicodeScalars.first else { return text }
        return ["=", "+", "-", "@", "\t", "\r"].contains(Character(first)) ? "'" + text : text
    }

    /// Quoted when it holds a comma, a quote, CR or LF; quotes are doubled.
    static func field(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || $0 == "\r" || $0 == "\n" }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

import Foundation
import Markdown

/// Version 1 decodes the original structured specs. Version 2 accepts markdown, CSV, chart JSON
/// and Mermaid source; Markdown supplies the CommonMark/GFM parser, including tables.
struct DocumentSpec: Decodable, Equatable {
    enum Style: String, Decodable { case heading1, heading2, paragraph, bullet, numbered, quote, table }
    struct Block: Decodable, Equatable {
        let style: Style
        let text: String
        let sources: [String]
        let table: [[String]]
        init(style: Style, text: String, sources: [String] = [], table: [[String]] = []) { self.style = style; self.text = text; self.sources = sources; self.table = table }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            style = try c.decode(Style.self, forKey: .style)
            table = try c.decodeIfPresent([[String]].self, forKey: .table) ?? []
            text = try c.decode(String.self, forKey: .text)
            sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
        }
        private enum Keys: String, CodingKey { case style, text, sources, table }
    }
    let blocks: [Block]
    let sources: [String]
    init(blocks: [Block], sources: [String] = []) { self.blocks = blocks; self.sources = sources }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        blocks = try c.decode([Block].self, forKey: .blocks)
        sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
    }
    private enum Keys: String, CodingKey { case blocks, sources }
}

struct SheetSpec: Decodable, Equatable {
    enum ColumnType: String, Decodable { case text, number, date }
    struct Column: Decodable, Equatable {
        let name: String
        let type: ColumnType
        init(name: String, type: ColumnType) { self.name = name; self.type = type }
    }
    struct Cell: Decodable, Equatable {
        let text: String
        let result: String
        let key: String
        init(text: String, result: String = "", key: String = "") { self.text = text; self.result = result; self.key = key }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            text = try c.decode(String.self, forKey: .text)
            result = try c.decodeIfPresent(String.self, forKey: .result) ?? ""
            key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        }
        private enum Keys: String, CodingKey { case text, result, key }
    }
    struct Row: Decodable, Equatable {
        let cells: [Cell]
        let sources: [String]
        init(cells: [Cell], sources: [String] = []) { self.cells = cells; self.sources = sources }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            cells = try c.decode([Cell].self, forKey: .cells)
            sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
        }
        private enum Keys: String, CodingKey { case cells, sources }
    }
    let columns: [Column]
    let rows: [Row]
    let sources: [String]
    init(columns: [Column], rows: [Row], sources: [String] = []) { self.columns = columns; self.rows = rows; self.sources = sources }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        columns = try c.decode([Column].self, forKey: .columns)
        rows = try c.decode([Row].self, forKey: .rows)
        sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
    }
    private enum Keys: String, CodingKey { case columns, rows, sources }
}

struct ChartSpec: Decodable, Equatable {
    enum Kind: String, Decodable { case bar, line, point, area, pie }
    struct Point: Decodable, Equatable {
        let x: String
        let y: Double
        let result: String
        let key: String
        init(x: String, y: Double, result: String = "", key: String = "") { self.x = x; self.y = y; self.result = result; self.key = key }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            x = try c.decode(String.self, forKey: .x)
            y = try c.decode(Double.self, forKey: .y)
            result = try c.decodeIfPresent(String.self, forKey: .result) ?? ""
            key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        }
        private enum Keys: String, CodingKey { case x, y, result, key }
    }
    struct Series: Decodable, Equatable {
        let name: String
        let points: [Point]
        init(name: String, points: [Point]) { self.name = name; self.points = points }
    }
    let type: Kind
    let xLabel: String
    let yLabel: String
    let series: [Series]
    let sources: [String]
    init(type: Kind, xLabel: String = "", yLabel: String = "", series: [Series], sources: [String] = []) {
        self.type = type; self.xLabel = xLabel; self.yLabel = yLabel; self.series = series; self.sources = sources
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        type = try c.decode(Kind.self, forKey: .type)
        xLabel = try c.decodeIfPresent(String.self, forKey: .xLabel) ?? ""
        yLabel = try c.decodeIfPresent(String.self, forKey: .yLabel) ?? ""
        series = try c.decode([Series].self, forKey: .series)
        sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
    }
    private enum Keys: String, CodingKey {
        case type, series, sources
        case xLabel = "x_label", yLabel = "y_label"
    }
}

struct DiagramSpec: Decodable, Equatable {
    let lines: [String]
    let sources: [String]
    init(lines: [String], sources: [String] = []) { self.lines = lines; self.sources = sources }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        lines = try c.decode([String].self, forKey: .lines)
        sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
    }
    private enum Keys: String, CodingKey { case lines, sources }
    /// The Mermaid source: the lines joined with newlines.
    var text: String { lines.joined(separator: "\n") }
}

enum MadeSpec: Equatable {
    case document(DocumentSpec)
    case sheet(SheetSpec)
    case chart(ChartSpec)
    case diagram(DiagramSpec)

    /// Decodes a stored spec. An unknown style, type or column type, a malformed or missing field, a
    /// spec that is not a JSON object, or a `specVersion` other than 1 throws `MadeFileError.badSpec`.
    static func decode(kind: AskStore.MadeKind, spec: String, specVersion: Int) throws -> MadeSpec {
        guard [1, 2].contains(specVersion), let data = spec.data(using: .utf8) else { throw MadeFileError.badSpec }
        if specVersion == 2 {
            switch kind {
            case .document: return .document(DocumentSpec.markdown(spec))
            case .sheet: return .sheet(try SheetSpec.csv(spec))
            case .diagram: return .diagram(.init(lines: spec.components(separatedBy: "\n")))
            case .chart: break
            case .file: throw MadeFileError.badSpec
            }
        }
        let decoder = JSONDecoder()
        do {
            switch kind {
            case .document: return .document(try decoder.decode(DocumentSpec.self, from: data))
            case .sheet: return .sheet(try decoder.decode(SheetSpec.self, from: data))
            case .chart: return .chart(try decoder.decode(ChartSpec.self, from: data))
            case .diagram: return .diagram(try decoder.decode(DiagramSpec.self, from: data))
            case .file: throw MadeFileError.badSpec
            }
        } catch { throw MadeFileError.badSpec }
    }

    /// The refs the spec itself cites (its own `sources` plus those of its blocks), as `aN`.
    var citedRefs: Set<String> {
        switch self {
        case .document(let spec): return Set(spec.sources).union(spec.blocks.flatMap(\.sources))
        case .sheet(let spec): return Set(spec.sources).union(spec.rows.flatMap(\.sources))
        case .chart(let spec): return Set(spec.sources)
        case .diagram(let spec): return Set(spec.sources)
        }
    }
}

extension DocumentSpec {
    static func markdown(_ text: String) -> DocumentSpec {
        let document = Markdown.Document(parsing: text)
        var blocks: [Block] = []
        func plain(_ node: any Markup) -> String {
            if let text = node as? Text { return text.string }
            if let code = node as? InlineCode { return code.code }
            if node is SoftBreak || node is LineBreak { return "\n" }
            return node.children.map { plain($0) }.joined()
        }
        func emit(_ node: any Markup, style: Style? = nil) {
            if let table = node as? Markdown.Table {
                let rows = [Array(table.head.cells).map { plain($0) }] + Array(table.body.rows).map { Array($0.cells).map { plain($0) } }
                blocks.append(.init(style: .table, text: "", table: rows))
            } else if let heading = node as? Heading {
                blocks.append(.init(style: heading.level == 1 ? .heading1 : .heading2, text: plain(heading)))
            } else if let code = node as? CodeBlock { blocks.append(.init(style: .paragraph, text: code.code)) }
            else if node is BlockQuote { blocks.append(.init(style: .quote, text: plain(node))) }
            else if node is OrderedList || node is UnorderedList {
                for child in node.children { emit(child, style: node is OrderedList ? .numbered : .bullet) }
            } else if node is ListItem { blocks.append(.init(style: style ?? .bullet, text: plain(node))) }
            else if node is Paragraph { blocks.append(.init(style: style ?? .paragraph, text: plain(node))) }
            else { for child in node.children { emit(child, style: style) } }
        }
        emit(document)
        return .init(blocks: blocks)
    }
}
extension SheetSpec {
    static func csv(_ text: String) throws -> SheetSpec {
        var rows: [[String]] = [], row: [String] = [], cell = "", quoted = false
        let scalars = Array(text.unicodeScalars); var i = 0
        func finishCell() { row.append(cell); cell = "" }
        func finishRow() { finishCell(); rows.append(row); row = [] }
        while i < scalars.count {
            let c = scalars[i]
            if c == "\"" {
                if quoted && i + 1 < scalars.count && scalars[i + 1] == "\"" { cell += "\""; i += 1 }
                else if quoted { quoted = false }
                else if cell.isEmpty { quoted = true }
                else { throw MadeFileError.badSpec }
            } else if c == "," && !quoted { finishCell() }
            else if (c == "\n" || c == "\r") && !quoted {
                finishRow()
                if c == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n" { i += 1 }
            } else { cell.unicodeScalars.append(c) }
            i += 1
        }
        guard !quoted else { throw MadeFileError.badSpec }
        if !cell.isEmpty || !row.isEmpty { finishRow() }
        guard let header = rows.first, rows.allSatisfy({ $0.count == header.count }) else { throw MadeFileError.badSpec }
        let data = Array(rows.dropFirst())
        let columns = header.enumerated().map { index, name -> Column in
            let values = data.map { $0[index] }
            let type: ColumnType
            if !values.isEmpty && values.allSatisfy({ Double($0).map(\.isFinite) == true }) { type = .number }
            else if !values.isEmpty && values.allSatisfy({ RollupScopes.date($0, timeZone: TimeZone(secondsFromGMT: 0)!) != nil }) { type = .date }
            else { type = .text }
            return Column(name: name, type: type)
        }
        return .init(columns: columns, rows: data.map { .init(cells: $0.map { .init(text: $0) }) })
    }
}

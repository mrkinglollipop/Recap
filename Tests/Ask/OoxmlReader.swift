import XCTest
import ZIPFoundation
@testable import Recap

/// Test-side ZIP central directory reader. It does not use the writer's part list or ZIP metadata API.
struct OoxmlReader {
    struct Entry {
        let name: String
        let method: Int
        let compressed: Int
        let size: Int
        let dosTime: Int
        let dosDate: Int
    }
    let entries: [Entry]
    let parts: [String: Data]

    init(_ data: Data) throws {
        func integer(_ offset: Int, _ width: Int) throws -> Int {
            guard offset >= 0, offset + width <= data.count else { throw ReadError.invalidZIP }
            return (0..<width).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) }
        }
        guard data.prefix(4) == Data([0x50, 0x4B, 3, 4]), data.count >= 22 else { throw ReadError.invalidZIP }
        guard let end = stride(from: data.count - 22, through: max(0, data.count - 65_557), by: -1).first(where: {
            (try? integer($0, 4)) == 0x06054B50
        }) else { throw ReadError.invalidZIP }
        let count = try integer(end + 10, 2)
        var offset = try integer(end + 16, 4), entries: [Entry] = []
        for _ in 0..<count {
            guard try integer(offset, 4) == 0x02014B50 else { throw ReadError.invalidZIP }
            let length = try integer(offset + 28, 2)
            guard offset + 46 + length <= data.count,
                  let name = String(data: data.subdata(in: (offset + 46)..<(offset + 46 + length)), encoding: .utf8) else { throw ReadError.invalidZIP }
            let local = try integer(offset + 42, 4)
            guard try integer(local, 4) == 0x04034B50 else { throw ReadError.invalidZIP }
            entries.append(try Entry(name: name, method: integer(offset + 10, 2), compressed: integer(offset + 20, 4),
                                     size: integer(offset + 24, 4), dosTime: integer(offset + 12, 2), dosDate: integer(offset + 14, 2)))
            offset += 46 + length + (try integer(offset + 30, 2)) + (try integer(offset + 32, 2))
        }
        guard entries.first?.name == "[Content_Types].xml" else { throw ReadError.invalidZIP }
        self.entries = entries
        let archive = try Archive(data: data, accessMode: .read)
        var parts: [String: Data] = [:]
        for entry in archive {
            var bytes = Data()
            _ = try archive.extract(entry) { bytes.append($0) }
            parts[entry.path] = bytes
        }
        self.parts = parts
    }
    enum ReadError: Error { case invalidZIP, invalidXML }
    func xml(_ name: String) throws -> OoxmlNode {
        let data = try XCTUnwrap(parts[name], name)
        return try OoxmlTree.parse(data)
    }

    func checkPackage(expected: [String], roots: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(entries.map(\.name), expected, file: file, line: line)
        XCTAssertEqual(Set(entries.map(\.name)).count, entries.count, file: file, line: line)
        for (index, entry) in entries.enumerated() {
            XCTAssertFalse(entry.name.hasPrefix("/") || entry.name.hasSuffix("/"), file: file, line: line)
            XCTAssertTrue([0, 8].contains(entry.method), file: file, line: line)
            XCTAssertEqual(entry.method, 8, file: file, line: line)
            XCTAssertEqual(entry.size, parts[entry.name]?.count, file: file, line: line)
            XCTAssertGreaterThan(entry.compressed, 0, file: file, line: line)
            XCTAssertEqual(entry.dosTime, 0, file: file, line: line)
            XCTAssertEqual(entry.dosDate, 33, file: file, line: line)
            let part = try XCTUnwrap(parts[entry.name])
            XCTAssertTrue(String(decoding: part, as: UTF8.self).hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"), file: file, line: line)
            let tree = try xml(entry.name)
            XCTAssertEqual(tree.namespace, roots[index], file: file, line: line)
            let forbidden = Set(["fldChar", "fldSimple", "instrText", "hyperlink", "object", "TargetMode", "f", "macro", "oleObject"])
            XCTAssertTrue(tree.all.allSatisfy { !forbidden.contains($0.name) && forbidden.isDisjoint(with: $0.attributes.keys) }, entry.name, file: file, line: line)
        }
        let types = try xml("[Content_Types].xml")
        let overrides = Dictionary(uniqueKeysWithValues: types.nodes("Override").map { ($0.attr("PartName"), $0.attr("ContentType")) })
        let defaults = Dictionary(uniqueKeysWithValues: types.nodes("Default").map { ($0.attr("Extension"), $0.attr("ContentType")) })
        for entry in entries {
            XCTAssertNotNil(overrides["/" + entry.name] ?? defaults[entry.name.split(separator: ".").last.map(String.init) ?? ""], entry.name, file: file, line: line)
        }
        for entry in entries where entry.name.hasSuffix(".rels") {
            let tree = try xml(entry.name)
            let base: String
            let source: String?
            if entry.name == "_rels/.rels" { base = ""; source = nil }
            else {
                let parent = (entry.name as NSString).deletingLastPathComponent
                base = (parent as NSString).deletingLastPathComponent
                source = base + "/" + String((entry.name as NSString).lastPathComponent.dropLast(5))
            }
            let relationships = tree.nodes("Relationship")
            let ids = relationships.map { $0.attr("Id") }
            XCTAssertEqual(Set(ids).count, ids.count, file: file, line: line)
            for relationship in relationships {
                let target = (base.isEmpty ? "" : base + "/") + relationship.attr("Target")
                XCTAssertNotNil(parts[target], target, file: file, line: line)
            }
            if let source {
                for node in try xml(source).all {
                    if let id = node.attributes["r:id"] { XCTAssertTrue(ids.contains(id), id, file: file, line: line) }
                }
            }
        }
        let core = try xml("docProps/core.xml")
        XCTAssertEqual(core.nodes("creator").first?.text, "Recap", file: file, line: line)
        XCTAssertTrue(core.nodes("created").isEmpty && core.nodes("modified").isEmpty && core.nodes("lastModifiedBy").isEmpty, file: file, line: line)
    }
}

final class OoxmlNode {
    let name: String
    let namespace: String
    let attributes: [String: String]
    var children: [OoxmlNode] = []
    var ownText = ""
    init(_ name: String, namespace: String, attributes: [String: String]) { self.name = name; self.namespace = namespace; self.attributes = attributes }
    func attr(_ key: String) -> String { attributes[key] ?? attributes.first { $0.key.split(separator: ":").last == Substring(key) }?.value ?? "" }
    var all: [OoxmlNode] { [self] + children.flatMap(\.all) }
    func nodes(_ name: String) -> [OoxmlNode] { all.filter { $0.name == name } }
    var text: String { ownText + children.map(\.text).joined() }
    var wordText: String {
        if name == "br" { return "\n" }; if name == "tab" { return "\t" }
        return ownText + children.map(\.wordText).joined()
    }
}

private final class OoxmlTree: NSObject, XMLParserDelegate {
    var stack: [OoxmlNode] = []
    var root: OoxmlNode?
    static func parse(_ data: Data) throws -> OoxmlNode {
        let reader = OoxmlTree(), parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), let root = reader.root else { throw parser.parserError ?? OoxmlReader.ReadError.invalidXML }
        return root
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let node = OoxmlNode(name, namespace: namespaceURI ?? "", attributes: attributes)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.ownText += string }
    func parser(_ parser: XMLParser, didEndElement: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
}

/// Shared fixtures are constructed in tests, never read from binary files.
enum OoxmlFixtures {
    static let title = "Café — Ελληνικά Русский 日本語"
    static let awkward = "</w:t><w:p> &amp; <![CDATA[x]]> <?xml ?> \" ' =1+1 { FIELD x } https://example.invalid/x \u{1}\u{FFFE}"
    static let cleanAwkward = awkward.replacingOccurrences(of: "\u{1}", with: "").replacingOccurrences(of: "\u{FFFE}", with: "")
    static var document: DocumentSpec {
        .init(blocks: [
            .init(style: .heading1, text: "Café Ελληνικά", sources: ["a1"]),
            .init(style: .heading2, text: "Русский 日本語", sources: ["a2"]),
            .init(style: .paragraph, text: "Line one\r\nLine two\rLine three\nTab\tend", sources: ["a3"]),
            .init(style: .quote, text: "Quoted"), .init(style: .bullet, text: "Bullet"),
            .init(style: .numbered, text: "First"), .init(style: .numbered, text: "Second"),
            .init(style: .paragraph, text: "Between"), .init(style: .numbered, text: "Restart"),
            .init(style: .paragraph, text: "")], sources: ["a1", "a2", "a3"])
    }
    static var documentLimits: DocumentSpec {
        .init(blocks: (0..<200).map { .init(style: .paragraph, text: String(format: "Block%03d ", $0) + String(repeating: "é", count: 1991)) })
    }
    static var sheet: SheetSpec {
        let numbers = ["42", "1.25", "-5", "+7", "0.5", "5abc", "1,234", "007", "5\n", "５", "", "12345678901234567890"]
        let dates = ["2026-11-03", "2026-11-03T15:15", "2026-02-30", "2026-11-03T25:00", "soon", "2026-11-03T00:00Z"]
        return .init(columns: [.init(name: "Text", type: .text), .init(name: "Number", type: .number), .init(name: "Date", type: .date)],
                     rows: numbers.enumerated().map { i, number in .init(cells: [.init(text: "42"), .init(text: number), .init(text: dates[i % dates.count])]) })
    }
    static var sheetLimits: SheetSpec {
        .init(columns: (0..<20).map { .init(name: "Column \($0)", type: .text) }, rows: (0..<256).map { r in
            .init(cells: (0..<20).map { c in .init(text: "Row \(r), column \(c) " + String(repeating: "界", count: 475)) })
        })
    }
    static func json(_ document: DocumentSpec) throws -> String {
        let value: [String: Any] = ["blocks": document.blocks.map { ["style": $0.style.rawValue, "text": $0.text, "sources": $0.sources] as [String: Any] }, "sources": document.sources]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
    static func json(_ sheet: SheetSpec) throws -> String {
        let value: [String: Any] = ["columns": sheet.columns.map { ["name": $0.name, "type": $0.type.rawValue] },
                                  "rows": sheet.rows.map { ["cells": $0.cells.map { ["text": $0.text, "result": $0.result, "key": $0.key] }, "sources": $0.sources] as [String: Any] }, "sources": sheet.sources]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
    static let wordParts = ["[Content_Types].xml", "_rels/.rels", "word/document.xml", "word/_rels/document.xml.rels", "word/styles.xml", "word/numbering.xml", "docProps/core.xml"]
    static let excelParts = ["[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/worksheets/sheet1.xml", "xl/styles.xml", "docProps/core.xml"]
    static let wordRoots = ["http://schemas.openxmlformats.org/package/2006/content-types", "http://schemas.openxmlformats.org/package/2006/relationships", "http://schemas.openxmlformats.org/wordprocessingml/2006/main", "http://schemas.openxmlformats.org/package/2006/relationships", "http://schemas.openxmlformats.org/wordprocessingml/2006/main", "http://schemas.openxmlformats.org/wordprocessingml/2006/main", "http://schemas.openxmlformats.org/package/2006/metadata/core-properties"]
    static let excelRoots = ["http://schemas.openxmlformats.org/package/2006/content-types", "http://schemas.openxmlformats.org/package/2006/relationships", "http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://schemas.openxmlformats.org/package/2006/relationships", "http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://schemas.openxmlformats.org/package/2006/metadata/core-properties"]
}

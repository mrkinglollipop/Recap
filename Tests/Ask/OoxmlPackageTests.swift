import XCTest
@testable import Recap

final class OoxmlPackageTests: XCTestCase {
    func testDeterministicBytesAcrossTimeZones() throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        let parts = [(name: "[Content_Types].xml", data: Data("types".utf8)), (name: "payload.xml", data: Data(repeating: 65, count: 150_000))]
        NSTimeZone.default = TimeZone(identifier: "Pacific/Honolulu")!
        let first = try OoxmlPackage.zip(parts)
        XCTAssertEqual(first, try OoxmlPackage.zip(parts))
        NSTimeZone.default = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertEqual(first, try OoxmlPackage.zip(parts))
        let read = try OoxmlReader(first)
        XCTAssertEqual(read.entries.map(\.name), parts.map(\.name))
        XCTAssertTrue(read.entries.allSatisfy { $0.dosTime == 0 && $0.dosDate == 33 && $0.method == 8 })
        XCTAssertEqual(read.parts["payload.xml"], parts[1].data)
    }

    func testInvalidPartNamesAndOrderMapToCouldNotMake() {
        for names in [[], ["wrong.xml"], ["[Content_Types].xml", "/x"], ["[Content_Types].xml", "x/"], ["[Content_Types].xml", "x", "x"], ["[Content_Types].xml", "../x"]] as [[String]] {
            XCTAssertThrowsError(try OoxmlPackage.zip(names.map { ($0, Data()) })) { XCTAssertEqual($0 as? MadeFileError, .couldNotMake) }
        }
    }

    func testXMLScalarRulesAndEscapes() throws {
        let text = "&<>\"'\t\r\n" + String(String.UnicodeScalarView((0...31).compactMap(UnicodeScalar.init))) + "\u{FFFE}\u{FFFF}é界😀"
        let cleaned = text.unicodeScalars.filter { $0.value == 9 || $0.value == 10 || $0.value == 13 || ($0.value >= 32 && $0.value != 0xFFFE && $0.value != 0xFFFF) }
        let escaped = OoxmlXML.escape(text)
        XCTAssertTrue(escaped.contains("&amp;&lt;&gt;&quot;&apos;"))
        let data = Data((OoxmlXML.declaration + "<root a=\"\(escaped)\">\(escaped)</root>").utf8)
        let read = try OoxmlPackage.zip([("[Content_Types].xml", data)])
        let tree = try OoxmlReader(read).xml("[Content_Types].xml")
        XCTAssertEqual(tree.text, String(String.UnicodeScalarView(cleaned)))
        XCTAssertEqual(tree.attr("a"), tree.text)
    }
}

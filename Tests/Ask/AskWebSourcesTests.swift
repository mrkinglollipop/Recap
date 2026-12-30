import XCTest
@testable import Recap

final class AskWebSourcesTests: XCTestCase {
    private func cite(_ url: String, _ title: String) -> ProviderToolRound.Annotation { .init(url: url, title: title, start: 0, end: 0) }
    private func links(_ block: String) -> [String] { block.split(separator: "\n").filter { $0.hasPrefix("- [") }.map(String.init) }

    func testEachPageListedOnceWithItsSite() {
        var sources = AskWebSources()
        let block = sources.block(for: [
            cite("https://www.example.com/label", "Example Label"),
            cite("https://example.com/label/#about", "Example Label again"),
            cite("https://news.site.org/a", "https://news.site.org/a"),
        ], answer: "Answer")
        let rows = links(block)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows[0].contains("](https://www.example.com/label)") && rows[0].hasSuffix("example.com"))
        XCTAssertTrue(rows[1].hasPrefix("- [news.site.org]"))
    }

    func testSkipsPagesSeenInEarlierRoundsOrLinkedInline() {
        var sources = AskWebSources()
        XCTAssertEqual(links(sources.block(for: [cite("https://a.com/x", "A")], answer: "")).count, 1)
        XCTAssertTrue(sources.block(for: [cite("https://a.com/x", "A")], answer: "").isEmpty)
        XCTAssertTrue(sources.block(for: [cite("https://b.com/y", "B")], answer: "See [B](https://b.com/y).").isEmpty)
        XCTAssertTrue(sources.block(for: [cite("javascript:alert(1)", "Bad")], answer: "").isEmpty)
    }

    func testTitleWithBracketsStaysOneLink() {
        var sources = AskWebSources()
        let row = links(sources.block(for: [cite("https://c.com/p", "Song [Live]")], answer: "")).first ?? ""
        XCTAssertTrue(row.contains("\\[Live\\]](https://c.com/p)"))
    }

    func testParenthesesInAddressKeepTheLinkWhole() {
        var sources = AskWebSources()
        let row = links(sources.block(for: [cite("https://en.wikipedia.org/wiki/Apple_(company)", "Apple Inc.")], answer: "")).first ?? ""
        XCTAssertTrue(row.contains("](https://en.wikipedia.org/wiki/Apple_%28company%29)"))
    }
}

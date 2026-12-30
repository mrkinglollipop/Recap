import XCTest
@testable import Recap

/// BOLD1: the gist's `**bold**` details show bold on the recap page and plain everywhere else.
final class BOLD1Tests: XCTestCase {
    func testParseRemovesMarkersAndKeepsBoldRanges() {
        let parsed = RecapEmphasis.parse("Dana sends the **signed lease** by **Friday**.")
        XCTAssertEqual(parsed.text, "Dana sends the signed lease by Friday.")
        XCTAssertEqual(parsed.bold.map { String(parsed.text[$0]) }, ["signed lease", "Friday"])
    }

    func testUnpairedOrEmptyMarkersNeverShow() {
        // A gist cut at its length limit can end inside a bold phrase.
        let cut = RecapEmphasis.parse("You agreed to **renew the lea")
        XCTAssertEqual(cut.text, "You agreed to renew the lea")
        XCTAssertTrue(cut.bold.isEmpty)
        XCTAssertEqual(RecapEmphasis.plain("Empty **** here"), "Empty  here")
        XCTAssertEqual(RecapEmphasis.plain("No markers at all"), "No markers at all")
    }

    func testEmojiAndAccentsKeepRangesAligned() {
        let parsed = RecapEmphasis.parse("Café 👩‍👩‍👧 met **Zoë** at **3 PM**")
        XCTAssertEqual(parsed.bold.map { String(parsed.text[$0]) }, ["Zoë", "3 PM"])
    }

    func testAttributedMarksOnlyTheBoldWords() {
        let value = RecapEmphasis.attributed("Pay **$2,150** monthly")
        XCTAssertEqual(String(value.characters), "Pay $2,150 monthly")
        let bold = value.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(value[$0.range].characters) }
        XCTAssertEqual(bold, ["$2,150"])
    }

    func testNameInsideBoldStaysALinkAndIsBold() {
        let person = ProcessingStore.NamedPerson(id: 7, name: "Dana Whitfield")
        let parsed = RecapEmphasis.parse("**Dana Whitfield agreed** to the renewal")
        let mentions = SummaryNames.mentions(in: parsed.text, people: [person])
        let value = SummaryNames.attributed(parsed.text, mentions: mentions, linked: true, bold: parsed.bold)
        XCTAssertEqual(String(value.characters), "Dana Whitfield agreed to the renewal")
        let boldText = value.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(value[$0.range].characters) }.joined()
        XCTAssertEqual(boldText, "Dana Whitfield agreed")
        XCTAssertTrue(value.runs.contains { $0.link != nil })
    }
}

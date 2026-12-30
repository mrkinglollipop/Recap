import XCTest
@testable import Recap
final class AskCitationsTests: XCTestCase {
    func testRewriteDeduplicatesAnchorsAndRemovesUnknownRefs() {
        let anchor = AskStore.Anchor(segmentID: 1, startTime: 1, endTime: 2, quote: "Line")
        let result = AskCitations.rewrite("Unicode 👋 [s9, s3] repeated [s3], unknown [s2]", refs: ["s9": anchor, "s3": anchor])
        XCTAssertEqual(result.text, "Unicode 👋 [a1] repeated [a1], unknown")
        XCTAssertEqual(result.sources, [anchor])
        XCTAssertEqual(AskCitations.strip("Before [a1] and [s2]"), "Before and")
    }
    func testNoTextLengthCapAndMarkersKeepOrder() {
        let anchor = AskStore.Anchor(segmentID: 1, startTime: 1, endTime: 2, quote: "Line")
        let long = String(repeating: "a", count: 200_000)
        XCTAssertEqual(AskCitations.rewrite(long + " [s1]", refs: ["s1": anchor]).text, long + " [a1]")
    }
}

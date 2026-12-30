import XCTest
@testable import Recap

final class TPL3VisualTests: XCTestCase {
    private let lines = ["c1": ExtractionSource(segmentID: 1, startTime: 1_000, endTime: 2_000, quote: "Revenue was 12 and cost was 8.")]
    private var chart: String { #"{"type":"bar","series":[{"name":"Money","points":[{"x":"Revenue","y":12},{"x":"Cost","y":8}]}]}"# }

    private func reply(visuals: [ProviderJSON]) -> ProviderJSON {
        .object(["intro": .string("Summary"), "sections": .array([]), "visuals": .array(visuals)])
    }
    private func visual(kind: String = "chart", spec: String? = nil, fallback: String = "Revenue exceeded cost.") -> ProviderJSON {
        .object(["kind": .string(kind), "title": .string("Comparison"), "spec": .string(spec ?? chart), "fallback": .string(fallback)])
    }

    func testSimpleNeverContainsVisualBlock() throws {
        let body = try XCTUnwrap(TemplateResults.validate(reply(visuals: [visual()]), headings: [], lines: lines, tier: .simple))
        XCTAssertTrue(body.visuals.isEmpty)
    }

    func testExpandedAndDetailedVisualCaps() throws {
        let many = Array(repeating: visual(), count: 7)
        XCTAssertEqual(try XCTUnwrap(TemplateResults.validate(reply(visuals: many), headings: [], lines: lines, tier: .expanded)).visuals.count, 2)
        XCTAssertEqual(try XCTUnwrap(TemplateResults.validate(reply(visuals: many), headings: [], lines: lines, tier: .detailed)).visuals.count, 5)
    }

    func testInvalidSpecDegradesToText() throws {
        let body = try XCTUnwrap(TemplateResults.validate(reply(visuals: [visual(spec: "not json")]), headings: [], lines: lines, tier: .expanded))
        XCTAssertEqual(body.visuals, [.init(kind: .text, title: "Comparison", spec: "", fallback: "Revenue exceeded cost.")])
    }

    func testChartNumberAbsentFromTranscriptIsRejected() throws {
        let invented = chart.replacingOccurrences(of: "12", with: "99")
        let body = try XCTUnwrap(TemplateResults.validate(reply(visuals: [visual(spec: invented)]), headings: [], lines: lines, tier: .expanded))
        XCTAssertEqual(body.visuals.first?.kind, .text)
        XCTAssertEqual(body.visuals.first?.fallback, "Revenue exceeded cost.")
    }

    func testTableValidationAndMalformedFallback() throws {
        let valid = #"{"columns":["Who","When"],"rows":[["Dana","Friday"]]}"#
        let body = try XCTUnwrap(TemplateResults.validate(reply(visuals: [visual(kind: "table", spec: valid)]), headings: [], lines: lines, tier: .expanded))
        XCTAssertEqual(body.visuals.first?.kind, .table)
        let malformed = #"{"columns":["Who","When"],"rows":[["Dana"]]}"#
        let fallback = try XCTUnwrap(TemplateResults.validate(reply(visuals: [visual(kind: "table", spec: malformed)]), headings: [], lines: lines, tier: .expanded))
        XCTAssertEqual(fallback.visuals.first, .init(kind: .text, title: "Comparison", spec: "", fallback: "Revenue exceeded cost."))
    }

    func testMarkdownWritesGFMTable() {
        let spec = #"{"columns":["Who","When"],"rows":[["Dana","Friday"]]}"#
        let body = TemplateResultBody(intro: "", sections: [], visuals: [.init(kind: .table, title: "Follow-ups", spec: spec, fallback: "Dana follows up.")])
        XCTAssertTrue(body.markdown(title: "Meeting", start: nil).contains("| Who | When |\n| --- | --- |\n| Dana | Friday |"))
    }
}

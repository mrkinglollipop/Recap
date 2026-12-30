import XCTest
@testable import Recap

/// DEC1: the separate decision step (a decision model on OpenRouter) judges classification and signal apart from the recap. Its reply is read
/// strictly: an unknown kind is a conversation, and since prompt 47 nothing among the recap's items lifts a low.
final class RecapDecisionTests: XCTestCase {
    private let source = ExtractionSource(segmentID: 1, startTime: 0, endTime: 1_000, quote: "q")

    /// A Decisions API reply: the classification choice, and the signal's probabilities over 0 (low), 1, 2 (high).
    private func reply(_ classification: String, low: Double, normal: Double, high: Double, confidence: Double) -> RecapDecisionContract.Reply? {
        RecapDecisionContract.decode(Data(#"{"id":"g","answers":{"classification":{"type":"choice","choice":"\#(classification)","confidence":0.9},"signal":{"type":"score","score":1,"confidence":\#(confidence),"probabilities":{"0":\#(low),"1":\#(normal),"2":\#(high)}}},"usage":{"input_tokens":10}}"#.utf8))
    }

    private func items(_ text: String) throws -> [ExtractionResult.Item] {
        let entry = #"{"evidence":"e","kind":"promise","text":"\#(text)","direction":"i_owe","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":"","label":"","subpoints":[],"key":false,"detail_type":""}"#
        let body = #"{"title":"T","gist":"G","classification":"conversation","continues_previous":false,"parts":[],"people":[],"threads":[],"items":["#
            + entry + #"],"sections":[],"signal":"normal","signal_confidence":"high"}"#
        return try ExtractionValidator().validate(Data(body.utf8), sourceMap: ["c1": source], people: [], threads: [], existingPeople: []).items
    }

    func testDecisionKeepsAPlainReply() throws {
        let decision = RecapDecisionContract.decision(try XCTUnwrap(reply("alone", low: 0.9, normal: 0.08, high: 0.02, confidence: 0.85)), items: [])
        XCTAssertEqual(decision, .init(classification: "alone", signal: RecapSignal(level: "low", confidence: "high")))
        let sure = RecapDecisionContract.decision(try XCTUnwrap(reply("conversation", low: 0, normal: 0.3, high: 0.7, confidence: 0.65)), items: [])
        XCTAssertEqual(sure.signal, RecapSignal(level: "high", confidence: "medium"))
    }

    func testUnknownValuesNeverHideOrQuiet() throws {
        let decision = RecapDecisionContract.decision(try XCTUnwrap(reply("podcast", low: 0.9, normal: 0.1, high: 0, confidence: 0.4)), items: [])
        XCTAssertEqual(decision.classification, "conversation")
        XCTAssertEqual(decision.signal, RecapSignal(level: "low", confidence: "low"))
        let empty = RecapDecisionContract.decision(try XCTUnwrap(RecapDecisionContract.decode(Data(#"{"answers":{}}"#.utf8))), items: [])
        XCTAssertEqual(empty, .init(classification: "conversation", signal: RecapSignal(level: "normal", confidence: "low")))
    }

    /// Prompt 47 (QN1): a commitment among the recap's items no longer lifts a low.
    func testACommitmentNoLongerLiftsLow() throws {
        let decision = RecapDecisionContract.decision(try XCTUnwrap(reply("conversation", low: 0.95, normal: 0.05, high: 0, confidence: 0.95)),
                                                      items: try items("You will call the shop about the repair."))
        XCTAssertEqual(decision.signal.level, "low")
    }

    /// The decision step judges by the recap's own words: every criterion is the shared definition, verbatim.
    func testQuestionsCarryTheSharedDefinitions() throws {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(RecapDecisionContract.questions.utf8)) as? [String: Any])
        let kinds = try XCTUnwrap((root["classification"] as? [String: Any])?["criteria"] as? [String: String])
        let lines = RecapNaming.recordingKinds.split(separator: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(lines.count, kinds.count)
        for line in lines {
            let parts = line.dropFirst(2).split(separator: ":", maxSplits: 1)
            XCTAssertEqual(kinds[String(parts[0])], parts[1].trimmingCharacters(in: .whitespaces), String(parts[0]))
        }
        let levels = try XCTUnwrap((root["signal"] as? [String: Any])?["criteria"] as? [String])
        XCTAssertEqual(levels, [RecapNaming.signalLow, RecapNaming.signalNormal, RecapNaming.signalHigh])
        XCTAssertTrue(RecapDecisionContract.prompt.contains(RecapNaming.signalHigh))
        XCTAssertTrue(ExtractionContract.prompt.contains(RecapNaming.signalLow))
    }
}

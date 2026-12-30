import XCTest
@testable import Recap

/// Prompt 34: each recap rates how much it matters (high, normal, low) and types its key details. Stored in the
/// layout beside the recap, never shown. Prompt 35: the recording is judged as a whole. Prompt 47: nothing it holds lifts a low, not even a commitment.
final class RecapSignalTests: XCTestCase {
    private let source = ExtractionSource(segmentID: 1, startTime: 0, endTime: 1_000, quote: "q")

    private func entry(_ kind: String = "fact", _ text: String = "They talked about the weather.", direction: String = "none",
                       due: String = "", key: Bool = false, type: String = "") -> String {
        #"{"evidence":"e","kind":"\#(kind)","text":"\#(text)","direction":"\#(direction)","person_ref":"","due_date":"\#(due)","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":"","label":"","subpoints":[],"key":\#(key),"detail_type":"\#(type)"}"#
    }

    private func validate(_ entries: [String], signal: String? = "low", confidence: String = "high") throws -> ExtractionResult {
        let tail = signal.map { #","signal":"\#($0)","signal_confidence":"\#(confidence)""# } ?? ""
        let reply = #"{"title":"T","gist":"G","classification":"conversation","continues_previous":false,"parts":[],"people":[],"threads":[],"items":["#
            + entries.joined(separator: ",") + #"],"sections":[]"# + tail + "}"
        return try ExtractionValidator().validate(Data(reply.utf8), sourceMap: ["c1": source], people: [], threads: [], existingPeople: [])
    }

    func testLowIsKeptOnlyWhenNothingCouldMatter() throws {
        XCTAssertEqual(try validate([]).signal, RecapSignal(level: "low", confidence: "high"))
        XCTAssertEqual(try validate([entry()]).signal?.level, "low")
        XCTAssertEqual(try validate([entry()], confidence: "medium").signal, RecapSignal(level: "low", confidence: "medium"))
    }

    /// QN1: everyday talk folds even if it holds a small commitment. The commitment stays under the quiet line
    /// and in Commitments.
    func testNothingARecapHoldsRaisesLow() throws {
        XCTAssertEqual(try validate([entry(), entry("promise", "You will call Dana.", direction: "i_owe")]).signal?.level, "low")
        XCTAssertEqual(try validate([entry(), entry("promise", "Dana will send the form.", direction: "owed_to_me")]).signal?.level, "low")
        // Prompt 35: an everyday recording folds with its key details still shown, so details, dates and amounts no longer lift it.
        let everyday = [
            entry("fact", "The lot is a corner lot.", key: true, type: "place"),
            entry("fact", "The quote is good for a while.", due: "2026-12-03"),
            entry("fact", "The repair came to $420."),
            entry("fact", "The party is Dec 12."),
            entry("fact", "They will decide tomorrow.")
        ]
        for item in everyday {
            XCTAssertEqual(try validate([entry(), item]).signal?.level, "low", item)
        }
        XCTAssertEqual(try validate([entry("promise", "Someone should look at it.")]).signal?.level, "low")
    }

    func testHighAndNormalPassThroughAndUnknownsAreSafe() throws {
        XCTAssertEqual(try validate([entry()], signal: "high").signal, RecapSignal(level: "high", confidence: "high"))
        XCTAssertEqual(try validate([entry()], signal: "normal", confidence: "low").signal, RecapSignal(level: "normal", confidence: "low"))
        XCTAssertEqual(try validate([], signal: "loud", confidence: "sure").signal, RecapSignal(level: "normal", confidence: "low"))
        XCTAssertNil(try validate([entry()], signal: nil).signal, "an older reply has no signal and never folds")
    }

    func testDetailTypeIsKeptOnKeyDetailsOnly() throws {
        let result = try validate([entry("fact", "Move-in is the 3rd.", key: true, type: "date"),
                                   entry("fact", "Paint is slate.", key: true, type: "color"),
                                   entry("fact", "Paint is slate.", key: true),
                                   entry("fact", "Plain.", type: "date"),
                                   entry("promise", "Send the form.", direction: "i_owe", key: true, type: "date")])
        XCTAssertEqual(result.items.map(\.detailType), ["date", "other", "other", "", ""])
    }

    func testWindowsCombineToTheHighestLevel() {
        let low = RecapSignal(level: "low", confidence: "high"), normal = RecapSignal(level: "normal", confidence: "high")
        XCTAssertEqual(RecapSignal.combined([low, RecapSignal(level: "low", confidence: "medium")]), RecapSignal(level: "low", confidence: "medium"))
        XCTAssertEqual(RecapSignal.combined([low, normal]), normal)
        XCTAssertEqual(RecapSignal.combined([nil, low]), low)
        XCTAssertNil(RecapSignal.combined([nil]))
    }

    func testLayoutStoresSignalAndTypeAndOlderLayoutsDecode() {
        let signal = RecapSignal(level: "high", confidence: "medium")
        let layout = RecapLayout.make(headings: [], groups: [("Lease", [0, 1])], uids: ["a", "b"],
                                      notes: [1: .init(key: true, type: "amount")], signal: signal)
        XCTAssertEqual(layout.signal, signal)
        XCTAssertEqual(layout.notes?["b"]?.type, "amount")
        XCTAssertEqual(RecapLayout.decode(layout.encoded()), layout)
        let old = RecapLayout.decode(#"{"groups":[],"auto":true,"notes":{"a":{"key":true}}}"#)
        XCTAssertNil(old?.signal)
        XCTAssertNil(old?.notes?["a"]?.type)
    }

    func testPromptAndSchemaAskForSignalLast() throws {
        XCTAssertEqual(ExtractionContract.promptVersion, 48)
        XCTAssertFalse(ExtractionContract.prompt.contains("floor of normal"), "prompt 47: a commitment no longer keeps a recap off low")
        XCTAssertTrue(ExtractionContract.prompt.contains("A commitment or key detail in it does not raise the level"))
        XCTAssertTrue(ExtractionContract.prompt.contains("SIGNAL (decide it last"))
        XCTAssertFalse(ExtractionContract.prompt.contains("When torn between high and normal, choose high"), "SIG1: no tie-break toward high")
        let schema = ExtractionContract.schema
        let sections = try XCTUnwrap(schema.range(of: #""sections":{"#)), signal = try XCTUnwrap(schema.range(of: #""signal":{"#, options: .backwards))
        XCTAssertLessThan(sections.lowerBound, signal.lowerBound, "the rating is written after the items it judges")
        // SIG3: a part's own rating follows that part's gist, before the items; the recap's own rating stays last.
        let part = try XCTUnwrap(schema.range(of: #""parts":{"#)), partSignal = try XCTUnwrap(schema.range(of: #""signal":{"#))
        XCTAssertLessThan(part.lowerBound, partSignal.lowerBound)
        XCTAssertLessThan(partSignal.lowerBound, sections.lowerBound)
        XCTAssertTrue(schema.contains(#""signal","signal_confidence"]"#))
        XCTAssertTrue(schema.contains(#""detail_type":{"type":"string","enum":["","date","amount","decision","change","person","place","instruction","other"]}"#))
    }
}

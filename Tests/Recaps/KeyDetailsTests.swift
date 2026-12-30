import XCTest
@testable import Recap

/// The model marks decisions and facts worth finding again. A recap with headings lists those details once,
/// above Commitments and the topic sections.
final class KeyDetailsTests: XCTestCase {
    private let start = Int64(1_794_000_000_000)
    private var card: RecapConversation {
        RecapConversation(id: "c", startMilliseconds: start, endMilliseconds: start + 60_000, lines: [], conversationID: 1, aiTitle: "Call")
    }
    private func item(_ uid: String, _ kind: String, _ text: String, direction: String = "none", state: String = "open") -> ProcessingStore.Item {
        ProcessingStore.Item(id: Int64(uid.utf8.reduce(0) { $0 &* 31 &+ Int($1) } & 0xFFFF), uid: uid, conversationID: 1, runID: 1, kind: kind, text: text, evidence: "",
                             direction: direction, personID: nil, personName: nil, threadID: nil, threadTitle: nil,
                             dueDate: "", confidence: "high", ownerState: state, ownerAt: nil, lastSeenRunID: nil, dupOf: nil, sources: [])
    }

    func testKeyDetailsLeadOnceAboveCommitmentsAndTopics() {
        let layout = RecapLayout(groups: [.init(heading: "Lease", items: ["f1", "f2", "f3"]), .init(heading: "Also", items: ["x"])], auto: true,
                                 notes: ["f2": .init(key: true), "f3": .init(label: "Deposit", key: true), "p1": .init(key: true)])
        let detail = ProcessingStore.RecapDetail(gist: "The lease is signed.", layout: layout, items: [
            item("p1", "promise", "Send Dana the form.", direction: "i_owe"),
            item("f1", "fact", "The unit faces east."),
            item("f2", "decision", "Move-in is December 3.", state: "edited"),
            item("f3", "fact", "The deposit is $1,800."),
            item("x", "fact", "Small talk.")])
        let content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertEqual(content.sections.map(\.title), ["Key details", "Commitments", "Lease", "Also"])
        XCTAssertEqual(content.sections[0].id, RecapSummaryContent.keyDetailsID)
        XCTAssertFalse(RecapSummaryContent.isFollowUps(content.sections[0].id))
        XCTAssertEqual(content.sections[0].points.map(\.id), ["f2", "f3"], "in order, an owner's edit stays key, a promise never is")
        XCTAssertEqual(content.sections[0].points[1].label, "Deposit")
        XCTAssertEqual(content.sections[1].points.map(\.id), ["p1"])
        XCTAssertEqual(content.sections[2].points.map(\.id), ["f1"], "a key detail is not repeated under its topic")
    }

    func testShortRecapStaysOneListWithKeyDetailsInIt() {
        // What the pipeline stores for a short recap: no model headings, everything under Key points.
        let layout = RecapLayout.make(headings: [], groups: [], uids: ["a", "b"], notes: [0: .init(key: true)])
        XCTAssertEqual(layout.groups.map(\.heading), [RecapTemplates.keyPoints])
        let detail = ProcessingStore.RecapDetail(gist: "Quick chat.", layout: layout, items: [
            item("a", "fact", "The lot is 40 feet."), item("b", "fact", "It is a corner lot.")])
        let content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertEqual(content.sections.map(\.title), [""])
        XCTAssertEqual(content.sections[0].points.map(\.id), ["a", "b"])
        let none = RecapSummaryContent(detail: .init(gist: "Quick chat.", layout: RecapLayout(groups: [], auto: true, notes: ["a": .init(key: true)]),
                                                     items: detail.items), conversation: card)
        XCTAssertEqual(none.sections.map(\.title), [""])
    }

    func testLayoutKeepsKeyNotesAndOlderLayoutsDecode() {
        let layout = RecapLayout.make(headings: [], groups: [("Lease", [0, 1])], uids: ["a", "b"], notes: [1: .init(key: true)])
        XCTAssertEqual(layout.notes, ["b": .init(key: true)])
        XCTAssertEqual(RecapLayout.decode(layout.encoded()), layout)
        let old = RecapLayout.decode(#"{"groups":[],"auto":true,"notes":{"a":{"label":"Price"}}}"#)
        XCTAssertNil(old?.notes?["a"]?.key)
    }

    func testValidatorKeepsKeyOnDecisionsAndFactsOnlyAndCapsIt() throws {
        let source = ExtractionSource(segmentID: 1, startTime: 0, endTime: 1_000, quote: "q")
        func entry(_ kind: String, _ text: String, direction: String = "none", confidence: String = "high", key: String = "true") -> String {
            #"{"evidence":"e","kind":"\#(kind)","text":"\#(text)","direction":"\#(direction)","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"\#(confidence)","same_as":"","label":"","subpoints":[],"key":\#(key)}"#
        }
        var entries = [entry("promise", "Call Dana", direction: "i_owe"), entry("promise", "Maybe call", direction: "i_owe", confidence: "low"),
                       entry("fact", "Plain", key: "false")]
        entries += (1...8).map { entry("fact", "Detail \($0)") }
        let reply = Data((#"{"title":"T","gist":"G","classification":"conversation","continues_previous":false,"parts":[],"people":[],"threads":[],"items":["#
            + entries.joined(separator: ",") + #"],"sections":[]}"#).utf8)
        let result = try ExtractionValidator().validate(reply, sourceMap: ["c1": source], people: [], threads: [], existingPeople: [])
        XCTAssertEqual(result.items.map(\.key), [false, false, false] + Array(repeating: true, count: 3) + Array(repeating: false, count: 5))
        let legacy = Data(#"{"title":"T","gist":"G","classification":"conversation","continues_previous":false,"parts":[],"people":[],"threads":[],"items":[{"evidence":"e","kind":"fact","text":"Old","direction":"none","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":"","label":"","subpoints":[]}],"sections":[]}"#.utf8)
        XCTAssertEqual(try ExtractionValidator().validate(legacy, sourceMap: ["c1": source], people: [], threads: [], existingPeople: []).items.first?.key, false)
    }

    func testPromptAsksForKeyDetails() {
        XCTAssertEqual(ExtractionContract.schemaVersion, 9)
        XCTAssertTrue(ExtractionContract.prompt.contains("schema v9"))
        XCTAssertTrue(ExtractionContract.prompt.contains("Set key true for at most 3 decisions and facts, never a promise"))
        XCTAssertTrue(ExtractionContract.schema.contains(#""label","subpoints","key","detail_type"]"#))
        XCTAssertTrue(ExtractionContract.schema.contains(#""key":{"type":"boolean"}"#))
        XCTAssertFalse(ExtractionContract.prompt.contains("task list"))
    }
}

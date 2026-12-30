import XCTest
@testable import Recap

/// LAY1: Auto recaps use the model's own headings, labels and sub-lines; to-dos lead by who owes.
final class LAY1Tests: XCTestCase {
    private let start = Int64(1_794_000_000_000)
    private var card: RecapConversation {
        RecapConversation(id: "c", startMilliseconds: start, endMilliseconds: start + 60_000, lines: [], conversationID: 1, aiTitle: "Call")
    }
    private func item(_ uid: String, _ kind: String, _ text: String, direction: String = "none", person: String? = nil,
                      state: String = "open") -> ProcessingStore.Item {
        ProcessingStore.Item(id: Int64(uid.utf8.reduce(0) { $0 &* 31 &+ Int($1) } & 0xFFFF), uid: uid, conversationID: 1, runID: 1, kind: kind, text: text, evidence: "",
                             direction: direction, personID: person == nil ? nil : 1, personName: person, threadID: nil, threadTitle: nil,
                             dueDate: "", confidence: "high", ownerState: state, ownerAt: nil, lastSeenRunID: nil, dupOf: nil, sources: [])
    }

    func testAutoLayoutKeepsModelHeadingsInOrderAndLeftoversGoBeforeAlso() {
        let layout = RecapLayout.make(headings: [], groups: [("Terms", [0, 1]), ("terms", [2, 0]), ("  ", [4]), ("Also", [3])],
                                      uids: ["a", "b", "c", "d", "e", nil],
                                      notes: [0: .init(label: "Price"), 4: .init(subpoints: ["one", "two"]), 5: .init(label: "gone"), 1: .init()])
        XCTAssertEqual(layout.groups, [.init(heading: "Terms", items: ["a", "b", "c"]), .init(heading: "Key points", items: ["e"]),
                                       .init(heading: "Also", items: ["d"])])
        XCTAssertEqual(layout.auto, true)
        XCTAssertEqual(layout.notes, ["a": .init(label: "Price"), "e": .init(subpoints: ["one", "two"])])
        XCTAssertEqual(RecapLayout.decode(layout.encoded()), layout)
    }

    func testAlsoStaysLastAcrossParts() {
        let layout = RecapLayout.make(headings: [], groups: [("Intro", [0]), ("Also", [1]), ("Later topic", [2])], uids: ["a", "b", "c", "d"])
        XCTAssertEqual(layout.groups.map(\.heading), ["Intro", "Later topic", "Key points", "Also"])
    }

    func testAutoLayoutCapsSectionsAndTemplateLayoutsStayAsBefore() {
        let groups: [(heading: String, items: [Int])] = (1...10).map { ("Part \($0)", [$0 - 1]) }
        let layout = RecapLayout.make(headings: [], groups: groups, uids: (1...10).map { "u\($0)" })
        XCTAssertEqual(layout.groups.count, RecapLayout.maxSections + 1, "eight headings, the rest under Key points")
        XCTAssertEqual(layout.groups.last?.items, ["u9", "u10"])
        let template = RecapLayout.make(headings: ["Decisions"], groups: [("Decisions", [0])], uids: ["a"])
        XCTAssertNil(template.auto)
        XCTAssertNil(template.notes)
        let old = RecapLayout.decode(#"{"groups":[{"heading":"Decisions","items":["a"]}]}"#)
        XCTAssertEqual(old?.groups.first?.items, ["a"]); XCTAssertNil(old?.auto); XCTAssertNil(old?.notes)
    }

    func testBuiltInOutlineIsAuto() {
        XCTAssertTrue(RecapTemplates.isAuto(RecapTemplates.conversationOutline))
        XCTAssertTrue(RecapTemplates.isAuto("decisions\nKey Points · follow-ups"))
        XCTAssertTrue(RecapTemplates.isAuto(nil))
        XCTAssertFalse(RecapTemplates.isAuto("Decisions · People"))
        XCTAssertFalse(RecapTemplates.isAuto(RecapTemplates.nightlyOutline))
        XCTAssertFalse(RecapTemplates.isAuto("Decisions: lead with money · Key points · Follow-ups"), "notes make it the owner's template")
    }

    func testToDosLeadByWhoOwesThenModelSections() {
        let layout = RecapLayout(groups: [.init(heading: "Partnership terms", items: ["t1", "t2", "p1"]), .init(heading: "Also", items: ["x"])],
                                 auto: true, notes: ["t1": .init(label: "MOU:", subpoints: ["Needed for the logo."])])
        let detail = ProcessingStore.RecapDetail(gist: "Dana is in.", layout: layout, items: [
            item("p1", "promise", "Send Dana the courses.", direction: "i_owe", person: "Dana"),
            item("p2", "promise", "Forward the PDF to her director.", direction: "owed_to_me", person: "Dana"),
            item("p3", "promise", "Mike will finish the course.", person: "Mike"),
            item("t1", "fact", "Standard for partners."),
            item("t2", "decision", "Link out to free courses."),
            item("x", "fact", "A blue folder is on the shelf."),
            item("left", "fact", "Placed nowhere."),
            item("gone", "fact", "Dropped.", state: "dropped")])
        let content = RecapSummaryContent(detail: detail, conversation: card)
        // Key details: one Commitments list, the owner's first, each saying who made it.
        XCTAssertEqual(content.sections.map(\.title), ["Commitments", "Partnership terms", "Key points", "Also"])
        XCTAssertEqual(content.sections[0].id, "follow-ups")
        XCTAssertTrue(RecapSummaryContent.isFollowUps(content.sections[0].id))
        XCTAssertEqual(content.sections[0].points.map(\.id), ["p1", "p2", "p3"])
        XCTAssertEqual(content.sections[0].points.map(\.attribution), ["You said you would…", "Dana", "Mike"])
        XCTAssertEqual(content.sections[1].points.map(\.id), ["t1", "t2"], "a promise placed in a section shows once, in Commitments")
        XCTAssertEqual(content.sections[1].points[0].label, "MOU")
        XCTAssertEqual(content.sections[1].points[0].subpoints, ["Needed for the logo."])
        XCTAssertFalse(content.sections.flatMap(\.points).contains { $0.id == "gone" })

        let md = RecapMarkdown.recap(card, detail: detail, timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(md.contains("## Commitments\n\n- Send Dana the courses."))
        XCTAssertTrue(md.contains("- **MOU:** Standard for partners.\n  - Needed for the logo.\n- Link out to free courses."))
    }

    func testShortRecapReadsAsOneListAndAnEditDropsTheLabel() {
        let layout = RecapLayout(groups: [.init(heading: RecapTemplates.keyPoints, items: ["a", "b"])], auto: true,
                                 notes: ["b": .init(label: "Price")])
        let detail = ProcessingStore.RecapDetail(gist: "Quick chat.", layout: layout, items: [
            item("a", "fact", "The lot is 40 feet."), item("b", "fact", "Owner's words.", state: "edited")])
        let content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertEqual(content.sections.map(\.title), [""])
        XCTAssertNil(content.sections[0].points[1].label)
        let md = RecapMarkdown.recap(card, detail: detail, timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"))
        XCTAssertFalse(md.contains("## \n"))
        XCTAssertTrue(md.contains("Quick chat.\n\n- The lot is 40 feet.\n- Owner's words."))
    }

    func testValidatorKeepsLabelsAndSubpointsAndOlderRepliesStillDecode() throws {
        let source = ExtractionSource(segmentID: 1, startTime: 0, endTime: 1_000, quote: "q")
        func reply(_ extra: String) -> Data {
            Data(#"{"title":"T","gist":"G","classification":"conversation","continues_previous":false,"looks_like_two":false,"split_at_line":0,"topic_shift":false,"people":[],"threads":[],"items":[{"evidence":"e","kind":"fact","text":"Price is $40","direction":"none","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":""\#(extra)}],"sections":[]}"#.utf8)
        }
        let result = try ExtractionValidator().validate(reply(#","label":"  Price ","subpoints":["a","  ","b","c","d"]"#), sourceMap: ["c1": source],
                                                        people: [], threads: [], existingPeople: [])
        XCTAssertEqual(result.items.first?.label, "Price")
        XCTAssertEqual(result.items.first?.subpoints, ["a", "b"], "at most 3 lines, blanks left out")
        XCTAssertTrue(result.hasLayout)
        let legacy = try ExtractionValidator().validate(reply(""), sourceMap: ["c1": source], people: [], threads: [], existingPeople: [])
        XCTAssertEqual(legacy.items.first?.label, ""); XCTAssertEqual(legacy.items.first?.subpoints, [])
    }

    func testPromptAsksForAutoLayout() {
        XCTAssertTrue(ExtractionContract.prompt.contains("LAYOUT (without TEMPLATE)"))
        XCTAssertTrue(ExtractionContract.prompt.contains("one to three plain sentences"))
        XCTAssertFalse(ExtractionContract.prompt.contains("double asterisks"))
        XCTAssertTrue(ExtractionContract.schema.contains(#""sections":{"type":"array","maxItems":8"#))
    }
}

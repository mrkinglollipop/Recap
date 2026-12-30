import XCTest
@testable import Recap

/// FMT1: recaps read like a scholarly article. The writer gives each section as prose citing its items; the app keeps
/// the items as the record and draws the prose in the owner's Recap Style.
final class FMT1Tests: XCTestCase {
    private let start = Int64(1_794_000_000_000)
    private var card: RecapConversation {
        RecapConversation(id: "c", startMilliseconds: start, endMilliseconds: start + 60_000, lines: [], conversationID: 1, aiTitle: "Lecture")
    }
    private func item(_ uid: String, _ text: String, state: String = "open") -> ProcessingStore.Item {
        ProcessingStore.Item(id: Int64(uid.utf8.reduce(0) { $0 &* 31 &+ Int($1) } & 0xFFFF), uid: uid, conversationID: 1, runID: 1, kind: "fact", text: text, evidence: "",
                             direction: "none", personID: nil, personName: nil, threadID: nil, threadTitle: nil,
                             dueDate: "", confidence: "high", ownerState: state, ownerAt: nil, lastSeenRunID: nil, dupOf: nil, sources: [])
    }

    func testWireCitationsBecomeRetainedPositionsAndDroppedItemsLoseThem() {
        // Wire positions 1 and 3 were kept as retained 0 and 1; position 2 was dropped by the validator.
        let retained = [1: 0, 3: 1]
        XCTAssertEqual(RecapProse.fromWire("Compost feeds soil [1]. Seeds follow [2, 3].", retained: { retained[$0] }),
                       "Compost feeds soil[[0]]. Seeds follow[[1]].")
        XCTAssertNil(RecapProse.fromWire("Nothing cited here.", retained: { retained[$0] }), "prose that cites nothing is drawn as the list")
        XCTAssertNil(RecapProse.fromWire("Only a dropped item [2].", retained: { retained[$0] }))
        XCTAssertEqual(RecapProse.fromWire("A [[1]] stray pair.", retained: { retained[$0] }), "A[[0]] stray pair.")
    }

    func testCitationsShiftAcrossWindowsAndResolveToUIDsOnlyWhenAllAreKept() {
        XCTAssertEqual(RecapProse.shifted("One[[0]] two[[2]].", by: 5), "One[[5]] two[[7]].")
        XCTAssertEqual(RecapProse.resolved("One[[0]] two[[1]].", uids: ["a", "b"]), "One[[a]] two[[b]].")
        XCTAssertNil(RecapProse.resolved("One[[0]] two[[1]].", uids: ["a", nil]), "prose never speaks for an item the recap lacks")
        XCTAssertEqual(RecapProse.citations(in: "One[[a]] two[[b]][[c]]."), ["a", "b", "c"])
    }

    /// FMT3: a body may cite a transcript line, `[cN]`, for a detail said there that no item holds. It is stored by
    /// segment and span, survives window shifts and uid resolution, and a body citing only lines is drawn as the list.
    func testLineCitationsAreStoredAndCarriedThrough() {
        let retained = [1: 0]
        let line: (Int) -> String? = { $0 == 7 ? RecapProse.lineKey(segmentID: 3, start: 100, end: 900) : nil }
        let wire = RecapProse.fromWire("Kai went through the plan [1, c7]. Dana joined [C 7; c99].", retained: { retained[$0] }, line: line)
        XCTAssertEqual(wire, "Kai went through the plan[[0]][[L:3:100:900]]. Dana joined[[L:3:100:900]].", "a line not in the request is dropped")
        XCTAssertNil(RecapProse.fromWire("Only a line [c7].", retained: { retained[$0] }, line: line), "a body always cites an item")
        let shifted = RecapProse.shifted(try! XCTUnwrap(wire), by: 4)
        XCTAssertEqual(shifted, "Kai went through the plan[[4]][[L:3:100:900]]. Dana joined[[L:3:100:900]].")
        XCTAssertEqual(RecapProse.resolved(shifted, uids: [nil, nil, nil, nil, "a"]),
                       "Kai went through the plan[[a]][[L:3:100:900]]. Dana joined[[L:3:100:900]].")
        XCTAssertTrue(RecapProse.line("L:3:100:900")! == (3, 100, 900))
        XCTAssertNil(RecapProse.line("a"))
        XCTAssertNil(RecapProse.line("L:3:900:100"))
    }

    func testBlocksReadRunInHeadingsQuotationsAndLists() {
        let body = """
        *Seed and soil.* Small steps add up[[a]].

        A gardener's saying opened the talk:
        > Water early, weed often.[[b]]

        1. Label the beds[[c]].
        2. Keep the paths clear[[d]].
        """
        XCTAssertEqual(RecapProse.blocks(body), [
            .paragraph(lead: "Seed and soil.", text: "Small steps add up[[a]]."),
            .paragraph(lead: nil, text: "A gardener's saying opened the talk:"),
            .quote("Water early, weed often.[[b]]"),
            .list(["Label the beds[[c]].", "Keep the paths clear[[d]]."])
        ])
        XCTAssertEqual(RecapProse.runs("A **key** point[[a]][[b]] *odd*."),
                       [.text("A **key** point"), .cite("a"), .cite("b"), .text(" odd.")])
    }

    func testEachStyleKeepsItsSideOfThePunctuation() {
        XCTAssertEqual(RecapProse.placingPunctuation("apart from tools[[a]].", before: true), "apart from tools.[[a]]")
        XCTAssertEqual(RecapProse.placingPunctuation("apart from tools.[[a]][[b]]", before: false), "apart from tools[[a]][[b]].")
        XCTAssertEqual(RecapWritingStyle.titleCase("illustrations and stories of the day"), "Illustrations and Stories of the Day")
        XCTAssertEqual(RecapWritingStyle(stored: "apa"), .apa)
        XCTAssertEqual(RecapWritingStyle(stored: ""), .turabian, "Turabian unless the owner picks APA")
    }

    func testLayoutKeepsEachSectionsProseAndOlderLayoutsStillDecode() {
        let layout = RecapLayout.make(headings: [], groups: [("Main message", [0, 1]), ("Sources", [2]), ("main message", [3])],
                                      uids: ["a", "b", "c", "d"],
                                      bodies: [0: "First[[0]] and[[1]].", 1: "Read[[2]].", 2: "More[[3]]."])
        XCTAssertEqual(layout.groups[0].body, "First[[a]] and[[b]].\n\nMore[[d]].", "bodies under one heading are joined")
        XCTAssertEqual(layout.groups[1].body, "Read[[c]].")
        XCTAssertEqual(RecapLayout.decode(layout.encoded()), layout)
        XCTAssertNil(RecapLayout.decode(#"{"groups":[{"heading":"Decisions","items":["a"]}]}"#)?.groups.first?.body)
    }

    func testContentDrawsProseUnlessACitedItemWasEditedOrRemoved() {
        let layout = RecapLayout(groups: [.init(heading: "Main message", items: ["a", "b"], body: "Compost first[[a]]; seeds follow[[b]]."),
                                          .init(heading: "Sources", items: ["c"], body: "Chapter 6[[c]].")], auto: true)
        var detail = ProcessingStore.RecapDetail(gist: "Garden finale.", layout: layout,
                                                 items: [item("a", "Compost first"), item("b", "Seeds follow"), item("c", "Chapter 6")])
        var content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertEqual(content.sections.map(\.prose), ["Compost first[[a]]; seeds follow[[b]].", "Chapter 6[[c]]."])
        detail.items[1] = item("b", "Seeds follow, owner's words", state: "edited")
        content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertNil(content.sections[0].prose, "an owner's edit shows in the list, not under stale prose")
        XCTAssertEqual(content.sections[1].prose, "Chapter 6[[c]].")
        detail.items[1] = item("b", "Seeds follow", state: "dropped")
        content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertNil(content.sections[0].prose)
    }

    func testValidatorReadsSectionBodies() throws {
        let reply = """
        {"title":"Lecture","gist":"Gardens.","classification":"conversation","continues_previous":false,"parts":[],"people":[],"threads":[],
         "items":[{"evidence":"Compost feeds","kind":"fact","text":"Compost feeds soil.","direction":"none","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":"","label":"","subpoints":[],"key":false,"detail_type":""}],
         "sections":[{"heading":"Main message","items":[1],"body":"Compost feeds soil [1]."}],"signal":"normal","signal_confidence":"high"}
        """
        let source = ExtractionSource(segmentID: 1, startTime: start, endTime: start + 1_000, quote: "Compost feeds")
        let result = try ExtractionValidator().validate(Data(reply.utf8), sourceMap: ["c1": source], people: [], threads: [], existingPeople: [])
        XCTAssertEqual(result.sections.first?.heading, "Main message")
        XCTAssertEqual(result.sectionBodies, [0: "Compost feeds soil[[0]]."])
    }

    /// FMT2: a body's `{cN}` becomes a stored voice token, like an item's text; the layout stores it reading "someone"
    /// and keeps the tokens as the template the voices fill in later. A token naming no line, or cut off, reads "someone".
    func testABodysVoiceTokensBecomeItsTemplate() throws {
        let reply = """
        {"title":"Lecture","gist":"Gardens.","classification":"conversation","continues_previous":false,"parts":[],"people":[],"threads":[],
         "items":[{"evidence":"Compost feeds","kind":"fact","text":"Compost feeds soil.","direction":"none","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":"","label":"","subpoints":[],"key":false,"detail_type":""}],
         "sections":[{"heading":"Main message","items":[1],"body":"{c1} argued that Compost feeds soil [1]. {c9} agreed [1]."}],"signal":"normal","signal_confidence":"high"}
        """
        let source = ExtractionSource(segmentID: 1, startTime: start, endTime: start + 1_000, quote: "Compost feeds")
        let result = try ExtractionValidator().validate(Data(reply.utf8), sourceMap: ["c1": source], people: [], threads: [], existingPeople: [])
        let token = "{voice:1:\(start):\(start + 1_000)}"
        XCTAssertEqual(result.sectionBodies, [0: "\(token) argued that Compost feeds soil[[0]]. Someone agreed[[0]]."])
        let layout = RecapLayout.make(headings: [], groups: [("Main message", [0])], uids: ["a"], bodies: result.sectionBodies)
        XCTAssertEqual(layout.groups[0].body, "Someone argued that Compost feeds soil[[a]]. Someone agreed[[a]].")
        XCTAssertEqual(layout.groups[0].bodyTemplate, "\(token) argued that Compost feeds soil[[a]]. Someone agreed[[a]].")
        let plain = RecapLayout.make(headings: [], groups: [("Main message", [0])], uids: ["a"], bodies: [0: "Plain[[0]]."])
        XCTAssertNil(plain.groups[0].bodyTemplate, "prose naming no line has no template")
    }
}

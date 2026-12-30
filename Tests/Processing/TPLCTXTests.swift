import XCTest
import GRDB
@testable import Recap

/// TPLCTX: a template's free-text "Context: …" note is the owner's guidance, sent on its own line.
final class TPLCTXTests: XCTestCase {
    func testContextIsParsedOutOfTheOutlineAndNeverAHeading() throws {
        let outline = "Decisions · Context: Weekly lectures; focus on the application\nFollow-ups: keep brief"
        XCTAssertEqual(RecapTemplates.context(outline), "Weekly lectures; focus on the application")
        XCTAssertEqual(RecapTemplates.headings(outline), ["Decisions", "Follow-ups"])
        XCTAssertEqual(RecapTemplates.withoutContext(outline), "Decisions \nFollow-ups: keep brief")
        XCTAssertNil(RecapTemplates.context("Decisions · Context"), "a heading named Context with no note stays a heading")
        XCTAssertEqual(RecapTemplates.headings("Decisions · Context"), ["Decisions", "Context"])
        XCTAssertNil(RecapTemplates.context("Decisions · Context:  "))
        XCTAssertNoThrow(try RecapTemplates.validate(outline: "Context: weekly staff calls"))
        XCTAssertNoThrow(try RecapTemplates.validate(outline: "A · B · C · D · E\nContext: five headings plus a note"))
        XCTAssertThrowsError(try RecapTemplates.validate(outline: "Context:"))
    }

    func testComposeKeepsTheNoteToOneEntry() {
        XCTAssertEqual(RecapTemplates.compose(headings: "Decisions · People", context: "Calls with Dana.\nFocus · money"),
                       "Decisions · People\nContext: Calls with Dana. Focus , money")
        XCTAssertEqual(RecapTemplates.compose(headings: "Decisions\nContext: old", context: ""), "Decisions")
        XCTAssertEqual(RecapTemplates.compose(headings: "", context: "Lectures"), "Context: Lectures")
        let composed = RecapTemplates.compose(headings: RecapTemplates.conversationOutline, context: "Lectures")
        XCTAssertEqual(RecapTemplates.context(composed), "Lectures")
    }

    func testAutoKeepsItsNoteAndPromptLinesStayByteIdenticalWithoutOne() {
        XCTAssertTrue(RecapTemplates.isAuto(RecapTemplates.conversationOutline + "\nContext: Lectures"))
        XCTAssertTrue(RecapTemplates.isAuto("Context: Lectures"))
        XCTAssertFalse(RecapTemplates.isAuto("Decisions · People\nContext: Lectures"))
        let plain = "Decisions\r\nPeople"
        XCTAssertEqual(RecapTemplates.promptLine(plain), RecapTemplates.promptLabel + "Decisions\\r\\nPeople")
        XCTAssertFalse(RecapTemplates.promptLine("Decisions\nContext: Lectures").contains("Lectures"))
        XCTAssertEqual(RecapTemplates.contextLine("Say \"hi\"\n"), RecapTemplates.contextLabel + "Say \\\"hi\\\"\\n")
        XCTAssertTrue(ExtractionContract.prompt.contains("CONTEXT is the owner's own note"))
    }

    func testRequestCarriesTheNoteForAutoAndForATemplate() throws {
        let f = try QueueFixture()
        let store = RecapTemplateStore(database: f.database)
        try store.save(.conversation, outline: RecapTemplates.conversationOutline + "\nContext: Weekly lectures")
        let auto = try f.conversation([("first words", t0, t0 + 5_000)])
        try store.save(.conversation, outline: "Decisions · People\nContext: Staff calls")
        let templated = try f.conversation([("later words", t0 + 3_600_000, t0 + 3_605_000)])
        let autoInput = try sentInput(f, auto), templatedInput = try sentInput(f, templated)
        XCTAssertFalse(autoInput.contains(RecapTemplates.promptLabel))
        XCTAssertTrue(autoInput.contains(RecapTemplates.contextLine("Weekly lectures") + "\nTRANSCRIPT:"))
        XCTAssertTrue(templatedInput.contains(RecapTemplates.promptLine("Decisions · People") + "\n" + RecapTemplates.contextLine("Staff calls") + "\nTRANSCRIPT:"))
    }

    private func sentInput(_ f: QueueFixture, _ id: Int64) throws -> String {
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        return input(of: try f.prepare(job).body)
    }
}

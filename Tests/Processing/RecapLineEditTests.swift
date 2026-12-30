import XCTest
import GRDB
@testable import Recap

/// FIXL1: a recap line fixed where it is read stays fixed: a rewrite keeps the owner's wording and never brings
/// back a removed line, the transcript words can be fixed in the same step without raising "Recap out of date",
/// and one Undo reverses all of it.
final class RecapLineEditTests: XCTestCase {
    private func edit(_ f: QueueFixture, _ uid: String, _ text: String, fix: RecapLineEdit.TranscriptFix? = nil) throws -> RecapLineEdit.Receipt? {
        try f.database.queue.write { db in try RecapLineEdit.edit(db, database: f.database, uid: uid, to: text, fixing: fix, at: f.now) }
    }

    func testEditIsKeptByARewriteAndRemoveStaysRemoved() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Evan says in part 2 section 2.4 the glaze needs cooling", t0, t0 + 5_000), ("The kiln delivery is April 12", t0 + 10_000, t0 + 15_000)])
        try f.extract(cid, extraction(items: [XItem(text: "Evan cited section 2.4 on cooling the glaze"), XItem(text: "Kiln delivery on April 15", chunks: ["c2"])]))
        let before = try f.items(cid)
        let receipt = try XCTUnwrap(edit(f, before[0].uid, "  Evan cited section 4:7–8\n on cooling the glaze "))
        XCTAssertEqual(receipt.kind, "update_item")
        _ = try f.database.queue.write { db in try RecapLineEdit.remove(db, database: f.database, uid: before[1].uid, at: f.now) }
        XCTAssertEqual(try f.items(cid).map(\.ownerState), ["edited", "dropped"])
        XCTAssertEqual(try f.items(cid)[0].text, "Evan cited section 4:7–8 on cooling the glaze", "one line, trimmed")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM owner_action WHERE uid=?", [receipt.key]), 1, "journaled, so it replays and reaches the Mirror")
        XCTAssertNil(try edit(f, before[0].uid, "Evan cited section 4:7–8 on cooling the glaze"), "the same words again change nothing")

        // Redo / a new template queue the same owner-requested re-extraction.
        try f.reextract(cid, model: "replacement-1")
        let prepared = try f.prepare(try XCTUnwrap(f.desired(cid).first))
        XCTAssertTrue(input(of: prepared.body).contains("i\(before[0].id) fact \"Evan cited section 4:7–8 on cooling the glaze\""), "the rewrite is told to keep the owner's words")
        XCTAssertTrue(input(of: prepared.body).contains("DROPPED (owner rejected; never re-emit): i\(before[1].id)"), "and never to bring the removed line back")
        try f.respond(prepared, extraction(items: [XItem(text: "Evan cited section 2.4", sameAs: "i\(before[0].id)")]))
        try f.queue.applyReady()
        let after = try f.items(cid).filter { $0.ownerState != "dropped" }
        XCTAssertEqual(after.map(\.text), ["Evan cited section 4:7–8 on cooling the glaze"])
    }

    func testTranscriptFixOffersTheReplacedWordsAndUndoReversesBoth() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Evan says in part 2 section 2.4 the glaze needs cooling", t0, t0 + 5_000)])
        try f.extract(cid, extraction(items: [XItem(text: "Evan cited section 2.4 on cooling the glaze")]))
        let uid = try XCTUnwrap(f.items(cid).first?.uid)
        let line = try XCTUnwrap(f.database.queue.read { db in try RecapLineEdit.line(db, uid: uid) })
        XCTAssertFalse(line.quotes.isEmpty, "the sheet shows what was said")
        let fix = try XCTUnwrap(f.database.queue.read { db in
            try RecapLineEdit.transcriptFix(db, line: line, to: "Evan cited section 4:7, on cooling the glaze")
        })
        XCTAssertEqual(fix.oldWords, "2.4"); XCTAssertEqual(fix.newWords, "4:7,")
        XCTAssertNil(try f.database.queue.read { db in try RecapLineEdit.transcriptFix(db, line: line, to: "Evan cited section 2.4 on the glaze") },
                     "words only taken out: nothing to fix in what was said")

        let hint = { try f.rows("SELECT update_hint FROM conversation WHERE id=?", [cid]).first?["update_hint"] as String? }
        let hintBefore = try hint()
        let receipt = try XCTUnwrap(edit(f, uid, "Evan cited section 4:7, on cooling the glaze", fix: fix))
        XCTAssertNotNil(receipt.correctionID)
        XCTAssertEqual(try f.rows("SELECT text FROM transcript_chunk").first?["text"] as String?, "Evan says in part 2 section 4:7, the glaze needs cooling")
        XCTAssertEqual(try hint(), hintBefore, "the recap already says the new words, so no Recap out of date note")

        try f.database.queue.write { db in try RecapLineEdit.undo(db, database: f.database, receipt) }
        XCTAssertEqual(try f.rows("SELECT text FROM transcript_chunk").first?["text"] as String?, "Evan says in part 2 section 2.4 the glaze needs cooling")
        XCTAssertEqual(try f.items(cid).first?.text, "Evan cited section 2.4 on cooling the glaze")
        XCTAssertEqual(try f.items(cid).first?.ownerState, "none", "Undo gives the line back to the recap")
        XCTAssertEqual(try hint(), hintBefore)
    }

    func testSuggestionForPreviousWordingCannotCorrectTranscriptOnImmediateSave() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Meet Jon at noon", t0, t0 + 5_000)])
        try f.extract(cid, extraction(items: [XItem(text: "Meet Jon at noon")]))
        let uid = try XCTUnwrap(f.items(cid).first?.uid)
        let line = try XCTUnwrap(f.database.queue.read { try RecapLineEdit.line($0, uid: uid) })
        let previous = try XCTUnwrap(f.database.queue.read {
            try RecapLineEdit.transcriptFix($0, line: line, to: "Meet John at noon")
        })
        // Done is still available while the next suggestion is waiting for the typing pause.
        let receipt = try XCTUnwrap(edit(f, uid, "Meet Joan at noon", fix: previous))
        XCTAssertEqual(try f.items(cid).first?.text, "Meet Joan at noon")
        XCTAssertNil(receipt.correctionID)
        XCTAssertEqual(try f.rows("SELECT text FROM transcript_chunk").first?["text"] as String?, "Meet Jon at noon")
    }

    func testBodySuggestionBindsToFullEditorTextIncludingGeneratedLead() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Meet Jon at noon", t0, t0 + 5_000)])
        try f.extract(cid, extraction(items: [XItem(text: "Meet Jon at noon")]))
        let uid = try XCTUnwrap(f.items(cid).first?.uid)
        let line = try XCTUnwrap(f.database.queue.read { try RecapLineEdit.line($0, uid: uid) })
        let full = "Jon: Meet John at noon"
        let fix = try XCTUnwrap(f.database.queue.read {
            try RecapLineEdit.transcriptFix($0, line: line, from: "Meet Jon at noon", to: "Meet John at noon", replacementText: full)
        })
        XCTAssertNotNil(fix.matching(full))
        XCTAssertNil(fix.matching("Meet John at noon"))
        XCTAssertNil(fix.matching("Jon: Meet John at noon!"), "Even an edit outside the corrected words invalidates the suggestion")
        let receipt = try XCTUnwrap(edit(f, uid, full, fix: fix))
        XCTAssertNotNil(receipt.correctionID)
        XCTAssertEqual(try f.rows("SELECT text FROM transcript_chunk").first?["text"] as String?, "Meet John at noon")
        XCTAssertNil(try f.database.queue.read {
            try RecapLineEdit.transcriptFix($0, line: line, from: "Meet Jon at noon", to: "Vendor: Meet Jon at noon", replacementText: "Vendor: Meet Jon at noon")
        }, "Changing only a generated lead must not correct spoken words")
    }

    func testSummaryEditIsKeptByARewrite() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.extract(cid, extraction(gist: "Model gist", items: []))
        _ = try XCTUnwrap(f.database.queue.write { db in try RecapLineEdit.editSummary(db, database: f.database, conversationID: cid, to: "Owner's summary", at: f.now) })
        try f.reextract(cid, model: "replacement-1")
        try f.extract(cid, extraction(gist: "Rewritten gist", items: []))
        XCTAssertEqual(try f.database.queue.read { db in try RecapLineEdit.currentSummary(db, conversationID: cid) }, "Owner's summary")
    }

    func testChangedWords() {
        XCTAssertEqual(RecapLineEdit.changedWords(from: "Met Jon at noon.", to: "Met John at noon.")?.old, "Jon")
        XCTAssertEqual(RecapLineEdit.changedWords(from: "Costs $40 total", to: "Costs $45 total")?.new, "$45")
        XCTAssertNil(RecapLineEdit.changedWords(from: "Met Jon", to: "Met Jon at noon"), "only added")
        XCTAssertNil(RecapLineEdit.changedWords(from: "a b c d e f g h", to: "s t u v w x y z"), "a rewrite, not a fix")
    }
}

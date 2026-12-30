import XCTest
import GRDB
@testable import Recap

/// Flow 13: owner-journal replay on a handed database (P10).
final class OwnerJournalTests: ForgetTestCase {
    let segUID = "orig-seg-uid-3"

    func journal(_ f: ForgetFixture) -> OwnerJournal {
        OwnerJournal(database: f.database, repository: f.repository, builder: f.builder, store: f.store,
                     settings: { [unowned f] in f.settings }, now: { [unowned f] in f.now })
    }
    /// A segment whose id differs from the journal's original (uids resolve, ids do not).
    func segment(_ f: ForgetFixture, id: Int64 = 42, uid: String? = nil) throws {
        try f.write { try $0.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(?,0,?)", arguments: [id, uid ?? self.segUID]) }
    }
    func itemPayload(uid: String, text: String, state: String = "confirmed", sources: [(String, Int64, Int64)],
                     person: String = "", thread: String = "", extra: [String: Any] = [:]) -> [String: Any] {
        var payload: [String: Any] = [
            "uid": uid, "kind": "fact", "text": text, "evidence": "\(text) evidence", "direction": "none", "person_name": person,
            "thread_title": thread, "due_date": "", "confidence": "high", "owner_state": state, "owner_at": 500,
            "sources": sources.map { ["segment_uid": $0.0, "start_time": $0.1, "end_time": $0.2, "quote": "\(text) quote"] }]
        for (key, value) in extra { payload[key] = value }
        return payload
    }
    func forgetPayload(_ ranges: [(uid: String, start: Int64, end: Int64, chosenStart: Int64, chosenEnd: Int64)]) -> [String: Any] {
        ["ranges": ranges.map { ["segment_uid": $0.uid, "start_time": $0.start, "end_time": $0.end, "chosen_start": $0.chosenStart, "chosen_end": $0.chosenEnd] }]
    }
    func unreplayed(_ f: ForgetFixture) throws -> [String] {
        try f.rows("SELECT uid FROM owner_action WHERE replayed_at IS NULL ORDER BY id").map { $0["uid"] as String }
    }
    func dump(_ f: ForgetFixture) throws -> [String] {
        try ["item", "item_source", "run", "person", "thread", "owner_action", "forgotten_range", "handoff", "handoff_source", "conversation", "transcript_chunk", "rollup_input", "job"].map { table in
            try f.rows("SELECT * FROM \(table) ORDER BY rowid").map(\.description).joined(separator: "|")
        }
    }

    // MARK: - DEL-4: edits a delete took

    /// DEL-4: renames and their Undo journal the recap text as a nested `mcp4` / `mcp4_undo` string. Deleting the card
    /// must blank them (the words stayed in the journal and its uploaded backups) and leave another card's rename alone,
    /// and replay must settle the blanked rows with no effect.
    func testForgetBlanksTheDeletedCardsRenamesAndUndoAndReplaySettlesThem() throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(title: "alpha original", items: [XItem(text: "alpha item")]))
        let c = try f.conversation([("charlie words", at(600), at(610))])
        try f.extract(c, extraction(title: "charlie original", items: [XItem(text: "charlie item")]))
        let keys: [String] = try f.database.queue.write { db in
            let first = try XCTUnwrap(try ConversationRename.rename(db, database: f.database, conversationID: a, to: "alpha secret title", at: f.now))
            try ConversationRename.undo(db, database: f.database, first)
            let second = try XCTUnwrap(try ConversationRename.rename(db, database: f.database, conversationID: a, to: "alpha second title", at: f.now + 1))
            let other = try XCTUnwrap(try ConversationRename.rename(db, database: f.database, conversationID: c, to: "charlie kept title", at: f.now + 2))
            return [first.key, second.key, other.key]
        }
        let before = try f.rows("SELECT payload FROM owner_action WHERE kind='edit'").map { $0["payload"] as String }
        XCTAssertTrue(before.contains { $0.contains("alpha secret title") } && before.contains { $0.contains("alpha original") }, "the fixture journals the text")

        _ = try f.commit(at(0), at(10))

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 0)
        let rows = try f.rows("SELECT uid,payload FROM owner_action WHERE kind='edit'").map { (uid: $0["uid"] as String, payload: $0["payload"] as String) }
        for words in ["alpha original", "alpha secret title", "alpha second title"] {
            XCTAssertFalse(rows.contains { $0.payload.contains(words) }, words)
        }
        for key in [keys[0], keys[0] + ":undo", keys[1]] {
            XCTAssertTrue(rows.contains { $0.uid == key && $0.payload.contains("\"forgotten\":true") }, key)
        }
        let other = try XCTUnwrap(rows.first { $0.uid == keys[2] }?.payload)
        XCTAssertTrue(other.contains("charlie kept title"))
        XCTAssertFalse(other.contains("forgotten"))

        try f.write { try $0.execute(sql: "UPDATE owner_action SET replayed_at=NULL WHERE uid IN (?,?,?)", arguments: [keys[0], keys[0] + ":undo", keys[1]]) }
        XCTAssertNoThrow(try journal(f).replay())
        for key in [keys[0], keys[0] + ":undo", keys[1]] {
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM owner_action WHERE uid=? AND replayed_at IS NOT NULL", [key]), 1, key)
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(a)]), 0)
    }

    /// DEL-4: a transcript fix Claude made through the feed (apply, Undo receipt, journal) is blanked, with its Undo
    /// receipt, only when its line went; a fix on a line the card keeps stays whole and undoable.
    func testForgetBlanksATranscriptFixAndItsUndoOnlyWhenItsLineWent() throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha keep", at(0), at(4)), ("alpha secret", at(100), at(110))])
        var keys: [String] = []
        try f.write { db in
            let start = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [a]))
            let lines = try XCTUnwrap(try ConversationTranscript.read(db, conversationID: a, store: f.store)?.lines)
            XCTAssertEqual(lines.count, 2)
            for (index, text) in ["alpha kept fixed", "secret fixed words"].enumerated() {
                var payload = ClaudeFeedPayload()
                payload.conversation_id = String(a)
                payload.idx = index
                payload.text = text
                payload.anchor = ClaudeFeedLineAnchor(start_ms: lines[index].startTime - start, text: lines[index].text)
                let item = ClaudeFeedItem(id: Int64(20 + index), kind: "fix_transcript", payload: payload)
                let key = ClaudeFeedApplier.key(account: "acct", id: item.id)
                try ClaudeFeedStore.record(db, account: "acct", item: item, importID: nil, title: "Fixed transcript")
                let undo = try ClaudeEdits.apply(item, key: key, db: db, database: f.database, at: f.now)
                try ClaudeEdits.persistUndo(undo, db: db, key: key)
                try ClaudeEdits.journal(db, key: key, item: item, at: f.now)
                keys.append(key)
            }
        }
        let secretUndo: String = try XCTUnwrap(try f.value("SELECT undo_json FROM claude_feed_application WHERE change_id=21"))
        XCTAssertTrue(secretUndo.contains("alpha secret"), "the receipt keeps the text before the fix")

        _ = try f.commit(at(100), at(110))

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 1, "the card keeps its first line")
        let kept: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [keys[0]]))
        XCTAssertTrue(kept.contains("alpha kept fixed"))
        XCTAssertFalse(kept.contains("forgotten"))
        let gone: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [keys[1]]))
        XCTAssertFalse(gone.contains("secret fixed words"))
        XCTAssertFalse(gone.contains("alpha secret"))
        XCTAssertTrue(gone.contains("\"forgotten\":true"))
        let keptUndo: String = try XCTUnwrap(try f.value("SELECT undo_json FROM claude_feed_application WHERE change_id=20"))
        XCTAssertTrue(keptUndo.contains("alpha keep"))
        XCTAssertNil(try f.value("SELECT undo_reason FROM claude_feed_application WHERE change_id=20") as String?)
        let goneUndo: String = try XCTUnwrap(try f.value("SELECT undo_json FROM claude_feed_application WHERE change_id=21"))
        XCTAssertFalse(goneUndo.contains("alpha secret"))
        XCTAssertFalse(goneUndo.contains("secret fixed words"))
        XCTAssertEqual(try f.value("SELECT undo_reason FROM claude_feed_application WHERE change_id=21") as String?, ForgetSteps.forgottenUndoReason)
    }

    /// Applies, receipts and journals a feed `fix_transcript` on the card's current line `index`, anchored as Claude reads it.
    @discardableResult
    func fixLine(_ db: Database, _ f: ForgetFixture, conversation: Int64, index: Int, to text: String, id: Int64) throws -> String {
        let start = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [conversation]))
        let lines = try XCTUnwrap(try ConversationTranscript.read(db, conversationID: conversation, store: f.store)?.lines)
        var payload = ClaudeFeedPayload()
        payload.conversation_id = String(conversation)
        payload.idx = index
        payload.text = text
        payload.anchor = ClaudeFeedLineAnchor(start_ms: lines[index].startTime - start, text: lines[index].text)
        let item = ClaudeFeedItem(id: id, kind: "fix_transcript", payload: payload)
        let key = ClaudeFeedApplier.key(account: "acct", id: item.id)
        try ClaudeFeedStore.record(db, account: "acct", item: item, importID: nil, title: "Fixed transcript")
        let undo = try ClaudeEdits.apply(item, key: key, db: db, database: f.database, at: f.now)
        try ClaudeEdits.persistUndo(undo, db: db, key: key)
        try ClaudeEdits.journal(db, key: key, item: item, at: f.now)
        return key
    }

    /// DEL-4: a kept line fixed twice no longer holds the first fix's words. A delete elsewhere on the card must leave
    /// both fixes whole: blanking the first would leave Restore unable to find the line the second fix was anchored to.
    func testForgetLeavesChainedFixesOnAKeptLineAndRestoreReappliesThem() throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha keep", at(0), at(4)), ("alpha secret", at(100), at(110))])
        var keys: [String] = []
        try f.write { db in
            keys.append(try self.fixLine(db, f, conversation: a, index: 0, to: "alpha first fix", id: 30))
            keys.append(try self.fixLine(db, f, conversation: a, index: 0, to: "alpha second fix", id: 31))
            keys.append(try self.fixLine(db, f, conversation: a, index: 1, to: "secret fixed words", id: 32))
        }

        _ = try f.commit(at(100), at(110))

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 1, "the card keeps its first line")
        for (key, words) in [(keys[0], "alpha first fix"), (keys[1], "alpha second fix")] {
            let payload: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [key]))
            XCTAssertTrue(payload.contains(words), key)
            XCTAssertFalse(payload.contains("forgotten"), key)
        }
        XCTAssertNil(try f.value("SELECT undo_reason FROM claude_feed_application WHERE change_id=30") as String?)
        let firstUndo: String = try XCTUnwrap(try f.value("SELECT undo_json FROM claude_feed_application WHERE change_id=30"))
        XCTAssertTrue(firstUndo.contains("alpha keep"), "the first fix's receipt keeps the line before it")
        let gone: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [keys[2]]))
        XCTAssertTrue(gone.contains("\"forgotten\":true"), "the deleted line's fix is still blanked")

        // Restore over a copy from before the fixes: both replay in order and the kept line ends as the owner left it.
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='alpha keep' WHERE text='alpha second fix'")
            try db.execute(sql: "UPDATE owner_action SET replayed_at=NULL WHERE uid IN (?,?)", arguments: [keys[0], keys[1]])
        }
        XCTAssertNoThrow(try journal(f).replay())
        for key in [keys[0], keys[1]] {
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM owner_action WHERE uid=? AND replayed_at IS NOT NULL", [key]), 1, key)
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE text='alpha second fix'"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE text='alpha keep'"), 0)
    }

    /// DEL-4: an earlier delete or regroup can move the card's start, so a fix's anchor (relative to the start Claude
    /// saw) no longer points at its line. A later delete whose span that stale position falls in must not blank the
    /// fix of a line the card keeps.
    func testForgetLeavesAKeptFixWhenTheCardsStartMovedSinceTheFix() throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha opening", at(0), at(4)), ("alpha keep", at(20), at(24)), ("alpha secret", at(40), at(50))])
        var key = ""
        var anchor: Int64 = 0
        try f.write { db in
            key = try self.fixLine(db, f, conversation: a, index: 1, to: "alpha kept fixed", id: 40)
            let start = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [a]))
            anchor = at(20) - start
            // As ConversationBuilder's rebound writes it after an earlier partial delete: the start moves later, so
            // start + the fix's anchor now lands inside the span deleted below.
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?", arguments: [at(40) - anchor, a])
        }
        XCTAssertGreaterThan(anchor, 0)

        _ = try f.commit(at(40), at(50))

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE text='alpha kept fixed'"), 1, "the fixed line is kept")
        let payload: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [key]))
        XCTAssertTrue(payload.contains("alpha kept fixed"))
        XCTAssertFalse(payload.contains("forgotten"))
        let undo: String = try XCTUnwrap(try f.value("SELECT undo_json FROM claude_feed_application WHERE change_id=40"))
        XCTAssertTrue(undo.contains("alpha keep"))
        XCTAssertNil(try f.value("SELECT undo_reason FROM claude_feed_application WHERE change_id=40") as String?)
    }

    /// DEL-4 (Bugbot): a note Claude added to a card later merged into a survivor moves with its item. A partial delete
    /// that takes the note must blank it, though the card the note names (the merged-in one) still exists.
    func testForgetBlanksANoteOnAMergedInCardWhenItsItemWent() throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha keep", at(0), at(4))])
        let b = try f.conversation([("bravo secret", at(600), at(610))])
        var key = ""
        try f.write { db in
            var payload = ClaudeFeedPayload()
            payload.conversation_id = String(b)
            payload.text = "bravo secret note"
            let item = ClaudeFeedItem(id: 50, kind: "add_note", payload: payload)
            key = ClaudeFeedApplier.key(account: "acct", id: item.id)
            try ClaudeFeedStore.record(db, account: "acct", item: item, importID: nil, title: "Added a note")
            let undo = try ClaudeEdits.apply(item, key: key, db: db, database: f.database, at: f.now)
            try ClaudeEdits.persistUndo(undo, db: db, key: key)
            try ClaudeEdits.journal(db, key: key, item: item, at: f.now)
            // A merge as Combine leaves it: the merged-in card stays as history, its items and span go to the survivor.
            try db.execute(sql: "UPDATE conversation SET state='merged',merged_into=? WHERE id=?", arguments: [a, b])
            try db.execute(sql: "UPDATE item SET conversation_id=? WHERE conversation_id=?", arguments: [a, b])
            try db.execute(sql: "UPDATE conversation SET end_time=? WHERE id=?", arguments: [at(610), a])
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE uid=? AND conversation_id=?", ["mcp-note:" + key, a]), 1)

        _ = try f.commit(at(600), at(610))

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 1, "the survivor keeps its own line")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [b]), 1, "the merged-in card is still there")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE uid=?", ["mcp-note:" + key]), 0, "the delete took the note")
        let payload: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [key]))
        XCTAssertFalse(payload.contains("bravo secret note"))
        XCTAssertTrue(payload.contains("\"forgotten\":true"))
    }

    /// DEL-4 (Bugbot): a reminder Claude made keeps its follow-up in Recap. A partial delete that takes that follow-up
    /// must blank the reminder's title and notes, keep what removes the outside reminder, and leave the card's other edits.
    func testForgetBlanksAReminderWhoseFollowUpWent() throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha secret", at(0), at(4)), ("alpha keep", at(100), at(110))])
        var key = ""
        try f.write { db in
            var payload = ClaudeFeedPayload()
            payload.conversation_id = String(a)
            payload.title = "Call the secret clinic"
            payload.notes = "secret reminder notes"
            let item = ClaudeFeedItem(id: 60, kind: "create_reminder", payload: payload)
            key = ClaudeFeedApplier.key(account: "acct", id: item.id)
            // The local half of ClaudeExternal.applyExternal: the follow-up (sourced at the card's first line) and its receipt.
            let uid = "mcp-reminder:" + key
            var undo = ClaudeEditUndo(conversationID: a, day: try String.fetchOne(db, sql: "SELECT day FROM conversation WHERE id=?", arguments: [a]))
            try undo.capture(db, table: "item", filter: "uid=?", values: [.string(uid)])
            try ClaudeEdits.addItem(db, database: f.database, conversation: a, uid: uid, text: "Call the secret clinic", kind: "promise", payload: payload)
            undo.externalID = "reminder-1"
            undo.externalKind = "create_reminder"
            try ClaudeFeedStore.record(db, account: "acct", item: item, importID: nil, title: "Call the secret clinic")
            try ClaudeEdits.persistUndo(undo, db: db, key: key)
            try ClaudeEdits.journal(db, key: key, item: item, at: f.now)
        }

        _ = try f.commit(at(0), at(4))

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [a]), 1, "the card keeps its second line")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE uid=?", ["mcp-reminder:" + key]), 0, "the delete took the follow-up")
        let payload: String = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE uid=?", [key]))
        XCTAssertFalse(payload.contains("secret clinic"))
        XCTAssertFalse(payload.contains("secret reminder notes"))
        XCTAssertTrue(payload.contains("\"forgotten\":true"))
        let receipt: String = try XCTUnwrap(try f.value("SELECT undo_json FROM claude_feed_application WHERE change_id=60"))
        XCTAssertTrue(receipt.contains("reminder-1"), "the receipt still removes the outside reminder")
        XCTAssertEqual(try f.value("SELECT undo_reason FROM claude_feed_application WHERE change_id=60") as String?, ForgetSteps.forgottenUndoReason)
        // Audit P53-1: Activity shows the stored title, so the forgotten words must be gone from it too.
        let title: String = try XCTUnwrap(try f.value("SELECT title FROM claude_feed_application WHERE change_id=60"))
        XCTAssertFalse(title.lowercased().contains("secret clinic"), "the stored Activity title no longer holds the forgotten words")
        let shown = try ClaudeFeedStore(database: f.database).activity(account: "acct")
        XCTAssertEqual(shown.map(\.id), [60])
        XCTAssertFalse(shown.contains { $0.title.lowercased().contains("secret clinic") }, "Activity no longer shows the forgotten title")
    }

    // MARK: - Replay over a snapshot

    /// Hunt 3 DB-1: after the snapshot, Claude added a note to a conversation and the owner then forgot all of it.
    /// Replay must not put the note back on the doomed conversation (with no source line it made the forget's delete
    /// refuse and rolled back the whole Restore).
    func testReplayOfANoteOnAConversationForgottenLaterDoesNotFailRestore() throws {
        let f = try ForgetFixture()
        try segment(f)
        let c = try f.conversation([("charlie secret", at(600), at(610))], segment: 42)
        let note = #"{"created_at":0,"id":10,"kind":"add_note","payload":{"conversation_id":"\#(c)","text":"Bring the receipts"}}"#
        try f.journal(kind: "edit", itemUID: nil, payload: ["by": "Claude", "mcp4": note], replayed: false, uid: "claude:acct:10")
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([(segUID, at(599), at(611), at(600), at(610))]), replayed: false, uid: "r2")

        XCTAssertNoThrow(try journal(f).replay())

        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [c]), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE text='Bring the receipts'"), 0)
        XCTAssertEqual(try unreplayed(f), [])
    }

    /// Catches replay that applies forgets after the rows they cover, loses the journal's wider
    /// hull, inserts an item citing a forgotten range (now or on a retry), mints a run per row, or
    /// writes a new journal row. Segments are renumbered: uids resolve.
    func testReplayOverASnapshot() throws {
        let f = try ForgetFixture()
        try segment(f)
        let a = try f.conversation([("alpha keep", at(0), at(5)), ("alpha more", at(5), at(10))], segment: 42)
        try f.extract(a, extraction(items: [XItem(text: "alpha item")]))
        let x = try XCTUnwrap(try f.items(a).first)
        let c = try f.conversation([("charlie secret", at(600), at(610))], segment: 42)
        try f.extract(c, extraction(title: "charlie title", items: [XItem(text: "charlie item")]))
        try f.journal(kind: "edit", itemUID: x.uid, payload: itemPayload(uid: x.uid, text: "edited text", state: "edited", sources: [(segUID, at(0), at(5))]), replayed: false, uid: "r1")
        try f.journal(kind: "confirm", itemUID: "y-uid", payload: itemPayload(uid: "y-uid", text: "restored y", sources: [(segUID, at(1), at(2))], person: "Quinn", thread: "Quilts"), replayed: false, uid: "r2")
        try f.journal(kind: "confirm", itemUID: "z-uid", payload: itemPayload(uid: "z-uid", text: "cites forgotten", sources: [(segUID, at(601), at(602))]), replayed: false, uid: "r3")
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([(segUID, at(599), at(611), at(600), at(610))]), replayed: false, uid: "r4")
        let forgetRows = try f.count("SELECT COUNT(*) FROM owner_action WHERE kind='forget'")

        let result = try journal(f).replay()

        let runs = try f.rows("SELECT * FROM run WHERE kind='journal_replay'")
        XCTAssertEqual(runs.count, 1)
        let run: Int64 = runs[0]["id"]
        XCTAssertEqual(result.runID, run)
        XCTAssertEqual(runs[0]["provider"] as String, "journal"); XCTAssertEqual(runs[0]["origin"] as String, "journal")
        XCTAssertEqual(runs[0]["target"] as String, "restore"); XCTAssertNil(runs[0]["job_id"] as Int64?)
        // Existing item: the owner fields.
        let edited = try XCTUnwrap(try f.store.item(uid: x.uid))
        XCTAssertEqual(edited.text, "edited text"); XCTAssertEqual(edited.ownerState, "edited"); XCTAssertEqual(edited.ownerAt, 500)
        // Missing item: inserted whole and frozen with the replay run, its person and topic made.
        let y = try XCTUnwrap(try f.store.item(uid: "y-uid"))
        XCTAssertEqual(y.runID, run); XCTAssertEqual(y.ownerState, "confirmed"); XCTAssertEqual(y.conversationID, a)
        XCTAssertEqual(y.personName, "Quinn"); XCTAssertEqual(y.threadTitle, "Quilts")
        XCTAssertEqual(y.sources.map(\.segmentID), [42])
        XCTAssertEqual(try f.rows("SELECT owner_named,run_id FROM person WHERE name='Quinn'").map { $0["run_id"] as Int64 }, [run])
        // The forget: the journal's wider hull kept (decision 21), applied before row 3.
        let range = try XCTUnwrap(try f.rows("SELECT * FROM forgotten_range").first)
        XCTAssertEqual(range["segment_id"] as Int64, 42)
        XCTAssertEqual(range["start_time"] as Int64, at(599)); XCTAssertEqual(range["end_time"] as Int64, at(611))
        XCTAssertEqual(range["chosen_start"] as Int64, at(600)); XCTAssertEqual(range["chosen_end"] as Int64, at(610))
        XCTAssertNil(try f.store.item(uid: "z-uid"), "an item citing a forgotten range is not inserted")
        // Steps 2 to 6 removed the snapshot's text and blanked the restored rows; no journal row was written.
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE text LIKE 'charlie%'"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [c]), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE body LIKE '%charlie%'"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE text LIKE 'charlie%'"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM owner_action WHERE kind='forget'"), forgetRows)
        let z = try XCTUnwrap(try f.payloads().first { $0["uid"] as? String == "z-uid" })
        XCTAssertEqual(z["text"] as? String, ""); XCTAssertEqual(z["evidence"] as? String, "")
        XCTAssertEqual((z["sources"] as? [[String: Any]])?.first?["quote"] as? String, "")
        XCTAssertEqual(try unreplayed(f), [])
        XCTAssertEqual(result.replayed.count, 4)

        // A later retry does not insert it either, and makes no run.
        try journal(f).retryPending()
        XCTAssertNil(try f.store.item(uid: "z-uid"))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM run WHERE kind='journal_replay'"), 1)
    }

    /// Hunt 3 SYNC-3: Restore can read an action from a former backup phone that the newer snapshot already moved past.
    func testAnOlderActionDoesNotOverwriteANewerOwnerDecision() throws {
        let f = try ForgetFixture()
        try segment(f)
        let a = try f.conversation([("alpha keep", at(0), at(5))], segment: 42)
        try f.extract(a, extraction(items: [XItem(text: "alpha item")]))
        let x = try XCTUnwrap(try f.items(a).first)
        try f.write { try $0.execute(sql: "UPDATE item SET text='newer text',owner_state='edited',owner_at=900 WHERE uid=?", arguments: [x.uid]) }
        try f.journal(kind: "edit", itemUID: x.uid, payload: itemPayload(uid: x.uid, text: "older text", state: "edited", sources: [(segUID, at(0), at(5))]), replayed: false, uid: "old-1")

        _ = try journal(f).replay()

        let item = try XCTUnwrap(try f.store.item(uid: x.uid))
        XCTAssertEqual(item.text, "newer text"); XCTAssertEqual(item.ownerAt, 900)
        XCTAssertEqual(try unreplayed(f), [], "the older action is settled, not left waiting")
    }

    // MARK: - Replay on an empty database (R25)

    /// Catches text kept in the journal because its segment or item does not exist here: a row
    /// citing a forgotten range on an unknown segment ends with no text, evidence or quotes; a row
    /// outside every range keeps its text; both wait.
    func testReplayOnAnEmptyDatabaseBlanksByEveryForgetRange() throws {
        let f = try ForgetFixture()
        try f.journal(kind: "confirm", itemUID: "never", payload: itemPayload(uid: "never", text: "secret words", sources: [("missing-seg", at(1), at(2))]), replayed: false, uid: "r1")
        try f.journal(kind: "confirm", itemUID: "elsewhere", payload: itemPayload(uid: "elsewhere", text: "kept words", sources: [("missing-seg", at(100), at(101))]), replayed: false, uid: "r2")
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([("missing-seg", at(0), at(10), at(0), at(10))]), replayed: false, uid: "r3")
        try journal(f).replay()
        let payloads = try f.payloads()
        XCTAssertEqual(payloads[0]["text"] as? String, ""); XCTAssertEqual(payloads[0]["evidence"] as? String, "")
        XCTAssertEqual((payloads[0]["sources"] as? [[String: Any]])?.first?["quote"] as? String, "")
        XCTAssertEqual(payloads[1]["text"] as? String, "kept words")
        XCTAssertEqual(try unreplayed(f), ["r1", "r2", "r3"], "unknown segments: every row waits")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item"), 0)
    }

    // MARK: - Replay waits

    /// Catches a row applied too early (into no conversation) or dropped for good: with the
    /// segment registered but no conversation built, the row waits; after a drain,
    /// `retryPending()` applies it with the same replay run.
    func testRowWithNoConversationWaitsAndAppliesAfterADrain() throws {
        let f = try ForgetFixture()
        try segment(f)
        try f.chunk("alpha words", at(0), at(10), segment: 42)
        try f.journal(kind: "confirm", itemUID: "w-uid", payload: itemPayload(uid: "w-uid", text: "waiting", sources: [(segUID, at(1), at(2))]), replayed: false, uid: "r1")
        let first = try journal(f).replay()
        XCTAssertEqual(first.waiting.count, 1)
        XCTAssertEqual(try unreplayed(f), ["r1"])
        XCTAssertNil(try f.store.item(uid: "w-uid"))
        try f.builder.drain()
        let second = try journal(f).retryPending()
        XCTAssertEqual(second.replayed.count, 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM run WHERE kind='journal_replay'"), 1, "the newest run is reused")
        XCTAssertEqual(try f.store.item(uid: "w-uid")?.runID, first.runID)
        XCTAssertEqual(try unreplayed(f), [])
    }

    // MARK: - Hand-off replay

    final class RecordingProtocol: URLProtocol {
        static let seen = Box(0)
        override class func canInit(with request: URLRequest) -> Bool { seen.value += 1; return false }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    }

    /// Catches replay sending a hand-off again (R44) or reaching the network: a `handoff` row
    /// restores a `sent` hand-off and a frozen item, with no request made; no file in
    /// Core/Processing imports EventKit.
    func testHandoffRowRestoresASentHandoffWithNoRequest() throws {
        let f = try ForgetFixture()
        try segment(f)
        try f.conversation([("alpha words", at(0), at(10))], segment: 42)
        URLProtocol.registerClass(RecordingProtocol.self)
        defer { URLProtocol.unregisterClass(RecordingProtocol.self) }
        RecordingProtocol.seen.value = 0
        try f.journal(kind: "handoff", itemUID: "h-item", payload: itemPayload(uid: "h-item", text: "call the plumber", sources: [(segUID, at(1), at(2)), (segUID, at(3), at(4))],
                                                                       extra: ["handoff_uid": "h-1", "destination": "reminders", "external_id": "ext-1", "sent_at": 777, "status": "ignored"]),
                      replayed: false, uid: "r1")
        try journal(f).replay()
        let item = try XCTUnwrap(try f.store.item(uid: "h-item"))
        XCTAssertEqual(item.ownerState, "confirmed")
        let handoff = try XCTUnwrap(try f.rows("SELECT * FROM handoff").first)
        XCTAssertEqual(handoff["uid"] as String, "h-1"); XCTAssertEqual(handoff["state"] as String, "sent")
        XCTAssertEqual(handoff["destination"] as String, "reminders"); XCTAssertEqual(handoff["external_id"] as String?, "ext-1")
        XCTAssertEqual(handoff["sent_at"] as Int64?, 777); XCTAssertEqual(handoff["target_id"] as String, "")
        XCTAssertEqual(handoff["sent_text"] as String, "call the plumber"); XCTAssertEqual(handoff["item_id"] as Int64?, item.id)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM handoff_source"), 2)
        XCTAssertEqual(RecordingProtocol.seen.value, 0, "no request")

        let processing = RepoFile.url("Core/Processing")
        let sources = try FileManager.default.contentsOfDirectory(at: processing, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(sources.isEmpty)
        for source in sources { XCTAssertFalse(try String(contentsOf: source, encoding: .utf8).contains("import EventKit"), source.lastPathComponent) }
    }

    /// Flow 13 step 4. Catches a hand-off record lost when its item cites a forgotten range: the
    /// record is still restored `sent`, with `item_id` NULL and `sent_text` empty.
    func testHandoffOfAForgottenItemKeepsTheRecordWithNoText() throws {
        let f = try ForgetFixture()
        try segment(f)
        try f.conversation([("alpha words", at(0), at(10))], segment: 42)
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([(segUID, at(0), at(10), at(0), at(10))]), replayed: false, uid: "r0")
        try f.journal(kind: "handoff", itemUID: "h-item", payload: itemPayload(uid: "h-item", text: "secret", sources: [(segUID, at(1), at(2))],
                                                                       extra: ["handoff_uid": "h-1", "destination": "notion", "sent_at": 9]), replayed: false, uid: "r1")
        try journal(f).replay()
        let handoff = try XCTUnwrap(try f.rows("SELECT * FROM handoff").first)
        XCTAssertNil(handoff["item_id"] as Int64?); XCTAssertEqual(handoff["sent_text"] as String, ""); XCTAssertEqual(handoff["state"] as String, "sent")
        XCTAssertNil(try f.store.item(uid: "h-item"))
        XCTAssertEqual(try unreplayed(f), [])
    }

    // MARK: - Decision 14 and 15

    /// Catches a wrong kind mapping: `done` (which the schema cannot store) applies as `confirm`,
    /// `not-mine` as `drop`, and rows owned by other slices have no item effect here.
    func testAppliedKindMapping() {
        XCTAssertEqual(OwnerJournal.appliedKind("done"), "confirm")
        XCTAssertEqual(OwnerJournal.appliedKind("confirm"), "confirm")
        XCTAssertEqual(OwnerJournal.appliedKind("handoff"), "confirm")
        XCTAssertEqual(OwnerJournal.appliedKind("not-mine"), "drop")
        XCTAssertEqual(OwnerJournal.appliedKind("drop"), "drop")
        XCTAssertEqual(OwnerJournal.appliedKind("edit"), "edit")
        for kind in ["merge", "unmerge", "import", "made-rename", "made-delete", "forget"] { XCTAssertNil(OwnerJournal.appliedKind(kind), kind) }
    }

    /// Catches `not-mine` not dropping, a payload `status` read, `merge`/`unmerge`/`import`
    /// consumed by this replay, made-item rows left pending, and a second replay that changes
    /// anything (runs included).
    func testNotMineStatusOtherSlicesRowsAndReplayingTwice() throws {
        let f = try ForgetFixture()
        try segment(f)
        let a = try f.conversation([("alpha words", at(0), at(10))], segment: 42)
        try f.extract(a, extraction(items: [XItem(text: "alpha item")]))
        let x = try XCTUnwrap(try f.items(a).first)
        try f.journal(kind: "not-mine", itemUID: x.uid, payload: itemPayload(uid: x.uid, text: "alpha item", state: "dropped", sources: [(segUID, at(0), at(10))], extra: ["status": "done"]), replayed: false, uid: "r1")
        for (kind, uid) in [("merge", "m1"), ("unmerge", "m2"), ("import", "m3")] { try f.journal(kind: kind, itemUID: nil, payload: [:], replayed: false, uid: uid) }
        try f.journal(kind: "made-rename", itemUID: nil, payload: ["uid": "made", "title": "t"], replayed: false, uid: "m4")
        try f.journal(kind: "made-delete", itemUID: nil, payload: ["uid": "made"], replayed: false, uid: "m5")
        try journal(f).replay()
        XCTAssertEqual(try f.store.item(uid: x.uid)?.ownerState, "dropped")
        XCTAssertEqual(try unreplayed(f), ["m1", "m2", "m3"])

        let before = try dump(f)
        try journal(f).replay()
        XCTAssertEqual(try dump(f), before, "nothing pending this replay can act on: nothing written, no run")
        try journal(f).retryPending()
        XCTAssertEqual(try dump(f), before)
    }

    // MARK: - Fix 1 round, finding 3: idempotence

    /// Catches a replay path that is not idempotent (forget, item edit, frozen insert, person,
    /// hand-off): every row reset to `replayed_at = NULL` and replayed again (with `retryPending`,
    /// which reuses the run, as decision 15 says) leaves every table as it was.
    func testReplayingEveryRowAgainChangesNothing() throws {
        let f = try ForgetFixture()
        try segment(f)
        let a = try f.conversation([("alpha keep", at(0), at(10))], segment: 42)
        try f.extract(a, extraction(items: [XItem(text: "alpha item")]))
        let x = try XCTUnwrap(try f.items(a).first)
        try f.conversation([("charlie secret", at(600), at(610))], segment: 42)
        try f.journal(kind: "edit", itemUID: x.uid, payload: itemPayload(uid: x.uid, text: "edited", state: "edited", sources: [(segUID, at(0), at(5))], person: "Quinn"), replayed: false, uid: "r1")
        try f.journal(kind: "confirm", itemUID: "y", payload: itemPayload(uid: "y", text: "restored", sources: [(segUID, at(1), at(2))], thread: "Quilts"), replayed: false, uid: "r2")
        try f.journal(kind: "handoff", itemUID: "h", payload: itemPayload(uid: "h", text: "send me", sources: [(segUID, at(3), at(4))],
                                                                  extra: ["handoff_uid": "h-1", "destination": "reminders", "sent_at": 9]), replayed: false, uid: "r3")
        try f.journal(kind: "drop", itemUID: "gone", payload: itemPayload(uid: "gone", text: "cites forgotten", state: "dropped", sources: [(segUID, at(601), at(602))]), replayed: false, uid: "r4")
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([(segUID, at(599), at(611), at(600), at(610))]), replayed: false, uid: "r5")
        try journal(f).replay()
        XCTAssertEqual(try unreplayed(f), [])
        XCTAssertNotNil(try f.store.item(uid: "y")); XCTAssertNotNil(try f.store.item(uid: "h"))
        let before = try dump(f)

        try f.write { try $0.execute(sql: "UPDATE owner_action SET replayed_at=NULL") }
        try journal(f).retryPending()
        XCTAssertEqual(try dump(f), before)
    }

    /// Catches a retried forget row that recreates a range it already applied, or that never
    /// applies the late one: a two-range row with one unknown segment applies the known range and
    /// waits; once the segment exists, a retry adds exactly the other range; a further retry adds nothing.
    func testTwoRangeForgetRowWithALateSegment() throws {
        let f = try ForgetFixture()
        try segment(f)
        try f.conversation([("alpha words", at(0), at(10))], segment: 42)
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([(segUID, at(0), at(10), at(0), at(10)), ("late-seg", at(300), at(310), at(300), at(310))]),
                      replayed: false, uid: "r1")
        try journal(f).replay()
        XCTAssertEqual(try f.rows("SELECT segment_id FROM forgotten_range").map { $0["segment_id"] as Int64 }, [42])
        XCTAssertEqual(try unreplayed(f), ["r1"], "one range unresolved: the row waits")

        try segment(f, id: 43, uid: "late-seg")
        try f.conversation([("late words", at(300), at(310))], segment: 43)
        try journal(f).retryPending()
        XCTAssertEqual(try f.rows("SELECT segment_id,COUNT(*) AS n FROM forgotten_range GROUP BY segment_id ORDER BY segment_id").map { [$0["segment_id"] as Int64, $0["n"] as Int64] }, [[42, 1], [43, 1]])
        XCTAssertEqual(try unreplayed(f), [])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 0)
        try f.write { try $0.execute(sql: "UPDATE owner_action SET replayed_at=NULL") }
        try journal(f).retryPending()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 2)
    }

    // MARK: - Decision 3

    /// Catches replay of a forget row in a shape other than IM-E's Delete writes: the row
    /// `TranscriptRepository.deleteImportRows` journals on one database is replayed on another
    /// whose segment has that uid, and recreates the range there.
    func testReplayAcceptsTheRowIMEsDeleteWrites() throws {
        let source = try ForgetFixture()
        try source.write { db in
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,state,created_at) VALUES('imp','text','paste',0,'now','ready',0)")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,kind,import_id) VALUES(5,?,?,'imported-seg','text',?)", arguments: [Double(at(0)) / 1000, Double(at(10)) / 1000, id])
            try source.repository.deleteImportRows(id: id, in: db, journal: true)
        }
        let row = try XCTUnwrap(try source.rows("SELECT payload FROM owner_action WHERE kind='forget'").first)
        let payload: String = row["payload"]

        let f = try ForgetFixture()
        try segment(f, id: 3, uid: "imported-seg")
        try f.conversation([("words", at(2), at(4))], segment: 3)
        try f.write { try $0.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,uploaded_at) VALUES('ime','forget',1,?,1)", arguments: [payload]) }
        try journal(f).replay()
        let range = try XCTUnwrap(try f.rows("SELECT * FROM forgotten_range").first)
        XCTAssertEqual(range["segment_id"] as Int64, 3)
        XCTAssertEqual(range["chosen_start"] as Int64, at(0)); XCTAssertEqual(range["chosen_end"] as Int64, at(10))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 0)
        XCTAssertEqual(try unreplayed(f), [])
    }

    func testRejectedCorrectionWaitsWithoutBlockingForgetOrPartiallyApplying() throws {
        let f = try ForgetFixture()
        try segment(f)
        try f.conversation([("Marco stays", at(0), at(10)), ("line changed since correction", at(300), at(310)),
                            ("forget me", at(600), at(610))], segment: 42)
        let changes: [[String: Any]] = [
            ["segment_uid": segUID, "start_time": Double(at(0)) / 1000,
             "original_text": "Marco stays", "corrected_text": "Marek stays",
             "old_words": "Marco", "new_words": "Marek"],
            ["segment_uid": segUID, "start_time": Double(at(300)) / 1000,
             "original_text": "line changed since correction", "corrected_text": "replacement",
             "old_words": "no longer present", "new_words": "replacement"]
        ]
        try f.journal(kind: "transcript-correction", itemUID: nil,
                      payload: ["action": "apply", "changes": changes], replayed: false, uid: "correction")
        try f.journal(kind: "forget", itemUID: nil,
                      payload: forgetPayload([(segUID, at(600), at(610), at(600), at(610))]),
                      replayed: false, uid: "forget")

        let result = try journal(f).replay()

        XCTAssertEqual(result.waiting.count, 1)
        XCTAssertEqual(try unreplayed(f), ["correction"])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE text='forget me'"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE text='Marco stays'"), 1,
                       "the correction payload rolls back as a unit")
    }

    func testReplayedForgetClearsCorrectionHintFromRetiredCombinedOwner() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("First conversation.", at(0), at(10))], segment: 42)
        let second = try f.conversation([("Marco is forgotten.", at(600), at(610))], segment: 43)
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE segment_id=43", []) as Int64?)
        try f.write {
            try $0.execute(sql: "UPDATE conversation SET update_hint='{\"added_speech_ms\":120000}' WHERE id=?",
                           arguments: [second])
            try TranscriptCorrections.apply($0, conversation: second, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
        }
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .combineAny(first, second)
        try f.journal(kind: "forget", itemUID: nil,
                      payload: forgetPayload([(ForgetFixture.segmentUID(43), at(600), at(610), at(600), at(610))]),
                      replayed: false, uid: "forget-combined")

        try journal(f).replay()

        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [second]) as String?)
        XCTAssertTrue(hint.contains("added_speech_ms"))
        XCTAssertFalse(hint.contains("Marco"))
        XCTAssertFalse(hint.contains("Marek"))
    }

    // MARK: - Kill mid-replay

    /// Catches a replay that commits in pieces: a throw just before the commit rolls the whole
    /// replay back (no run, no range, no item, every row still pending); a second replay applies it.
    func testAKillMidReplayRollsEverythingBack() throws {
        let f = try ForgetFixture()
        try segment(f)
        try f.conversation([("alpha words", at(0), at(10)), ("charlie", at(600), at(610))], segment: 42)
        try f.journal(kind: "confirm", itemUID: "y", payload: itemPayload(uid: "y", text: "restored", sources: [(segUID, at(1), at(2))]), replayed: false, uid: "r1")
        try f.journal(kind: "forget", itemUID: nil, payload: forgetPayload([(segUID, at(600), at(610), at(600), at(610))]), replayed: false, uid: "r2")
        let before = try dump(f)
        let killed = journal(f)
        killed.beforeCommit = { throw SimulatedKill() }
        XCTAssertThrowsError(try killed.replay())
        XCTAssertEqual(try dump(f), before)
        try journal(f).replay()
        XCTAssertNotNil(try f.store.item(uid: "y"))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 1)
        XCTAssertEqual(try unreplayed(f), [])
    }
}

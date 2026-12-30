import XCTest
import GRDB
@testable import Recap

final class OwnerCorrectionTests: XCTestCase {
    private func edit(_ f: QueueFixture, _ cid: Int64, _ changes: [String: ClaudeJSON]) throws -> ClaudeEditUndo {
        try f.database.queue.write { db in
            let payload = ClaudeFeedPayload(by: "Claude", conversation_id: String(cid), changes: changes)
            return try ClaudeEdits.apply(ClaudeFeedItem(id: 1, kind: "update_recap", payload: payload), key: "edt1", db: db, database: f.database)
        }
    }
    private func body(_ f: QueueFixture, _ cid: Int64) throws -> [String: ClaudeJSON] {
        let raw = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)]).first?["body"] as String?)
        return try JSONDecoder().decode([String: ClaudeJSON].self, from: Data(raw.utf8))
    }
    func testOwnerTitleGistAndSectionsSurviveVoiceEditAndContractRefresh() throws {
        for reason in ["voice", "contract"] {
            let f = try QueueFixture(onDisk: true)
            let cid = try f.conversation([("Original words", t0, t0 + 4_000)])
            let desiredBefore = try f.desired(cid).filter { $0.reason != "new" }.map(\.id)
            try f.extract(cid, extraction(items: [XItem(text: "Original item")]))
            let sections: ClaudeJSON = .array([.object(["heading": .string("Owner section"), "body": .string("Keep these words")])])
            _ = try edit(f, cid, ["title": .string("Owner title"), "gist": .string(""), "summary_sections": sections])
            try f.database.queue.close()
            try f.reopen()
            if reason == "voice" {
                try FileManager.default.createDirectory(at: f.uploads, withIntermediateDirectories: true)
                let speakers = SpeakerStore(database: f.database, now: { f.now })
                speakers.processingEnabled = { true }; speakers.extractionSettings = { f.settings }
                var vector = [Float](repeating: 0, count: 256); vector[0] = 1
                try speakers.commit(segmentID: 1, batchStart: t0,
                    turns: [.init(start: t0, end: t0 + 4_000, label: "S1", embedding: vector, loudness: -20)],
                    through: t0 + 4_000, expectedForgetRevision: 0)
                _ = try speakers.assign(XCTUnwrap(speakers.speakers(conversationID: cid).first), toNewPersonNamed: "Alex", now: f.now)
                // Past the voice-edit debounce here and under COST1's longer one (wip/cost1: at least 5 minutes).
                f.now += 600_000
            } else {
                try f.write { db in
                    try db.execute(sql: "UPDATE job SET job_key='previous-contract-' || id,generation='previous-contract-' || id")
                    try db.execute(sql: "UPDATE run SET prompt_version=0 WHERE kind='extract'")
                    // A newer transcript too: COST1 refreshes a stale contract only then (r.input_rev<c.transcript_rev).
                    try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [cid])
                    XCTAssertFalse(try ProcessingQueue.refreshContract(db, conversation: cid, settings: f.settings, now: f.now), "v2 step 10: contract refresh never queues a published recap")
                }
            }
            XCTAssertEqual(try f.desired(cid).filter { $0.reason != "new" }.map(\.id), desiredBefore, "v2 steps 9–10: voice and contract edits never queue automatic re-extraction")
            let result = try body(f, cid)
            XCTAssertEqual(result["title"], .string("Owner title"), reason)
            XCTAssertEqual(result["gist"], .string(""), "An intentionally empty owner gist stays empty: \(reason)")
            XCTAssertEqual(result["summary_sections"], sections, reason)
            XCTAssertEqual(try f.items(cid).map(\.text), ["Original item"])
        }
    }
    func testOnlyTouchedSummaryFieldsAreHeldAndUndoRestoresOwnership() throws {
        for field in ["title", "gist"] {
            let f = try QueueFixture()
            let cid = try f.conversation([("Original words", t0, t0 + 4_000)])
            try f.extract(cid, extraction(items: []))
            let undo = try edit(f, cid, [field: .string("Owner value")])
            try f.reextract(cid, model: "replacement-1")
            try f.extract(cid, extraction(title: "New title", gist: "New gist", items: []))
            let result = try body(f, cid)
            XCTAssertEqual(result[field], .string("Owner value"))
            let untouched = field == "title" ? "gist" : "title"
            XCTAssertEqual(result[untouched], .string(untouched == "title" ? "New title" : "New gist"))
            try f.write { db in for statement in undo.statements { try statement.run(db) } }
            try f.reextract(cid, model: "replacement-2")
            try f.extract(cid, extraction(title: "After undo title", gist: "After undo gist", items: []))
            XCTAssertEqual(try body(f, cid)[field], .string(field == "title" ? "After undo title" : "After undo gist"))
        }
    }
    /// The owner's Separate: owner-edited fields described the whole card, so neither half keeps
    /// them; each half is written from its own lines, and the edited recap stays in Versions.
    func testOwnerSeparateDropsWholeCardOwnerFieldsAndKeepsThemInVersions() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Drive talk", t0, t0 + 10_000), ("Workshop talk", t0 + 70_000, t0 + 80_000)])
        try f.extract(cid, extraction(title: "Whole", items: []))
        _ = try edit(f, cid, ["title": .string("Owner title"), "gist": .string("Owner gist")])
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        let split = try operations.separate(cid, at: 2)
        let right = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertNotEqual(right, cid)
        XCTAssertTrue(try f.rows("SELECT id FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)]).isEmpty)
        let versions = try RecapVersionStore(database: f.database).versions(conversationID: cid)
        XCTAssertTrue(versions.contains { $0.body.contains("Owner title") }, "the edited recap can be restored from Versions")
        try f.extract(cid, extraction(title: "Drive", gist: "Drive gist", items: []))
        try f.extract(right, extraction(title: "Workshop", gist: "Workshop gist", items: []))
        XCTAssertEqual(try body(f, cid)["title"], .string("Drive"))
        XCTAssertEqual(try body(f, cid)["gist"], .string("Drive gist"))
        XCTAssertEqual(try body(f, right)["title"], .string("Workshop"))
        XCTAssertEqual(try f.count("SELECT title_owner_edited+gist_owner_edited+sections_owner_edited FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)]), 0)
        try operations.undo(split)
        XCTAssertEqual(try f.store.conversations().map(\.id), [cid])
        XCTAssertEqual(try body(f, cid)["title"], .string("Owner title"), "Undo brings back the recap Separate kept")
        XCTAssertEqual(try body(f, cid)["gist"], .string("Owner gist"))
        XCTAssertTrue(try f.desired(cid).isEmpty, "Undo buys no new recap")
        let after = try RecapVersionStore(database: f.database).versions(conversationID: cid)
        XCTAssertTrue(after.contains { $0.body.contains("Drive gist") }, "the halves' recaps stay in Versions")
    }
    /// Undo right after Separate, before either half has a recap: the owner's edited recap comes back as it was.
    func testUndoOfSeparateRightAwayRestoresTheEditedRecap() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Drive talk", t0, t0 + 10_000), ("Workshop talk", t0 + 70_000, t0 + 80_000)])
        try f.extract(cid, extraction(title: "Whole", items: []))
        _ = try edit(f, cid, ["title": .string("Owner title"), "gist": .string("Owner gist")])
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        let split = try operations.separate(cid, at: 2)
        XCTAssertEqual(try f.store.conversations().count, 2)
        try operations.undo(split)
        XCTAssertEqual(try f.store.conversations().map(\.id), [cid])
        XCTAssertEqual(try body(f, cid)["title"], .string("Owner title"))
        XCTAssertEqual(try body(f, cid)["gist"], .string("Owner gist"))
        XCTAssertTrue(try f.desired(cid).isEmpty, "Undo buys no new recap")
    }
    /// A|BC, then B|C, then Undo of the first: the rebuilt AB card is not the card the whole recap
    /// described, so it gets its own recap (queued), not the ABC one.
    func testUndoOfAnEarlierSeparateUnderALaterOneWritesANewRecap() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Drive talk", t0, t0 + 10_000), ("Lunch talk", t0 + 70_000, t0 + 80_000), ("Workshop talk", t0 + 140_000, t0 + 150_000)])
        XCTAssertEqual(try f.store.conversations().count, 1)
        try f.extract(cid, extraction(title: "Whole", items: []))
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        let first = try operations.separate(cid, at: 2)
        let right = try XCTUnwrap(f.store.conversations().last).id
        _ = try operations.separate(right, at: 2)
        XCTAssertEqual(try f.store.conversations().count, 3)
        try operations.undo(first)
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.map(\.startTime), [t0, t0 + 140_000])
        XCTAssertEqual(rows.first?.id, cid)
        let body = try f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)]).first.map { $0["body"] as String }
        XCTAssertFalse(body?.contains("Whole") ?? false, "the ABC recap is not put on AB")
        XCTAssertFalse(try f.desired(cid).isEmpty, "AB gets its own recap")
    }
    /// Only an active owner Separate inside the card drops its owner-edited fields. A forget that
    /// splits the card is a structural owner action too, but the part that keeps the card keeps them.
    func testForgetThatSplitsACardKeepsOwnerFields() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Drive talk", t0, t0 + 10_000), ("Middle talk", t0 + 100_000, t0 + 110_000),
                                      ("Workshop talk", t0 + 200_000, t0 + 210_000)])
        XCTAssertEqual(try f.store.conversations().count, 1)
        try f.extract(cid, extraction(title: "Whole", items: []))
        _ = try edit(f, cid, ["title": .string("Owner title")])
        try f.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE text='Middle talk'")
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(1,?,?,?,?,'none')",
                           arguments: [t0 + 100_000, t0 + 110_000, t0 + 100_000, t0 + 110_000])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,1,0)",
                           arguments: [t0 + 100_000, t0 + 110_000])
        }
        try f.builder.drain()
        XCTAssertEqual(try f.store.conversations().count, 2, "the forget split the card")
        XCTAssertEqual(try body(f, cid)["title"], .string("Owner title"))
    }
    func testEditWhileFirstExtractionIsInFlightWinsAtApply() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Original words", t0, t0 + 4_000)])
        let prepared = try f.prepare(try XCTUnwrap(f.desired(cid).first))
        _ = try edit(f, cid, ["title": .string("Late owner title")])
        XCTAssertEqual(try f.respond(prepared, extraction(title: "Machine title", gist: "Fresh gist", items: [])), .received)
        try f.queue.applyReady()
        let result = try body(f, cid)
        XCTAssertEqual(result["title"], .string("Late owner title"))
        XCTAssertEqual(result["gist"], .string("Fresh gist"))
    }
    func testLateAudioRetainsOwnerSummaryBeforeAndAfterApply() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Original words", t0, t0 + 4_000)])
        try f.extract(cid, extraction(items: []))
        _ = try edit(f, cid, ["title": .string("Owner title")])
        try f.chunk("Later words", t0 + 5_000, t0 + 8_000)
        try f.builder.drain()
        XCTAssertEqual(try body(f, cid)["title"], .string("Owner title"))
        XCTAssertTrue(try f.desired(cid).isEmpty, "v2 step 6: late audio offers an owner update instead of automatic extraction")
        XCTAssertEqual(try body(f, cid)["title"], .string("Owner title"))
        XCTAssertEqual(try body(f, cid)["gist"], .string("Gist"))
    }
    func testDeviceFallbackKeepsOwnerFieldsAndRefreshesUntouchedFields() async throws {
        let f = try QueueFixture()
        let cid = try f.p7Conversation([("Original words", t0, t0 + 4_000)])
        let onDevice = Flag(); onDevice.value = true
        let clock = Box(f.now)
        let first = await f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(first, 1)
        _ = try edit(f, cid, ["gist": .string("Owner gist")])
        try f.chunk("Later words", t0 + 5_000, t0 + 8_000)
        try f.builder.drain()
        let extractor = P7FakeExtractor { input in
            LocalExtractionOutput(title: "Refreshed device title", gist: "Machine gist", items: P7FakeExtractor.standard(input).items)
        }
        let second = await f.p7Runner([extractor], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(second, 0, "v2 step 6: late audio does not automatically rerun device extraction")
        XCTAssertEqual(try body(f, cid)["gist"], .string("Owner gist"))
        XCTAssertEqual(try body(f, cid)["title"], .string("Device title"))
    }
    func testCorrectedTranscriptSurvivesRepeatedReplacementAndReextraction() throws {
        let f = try QueueFixture(onDisk: true)
        let cid = try f.conversation([("Alex: Wrong words", t0, t0 + 2_000), ("Untouched line", t0 + 2_000, t0 + 4_000)])
        try f.extract(cid, extraction(items: []))
        _ = try edit(f, cid, ["title": .string("Owner upgrade title"), "gist": .string("Owner upgrade gist")])
        try f.write { db in
            var p = ClaudeFeedPayload(by: "Claude", conversation_id: String(cid))
            p.text = "Owner corrected words"; p.idx = 0
            _ = try ClaudeEdits.apply(ClaudeFeedItem(id: 2, kind: "fix_transcript", payload: p), key: "edt1-line", db: db, database: f.database)
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id,frame_count,sealed) VALUES(1,2,1)")
        }
        let correctedID = try XCTUnwrap(f.rows("SELECT id FROM transcript_chunk ORDER BY start_time,id").first?["id"] as Int64?)
        try f.database.queue.close()
        try f.reopen()
        let repository = try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false)
        for pass in 1...2 {
            let provenance = STTProvenance(engine: "fixture", model: "upgrade-\(pass)", quantization: "none", version: "1", rank: 30 + pass)
            let snapshot = try repository.beginReplacement(segment: 1, provenance: provenance)
            let pieces = [TimedTranscript(startUnixMilliseconds: UInt64(t0), endUnixMilliseconds: UInt64(t0 + 2_000), text: "Machine overwrites correction", engine: "fixture", isFinal: true),
                          TimedTranscript(startUnixMilliseconds: UInt64(t0 + 2_000), endUnixMilliseconds: UInt64(t0 + 4_000), text: "Refreshed untouched line \(pass)", engine: "fixture", isFinal: true)]
            try repository.swapReplacement(snapshot, accepted: pieces, rejected: [], frameCount: 2, consumedFileSize: 0, consumedThrough: t0 + 4_000)
            let lines = try f.rows("SELECT id,text FROM transcript_chunk ORDER BY start_time,id")
            XCTAssertEqual(lines.count, 2)
            XCTAssertEqual(lines.first?["id"] as Int64?, correctedID)
            XCTAssertEqual(lines.first?["text"] as String?, "Alex: Owner corrected words")
            XCTAssertEqual(lines.last?["text"] as String?, "Refreshed untouched line \(pass)")
            try f.builder.drain()
            XCTAssertTrue(try f.desired(cid).isEmpty, "v2 step 6: transcript replacement records an update hint without automatic extraction")
            XCTAssertEqual(try body(f, cid)["title"], .string("Owner upgrade title"))
            XCTAssertEqual(try body(f, cid)["gist"], .string("Owner upgrade gist"))
            XCTAssertEqual(try f.rows("SELECT text FROM transcript_chunk WHERE id=?", [correctedID]).first?["text"] as String?, "Alex: Owner corrected words")
        }
    }
    /// Audit: Claude edits applied by a pre-EDT1 build keep their ownership after the upgrade, but
    /// only while still shown; Undo of such an edit (legacy snapshot) releases the restored row.
    func testUpgradeMarksStillShownClaudeEditsAndLegacyUndoReleasesThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("edt1-backfill.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "tplc-ask-template")
        var recapUndo = ClaudeEditUndo(conversationID: 1), lineUndo = ClaudeEditUndo(conversationID: 1), undoneUndo = ClaudeEditUndo(conversationID: 1)
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,100)")
            for (id, text) in [(1, "Alex: Machine words"), (2, "Machine line two"), (3, "Machine line three")] {
                try db.execute(sql: "INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine) VALUES(?,1,?,?,?,'fixture')", arguments: [id, 100 + id, 101 + id, text])
            }
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'journal_replay','1',0,'journal','Claude',1,1,'journal',0)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{\"title\":\"Machine title\",\"gist\":\"Machine gist\"}',0,1)")
            // The pre-EDT1 build: snapshot, then write. A later re-extraction already replaced the gist.
            try recapUndo.save(db, table: "summary", filter: "scope='conversation' AND scope_key=?", values: [.string("1")])
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Claude title\",\"gist\":\"Re-extracted gist\"}'")
            try lineUndo.save(db, table: "transcript_chunk", filter: "id=?", values: [.number(1)])
            try db.execute(sql: "UPDATE transcript_chunk SET text='Alex: Claude words' WHERE id=1")
            try undoneUndo.save(db, table: "transcript_chunk", filter: "id=?", values: [.number(2)])
            let edits: [(Int64, String, ClaudeFeedPayload, ClaudeEditUndo, Bool)] = [
                (10, "update_recap", ClaudeFeedPayload(by: "Claude", conversation_id: "1", changes: ["title": .string("Claude title"), "gist": .string("Claude gist")]), recapUndo, false),
                (11, "fix_transcript", { var p = ClaudeFeedPayload(by: "Claude", conversation_id: "1"); p.text = "Claude words"; p.idx = 0; return p }(), lineUndo, false),
                (12, "fix_transcript", { var p = ClaudeFeedPayload(by: "Claude", conversation_id: "1"); p.text = "Machine line two"; p.idx = 1; return p }(), undoneUndo, true)]
            for (id, kind, payload, undo, undone) in edits {
                let key = ClaudeFeedApplier.key(account: "mcp4", id: id)
                try ClaudeEdits.journal(db, key: key, item: ClaudeFeedItem(id: id, kind: kind, payload: payload))
                try db.execute(sql: "INSERT INTO claude_feed_application(account_id,change_id,kind,title,state,undone,undo_json) VALUES('mcp4',?,?,'Edit','applied',?,?)",
                               arguments: [id, kind, undone, String(decoding: try JSONEncoder().encode(undo), as: UTF8.self)])
            }
        }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.write { db in
            let flags = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT title_owner_edited,gist_owner_edited,sections_owner_edited FROM summary"))
            XCTAssertEqual([flags[0], flags[1], flags[2]] as [Int], [1, 0, 0], "Claude's title is still shown; the gist was already replaced")
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT owner_edited FROM transcript_chunk ORDER BY id"), [1, 0, 0], "an undone fix is not owned")
            try OwnerCorrections.runUndo(db, recapUndo.statements)
            try OwnerCorrections.runUndo(db, lineUndo.statements)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT json_extract(body,'$.title') FROM summary"), "Machine title")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT title_owner_edited+gist_owner_edited+sections_owner_edited FROM summary"), 0)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk WHERE id=1"), "Alex: Machine words")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT sum(owner_edited) FROM transcript_chunk"), 0)
        }
    }
}

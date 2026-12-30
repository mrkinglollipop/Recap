import XCTest
import GRDB
@testable import Recap

/// Flow 12 steps 1 to 7 and the order around them (P10).
final class ForgetTests: ForgetTestCase {
    let day = "2026-11-11", week = "2026-W46"

    /// A closed conversation of `chunks`, extracted with one person "Dana", one topic "Garden"
    /// and one item citing its first line.
    @discardableResult
    func extracted(_ f: ForgetFixture, _ chunks: [(String, Int64, Int64)], title: String = "Title", gist: String = "Gist",
                   person: String = "Dana", thread: String = "Garden", item: String = "an item") throws -> Int64 {
        let id = try f.conversation(chunks)
        try f.extract(id, extraction(title: title, gist: gist, people: [("np1", person)], threads: [("nt1", thread)],
                                     items: [XItem(text: item, person: "np1", thread: "nt1")]))
        return id
    }
    func itemRow(_ f: ForgetFixture, uid: String, conversation: Int64, run: Int64, text: String = "x", owner: String = "none",
                 person: Int64? = nil, dupOf: Int64? = nil, source: (Int64, Int64)? = nil) throws -> Int64 {
        var id: Int64 = 0
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state,person_id,dup_of) VALUES(?,?,?,'fact',?,'high',?,?,?)
                """, arguments: [uid, conversation, run, text, owner, person, dupOf])
            id = db.lastInsertedRowID
            if let source {
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'quote')", arguments: [id, source.0, source.1])
            }
        }
        return id
    }

    // MARK: - The basic forget (R22, R24, R44)

    /// Catches any store left holding the forgotten conversation: chunks, items, the row with its
    /// links (R24), the conversation, day and week summaries and job bodies all go in one commit;
    /// the hand-off keeps its id and state with its text blanked (R44); the range is written; the
    /// playback stop ran before the transaction (R22); the journal row carries no text.
    func testBasicForgetDeletesEveryDerivedRowInOneTransaction() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("alpha one", at(0), at(5)), ("alpha two", at(5), at(10))])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_person WHERE conversation_id=?", [a]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_thread WHERE conversation_id=?", [a]), 1)
        let rollup = try f.insertRun(kind: "day", target: day)
        try f.insertSummary(scope: "day", key: day, body: "{\"alpha\":1}", run: try XCTUnwrap(rollup.run))
        try f.insertSummary(scope: "week", key: week, body: "{\"alpha\":1}", run: try XCTUnwrap(rollup.run))
        // An unfinished job holding a body in the range.
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [a])!
            try ExtractionJobs.queue(db, target: String(a), rev: rev, reason: "improve", settings: .init(provider: "xai", model: "grok-4.3", effort: "low"), now: 1)
        }
        _ = try f.prepare(try XCTUnwrap(try f.desired(a).first))
        let item = try XCTUnwrap(try f.items(a).first)
        try f.write { db in
            try db.execute(sql: "INSERT INTO handoff(uid,item_id,item_uid,destination,target_id,state,sent_text,created_at) VALUES('h1',?,?,'reminders','list','sent','alpha one follow-up',5)", arguments: [item.id, item.uid])
            try db.execute(sql: "INSERT INTO handoff_source(handoff_id,segment_id,start_time,end_time) VALUES(1,1,?,?)", arguments: [at(0), at(5)])
        }

        let result = try await f.forget(at(0), at(10))

        XCTAssertEqual(f.stops.count, 1)
        XCTAssertEqual(f.stops[0].segments, [1])
        XCTAssertEqual(f.stops[0].ranges, 0, "R22: playback stopped before the transaction wrote anything")
        XCTAssertEqual(result.outcome.deletedConversations, [a])
        for (table, expected) in [("transcript_chunk", 0), ("item", 0), ("item_source", 0), ("conversation", 0), ("conversation_person", 0),
                                  ("conversation_thread", 0), ("summary", 0), ("forgotten_range", 1)] {
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM \(table)"), expected, table)
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE request_body IS NOT NULL OR source_map IS NOT NULL OR response_body IS NOT NULL"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE is_self=0"), 0, "Dana was supported only by the forgotten conversation")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM thread"), 0)
        let handoff = try XCTUnwrap(try f.rows("SELECT * FROM handoff").first)
        XCTAssertEqual(handoff["uid"] as String, "h1"); XCTAssertEqual(handoff["state"] as String, "sent")
        XCTAssertEqual(handoff["sent_text"] as String, ""); XCTAssertEqual(handoff["created_at"] as Int64, 5)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM handoff_source"), 1, "the anchors stay")
        let forgetRow = try XCTUnwrap(try f.rows("SELECT * FROM owner_action WHERE kind='forget'").first)
        let payload: String = forgetRow["payload"]
        for word in ["alpha", "Dana", "Garden", "item", "Title", "Gist"] { XCTAssertFalse(payload.contains(word), word) }
        XCTAssertNil(forgetRow["item_uid"] as String?)
        XCTAssertEqual(forgetRow["replayed_at"] as Int64?, forgetRow["at"] as Int64?)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(ProcessingForget.markerName).path))
        XCTAssertTrue(result.cleanedUp)
        XCTAssertEqual(result.indexOverwrite, f.database.openReport.ftsSecureDelete)
    }

    /// Decision 3. Catches a forget row of another shape than IM-E's Delete: sorted keys
    /// `chosen_end, chosen_start, end_time, segment_uid, start_time`, the hull and the chosen
    /// bounds explicit, `item_uid` NULL, `replayed_at = at`, and no extra `forget_clock` tick.
    func testForgetRowHasIMEsShape() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha", at(0), at(10))])
        let clock: Int64 = try XCTUnwrap(f.value("SELECT value FROM forget_clock WHERE id=1"))
        try await f.forget(at(2), at(4))
        let row = try XCTUnwrap(try f.rows("SELECT * FROM owner_action WHERE kind='forget'").first)
        let payload: String = row["payload"]
        XCTAssertTrue(payload.hasPrefix("{\"ranges\":[{\"chosen_end\":"), payload)
        let range = try XCTUnwrap(try f.payloads("forget").first?["ranges"] as? [[String: Any]]).first!
        XCTAssertEqual(Set(range.keys), ["chosen_end", "chosen_start", "end_time", "segment_uid", "start_time"])
        XCTAssertEqual(range["segment_uid"] as? String, ForgetFixture.segmentUID(1))
        XCTAssertEqual((range["chosen_start"] as? NSNumber)?.int64Value, at(2))
        XCTAssertEqual((range["chosen_end"] as? NSNumber)?.int64Value, at(4))
        let hull = try XCTUnwrap(try f.rows("SELECT start_time,end_time FROM forgotten_range").first)
        XCTAssertEqual((range["start_time"] as? NSNumber)?.int64Value, hull["start_time"] as Int64)
        XCTAssertEqual((range["end_time"] as? NSNumber)?.int64Value, hull["end_time"] as Int64)
        XCTAssertEqual(try f.value("SELECT value FROM forget_clock WHERE id=1") as Int64?, clock + 2, "R107: only the range insert's two ticks")
        // IM-E's own writer, byte for byte the same keys and encoding.
        let ime = String(decoding: try JSONSerialization.data(withJSONObject: ["ranges": [["segment_uid": "u", "start_time": 1, "end_time": 2, "chosen_start": 1, "chosen_end": 2]]], options: [.sortedKeys]), as: UTF8.self)
        XCTAssertEqual(ime, "{\"ranges\":[{\"chosen_end\":2,\"chosen_start\":1,\"end_time\":2,\"segment_uid\":\"u\",\"start_time\":1}]}")
    }

    // MARK: - Earlier journal rows (R18, R25)

    /// Catches copied text surviving in the journal: after a forget, no earlier row with an
    /// overlapping source holds text, evidence or quotes, including the row of an item deleted
    /// before the forget; ids, times and source times stay; a row outside the range keeps its text.
    /// A rollback of the same transaction leaves every row intact.
    func testEarlierJournalRowsAreBlankedAndARollbackKeepsThem() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("alpha", at(0), at(10))])
        let b = try extracted(f, [("bravo", at(300), at(310))], person: "Erin", thread: "Boats")
        try f.store.confirm(uid: try XCTUnwrap(try f.items(a).first).uid)
        try f.store.confirm(uid: try XCTUnwrap(try f.items(b).first).uid)
        // A row whose item no longer exists.
        try f.journal(kind: "drop", itemUID: "gone", payload: ["uid": "gone", "text": "alpha gone", "evidence": "alpha said", "person_name": "Zed",
                                                               "sources": [["segment_uid": ForgetFixture.segmentUID(1), "start_time": at(1), "end_time": at(2), "quote": "alpha quote"]]], at: 7)
        let before = try f.rows("SELECT id,uid,kind,at,item_uid,replayed_at FROM owner_action ORDER BY id")
        let beforePayloads = try f.payloads()

        // A throwing hook rolls the whole transaction back.
        f.dependents = [{ _, _ in throw SimulatedKill() }]
        do { try await f.forget(at(0), at(10)); XCTFail("the hook throws") } catch is SimulatedKill {}
        XCTAssertEqual(try f.payloads().map { NSDictionary(dictionary: $0) }, beforePayloads.map { NSDictionary(dictionary: $0) })
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 0)

        f.dependents = []
        try await f.forget(at(0), at(10))
        let after = try f.rows("SELECT id,uid,kind,at,item_uid,replayed_at FROM owner_action WHERE kind!='forget' ORDER BY id")
        XCTAssertEqual(after, before)
        let payloads = try f.payloads().filter { $0["ranges"] == nil }
        for (index, payload) in payloads.enumerated() {
            let sources = payload["sources"] as! [[String: Any]]
            let old = beforePayloads[index]["sources"] as! [[String: Any]]
            XCTAssertEqual(sources.map { ($0["start_time"] as! NSNumber).int64Value }, old.map { ($0["start_time"] as! NSNumber).int64Value })
            XCTAssertEqual(sources.map { $0["segment_uid"] as! String }, old.map { $0["segment_uid"] as! String })
            let inRange = sources.contains { ($0["start_time"] as! NSNumber).int64Value < at(10) }
            if inRange {
                XCTAssertEqual(payload["text"] as? String, ""); XCTAssertEqual(payload["evidence"] as? String, "")
                XCTAssertTrue(sources.allSatisfy { ($0["quote"] as? String) == "" })
                XCTAssertEqual(payload["person_name"] as? String, "")
                XCTAssertEqual(payload["uid"] as? String, beforePayloads[index]["uid"] as? String, "uids stay")
            } else {
                XCTAssertEqual(payload["text"] as? String, beforePayloads[index]["text"] as? String, "a row outside the range keeps its text")
                XCTAssertEqual(payload["person_name"] as? String, "Erin")
            }
        }
        XCTAssertEqual(payloads.filter { ($0["text"] as? String) == "" }.count, 2)
    }

    /// RV3: a version saved before a Separate covered words that now live in the right card. Forgetting
    /// them clears that version by its saved span, though it is filed under the left card.
    func testForgetClearsAPreSplitVersionBySpan() throws {
        let f = try ForgetFixture()
        let left = try extracted(f, [("keep this", at(0), at(5))])
        let right = try extracted(f, [("forget this", at(1000), at(1010))])
        XCTAssertNotEqual(left, right)
        try f.write { db in
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body,span_start,span_end) VALUES(?,1,'Regroup','{}',?,?)",
                           arguments: [left, at(0), at(1010)])
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body,span_start,span_end) VALUES(?,2,'Edit','{}',?,?)",
                           arguments: [left, at(0), at(5)])
        }
        _ = try f.commit(at(1000), at(1010))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [left]), 1, "only the version that covered the forgotten words goes")
    }

    /// RV3: restoring a pre-split version onto the left card carries its coverage; forgetting the
    /// right card's words then clears that restored recap too and queues a fresh one.
    func testForgetClearsARestoredRecapThatCoveredTheWords() throws {
        let f = try ForgetFixture()
        let left = try extracted(f, [("keep this", at(0), at(5))])
        let right = try extracted(f, [("forget this", at(1000), at(1010))])
        XCTAssertNotEqual(left, right)
        var version: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body,span_start,span_end) VALUES(?,1,'Regroup','{\"title\":\"Both\"}',?,?)",
                           arguments: [left, at(0), at(1010)])
            version = db.lastInsertedRowID
        }
        try RecapVersionStore(database: f.database).restore(version, conversationID: left)
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(left)))
        _ = try f.commit(at(1000), at(1010))
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(left)), "the restored recap quoted the forgotten words")
        XCTAssertEqual(try f.desired(left).count, 1, "the left card gets a fresh recap")
    }

    // MARK: - R30 and step 3.3

    /// Catches a partly covered conversation keeping its old revision or ending with two live
    /// generations (or none): in the forget transaction its `transcript_rev` is higher and exactly
    /// one desired unfinished generation exists; that job runs and rebuilds the summary. P2's
    /// in-transaction drain queued it, with P2's reason (decision 4).
    func testPartlyCoveredConversationAdvancesAndIsExtractedAgain() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("keep this", at(0), at(5)), ("forget this", at(5), at(10))])
        try f.write { try RecapVersionStore.saveCurrent($0, conversationID: a, source: "Edit", now: 1) }
        let rev = try f.transcriptRev(a)
        let outcome = try f.commit(at(5), at(10))
        XCTAssertEqual(outcome.partlyCovered, [a])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [a]), 0, "RV1: a kept version quotes the forgotten words")
        XCTAssertGreaterThan(try f.transcriptRev(a), rev)
        let live = try f.desired(a)
        XCTAssertEqual(Set(live.map(\.generation)).count, 1)
        XCTAssertEqual(live.first?.inputRev, try f.transcriptRev(a))
        XCTAssertEqual(live.first?.reason, "late_audio", "decision 4: P2's reason for what the drain queues")
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(a)))
        let request = try f.extractCapturing(a, extraction(title: "Rebuilt", items: []))
        XCTAssertFalse(request.contains("forget this")); XCTAssertTrue(request.contains("keep this"))
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(a))?.body.contains("Rebuilt"), true)
    }

    /// Step 3.2. Catches a partial Forget deleting the owner's own person links (PPL4, a pet added from Pet
    /// Suggestions): the next run rebuilds only the model's links, so the owner's would be gone for good.
    func testPartlyCoveredConversationKeepsThePeopleTheOwnerAdded() throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("keep this", at(0), at(5)), ("forget this", at(5), at(10))])
        let run: Int64 = try XCTUnwrap(f.value("SELECT run_id FROM conversation WHERE id=?", [a]))
        var pet: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(name) VALUES('Biscuit')"); pet = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id,owner_added) VALUES(?,?,?,1)", arguments: [a, pet, run])
        }
        let outcome = try f.commit(at(5), at(10))
        XCTAssertEqual(outcome.partlyCovered, [a])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=1", [a, pet]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE id=?", [pet]), 1, "its link keeps it through step 4's sweep")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_person WHERE conversation_id=? AND owner_added=0", [a]), 0,
                       "the run's own links still go; the next run rebuilds them")
    }

    /// Step 3.3. Catches a partly covered closed conversation left with no job when the range
    /// removed no chunk of its own (it falls in a pause between two lines): it still ends with
    /// one desired job at its current revision.
    func testPartlyCoveredConversationWithNoChunkRemovedStillGetsAJob() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("early", at(0), at(2)), ("late", at(8), at(10))])
        XCTAssertEqual(try f.jobs(a).filter { $0.state == "done" }.count, 1)
        let outcome = try f.forgetter().commit(ranges: [ForgetRange(segmentID: 1, start: at(4), end: at(6))])
        XCTAssertEqual(outcome.partlyCovered, [a])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 2, "no chunk was in the range")
        let live = try f.desired(a)
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live.first?.inputRev, try f.transcriptRev(a))
    }

    // MARK: - Decision 7 (wholly covered)

    /// Catches a wholly covered conversation retired into its neighbour by the drain (it must be
    /// deleted before the drain runs), and a conversation inside the hulls with a surviving chunk
    /// of another segment being deleted (it is partly covered: no throw, no foreign-key error).
    func testWhollyCoveredIsDeletedAndASurvivingChunkKeepsTheRow() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("alpha", at(0), at(10))])
        let b = try extracted(f, [("bravo", at(200), at(210))], person: "Erin", thread: "Boats")
        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.deletedConversations, [a])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state='merged'"), 0, "not retired into B")
        XCTAssertEqual(try f.conversationID(at: at(200)), b)
        // DEL2: A was B's PREVIOUS, but B's recap quotes none of A, so B keeps its recap and items.
        XCTAssertEqual(outcome.redone, [])
        XCTAssertEqual(outcome.keptRecaps, [b])
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(b)))
        XCTAssertEqual(try f.items(b).count, 1)

        let g = try ForgetFixture()
        try g.chunk("second segment", at(3), at(4), segment: 2)
        let c = try extracted(g, [("first segment", at(0), at(10))])
        let engine = g.forgetter()
        let result = try engine.commit(ranges: [ForgetRange(segmentID: 1, start: at(0), end: at(10))])
        XCTAssertEqual(result.deletedConversations, [])
        XCTAssertEqual(result.partlyCovered, [c])
        XCTAssertEqual(try g.count("SELECT COUNT(*) FROM conversation WHERE state!='merged'"), 1)
        XCTAssertEqual(try g.count("SELECT COUNT(*) FROM transcript_chunk"), 1)
    }

    /// Decision 7's guard. Catches a wholly covered row deleted while it still holds an item (the
    /// foreign key would fail later, or the item would be orphaned): the transaction throws and
    /// rolls back.
    func testWhollyCoveredRowStillHoldingAnItemThrowsAndRollsBack() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha", at(0), at(10))])
        let run = try f.insertRun(target: String(a)).run!
        _ = try itemRow(f, uid: "no-source", conversation: a, run: run)
        do { try f.commit(at(0), at(10)); XCTFail("throws") } catch ForgetError.conversationHoldsItems(let id) { XCTAssertEqual(id, a) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 0)
    }

    // MARK: - R59 (merged history)

    /// Catches a foreign-key error from a deleted conversation that absorbed a `merged` row: a
    /// bridging chunk merges C into A; forgetting the bridge splits them again with C's chunks in
    /// a row; forgetting A then deletes the historical row first.
    func testForgottenConversationThatAbsorbedAMergedRowIsDeleted() async throws {
        let f = try ForgetFixture()
        try f.chunk("a", at(0), at(10)); try f.chunk("c", at(200), at(210))
        try f.builder.drain()
        let a = try f.conversationID(at: at(0)), c = try f.conversationID(at: at(200))
        XCTAssertNotEqual(a, c)
        try f.chunk("b", at(100), at(110))
        try f.builder.drain()
        XCTAssertEqual(try f.rows("SELECT state,merged_into FROM conversation WHERE id=?", [c]).first?["merged_into"] as Int64?, a)

        try await f.forget(at(100), at(110))
        let rows = try f.rows("SELECT id,start_time FROM conversation WHERE state!='merged' ORDER BY start_time")
        XCTAssertEqual(rows.count, 2, "removing the bridge splits them again")
        XCTAssertEqual(rows[0]["id"] as Int64, a)
        let piece: Int64 = rows[1]["id"]
        XCTAssertEqual(rows[1]["start_time"] as Int64, at(200), "a row holds C's chunks")
        let history = try f.rows("SELECT id FROM conversation WHERE merged_into=?", [a]).map { $0["id"] as Int64 }
        XCTAssertFalse(history.isEmpty, "the absorbed row is still history of A")

        let result = try await f.forget(at(0), at(10))
        XCTAssertEqual(result.outcome.deletedConversations, history + [a], "history first, then the row")
        XCTAssertEqual(try f.rows("SELECT id FROM conversation").map { $0["id"] as Int64 }, [piece])
    }

    /// R59, a chain of two historical rows (inserted directly): X merged into Y, Y into A. Catches
    /// a delete that is not deepest first.
    func testChainOfTwoHistoricalRowsIsDeletedDeepestFirst() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha", at(0), at(10))])
        var y: Int64 = 0, x: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,merged_into) VALUES(?,?,?,'merged',?)", arguments: [at(1), at(2), self.day, a])
            y = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,merged_into) VALUES(?,?,?,'merged',?)", arguments: [at(3), at(4), self.day, y])
            x = db.lastInsertedRowID
        }
        let run = try f.insertRun(target: String(y)).run!
        try f.insertSummary(scope: "conversation", key: String(y), body: "{}", run: run)
        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.deletedConversations, [x, y, a])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary"), 0)
    }

    // MARK: - R50 (recomputation)

    /// Catches a forget that leaves a 120 s gap without splitting, and an order dependence:
    /// forgetting then delivering the rest gives the same chunk sets as delivering all and then
    /// forgetting.
    func testForgetLeavingAGapSplitsAndOrderDoesNotMatter() async throws {
        func chunkSets(_ f: ForgetFixture) throws -> [[String]] {
            try f.rows("SELECT start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time").map { row in
                try f.rows("SELECT text FROM transcript_chunk WHERE CAST(round(start_time*1000) AS INTEGER) BETWEEN ? AND ? ORDER BY start_time",
                           [row["start_time"] as Int64, row["end_time"] as Int64]).map { $0["text"] as String }
            }
        }
        let first = try ForgetFixture()
        try first.conversation([("a", at(0), at(10)), ("b", at(100), at(110)), ("c", at(200), at(210))])
        XCTAssertEqual(try chunkSets(first), [["a", "b", "c"]])
        try await first.forget(at(100), at(110))
        XCTAssertEqual(try chunkSets(first), [["a"], ["c"]])

        let second = try ForgetFixture()
        try second.conversation([("b", at(100), at(110))])
        try await second.forget(at(100), at(110))
        try second.chunk("a", at(0), at(10)); try second.chunk("c", at(200), at(210))
        try second.builder.drain()
        XCTAssertEqual(try chunkSets(second), try chunkSets(first))
    }

    // MARK: - Step 4 and decision 8

    /// Catches a foreign-key error or a wrong support rule: a surviving held repeat (`dup_of`) that
    /// points at the deleted person has its pointer cleared, and a dropped item outside the range
    /// that points at a person keeps that person.
    func testHeldRepeatLosesItsPointerAndADroppedItemKeepsItsPerson() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("alpha", at(0), at(10))], person: "Dana", thread: "Garden")
        let b = try f.conversation([("bravo", at(600), at(610))])
        let run = try f.insertRun(target: String(b)).run!
        let dana: Int64 = try XCTUnwrap(f.value("SELECT id FROM person WHERE name='Dana'"))
        var erin: Int64 = 0
        try f.write { db in try db.execute(sql: "INSERT INTO person(name) VALUES('Erin')"); erin = db.lastInsertedRowID }
        let frozen = try itemRow(f, uid: "frozen", conversation: b, run: run, owner: "confirmed", source: (at(600), at(605)))
        let repeatID = try itemRow(f, uid: "repeat", conversation: b, run: run, person: dana, dupOf: frozen, source: (at(601), at(606)))
        _ = try itemRow(f, uid: "dropped", conversation: b, run: run, owner: "dropped", person: erin, source: (at(602), at(607)))
        // Erin is also mentioned in A (a link), so Erin is a candidate of this forget.
        try f.write { try $0.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [a, erin, run]) }

        let result = try await f.forget(at(0), at(10))
        XCTAssertEqual(result.outcome.deletedPeople, [dana])
        XCTAssertEqual(try f.value("SELECT person_id FROM item WHERE id=?", [repeatID]) as Int64?, nil, "decision 8")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE id=?", [repeatID]), 1, "the repeat is not dependent and stays")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE id=?", [erin]), 1, "a dropped item is support (flow 12 step 4)")
    }

    // MARK: - R51 d and R56 d

    /// Catches a person or topic named only in the forgotten conversation surviving (or its name in
    /// the journal): both are deleted although one of A's items was confirmed; every journal row's
    /// matching name is blank, ignoring case; an owner-named person in A stays; aliases stay '[]'.
    func testPeopleAndTopicsNamedOnlyInTheForgottenConversationAreDeleted() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("alpha", at(0), at(10))], person: "Dana", thread: "Garden")
        let b = try extracted(f, [("bravo", at(600), at(610))], person: "Erin", thread: "Boats")
        try f.store.confirm(uid: try XCTUnwrap(try f.items(a).first).uid)
        try f.store.confirm(uid: try XCTUnwrap(try f.items(b).first).uid)  // B quotes none of A, so it keeps its recap (DEL2)
        var owner: Int64 = 0
        let run: Int64 = try XCTUnwrap(f.value("SELECT run_id FROM conversation WHERE id=?", [a]))
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Pat',1)"); owner = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [a, owner, run])
        }
        // A row anchored in B that names Dana and the topic in other case.
        try f.journal(kind: "edit", itemUID: "other", payload: ["uid": "other", "text": "bravo", "person_name": "DANA", "thread_title": "garden",
                                                                "sources": [["segment_uid": ForgetFixture.segmentUID(1), "start_time": at(600), "end_time": at(605), "quote": "bravo"]]])
        try await f.forget(at(0), at(10))
        XCTAssertEqual(try f.rows("SELECT name FROM person WHERE is_self=0 ORDER BY name").map { $0["name"] as String }, ["Erin", "Pat"])
        XCTAssertEqual(try f.rows("SELECT title FROM thread").map { $0["title"] as String }, ["Boats"])
        for payload in try f.payloads() where payload["ranges"] == nil {
            XCTAssertNotEqual((payload["person_name"] as? String)?.lowercased(), "dana")
            XCTAssertNotEqual((payload["thread_title"] as? String)?.lowercased(), "garden")
        }
        XCTAssertEqual(try f.payloads().last { $0["uid"] as? String == "other" }?["text"] as? String, "bravo", "only the names are blanked by name")
        XCTAssertEqual(try f.items(b).count, 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE aliases!='[]'"), 0, "R56 d")
    }

    func testForgetClearsTheStoredSummaryOfASurvivingTopic() async throws {
        let f = try ForgetFixture()
        let gone = try extracted(f, [("Dana planted a maple", at(0), at(10))], thread: "Gardening")
        let kept = try extracted(f, [("Erin joined a rowing club", at(600), at(610))], person: "Erin", thread: "Rowing")
        let run: Int64 = try XCTUnwrap(f.value("SELECT run_id FROM conversation WHERE id=?", [kept]))
        let topic: Int64 = try XCTUnwrap(f.value("SELECT id FROM thread WHERE title='Gardening'"))
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)",
                           arguments: [kept, topic, run])
            try db.execute(sql: "UPDATE thread SET topic_summary='Dana planted a maple',summary_fingerprint='old',summary_claim='in-flight' WHERE id=?",
                           arguments: [topic])
            try db.execute(sql: "UPDATE thread SET topic_summary='The club practices Saturday',summary_fingerprint='keep' WHERE title='Rowing'")
        }

        let result = try await f.forget(at(0), at(10))

        XCTAssertTrue(result.outcome.deletedConversations.contains(gone))
        let shared = try XCTUnwrap(f.rows("SELECT * FROM thread WHERE id=?", [topic]).first)
        XCTAssertEqual(shared["topic_summary"] as String, "")
        XCTAssertNil(shared["summary_fingerprint"] as String?)
        XCTAssertNil(shared["summary_claim"] as String?, "a reply to an old request cannot put forgotten words back")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_thread WHERE conversation_id=? AND thread_id=?", [kept, topic]), 1)
        XCTAssertEqual(try f.value("SELECT topic_summary FROM thread WHERE title='Rowing' AND summary_fingerprint='keep'") as String?, "The club practices Saturday")
    }

    func testForgettingAWholeConversationClearsThePersonsStoredAboutText() async throws {
        let f = try ForgetFixture()
        let gone = try f.conversation([("I work night shifts.", at(0), at(10))])
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Nora")
        let other = try PeopleTopicsStore(database: f.database).addPerson(name: "Kai")
        let profiles = ProfileStore(database: f.database)
        let revision: Int64 = try XCTUnwrap(f.value("SELECT transcript_rev FROM conversation WHERE id=?", [gone]))
        let source = ProfileStore.Source(conversationID: gone, transcriptRev: revision, segmentID: nil, start: nil, end: nil,
                                         lineKey: "a", sentence: "I work night shifts.", speakerLabel: nil)
        try profiles.applyLearned(conversationID: gone, transcriptRev: revision, candidates: [
            ProfileStore.Candidate(personID: person, field: "work", displayValue: "Works nights", normalizedValue: nil,
                                   unit: nil, observedOn: nil, observedPrecision: nil, source: source)
        ])
        let unrelated = ProfileSummary(hash: "keep", sections: ["about": "Kai likes to garden."], placements: [:])
        try f.write { db in
            try ProfileSummaries.save(db, person: person, ProfileSummary(hash: "gone", sections: ["about": "Nora works nights."], placements: [:]))
            try ProfileSummaries.save(db, person: other, unrelated)
        }
        XCTAssertEqual(try profiles.facts(person: person).map(\.displayValue), ["Works nights"])

        let result = try await f.forget(at(0), at(10))

        XCTAssertTrue(result.outcome.deletedConversations.contains(gone))
        XCTAssertTrue(try profiles.facts(person: person).isEmpty)
        func stored(_ id: Int64) throws -> ProfileSummary? {
            try f.database.queue.read { try ProfileSummaries.stored($0, person: id) }
        }
        XCTAssertNil(try stored(person))
        XCTAssertEqual(try stored(other), unrelated)
    }

    // MARK: - Fix 1: the whole-database step 4

    /// Fix round 1, finding 1. Catches step 4 scoped to entities this forget touched: Patel was
    /// heard only in C1; C1's re-extraction dropped its link and item pointer, and only B's
    /// request (every known person goes in the PEOPLE header) still names him in `job_input`,
    /// which keeps him through apply's sweep. A forget of C1's span must still delete him (C1's run made
    /// him), blank his name in the journal, and keep his name out of B's next request. DEL2: B's recap
    /// never wrote his name (he was only on its PEOPLE list), so B keeps it.
    func testEntityKeptOnlyByAJobInputRowIsDeletedByTheForget() async throws {
        let f = try ForgetFixture()
        let c1 = try f.conversation([("talked to the designer", at(0), at(10))])
        try f.extract(c1, extraction(people: [("np1", "Patel")], items: [XItem(text: "meet the designer", person: "np1")]))
        let patel: Int64 = try XCTUnwrap(f.value("SELECT id FROM person WHERE name='Patel'"))
        let b = try f.conversation([("bravo words", at(-1200), at(-1190))])
        XCTAssertTrue(try f.extractCapturing(b, extraction(title: "Bravo", items: [XItem(text: "bravo item")])).contains("Patel"))
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM job_input WHERE person_id=?", [patel]), 0, "B's request named Patel")
        // C1's later extraction no longer names Patel: link and pointer gone, only job_input left.
        try f.write { db in
            try db.execute(sql: "DELETE FROM conversation_person WHERE person_id=?", arguments: [patel])
            try db.execute(sql: "UPDATE item SET person_id=NULL WHERE person_id=?", arguments: [patel])
        }
        try f.journal(kind: "edit", itemUID: "elsewhere", payload: ["uid": "elsewhere", "text": "bravo", "person_name": "Patel",
                                                                    "sources": [["segment_uid": ForgetFixture.segmentUID(1), "start_time": at(-1200), "end_time": at(-1195), "quote": "bravo"]]])

        let result = try await f.forget(at(0), at(10))

        XCTAssertTrue(result.outcome.deletedPeople.contains(patel))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE name='Patel'"), 0)
        XCTAssertFalse(result.outcome.redone.contains(b), "B's recap never wrote Patel's name")
        XCTAssertEqual(result.outcome.keptRecaps, [b])
        XCTAssertEqual(try f.payloads().first { $0["uid"] as? String == "elsewhere" }?["person_name"] as? String, "")
        XCTAssertEqual(try f.desired(b).count, 0, "nothing is queued for B")
        XCTAssertFalse(try XCTUnwrap(try f.store.summary(scope: "conversation", key: String(b))).body.contains("Patel"))
    }

    // MARK: - Fix 2: marker ownership

    /// Fix round 1, finding 2. Catches a failed forget deleting the marker an earlier forget left
    /// (its cleanup did not fully succeed): the marker stays, so launch still repeats that cleanup.
    func testAFailedForgetKeepsAnEarlierForgetsMarker() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha", at(0), at(10))])
        let marker = f.root.appendingPathComponent(ProcessingForget.markerName)
        try Data().write(to: marker)
        let pending = f.root.appendingPathComponent("archive/restore/previous/recap.sqlite")
        try FileManager.default.createDirectory(at: pending.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("earlier".utf8).write(to: pending)
        f.dependents = [{ _, _ in throw SimulatedKill() }]
        do { try await f.forget(at(0), at(10)); XCTFail("throws") } catch is SimulatedKill {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the earlier forget's pending cleanup is kept")
        try f.relaunch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path), "launch repeated the earlier cleanup")
    }

    // MARK: - R100

    /// Catches a held repeat in a dependent conversation surviving (released when its target in A
    /// is deleted): it is deleted in step 5 with the other untouched items. DEL2: a repeat of a
    /// deleted item restates it, so B counts as quoting the delete although its recap does not.
    func testHeldRepeatInADependentConversationIsDeleted() async throws {
        let f = try ForgetFixture()
        let a = try extracted(f, [("alpha", at(0), at(10))], title: "ALPHAMARK")
        let aItem = try XCTUnwrap(try f.items(a).first)
        try f.store.confirm(uid: aItem.uid)
        let b = try f.conversation([("bravo", at(300), at(310))])
        let request = try f.extractCapturing(b, extraction(items: [XItem(text: "bravo item"), XItem(text: "bravo repeat")]))
        XCTAssertTrue(request.contains("ALPHAMARK"), "B's request carries A on PREVIOUS")
        let repeatItem = try XCTUnwrap(try f.items(b).last)
        try f.write { try $0.execute(sql: "UPDATE item SET dup_of=? WHERE id=?", arguments: [aItem.id, repeatItem.id]) }
        try await f.forget(at(0), at(10))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE id=?", [repeatItem.id]), 0)
        XCTAssertEqual(try f.items(b).count, 0)
    }

    // MARK: - Decisions 9, 18, 20

    /// Decision 9. Catches a marker left by a forget that threw inside the transaction (or a
    /// partial write): the marker goes and nothing changed.
    func testAThrowingForgetRemovesTheMarkerAndChangesNothing() async throws {
        let f = try ForgetFixture()
        try extracted(f, [("alpha", at(0), at(10))])
        func dump() throws -> [String] {
            try ["transcript_chunk", "item", "conversation", "summary", "job", "owner_action", "forgotten_range", "person", "rollup_input"].map { table in
                try f.rows("SELECT * FROM \(table) ORDER BY rowid").map { $0.description }.joined(separator: "|")
            }
        }
        let before = try dump()
        f.dependents = [{ _, _ in throw SimulatedKill() }]
        do { try await f.forget(at(0), at(10)); XCTFail("throws") } catch is SimulatedKill {}
        XCTAssertEqual(try dump(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(ProcessingForget.markerName).path))
    }

    /// Decision 18. Catches a hook called after the entities are gone, or its made uids ignored:
    /// the hook sees the step-4 ids while they still exist, and the uid it returns blanks that
    /// `made-rename` row's title (and no other row's).
    func testDependentHookSeesEntitiesAndItsUidsBlankMadeRenameTitles() async throws {
        let f = try ForgetFixture()
        try extracted(f, [("alpha", at(0), at(10))], person: "Dana", thread: "Garden")
        try f.journal(kind: "made-rename", itemUID: nil, payload: ["uid": "made-1", "title": "secret title"])
        try f.journal(kind: "made-rename", itemUID: nil, payload: ["uid": "made-2", "title": "kept title"])
        var seen: [Int] = []
        var scopes: [ForgetScope] = []
        f.dependents = [{ db, scope in
            scopes.append(scope)
            seen.append(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM person WHERE id IN (\(scope.people.map(String.init).joined(separator: ",")))")!)
            return ["made-1"]
        }]
        let result = try await f.forget(at(0), at(10))
        XCTAssertEqual(scopes.count, 1)
        XCTAssertEqual(scopes[0].people.count, 1); XCTAssertEqual(scopes[0].threads.count, 1)
        XCTAssertEqual(scopes[0].ranges, result.ranges)
        XCTAssertEqual(seen, [1], "the person still exists when the hook runs")
        XCTAssertEqual(result.outcome.deletedPeople, scopes[0].people)
        let titles = try f.payloads("made-rename").map { $0["title"] as? String }
        XCTAssertEqual(titles, ["", "kept title"])
    }

    /// Decision 20. Catches two forgets interleaving (the first one's cleanup removing the second
    /// one's marker): started together they run one after the other; a kill between the second's
    /// commit and cleanup leaves its marker, and launch finishes it.
    func testTwoForgetsRunOneAfterTheOtherAndLaunchFinishesTheSecond() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha", at(0), at(10))])
        try f.conversation([("bravo", at(300), at(310))])
        var events: [String] = []
        var stopCount = 0
        f.onStop = {
            stopCount += 1
            events.append("stop\(stopCount)")
            if stopCount == 1 { try? await Task.sleep(nanoseconds: 200_000_000) }  // the second would overtake here
        }
        var commits = 0
        f.afterCommit = { cleanup in
            if cleanup { commits += 1; events.append("commit\(commits)") } else { events.append("cleaned\(commits)") }
            if cleanup && commits == 2 { throw SimulatedKill() }
        }
        let first = f.forgetter(), second = f.forgetter()
        let one = Task { try await first.forget(ranges: [ForgetRange(segmentID: 1, start: at(0), end: at(10))]) }
        try await Task.sleep(nanoseconds: 20_000_000)
        let two = Task { try await second.forget(ranges: [ForgetRange(segmentID: 1, start: at(300), end: at(310))]) }
        _ = try await one.value
        do { _ = try await two.value; XCTFail("killed") } catch is SimulatedKill {}
        XCTAssertEqual(events, ["stop1", "commit1", "cleaned1", "stop2", "commit2"])
        let marker = f.root.appendingPathComponent(ProcessingForget.markerName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the second forget's marker is still there")
        try f.relaunch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "launch finished the cleanup")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 2)
    }

    // MARK: - Rollups (decisions 6 and 19)

    /// Catches a forget that inserts a rollup job (P8's scheduler owns that) or leaves the scope
    /// unchanged: a dependent `day` job is cancelled and its scope's rev advanced, with no new
    /// rollup job; `rollupScopeKeys` returns the keys `bumpScopes` writes.
    func testDependentDayJobIsCancelledAndItsScopeAdvancedWithNoRollupJob() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha", at(0), at(10))])
        let other = "2026-11-12"
        let job = try f.insertRun(kind: "day", target: other, jobState: "queued", spans: [(at(0), at(10))]).job
        try await f.forget(at(0), at(10))
        let row = try XCTUnwrap(try f.rows("SELECT * FROM job WHERE id=?", [job]).first)
        XCTAssertEqual(row["state"] as String, "superseded"); XCTAssertEqual(row["desired"] as Bool, false)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind IN ('day','week')"), 1, "no rollup job inserted")
        XCTAssertGreaterThan(try f.value("SELECT rev FROM rollup_input WHERE scope_key=?", [other]) ?? 0 as Int64, 0)

        let keys = try f.store.rollupScopeKeys(forDay: other)
        try f.write { try $0.execute(sql: "DELETE FROM rollup_input") }
        try f.write { try f.store.bumpScopes($0, day: other) }
        XCTAssertEqual(Set(try f.rows("SELECT scope_key FROM rollup_input").map { $0["scope_key"] as String }), [keys.day, keys.week])
        XCTAssertEqual(keys.week, "2026-W46")
    }

    // MARK: - Ranges and lanes

    /// Catches a time-span forget reaching the import lane (IM6's): the helper skips segments with
    /// `import_id`, and an explicit import range is refused.
    func testRangesSkipImportSegmentsAndAnImportRangeIsRefused() async throws {
        let f = try ForgetFixture()
        try f.chunk("pendant", at(0), at(10))
        try f.write { db in
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,state,created_at) VALUES('imp','text','paste',0,'now','ready',0)")
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,kind,import_id) VALUES(9,?,?,'import-seg','text',?)", arguments: [Double(at(0)) / 1000, Double(at(20)) / 1000, db.lastInsertedRowID])
        }
        XCTAssertEqual(try f.forgetter().ranges(start: at(0), end: at(10)).map(\.segmentID), [1])
        do { try f.forgetter().commit(ranges: [ForgetRange(segmentID: 9, start: at(0), end: at(10))]); XCTFail() } catch ForgetError.importLane(9) {}
    }
}

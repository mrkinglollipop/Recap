import XCTest
import GRDB
@testable import Recap

final class ProcessingStoreTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    private func fixture(day: String = "2026-11-11") throws -> (RecapDatabase, ProcessingStore) {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,uid) VALUES(70,100.0006,'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'),(80,101,'ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee');
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(70,100.0006,100.0214,'first quote','fixture'),(80,101,102,'second quote','fixture');
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,100001,102000,?,'closed');
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'xai','fixture',1,1,'cloud',42);
                INSERT INTO person(id,name) VALUES(2,'Dan');
                INSERT INTO thread(id,title) VALUES(1,'Deck');
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence) VALUES(1,'item-uid',1,1,'promise','Do it by Friday','said it','i_owe',2,1,'2030-01-01','low');
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(1,80,101000,102000,'second quote'),(1,70,100001,100021,'first quote');
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{"title":"Deck","gist":"Plan"}',0,1);
                -- AIQ1 migrates existing recap summaries into rollup_input. These store tests
                -- arrange their scope rows explicitly, so start that part of the fixture empty.
                DELETE FROM rollup_input;
                """, arguments: [day])
        }
        return (database, ProcessingStore(database: database, calendar: self.utc, now: { 1_234_567 }, makeUID: { "action-uid" }))
    }
    func testReadsConversationsItemsSourcesEntitiesAndSummaries() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(2,1,2,'2026-11-11','merged',1)")
        }
        let conversations = try store.conversations(day: "2026-11-11")
        XCTAssertEqual(conversations.map(\.id), [1])
        XCTAssertTrue(try store.conversations(day: "2026-11-12").isEmpty)
        let item = try XCTUnwrap(store.item(uid: "item-uid"))
        XCTAssertEqual(item.runID, 1)
        XCTAssertEqual(item.personName, "Dan")
        XCTAssertEqual(item.threadTitle, "Deck")
        XCTAssertEqual(item.sources.map(\.segmentUID), ["aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", "ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee"])
        XCTAssertEqual(item.sources.map(\.startTime), [100001, 101000])
        XCTAssertEqual(try store.items(conversationID: 1).map(\.uid), ["item-uid"])
        XCTAssertEqual(try store.people().map(\.name), ["Dan", "Me"])
        XCTAssertEqual(try store.threads().map(\.title), ["Deck"])
        XCTAssertEqual(try store.summary(scope: "conversation", key: "1")?.runID, 1)
        XCTAssertNil(try store.summary(scope: "day", key: "2026-11-11"))
    }
    func testTranscriptReadsRoundRealSecondsOnceAndUseStableAnchors() throws {
        let (_, store) = try fixture()
        let lines = try store.transcriptLines(startTime: 100001, endTime: 102000)
        XCTAssertEqual(lines.map(\.startTime), [100001, 101000])
        XCTAssertEqual(lines.map(\.endTime), [100021, 102000])
        XCTAssertEqual(lines.map(\.text), ["first quote", "second quote"])
        XCTAssertEqual(lines[0].segmentUID, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        XCTAssertEqual(try store.transcriptLines(startTime: 101000, endTime: 102000).count, 1)
    }
    func testTranscriptOrderingUsesRoundedMillisecondsThenSegmentUID() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            // Both starts and ends round to the same ms; raw REAL ordering differs.
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(80,100.00051,100.0214,'tied quote','fixture')")
        }
        let lines = try store.transcriptLines(startTime: 100001, endTime: 100022)
        XCTAssertEqual(lines.map(\.text), ["first quote", "tied quote"])
        XCTAssertEqual(lines.map(\.startTime), [100001, 100001])
        XCTAssertEqual(lines.map(\.endTime), [100021, 100021])
    }
    func testEditConfirmAndDropJournalFullPostActionPayloadAndOnlyOwnScopes() throws {
        for action in ["edit", "confirm", "drop"] {
            let (database, store) = try fixture()
            try database.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO rollup_input(scope_key,rev,due_at,notified_at)
                    VALUES('2026-11-11',4,88,99),('2026-W46',8,77,NULL),('2030-01-01',9,66,NULL),('2030-W01',3,55,NULL)
                    ON CONFLICT(scope_key) DO UPDATE SET rev=excluded.rev,due_at=excluded.due_at,notified_at=excluded.notified_at
                    """)
                try db.execute(sql: "UPDATE item SET dup_of=id")
            }
            if action == "edit" {
                try store.edit(uid: "item-uid", changes: ProcessingStore.ItemEdit(kind: "decision", text: "Owner wording", evidence: "owner evidence", direction: "owed_to_me", personID: nil, threadID: nil, dueDate: "2040-12-31"))
            } else if action == "confirm" { try store.confirm(uid: "item-uid") }
            else { try store.drop(uid: "item-uid") }
            let item = try XCTUnwrap(store.item(uid: "item-uid"))
            let expectedState = action == "edit" ? "edited" : action == "confirm" ? "confirmed" : "dropped"
            XCTAssertEqual(item.ownerState, expectedState)
            XCTAssertEqual(item.ownerAt, 1_234_567)
            XCTAssertEqual(item.sources.count, 2)
            XCTAssertEqual(item.runID, 1)
            if action != "drop" { XCTAssertNil(item.dupOf) }
            XCTAssertEqual(try store.items(conversationID: 1).count, action == "drop" ? 0 : 1)
            XCTAssertEqual(try store.items(conversationID: 1, includeDropped: true).count, 1)
            try database.queue.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT * FROM owner_action")
                XCTAssertEqual(rows.count, 1)
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row["uid"] as String, "action-uid")
                XCTAssertEqual(row["kind"] as String, action)
                XCTAssertEqual(row["item_uid"] as String, "item-uid")
                XCTAssertEqual(row["at"] as Int64, 1_234_567)
                XCTAssertEqual(row["replayed_at"] as Int64?, 1_234_567)
                let data = try XCTUnwrap((row["payload"] as String).data(using: .utf8))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                for key in ["uid", "kind", "text", "evidence", "direction", "person_name", "thread_title", "due_date", "confidence", "owner_state", "owner_at", "sources"] { XCTAssertNotNil(payload[key], key) }
                XCTAssertEqual(payload["uid"] as? String, item.uid)
                XCTAssertEqual(payload["kind"] as? String, item.kind)
                XCTAssertEqual(payload["text"] as? String, item.text)
                XCTAssertEqual(payload["evidence"] as? String, item.evidence)
                XCTAssertEqual(payload["direction"] as? String, item.direction)
                XCTAssertEqual(payload["due_date"] as? String, item.dueDate)
                XCTAssertEqual(payload["owner_state"] as? String, expectedState)
                XCTAssertEqual(payload["person_name"] as? String, action == "edit" ? "" : "Dan")
                XCTAssertEqual(payload["thread_title"] as? String, action == "edit" ? "" : "Deck")
                XCTAssertNil(payload["status"])
                XCTAssertNil(payload["person_id"])
                XCTAssertNil(payload["conversation_id"])
                let sources = try XCTUnwrap(payload["sources"] as? [[String: Any]])
                XCTAssertEqual(sources.count, 2)
                XCTAssertEqual(sources[0]["segment_uid"] as? String, item.sources[0].segmentUID)
                XCTAssertEqual(sources[0]["start_time"] as? Int64, 100001)
                XCTAssertEqual(sources[0]["end_time"] as? Int64, 100021)
                XCTAssertEqual(sources[0]["quote"] as? String, "first quote")
                XCTAssertNil(sources[0]["segment_id"])
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input ORDER BY scope_key"), ["2026-11-11", "2026-W46", "2030-01-01", "2030-W01"])
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key='2026-11-11'"), 5)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key='2026-W46'"), 9)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key='2030-01-01'"), 9)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key='2030-W01'"), 3)
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT due_at FROM rollup_input WHERE scope_key='2026-11-11'"), 88)
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT notified_at FROM rollup_input WHERE scope_key='2026-11-11'"), 99)
            }
        }
    }
    func testYearBoundaryUsesISOWeekAndCreatesDueTimes() throws {
        let (database, store) = try fixture(day: "2021-01-01")
        try store.confirm(uid: "item-uid")
        try database.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input ORDER BY scope_key"), ["2020-W53", "2021-01-01"])
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT due_at FROM rollup_input WHERE scope_key='2021-01-01'"), 1_609_534_800_000)
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT due_at FROM rollup_input WHERE scope_key='2020-W53'"), 1_609_718_400_000, "#363: the week is due when it is over, 00:00 on the Monday after")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM rollup_input WHERE rev=1 AND notified_at IS NULL"), 2)
        }
    }
    func testJournalAndScopeFailuresRollbackTheWholeOwnerAction() throws {
        for failure in ["journal", "scope-insert", "scope-update"] {
            let (database, store) = try fixture()
            try database.queue.write { db in
                if failure == "journal" { try db.execute(sql: "CREATE TRIGGER fail_journal BEFORE INSERT ON owner_action BEGIN SELECT RAISE(ABORT,'journal fixture'); END") }
                else if failure == "scope-insert" { try db.execute(sql: "CREATE TRIGGER fail_scope BEFORE INSERT ON rollup_input WHEN new.scope_key='2026-W46' BEGIN SELECT RAISE(ABORT,'scope fixture'); END") }
                else {
                    try db.execute(sql: """
                        INSERT INTO rollup_input(scope_key,rev) VALUES('2026-11-11',2),('2026-W46',3)
                        ON CONFLICT(scope_key) DO UPDATE SET rev=excluded.rev
                        """)
                    try db.execute(sql: "CREATE TRIGGER fail_scope BEFORE UPDATE ON rollup_input WHEN new.scope_key='2026-W46' BEGIN SELECT RAISE(ABORT,'scope fixture'); END")
                }
            }
            let before = try store.item(uid: "item-uid")
            XCTAssertThrowsError(try store.edit(uid: "item-uid", changes: ProcessingStore.ItemEdit(kind: "fact", text: "must roll back", evidence: "new", direction: "none", personID: nil, threadID: nil, dueDate: "")))
            XCTAssertEqual(try store.item(uid: "item-uid"), before)
            try database.queue.read { db in
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM owner_action"), 0)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COALESCE(sum(rev),0) FROM rollup_input"), failure == "scope-update" ? 5 : 0)
            }
        }
    }
    func testConfirmPreservesEditedAndDroppedStatesInItemAndJournal() throws {
        for priorState in ["edited", "dropped"] {
            let (database, _) = try fixture()
            let store = ProcessingStore(database: database, calendar: self.utc, now: { 1_234_567 })
            if priorState == "edited" {
                try store.edit(uid: "item-uid", changes: .init(kind: "promise", text: "Owner wording", evidence: "owner evidence", direction: "i_owe", personID: 2, threadID: 1, dueDate: ""))
            } else { try store.drop(uid: "item-uid") }
            let before = try XCTUnwrap(store.item(uid: "item-uid"))
            try store.confirm(uid: "item-uid")
            let after = try XCTUnwrap(store.item(uid: "item-uid"))
            XCTAssertEqual(after.ownerState, priorState)
            XCTAssertEqual(after.text, before.text)
            XCTAssertEqual(after.sources, before.sources)
            let payload = try database.queue.read { db in
                let json = try XCTUnwrap(String.fetchOne(db, sql: "SELECT payload FROM owner_action WHERE kind='confirm'"))
                return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            }
            XCTAssertEqual(payload["owner_state"] as? String, priorState)
            XCTAssertEqual(payload["text"] as? String, before.text)
        }
    }

    func testRollupDueTimesFollowInjectedZoneBetweenActions() throws {
        let (database, _) = try fixture()
        var calendar = utc
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let store = ProcessingStore(database: database, calendar: calendar, now: { 1_234_567 })
        try store.confirm(uid: "item-uid")
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        try database.queue.write { try $0.execute(sql: "UPDATE conversation SET day='2026-11-18'") }
        try store.confirm(uid: "item-uid")
        let formatter = ISO8601DateFormatter()
        // A day is due at 21:00 local; its week at 00:00 local on the Monday after it (#363).
        for (scope, instant) in [("2026-11-11", "2026-11-12T02:00:00Z"), ("2026-W46", "2026-11-16T05:00:00Z"), ("2026-11-18", "2026-11-19T05:00:00Z"), ("2026-W47", "2026-11-23T08:00:00Z")] {
            let expected = Int64(try XCTUnwrap(formatter.date(from: instant)).timeIntervalSince1970 * 1000)
            XCTAssertEqual(try database.queue.read { try Int64.fetchOne($0, sql: "SELECT due_at FROM rollup_input WHERE scope_key=?", arguments: [scope]) }, expected, scope)
        }
    }

    func testEditRejectsInvalidSaidDatesAtomicallyAndAcceptsStrictDates() throws {
        for date in ["Friday", "2026-2-3", "2026-02-30", "2025-02-29", "2026-13-01", "2026-01-00", "2026-11-11T00:00:00Z", " 2026-11-11"] {
            let (database, store) = try fixture()
            let before = try store.item(uid: "item-uid")
            XCTAssertThrowsError(try store.edit(uid: "item-uid", changes: .init(kind: "promise", text: "changed", evidence: "", direction: "none", personID: nil, threadID: nil, dueDate: date)), date)
            XCTAssertEqual(try store.item(uid: "item-uid"), before, date)
            XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM owner_action") }, 0, date)
            XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM rollup_input") }, 0, date)
        }
        for date in ["", "2024-02-29", "2026-02-28"] {
            let (_, store) = try fixture()
            try store.edit(uid: "item-uid", changes: .init(kind: "promise", text: "changed", evidence: "", direction: "none", personID: nil, threadID: nil, dueDate: date))
            XCTAssertEqual(try store.item(uid: "item-uid")?.dueDate, date)
        }
    }

    func testTranscriptRangeSeeksStartIndexAndPreservesRoundingEdges() throws {
        let (database, store) = try fixture()
        var queries: [String] = []
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES
                (70,100.00049,100.02,'before','fixture'),(70,100.0005,100.02,'lower tie','fixture'),
                (70,100.00149,100.02,'inside upper','fixture'),(70,100.0015,100.02,'upper tie','fixture');
                """)
            db.trace { event in queries.append(event.expandedDescription) }
        }
        let lines = try store.transcriptLines(startTime: 100001, endTime: 100002)
        try database.queue.write { $0.trace(nil) }
        XCTAssertEqual(Set(lines.map(\.text)), Set(["first quote", "lower tie", "inside upper"]))
        XCTAssertEqual(Set(lines.map(\.startTime)), Set([100001]))
        let query = try XCTUnwrap(queries.first { $0.contains("FROM transcript_chunk") })
        let plan = try database.queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query).map { (row: Row) -> String in row["detail"] }
        }
        XCTAssertTrue(plan.contains { $0.contains("SEARCH t USING INDEX transcript_chunk_start") && $0.contains("start_time>?") && $0.contains("start_time<?") }, "\(plan)")
    }

    func testHeldRepeatOfDroppedItemDoesNotReviveEntitiesButKeepsLinksAndOwnerNames() throws {
        let (database, store) = try fixture()
        try store.drop(uid: "item-uid")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,person_id,thread_id,confidence,dup_of)
                  VALUES(2,'held-repeat',1,1,'promise','Reworded repeat',2,1,'high',1);
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
                  VALUES(2,70,100001,100021,'first quote');
                """)
        }
        XCTAssertEqual(try store.item(uid: "held-repeat")?.ownerState, "none")
        XCTAssertEqual(try store.item(uid: "held-repeat")?.dupOf, 1)
        XCTAssertEqual(try store.people().map(\.name), ["Me"])
        XCTAssertTrue(try store.threads().isEmpty)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,2,1); INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(1,1,1)")
        }
        XCTAssertEqual(try store.people().map(\.name), ["Dan", "Me"])
        XCTAssertEqual(try store.threads().map(\.title), ["Deck"])
        try database.queue.write { db in
            try db.execute(sql: "DELETE FROM conversation_person; DELETE FROM conversation_thread; UPDATE person SET owner_named=1 WHERE id=2; UPDATE thread SET owner_named=1 WHERE id=1")
        }
        XCTAssertEqual(try store.people().map(\.name), ["Dan", "Me"])
        XCTAssertEqual(try store.threads().map(\.title), ["Deck"])
    }

    func testTranscriptEpochRoundingBoundarySurvivesIndexedSeek() throws {
        let (database, store) = try fixture()
        let start: Int64 = 1_786_697_807_239
        let edge = ((Double(start) - 0.5) / 1000).nextDown
        var queries: [String] = []
        try database.queue.write { db in
            // At epoch magnitude the one-ulp-below value still rounds to start in SQLite.
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT CAST(round(?*1000) AS INTEGER)", arguments: [edge]), start)
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(70,?,?,'epoch edge','fixture')", arguments: [edge, edge + 0.02])
            db.trace { queries.append($0.expandedDescription) }
        }
        let lines = try store.transcriptLines(startTime: start, endTime: start + 1)
        try database.queue.write { $0.trace(nil) }
        XCTAssertEqual(lines.map(\.text), ["epoch edge"])
        XCTAssertEqual(lines.map(\.startTime), [start])
        let query = try XCTUnwrap(queries.first { $0.contains("FROM transcript_chunk") })
        let plan = try database.queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query).map { (row: Row) -> String in row["detail"] }
        }
        XCTAssertTrue(plan.contains { $0.contains("SEARCH t USING INDEX transcript_chunk_start") && $0.contains("start_time>?") && $0.contains("start_time<?") }, "\(plan)")
    }

    func testMissingItemInvalidEditAndMissingUIDChangeNothing() throws {
        let (database, store) = try fixture()
        XCTAssertThrowsError(try store.confirm(uid: "absent"))
        XCTAssertThrowsError(try store.edit(uid: "item-uid", changes: ProcessingStore.ItemEdit(kind: "invalid", text: "x", evidence: "", direction: "none", personID: nil, threadID: nil, dueDate: "")))
        try database.queue.write { try $0.execute(sql: "UPDATE segment SET uid=NULL WHERE id=70") }
        XCTAssertThrowsError(try store.drop(uid: "item-uid"))
        try database.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT owner_state FROM item"), "none")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM owner_action"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM rollup_input"), 0)
        }
    }

    func testRecapContentMatchesRecapDetailAndReadsSummaryAndItemsOnce() throws {
        let (database, store) = try fixture()
        let layout = RecapLayout(
            groups: [RecapLayout.Group(heading: "Deck", items: ["item-uid", "fact-uid"])],
            auto: true,
            notes: ["fact-uid": RecapLayout.Note(label: "Key", subpoints: [], key: true)]
        )
        let body = #"{"title":"Deck Plan","gist":"Cedar boards selected.","summary_sections":[{"heading":"Deck","body":"Use cedar"}]}"#
        try database.queue.write { db in
            try db.execute(sql: """
                UPDATE summary SET body=?, layout=? WHERE scope='conversation' AND scope_key='1';
                UPDATE item SET follow_up_status='done', follow_up_owner='Dan' WHERE uid='item-uid';
                INSERT INTO item(id,uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,owner_state,dup_of)
                  VALUES
                  (2,'fact-uid',1,1,'fact','Cedar selected','first quote','none',2,1,'','high','none',NULL),
                  (3,'dropped-uid',1,1,'fact','Dropped','ignored','none',NULL,NULL,'','low','dropped',NULL),
                  (4,'dup-uid',1,1,'fact','Duplicate','ignored','none',NULL,NULL,'','low','none',2);
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
                  VALUES(2,70,100001,100021,'first quote');
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(2,200000,202000,'2026-11-11','closed');
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','2','{"title":"","gist":"   "}',0,1);
                """, arguments: [body, layout.encoded()])
        }

        try database.queue.writeWithoutTransaction { db in
            var statements: [String] = []
            db.trace { event in
                guard case let .statement(statement) = event, !statement.sql.hasPrefix("--") else { return }
                statements.append(statement.sql)
            }
            let content = try store.recapContent(db, conversationID: 1)
            db.trace()

            let legacyItems = try String.fetchAll(
                db,
                sql: "SELECT uid FROM item WHERE conversation_id=? AND owner_state!='dropped' AND dup_of IS NULL ORDER BY id",
                arguments: [1]
            ).compactMap { try store.readItem(db, uid: $0) }
            let detail = try store.recapDetail(db, conversationID: 1, importID: nil, startTime: 100001, endTime: 102000)
            let expectedSections = ClaudeJSON.array([.object(["heading": .string("Deck"), "body": .string("Use cedar")])])
            XCTAssertEqual(content.title, "Deck Plan")
            XCTAssertEqual(content.gist, "Cedar boards selected.")
            XCTAssertEqual(content.summarySections, expectedSections)
            XCTAssertEqual(detail.summarySections, expectedSections)
            XCTAssertEqual(content.layout, layout)
            XCTAssertEqual(content.items, legacyItems)
            XCTAssertEqual(detail.items, legacyItems)
            XCTAssertEqual(content.items.map(\.uid), ["item-uid", "fact-uid"])
            XCTAssertEqual(content.items[0].followUpStatus, "done")
            XCTAssertEqual(content.items[0].followUpOwner, "Dan")
            XCTAssertEqual(content.items[0].sources.map(\.startTime), [100001, 101000])

            XCTAssertEqual(statements.filter { $0.contains("FROM summary") }.count, 1)
            XCTAssertEqual(statements.filter { $0.contains("FROM item i") && !$0.contains("item_source") }.count, 1)
            let sourceSQL = try XCTUnwrap(statements.first { $0.contains("item_source") })
            XCTAssertEqual(statements.filter { $0.contains("item_source") }.count, 1)
            XCTAssertFalse(statements.contains { $0.contains("SELECT uid FROM item") })

            var emptyStatements: [String] = []
            db.trace { event in
                guard case let .statement(statement) = event, !statement.sql.hasPrefix("--") else { return }
                emptyStatements.append(statement.sql)
            }
            let emptyContent = try store.recapContent(db, conversationID: 2)
            db.trace()
            XCTAssertEqual(emptyContent.title, "")
            XCTAssertNil(emptyContent.gist)
            XCTAssertNil(emptyContent.summarySections)
            XCTAssertNil(emptyContent.layout)
            XCTAssertTrue(emptyContent.items.isEmpty)
            XCTAssertFalse(emptyStatements.contains { $0.contains("item_source") })

            // Verify batched item_source query seeks via item_conversation + item_source PK with no full table scan.
            for conv in Int64(10)..<Int64(25) {
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2026-11-11','closed')",
                               arguments: [conv, conv * 10_000, conv * 10_000 + 2_000])
                for offset in Int64(0)..<Int64(5) {
                    let itemID = conv * 100 + offset
                    try db.execute(sql: """
                        INSERT INTO item(id,uid,conversation_id,run_id,kind,text,evidence,direction,confidence)
                          VALUES(?,?,?,?, 'fact','Detail','quote','none','high');
                        INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
                          VALUES(?,70,?,?,'quote');
                        """, arguments: [itemID, "u-\(itemID)", conv, 1, itemID, conv * 10_000 + offset, conv * 10_000 + offset + 10])
                }
            }
            try db.execute(sql: "ANALYZE")
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sourceSQL, arguments: [15]).map { (row: Row) -> String in row["detail"] }
            XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN ") }, "\(plan)")
            XCTAssertTrue(plan.contains { $0.contains("SEARCH i USING INDEX item_conversation") }, "\(plan)")
            XCTAssertTrue(plan.contains { $0.contains("SEARCH src USING") && $0.contains("item_id=?") }, "\(plan)")
        }

        // Missing segment UID on an item source still fails closed, matching readItem.
        try database.queue.write { try $0.execute(sql: "UPDATE segment SET uid=NULL WHERE id=70") }
        XCTAssertThrowsError(try database.queue.read { try store.recapContent($0, conversationID: 1) })
    }
}

extension ProcessingStoreTests {
    func testRFR1RealInputChangeBreaksTheLoopIncludingUndoToAnOlderValue() throws {
        let (database, _) = try fixture()
        try database.queue.write { db in
            for _ in 0..<RefreshInputs.hourlyLimit {
                XCTAssertTrue(try RefreshInputs.purchase(db, item: "day:normal:1", fingerprint: "A", now: 1))
            }
            XCTAssertFalse(try RefreshInputs.purchase(db, item: "day:normal:1", fingerprint: "A", now: 2))
            XCTAssertTrue(try RefreshInputs.purchase(db, item: "day:normal:1", fingerprint: "B", now: 3))
            XCTAssertTrue(try RefreshInputs.purchase(db, item: "day:normal:1", fingerprint: "A", now: 4))
            XCTAssertTrue(try RefreshInputs.purchase(db, item: "day:other:1", fingerprint: "A", now: 4))
            for item in ["extract:1:1", "topic:1"] {
                for _ in 0..<RefreshInputs.hourlyLimit { XCTAssertTrue(try RefreshInputs.purchase(db, item: item, fingerprint: "A", now: 4)) }
                XCTAssertFalse(try RefreshInputs.purchase(db, item: item, fingerprint: "A", now: 4))
            }
            let titles = try RefreshInputs.causes(db).map(\.title)
            XCTAssertTrue(titles.contains("Conversation · Deck"))
            XCTAssertTrue(titles.contains("Topic · Deck"))
        }
    }
}

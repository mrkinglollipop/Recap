import XCTest
import GRDB
@testable import Recap

final class AskConversationForgetTests: ForgetTestCase {
    private let start: Int64 = 10_000
    private let end: Int64 = 15_000
    private let marker = "Private fixture words"

    func testLiveForgetRemovesDependentAnswersAndKeepsQuestionsAndUnrelatedAnswers() throws {
        let fixture = try ForgetFixture()
        try seed(fixture)
        _ = try fixture.commit(start, end)
        try assertForgotten(fixture)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange WHERE id=4 AND state!='asking'"), 1)
        XCTAssertFalse(try finishAnswer(fixture, id: 4))
        let store = AskStore(database: fixture.database)
        try fixture.write { db in
            try AskService.keep(db, asks: store, exchangeID: 4, uid: "writing", text: "Late text [s1]",
                                refs: ["s1": .init(segmentID: 1, startTime: start, endTime: end, quote: marker)])
        }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_source WHERE exchange_id=4"), 0)
        XCTAssertFalse(try XCTUnwrap(store.exchanges(threadID: 1).last?.answer).contains("Late text"))
    }

    func testJournalReplayAlsoRemovesAnswersAndSources() throws {
        let fixture = try ForgetFixture()
        try seed(fixture)
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO owner_action(uid,kind,at,payload) VALUES('fixture-forget','forget',1,?)
                """, arguments: ["""
                {"ranges":[{"segment_uid":"\(ForgetFixture.segmentUID(1))","start_time":\(start),"end_time":\(end)}]}
                """])
        }
        let journal = OwnerJournal(database: fixture.database, repository: fixture.repository, builder: fixture.builder,
                                   store: fixture.store, settings: { fixture.settings })
        _ = try journal.replay()
        try assertForgotten(fixture)
    }

    func testForgetPurgesDerivedMadeItemButKeepsUnrelatedFile() throws {
        let fixture = try ForgetFixture()
        try seed(fixture)
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,exchange_id,created_at) VALUES
                    (1,'forgotten-file','document','A derived file','{}',1,2,1),
                    (2,'unrelated-file','document','An unrelated file','{}',1,3,1);
                """)
        }
        let root = fixture.root.appendingPathComponent("made")
        let kept = root.appendingPathComponent("unrelated-file")
        let forgotten = root.appendingPathComponent("forgotten-file")
        let share = fixture.tmp.appendingPathComponent("made-share/forgotten-file")
        for directory in [kept, forgotten, share] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: directory.appendingPathComponent("fixture.txt"))
        }
        let outcome = try fixture.commit(start, end)
        XCTAssertEqual(outcome.madeItems, ["forgotten-file"])
        XCTAssertEqual(try AskStore(database: fixture.database).madeItems().map(\.uid), ["unrelated-file"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM made_purge"), 2)
        XCTAssertTrue(fixture.forgetter().cleanupFiles())
        XCTAssertFalse(FileManager.default.fileExists(atPath: forgotten.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: share.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testForgetDoesNotChangeHostedAskRows() throws {
        let fixture = try ForgetFixture()
        try seed(fixture)
        try fixture.write { db in
            try db.execute(sql: "UPDATE ask_exchange SET hosted=1 WHERE id IN (1,4)")
        }
        _ = try fixture.commit(start, end)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_source WHERE exchange_id=1"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange WHERE id=4 AND state='asking'"), 1)
    }

    func testForgetRemovesAskAnswersAndFilesOfEntitiesItDeletes() throws {
        let fixture = try ForgetFixture()
        let conversation = try fixture.conversation([(marker, start, end)])
        let run = try XCTUnwrap(fixture.insertRun(target: String(conversation)).run)
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO person(id,name) VALUES(101,'Fixture person'),(102,'Retained person');
                UPDATE person SET owner_named=1 WHERE id=102;
                INSERT INTO thread(id,title) VALUES(101,'Fixture topic');
                INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,101,?);
                INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,101,?);
                INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Ask',1,1);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,scope_person_id,question,answer,state,asked_at) VALUES
                    (1,'person',1,'person',101,'First question','Fixture person answer','answered',1),
                    (2,'topic',1,'everything',NULL,'Second question','Fixture topic answer','answered',2),
                    (3,'kept',1,'person',102,'Third question','Kept answer','answered',3);
                INSERT INTO ask_exchange_input(exchange_id,kind,topic_id) VALUES(2,'context',101);
                INSERT INTO made_item(uid,kind,title,spec,spec_version,origin_topic_id,created_at)
                    VALUES('topic-file','document','Fixture topic file','{}',1,101,1);
                """, arguments: [conversation, run, conversation, run])
        }
        let outcome = try fixture.commit(start, end)
        XCTAssertEqual(outcome.deletedPeople, [101])
        XCTAssertEqual(outcome.deletedThreads, [101])
        let ask = AskStore(database: fixture.database)
        XCTAssertEqual(try ask.exchanges(threadID: 1).map(\.answer), [AskStore.removedAnswer, AskStore.removedAnswer, "Kept answer"])
        XCTAssertEqual(try ask.exchanges(threadID: 1).map(\.question), ["First question", "Second question", "Third question"])
        XCTAssertNil(try ask.madeItem(uid: "topic-file"))
    }

    func testLegacyImportedCitationAndFileLaneOverrideOverlappingScopeTime() throws {
        let fixture = try ForgetFixture()
        _ = try fixture.conversation([(marker, start, end)])
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at)
                    VALUES(1,'fixture-import','text','paste',?,'now',1,'ready',?);
                INSERT INTO segment(id,start_time,end_time,uid,kind,import_id)
                    VALUES(2,?,?,'fixture-import-segment','text',1);
                """, arguments: [start, start, Double(start) / 1000, Double(end) / 1000])
            try db.execute(sql: """
                INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES
                    (1,'Import answer',1,1),(2,'Legacy scope',1,2),(3,'Pendant context',1,3);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,scope_start,scope_end,question,answer,state,asked_at) VALUES
                    (1,'old-import',1,'conversation',?,?,'Import question','Import answer','answered',1),
                    (2,'old-scope',2,'conversation',?,?,'Scope question','Scope answer','answered',2),
                    (3,'pendant-input',3,'everything',NULL,NULL,'Pendant question','Pendant answer','answered',3);
                INSERT INTO ask_exchange_input(exchange_id,kind,start_time,end_time) VALUES(3,'context',?,?);
                INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(1,'a1',2,?,?,'fixture import quote');
                """, arguments: [start, end, start, end, start, end, start, end])
            try db.execute(sql: """
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,exchange_id,created_at) VALUES
                    (1,'import-answer-file','document','From import answer','{}',1,1,1),
                    (2,'direct-import-file','document','From import source','{}',1,2,2),
                    (3,'pendant-file','document','From pendant','{}',1,3,3);
                INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(2,'a1',2,?,?,'fixture file quote');
                """, arguments: [start, end])
        }
        _ = try fixture.commit(start, end)
        let ask = AskStore(database: fixture.database)
        XCTAssertEqual(try ask.exchanges(threadID: 1).map(\.answer), ["Import answer"])
        // Forget's builder materializes the ready import at these same times.
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE import_id=1"), 1)
        XCTAssertEqual(try ask.exchanges(threadID: 2).map(\.answer), ["Scope answer"])
        XCTAssertEqual(try ask.exchanges(threadID: 3).map(\.answer), [AskStore.removedAnswer])
        XCTAssertNotNil(try ask.madeItem(uid: "import-answer-file"))
        XCTAssertNotNil(try ask.madeItem(uid: "direct-import-file"))
        XCTAssertNil(try ask.madeItem(uid: "pendant-file"))
        let inherited = try AskPrompt(database: fixture.database).personalRequest(question: "Follow up", scope: .everything, threadID: 1)
        XCTAssertFalse(inherited.contextInputs.contains { $0.segmentID == nil && $0.startTime == start && $0.endTime == end })
    }

    func testLegacyTimeOnlyScopeIsUsedWhenNoImportOverlaps() throws {
        for ambiguous in [false, true] {
            let fixture = try ForgetFixture()
            _ = try fixture.conversation([(marker, start, end)])
            try fixture.write { db in
                if ambiguous {
                    try db.execute(sql: """
                        INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at)
                            VALUES(1,'fixture-import','text','paste',?,'now',1,'ready',?);
                        INSERT INTO conversation(id,start_time,end_time,day,state,import_id)
                            VALUES(2,?,?,'2026-11-03','closed',1);
                        """, arguments: [start, start, start, end])
                }
                try db.execute(sql: """
                    INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Legacy thread',1,1);
                    INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,scope_start,scope_end,question,answer,state,asked_at)
                        VALUES(1,'unknown-lane',1,'conversation',?,?,'Legacy question','Legacy answer','answered',1);
                    """, arguments: [start, end])
            }
            _ = try fixture.commit(start, end)
            let ask = AskStore(database: fixture.database)
            XCTAssertEqual(try ask.exchanges(threadID: 1).map(\.answer), [ambiguous ? "Legacy answer" : AskStore.removedAnswer])
            let followUp = try AskPrompt(database: fixture.database).personalRequest(question: "Follow up", scope: .everything, threadID: 1)
            XCTAssertFalse(followUp.contextInputs.contains { $0.startTime == start && $0.endTime == end })
        }
    }

    private func seed(_ fixture: ForgetFixture) throws {
        _ = try fixture.conversation([(marker, start, end)])
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'A thread',1,1);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,answer,state,asked_at) VALUES
                    (1,'cited',1,'everything','First question',?,'answered',1),
                    (2,'uncited',1,'everything','Second question',?,'answered',2),
                    (3,'unrelated',1,'everything','Third question','Unrelated answer','answered',3),
                    (4,'writing',1,'everything','Fourth question',?,'asking',4);
                INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(1,'a1',1,?,?,?);
                INSERT INTO ask_exchange_input(exchange_id,kind,segment_id,start_time,end_time) VALUES(2,'context',1,?,?);
                """, arguments: [marker, marker, marker, start, end, marker, start, end])
        }
    }

    private func assertForgotten(_ fixture: ForgetFixture) throws {
        let exchanges = try AskStore(database: fixture.database).exchanges(threadID: 1)
        XCTAssertEqual(exchanges.map(\.question), ["First question", "Second question", "Third question", "Fourth question"])
        for row in exchanges.filter({ $0.id == 1 || $0.id == 2 }) {
            XCTAssertTrue(row.answer.contains("conversation you deleted"))
            XCTAssertTrue(row.sources.isEmpty)
        }
        XCTAssertEqual(exchanges.first { $0.id == 3 }?.answer, "Unrelated answer")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_source"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_input"), 0)
        let request = try AskPrompt(database: fixture.database).request(question: "Follow up", scope: .everything, threadID: 1)
        XCTAssertFalse(request.input.contains(marker))
        XCTAssertTrue(request.input.contains("Unrelated answer"))
    }

    private func finishAnswer(_ fixture: ForgetFixture, id: Int64) throws -> Bool {
        let store = AskStore(database: fixture.database)
        return try fixture.database.queue.write { db in
            try store.finishExchange(db, exchangeID: id, exchangeUID: "writing", answer: marker, sources: [], engine: "cloud")
        }
    }
}

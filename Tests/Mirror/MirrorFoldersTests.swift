import XCTest
import GRDB
@testable import Recap

final class MirrorFoldersTests: XCTestCase {
    func testMembershipAndDeletion() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,'2026-11-21','closed')")
            let conversation = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('u','Family',1)")
            let folder = db.lastInsertedRowID
            XCTAssertEqual(try MirrorCollections.catalog(db).first?["name"] as? String, "Family")
            try db.execute(sql: "INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(?,?,3)", arguments: [folder, conversation])
            XCTAssertEqual(try MirrorCollections.folders(db, conversationID: conversation).first?["name"] as? String, "Family")
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [conversation])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM collection_item"), 0)
        }
    }

    /// Release review: Claude sees the folders the app shows. A colour member is sent with its tag's time, a conversation
    /// both filed and tagged once with its filing time, and a recolour or untag changes the document so it is re-sent.
    func testColourMembersAreSentAsFolders() throws {
        let database = try RecapDatabase(path: ":memory:")
        var clock: Int64 = 100
        let store = CollectionsStore(database: database, now: { clock })
        let (tagged, filed) = try database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,'2026-11-21','closed')")
            let tagged = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(3,4,'2026-11-21','closed')")
            return (tagged, db.lastInsertedRowID)
        }
        let work = try store.create(name: "Work")
        try store.setColor(.red, collection: work)
        clock = 200; try store.add(conversation: filed, to: work)
        clock = 300; try store.setTag(.red, true, conversations: [tagged, filed])
        func folders(_ id: Int64) throws -> [[String: Any]] { try database.queue.read { try MirrorCollections.folders($0, conversationID: id) } }
        let shown = try folders(tagged)
        XCTAssertEqual(shown.compactMap { $0["id"] as? String }, [String(work)], "a red-tagged conversation is in the red folder")
        XCTAssertEqual(shown.first?["added_at"] as? Int64, 300, "a color member joined when it was tagged")
        let both = try folders(filed)
        XCTAssertEqual(both.count, 1, "filed and tagged is one membership")
        XCTAssertEqual(both.first?["added_at"] as? Int64, 200, "a hand filing keeps its own time")
        try store.setColor(.blue, collection: work)
        XCTAssertTrue(try folders(tagged).isEmpty, "recoloring the folder takes the color member out")
        XCTAssertEqual(try folders(filed).count, 1, "the hand filing stays")
        try store.setColor(.red, collection: work)
        try store.setTag(.red, false, conversations: [tagged])
        XCTAssertTrue(try folders(tagged).isEmpty, "untagging takes it out")
    }

    func testNamesOnlyPlaceAndNoCloudRuleExcluded() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(lat,lon,created_at,name) VALUES(51.501,-0.142,1,'Home')")
            let place = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,place_id) VALUES(1,2,'2026-11-21','closed',?)", arguments: [place])
            let shown = try XCTUnwrap(MirrorPlaces.place(db, conversationID: db.lastInsertedRowID))
            XCTAssertEqual(shown["name"] as? String, "Home"); XCTAssertTrue(shown["lat"] is NSNull)
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,private_level,priority) VALUES('private',1,'noCloudAIOrClaude',0)")
            XCTAssertTrue(try MirrorRules.intervals(db, now: 2).isEmpty)
            // A shared interval carries a non-private action (the schema requires one).
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,private_level,transcriber,priority) VALUES('normal',2,NULL,'apple',0)")
            XCTAssertEqual(try MirrorRules.intervals(db, now: 3).first?["rule_id"] as? String, "normal")
        }
    }

    func testLinkedMeetingIsSentWithoutEmailsAndUnlinkedIsNot() throws {
        // CALU3: the connector sees which meeting a conversation was; invitee emails and notes stay on the phone.
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO calendar_event(id,event_id,occurrence,title,start_time,end_time,attendees,notes) VALUES(1,'e',0,' Design review ',10,20,?,'private notes')",
                           arguments: ["[\"Ana Ruiz\",\"ben@example.com\"]"])
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,calendar_event_id) VALUES(10,20,'2026-11-21','closed',1)")
            let linked = db.lastInsertedRowID
            // Use Calendar off: the linked meeting stays on the phone.
            XCTAssertNil(try MirrorCalendar.meeting(db, conversationID: linked))
            try AccountSettings.set(db, value: true, forKey: CalendarPreferences.enabledKey)
            let meeting = try XCTUnwrap(MirrorCalendar.meeting(db, conversationID: linked))
            XCTAssertEqual(meeting["title"] as? String, "Design review")
            XCTAssertEqual(meeting["started_at"] as? Int64, 10); XCTAssertEqual(meeting["ended_at"] as? Int64, 20)
            XCTAssertEqual(meeting["attendees"] as? [String], ["Ana Ruiz"])
            XCTAssertEqual(Set(meeting.keys), ["title", "started_at", "ended_at", "attendees"])
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(30,40,'2026-11-21','closed')")
            XCTAssertNil(try MirrorCalendar.meeting(db, conversationID: db.lastInsertedRowID))
            try db.execute(sql: "UPDATE calendar_event SET unlinked=1")
            XCTAssertNil(try MirrorCalendar.meeting(db, conversationID: linked))
        }
    }

    func testPlaceWithoutOwnerNameIsNotShared() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(lat,lon,created_at,map_name) VALUES(51.501,-0.142,1,'10 Private Street')")
            let place = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,place_id) VALUES(1,2,'2026-11-21','closed',?)", arguments: [place])
            XCTAssertNil(try MirrorPlaces.place(db, conversationID: db.lastInsertedRowID))
        }
    }

    func testRulesIncludeIntervalsOverlappingRecentWindow() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            let now: Int64 = 40 * 24 * 3_600_000
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,transcriber,priority)
                VALUES('still-open',1,NULL,'apple',0),('recently-ended',2,?,'apple',0),('old',3,4,'apple',0)
                """, arguments: [now - 30 * 24 * 3_600_000])
            XCTAssertEqual(try MirrorRules.intervals(db, now: now).map { $0["rule_id"] as? String },
                           ["still-open", "recently-ended"])
        }
    }

    func testHealthExcludesJobsForNoCloudConversations() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,100,200,'2026-11-21','closed');
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(2,300,400,'2026-11-21','closed');
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private',100,200,'noCloudAIOrClaude',0);
                """)
            for id in 1...2 {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                    prompt_version,schema_version,created_at,updated_at)
                    VALUES(?,?, 'extract',?,0,'new','live','failed','openrouter','model','low',1,1,1,1)
                    """, arguments: ["job-\(id)", "generation-\(id)", String(id)])
            }
            let health = try MirrorHealth.read(db, now: 1_000)
            let jobs = try XCTUnwrap(health["jobs"] as? [String: Any])
            XCTAssertEqual(jobs["failed"] as? Int, 1)
        }
    }

    func testHealthExcludesUnbuiltRollupForNoCloudScope() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state)
                VALUES(1,100,200,'2026-11-21','closed');
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private',100,200,'noCloudAIOrClaude',0);
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('private-day','private-day-generation','day','2026-11-21',0,'new','live','failed',
                       'openrouter','model','low',1,1,1,1);
                """)
            let health = try MirrorHealth.read(db, now: 1_000)
            let jobs = try XCTUnwrap(health["jobs"] as? [String: Any])
            XCTAssertEqual(jobs["failed"] as? Int, 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM job_input"), 0)
        }
    }

    func testHealthDoesNotReadConversationPrivacyForFinishedJobs() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,100,200,'2026-11-21','closed')")
            for state in ["queued", "held", "sending", "batched", "received", "failed", "done", "superseded"] {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                    prompt_version,schema_version,created_at,updated_at,desired)
                    VALUES(?,?,'extract','1',0,'new','live',?,'openrouter','model','low',1,1,1,1,1)
                    """, arguments: [state, state, state])
            }
            var privacyReads = 0
            db.trace { event in
                if case let .statement(statement) = event,
                   statement.sql.hasPrefix("SELECT start_time,end_time,import_id FROM conversation WHERE id=") { privacyReads += 1 }
            }
            defer { db.trace() }
            let health = try MirrorHealth.read(db, now: 125_999)
            let jobs = try XCTUnwrap(health["jobs"] as? [String: Any])
            XCTAssertEqual(jobs["queued"] as? Int, 2)
            XCTAssertEqual(jobs["running"] as? Int, 3)
            XCTAssertEqual(jobs["failed"] as? Int, 1)
            XCTAssertEqual(jobs["oldest_queued_age_s"] as? Int64, 120)
            XCTAssertEqual(privacyReads, 6)
        }
    }

    func testHealthSummarizesEligibleCloseDiagnostics() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,100,200,'2026-11-21','closed')")
            try db.execute(sql: """
                INSERT INTO connection_event(time,kind,detail,app_state) VALUES
                (1.0,?,'id=1 pendant_backlog age_s=5','unknown'),
                (0.95,?,'id=1 end_lag_s=7 coverage_lag_s=2','unknown')
                """, arguments: [CloseTiming.heldKind, CloseTiming.closedKind])
            let health = try MirrorHealth.read(db, now: 125_999)
            let holds = try XCTUnwrap(health["close_holds"] as? [[String: Any]])
            XCTAssertEqual(holds.first?["reason"] as? String, "pendant_backlog")
            XCTAssertEqual(holds.first?["count_24h"] as? Int, 1)
            XCTAssertEqual(holds.first?["last_age_s"] as? Int64, 120)
            let close = try XCTUnwrap(health["last_close"] as? [String: Any])
            XCTAssertEqual(close["end_lag_s"] as? Int64, 7)
            XCTAssertEqual(close["coverage_lag_s"] as? Int64, 2)
        }
    }

    func testHealthOmitsCloseDiagnosticsWithoutConversationID() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1,?,'pendant_backlog age_s=5','unknown')",
                           arguments: [CloseTiming.heldKind])
            let health = try MirrorHealth.read(db, now: 61_999)
            XCTAssertTrue(try XCTUnwrap(health["close_holds"] as? [[String: Any]]).isEmpty)
        }
    }

    func testHealthAssociatesGlobalPendantHoldWithShareableOpenConversation() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,100,200,'2026-11-21','open')")
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1,?,'pendant_tail age_s=5','unknown')",
                           arguments: [CloseTiming.heldKind])
            let health = try MirrorHealth.read(db, now: 61_999)
            let holds = try XCTUnwrap(health["close_holds"] as? [[String: Any]])
            XCTAssertEqual(holds.first?["reason"] as? String, "pendant_tail")

            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('private',100,200,'noCloudAIOrClaude',0)
                """)
            let privateHealth = try MirrorHealth.read(db, now: 61_999)
            XCTAssertTrue(try XCTUnwrap(privateHealth["close_holds"] as? [[String: Any]]).isEmpty)
        }
    }

    func testAskFilesHavePerFileAndTotalRequestBounds() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            for index in 1...3 {
                try db.execute(sql: """
                    INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at)
                    VALUES(?,'document',?,?,1,?)
                    """, arguments: ["file-\(index)", "File \(index)", String(repeating: "x", count: 50_000), index])
            }
            let files = try MirrorAskFiles.files(db)
            XCTAssertEqual(files.count, 2)
            XCTAssertLessThanOrEqual(files.reduce(0) { $0 + (($1["size"] as? Int) ?? 0) }, MirrorAskFiles.totalByteLimit)
        }
    }

    func testAskFilesExcludeRetainedDeletions() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at,retained_until)
                VALUES('deleted','document','Deleted','private text',1,1,2)
                """)
            XCTAssertTrue(try MirrorAskFiles.files(db).isEmpty)
        }
    }

    func testAskFilesDoNotExposeOriginalQuestion() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Thread',1,1);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at)
                VALUES(1,'exchange',1,'everything','Sensitive original question',1);
                INSERT INTO made_item(uid,kind,title,spec,spec_version,exchange_id,created_at)
                VALUES('file','document','Shareable title','Shareable output',1,1,1);
                """)
            let file = try XCTUnwrap(MirrorAskFiles.files(db).first)
            XCTAssertEqual(file["exchange_title"] as? String, "")
            XCTAssertFalse(String(describing: file).contains("Sensitive original question"))
        }
    }

    func testAskFileSourcesIgnoreMergedConversationHistory() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,end_time) VALUES(1,0.1,0.2);
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES
                    (1,100,200,'2026-11-21','merged'),
                    (2,100,200,'2026-11-21','closed');
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at)
                    VALUES(1,'file','document','Result','Shareable output',1,1);
                INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(1,'a1',1,100,200,'source');
                """)
            let files = try MirrorAskFiles.files(db)
            XCTAssertEqual(files.count, 1)
            XCTAssertEqual(files.first?["uid"] as? String, "file")
        }
    }

    func testAskFileSourcesStayInTheirImportLane() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES
                    (1,'source-import','text','picker',100,'metadata','ready',1),
                    (2,'overlapping-import','text','picker',50,'metadata','ready',1);
                INSERT INTO segment(id,start_time,end_time,import_id) VALUES(1,0.1,0.2,1);
                INSERT INTO conversation(id,start_time,end_time,day,state,import_id) VALUES
                    (1,100,200,'2026-11-21','closed',1),
                    (2,50,300,'2026-11-21','closed',2);
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                    VALUES('private-overlap',250,275,'noCloudAIOrClaude',0);
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at)
                    VALUES(1,'file','document','Result','Shareable output',1,1);
                INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(1,'a1',1,100,200,'source');
                """)
            let files = try MirrorAskFiles.files(db)
            XCTAssertEqual(files.count, 1)
            XCTAssertEqual(files.first?["uid"] as? String, "file")
        }
    }

    /// A source ending where the next conversation starts belongs only to the earlier one, so a private
    /// neighbour does not withhold it. (Rule intervals stay conservative: a conversation's end is inclusive,
    /// RUL-E1, so the neighbour's private interval here starts just after conversation 1's last millisecond.)
    func testAskFileSourcesUseHalfOpenConversationSpans() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,end_time) VALUES(1,0.1,0.2);
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES
                    (1,100,200,'2026-11-21','closed'),
                    (2,200,300,'2026-11-21','closed');
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                    VALUES('private-adjacent',201,300,'noCloudAIOrClaude',0);
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at)
                    VALUES(1,'file','document','Result','Shareable output',1,1);
                INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(1,'a1',1,100,200,'source');
                """)
            XCTAssertFalse(try MirrorDocument.shareable(db, conversationID: 2))
            let files = try MirrorAskFiles.files(db)
            XCTAssertEqual(files.first?["uid"] as? String, "file")
            // A private interval that reaches conversation 1's inclusive end withholds the file.
            try db.execute(sql: "UPDATE rule_processing_interval SET start_time=200")
            XCTAssertFalse(try MirrorDocument.shareable(db, conversationID: 1))
            XCTAssertTrue(try MirrorAskFiles.files(db).isEmpty)
        }
    }

    /// A file with no citations of its own still came from its exchange's answer: the exchange's sources
    /// must be shareable too, or the file stays on the phone.
    func testAskFilesAreWithheldWhenTheirExchangeCitesAPrivateConversation() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,end_time) VALUES(1,0.1,0.2);
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,100,200,'2026-11-21','closed');
                INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Thread',1,1);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at)
                    VALUES(1,'exchange',1,'everything','Question',1);
                INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(1,'a1',1,100,200,'source');
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,exchange_id,created_at)
                    VALUES(1,'file','document','Result','Output',1,1,1);
                """)
            XCTAssertEqual(try MirrorAskFiles.files(db).first?["uid"] as? String, "file")
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                    VALUES('private',150,160,'noCloudAIOrClaude',0)
                """)
            XCTAssertFalse(try MirrorDocument.shareable(db, conversationID: 1))
            XCTAssertTrue(try MirrorAskFiles.files(db).isEmpty)
            // A cited source no conversation holds withholds the file as well.
            try db.execute(sql: "DELETE FROM rule_processing_interval")
            try db.execute(sql: "UPDATE ask_exchange_source SET start_time=500,end_time=600")
            XCTAssertTrue(try MirrorAskFiles.files(db).isEmpty)
        }
    }
}

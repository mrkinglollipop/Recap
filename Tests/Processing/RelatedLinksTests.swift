import XCTest
import GRDB
@testable import Recap

final class RelatedLinksTests: XCTestCase {
    private func reply(_ links: String, results: [String], stop: String = "tool_use") throws -> ProviderJSON {
        let found = results.map { #"{"type":"web_search_result","url":"\#($0)","title":"t"}"# }.joined(separator: ",")
        let json = """
        {"stop_reason":"\(stop)","content":[
          {"type":"server_tool_use","id":"s1","name":"web_search","input":{"query":"x"}},
          {"type":"web_search_tool_result","tool_use_id":"s1","content":[\(found)]},
          {"type":"tool_use","id":"t1","name":"save_links","input":{"links":[\(links)]}}]}
        """
        return try JSONDecoder().decode(ProviderJSON.self, from: Data(json.utf8))
    }

    func testOnlyPagesTheSearchReturnedAreKept() throws {
        let root = try reply("""
            {"kind":"web","title":"Trex Transcend Lineage","why":"The boards Dan suggested","url":"https://www.trex.com/lineage/","maps_query":""},
            {"kind":"web","title":"Made up","why":"Never searched","url":"https://invented.example/page","maps_query":""},
            {"kind":"web","title":"Again","why":"Same page","url":"https://trex.com/lineage#top","maps_query":""}
            """, results: ["https://trex.com/lineage"])
        let found = try XCTUnwrap(RelatedLinks.parse(root))
        XCTAssertEqual(found.map(\.title), ["Trex Transcend Lineage"])
        XCTAssertEqual(found.first?.site, "trex.com")
    }

    func testPlacesOpenInMaps() throws {
        let root = try reply(#"{"kind":"place","title":"Clay Studio","why":"Supplies for the class","url":"","maps_query":"Clay Studio, Maple City"}"#, results: [])
        let place = try XCTUnwrap(RelatedLinks.parse(root)?.first)
        XCTAssertEqual(place.kind, .place)
        XCTAssertTrue(place.url.hasPrefix("https://maps.apple.com/?q=Clay%20Studio"))
    }

    func testNoSaveCallMeansNoneWhenFinishedAndRetryWhenNot() throws {
        let done = try JSONDecoder().decode(ProviderJSON.self, from: Data(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"Nothing to add."}]}"#.utf8))
        XCTAssertEqual(RelatedLinks.parse(done), [])
        let paused = try JSONDecoder().decode(ProviderJSON.self, from: Data(#"{"stop_reason":"pause_turn","content":[]}"#.utf8))
        XCTAssertNil(RelatedLinks.parse(paused))
    }

    func testNotRelevantStaysHiddenWhenLinksAreReplaced() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,'1970-01-01','closed')")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(?)", arguments: [id])
            let a = RelatedLinks.Found(kind: .web, title: "A", why: "w", url: "https://a.com/", site: "a.com")
            let b = RelatedLinks.Found(kind: .web, title: "B", why: "w", url: "https://b.com/", site: "b.com")
            try RelatedLinks.save(db, conversationID: id, links: [a, b], fingerprint: "one", now: 1)
            let shown = try RelatedLinks.links(db, conversationID: id)
            XCTAssertEqual(shown.map(\.title), ["A", "B"])
            try RelatedLinks.dismiss(db, id: shown[0].id)
            try RelatedLinks.recordTap(db, id: shown[1].id)
            try RelatedLinks.save(db, conversationID: id, links: [a, b], fingerprint: "two", now: 2)
            XCTAssertEqual(try RelatedLinks.links(db, conversationID: id).map(\.title), ["B"])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT fingerprint FROM recap_link_state WHERE conversation_id=?", arguments: [id]), "two")
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [id])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recap_link"), 0)
        }
    }

    /// REL2: a re-search replaces the link rows, but never the taps: a page found again keeps its own,
    /// and the recap's running count keeps every tap, with how often its links were shown.
    func testTapsSurviveAReSearch() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,'1970-01-01','closed')")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(?)", arguments: [id])
            let a = RelatedLinks.Found(kind: .web, title: "A", why: "w", url: "https://a.com/", site: "a.com")
            let b = RelatedLinks.Found(kind: .web, title: "B", why: "w", url: "https://b.com/", site: "b.com")
            let c = RelatedLinks.Found(kind: .web, title: "C", why: "w", url: "https://c.com/", site: "c.com")
            let aAgain = RelatedLinks.Found(kind: .web, title: "A", why: "w", url: "https://www.a.com/#top", site: "a.com")
            try RelatedLinks.save(db, conversationID: id, links: [a, b], fingerprint: "one", now: 1)
            let shown = try RelatedLinks.links(db, conversationID: id)
            try RelatedLinks.recordShown(db, links: shown)
            try RelatedLinks.recordTap(db, id: shown[0].id, now: 5)
            try RelatedLinks.recordTap(db, id: shown[1].id, now: 6)
            try RelatedLinks.save(db, conversationID: id, links: [c, aAgain], fingerprint: "two", now: 7)
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT taps FROM recap_link WHERE conversation_id=? ORDER BY position", arguments: [id]), [0, 1])
            let state = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT taps,last_tap_at,views FROM recap_link_state WHERE conversation_id=?", arguments: [id]))
            XCTAssertEqual(state["taps"] as Int, 2)
            XCTAssertEqual(state["last_tap_at"] as Int64?, 6)
            XCTAssertEqual(state["views"] as Int, 1)
        }
    }

    /// REL2: the request reads where it happened and who was there; the calendar event only while Use Calendar is on.
    func testContextLineNamesPlacePeopleAndCalendarOnlyWhenOn() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(7,'Clay Studio',0,0,0)")
            try db.execute(sql: "INSERT INTO calendar_event(id,event_id,occurrence,title,start_time,end_time,attendees,location) VALUES(3,'e',0,'Pottery class',1,2,'[]','Main hall')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,place_id,calendar_event_id) VALUES(1,1,2,'2026-12-07','closed',7,3)")
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(40,'Dan')")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,40,1)")
            XCTAssertEqual(try RelatedLinks.contextLine(db, conversationID: 1), "at Clay Studio; with Dan")
            try AccountSettings.set(db, value: true, forKey: CalendarPreferences.enabledKey)
            XCTAssertEqual(try RelatedLinks.contextLine(db, conversationID: 1), "at Clay Studio; calendar \"Pottery class\" at Main hall; with Dan")
        }
    }

    func testEditedSectionsReplaceItemsAndForgetClearsLinks() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)",
                           arguments: [#"{"title":"Deck","gist":"Boards","summary_sections":[{"heading":"Decking","body":"Trex Transcend Lineage"}]}"#])
            let text = try XCTUnwrap(RelatedLinks.recapText(db, conversationID: 1))
            XCTAssertTrue(text.contains("Decking: Trex Transcend Lineage"))
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(1)")
            try RelatedLinks.save(db, conversationID: 1, links: [.init(kind: .web, title: "A", why: "w", url: "https://a.com/", site: "a.com")], fingerprint: "f", now: 1)
            try RelatedLinks.forget(db, conversationID: 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recap_link"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recap_link_state"), 0)
        }
    }

    func testDaySummaryGathersItsRecapsLinksOnce() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            let utc = TimeZone(identifier: "UTC")!
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,10,20,'1970-01-01','closed'),(2,30,40,'1970-01-01','closed'),(3,90000000,90000010,'1970-01-02','closed')")
            for id in [1, 2, 3] { try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(?)", arguments: [id]) }
            func link(_ title: String, _ url: String) -> RelatedLinks.Found { .init(kind: .web, title: title, why: "w", url: url, site: "s") }
            try RelatedLinks.save(db, conversationID: 2, links: [link("B", "https://b.com/"), link("A again", "https://www.a.com/")], fingerprint: "f", now: 1)
            try RelatedLinks.save(db, conversationID: 1, links: [link("A", "https://a.com/")], fingerprint: "f", now: 1)
            try RelatedLinks.save(db, conversationID: 3, links: [link("Other day", "https://c.com/")], fingerprint: "f", now: 1)
            let day = try XCTUnwrap(try String.fetchOne(db, sql: "SELECT ?", arguments: [DayLine.dayKey(for: Date(timeIntervalSince1970: 0.01), timeZone: utc)]))
            XCTAssertEqual(try RelatedLinks.links(db, day: day, timeZone: utc).map(\.title), ["A", "B"])
            // The day shows a.com once; Not Relevant there hides both recaps' copies.
            try RelatedLinks.dismiss(db, day: day, url: URL(string: "https://a.com/")!, timeZone: utc)
            XCTAssertEqual(try RelatedLinks.links(db, day: day, timeZone: utc).map(\.title), ["B"])
        }
    }

    // MARK: CTX2

    func testAnchorsMapBackToItemsAndAnUnknownIDStaysInRelated() throws {
        let root = try reply("""
            {"kind":"web","title":"Apple Developer System Status","why":"Check whether TestFlight is up","url":"https://developer.apple.com/system-status/","maps_query":"","anchor":"i2","detail":true},
            {"kind":"web","title":"TestFlight","why":"How invites work","url":"https://developer.apple.com/testflight/","maps_query":"","anchor":"i9","detail":true},
            {"kind":"web","title":"Trex","why":"The boards","url":"https://trex.com/","maps_query":"","anchor":"","detail":false}
            """, results: ["https://developer.apple.com/system-status/", "https://developer.apple.com/testflight/", "https://trex.com/"])
        let found = try XCTUnwrap(RelatedLinks.parse(root, anchors: ["i1": "uid-a", "i2": "uid-b"]))
        XCTAssertEqual(found.map(\.anchor), ["uid-b", nil, nil])
        XCTAssertEqual(found.map(\.detail), [true, false, false], "detail only means something at a point")
        // A reply in the REL1 shape, with no anchor at all, still parses into Related.
        let old = try reply(#"{"kind":"web","title":"Trex","why":"w","url":"https://trex.com/","maps_query":""}"#, results: ["https://trex.com/"])
        XCTAssertEqual(try XCTUnwrap(RelatedLinks.parse(old, anchors: ["i1": "uid-a"])).map(\.anchor), [nil])
    }

    func testEachPageShowsOnceInlineUnderAVisibleItemElseInRelated() {
        func link(_ id: Int64, _ url: String, anchor: String?) -> RelatedLinks.Link {
            .init(id: id, kind: .web, title: "\(id)", why: "w", url: URL(string: url)!, site: "s", anchor: anchor)
        }
        let status = link(1, "https://developer.apple.com/system-status/", anchor: "uid-b")
        let gone = link(2, "https://b.com/", anchor: "uid-removed")
        let general = link(3, "https://c.com/", anchor: nil)
        let sameAsGeneral = link(4, "https://www.c.com/", anchor: "uid-b")
        let placement = RelatedLinks.placement([status, gone, general, sameAsGeneral], visibleItems: ["uid-a", "uid-b"])
        XCTAssertEqual(placement.inline, ["uid-b": [status, sameAsGeneral]])
        XCTAssertEqual(placement.related, [gone], "an item edited away or dropped sends its link to Related; c.com already shows inline")
        XCTAssertEqual(RelatedLinks.placement([status], visibleItems: []).related, [status], "edited sections have no items to anchor to")
    }

    func testOutlineGivesItemsRequestIDsWhileTheFingerprintTextStaysAsBefore() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)",
                           arguments: [#"{"title":"Build day","gist":"TestFlight was down"}"#])
            for (uid, text, state) in [("uid-a", "TestFlight was down", "none"), ("uid-x", "Dropped point", "dropped"), ("uid-b", "Resend the invite", "none")] {
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES(?,1,1,'fact',?,'high',?)", arguments: [uid, text, state])
            }
            let outline = try XCTUnwrap(RelatedLinks.outline(db, conversationID: 1))
            XCTAssertTrue(outline.text.contains("[i1] TestFlight was down"), outline.text)
            XCTAssertTrue(outline.text.contains("[i2] Resend the invite"), outline.text)
            XCTAssertFalse(outline.text.contains("Dropped point"))
            XCTAssertEqual(outline.anchors, ["i1": "uid-a", "i2": "uid-b"])
            // recapText keeps its format and only decides whether there is anything to search.
            XCTAssertEqual(try RelatedLinks.recapText(db, conversationID: 1), "Title: Build day\nSummary: TestFlight was down\n- TestFlight was down\n- Resend the invite")
        }
    }

    /// Edits, dropped items, Claude edits and restored versions do not trigger a new search. Redo does.
    func testOnlyARecapWriteIsDueForASearch() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)", arguments: [#"{"title":"Deck","gist":"Trex boards"}"#])
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('u1',1,1,'fact','Buy Trex Transcend','high')")
            XCTAssertEqual(try RelatedLinks.searchDue(db, conversationID: 1), "recap-run:1", "a new recap is searched")
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(1)")
            try RelatedLinks.save(db, conversationID: 1, links: [], fingerprint: "recap-run:1", now: 1)
            XCTAssertNil(try RelatedLinks.searchDue(db, conversationID: 1))
            // Owner edits of the title and an item, and a dropped item.
            try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.title','Deck stairs') WHERE scope='conversation'")
            try db.execute(sql: "UPDATE item SET text='Buy Trex Enhance' WHERE uid='u1'")
            XCTAssertNil(try RelatedLinks.searchDue(db, conversationID: 1), "an edit")
            try db.execute(sql: "UPDATE item SET owner_state='dropped' WHERE uid='u1'")
            XCTAssertNil(try RelatedLinks.searchDue(db, conversationID: 1), "a dropped item")
            // A Claude edit stamps the recap with a journal run; it is still the same recap.
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(2,'journal_replay','1',0,'journal','Claude',1,1,'journal',2)")
            try db.execute(sql: "UPDATE summary SET run_id=2 WHERE scope='conversation'")
            XCTAssertNil(try RelatedLinks.searchDue(db, conversationID: 1), "a Claude edit")
            // A Redo writes the recap again.
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(3,'extract','1',0,'journal','test',1,1,'journal',3)")
            try db.execute(sql: "UPDATE summary SET run_id=3 WHERE scope='conversation'")
            XCTAssertEqual(try RelatedLinks.searchDue(db, conversationID: 1), "recap-run:3", "a Redo is searched")
        }
    }

    /// Upgrading the fingerprint does not re-search recaps with previously saved links.
    func testLinksSavedUnderTheOldFingerprintAreKeptWithoutASearch() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(7,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,7)", arguments: [#"{"title":"Deck","gist":"Boards"}"#])
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(1)")
            let legacy = RefreshInputs.hash("claude-opus-5-5\nTitle: Deck\nSummary: Boards")
            try RelatedLinks.save(db, conversationID: 1, links: [.init(kind: .web, title: "Trex", why: "w", url: "https://trex.com/", site: "trex.com")], fingerprint: legacy, now: 1)
            XCTAssertNil(try RelatedLinks.searchDue(db, conversationID: 1))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT fingerprint FROM recap_link_state WHERE conversation_id=1"), "recap-run:7", "re-keyed in place")
            XCTAssertEqual(try RelatedLinks.links(db, conversationID: 1).map(\.title), ["Trex"], "the links stay")
        }
    }

    func testRedoAfterLegacyLinksDoesNotAdoptThoseLinks() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(7,'extract','1',0,'journal','test',1,1,'journal',2)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,7)", arguments: [#"{"title":"Redone deck","gist":"New boards"}"#])
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(1)")
            let legacy = RefreshInputs.hash("claude-opus-5-5\nTitle: Deck\nSummary: Old boards")
            try RelatedLinks.save(db, conversationID: 1, links: [.init(kind: .web, title: "Old", why: "w", url: "https://old.example/", site: "old.example")], fingerprint: legacy, now: 1)
            XCTAssertEqual(try RelatedLinks.searchDue(db, conversationID: 1), "recap-run:7", "the newer extraction is a Redo, not the owner of legacy links")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT fingerprint FROM recap_link_state WHERE conversation_id=1"), legacy, "stale links are not marked current")
        }
    }

    func testFailedRedoSearchDoesNotMakeLegacyLinksCurrent() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(7,'extract','1',0,'journal','test',1,1,'journal',2)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,7)", arguments: [#"{"title":"Redone deck","gist":"New boards"}"#])
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(1)")
            let legacy = RefreshInputs.hash("claude-opus-5-5\nTitle: Deck\nSummary: Old boards")
            try RelatedLinks.save(db, conversationID: 1, links: [.init(kind: .web, title: "Old", why: "w", url: "https://old.example/", site: "old.example")], fingerprint: legacy, now: 1)
            XCTAssertEqual(try RelatedLinks.searchDue(db, conversationID: 1), "recap-run:7")

            // A failed Redo search records its attempt before sending, but saves no replacement links.
            try db.execute(sql: "UPDATE recap_link_state SET attempt_fingerprint='recap-run:7',attempted_at=3,attempts=1 WHERE conversation_id=1")
            XCTAssertEqual(try RelatedLinks.searchDue(db, conversationID: 1), "recap-run:7", "the legacy links remain stale after a failed Redo search")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT fingerprint FROM recap_link_state WHERE conversation_id=1"), legacy)
        }
    }

    func testRecapEditKeepsExtractionSearchIdentity() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(7,'extract','1',0,'journal','test',1,1,'journal',2)")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(8,'journal_replay','1',0,'journal','Claude',1,1,'journal',3)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,8)", arguments: [#"{"title":"Renamed deck","gist":"New boards"}"#])

            XCTAssertEqual(try RelatedLinks.searchKey(db, conversationID: 1), "recap-run:7", "an edit during a search keeps the extraction captured by the request")
        }
    }

    func testUnappliedExtractionDoesNotReplaceEditedRecapSearchIdentity() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at) VALUES(7,'extract','1',0,'journal','test',1,1,'journal',1,2)")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(8,'journal_replay','1',0,'journal','Claude',1,1,'journal',3)")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at) VALUES(9,'extract','1',0,'journal','obsolete',1,1,'journal',0,4)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,8)", arguments: [#"{"title":"Renamed deck","gist":"New boards"}"#])

            XCTAssertEqual(try RelatedLinks.searchKey(db, conversationID: 1), "recap-run:7",
                           "retiring an obsolete response must not invalidate links for the recap on screen")
        }
    }

    /// A model setting change or edit does not re-search an existing recap. Redo searches with the model selected at the time.
    func testASettingsModelChangeOrAnEditSendsNoSearchAndARedoDoes() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database)
        defaults.set("claude-opus-5-5", forKey: AIPreferences.Use.links.key)
        let start: Int64 = 1_794_405_720_000
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,?,?,'2026-11-11','closed')", arguments: [start, start + 60_000])
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)", arguments: [#"{"title":"Deck","gist":"Trex boards from the yard"}"#])
        }
        let none = ClaudeProviderTests.response("end_turn", content: [["type": "text", "text": "Nothing to add."]])
        let http = AskFakeHTTP([none, none])
        let service = RelatedLinksService(database: database, defaults: defaults, keys: ClaudeFixtureKeys(), http: http, now: { start + 3_600_000 })
        await service.refreshPending()
        let afterNew = await http.count()
        XCTAssertEqual(afterNew, 1, "the new recap is searched once")
        defaults.set("claude-sonnet-5-5", forKey: AIPreferences.Use.links.key)
        await service.refreshPending()
        try await database.queue.write { try $0.execute(sql: "UPDATE summary SET body=json_set(body,'$.title','Deck stairs') WHERE scope='conversation'") }
        await service.refreshPending()
        let afterChanges = await http.count()
        XCTAssertEqual(afterChanges, 1, "a Settings model change and an edit search nothing")
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(2,'extract','1',0,'journal','test',1,1,'journal',2)")
            try db.execute(sql: "UPDATE summary SET run_id=2 WHERE scope='conversation'")
        }
        await service.refreshPending()
        let requests = await http.all()
        XCTAssertEqual(requests.count, 2, "a Redo is searched")
        let body = try XCTUnwrap(requests.last?.httpBody)
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(sent["model"] as? String, "claude-sonnet-5-5", "under the model selected when it runs")
    }

    func testDefaultRelatedLinksUseTheProviderWithAnAccount() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database), keys = OpenAIFixtureKeys()
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai).add(name: "Fixture", key: "fixture", status: .working)
        AIPreferences.setFirstRecapModel("gpt-6.2-sol", defaults: defaults)
        let start: Int64 = 1_794_405_720_000
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,?,?,'2026-11-11','closed')", arguments: [start, start + 60_000])
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)", arguments: [#"{"title":"Deck","gist":"Plans for the library deck"}"#])
        }
        let http = AskFakeHTTP([AskToolFixture.response(text: "Nothing to add.")])
        let service = RelatedLinksService(database: database, defaults: defaults, keys: keys, http: http, now: { start + 3_600_000 })
        await service.refreshPending()
        let requests = await http.all()
        XCTAssertEqual(requests.map { $0.url?.host }, ["api.openai.com"])
    }

    func testRedoAfterExhaustedLegacyAttemptsGetsAFreshAllowance() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database)
        defaults.set("claude-opus-5-5", forKey: AIPreferences.Use.links.key)
        let stamp: Int64 = 1_794_405_720_000
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(7,'extract','1',0,'journal','test',1,1,'journal',2)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,7)", arguments: [#"{"title":"Redone deck","gist":"New boards"}"#])
            let legacy = RefreshInputs.hash("claude-opus-5-5\nTitle: Deck\nSummary: Old boards")
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id,attempt_fingerprint,attempts,attempted_at) VALUES(1,?,?,1)",
                           arguments: [legacy, ProcessingQueue.maxAttempts])
        }
        let none = ClaudeProviderTests.response("end_turn", content: [["type": "text", "text": "Nothing to add."]])
        let http = AskFakeHTTP([none])
        let service = RelatedLinksService(database: database, defaults: defaults, keys: ClaudeFixtureKeys(), http: http, now: { stamp })

        let refreshed = try await service.refresh(conversationID: 1)
        XCTAssertTrue(refreshed, "a Redo must not inherit exhausted legacy attempts")
        let requestCount = await http.count()
        XCTAssertEqual(requestCount, 1)
        try await database.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT attempt_fingerprint FROM recap_link_state WHERE conversation_id=1"), "recap-run:7")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT attempts FROM recap_link_state WHERE conversation_id=1"), 0,
                           "a successful search resets the retry allowance")
        }
    }

    func testSavedAnchorsComeBackAndTheRequestVersionIsRecorded() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'1970-01-01','closed')")
            try db.execute(sql: "INSERT INTO recap_link_state(conversation_id) VALUES(1)")
            let anchored = RelatedLinks.Found(kind: .web, title: "Status", why: "w", url: "https://a.com/", site: "a.com", anchor: "uid-a", detail: true)
            let general = RelatedLinks.Found(kind: .web, title: "Guide", why: "w", url: "https://b.com/", site: "b.com")
            try RelatedLinks.save(db, conversationID: 1, links: [anchored, general], fingerprint: "f", now: 1)
            let links = try RelatedLinks.links(db, conversationID: 1)
            XCTAssertEqual(links.map(\.anchor), ["uid-a", nil])
            XCTAssertEqual(links.map(\.detail), [true, false])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT prompt_version FROM recap_link_state WHERE conversation_id=1"), RelatedLinks.promptVersion)
            // Not Relevant on the inline row hides the link like any other.
            try RelatedLinks.dismiss(db, id: links[0].id)
            XCTAssertEqual(try RelatedLinks.links(db, conversationID: 1).map(\.title), ["Guide"])
        }
    }

    func testRequestSendsRecapOnlyWithSearchAndSaveTools() throws {
        let body = try RelatedLinks.body(model: "claude-opus-5-5", effort: .medium, recap: "Title: Deck plans", timeZone: TimeZone(identifier: "America/New_York")!)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let tools = try XCTUnwrap(root["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["web_search", "save_links"])
        XCTAssertEqual((root["messages"] as? [[String: Any]])?.first?["content"] as? String, "Title: Deck plans")
    }

    /// Related Links accepts a ChatGPT pick and saves only pages returned by its search.
    func testChatGPTCanFindLinksAndOnlySourcedPagesAreKept() throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database)
        XCTAssertTrue(AIPreferences.setModel("gpt-6.2-sol", for: .links, defaults: defaults))
        XCTAssertEqual(AIPreferences.model(for: .links, defaults), "gpt-6.2-sol")

        let body = try RelatedLinks.openAIBody(model: "gpt-6.2-sol", effort: .low, recap: "Title: Deck plans", timeZone: TimeZone(identifier: "America/New_York")!)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let tools = try XCTUnwrap(root["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["type"] as? String }, ["web_search", "function"])
        XCTAssertEqual(tools.last?["name"] as? String, "save_links")
        XCTAssertEqual((root["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual(root["include"] as? [String], ["web_search_call.action.sources"])

        let links: [String: Any] = ["links": [
            ["kind": "web", "title": "Trex decking", "why": "The boards they picked", "url": "https://www.trex.com/products/",
             "maps_query": "", "anchor": "", "detail": false],
            ["kind": "web", "title": "Made up", "why": "Never searched", "url": "https://invented.example/page",
             "maps_query": "", "anchor": "", "detail": false],
        ]]
        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: links), as: UTF8.self)
        let reply: [String: Any] = ["status": "completed", "output": [
            ["type": "web_search_call", "status": "completed", "action": ["type": "search", "sources": [["type": "url", "url": "https://www.trex.com/products/"]]]],
            ["type": "function_call", "call_id": "c1", "name": "save_links", "arguments": arguments],
        ]]
        let json = try JSONDecoder().decode(ProviderJSON.self, from: JSONSerialization.data(withJSONObject: reply))
        let found = try XCTUnwrap(RelatedLinks.parseOpenAI(json))
        XCTAssertEqual(found.map(\.title), ["Trex decking"], "a page the search did not return is dropped")
        let unfinished = try JSONDecoder().decode(ProviderJSON.self, from: JSONSerialization.data(withJSONObject: ["status": "incomplete", "output": []] as [String: Any]))
        XCTAssertNil(RelatedLinks.parseOpenAI(unfinished))
    }

    /// Catches: an Other Uses effort pick not reaching the step, or the default changing what a step used before.
    func testEachUseHasItsOwnEffortAndTheDefaultIsUnchanged() throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database)
        defaults.set("claude-sonnet-5-5", forKey: AIPreferences.Use.links.key)
        XCTAssertEqual(AIPreferences.effort(for: .links, defaults), AIPreferences.effort(for: "claude-sonnet-5-5", defaults),
                       "nothing picked keeps the Improve With effort")
        XCTAssertNil(AIPreferences.effortChoice(.people, defaults), "People keeps its own Medium and Low passes")
        XCTAssertTrue(AIPreferences.setEffort(.high, for: .links, defaults: defaults))
        XCTAssertEqual(AIPreferences.effort(for: .links, defaults), .high)
        XCTAssertTrue(AIPreferences.setEffort(.low, for: .summaries, defaults: defaults))
        XCTAssertEqual(ConversationBuilder.JobSettings.forUse(.summaries, defaults: defaults).effort, ProcessingEffort.low.rawValue)
    }
}

import XCTest
import GRDB
@testable import Recap

@MainActor final class FakeClaudeExternal: ClaudeExternalDestination {
    var events: [String:String] = [:]
    var reminders: [String:String] = [:]
    var removed: [String] = []
    var denied = false
    var eventRequests = 0
    var eventCreates = 0
    var interruptAfterEventSave = false
    var beforeReminderRequest: (() async throws -> Void)?
    var failRemoval = false
    var reminderRequests = 0
    var lastDue: Date?
    var lastNotes: String?
    func requestReminders() async throws -> Bool { reminderRequests += 1; try await beforeReminderRequest?(); return !denied }
    func reminderLists() -> [ReminderList] { [ReminderList(id:"list-1",title:"Tasks")] }
    func saveReminder(title: String, listID: String, url: URL) throws -> String { try saveReminder(title:title,listID:listID,url:url,due:nil,notes:nil) }
    func saveReminder(title: String, listID: String, url: URL, due: Date?, notes: String?) throws -> String {
        let key = url.absoluteString; reminders[key] = title; lastDue = due; lastNotes = notes; return key
    }
    func ensureClaudeEvent(key: String, payload: ClaudeFeedPayload) async throws -> String {
        eventRequests += 1
        if denied { throw ClaudeFeedRejection(reason:"Calendar access was not allowed.") }
        if events[key] == nil { eventCreates += 1 }
        events[key] = payload.title; lastNotes = payload.notes
        if interruptAfterEventSave { throw URLError(.networkConnectionLost) }
        return key
    }
    func removeClaudeObject(kind: String, id: String) throws { if failRemoval { throw URLError(.cannotWriteToFile) }; removed.append(id); events[id] = nil; reminders[id] = nil }
}

final class ClaudeEditsTests: XCTestCase {
    @MainActor final class Fixture {
        let local: ImportFixture
        let wire = FakeClaudeFeed()
        let phone = FakeClaudeExternal()
        let applier: ClaudeFeedApplier
        let client: ClaudeFeedClient
        let session = AccountSession(token:"fixture",accountID:"mcp4",appleUser:"fixture",created:false)
        var cid: Int64 = 0
        init(retainDeleteAudio: Bool = false, refuseDelete: ForgetError? = nil, changed: @escaping () async -> Void = {}) throws {
            local = try ImportFixture()
            let local = local
            applier = ClaudeFeedApplier(repository:local.repository,now:{ local.now },external:phone,reminderList:{ "list-1" },deleteConversation:Self.deleter(local:local,refuse:refuseDelete,retain:retainDeleteAudio))
            client = ClaudeFeedClient(transport:wire,applier:applier,changed:changed)
        }
        static func deleter(local: ImportFixture, refuse: ForgetError?, retain: Bool) -> ((Int64, @escaping (Database) throws -> Void) async throws -> Void)? {
            if let refuse { return { _, _ in throw refuse } }
            guard retain else { return nil }
            return { id, receipt in
                try await local.storage.database.queue.write { db in
                    let importID = try Int64.fetchOne(db,sql:"SELECT import_id FROM conversation WHERE id=?",arguments:[id])!
                    try ClaudeFeedApplier.removeImportRecapRows(db,repository:local.repository,importID:importID)
                    try local.repository.deleteImportRows(id:importID,in:db,journal:true)
                    try db.execute(sql:"DELETE FROM outside_import WHERE id=?",arguments:[importID])
                    try receipt(db)
                }
            }
        }
        func seed() async throws {
            wire.items = [ClaudeFeedTests.item(1,"save_to_recap")]
            await client.bind(session)
            let success = await client.refresh(); XCTAssertTrue(success)
            cid = try local.scalar("SELECT id FROM conversation LIMIT 1")
            let conversationID = cid
            try await local.storage.database.queue.write { db in
                try db.execute(sql:"INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES('follow-1',?,(SELECT id FROM run LIMIT 1),'promise','Bring forms','high','confirmed')",arguments:[conversationID])
                let id = db.lastInsertedRowID
                try db.execute(sql:"INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) SELECT ?,id,CAST(start_time*1000 AS INTEGER),CAST(end_time*1000 AS INTEGER),'Bring forms' FROM segment LIMIT 1",arguments:[id])
                try db.execute(sql:"INSERT INTO thread(id,title,owner_named) VALUES(99,'Replacement topic',1)")
                try db.execute(sql:"UPDATE transcript_chunk SET text='Alex: Bring the garden forms.'")
            }
        }
        func payload() -> ClaudeFeedPayload { ClaudeFeedPayload(by:"Claude",conversation_id:String(cid)) }
        func rows(_ sql: String) throws -> [Row] { try local.storage.database.queue.read { try Row.fetchAll($0,sql:sql) } }
        func scalar(_ sql: String) throws -> Int64 { try local.scalar(sql) }
        func deliver(_ kind: String, _ p: ClaudeFeedPayload, id: Int64 = 10) async -> Bool {
            wire.items = [ClaudeFeedItem(id:id,kind:kind,payload:p)]; return await client.refresh()
        }
    }
    @MainActor func testConcurrentUndoRunsOnceAndSecondUndoIsANoOp() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload()
        p.title="Garden"; p.start="2026-12-01T15:00:00.000Z"; p.end="2026-12-01T16:00:00.000Z"
        do { let applied = await f.deliver("create_event",p); XCTAssertTrue(applied) }
        let activity = try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        async let first: Void = f.applier.undo(activity,account:f.session.accountID)
        async let second: Void = f.applier.undo(activity,account:f.session.accountID)
        _ = try await (first,second)
        try await f.applier.undo(activity,account:f.session.accountID)
        XCTAssertEqual(f.phone.removed.count,1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE uid='claude:mcp4:10:undo'"),1)
    }
    @MainActor func testUndoDatabaseFailureKeepsExternalObjectAndCanRetry() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload()
        p.title="Garden"; p.start="2026-12-01T15:00:00.000Z"; p.end="2026-12-01T16:00:00.000Z"
        do { let applied = await f.deliver("create_event",p); XCTAssertTrue(applied) }
        let activity = try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"CREATE TRIGGER fail_undo BEFORE UPDATE OF undone ON claude_feed_application BEGIN SELECT RAISE(ABORT,'injected undo failure'); END")
        }
        do { try await f.applier.undo(activity,account:f.session.accountID); XCTFail("Expected database failure") } catch { }
        XCTAssertEqual(f.phone.events.count,1); XCTAssertTrue(f.phone.removed.isEmpty)
        XCTAssertEqual(try f.scalar("SELECT undone FROM claude_feed_application WHERE change_id=10"),0)
        try await f.local.storage.database.queue.write { try $0.execute(sql:"DROP TRIGGER fail_undo") }
        try await f.applier.undo(activity,account:f.session.accountID)
        XCTAssertTrue(f.phone.events.isEmpty)
    }
    @MainActor func testUndoExternalFailureCanRetryAfterReopeningApplier() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload()
        p.title="Buy plants"
        do { let applied = await f.deliver("create_reminder",p); XCTAssertTrue(applied) }
        let activity = try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        f.phone.failRemoval = true
        do { try await f.applier.undo(activity,account:f.session.accountID); XCTFail("Expected external failure") } catch { }
        XCTAssertEqual(try f.scalar("SELECT undone FROM claude_feed_application WHERE change_id=10"),1)
        XCTAssertFalse(try XCTUnwrap(f.applier.store.activity(account:f.session.accountID).first { $0.id == 10 }).undone)
        f.phone.failRemoval = false
        let reopened = ClaudeFeedApplier(repository:f.local.repository,external:f.phone)
        try await reopened.undo(activity,account:f.session.accountID)
        XCTAssertTrue(f.phone.reminders.isEmpty)
        XCTAssertEqual(f.phone.removed.count,1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE uid='claude:mcp4:10:undo'"),1)
    }
    @MainActor func testUndoRecapPreservesOwnerFieldsAndRestoresOnlyUnchangedClaudeFields() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload()
        let original = try f.rows("SELECT body FROM summary WHERE scope='conversation'")[0]["body"] as String
        p.changes=["title":.string("Claude title"),"gist":.string("Claude gist")]
        do { let applied = await f.deliver("update_recap",p); XCTAssertTrue(applied) }
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"UPDATE summary SET body=json_set(body,'$.title','Owner title','$.extra','Owner extra') WHERE scope='conversation'")
        }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        let body = try JSONDecoder().decode([String:ClaudeJSON].self,from:Data((try f.rows("SELECT body FROM summary WHERE scope='conversation'")[0]["body"] as String).utf8))
        XCTAssertEqual(body["title"],.string("Owner title")); XCTAssertEqual(body["extra"],.string("Owner extra"))
        XCTAssertEqual(body["gist"],try JSONDecoder().decode([String:ClaudeJSON].self,from:Data(original.utf8))["gist"])
    }
    @MainActor func testUndoFollowUpPreservesLaterOwnerTextAndUnpatchedDueDate() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload()
        p.id="follow-1"; p.changes=["text":.string("Claude text"),"owner":.string("Me")]
        do { let applied = await f.deliver("update_follow_up",p); XCTAssertTrue(applied) }
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE item SET text='Owner text',due_date='2027-01-01' WHERE uid='follow-1'") }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        let row=try XCTUnwrap(f.rows("SELECT * FROM item WHERE uid='follow-1'").first)
        XCTAssertEqual(row["text"] as String,"Owner text"); XCTAssertEqual(row["due_date"] as String,"2027-01-01")
        XCTAssertNil(row["follow_up_owner"] as String?)
        XCTAssertEqual(row["owner_state"] as String,"edited","The owner’s preserved text must stay owner-owned")
    }
    @MainActor func testUndoPersonPreservesOwnerNameAndRestoresAliases() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload()
        let before=try XCTUnwrap(f.rows("SELECT * FROM person WHERE id=1").first)
        p.id="1"; p.changes=["name":.string("Claude name"),"aliases":.array([.string("Claude alias")])]
        do { let applied = await f.deliver("update_person",p); XCTAssertTrue(applied) }
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE person SET name='Owner name' WHERE id=1") }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        let after=try XCTUnwrap(f.rows("SELECT * FROM person WHERE id=1").first)
        XCTAssertEqual(after["name"] as String,"Owner name"); XCTAssertEqual(after["aliases"] as DatabaseValue,before["aliases"] as DatabaseValue)
    }
    @MainActor func testUndoTranscriptPreservesOwnerCorrectionAndDoesNotResurrectDeletedLine() async throws {
        let f = try Fixture(); try await f.seed(); var p = f.payload(); p.idx=0; p.text="Claude correction"
        do { let applied = await f.deliver("fix_transcript",p); XCTAssertTrue(applied) }
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE transcript_chunk SET text='Owner correction'") }
        let activity=try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        try await f.applier.undo(activity,account:f.session.accountID)
        XCTAssertEqual(try f.rows("SELECT text FROM transcript_chunk").first?["text"] as String?,"Owner correction")
        do { let applied = await f.deliver("fix_transcript",p,id:20); XCTAssertTrue(applied) }
        try await f.local.storage.database.queue.write { try $0.execute(sql:"DELETE FROM transcript_chunk") }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 20 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk"),0)
    }
    @MainActor func testUndoCreatedNotePreservesLaterOwnerEditAndTopicsKeepLaterLinks() async throws {
        let f = try Fixture(); try await f.seed(); var p=f.payload(); p.text="Claude note"
        do { let applied = await f.deliver("add_note",p); XCTAssertTrue(applied) }
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE item SET text='Owner note' WHERE uid LIKE 'mcp-note:%'") }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Owner note'"),1)
        p.topic_ids=["99"]; do { let applied = await f.deliver("set_topics",p,id:20); XCTAssertTrue(applied) }
        let cid=f.cid
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"INSERT INTO thread(id,title,owner_named) VALUES(100,'Owner topic',1)")
            try db.execute(sql:"INSERT INTO conversation_thread(conversation_id,thread_id,run_id) SELECT ?,100,id FROM run LIMIT 1",arguments:[cid])
            try db.execute(sql:"UPDATE item SET thread_id=100 WHERE uid='follow-1'")
        }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 20 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation_thread WHERE thread_id=100"),1)
        XCTAssertEqual(try f.scalar("SELECT thread_id FROM item WHERE uid='follow-1'"),100)
    }
    @MainActor func testUndoReminderPreservesLaterOwnerEditToCreatedFollowUp() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload(); p.title="Claude reminder"
        let applied=await f.deliver("create_reminder",p); XCTAssertTrue(applied)
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE item SET text='Owner reminder' WHERE uid LIKE 'mcp-reminder:%'") }
        do {
            try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
            XCTFail("An entirely guarded Undo must be rejected")
        } catch let rejection as ClaudeFeedRejection {
            XCTAssertEqual(rejection.reason,"You changed this after Claude did, so Recap left it as you made it.")
        }
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Owner reminder'"),1)
        XCTAssertEqual(try f.scalar("SELECT undone FROM claude_feed_application WHERE change_id=10"),0)
        XCTAssertFalse(f.phone.reminders.isEmpty)
    }
    @MainActor func testDeleteUndoPreservesNewerSharedPersonAndTopicEdits() async throws {
        let f=try Fixture(retainDeleteAudio:true); try await f.seed()
        let sharedID=try f.scalar("SELECT person_id FROM conversation_person LIMIT 1")
        let audio=f.local.storage.root.appendingPathComponent("retained.wav")
        try FileManager.default.copyItem(at:f.local.source(),to:audio)
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE segment SET audio_path='retained.wav'") }
        let applied=await f.deliver("delete_conversation",f.payload()); XCTAssertTrue(applied)
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"UPDATE person SET name='Owner renamed person' WHERE id=?",arguments:[sharedID])
            try db.execute(sql:"UPDATE thread SET title='Owner renamed topic' WHERE id!=99")
        }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows("SELECT name FROM person WHERE id=\(sharedID)").first?["name"] as String?,"Owner renamed person")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM thread WHERE title='Owner renamed topic'"),1)
    }
    @MainActor func testLegacyUndoSnapshotPreservesLaterOwnerEdit() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload()
        let legacy = try await f.local.storage.database.queue.write { db -> String in
            var undo=ClaudeEditUndo()
            try undo.save(db,table:"person",filter:"id=?",values:[.number(1)])
            return String(decoding:try JSONEncoder().encode(undo),as:UTF8.self)
        }
        p.id="1"; p.changes=["name":.string("Claude name"),"aliases":.array([.string("Claude alias")])]
        let applied=await f.deliver("update_person",p); XCTAssertTrue(applied)
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"UPDATE claude_feed_application SET undo_json=? WHERE change_id=10",arguments:[legacy])
            try db.execute(sql:"UPDATE person SET name='Owner name' WHERE id=1")
        }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows("SELECT name FROM person WHERE id=1").first?["name"] as String?,"Owner name")
    }
    @MainActor func testUndoReminderPreservesOwnerEditWhilePermissionRequestIsPending() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload(); p.title="Claude reminder"
        f.phone.beforeReminderRequest = {
            try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE item SET text='Owner edited during permission' WHERE uid LIKE 'mcp-reminder:%'") }
        }
        let applied=await f.deliver("create_reminder",p); XCTAssertTrue(applied)
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Owner edited during permission'"),1)
    }
    @MainActor func testUndoNewRecapKeepsOwnerTitleAndRemovesUnchangedClaudeGist() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload()
        try await f.local.storage.database.queue.write { try $0.execute(sql:"DELETE FROM summary WHERE scope='conversation'") }
        p.changes=["title":.string("Claude title"),"gist":.string("Claude gist")]
        let applied=await f.deliver("update_recap",p); XCTAssertTrue(applied)
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE summary SET body=json_set(body,'$.title','Owner title') WHERE scope='conversation'") }
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        let body=try JSONDecoder().decode([String:ClaudeJSON].self,from:Data((try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation'").first?["body"] as String?)).utf8))
        XCTAssertEqual(body["title"],.string("Owner title")); XCTAssertNil(body["gist"])
    }
    @MainActor func testReminderDenialPreservesOwnerEditMadeDuringPermissionRequest() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload(); p.title="Claude reminder"
        f.phone.denied=true
        f.phone.beforeReminderRequest = {
            try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE item SET text='Owner retained after denial' WHERE uid LIKE 'mcp-reminder:%'") }
        }
        let applied=await f.deliver("create_reminder",p); XCTAssertTrue(applied)
        XCTAssertEqual(f.wire.acks.last?.1,"rejected")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Owner retained after denial'"),1)
    }
    @MainActor func testLegacyCreationWithoutAfterValuesRefusesToDeleteOwnerData() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload(); p.text="Claude note"
        let legacy = try await f.local.storage.database.queue.write { db -> String in
            var undo=ClaudeEditUndo()
            try undo.save(db,table:"item",filter:"uid=?",values:[.string("mcp-note:claude:mcp4:10")])
            return String(decoding:try JSONEncoder().encode(undo),as:UTF8.self)
        }
        let applied=await f.deliver("add_note",p); XCTAssertTrue(applied)
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"UPDATE claude_feed_application SET undo_json=? WHERE change_id=10",arguments:[legacy])
            try db.execute(sql:"UPDATE item SET text='Owner retained legacy note' WHERE uid LIKE 'mcp-note:%'")
        }
        do { try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID); XCTFail("Missing after-values must not be guessed") }
        catch is ClaudeFeedRejection { }
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Owner retained legacy note'"),1)
        XCTAssertEqual(try f.scalar("SELECT undone FROM claude_feed_application WHERE change_id=10"),0)
    }
    @MainActor func testUndoTopicsPreservesOwnerReplacementOfWholeList() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload(); p.topic_ids=["99"]
        let applied=await f.deliver("set_topics",p); XCTAssertTrue(applied)
        try PeopleTopicsStore(database:f.local.storage.database).setTopics(conversation:f.cid,to:[])
        let ownerTopics=try f.rows("SELECT conversation_id,thread_id FROM conversation_thread ORDER BY thread_id")
        XCTAssertTrue(ownerTopics.isEmpty)
        do { try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID); XCTFail("Owner replacement must reject Undo") }
        catch is ClaudeFeedRejection { }
        XCTAssertEqual(try f.rows("SELECT conversation_id,thread_id FROM conversation_thread ORDER BY thread_id"),ownerTopics)
        // Replaying the encoded Undo must preserve the same owner field too.
        try PeopleTopicsStore(database:f.local.storage.database).setTopics(conversation:f.cid,to:[])
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE owner_action SET replayed_at=NULL WHERE uid='claude:mcp4:10:undo'") }
        let store=ProcessingStore(database:f.local.storage.database)
        let repository=f.local.repository
        let builder=ConversationBuilder(store:store,coverage:{ try repository.coverage(in:$0) },settings:{ .current() })
        try OwnerJournal(database:f.local.storage.database,repository:repository,builder:builder,store:store,settings:{ .current() }).retryPending()
        XCTAssertEqual(try f.rows("SELECT conversation_id,thread_id FROM conversation_thread ORDER BY thread_id"),ownerTopics)
    }
    /// Audit 2 (#8): Claude's topic choice survives a Redo the way an owner's topic move does. A run's apply
    /// drops every link it did not make and then re-applies `topic_membership`; set_topics must be in it.
    /// Undo takes Claude's membership rows back out.
    @MainActor func testSetTopicsSurvivesARedoAndUndoRemovesItsMembership() async throws {
        let f=try Fixture(); try await f.seed()
        let cid=f.cid
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"INSERT INTO thread(id,title,owner_named) VALUES(98,'Work',0)")
            try db.execute(sql:"INSERT INTO conversation_thread(conversation_id,thread_id,run_id) SELECT ?,98,id FROM run LIMIT 1",arguments:[cid])
        }
        var p=f.payload(); p.topic_ids=["99"]
        let applied=await f.deliver("set_topics",p); XCTAssertTrue(applied)
        // The seed's save_to_recap linked its own topic "Garden" (thread 1) as a kept membership; Claude's list drops it too.
        XCTAssertEqual(try f.rows("SELECT thread_id,state FROM topic_membership ORDER BY thread_id").map { "\($0["thread_id"] as Int64)=\($0["state"] as String)" },["1=out","98=out","99=in"])

        // A Redo's apply: the new run links only what the model chose (Work again), then re-applies the memberships.
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,1,'xai','grok-4.7',1,1,'cloud',0)",arguments:[String(cid)])
            let run=db.lastInsertedRowID
            try db.execute(sql:"DELETE FROM conversation_thread WHERE conversation_id=?",arguments:[cid])
            try db.execute(sql:"INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,98,?)",arguments:[cid,run])
            try PeopleTopicsStore.reapplyMembership(db,conversation:cid,run:run)
        }
        XCTAssertEqual(try f.rows("SELECT thread_id FROM conversation_thread ORDER BY thread_id").map { $0["thread_id"] as Int64 },[99],"Claude's topics hold over the run's")

        let g=try Fixture(); try await g.seed()
        // Undo puts back exactly what the seed had: save_to_recap's own "Garden" link and its membership.
        let seededMembership=try g.rows("SELECT * FROM topic_membership ORDER BY thread_id")
        let seededLinks=try g.rows("SELECT conversation_id,thread_id FROM conversation_thread ORDER BY thread_id")
        var q=g.payload(); q.topic_ids=["99"]
        let again=await g.deliver("set_topics",q); XCTAssertTrue(again)
        XCTAssertEqual(try g.rows("SELECT thread_id,state FROM topic_membership ORDER BY thread_id").map { "\($0["thread_id"] as Int64)=\($0["state"] as String)" },["1=out","99=in"])
        try await g.applier.undo(try XCTUnwrap(g.client.activity.first { $0.id == 10 }),account:g.session.accountID)
        XCTAssertEqual(try g.rows("SELECT * FROM topic_membership ORDER BY thread_id"),seededMembership,"Claude's membership rows are gone")
        XCTAssertEqual(try g.rows("SELECT conversation_id,thread_id FROM conversation_thread ORDER BY thread_id"),seededLinks)
    }
    /// Codex P2 on #244: Claude moved a topic out→in, then the owner removed and re-added it (state "in" again,
    /// newer time). Undo must leave the owner's row alone, not restore "out" because the state column matches.
    @MainActor func testUndoSetTopicsKeepsAnOwnerMembershipMadeLater() async throws {
        let f=try Fixture(); try await f.seed()
        let cid=f.cid
        try await f.local.storage.database.queue.write { try $0.execute(sql:"INSERT INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,99,'out',1)",arguments:[cid]) }
        var p=f.payload(); p.topic_ids=["99"]
        let applied=await f.deliver("set_topics",p); XCTAssertTrue(applied)
        XCTAssertEqual(try f.rows("SELECT state FROM topic_membership WHERE thread_id=99").map { $0["state"] as String },["in"])
        // Owner moves at fixed later times, so they never share Claude's millisecond.
        let clock=Box<Int64>(9_000_000_000_000)
        let owner=PeopleTopicsStore(database:f.local.storage.database,now:{ clock.value += 1_000; return clock.value })
        try owner.remove(conversation:cid,fromTopic:99)
        try owner.add(conversation:cid,toTopic:99)
        let ownerRow=try f.rows("SELECT state,at FROM topic_membership WHERE thread_id=99")
        XCTAssertEqual(ownerRow.map { $0["state"] as String },["in"])
        try? await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows("SELECT state,at FROM topic_membership WHERE thread_id=99"),ownerRow,"the owner's later choice stands")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation_thread WHERE thread_id=99"),1)
    }
    /// Codex P2 on #244: a model-made topic Claude chooses becomes an owner choice, as the owner's own add makes it,
    /// so a later run naming the same title resolves to it instead of making a twin. Undo puts the flag back.
    @MainActor func testSetTopicsMakesTheChosenTopicAnOwnerChoiceAndUndoRestoresIt() async throws {
        let f=try Fixture(); try await f.seed()
        try await f.local.storage.database.queue.write { try $0.execute(sql:"INSERT INTO thread(id,title,owner_named) VALUES(98,'Work',0)") }
        var p=f.payload(); p.topic_ids=["98"]
        let applied=await f.deliver("set_topics",p); XCTAssertTrue(applied)
        XCTAssertEqual(try f.scalar("SELECT owner_named FROM thread WHERE id=98"),1)
        let resolved=try await f.local.storage.database.queue.read { try PeopleTopicsStore.topic($0,matching:"Work",ownerChoicesOnly:true) }
        XCTAssertEqual(resolved,98,"a run's \"Work\" lands on Claude's choice")
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT owner_named FROM thread WHERE id=98"),0)
    }
    /// Codex P2 on #244: journal replay (archive restore) re-runs set_topics with the action's own journal time, so
    /// the replayed Undo's whole-row match still finds Claude's membership and takes it out.
    @MainActor func testJournalReplayOfSetTopicsAndItsUndoLeavesNoMembership() async throws {
        let f=try Fixture(); try await f.seed()
        // The seed's save_to_recap kept its own topic as a membership; Undo must leave exactly that.
        let seededMembership=try f.rows("SELECT * FROM topic_membership ORDER BY thread_id")
        var p=f.payload(); p.topic_ids=["99"]
        let applied=await f.deliver("set_topics",p); XCTAssertTrue(applied)
        let journaled=try f.scalar("SELECT at FROM owner_action WHERE uid='claude:mcp4:10'")
        XCTAssertEqual(try f.scalar("SELECT at FROM topic_membership WHERE thread_id=99"),journaled)
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows("SELECT * FROM topic_membership ORDER BY thread_id"),seededMembership)

        let store=ProcessingStore(database:f.local.storage.database)
        let repository=f.local.repository
        let builder=ConversationBuilder(store:store,coverage:{ try repository.coverage(in:$0) },settings:{ .current() })
        let journal=OwnerJournal(database:f.local.storage.database,repository:repository,builder:builder,store:store,settings:{ .current() })
        // The edit replays first, at its journal time.
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE owner_action SET replayed_at=NULL WHERE uid='claude:mcp4:10'") }
        try journal.retryPending()
        XCTAssertEqual(try f.scalar("SELECT at FROM topic_membership WHERE thread_id=99"),journaled)
        // Then its Undo, which must remove what the replay wrote.
        try await f.local.storage.database.queue.write { try $0.execute(sql:"UPDATE owner_action SET replayed_at=NULL WHERE uid='claude:mcp4:10:undo'") }
        try journal.retryPending()
        XCTAssertEqual(try f.rows("SELECT * FROM topic_membership ORDER BY thread_id"),seededMembership)
    }
    @MainActor private func exercise(_ kind: String, query: String, payload: (Fixture) -> ClaudeFeedPayload,
        changed: (Fixture) throws -> Void) async throws {
        let f = try Fixture(); try await f.seed()
        let before = try f.rows(query), p = payload(f)
        f.wire.consume = false
        let first = await f.deliver(kind,p); let second = await f.client.refresh()
        XCTAssertTrue(first); XCTAssertTrue(second)
        XCTAssertEqual(f.wire.acks.filter { $0.0 == 10 }.map(\.1),["applied","applied"])
        XCTAssertNotEqual(try f.rows(query),before)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE uid='claude:mcp4:10'"),1)
        try changed(f)
        let activity = try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        XCTAssertFalse(activity.undone); XCTAssertNil(activity.undoReason)
        await f.client.undo(activity)
        XCTAssertNil(f.client.message)
        if kind == "create_reminder" { XCTAssertTrue(f.phone.reminders.isEmpty); XCTAssertEqual(f.phone.removed.count,1) }
        XCTAssertEqual(try f.rows(query),before,"Undo must restore the prior stored value for \(kind)")
        XCTAssertTrue(try XCTUnwrap(f.client.activity.first { $0.id == 10 }).undone)
        let replay = await f.client.refresh(); XCTAssertTrue(replay); XCTAssertEqual(try f.rows(query),before)
        var missing = p
        if ["update_follow_up","delete_follow_up","update_person"].contains(kind) { missing.id = "999999" }
        else { missing.conversation_id = "999999" }
        f.wire.consume = true
        let rejected = await f.deliver(kind,missing,id:20); XCTAssertTrue(rejected)
        let ack = try XCTUnwrap(f.wire.acks.last)
        XCTAssertEqual(ack.0,20); XCTAssertEqual(ack.1,"rejected"); XCTAssertFalse(try XCTUnwrap(ack.2).isEmpty)
        XCTAssertEqual(try f.rows(query),before)
        XCTAssertEqual(try f.rows("PRAGMA foreign_key_check"),[])
    }
    /// H5/E6: a replacing edit carries what the mirror held; if the phone differs, the owner changed it after Claude
    /// read it, so the edit is rejected and nothing is overwritten.
    @MainActor func testReplacingEditsAreRejectedWhenThePhoneChangedAfterClaudeRead() async throws {
        let f = try Fixture(); try await f.seed()
        let body = try f.rows("SELECT body FROM summary WHERE scope='conversation'")[0]["body"] as String
        let held = try JSONDecoder().decode([String:ClaudeJSON].self,from:Data(body.utf8))
        var recap = f.payload(); recap.changes=["title":.string("Claude title")]; recap.base=["title":.string("An older title")]
        let staleRecap = await f.deliver("update_recap",recap,id:11); XCTAssertTrue(staleRecap)
        XCTAssertEqual(try XCTUnwrap(f.wire.acks.last).1,"rejected")
        XCTAssertEqual(try f.rows("SELECT body FROM summary WHERE scope='conversation'")[0]["body"] as String,body)
        recap.base=["title":held["title"] ?? .string("Conversation")]
        let freshRecap = await f.deliver("update_recap",recap,id:12); XCTAssertTrue(freshRecap)
        XCTAssertEqual(try XCTUnwrap(f.wire.acks.last).1,"applied")

        let person = try XCTUnwrap(f.rows("SELECT * FROM person WHERE id=1").first)
        var edit = f.payload(); edit.id="1"; edit.changes=["name":.string("Claude name")]; edit.base=["name":.string("Not \(person["name"] as String)")]
        let stalePerson = await f.deliver("update_person",edit,id:13); XCTAssertTrue(stalePerson)
        XCTAssertEqual(try XCTUnwrap(f.wire.acks.last).1,"rejected")
        XCTAssertEqual(try f.rows("SELECT name FROM person WHERE id=1")[0]["name"] as String,person["name"] as String)
        edit.changes=["aliases":.array([.string("Claude alias")])]; edit.base=["aliases":.array([.string("Not an alias")])]
        let staleAliases = await f.deliver("update_person",edit,id:14); XCTAssertTrue(staleAliases)
        XCTAssertEqual(try XCTUnwrap(f.wire.acks.last).1,"rejected")

        var topics = f.payload(); topics.topic_ids=["99"]; topics.base=["topic_ids":.array([.string("424242")])]
        let staleTopics = await f.deliver("set_topics",topics,id:15); XCTAssertTrue(staleTopics)
        XCTAssertEqual(try XCTUnwrap(f.wire.acks.last).1,"rejected")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation_thread WHERE thread_id=99"),0)
        let current = try f.rows("SELECT thread_id FROM conversation_thread WHERE conversation_id=\(f.cid) UNION SELECT thread_id FROM item WHERE conversation_id=\(f.cid) AND thread_id IS NOT NULL AND owner_state!='dropped' AND dup_of IS NULL").map { String($0["thread_id"] as Int64) }
        topics.base=["topic_ids":.array(current.map { .string($0) })]
        let freshTopics = await f.deliver("set_topics",topics,id:16); XCTAssertTrue(freshTopics)
        XCTAssertEqual(try XCTUnwrap(f.wire.acks.last).1,"applied")
    }
    @MainActor func testUpdateRecapOnceAckUndoAndMissingTarget() async throws {
        try await exercise("update_recap",query:"SELECT scope,scope_key,body,input_rev,run_id,title_owner_edited,gist_owner_edited,sections_owner_edited FROM summary WHERE scope='conversation'",payload:{ f in
            var p=f.payload(); p.changes=["title":.string("Revised garden"),"gist":.string(""),"summary_sections":.array([.object(["heading":.string("Plans"),"body":.string("Plant lavender")])])]; return p
        },changed:{ f in XCTAssertTrue(try f.rows("SELECT body FROM summary").description.contains("Revised garden")) })
    }
    @MainActor func testAddNoteOnceAckUndoAndMissingTarget() async throws {
        try await exercise("add_note",query:"SELECT uid,text,owner_state FROM item ORDER BY id",payload:{ f in var p=f.payload(); p.text="Keep the receipt"; return p },changed:{ f in XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Keep the receipt'"),1) })
    }
    @MainActor func testFixTranscriptOnceAckUndoAndMissingTarget() async throws {
        try await exercise("fix_transcript",query:"SELECT id,segment_id,start_time,end_time,text,owner_edited FROM transcript_chunk ORDER BY id",payload:{ f in var p=f.payload(); p.idx=0; p.text="Bring the revised forms."; return p },changed:{ f in XCTAssertTrue(try f.rows("SELECT text FROM transcript_chunk").description.contains("Alex: Bring the revised forms.")) })
    }
    @MainActor func testCreateFollowUpOnceAckUndoAndMissingTarget() async throws {
        try await exercise("create_follow_up",query:"SELECT uid,text,owner_state,follow_up_status,follow_up_owner,due_date FROM item ORDER BY id",payload:{ f in var p=f.payload(); p.text="Buy soil"; p.owner="Me"; p.person="1"; p.due="2026-12-01T15:00:00.000Z"; p.status="open"; return p },changed:{ f in XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE text='Buy soil' AND direction='i_owe'"),1) })
    }
    @MainActor func testUpdateFollowUpOnceAckUndoAndMissingTarget() async throws {
        try await exercise("update_follow_up",query:"SELECT uid,text,owner_state,direction,person_id,due_date,follow_up_status,follow_up_owner FROM item ORDER BY id",payload:{ f in var p=f.payload(); p.id="follow-1"; p.changes=["text":.string("Bring revised forms"),"person":.null,"due":.null,"owner":.null,"status":.string("done")]; return p },changed:{ f in XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE follow_up_status='done' AND due_date='' AND person_id IS NULL AND follow_up_owner IS NULL"),1) })
    }
    /// IPL1. Catches: Claude or Ask setting a follow-up's person without putting that person on the recap (their page
    /// misses it), a change of person leaving the old person's link behind, and an Undo that leaves a link it made or
    /// loses the link the edit removed.
    @MainActor func testFollowUpPersonIsOnTheRecapAndUndoRestoresTheLinks() async throws {
        let f = try Fixture(); try await f.seed()
        let database = f.local.storage.database, people = PeopleTopicsStore(database: database), cid = f.cid
        let links = "SELECT conversation_id,person_id,run_id,owner_added FROM conversation_person ORDER BY person_id"
        let (omar, priya) = try await database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES('Omar',1)"); let omar = db.lastInsertedRowID
            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES('Priya',1)"); return (omar, db.lastInsertedRowID)
        }
        let before = try f.rows(links)
        var p = f.payload(); p.id = "follow-1"; p.changes = ["person": .string(String(omar))]
        do { let applied = await f.deliver("update_follow_up",p); XCTAssertTrue(applied) }
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [cid], "the person page lists the recap")
        let named = try f.rows(links)
        p.changes = ["person": .string(String(priya))]
        do { let applied = await f.deliver("update_follow_up",p,id:20); XCTAssertTrue(applied) }
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [], "moving the follow-up off Omar leaves no stale link")
        XCTAssertEqual(try people.conversations(person: priya).map(\.id), [cid])
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 20 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows(links), named, "Undo puts Omar's link back and takes Priya's away")
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows(links), before)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE uid='follow-1' AND person_id IS NULL"), 1)
    }
    /// IPL1. Catches: deleting the only follow-up that names someone leaving them on the recap, or its Undo not
    /// putting them back.
    @MainActor func testDeletedFollowUpTakesItsPersonOffTheRecapUntilUndo() async throws {
        let f = try Fixture(); try await f.seed()
        let database = f.local.storage.database, people = PeopleTopicsStore(database: database), cid = f.cid
        let links = "SELECT conversation_id,person_id,run_id,owner_added FROM conversation_person ORDER BY person_id"
        let omar = try await database.queue.write { db -> Int64 in
            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES('Omar',1)"); return db.lastInsertedRowID
        }
        var p = f.payload(); p.id = "follow-1"; p.changes = ["person": .string(String(omar))]
        do { let applied = await f.deliver("update_follow_up",p); XCTAssertTrue(applied) }
        let named = try f.rows(links)
        p.changes = nil
        do { let applied = await f.deliver("delete_follow_up",p,id:20); XCTAssertTrue(applied) }
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [], "the deleted follow-up no longer keeps Omar on the recap")
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 20 }),account:f.session.accountID)
        XCTAssertEqual(try f.rows(links), named)
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [cid])
    }
    /// IPL1. Catches: a follow-up Claude creates for someone leaving them off the recap, or its Undo leaving the link.
    @MainActor func testCreatedFollowUpPersonIsOnTheRecapUntilUndo() async throws {
        let f = try Fixture(); try await f.seed()
        let database = f.local.storage.database, cid = f.cid
        let omar = try await database.queue.write { db -> Int64 in
            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES('Omar',1)"); return db.lastInsertedRowID
        }
        var p = f.payload(); p.text = "Omar sends the forms"; p.person = String(omar); p.status = "open"
        do { let applied = await f.deliver("create_follow_up",p); XCTAssertTrue(applied) }
        XCTAssertEqual(try PeopleTopicsStore(database: database).conversations(person: omar).map(\.id), [cid])
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation_person WHERE person_id=\(omar)"), 0)
    }
    /// IPL1. Catches: an Undo after a Redo leaving a person on the recap that only the undone edit put there. A Redo
    /// relinks the people of held items under its own run, so the link no longer carries the edit's run.
    @MainActor func testUndoAfterRedoTakesOffTheLinksTheEditMade() async throws {
        let f = try Fixture(); try await f.seed()
        let database = f.local.storage.database, people = PeopleTopicsStore(database: database), cid = f.cid
        let (omar, priya) = try await database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES('Omar',1)"); let omar = db.lastInsertedRowID
            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES('Priya',1)"); return (omar, db.lastInsertedRowID)
        }
        // What a Redo leaves (ProcessingQueue): the extraction's own links go, and the held items' people come back
        // under the new run.
        func redo() async throws {
            try await database.queue.write { db -> Void in
                try db.execute(sql:"INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,2,'xai','grok-4.7',1,1,'cloud',0)",arguments:[String(cid)])
                let run = db.lastInsertedRowID
                try db.execute(sql:"DELETE FROM conversation_person WHERE conversation_id=? AND owner_added=0",arguments:[cid])
                try db.execute(sql:"""
                    INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id)
                    SELECT DISTINCT i.conversation_id,i.person_id,? FROM item i JOIN person p ON p.id=i.person_id
                    WHERE i.conversation_id=? AND i.owner_state NOT IN ('none','dropped')
                    """,arguments:[run,cid])
            }
        }
        // A follow-up Claude created for Omar, then a Redo, then Undo: the follow-up and Omar's link go.
        var created = f.payload(); created.text = "Omar sends the forms"; created.person = String(omar); created.status = "open"
        do { let applied = await f.deliver("create_follow_up",created); XCTAssertTrue(applied) }
        try await redo()
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [cid])
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE uid LIKE 'mcp-follow-up:%'"), 0)
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [], "no item names Omar any more")
        // A follow-up moved from Omar to Priya, then a Redo, then Undo of the move: Omar is back and Priya is off.
        var moved = f.payload(); moved.id = "follow-1"; moved.changes = ["person": .string(String(omar))]
        do { let applied = await f.deliver("update_follow_up",moved,id:20); XCTAssertTrue(applied) }
        moved.changes = ["person": .string(String(priya))]
        do { let applied = await f.deliver("update_follow_up",moved,id:30); XCTAssertTrue(applied) }
        try await redo()
        try await f.applier.undo(try XCTUnwrap(f.client.activity.first { $0.id == 30 }),account:f.session.accountID)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE uid='follow-1' AND person_id=\(omar)"), 1)
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [cid])
        XCTAssertEqual(try people.conversations(person: priya).map(\.id), [], "no item names Priya any more")
    }
    @MainActor func testDeleteFollowUpOnceAckUndoAndMissingTarget() async throws {
        try await exercise("delete_follow_up",query:"SELECT uid,text,owner_state FROM item ORDER BY id",payload:{ f in var p=f.payload(); p.id="follow-1"; return p },changed:{ f in XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE uid='follow-1' AND owner_state='dropped'"),1) })
    }
    @MainActor func testUpdatePersonOnceAckUndoAndMissingTarget() async throws {
        try await exercise("update_person",query:"SELECT * FROM person ORDER BY id",payload:{ f in var p=f.payload(); p.id="1"; p.changes=["name":.string("Alexander"),"aliases":.array([.string("Alex")])]; return p },changed:{ f in XCTAssertEqual(try f.scalar("SELECT count(*) FROM person WHERE name='Alexander' AND aliases='[\"Alex\"]'"),1) })
    }
    @MainActor func testSetTopicsOnceAckUndoAndMissingTarget() async throws {
        try await exercise("set_topics",query:"SELECT conversation_id,thread_id,run_id FROM conversation_thread ORDER BY thread_id",payload:{ f in var p=f.payload(); p.topic_ids=["99"]; return p },changed:{ f in XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation_thread WHERE thread_id=99"),1) })
    }
    @MainActor func testCreateReminderOnceAckUndoAndMissingTarget() async throws {
        try await exercise("create_reminder",query:"SELECT uid,text,owner_state FROM item ORDER BY id",payload:{ f in var p=f.payload(); p.title="Buy lavender"; p.due="2026-12-01T15:00:00.000Z"; p.notes="At the nursery"; return p },changed:{ f in
            XCTAssertEqual(f.phone.reminders.count,1); XCTAssertNotNil(f.phone.lastDue); XCTAssertEqual(f.phone.lastNotes,"At the nursery")
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM handoff WHERE state='sent'"),1)
        })
    }
    @MainActor func testCreateEventOnceAckUndoAndMissingTarget() async throws {
        let f = try Fixture(); try await f.seed(); var p=f.payload()
        p.title="Garden work"; p.start="2026-12-01T15:00:00.000Z"; p.end="2026-12-01T16:00:00.000Z"; p.notes="Bring gloves"; p.location="Home"
        f.wire.consume=false
        let first=await f.deliver("create_event",p); let second=await f.client.refresh(); XCTAssertTrue(first); XCTAssertTrue(second)
        XCTAssertEqual(f.phone.eventRequests,1); XCTAssertEqual(f.phone.events.count,1)
        XCTAssertEqual(f.wire.acks.filter { $0.0 == 10 }.map(\.1),["applied","applied"])
        await f.client.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }))
        XCTAssertNil(f.client.message); XCTAssertTrue(f.phone.events.isEmpty); XCTAssertEqual(f.phone.removed.count,1)
        let replay=await f.client.refresh(); XCTAssertTrue(replay); XCTAssertTrue(f.phone.events.isEmpty)
        p.conversation_id="999999"; let missing=await f.deliver("create_event",p,id:20); XCTAssertTrue(missing)
        XCTAssertEqual(f.wire.acks.last?.1,"rejected"); XCTAssertNotNil(f.wire.acks.last?.2); XCTAssertEqual(f.phone.eventRequests,1)
    }
    @MainActor func testDeleteConversationOnceAckNoAudioUndoReasonAndMissingTarget() async throws {
        let f=try Fixture(); try await f.seed(); let p=f.payload(); f.wire.consume=false
        let first=await f.deliver("delete_conversation",p); let second=await f.client.refresh(); XCTAssertTrue(first); XCTAssertTrue(second)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"),0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"),0)
        XCTAssertEqual(f.wire.acks.filter { $0.0 == 10 }.map(\.1),["applied","applied"])
        let activity=try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        XCTAssertEqual(activity.attribution,"Deleted by Claude"); XCTAssertEqual(activity.undoReason,"Can’t undo: the recording’s audio is no longer on this iPhone.")
        do { try await f.applier.undo(activity,account:f.session.accountID); XCTFail("Deleted audio cannot be restored") } catch is ClaudeFeedRejection { }
        var missing=p; missing.conversation_id="999999"; let rejected=await f.deliver("delete_conversation",missing,id:20); XCTAssertTrue(rejected)
        XCTAssertEqual(f.wire.acks.last?.1,"rejected"); XCTAssertNotNil(f.wire.acks.last?.2)
        XCTAssertEqual(try f.rows("PRAGMA foreign_key_check"),[])
    }
    /// Release review: "remove from folder" on a conversation that is there by its colour tag can't take it out, so it is
    /// refused with the reason and changes nothing (no untag). A hand filing still comes out, and its journal replay does
    /// too even once the conversation carries the folder's colour.
    @MainActor func testUnfileOfAColourMemberIsRefusedWithTheTag() async throws {
        let f=try Fixture(); try await f.seed()
        let cid=f.cid
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"""
                INSERT INTO collection(id,uid,name,created_at) VALUES(8,'work','Work',1),(9,'plain','Plain',1);
                INSERT INTO collection_color(collection_id,color) VALUES(8,'red');
                INSERT INTO color_tag_name(color,name) VALUES('red','Clients');
                """)
            try db.execute(sql:"INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(9,?,2)",arguments:[cid])
            try db.execute(sql:"INSERT INTO conversation_color(conversation_id,color,added_at) VALUES(?,'red',3)",arguments:[cid])
        }
        var p=f.payload(); p.folder_id="8"
        let refused=await f.deliver("unfile_conversation",p,id:40); XCTAssertTrue(refused)
        let ack=try XCTUnwrap(f.wire.acks.last)
        XCTAssertEqual(ack.0,40); XCTAssertEqual(ack.1,"rejected")
        XCTAssertTrue(try XCTUnwrap(ack.2).contains("tagged Clients"),"the refusal names the tag: \(ack.2 ?? "")")
        XCTAssertEqual(try CollectionsStore(database:f.local.storage.database).members(collection:8),[cid],"still in the folder")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation_color WHERE color='red'"),1,"the tag stays on")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE uid='claude:mcp4:40'"),0)

        p.folder_id="9"
        let unfiled=await f.deliver("unfile_conversation",p,id:41); XCTAssertTrue(unfiled)
        XCTAssertEqual(f.wire.acks.last?.0,41); XCTAssertEqual(f.wire.acks.last?.1,"applied")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM collection_item WHERE collection_id=9"),0)

        // Restore: the snapshot still had the filing, and the folder has since taken the conversation's colour.
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(9,?,2)",arguments:[cid])
            try db.execute(sql:"INSERT INTO collection_color(collection_id,color) VALUES(9,'red')")
            try db.execute(sql:"UPDATE owner_action SET replayed_at=NULL WHERE uid='claude:mcp4:41'")
        }
        let store=ProcessingStore(database:f.local.storage.database)
        let repository=f.local.repository
        let builder=ConversationBuilder(store:store,coverage:{ try repository.coverage(in:$0) },settings:{ .current() })
        let journal=OwnerJournal(database:f.local.storage.database,repository:repository,builder:builder,store:store,settings:{ .current() })
        try journal.retryPending()
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM collection_item WHERE collection_id=9"),0,"the replay removes what the action removed")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE uid='claude:mcp4:41' AND replayed_at IS NOT NULL"),1,"and settles")
    }
    @MainActor func testDeleteRefusedByForgetIsRejectedAndFeedMovesOn() async throws {
        let f=try Fixture(refuseDelete:.separatedLine(1)); try await f.seed(); f.wire.consume=false
        let first=await f.deliver("delete_conversation",f.payload(),id:30); XCTAssertTrue(first)
        XCTAssertEqual(f.wire.acks.last?.0,30); XCTAssertEqual(f.wire.acks.last?.1,"rejected")
        XCTAssertEqual(f.wire.acks.last?.2,ForgetError.separatedLineMessage)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"),1)
    }
    @MainActor func testDeleteUndoRestoresOnlyWhileOriginalAudioStillExists() async throws {
        let f=try Fixture(retainDeleteAudio:true); try await f.seed()
        let audio=f.local.storage.root.appendingPathComponent("retained.wav")
        try FileManager.default.copyItem(at:f.local.source(),to:audio)
        try await f.local.storage.database.queue.write { db in try db.execute(sql:"UPDATE segment SET audio_path='retained.wav'") }
        let before=try f.rows("SELECT uid,text,owner_state FROM item ORDER BY uid")
        let applied=await f.deliver("delete_conversation",f.payload()); XCTAssertTrue(applied)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"),0)
        let activity=try XCTUnwrap(f.client.activity.first { $0.id == 10 })
        XCTAssertNil(activity.undoReason)
        await f.client.undo(activity)
        XCTAssertNil(f.client.message)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"),1)
        XCTAssertEqual(try f.rows("SELECT uid,text,owner_state FROM item ORDER BY uid"),before)
        XCTAssertEqual(try f.rows("PRAGMA foreign_key_check"),[])
        // A retained path alone is insufficient: changed bytes mean the original audio has gone.
        let g=try Fixture(retainDeleteAudio:true); try await g.seed()
        let second=g.local.storage.root.appendingPathComponent("retained.wav")
        try FileManager.default.copyItem(at:g.local.source(),to:second)
        try await g.local.storage.database.queue.write { db in try db.execute(sql:"UPDATE segment SET audio_path='retained.wav'") }
        let deleted=await g.deliver("delete_conversation",g.payload()); XCTAssertTrue(deleted)
        try Data("replacement audio".utf8).write(to:second)
        XCTAssertEqual(try g.applier.store.activity(account:g.session.accountID).first?.undoReason,ClaudeEditUndo.missingAudio)
        do { try await g.applier.undo(try XCTUnwrap(g.client.activity.first),account:g.session.accountID); XCTFail("Changed audio cannot restore a deletion") } catch is ClaudeFeedRejection { }
        XCTAssertEqual(try g.scalar("SELECT count(*) FROM conversation"),0)
    }

    @MainActor func testEventInterruptedAfterSaveResumesWithoutAnotherEvent() async throws {
        let f=try Fixture(); try await f.seed(); var p=f.payload()
        p.title="Garden"; p.start="2026-12-01T15:00:00.000Z"; p.end="2026-12-01T16:00:00.000Z"
        f.phone.interruptAfterEventSave=true
        let interrupted=await f.deliver("create_event",p); XCTAssertFalse(interrupted)
        XCTAssertEqual(f.phone.eventCreates,1); XCTAssertFalse(f.wire.acks.contains { $0.0 == 10 })
        XCTAssertNil(try f.applier.store.outcome(account:f.session.accountID,id:10))
        f.phone.interruptAfterEventSave=false
        let newApplier=ClaudeFeedApplier(repository:f.local.repository,external:f.phone,reminderList:{ "list-1" })
        let resumed=ClaudeFeedClient(transport:f.wire,applier:newApplier)
        await resumed.bind(f.session)
        let complete=await resumed.refresh(); XCTAssertTrue(complete)
        XCTAssertEqual(f.phone.eventCreates,1); XCTAssertEqual(f.wire.acks.last?.1,"applied")
        await resumed.undo(try XCTUnwrap(resumed.activity.first { $0.id == 10 }))
        XCTAssertNil(resumed.message); XCTAssertTrue(f.phone.events.isEmpty)
    }
    func testServerPatchDecodingKeepsOmittedAndExplicitNullDistinct() throws {
        let item=try JSONDecoder().decode(ClaudeFeedItem.self,from:Data(#"{"id":10,"created_at":0,"kind":"update_follow_up","payload":{"by":"Claude","id":"follow-1","changes":{"owner":null,"due":null,"text":"Updated"}}}"#.utf8))
        XCTAssertEqual(item.payload.changes?["owner"],.null)
        XCTAssertEqual(item.payload.changes?["due"],.null)
        XCTAssertNil(item.payload.changes?["person"])
        XCTAssertEqual(item.payload.changes?["text"],.string("Updated"))
    }

    @MainActor func testEditsUndoAndDeleteRefreshTheExistingMirrorWorker() async throws {
        var mirror: MirrorUploader?
        let f=try Fixture(changed:{ await mirror?.refresh() }); try await f.seed()
        let http=ControlledMirrorHTTP()
        let defaults=UserDefaults(suiteName:"mcp4-mirror-"+UUID().uuidString)!
        let worker=MirrorUploader(database:f.local.storage.database,http:http,readPriority:.userInitiated,defaults:defaults)
        mirror=worker; defer { worker.stop() }
        await worker.bind(f.session); worker.setEnabled(true)
        func waitFor(_ count: Int) async throws {
            for _ in 0..<300 {
                if http.wire.requests.recaps.count >= count && !worker.busy { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            XCTAssertEqual(http.wire.requests.recaps.count,count)
        }
        try await waitFor(1)
        var edit=f.payload(); edit.changes=["title":.string("Mirror revised"),"gist":.string("New gist")]
        let changed=await f.deliver("update_recap",edit); XCTAssertTrue(changed)
        try await waitFor(2)
        let put=try XCTUnwrap(http.wire.requests.recaps.last)
        XCTAssertEqual(put.httpMethod,"PUT")
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(put.httpBody)) as? [String:Any])
        XCTAssertEqual(body["title"] as? String,"Mirror revised")
        XCTAssertEqual(try f.local.repository.recapConversations().first?.title,"Mirror revised")
        await f.client.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }))
        XCTAssertNil(f.client.message); try await waitFor(3)
        let original=try MirrorUploaderTests.json(http.wire.requests.recaps.last)
        XCTAssertEqual(original["title"] as? String,"Garden planning")
        let deleted=await f.deliver("delete_conversation",f.payload(),id:20); XCTAssertTrue(deleted)
        try await waitFor(4); XCTAssertEqual(http.wire.requests.recaps.last?.httpMethod,"DELETE")
    }

    @MainActor func testTranscriptIndexSelectsTheSecondIdenticalCueAndUndoRestoresIt() async throws {
        let f=try Fixture(); try await f.seed()
        try await f.local.storage.database.queue.write { db in
            try db.execute(sql:"DELETE FROM transcript_chunk WHERE id NOT IN (SELECT id FROM transcript_chunk ORDER BY id LIMIT 1)")
            try db.execute(sql:"INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at) SELECT segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at FROM transcript_chunk ORDER BY id LIMIT 1")
        }
        let before=try f.rows("SELECT id,start_time,end_time,text FROM transcript_chunk ORDER BY id")
        XCTAssertEqual(before.count,2)
        var p=f.payload(); p.idx=1; p.text="Correct only the second cue"
        let applied=await f.deliver("fix_transcript",p); XCTAssertTrue(applied)
        let after=try f.rows("SELECT id,start_time,end_time,text FROM transcript_chunk ORDER BY id")
        XCTAssertEqual(after.first,before.first)
        XCTAssertEqual(after[1]["text"] as String,"Alex: Correct only the second cue")
        XCTAssertEqual(after[1]["start_time"] as Double,before[1]["start_time"] as Double)
        XCTAssertEqual(after[1]["end_time"] as Double,before[1]["end_time"] as Double)
        await f.client.undo(try XCTUnwrap(f.client.activity.first { $0.id == 10 }))
        XCTAssertNil(f.client.message)
        XCTAssertEqual(try f.rows("SELECT id,start_time,end_time,text FROM transcript_chunk ORDER BY id"),before)
    }

    /// FXC (H5): Claude reads [A, B] in the mirror and corrects B (idx 1). The phone then resegments A into
    /// [A1, A2, B] before the change arrives. The correction lands on B, never on A2 (now idx 1); a target whose
    /// mirrored text changed is a conflict reported through the feed's rejection, and nothing is edited.
    @MainActor func testAnchoredTranscriptFixFollowsItsLineAfterResegmentingOrReportsAConflict() async throws {
        let f=try Fixture(); try await f.seed()
        let database=f.local.storage.database
        func write(_ chunks: [(Double,Double,String)]) async throws {
            try await database.queue.write { db in
                let first=try XCTUnwrap(try Row.fetchOne(db,sql:"SELECT * FROM transcript_chunk ORDER BY start_time,id LIMIT 1"))
                let base: Double=try Double.fetchOne(db,sql:"SELECT MIN(start_time) FROM transcript_chunk")!
                try db.execute(sql:"DELETE FROM transcript_chunk")
                for (start,end,text) in chunks {
                    try db.execute(sql:"INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at) VALUES(?,?,?,?,?,?,?,?)",
                                   arguments:[first["segment_id"] as DatabaseValue,base+start,base+end,text,first["engine"] as DatabaseValue,first["run_id"] as DatabaseValue,first["engine_id"] as DatabaseValue,first["created_at"] as DatabaseValue])
                }
            }
        }
        func texts() throws -> [String] { try f.rows("SELECT text FROM transcript_chunk ORDER BY start_time,id").map { $0["text"] } }
        try await write([(0,2,"Alex: Plant the lavender."),(2,4,"Alex: Bring the garden forms.")])
        // The anchor is exactly what the mirror upload shows Claude for idx 1.
        let snapshot=try await database.queue.read { try MirrorDocument.readAll($0,store:ProcessingStore(database:database)) }
        let document=try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(snapshot.documents[String(f.cid)])) as? [String:Any])
        let lines=try XCTUnwrap(document["lines"] as? [[String:Any]])
        XCTAssertEqual(lines.map { $0["text"] as? String },["Plant the lavender.","Bring the garden forms."])
        func anchor(_ line: [String:Any]) throws -> ClaudeFeedLineAnchor {
            ClaudeFeedLineAnchor(start_ms:try XCTUnwrap(line["start_ms"] as? NSNumber).int64Value,text:try XCTUnwrap(line["text"] as? String))
        }
        let a=try anchor(lines[0]), b=try anchor(lines[1])
        // An ordinary upgrade resegments A before the queued change reaches the phone.
        try await write([(0,1,"Alex: Plant the"),(1,2,"Alex: lavender."),(2,4,"Alex: Bring the garden forms.")])
        var fix=f.payload(); fix.idx=1; fix.anchor=b; fix.text="Bring the revised forms."
        let applied=await f.deliver("fix_transcript",fix); XCTAssertTrue(applied)
        XCTAssertEqual(f.wire.acks.last?.1,"applied")
        XCTAssertEqual(try texts(),["Alex: Plant the","Alex: lavender.","Alex: Bring the revised forms."],"B is corrected and A2 is untouched")
        // The same correction arriving again (journal replay) finds its own line and edits nothing else.
        let again=await f.deliver("fix_transcript",fix,id:30); XCTAssertTrue(again)
        XCTAssertEqual(f.wire.acks.last?.1,"applied")
        XCTAssertEqual(try texts(),["Alex: Plant the","Alex: lavender.","Alex: Bring the revised forms."])
        // A's mirrored text no longer exists at its start: a conflict, never an edit of A1 (idx 0 now).
        let before=try f.rows("SELECT id,start_time,end_time,text FROM transcript_chunk ORDER BY id")
        var stale=f.payload(); stale.idx=0; stale.anchor=a; stale.text="Plant the rosemary."
        let rejected=await f.deliver("fix_transcript",stale,id:40); XCTAssertTrue(rejected)
        let ack=try XCTUnwrap(f.wire.acks.last)
        XCTAssertEqual(ack.0,40); XCTAssertEqual(ack.1,"rejected"); XCTAssertTrue(try XCTUnwrap(ack.2).contains("changed"))
        XCTAssertEqual(try f.rows("SELECT id,start_time,end_time,text FROM transcript_chunk ORDER BY id"),before)
        // A change queued before FXC (index only) keeps today's behaviour.
        var legacy=f.payload(); legacy.idx=0; legacy.text="Plant the"
        let old=await f.deliver("fix_transcript",legacy,id:50); XCTAssertTrue(old)
        XCTAssertEqual(f.wire.acks.last?.1,"applied")
    }

    @MainActor func testCalendarDenialIsRejectedWithRecordedReasonAndFeedContinues() async throws {
        let f=try Fixture(); try await f.seed(); f.phone.denied=true; var p=f.payload()
        p.title="Garden"; p.start="2026-12-01T15:00:00.000Z"; p.end="2026-12-01T16:00:00.000Z"
        let denied=await f.deliver("create_event",p); XCTAssertTrue(denied)
        XCTAssertEqual(f.wire.acks.last?.1,"rejected"); XCTAssertEqual(f.wire.acks.last?.2,"Calendar access was not allowed.")
        var note=f.payload(); note.text="Still apply this note"
        let next=await f.deliver("add_note",note,id:20); XCTAssertTrue(next)
        XCTAssertEqual(f.wire.acks.last?.1,"applied")
    }
    @MainActor func testReminderDenialRollsBackProvisionalFollowUp() async throws {
        let f=try Fixture(); try await f.seed(); f.phone.denied=true; var p=f.payload(); p.title="Denied reminder"
        let before=try f.rows("SELECT uid FROM item ORDER BY uid")
        let denied=await f.deliver("create_reminder",p); XCTAssertTrue(denied)
        XCTAssertEqual(f.wire.acks.last?.1,"rejected"); XCTAssertNotNil(f.wire.acks.last?.2)
        XCTAssertEqual(try f.rows("SELECT uid FROM item ORDER BY uid"),before)
    }
}

final class ClaudeDeletePathTests: ForgetTestCase {
    @MainActor func testPendantConversationUsesTheDL1ForgetPathAndAcknowledgesOnceApplied() async throws {
        let f=try ForgetFixture()
        let cid=try f.conversation([("Delete this recording",1000,6000)])
        let wire=FakeClaudeFeed(); wire.consume=false
        let session=AccountSession(token:"fixture",accountID:"pendant",appleUser:"fixture",created:false)
        let applier=ClaudeFeedApplier(repository:f.repository,external:FakeClaudeExternal())
        let client=ClaudeFeedClient(transport:wire,applier:applier)
        wire.items=[ClaudeFeedItem(id:1,kind:"delete_conversation",payload:ClaudeFeedPayload(conversation_id:String(cid)))]
        await client.bind(session)
        let first=await client.refresh(); let second=await client.refresh()
        XCTAssertTrue(first); XCTAssertTrue(second)
        XCTAssertTrue(try f.repository.recapConversations().isEmpty)
        XCTAssertEqual(wire.acks.map(\.1),["applied","applied"])
        let deleted=try await f.database.queue.read { try Int64.fetchOne($0,sql:"SELECT count(*) FROM forgotten_range") }
        XCTAssertEqual(deleted,1,"The real DL1 forgotten-range path ran")
        XCTAssertEqual(client.activity.first?.undoReason,ClaudeEditUndo.missingAudio)
    }
}

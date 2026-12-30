import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class AskDeletionActionsTests: XCTestCase {
    private func fixture() throws -> (AskRecapActionsTests.Fixture, Int64) {
        let f = try AskRecapActionsTests.Fixture()
        let cid = try f.queue.conversation([("Dan said hello", t0, t0 + 10_000)])
        try f.extract(cid, extraction(people: [("np1", "Dan")], items: [XItem(text: "Call Dan", person: "np1")]))
        let id = try XCTUnwrap(try f.queue.rows("SELECT id FROM person WHERE name='Dan'").first?["id"] as Int64?)
        try f.queue.write { db in
            try db.execute(sql: "UPDATE person SET aliases='[\"Daniel\"]' WHERE id=?", arguments: [id])
            let sid = try Int64.fetchOne(db, sql: "SELECT segment_id FROM transcript_chunk ORDER BY id LIMIT 1", arguments: [])!
            try db.execute(sql: "INSERT INTO speaker_turn(id,segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,confidence) VALUES(900,?,?,?,?,'S1',X'0001FF',?,'owner',1)", arguments: [sid,t0,t0+5000,t0,id])
            try db.execute(sql: "INSERT INTO voice_profile(id,person_id,created_at,updated_at) VALUES(900,?,1,2)", arguments: [id])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(900,900,'tagged',X'0001FF',1,2)")
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(900,?)", arguments: [id])
            try db.execute(sql: "INSERT INTO entity_block(kind,key) VALUES('person','daniel')")
            // Aliases can already overlap. Undo must preserve that prior state too.
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(700,'Daniel',1)")
            try db.execute(sql: "UPDATE ask_exchange SET scope_person_id=? WHERE id=?", arguments: [id,f.exchange.id])
            try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,person_id) VALUES(?,?)", arguments: [f.exchange.id,id])
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) SELECT id,? FROM job LIMIT 1", arguments: [id])
            try db.execute(sql: "INSERT INTO made_item(uid,kind,title,spec,spec_version,exchange_id,origin_person_id,created_at) VALUES('deletion-file','document','Dan notes','Kept bytes',1,?,?,1)", arguments: [f.exchange.id,id])
            try db.execute(sql: "INSERT INTO made_item_input(made_item_id,person_id) VALUES(?,?)", arguments: [db.lastInsertedRowID,id])
        }
        return (f,id)
    }

    func testCancelWritesNothingAndApplyOnceUndoRestoresExactRowsAndVoiceBytes() throws {
        let (f,id) = try fixture()
        let before = try f.queue.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0,id:id) }
        let cancelled = try f.action(.deletePerson,["person_id":String(id)])
        XCTAssertEqual(try f.queue.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0,id:id) },before)
        try AskActionStore(database:f.queue.database).finish(uid:cancelled.uid,state:"cancelled")
        try f.registry.apply(uid:cancelled.uid)
        XCTAssertEqual(try f.queue.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0,id:id) },before)
        let action = try f.action(.deletePerson,["person_id":String(id)])
        XCTAssertTrue(action.detail.contains("Before:")); XCTAssertTrue(action.detail.contains("After:"))
        try f.queue.write { try $0.execute(sql:"UPDATE ask_exchange SET state='answered' WHERE id=?",arguments:[f.exchange.id]) }
        try f.registry.apply(uid:action.uid); try f.registry.apply(uid:action.uid)
        XCTAssertEqual(try f.saved(action).state,"added")
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM person WHERE id=?",[id]),0)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM voice_sample WHERE profile_id=900"),0)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM conversation"),1)
        // Decode the persisted receipt again, as after a coordinator relaunch.
        try AskRecapActions(database:f.queue.database).undo(uid:action.uid)
        try f.registry.undo(uid:action.uid)
        XCTAssertEqual(try f.saved(action).state,"undone")
        // Independent domain assertions keep the snapshot comparison below from
        // concealing a table accidentally omitted from the receipt.
        try f.queue.database.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql:"SELECT hex(embedding) FROM voice_sample WHERE profile_id=900"),"0001FF")
            XCTAssertEqual(try String.fetchOne(db, sql:"SELECT assignment FROM speaker_turn WHERE id=900"),"owner")
            XCTAssertEqual(try Int64.fetchOne(db, sql:"SELECT person_id FROM speaker_turn WHERE id=900"),id)
            XCTAssertEqual(try Int.fetchOne(db, sql:"SELECT count(*) FROM voice_rejection WHERE person_id=?",arguments:[id]),1)
            XCTAssertEqual(try Int.fetchOne(db, sql:"SELECT count(*) FROM conversation_person WHERE person_id=?",arguments:[id]),1)
            XCTAssertEqual(try Int.fetchOne(db, sql:"SELECT count(*) FROM item WHERE person_id=?",arguments:[id]),1)
            for table in ["job_input","ask_exchange_input","made_item_input"] {
                XCTAssertEqual(try Int.fetchOne(db, sql:"SELECT count(*) FROM \(table) WHERE person_id=?",arguments:[id]),1,table)
            }
            XCTAssertEqual(try Int64.fetchOne(db, sql:"SELECT scope_person_id FROM ask_exchange WHERE id=?",arguments:[f.exchange.id]),id)
            XCTAssertEqual(try Int64.fetchOne(db, sql:"SELECT origin_person_id FROM made_item WHERE uid='deletion-file'"),id)
            XCTAssertEqual(try String.fetchOne(db, sql:"SELECT spec FROM made_item WHERE uid='deletion-file'"),"Kept bytes")
            XCTAssertEqual(try Int.fetchOne(db, sql:"SELECT count(*) FROM entity_block WHERE kind='person' AND key='daniel'"),1)
            XCTAssertEqual(try Int.fetchOne(db, sql:"SELECT count(*) FROM entity_block WHERE kind='person' AND key='dan'"),0)
        }
        XCTAssertEqual(try f.queue.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0,id:id) },before)
        XCTAssertTrue(try f.queue.rows("PRAGMA foreign_key_check").isEmpty)
    }

    func testChangedAndVanishedTargetsRefuseAndSelfCannotBeProposed() throws {
        for vanished in [false,true] {
            let (f,id) = try fixture()
            let action = try f.action(.deletePerson,["person_id":String(id)])
            let store = PeopleTopicsStore(database:f.queue.database)
            if vanished { try store.deletePerson(id:id) } else { try store.renamePerson(id:id,to:"Danny") }
            XCTAssertThrowsError(try f.registry.apply(uid:action.uid))
            XCTAssertEqual(try f.saved(action).state,"proposed")
            if !vanished { XCTAssertEqual(try f.queue.count("SELECT count(*) FROM person WHERE id=?",[id]),1) }
        }
        let f = try AskRecapActionsTests.Fixture()
        let me = try XCTUnwrap(try f.queue.rows("SELECT id FROM person WHERE is_self=1").first?["id"] as Int64?)
        XCTAssertThrowsError(try f.registry.propose(.deletePerson,arguments:["person_id":String(me)],exchangeID:f.exchange.id,exchangeUID:f.exchange.uid))
    }

    func testUndoRefusesChangedLabelsWithoutPartialRestore() throws {
        let (f,id) = try fixture(), action = try f.action(.deletePerson,["person_id":String(id)])
        try f.registry.apply(uid:action.uid)
        try f.queue.write { try $0.execute(sql:"UPDATE speaker_turn SET assignment='none' WHERE id=900") }
        XCTAssertThrowsError(try f.registry.undo(uid:action.uid))
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM person WHERE id=?",[id]),0)
        XCTAssertEqual(try f.saved(action).state,"added")
    }

    /// aska9-audit: deleting a person frees their speaker turns, and the automatic voice clusterer
    /// (run on every diarized batch and every Ask read/search) gives them a "Voice N" cluster within
    /// seconds. Undo must still restore the person and their labelled turns exactly.
    func testUndoSurvivesAutomaticVoiceClusteringOfFreedTurns() throws {
        let (f,id) = try fixture(), action = try f.action(.deletePerson,["person_id":String(id)])
        let before = try f.queue.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0,id:id) }
        try f.queue.write { try $0.execute(sql:"UPDATE ask_exchange SET state='answered' WHERE id=?",arguments:[f.exchange.id]) }
        try f.registry.apply(uid:action.uid)
        try f.queue.write { try SpeakerStore(database:f.queue.database).assignPendingClusters($0) }
        XCTAssertNotNil(try f.queue.database.queue.read { try Int64.fetchOne($0, sql:"SELECT voice_cluster FROM speaker_turn WHERE id=900") })
        try f.registry.undo(uid:action.uid)
        XCTAssertEqual(try f.saved(action).state,"undone")
        try f.queue.database.queue.read { db in
            XCTAssertEqual(try Int64.fetchOne(db, sql:"SELECT person_id FROM speaker_turn WHERE id=900"),id)
            XCTAssertNil(try Int64.fetchOne(db, sql:"SELECT voice_cluster FROM speaker_turn WHERE id=900"))
            XCTAssertEqual(try String.fetchOne(db, sql:"SELECT hex(embedding) FROM voice_sample WHERE profile_id=900"),"0001FF")
        }
        XCTAssertEqual(try f.queue.database.queue.read { try PeopleTopicsStore.planPersonDeletion($0,id:id) },before)
    }

    func testPurgesOnlyRouteAndCannotApplyOrUndo() throws {
        let f = try AskRecapActionsTests.Fixture()
        for (kind,key,route) in [(AskRecapAction.deleteRecording,"conversation_id","Recordings"),(.deleteImport,"import_id","Imports")] {
            let action = try f.action(kind,[key:"target"])
            XCTAssertEqual(kind.deletionRoute,route)
            XCTAssertTrue(action.detail.contains("Ask deletes nothing"))
            try f.registry.apply(uid:action.uid); try f.registry.undo(uid:action.uid)
            XCTAssertEqual(try f.saved(action).state,"proposed")
            XCTAssertFalse(action.detail.contains("Undo restores"))
        }
    }

    @MainActor func testRenderEveryDeletionCardAndNoUndoOnPurgeRoutes() async throws {
        let (f,id) = try fixture()
        let model = AskCoordinator(database:f.queue.database,service:nil,choices:AskModelSettings(defaults:f.defaults,keys:AskRecapActionsTests.Keys()))
        for (kind,args) in [(AskRecapAction.deletePerson,["person_id":String(id)]),(.deleteRecording,["conversation_id":"1"]),(.deleteImport,["import_id":"import-1"])] {
            let action = try f.action(kind,args)
            try await LiveAccessibility.host(NavigationStack { AskActionCard(action:action,model:model).padding() },size:CGSize(width:466,height:678),sizeClass:.compact) { view in
                try await Task.sleep(for:.milliseconds(100))
                let labels = LiveAccessibility.elements(in:view).map(\.label).joined(separator:" ")
                XCTAssertTrue(labels.contains(kind.button),labels)
                XCTAssertTrue(labels.contains("Cancel"),labels)
                XCTAssertFalse(LiveAccessibility.elements(in:view).contains { $0.label == "Undo" },labels)
                let image = UIGraphicsImageRenderer(bounds:view.bounds).image { _ in
                    XCTAssertTrue(view.drawHierarchy(in:view.bounds,afterScreenUpdates:true))
                }
                XCTAssertNotNil(image.pngData())
            }
        }
    }
}

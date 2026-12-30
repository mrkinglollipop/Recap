import XCTest
import GRDB
@testable import Recap

final class AskPeopleActionsTests: XCTestCase {
    final class Fixture {
        let base: AskRecapActionsTests.Fixture
        let people: PeopleTopicsStore
        let voices: SpeakerStore
        let conversation: Int64
        let turn: Int64
        let dan: Int64
        let jen: Int64
        var registry: AskRecapActions { base.registry }
        var db: RecapDatabase { base.queue.database }
        init(named: Bool = false, onDisk: Bool = false) throws {
            base = try .init(onDisk: onDisk)
            people = PeopleTopicsStore(database: base.queue.database)
            voices = SpeakerStore(database: base.queue.database)
            voices.processingEnabled = { false }
            dan = try people.addPerson(name: "Dan")
            jen = try people.addPerson(name: "Jen")
            conversation = try base.queue.conversation([("Let's finish the deck", t0, t0 + 12_000)])
            let segment = try XCTUnwrap(base.queue.rows("SELECT segment_id FROM transcript_chunk LIMIT 1").first?["segment_id"] as Int64?)
            var vector = [Float](repeating: 0, count: 256); vector[0] = 1
            let ids = try voices.commit(segmentID: segment, batchStart: t0, turns: [.init(start: t0, end: t0 + 12_000, label: "S1", embedding: vector, loudness: -20)], through: t0 + 12_000, expectedForgetRevision: 0)
            turn = try XCTUnwrap(ids.first)
            if named { _ = try voices.assign(try XCTUnwrap(voices.speakers(conversationID: conversation).first), to: dan) }
        }
        func state() throws -> PeopleVoiceActionState { try db.queue.read { try .capture($0) } }
        func action(_ action: AskRecapAction, _ args: [String: String]) throws -> AskAction { try base.action(action, args) }
        var speakerArgs: [String: String] { ["conversation_id": String(conversation), "turn_id": String(turn)] }
        func args(_ action: AskRecapAction) -> [String: String] {
            switch action {
            case .addPerson: return ["name": "Marcus"]
            case .renamePerson: return ["person_id": String(dan), "name": "Daniel"]
            case .aliasPerson: return ["person_id": String(dan), "alias": "Danny"]
            case .mergePeople: return ["keep_id": String(jen), "remove_id": String(dan)]
            case .nameSpeaker: return speakerArgs.merging(["name": "Marcus"]) { _, b in b }
            case .correctSpeaker: return speakerArgs.merging(["person_id": String(jen)]) { _, b in b }
            case .confirmSpeaker, .rejectSpeaker: return speakerArgs
            case .removeVoiceClip: return ["person_id": String(dan), "turn_id": String(turn)]
            case .forgetVoice: return ["person_id": String(dan)]
            default: return [:]
            }
        }
        static var actions: [AskRecapAction] { AskRecapAction.allCases.filter { $0.peopleAction != nil } }
    }

    func testEveryToolCancelNoDomainWriteApplyOnceAndDurableExactUndo() throws {
        for name in Fixture.actions {
            let f = try Fixture(named: name != .nameSpeaker)
            let before = try f.state()
            let cancelled = try f.action(name, f.args(name))
            XCTAssertEqual(try f.state(), before, name.rawValue)
            XCTAssertTrue(cancelled.detail.contains("Before:")); XCTAssertTrue(cancelled.detail.contains("After:"))
            try AskActionStore(database: f.db).finish(uid: cancelled.uid, state: "cancelled")
            try f.registry.apply(uid: cancelled.uid)
            XCTAssertEqual(try f.state(), before, name.rawValue)
            let action = try f.action(name, f.args(name))
            let jobsBefore = try f.base.queue.rows("SELECT id,desired,state FROM job")
            try f.registry.apply(uid: action.uid)
            let applied = try f.state()
            XCTAssertNotEqual(applied, before, name.rawValue)
            XCTAssertEqual(try f.base.saved(action).state, "added")
            try f.registry.apply(uid: action.uid)
            XCTAssertEqual(try f.state(), applied, name.rawValue)
            XCTAssertEqual(try f.base.queue.rows("SELECT id,desired,state FROM job"), jobsBefore, "No hidden cloud refresh")
            // New registry instance, persisted receipt; no in-memory Undo closure survives here.
            try AskRecapActions(database: f.db).undo(uid: action.uid)
            XCTAssertEqual(try f.state(), before, name.rawValue)
            try f.registry.undo(uid: action.uid)
            XCTAssertEqual(try f.state(), before)
            XCTAssertEqual(try f.base.saved(action).state, "undone")
            XCTAssertTrue(try f.db.queue.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check").isEmpty })
        }
    }

    func testEveryActionRefusesChangedOrVanishedTargetWithoutWriting() throws {
        for name in Fixture.actions {
            let f = try Fixture(named: name != .nameSpeaker)
            let action = try f.action(name, f.args(name))
            if name == .addPerson { _ = try f.people.addPerson(name: "Marcus") }
            else if [.nameSpeaker, .correctSpeaker, .confirmSpeaker, .rejectSpeaker, .removeVoiceClip].contains(name) {
                try f.db.queue.write { try $0.execute(sql: "DELETE FROM speaker_turn WHERE id=?", arguments: [f.turn]) }
            } else { try f.people.renamePerson(id: f.dan, to: "Daniel") }
            let changed = try f.state()
            XCTAssertThrowsError(try f.registry.apply(uid: action.uid), name.rawValue)
            XCTAssertEqual(try f.state(), changed, name.rawValue)
            XCTAssertEqual(try f.base.saved(action).state, "proposed")
        }
    }

    func testMergeRestoresAllReferencesAndBothLearnedProfiles() throws {
        let f = try Fixture(named: true)
        try f.db.queue.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('journal_replay','owner-edit',0,'journal','owner',0,0,'journal',1)")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,(SELECT id FROM run LIMIT 1))", arguments: [f.conversation, f.dan])
            try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,person_id) VALUES(?,?)", arguments: [f.base.exchange.id, f.dan])
            try db.execute(sql: "UPDATE ask_exchange SET scope_person_id=? WHERE id=?", arguments: [f.dan, f.base.exchange.id])
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) VALUES((SELECT id FROM job LIMIT 1),?)", arguments: [f.dan])
            try db.execute(sql: "INSERT INTO made_item(uid,kind,title,spec,spec_version,origin_person_id,created_at) VALUES('merge-file','document','Notes','hello',1,?,1)", arguments: [f.dan])
            try db.execute(sql: "INSERT INTO made_item_input(made_item_id,person_id) VALUES((SELECT id FROM made_item WHERE uid='merge-file'),?)", arguments: [f.dan])
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,person_id,confidence) VALUES('merge-item',?,(SELECT id FROM run LIMIT 1),'fact','original',?,'high')", arguments: [f.conversation, f.dan])
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [f.jen])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) SELECT (SELECT id FROM voice_profile WHERE person_id=?),turn_id,kind,embedding,weight,created_at FROM voice_sample LIMIT 1", arguments: [f.jen])
        }
        let before = try f.state(), action = try f.action(.mergePeople, f.args(.mergePeople))
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.voices.profile(personID: f.jen)?.samples, 2)
        XCTAssertNil(try f.voices.profile(personID: f.dan))
        try f.db.queue.write { try $0.execute(sql: "UPDATE item SET text='newer owner text' WHERE uid='merge-item'") }
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(try f.state(), before)
        XCTAssertEqual(try f.db.queue.read { try String.fetchOne($0, sql: "SELECT text FROM item WHERE uid='merge-item'") }, "newer owner text")
    }

    /// Audit: foreground catch-up keeps diarizing while the card is on screen. A new, unrelated voice
    /// batch or another person's recap bookkeeping must not refuse the person/voice the card showed.
    func testBackgroundDiarizationAndOtherPeopleDoNotStaleVoiceActions() throws {
        for name in Fixture.actions where name != .addPerson {
            let f = try Fixture(named: name != .nameSpeaker)
            let priya = try f.people.addPerson(name: "Priya")
            let action = try f.action(name, f.args(name))
            let segment = try XCTUnwrap(f.base.queue.rows("SELECT segment_id FROM transcript_chunk LIMIT 1").first?["segment_id"] as Int64?)
            var other = [Float](repeating: 0, count: 256); other[1] = 1
            _ = try f.voices.commit(segmentID: segment, batchStart: t0 + 600_000, turns: [.init(start: t0 + 600_000, end: t0 + 610_000, label: "S1", embedding: other, loudness: -30)],
                                    through: t0 + 610_000, expectedForgetRevision: 0)
            try f.db.queue.write { try $0.execute(sql: "UPDATE person SET last_seen=? WHERE id=?", arguments: [t0 + 700_000, priya]) }
            XCTAssertNoThrow(try f.registry.apply(uid: action.uid), name.rawValue)
            XCTAssertEqual(try f.base.saved(action).state, "added", name.rawValue)
        }
    }

    func testUnrelatedPersonEditDoesNotStaleARename() throws {
        let f = try Fixture(), action = try f.action(.renamePerson, f.args(.renamePerson))
        try f.people.renamePerson(id: f.jen, to: "Jennifer")
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.base.saved(action).state, "added")
        XCTAssertEqual(try f.people.people().first { $0.id == f.dan }?.name, "Daniel")
    }

    func testUndoRefusesNewerOwnerEditAndKeepsIt() throws {
        let f = try Fixture(), action = try f.action(.renamePerson, f.args(.renamePerson))
        try f.registry.apply(uid: action.uid)
        try f.people.renamePerson(id: f.dan, to: "Danny")
        let newer = try f.state()
        XCTAssertThrowsError(try f.registry.undo(uid: action.uid))
        XCTAssertEqual(try f.state(), newer)
    }

    func testUndoAddKeepsVoiceLearnedAfterTheAction() throws {
        let f = try Fixture(), action = try f.action(.addPerson, f.args(.addPerson))
        try f.registry.apply(uid: action.uid)
        let person = try XCTUnwrap(f.people.people().first { $0.name == "Marcus" })
        _ = try f.voices.assign(try XCTUnwrap(f.voices.speakers(conversationID: f.conversation).first), to: person.id)
        let newer = try f.state()
        XCTAssertThrowsError(try f.registry.undo(uid: action.uid))
        XCTAssertEqual(try f.state(), newer)
    }

    func testRejectMeAndForgetMeRestoreLearningPreferenceSettledQuestionsAndSamples() throws {
        for name in [AskRecapAction.rejectSpeaker, .forgetVoice] {
            let f = try Fixture(named: true)
            try f.db.queue.write { db in
                try db.execute(sql: "UPDATE person SET is_self=1 WHERE id=?", arguments: [f.dan])
                try db.execute(sql: "INSERT OR REPLACE INTO setting(key,value) VALUES('dz1.owner_voice_learning','on')")
                try db.execute(sql: "INSERT OR REPLACE INTO setting(key,value) VALUES(?, ?)", arguments: [SpeakerStore.settledKey(f.dan), "[\(f.turn)]"])
            }
            let before = try f.state(), action = try f.action(name, f.args(name))
            try f.registry.apply(uid: action.uid)
            try f.registry.undo(uid: action.uid)
            XCTAssertEqual(try f.state(), before)
        }
    }
    // VT1 release review L1: person ids can be reused, so a merged-away person's settled questions go with them
    // (and Undo brings them back).
    func testMergeDropsTheRemovedPersonsSettledQuestionsAndUndoRestoresThem() throws {
        let f = try Fixture(named: true)
        let key = SpeakerStore.settledKey(f.dan)
        try f.db.queue.write { try $0.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?)", arguments: [key, "[\(f.turn)]"]) }
        let before = try f.state(), action = try f.action(.mergePeople, f.args(.mergePeople))
        try f.registry.apply(uid: action.uid)
        XCTAssertNil(try f.db.queue.read { try String.fetchOne($0, sql: "SELECT value FROM setting WHERE key=?", arguments: [key]) })
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(try f.state(), before)
    }
}

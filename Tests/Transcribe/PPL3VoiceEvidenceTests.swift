import XCTest
import GRDB
@testable import Recap

final class PPL3VoiceEvidenceTests: XCTestCase {
    struct Fixture {
        let db: RecapDatabase
        let store: SpeakerStore
        let segment: Int64
        func person(_ name: String) throws -> Int64 {
            try db.queue.write { d in
                try d.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name]); return d.lastInsertedRowID
            }
        }
        func batch(_ at: Int64, _ vectors: [[Float]], overlapping: Bool = false) throws -> [Int64] {
            try store.commit(segmentID: segment, batchStart: at, turns: vectors.enumerated().map { index, v in
                let start = at + (overlapping ? 0 : Int64(index) * 12_000)
                return .init(start: start, end: start + 12_000, label: "S\(index)", embedding: v, loudness: -20)
            }, through: at + 24_000, expectedForgetRevision: 0)
        }
        func speaker(_ ids: [Int64], person: Int64? = nil) -> ConversationSpeaker {
            .init(number: 1, turnIDs: ids, personID: person, personName: nil, isOwner: false, assignment: person == nil ? .none : .auto,
                  confidence: nil, seconds: 12, firstStart: 0, clusters: [1])
        }
    }
    func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let db = try RecapDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let segment = try db.queue.write { d in
            try d.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'fixture.opuslog')"); return d.lastInsertedRowID
        }
        return Fixture(db: db, store: SpeakerStore(database: db), segment: segment)
    }
    func vector(_ axis: Int) -> [Float] { var v = [Float](repeating: 0, count: 256); v[axis] = 1; return v }

    func testClusterDoesNotConferOwnerConfirmationOrNameAndCleanAutomaticMatchesStillLearn() throws {
        let f = try fixture(), a = try f.person("Dana")
        let ids = try f.batch(0, [vector(0), vector(1)])
        let same = try f.batch(50_000, [vector(0)])
        try f.db.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET voice_cluster=1") }
        _ = try f.store.assign(f.speaker([ids[0]]), to: a)
        let clips = try f.store.voiceClips(personID: a)
        XCTAssertEqual(Set(clips.map(\.turnID)), Set([ids[0], same[0]]))
        XCTAssertTrue(try f.db.queue.read { d in
            let turns = try f.store.turns(d, ids: ids + same)
            XCTAssertNil(turns.first { $0.id == ids[1] }?.personID)
            XCTAssertEqual(turns.first { $0.id == same[0] }?.assignment, .auto)
            XCTAssertFalse(turns.first { $0.id == same[0] }!.ownerConfirmed)
            return true
        })
        XCTAssertEqual(try f.store.profile(personID: a)?.samples, 2)
        try f.db.queue.read { d in
            let weight = try Double.fetchOne(d, sql: "SELECT weight FROM voice_sample WHERE turn_id=? AND kind='owner_auto'", arguments: [same[0]])
            XCTAssertEqual(weight, 1, "early clean matches teach at 10% of the capped ten seconds")
        }
    }

    func testMixedAudioNeverAutomaticallyNamesOrTeachesAndGroupingDoesNotLendNames() throws {
        let f = try fixture(), a = try f.person("Kai")
        let seed = try f.batch(0, [vector(0)])
        _ = try f.store.assign(f.speaker(seed), to: a)
        let mixed = try f.batch(50_000, [vector(0), vector(1)], overlapping: true)
        XCTAssertEqual(try f.store.mixedClips().count, 1, "one audio range, even when two labels overlap")
        XCTAssertEqual(try f.store.voiceClips(personID: a).map(\.turnID), seed)
        try f.db.queue.read { d in
            let turns = try f.store.turns(d, ids: seed + mixed)
            for t in turns where mixed.contains(t.id) { XCTAssertNil(t.personID); XCTAssertTrue(t.mixedClip) }
            let speakers = try f.store.speakers(d, turns: turns)
            XCTAssertEqual(speakers.filter { $0.personID == a }.flatMap(\.turnIDs), seed)
        }
    }

    func testCorrectionRetractsWrongVoiceAndUndoRestoresExactEvidence() throws {
        let f = try fixture(), a = try f.person("Dana"), b = try f.person("Nora")
        let seed = try f.batch(0, [vector(0)]), wrong = try f.batch(50_000, [vector(1)])
        _ = try f.store.assign(f.speaker(seed), to: a)
        _ = try f.store.assign(f.speaker(wrong), to: a)
        let change = try f.store.assign(f.speaker(wrong, person: a), to: b)
        XCTAssertEqual(try f.store.voiceClips(personID: a).map(\.turnID), seed)
        XCTAssertEqual(try f.store.voiceClips(personID: b).map(\.turnID), wrong)
        try f.db.queue.read { d in
            let profiles = try f.store.profiles(d)
            XCTAssertLessThan(VoiceMath.cosine(try XCTUnwrap(profiles.first { $0.personID == a }?.centroid), vector(1)), 0.1)
            XCTAssertGreaterThan(VoiceMath.cosine(try XCTUnwrap(profiles.first { $0.personID == b }?.centroid), vector(1)), 0.99)
        }
        let fresh = try f.batch(100_000, [vector(1)])
        XCTAssertEqual(try f.db.queue.read { try f.store.turns($0, ids: fresh).first?.personID }, b)
        try f.store.undo(change)
        XCTAssertEqual(Set(try f.store.voiceClips(personID: a).map(\.turnID)), Set(seed + wrong))
    }

    func testDuplicateTimeRangeAppearsOnceAndRepairPreservesConfirmedLabels() throws {
        let f = try fixture(), a = try f.person("Kai")
        let ids = try f.batch(0, [vector(0)])
        _ = try f.store.assign(f.speaker(ids), to: a)
        try f.db.queue.write { d in
            try d.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,confidence,owner_confirmed)
                SELECT segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,confidence,owner_confirmed FROM speaker_turn WHERE id=?
                """, arguments: [ids[0]])
            try RecapDatabase.repairVoiceEvidence(d)
            XCTAssertEqual(try f.store.turns(d, ids: ids).first?.assignment, .owner)
            XCTAssertTrue(try f.store.turns(d, ids: ids).first!.ownerConfirmed)
        }
        XCTAssertEqual(try f.store.voiceClips(personID: a).count, 1)
        _ = try f.store.assign(f.speaker(ids), to: a)
        XCTAssertEqual(try f.store.profile(personID: a)?.samples, 1, "duplicate rows do not multiply explicit training evidence")
    }

    func testLegacyClusterOwnerTagsKeepLabelsButCannotTrainOrAppearAsExplicitClips() throws {
        let f = try fixture(), a = try f.person("Kai")
        let ids = try f.batch(0, [vector(0)])
        _ = try f.store.assign(f.speaker(ids), to: a)
        try f.db.queue.write { d in
            try d.execute(sql: "UPDATE speaker_turn SET owner_confirmed=0,voice_cluster=1")
            try RecapDatabase.repairVoiceEvidence(d)
            XCTAssertEqual(try f.store.turns(d, ids: ids).first?.personID, a)
        }
        // PPL3 audit: a consistent legacy clip stays learned, but only as automatic evidence.
        XCTAssertEqual(try f.store.profile(personID: a)?.confirmations, 0)
        XCTAssertTrue(try f.store.voiceClips(personID: a).allSatisfy(\.recognized), "never shown as owner-confirmed")
        try f.db.queue.read { d in XCTAssertFalse(try f.store.turns(d, ids: ids).first!.ownerConfirmed) }
    }
    func testThreeExplicitClipsEnableAutomaticStatusAndCorrectionsRetractDispositionEvidence() throws {
        let f = try fixture(), a = try f.person("Dana"), b = try f.person("Nora")
        let first = try f.batch(0, [vector(0)])
        _ = try f.store.assign(f.speaker(first), to: a)
        XCTAssertFalse(try XCTUnwrap(f.store.profile(personID: a)).recognizesAutomatically)
        let second = try f.batch(50_000, [vector(0)]), third = try f.batch(100_000, [vector(0)])
        _ = try f.store.assign(f.speaker(second, person: a), to: a)
        _ = try f.store.assign(f.speaker(third, person: a), to: a)
        XCTAssertTrue(try XCTUnwrap(f.store.profile(personID: a)).recognizesAutomatically)
        let automatic = try f.batch(150_000, [vector(0)])
        try f.db.queue.read { d in
            let weight = try XCTUnwrap(Double.fetchOne(d, sql: "SELECT weight FROM voice_sample WHERE turn_id=? AND kind='owner_auto'", arguments: [automatic[0]]))
            XCTAssertGreaterThan(weight, 1, "a grounded voice learns more confidently")
            XCTAssertLessThan(weight, 10, "automatic evidence remains weaker than an owner confirmation")
        }
        let mixed = try f.store.mixedVoices(try XCTUnwrap(f.store.clip(for: f.speaker(first, person: a))), speaker: f.speaker(first, person: a))
        XCTAssertFalse(try XCTUnwrap(f.store.profile(personID: a)).recognizesAutomatically)
        try f.db.queue.read { d in
            let weight = try XCTUnwrap(Double.fetchOne(d, sql: "SELECT weight FROM voice_sample WHERE turn_id=? AND kind='owner_auto'", arguments: [automatic[0]]))
            XCTAssertLessThan(weight, 2, "excluded confirmations cannot increase automatic training confidence")
        }
        try f.store.undoVoiceEdit(mixed)
        let disposition = try f.store.suppress(f.speaker(first, person: a), reason: .media)
        XCTAssertFalse(try f.store.voiceClips(personID: a).contains { first.contains($0.turnID) })
        let review = try XCTUnwrap(f.store.suppressedVoices().first)
        XCTAssertEqual(review.turnIDs, first)
        let correction = try f.store.assign(f.speaker(review.turnIDs), to: b)
        XCTAssertEqual(try f.store.voiceClips(personID: b).map(\.turnID), first)
        try f.store.undo(correction)
        XCTAssertTrue(try f.store.voiceClips(personID: b).isEmpty)
        try f.store.undoVoiceEdit(disposition)
        XCTAssertEqual(try f.store.voiceClips(personID: a).count, 4)
    }

    // PPL3 audit: every voice named from "Voice N" before this build is a cluster-tagged owner row.
    // The upgrade must keep the voice learned from the consistent ones, not empty every voice.
    func testAuditUpgradeKeepsConsistentLegacyClusterVoiceLearnedAndDropsTheStrayVoice() throws {
        let f = try fixture(), a = try f.person("Dana")
        func near(_ k: Int) -> [Float] { var v = vector(0); v[10 + k] = 0.15; return v }
        let tapped = try f.batch(0, [near(1)])
        let widened = try f.batch(50_000, [near(2)]) + f.batch(100_000, [near(3)])
        let stray = try f.batch(150_000, [vector(1)])
        _ = try f.store.assign(f.speaker(tapped + widened + stray), to: a)
        let auto = try f.batch(200_000, [near(4)])
        try f.db.queue.write { d in
            // What build 536 stored: one cluster-wide owner tag, no record of the tapped clip.
            try d.execute(sql: "UPDATE speaker_turn SET owner_confirmed=0,voice_cluster=1 WHERE assignment='owner'")
            try d.execute(sql: "UPDATE speaker_turn SET confidence=0.9 WHERE id=?", arguments: [auto[0]])
            try RecapDatabase.repairVoiceEvidence(d)
        }
        let summary = try XCTUnwrap(f.store.profile(personID: a))
        XCTAssertGreaterThan(summary.samples, 0, "a consistently named voice stays learned after the upgrade")
        let clips = Set(try f.store.voiceClips(personID: a, limit: 64).map(\.turnID))
        XCTAssertTrue(Set(tapped + widened + auto).isSubset(of: clips))
        XCTAssertFalse(clips.contains(stray[0]), "a second voice in the cluster never shows as hers")
        try f.db.queue.read { d in
            let turns = try f.store.turns(d, ids: stray + auto)
            XCTAssertEqual(turns.first { $0.id == auto[0] }?.personID, a, "automatic names survive the upgrade")
            XCTAssertEqual(turns.first { $0.id == stray[0] }?.personID, a, "historical labels stay")
            let centroid = try XCTUnwrap(f.store.profiles(d).first { $0.personID == a }?.centroid)
            XCTAssertLessThan(VoiceMath.cosine(centroid, vector(1)), 0.1, "the stray voice does not train her")
        }
        let fresh = try f.batch(250_000, [near(5)])
        XCTAssertEqual(try f.db.queue.read { try f.store.turns($0, ids: fresh).first?.personID }, a)
    }

    // PPL3 audit: with overlap kept, a backchannel inside a long turn must not make the long turn "mixed".
    func testAuditBriefBackchannelDoesNotMakeTheLongTurnMixed() throws {
        let f = try fixture(), a = try f.person("Kai")
        let seed = try f.batch(0, [vector(0)])
        _ = try f.store.assign(f.speaker(seed), to: a)
        let ids = try f.store.commit(segmentID: f.segment, batchStart: 50_000, turns: [
            .init(start: 50_000, end: 70_000, label: "S0", embedding: vector(0), loudness: -20),
            .init(start: 55_000, end: 55_600, label: "S1", embedding: nil, loudness: -24),
        ], through: 74_000, expectedForgetRevision: 0)
        try f.db.queue.read { d in
            let turns = try f.store.turns(d, ids: ids)
            let long = try XCTUnwrap(turns.first { $0.end - $0.start == 20_000 })
            let short = try XCTUnwrap(turns.first { $0.end - $0.start == 600 })
            XCTAssertFalse(long.mixedClip)
            XCTAssertEqual(long.personID, a)
            XCTAssertTrue(short.mixedClip)
        }
    }

}

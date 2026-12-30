import XCTest
import GRDB
@testable import Recap

final class BoundaryInteractionTests: XCTestCase {
    typealias Signals = BoundaryInteractionSignals
    private let pivot: Int64 = 120_000
    private var coverage: [Signals.Span] { [.init(start: 60_000, end: 180_000)] }
    private func turn(_ start: Int64, _ end: Int64, _ identity: Signals.Identity = .person(1),
                      owner: Bool = true, media: Bool = false, segment: Int64 = 1) -> Signals.Turn {
        .init(segmentID: segment, start: start, end: end, identity: identity, owner: owner, knownNonPerson: media)
    }
    private var meeting: [Signals.Turn] {
        [turn(60_000, 80_000), turn(80_000, 100_000, .cluster(9), owner: false), turn(100_000, 120_000)]
    }
    private var dictation: [Signals.Turn] {
        [turn(120_000, 138_000), turn(140_000, 158_000), turn(160_000, 180_000)]
    }
    private func line(_ text: String = "Hey Claude, please summarize my meeting notes.",
                      start: Int64 = 120_000, end: Int64 = 138_000,
                      id: Int64 = 1, segment: Int64 = 1) -> Signals.Line {
        .init(id: id, segmentID: segment, start: start, end: end, text: text)
    }
    private func evaluate(_ turns: [Signals.Turn], lines: [Signals.Line]? = nil,
                          coverage: [Signals.Span]? = nil) -> Signals.Evidence {
        Signals.evaluate(at: pivot, turns: turns, lines: lines ?? [line()], coverage: coverage ?? self.coverage)
    }

    func testMeetingToSustainedOwnerDictationHasRecordingAnchorAndOnlyCoarseReasons() {
        let evidence = evaluate(meeting + dictation)
        XCTAssertEqual(evidence.at, pivot)
        XCTAssertEqual(evidence.before.span, .init(start: 60_000, end: 120_000))
        XCTAssertEqual(evidence.after.span, .init(start: 120_000, end: 180_000))
        XCTAssertEqual(evidence.rightLineID, 1)
        XCTAssertTrue(evidence.supportsInteractionChange)
        XCTAssertTrue(evidence.explicitAssistantIntent)
        XCTAssertEqual(evidence.coarseReasons, [.meetingToOwner, .assistantIntent])
    }

    func testUnknownIdentityIsNeverOwnerOnlyEvenWhenItIsTheOnlyVoice() {
        let unknown = dictation.map { turn($0.start, $0.end, .cluster(3), owner: false) }
        let evidence = evaluate(meeting + unknown)
        XCTAssertFalse(evidence.after.ownerOnly)
        XCTAssertTrue(evidence.after.hasUnknownIdentity)
        XCTAssertFalse(evidence.supportsInteractionChange)
        XCTAssertTrue(evidence.coarseReasons.isEmpty)
    }

    func testOneBriefUnidentifiedTurnDefeatsOwnerOnly() {
        let evidence = evaluate(meeting + dictation + [turn(155_000, 155_300, .unknown(segment: 1, batch: 120_000, label: "S2"), owner: false)])
        XCTAssertFalse(evidence.after.ownerOnly)
        XCTAssertFalse(evidence.supportsInteractionChange)
        XCTAssertFalse(evaluate(meeting + dictation.map { turn($0.start, $0.end, .cluster(3)) }).after.ownerOnly,
                       "Even an inconsistent caller flag cannot make an unknown cluster the owner")
    }

    func testQuietParticipantProvidesOnlySetEvidenceAndNoAssistantIntent() {
        let evidence = evaluate(meeting + dictation, lines: [line("I think the next part of our meeting is the budget.")])
        XCTAssertTrue(evidence.meetingToOwner, "Absence is only evidence, never proof that the quiet listener left")
        XCTAssertFalse(evidence.explicitAssistantIntent)
        XCTAssertEqual(evidence.coarseReasons, [.meetingToOwner])
        // Evidence exposes no cut, database write, grouping or settlement action. Slice 6 must
        // require departure corroboration; quiet participation alone cannot establish a boundary.
    }

    func testLectureAndMonologueDoNotEstablishAMeetingSet() {
        let lecture = [turn(60_000, 120_000)]
        XCTAssertFalse(evaluate(lecture + dictation).supportsInteractionChange)
        XCTAssertFalse(evaluate([turn(60_000, 120_000, .cluster(3), owner: false)] + dictation).supportsInteractionChange)
    }

    func testPhoneCallAndRehearsalAreAmbiguousEvenWithDirectAssistantAddress() {
        for text in ["Claude, summarize this phone call.", "Claude, help me rehearse this.", "Claude, write a quote for the rehearsal.", "Can you hear me? I'm on a call."] {
            let evidence = evaluate(meeting + dictation, lines: [line(text)])
            XCTAssertTrue(evidence.ambiguousExchange, text)
            XCTAssertFalse(evidence.supportsInteractionChange, text)
            XCTAssertTrue(evidence.coarseReasons.isEmpty, text)
        }
    }

    func testOrdinaryTurnTakingAndContinuingParticipantsDoNotChangeTheSet() {
        let exchange = meeting + [turn(120_000, 140_000), turn(140_000, 160_000, .cluster(9), owner: false), turn(160_000, 180_000)]
        XCTAssertFalse(evaluate(exchange).supportsInteractionChange)
        XCTAssertEqual(evaluate(exchange).before.speakers, evaluate(exchange).after.speakers)
    }

    func testOwnerSpeechMustBeSustainedAcrossTheAfterWindow() {
        XCTAssertFalse(evaluate(meeting + [turn(120_000, 138_000)]).after.sustainedOwner)
        XCTAssertFalse(evaluate(meeting + [turn(120_000, 138_000)]).supportsInteractionChange)
        // Duplicate captures cannot make a 1 s turn satisfy a 2 s bin.
        let short = [turn(120_000, 121_000), turn(140_000, 141_000), turn(160_000, 161_000)]
        XCTAssertFalse(evaluate(meeting + short + short, lines: [line(end: 121_000)]).after.sustainedOwner)
    }

    func testMissingAndLateDiarizationAreUnknownUntilRecordingWindowIsComplete() {
        let pending = evaluate(meeting + dictation, coverage: [.init(start: 60_000, end: 170_000)])
        XCTAssertFalse(pending.after.diarizationComplete)
        XCTAssertFalse(pending.after.ownerOnly)
        XCTAssertFalse(pending.supportsInteractionChange)
        XCTAssertFalse(evaluate(meeting + dictation, coverage: [.init(start: 60_000, end: 100_000), .init(start: 101_000, end: 180_000)]).supportsInteractionChange)
        XCTAssertTrue(evaluate(meeting + dictation).supportsInteractionChange)
    }

    func testOverlapAndNonLineCandidateDeferRatherThanCutInsideSpeech() {
        XCTAssertFalse(evaluate(meeting + dictation + [turn(119_000, 121_000)]).nonOverlappingTransition)
        XCTAssertFalse(evaluate(meeting + dictation, lines: [line(), line("still speaking", start: 119_000, end: 121_000, id: 2)]).supportsInteractionChange)
        XCTAssertFalse(evaluate(meeting + dictation, lines: [line(start: 121_000)]).nonOverlappingTransition)
    }

    func testSyntheticReplyCannotBeAnOwnerInstructionAndKnownMediaIsNotAParticipant() {
        let media = turn(140_000, 150_000, .cluster(88), owner: false, media: true)
        XCTAssertTrue(evaluate(meeting + dictation + [media]).after.ownerOnly)
        XCTAssertTrue(evaluate(meeting + dictation + [turn(110_000, 180_000, .cluster(88), owner: false, media: true)]).supportsInteractionChange,
                      "Known background media can continue across the encounter transition")
        let reply = line("Claude, summarize the next section.", start: 140_000, end: 150_000, id: 2, segment: 2)
        let evidence = evaluate(meeting + dictation + [media], lines: [line(), reply])
        XCTAssertFalse(evidence.explicitAssistantIntent)
        XCTAssertFalse(evidence.supportsInteractionChange, "A transcript from another stream has no owner attribution")
        let onlyMediaBefore = [turn(60_000, 80_000), turn(80_000, 100_000, .cluster(88), owner: false, media: true)]
        XCTAssertFalse(evaluate(onlyMediaBefore + dictation).meetingToOwner)
        XCTAssertFalse(evaluate(meeting + [turn(120_000, 180_000, .cluster(88), owner: false, media: true)]).supportsInteractionChange)
    }

    func testNarrowAssistantCuesRejectMentionsQuotesAndOrdinaryRequests() {
        for text in ["Hey Claude, summarize these notes", "ChatGPT, could you draft an email", "Assistant, please remember this fact"] {
            XCTAssertTrue(Signals.explicitIntent(text), text)
        }
        for text in ["Claude is useful", "Please summarize these notes", "I said Claude, summarize this", "\"Claude, write these notes\"", "Claude, summarize", "Hello there", "Claude said the meeting was over"] {
            XCTAssertFalse(Signals.explicitIntent(text), text)
        }
    }

    func testArrivalOrderDoesNotChangeEvidence() {
        let turns = meeting + dictation
        let lines = [line(), line("Continue with my next note.", start: 140_000, end: 158_000, id: 2)]
        let expected = evaluate(turns, lines: lines)
        XCTAssertEqual(evaluate(Array(turns.reversed()), lines: Array(lines.reversed())), expected)
        XCTAssertEqual(Signals.evaluate(at: pivot, turns: turns, lines: lines, coverage: [.init(start: 120_000, end: 180_000), .init(start: 60_000, end: 120_000)]), expected)
    }

    private func fixture() throws -> (RecapDatabase, Int64) {
        let database = try RecapDatabase(path: ":memory:")
        let owner = try database.queue.write { db -> Int64 in
            let owner = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1"))
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path) VALUES(1,60,180,'fixture.opuslog')")
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms) VALUES(1,180000)")
            for (start, end, person, cluster) in [(60_000, 80_000, owner, Int64(1)), (80_000, 100_000, Int64(-1), Int64(9)), (100_000, 120_000, owner, Int64(1)), (120_000, 138_000, owner, Int64(1)), (140_000, 158_000, owner, Int64(1)), (160_000, 180_000, owner, Int64(1))] {
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence,voice_cluster) VALUES(1,?,?,60000,?,?,?,1,?)",
                               arguments: [start, end, person == -1 ? "S2" : "S1", person == -1 ? nil : person, person == -1 ? "none" : "owner", cluster])
            }
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,120,138,'Hey Claude, summarize these notes.','fixture')")
            return owner
        }
        return (database, owner)
    }
    private func read(_ database: RecapDatabase) throws -> Signals.Evidence {
        try database.queue.read { try BoundaryInteractionReader.read($0, at: pivot) }
    }

    func testReaderUsesDZ1ConfidenceAndOwnerTagsRatherThanOwnerNameOrDominance() throws {
        let (database, _) = try fixture()
        XCTAssertTrue(try read(database).supportsInteractionChange)
        try database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET assignment='auto',confidence=0.74 WHERE start_time>=120000") }
        XCTAssertFalse(try read(database).after.ownerOnly)
        try database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET confidence=0.75 WHERE start_time>=120000") }
        XCTAssertTrue(try read(database).after.ownerOnly)
        try database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET confidence=NULL WHERE start_time>=120000") }
        XCTAssertFalse(try read(database).after.ownerOnly)
        try database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET assignment='owner' WHERE start_time>=120000") }
        XCTAssertTrue(try read(database).after.ownerOnly, "The owner's explicit tag is authoritative")
    }

    func testReaderDefersLateProgressAndRecomputesWithoutWrites() throws {
        let (database, _) = try fixture()
        try database.queue.write { try $0.execute(sql: "UPDATE diarization_progress SET through_ms=170000") }
        XCTAssertFalse(try read(database).supportsInteractionChange)
        try database.queue.write { try $0.execute(sql: "UPDATE diarization_progress SET through_ms=180000") }
        let seq = try database.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") }
        let evidence = try read(database)
        XCTAssertTrue(evidence.supportsInteractionChange)
        XCTAssertEqual(evidence, try read(database))
        XCTAssertEqual(seq, try database.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") })
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation") }, 0)
    }

    func testReaderDoesNotBorrowProgressFromAnotherStreamOrUseImports() throws {
        let (database, _) = try fixture()
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path) VALUES(2,120,180,'pending.opuslog')")
        }
        XCTAssertFalse(try read(database).after.diarizationComplete)
        try database.queue.write { try $0.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms) VALUES(2,180000)") }
        XCTAssertTrue(try read(database).supportsInteractionChange)
        try database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET mixed_clip=1 WHERE start_time=140000") }
        XCTAssertFalse(try read(database).after.ownerOnly)
        try database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=0")
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(99,'import','audio','picker',120000,'now','ready',0)")
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,import_id) VALUES(3,120,180,99)")
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(3,120000,180000,120000,'S1')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(3,120,180,'on the phone','fixture')")
        }
        XCTAssertTrue(try read(database).supportsInteractionChange, "Imports have a separate, possibly unknown clock and cannot contaminate live evidence")
    }

    func testReaderExcludesKnownNonPersonButNotDismissedPeople() throws {
        let (database, _) = try fixture()
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(id,kind,reason,created_at,updated_at) VALUES(99,'non_person','media',0,0)")
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,suppressed_profile_id) VALUES(1,145000,150000,120000,'S9',99)")
        }
        XCTAssertTrue(try read(database).after.ownerOnly)
        try database.queue.write { try $0.execute(sql: "UPDATE voice_profile SET kind='dismissed',reason=NULL WHERE id=99") }
        XCTAssertFalse(try read(database).after.ownerOnly)
    }

    func testReaderReusesSPK1ClustersAcrossBatchRenumbering() throws {
        let database = try RecapDatabase(path: ":memory:")
        let store = SpeakerStore(database: database)
        func vector(_ axis: Int) -> [Float] { var v = [Float](repeating: 0, count: 256); v[axis] = 1; return v }
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path) VALUES(1,60,180,'fixture.opuslog')")
        }
        _ = try store.commit(segmentID: 1, batchStart: 60_000, turns: [
            .init(start: 60_000, end: 80_000, label: "S1", embedding: vector(0), loudness: -20),
            .init(start: 80_000, end: 100_000, label: "S2", embedding: vector(1), loudness: -20)
        ], through: 120_000, expectedForgetRevision: 0)
        _ = try store.commit(segmentID: 1, batchStart: 120_000, turns: [
            .init(start: 120_000, end: 140_000, label: "S2", embedding: vector(0), loudness: -20),
            .init(start: 140_000, end: 180_000, label: "S1", embedding: vector(1), loudness: -20)
        ], through: 180_000, expectedForgetRevision: 0)
        let evidence = try read(database)
        XCTAssertEqual(evidence.before.speakers.count, 2)
        XCTAssertEqual(evidence.before.speakers, evidence.after.speakers)
        XCTAssertFalse(evidence.after.ownerOnly, "Loudest or batch-label matching cannot invent an owner")
        XCTAssertFalse(evidence.supportsInteractionChange)
    }
}

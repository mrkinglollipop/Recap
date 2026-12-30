import XCTest
import GRDB
@testable import Recap

/// RS1: mark only the unstable label as mixed, not its whole batch. Mixed turns stay with their batch voice
/// rather than becoming one numbered speaker per line. Audio marked by the older rule is repaired once.
final class RS1MixedSpeakerTests: XCTestCase {
    struct Fixture {
        let repository: TranscriptRepository
        var database: RecapDatabase { repository.database }
        let store: SpeakerStore
        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int {
            try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! }
        }
        func conversation(start: Int64, end: Int64) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-17','closed')", arguments: [start, end])
                return db.lastInsertedRowID
            }
        }
        func segment() throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["v/1000-\(UUID().uuidString).opuslog"])
                return db.lastInsertedRowID
            }
        }
        @discardableResult
        func commit(_ turns: [SpeakerStore.NewTurn], at start: Int64 = 0) throws -> [Int64] {
            try store.commit(segmentID: try segment(), batchStart: start, turns: turns,
                             through: turns.map(\.end).max() ?? start, expectedForgetRevision: 0)
        }
        func mixed(_ ids: [Int64]) throws -> Set<Int64> {
            Set(try database.queue.read { db in
                try Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE mixed_clip=1 AND id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                                   arguments: StatementArguments(ids))
            })
        }
    }
    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        let store = SpeakerStore(database: repository.database)
        store.processingEnabled = { false }
        return Fixture(repository: repository, store: store)
    }
    private func vector(_ axis: Int, toward: Int? = nil, cosine: Float = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = cosine
        if let toward { v[toward] = (1 - cosine * cosine).squareRoot() }
        return v
    }
    private func turn(_ label: String, _ start: Int64, _ seconds: Int64, _ embedding: [Float]?) -> SpeakerStore.NewTurn {
        SpeakerStore.NewTurn(start: start, end: start + seconds * 1_000, label: label, embedding: embedding, loudness: -20)
    }
    /// A steady talker (S1) and a singer the diarizer gave one label to (S2), alternating.
    private func talkerAndSinger() -> [SpeakerStore.NewTurn] {
        (0..<6).flatMap { index -> [SpeakerStore.NewTurn] in
            let at = Int64(index) * 8_000
            return [turn("S1", at, 4, vector(0, toward: 1 + index, cosine: 0.95)), turn("S2", at + 4_000, 4, vector(20 + index))]
        }
    }

    func testOnlyTheUnstableLabelIsNonPerson() {
        let labels = VoiceQuality.nonPersonLabels(talkerAndSinger())
        XCTAssertEqual(labels, ["S2"], "the steady talker beside a singer is still a person")
    }

    func testTurnsAnotherVoiceTalksOverDoNotMakeTheirLabelUnstable() {
        // Three clean turns of one voice, and three of the same label blended by S2 talking over them.
        var turns = (0..<3).map { turn("S1", Int64($0) * 10_000, 4, vector(0, toward: 1 + $0, cosine: 0.95)) }
        for index in 0..<3 {
            let at = 40_000 + Int64(index) * 10_000
            turns.append(turn("S1", at, 4, vector(30 + index)))
            turns.append(turn("S2", at + 1_000, 2, vector(5, toward: 6 + index, cosine: 0.95)))
        }
        XCTAssertTrue(VoiceQuality.nonPersonLabels(turns).isEmpty)
    }

    func testCommitMarksOnlyTheUnstableLabelAndShowsTwoSpeakersNotOnePerTurn() throws {
        let f = try makeFixture()
        let ids = try f.commit(talkerAndSinger())
        let turns = try f.database.queue.read { db in try f.store.turns(db, ids: ids) }
        let singer = Set(turns.filter { $0.label == "S2" }.map(\.id)), talker = Set(turns.filter { $0.label == "S1" }.map(\.id))
        XCTAssertEqual(try f.mixed(ids), singer)
        let conversation = try f.conversation(start: 0, end: 48_000)
        let speakers = try f.store.speakers(conversationID: conversation)
        XCTAssertEqual(speakers.count, 2, "one talker and one mixed voice, not one speaker per turn")
        XCTAssertEqual(Set(try XCTUnwrap(speakers.first { !Set($0.turnIDs).isDisjoint(with: talker) }).turnIDs), talker)
        XCTAssertEqual(Set(try XCTUnwrap(speakers.first { !Set($0.turnIDs).isDisjoint(with: singer) }).turnIDs), singer)
    }

    func testAnOverlappedTurnStaysWithItsOwnVoice() throws {
        let f = try makeFixture()
        let ids = try f.commit([
            turn("S1", 0, 6, vector(0, toward: 1, cosine: 0.95)),
            turn("S2", 6_000, 6, vector(9, toward: 10, cosine: 0.95)),
            turn("S1", 12_000, 4, vector(0, toward: 2, cosine: 0.95)),
            turn("S2", 13_000, 2, vector(9, toward: 11, cosine: 0.95)),  // talks over half of the S1 turn
            turn("S1", 20_000, 6, vector(0, toward: 3, cosine: 0.95)),
        ])
        let overlapped = ids[2]
        XCTAssertTrue(try f.mixed(ids).contains(overlapped), "precondition: the quarter-overlap rule marks it")
        let conversation = try f.conversation(start: 0, end: 26_000)
        let speakers = try f.store.speakers(conversationID: conversation)
        XCTAssertEqual(speakers.count, 2)
        XCTAssertTrue(try XCTUnwrap(speakers.first { $0.turnIDs.contains(ids[0]) }).turnIDs.contains(overlapped))
    }

    func testRepairGivesBackVoicesTheOldWholeBatchRuleMarkedOnce() throws {
        let f = try makeFixture()
        let ids = try f.commit(talkerAndSinger())
        // The legacy rule left the whole batch mixed and unclustered.
        try f.database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1,voice_cluster=NULL") }
        try f.database.queue.write { try f.store.repairWholeBatchMixedOnce($0) }
        let turns = try f.database.queue.read { db in try f.store.turns(db, ids: ids) }
        let singer = Set(turns.filter { $0.label == "S2" }.map(\.id))
        XCTAssertEqual(try f.mixed(ids), singer, "the talker is clean again; the singer stays mixed")
        XCTAssertEqual(try f.count("SELECT COUNT(DISTINCT voice_cluster) FROM speaker_turn WHERE batch_label='S1' AND voice_cluster IS NOT NULL AND training_blocked=0"), 1,
                       "the talker is one library voice again")
        // Once: a later mark (the owner's or a new rule's) is not undone by another pass.
        try f.database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET mixed_clip=1 WHERE batch_label='S1'") }
        try f.database.queue.write { try f.store.repairWholeBatchMixedOnce($0) }
        XCTAssertEqual(try f.mixed(ids).count, ids.count)
    }

    func testRepairLeavesBatchesTheOwnerMarkedMixed() throws {
        let f = try makeFixture()
        let ids = try f.commit(talkerAndSinger())
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1,voice_cluster=NULL")
            try db.execute(sql: "UPDATE speaker_turn SET mixed_original=X'7B7D' WHERE id=?", arguments: [ids[0]])
        }
        try f.database.queue.write { try f.store.repairWholeBatchMixedOnce($0) }
        XCTAssertEqual(try f.mixed(ids).count, ids.count)
    }

    // MARK: VM1, a named person whose voice varies within a recording

    /// One speaker changes their delivery depending on whom they address. Half their turns sit far from the
    /// label's center, but every turn still leans toward their enrolled voice (axis 0).
    private func speakerWithVariableTurns() -> [SpeakerStore.NewTurn] {
        (0..<6).flatMap { index -> [SpeakerStore.NewTurn] in
            let at = Int64(index) * 8_000
            let speaker = index.isMultiple(of: 2) ? vector(0, toward: 1 + index, cosine: 0.9) : vector(0, toward: 1 + index, cosine: 0.3)
            return [turn("S1", at, 4, speaker), turn("S2", at + 4_000, 4, vector(40, toward: 41 + index, cosine: 0.95))]
        }
    }
    private func enroll(_ f: Fixture, name: String, _ embedding: [Float]) throws -> Int64 {
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(name,aliases) VALUES(?,'[]')", arguments: [name])
            let person = db.lastInsertedRowID
            let profile = try f.store.ensureProfile(db, personID: person)
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,40,0)",
                           arguments: [profile, VoiceMath.encode(embedding)])
            return person
        }
    }

    func testAnUnstableLabelThatMatchesANamedPersonIsThatPersonNotMedia() throws {
        let samples = speakerWithVariableTurns()
        XCTAssertEqual(VoiceQuality.nonPersonLabels(samples), ["S1"], "precondition: without profiles the speaker fails the stability test")
        let known = VoiceQuality.KnownVoices(voices: [(vector(0), true)], threshold: 0.6, margin: 0.05)
        XCTAssertTrue(VoiceQuality.nonPersonLabels(samples, people: known).isEmpty, "the speaker's profile keeps her a person")
        let media = VoiceQuality.KnownVoices(voices: [(vector(0), false)], threshold: 0.6, margin: 0.05)
        XCTAssertEqual(VoiceQuality.nonPersonLabels(samples, people: media), ["S1"], "a TV profile never vouches for a label")
        let stranger = VoiceQuality.KnownVoices(voices: [(vector(30), true)], threshold: 0.6, margin: 0.05)
        XCTAssertEqual(VoiceQuality.nonPersonLabels(samples, people: stranger), ["S1"], "an unrelated person does not either")
        XCTAssertEqual(VoiceQuality.nonPersonLabels(talkerAndSinger(), people: known), ["S2"], "a singer stays media")
    }

    func testNewAudioOfANamedPersonIsMatchedNotGreyed() throws {
        let f = try makeFixture()
        let nora = try enroll(f, name: "Nora", vector(0))
        let ids = try f.commit(speakerWithVariableTurns())
        let turns = try f.database.queue.read { db in try f.store.turns(db, ids: ids) }
        let speaker = turns.filter { $0.label == "S1" }
        XCTAssertTrue(try f.mixed(speaker.map(\.id)).isEmpty, "her turns stay clean")
        XCTAssertTrue(speaker.contains { $0.personID == nora }, "and the clear ones are named Nora")
    }

    func testRepairGivesBackANamedPersonTheStabilityTestMarkedOnce() throws {
        let f = try makeFixture()
        let ids = try f.commit(speakerWithVariableTurns())
        let speakerIDs = try f.database.queue.read { db in try f.store.turns(db, ids: ids) }.filter { $0.label == "S1" }.map(\.id)
        XCTAssertEqual(try f.mixed(speakerIDs).count, speakerIDs.count, "precondition: with no profile yet, the speaker was greyed")
        // RS1 already ran. Her voice is enrolled later.
        try f.database.queue.write { try $0.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'on')", arguments: [SpeakerStore.wholeBatchMixedRepairKey]) }
        let nora = try enroll(f, name: "Nora", vector(0))
        try f.database.queue.write { try f.store.repairWholeBatchMixedOnce($0) }
        XCTAssertTrue(try f.mixed(speakerIDs).isEmpty, "the VM1 pass gives her turns back")
        let named = try f.count("SELECT COUNT(*) FROM speaker_turn WHERE person_id=? AND batch_label='S1'", [nora])
        XCTAssertGreaterThan(named, 0, "and matches them to Nora")
    }

    /// Codex review on #256: a group's labels shown as one greyed speaker are never named as one person.
    func testSeveralMixedVoicesShownAsOneAreNeverOfferedForNaming() throws {
        let f = try makeFixture()
        let ids = try f.commit((0..<12).map { index in turn("S\(index % 4)", Int64(index) * 2_000, 2, vector(60 + index)) })
        XCTAssertEqual(try f.mixed(ids).count, ids.count, "precondition: the mixed-voice rule marks every label")
        let speakers = try f.store.speakers(conversationID: try f.conversation(start: 0, end: 24_000))
        XCTAssertEqual(speakers.count, 1)
        XCTAssertTrue(speakers[0].spansSeveralVoices)
    }
}


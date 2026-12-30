import XCTest
import GRDB
@testable import Recap

/// MX1: the diarizer can group the wearer's speech and TV audio into one mixed voice. Clean turns that clearly
/// match a named person are named without training, and the TV turns stay set aside.
final class MX1MixedVoiceTurnTests: XCTestCase {
    struct Fixture {
        let repository: TranscriptRepository
        var database: RecapDatabase { repository.database }
        let store: SpeakerStore
        func segment() throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["v/1000-\(UUID().uuidString).opuslog"])
                return db.lastInsertedRowID
            }
        }
        @discardableResult
        func commit(_ turns: [SpeakerStore.NewTurn], segment: Int64? = nil) throws -> (segment: Int64, ids: [Int64]) {
            let id = try segment ?? self.segment()
            return (id, try store.commit(segmentID: id, batchStart: 0, turns: turns, through: turns.map(\.end).max() ?? 0, expectedForgetRevision: 0))
        }
        func rows(_ ids: [Int64]) throws -> [Int64: Row] {
            try database.queue.read { db in
                Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                                                                   arguments: StatementArguments(ids)).map { ($0["id"] as Int64, $0) })
            }
        }
        func person(_ name: String, isSelf: Bool = false, _ embedding: [Float]) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO person(name,aliases,is_self) VALUES(?,'[]',?)", arguments: [name, isSelf])
                let person = db.lastInsertedRowID
                let profile = try store.ensureProfile(db, personID: person)
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,40,0)",
                               arguments: [profile, VoiceMath.encode(embedding)])
                return person
            }
        }
        func tv(_ embedding: [Float]) throws {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO voice_profile(person_id,kind,reason,created_at,updated_at) VALUES(NULL,'non_person','media',0,0)")
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,40,0)",
                               arguments: [db.lastInsertedRowID, VoiceMath.encode(embedding)])
            }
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
    private func turn(_ label: String, _ start: Int64, _ milliseconds: Int64, _ embedding: [Float]?) -> SpeakerStore.NewTurn {
        SpeakerStore.NewTurn(start: start, end: start + milliseconds, label: label, embedding: embedding, loudness: -20)
    }
    /// S1 is a steady other voice (axis 40). S2 mixes eight varied TV turns with two wearer turns (axis 0).
    /// S2 fails the stability test and as a whole is too far from the wearer's profile to match.
    private func wearerInsideTV(wearerAt: [Int] = [2, 6], wearerMilliseconds: Int64 = 4_000) -> [SpeakerStore.NewTurn] {
        var turns: [SpeakerStore.NewTurn] = []
        var tvAxis = 100
        for index in 0..<10 {
            let at = Int64(index) * 10_000
            turns.append(turn("S1", at, 4_000, vector(40, toward: 41 + index, cosine: 0.95)))
            if wearerAt.contains(index) {
                turns.append(turn("S2", at + 5_000, wearerMilliseconds, vector(0, toward: 10 + index, cosine: 0.9)))
            } else {
                turns.append(turn("S2", at + 5_000, 4_000, vector(tvAxis))); tvAxis += 1
            }
        }
        return turns
    }
    private func wearerIDs(_ f: Fixture, _ ids: [Int64]) throws -> [Int64] {
        try f.rows(ids).values.filter { row in
            (row["batch_label"] as String) == "S2" && VoiceMath.decode(row["embedding"] as Data)[0] > 0.5
        }.map { $0["id"] as Int64 }.sorted()
    }

    func testTheWearersOwnTurnsInsideATVVoiceAreNamedAndTheTVStaysSetAside() throws {
        let f = try makeFixture()
        let me = try f.person("Me", isSelf: true, vector(0))
        let (segment, ids) = try f.commit(wearerInsideTV())
        let rows = try f.rows(ids)
        let mine = try wearerIDs(f, ids)
        XCTAssertEqual(mine.count, 2)
        for id in mine {
            XCTAssertEqual(rows[id]?["person_id"] as Int64?, me)
            XCTAssertEqual(rows[id]?["mixed_clip"] as Bool?, false)
            XCTAssertEqual(rows[id]?["training_blocked"] as Bool?, true, "a turn from a set-aside voice never teaches a profile")
            XCTAssertGreaterThanOrEqual(rows[id]?["confidence"] as Double? ?? 0, VoiceLabels.sureAt)
        }
        let tv = rows.values.filter { ($0["batch_label"] as String) == "S2" && !mine.contains($0["id"] as Int64) }
        XCTAssertEqual(tv.count, 8)
        XCTAssertTrue(tv.allSatisfy { ($0["mixed_clip"] as Bool) && ($0["person_id"] as Int64?) == nil }, "the TV stays set aside")
        XCTAssertEqual(try f.database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM voice_sample WHERE turn_id IN (\(mine.map(String.init).joined(separator: ",")))")!
        }, 0, "nothing of the set-aside voice is learned")
        // The recap writer sees the wearer for their line.
        let start = rows[mine[0]]!["start_time"] as Int64, end = rows[mine[0]]!["end_time"] as Int64
        let speaker = try f.database.queue.read { db in try RollupInputBuilder.speaker(db, segment: segment, start: start, end: end) }
        XCTAssertEqual(speaker, .owner)
    }

    func testShortOverlappedOrUnclearTurnsStaySetAside() throws {
        let f = try makeFixture()
        _ = try f.person("Me", isSelf: true, vector(0))
        var turns = wearerInsideTV()
        turns[5] = turn("S2", 25_000, 1_500, vector(0, toward: 12, cosine: 0.9))  // too short to judge alone
        turns.append(turn("S3", 65_500, 3_000, vector(70)))                        // talks over the wearer's turn at 65 s
        let unclear = turn("S2", 105_000, 4_000, vector(0, toward: 13, cosine: 0.7))  // approaches the wearer's profile, below the threshold
        turns.append(unclear)
        let (_, ids) = try f.commit(turns)
        XCTAssertTrue(try f.rows(ids).values.filter { ($0["batch_label"] as String) == "S2" }.allSatisfy { ($0["person_id"] as Int64?) == nil })
    }

    func testANotAPersonProfileNeverNamesATurnAndTwoPeopleInOneVoiceNameNone() throws {
        let f = try makeFixture()
        try f.tv(vector(0))
        let (_, ids) = try f.commit(wearerInsideTV())
        XCTAssertTrue(try f.rows(ids).values.allSatisfy { ($0["person_id"] as Int64?) == nil }, "a match to the TV profile is not a person")

        let g = try makeFixture()
        _ = try g.person("Me", isSelf: true, vector(0))
        _ = try g.person("Nora", vector(1))
        var turns = wearerInsideTV(wearerAt: [2])
        turns[13] = turn("S2", 65_000, 4_000, vector(1, toward: 30, cosine: 0.9))  // her line in the same TV voice
        let (_, other) = try g.commit(turns)
        XCTAssertTrue(try g.rows(other).values.filter { ($0["batch_label"] as String) == "S2" }.allSatisfy { ($0["person_id"] as Int64?) == nil })
    }

    func testRepairNamesOldTurnsOnceAndLeavesTheOwnersMixedAnswerAlone() throws {
        let f = try makeFixture()
        let (_, ids) = try f.commit(wearerInsideTV())          // before the wearer's voice is known: all of S2 is set aside
        let (_, marked) = try f.commit(wearerInsideTV())
        try f.database.queue.write { db in                     // the owner marks the voice mixed on the second recording
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1,mixed_original=X'7B7D' WHERE id=?", arguments: [marked[0]])
        }
        let me = try f.person("Me", isSelf: true, vector(0))
        try f.database.queue.write { try f.store.repairWholeBatchMixedOnce($0) }
        let mine = try wearerIDs(f, ids)
        XCTAssertTrue(try f.rows(mine).values.allSatisfy { ($0["person_id"] as Int64?) == me && ($0["training_blocked"] as Bool) })
        XCTAssertTrue(try f.rows(try wearerIDs(f, marked)).values.allSatisfy { ($0["person_id"] as Int64?) == nil }, "his Mixed answer settles it")
        // Once: a "Not them" afterwards is not undone by another pass.
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL,mixed_clip=1 WHERE id=?", arguments: [mine[0]])
            try f.store.repairWholeBatchMixedOnce(db)
        }
        XCTAssertNil(try f.rows([mine[0]])[mine[0]]?["person_id"] as Int64?)
    }

    // MARK: LT1, naming one line of a set-aside voice

    func testNamingOneLineOfAMixedVoiceNamesOnlyThatLineAndLearnsNothing() throws {
        let f = try makeFixture()
        let (segment, ids) = try f.commit(wearerInsideTV())       // no profile yet: all of S2 stays set aside
        let conversation = try f.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(0,120000,'2026-12-07','closed')")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO person(name,aliases,is_self) VALUES('Me','[]',1)")
            return id
        }
        let me = try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE is_self=1")! }
        let mine = try wearerIDs(f, ids)
        let before = try f.rows(ids)
        XCTAssertTrue(before.values.filter { ($0["batch_label"] as String) == "S2" }.allSatisfy { ($0["mixed_clip"] as Bool) })
        // A short line at 25–29 s.
        let line = TranscriptChunk(id: 7, segmentID: segment, start: 25.2, end: 28.8, text: "Try this.", audioPath: "")
        let change = try f.store.tagLine(line, conversationID: conversation, as: me)

        let after = try f.rows(ids)
        let named = after.values.filter { ($0["person_id"] as Int64?) != nil }.map { $0["id"] as Int64 }
        XCTAssertEqual(named, [mine[0]], "only the line's own turn is named")
        XCTAssertEqual(after[mine[0]]?["assignment"] as String?, "owner")
        XCTAssertEqual(after[mine[0]]?["training_blocked"] as Bool?, true)
        XCTAssertTrue(after.values.filter { ($0["batch_label"] as String) == "S2" && ($0["id"] as Int64) != mine[0] }.allSatisfy { ($0["mixed_clip"] as Bool) },
                      "the rest of the voice, TV included, stays set aside")
        XCTAssertEqual(try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM voice_sample")! }, 0, "nothing is learned")
        let speaker = try f.database.queue.read { db in try RollupInputBuilder.speaker(db, segment: segment, start: 25_000, end: 29_000) }
        XCTAssertEqual(speaker, .owner, "the recap writer sees him")

        try f.store.undo(change)
        let undone = try f.rows(ids)
        for id in ids {
            XCTAssertEqual(undone[id]?["person_id"] as Int64?, before[id]?["person_id"] as Int64?)
            XCTAssertEqual(undone[id]?["mixed_clip"] as Bool?, before[id]?["mixed_clip"] as Bool?)
            XCTAssertEqual(undone[id]?["training_blocked"] as Bool?, before[id]?["training_blocked"] as Bool?)
        }
    }

    func testALineOfANamedVoiceIsNotRenamedThisWay() throws {
        let f = try makeFixture()
        let me = try f.person("Me", isSelf: true, vector(0))
        let (segment, _) = try f.commit(wearerInsideTV())
        let conversation = try f.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(0,120000,'2026-12-07','closed')")
            return db.lastInsertedRowID
        }
        // S1's line at 0-4 s is a steady, unmixed voice: naming it goes through Who Is This, not a line tag.
        let line = TranscriptChunk(id: 8, segmentID: segment, start: 0.5, end: 3.5, text: "Hello.", audioPath: "")
        XCTAssertThrowsError(try f.store.tagLine(line, conversationID: conversation, as: me))
    }

    // MARK: Codex review of #760/#761

    func testAClearVoiceOfThePersonIsStillNamedBesideTurnsNamedInsideTheTVVoice() throws {
        let f = try makeFixture()
        let me = try f.person("Me", isSelf: true, vector(0))
        // S1 is also the wearer and matches more clearly than their turns inside the TV voice.
        let turns = wearerInsideTV().map { new in
            new.label == "S1" ? turn("S1", new.start, new.end - new.start, vector(0, toward: 41 + Int(new.start / 10_000), cosine: 0.95)) : new
        }
        let (_, ids) = try f.commit(turns)
        let rows = try f.rows(ids)
        let clear = rows.values.filter { ($0["batch_label"] as String) == "S1" }
        XCTAssertEqual(clear.count, 10)
        XCTAssertTrue(clear.allSatisfy { ($0["person_id"] as Int64?) == me }, "a turn named inside the TV voice reserves no label")
        for id in try wearerIDs(f, ids) { XCTAssertEqual(rows[id]?["person_id"] as Int64?, me) }
    }

    private func conversation(_ f: Fixture) throws -> Int64 {
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(0,120000,'2026-12-07','closed')")
            return db.lastInsertedRowID
        }
    }
    /// The person each turn reads as on the transcript and in the recap writer's input (its speaker unit's person).
    private func shownPerson(_ f: Fixture, conversation: Int64) throws -> [Int64: Int64?] {
        try f.database.queue.read { db in
            let speakers = try f.store.speakers(db, turns: f.store.turns(db, conversationID: conversation))
            var shown: [Int64: Int64?] = [:]
            for speaker in speakers { for id in speaker.turnIDs { shown[id] = speaker.personID } }
            return shown
        }
    }

    func testTheTVLeftInAVoiceNeverReadsAsThePersonOneOfItsTurnsWasNamedAs() throws {
        let f = try makeFixture()
        let conversation = try conversation(f)
        let me = try f.person("Me", isSelf: true, vector(0))
        let (_, ids) = try f.commit(wearerInsideTV())
        let mine = try wearerIDs(f, ids)
        let shown = try shownPerson(f, conversation: conversation)
        let tv = try f.rows(ids).values.filter { ($0["batch_label"] as String) == "S2" && !mine.contains($0["id"] as Int64) }.map { $0["id"] as Int64 }
        XCTAssertEqual(tv.count, 8)
        for id in mine { XCTAssertEqual(shown[id] ?? nil, me) }
        for id in tv { XCTAssertNil(shown[id] ?? nil, "a TV turn must not join the speaker of the turn named beside it") }
    }

    func testALineTagNamesNoOtherLineAndNoOtherVoice() throws {
        let f = try makeFixture()
        let conversation = try conversation(f)
        let me = try f.person("Me", isSelf: true, vector(0))
        // The wearer's two lines match below 0.75, so the whole voice stays set aside.
        var turns = wearerInsideTV()
        turns[5] = turn("S2", 25_000, 4_000, vector(0, toward: 12, cosine: 0.7))
        turns[13] = turn("S2", 65_000, 4_000, vector(0, toward: 16, cosine: 0.7))
        let (segment, ids) = try f.commit(turns)
        // Another steady voice in this conversation clears the in-conversation bar (0.5) but not the match bar (0.6).
        // Only a carry-over from the owner's tag can name it.
        let (_, other) = try f.commit((0..<4).map { turn("S1", Int64($0) * 20_000 + 2_000, 4_000, vector(0, toward: 60, cosine: 0.55)) })
        XCTAssertTrue(try f.rows(other).values.allSatisfy { ($0["person_id"] as Int64?) == nil })

        let line = TranscriptChunk(id: 9, segmentID: segment, start: 25.2, end: 28.8, text: "Try this.", audioPath: "")
        try f.store.tagLine(line, conversationID: conversation, as: me)
        let rows = try f.rows(ids)
        let tagged = rows.values.filter { ($0["person_id"] as Int64?) != nil }.map { $0["id"] as Int64 }
        XCTAssertEqual(tagged.count, 1)
        let shown = try shownPerson(f, conversation: conversation)
        for row in rows.values where (row["batch_label"] as String) == "S2" && !tagged.contains(row["id"] as Int64) {
            XCTAssertNil(shown[row["id"] as Int64] ?? nil, "the rest of the voice, his other line and the TV, stays unnamed")
        }
        XCTAssertTrue(try f.rows(other).values.allSatisfy { ($0["person_id"] as Int64?) == nil }, "This line only: no carry-over")
        for id in other { XCTAssertNil(shown[id] ?? nil) }
    }
}

import XCTest
import GRDB
@testable import Recap

/// Issue 150: one person split across two library voice clusters (centroids 0.5–0.7 apart) is still one person in a
/// conversation. Tagging one names the other (auto); a voice under 0.5, a rejected voice, or a voice the diarizer
/// separated in a shared batch stays Unknown; Undo takes both back; a later library rematch keeps the carried name.
final class VoiceCarryOverTests: XCTestCase {
    struct Fixture {
        let repository: TranscriptRepository
        var database: RecapDatabase { repository.database }
        let store: SpeakerStore
        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int {
            try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! }
        }
        func person(_ name: String) throws -> Int64 {
            try database.queue.write { db in try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name]); return db.lastInsertedRowID }
        }
        func conversation(start: Int64, end: Int64) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-16','closed')", arguments: [start, end])
                return db.lastInsertedRowID
            }
        }
        /// One batch, one 12 s turn per voice, all equally loud (so the owner is never learned here).
        @discardableResult
        func batch(at start: Int64, _ voices: [[Float]], labels: [String]? = nil) throws -> [Int64] {
            let segment = try database.queue.write { db -> Int64 in
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["v/1000-\(UUID().uuidString).opuslog"])
                return db.lastInsertedRowID
            }
            let turns = voices.enumerated().map { index, vector in
                SpeakerStore.NewTurn(start: start + Int64(index) * 12_000, end: start + Int64(index + 1) * 12_000, label: labels?[index] ?? "S\(index + 1)", embedding: vector, loudness: -20)
            }
            return try store.commit(segmentID: segment, batchStart: start, turns: turns, through: start + Int64(voices.count) * 12_000, expectedForgetRevision: 0)
        }
        func cluster(_ turn: Int64) throws -> Int64? {
            try database.queue.read { try Int64.fetchOne($0, sql: "SELECT voice_cluster FROM speaker_turn WHERE id=?", arguments: [turn]) }
        }
        func speaker(_ conversation: Int64, containing turn: Int64) throws -> ConversationSpeaker {
            try XCTUnwrap(try store.speakers(conversationID: conversation).first { $0.turnIDs.contains(turn) })
        }
        func diagnostic(_ conversation: Int64, containing turn: Int64) throws -> SpeakerStore.SpeakerUnitDiagnostic {
            try XCTUnwrap(try store.diagnostics(conversationID: conversation).first { $0.turnIDs.contains(turn) })
        }
    }
    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        return Fixture(repository: repository, store: SpeakerStore(database: repository.database))
    }
    private func vector(_ axis: Int, toward: Int? = nil, cosine: Float = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = cosine
        if let toward { v[toward] = (1 - cosine * cosine).squareRoot() }
        return v
    }
    /// The next batch, 10 minutes later: the same conversation, a different diarizer pass.
    private let later: Int64 = 600_000

    /// Dana (S1) and a guest (S2) in the first batch; `split` (Dana again, `cosine` away) alone in the second.
    private func splitConversation(_ f: Fixture, cosine: Float) throws -> (conversation: Int64, original: Int64, guest: Int64, split: Int64) {
        let first = try f.batch(at: 0, [vector(0), vector(5)])
        let second = try f.batch(at: later, [vector(0, toward: 1, cosine: cosine)])
        let conversation = try f.conversation(start: 0, end: later + 12_000)
        return (conversation, first[0], first[1], second[0])
    }

    func testTaggingOneHalfOfASplitVoiceNamesTheOtherHalfAuto() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        let c = try splitConversation(f, cosine: 0.55)
        XCTAssertNotEqual(try f.cluster(c.original), try f.cluster(c.split), "0.55 is under the library clustering bar: two Unknowns")
        XCTAssertNil(try f.speaker(c.conversation, containing: c.split).personID)

        _ = try f.store.assign(try f.speaker(c.conversation, containing: c.original), to: dana)
        let split = try f.speaker(c.conversation, containing: c.split)
        XCTAssertEqual(split.personID, dana, "the same person's other Unknown voice in this conversation is named too")
        XCTAssertEqual(split.turnIDs.sorted(), [c.original, c.split].sorted(), "both halves are now one speaker")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND assignment='auto' AND owner_confirmed=0", [c.split]), 1,
                       "a carried name is an automatic match, never an owner confirmation")
        XCTAssertNil(try f.speaker(c.conversation, containing: c.guest).personID, "a different voice stays Unknown")
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample WHERE turn_id=? AND kind='tagged'", [c.split]), 0, "never a tagged sample")

        // A later library-wide rematch (any other edit) keeps the carried name: it is derived again, not lost.
        try f.database.queue.write { try f.store.rematch($0) }
        XCTAssertEqual(try f.speaker(c.conversation, containing: c.split).personID, dana)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND assignment='auto'", [c.split]), 1)
    }

    func testAVoiceUnderTheConversationBarStaysUnknownAndTheReadoutSaysWhy() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        let c = try splitConversation(f, cosine: 0.45)
        _ = try f.store.assign(try f.speaker(c.conversation, containing: c.original), to: dana)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.split).personID)
        let readout = try f.diagnostic(c.conversation, containing: c.split)
        XCTAssertEqual(readout.outcome, .belowThreshold)
        XCTAssertEqual(readout.top.first?.personID, dana)
        XCTAssertEqual(readout.top.first?.score ?? 0, 0.45, accuracy: 0.01)
        let splitCluster = try XCTUnwrap(try f.cluster(c.split))
        XCTAssertEqual(readout.clusters, [splitCluster])
        XCTAssertEqual(try f.diagnostic(c.conversation, containing: c.original).outcome, .tagged)
    }

    func testARejectedVoiceStaysUnknownWhenThePersonIsTaggedAgain() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        let c = try splitConversation(f, cosine: 0.55)
        _ = try f.store.assign(try f.speaker(c.conversation, containing: c.original), to: dana)
        XCTAssertEqual(try f.speaker(c.conversation, containing: c.split).personID, dana)
        // Rejecting the carried match sends the voice back to Unknown and keeps it there.
        let carried = try f.store.speakers(conversationID: c.conversation).first { $0.personID == dana }
        let notHer = try XCTUnwrap(carried)
        let half = ConversationSpeaker(number: notHer.number, turnIDs: [c.split], personID: dana, personName: nil, isOwner: false,
                                       assignment: .auto, confidence: notHer.confidence, seconds: 12, firstStart: later)
        try f.store.notThem(half)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.split).personID)
        _ = try f.store.assign(try f.speaker(c.conversation, containing: c.original), to: dana)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.split).personID, "a rejection outlives the next tag")
        XCTAssertEqual(try f.diagnostic(c.conversation, containing: c.split).outcome, .rejected)
    }

    func testAVoiceTheDiarizerSeparatedInTheSameBatchStaysUnknown() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        // Two labels of one batch are two people, however close their voices.
        let batch = try f.batch(at: 0, [vector(0), vector(0, toward: 1, cosine: 0.55)])
        let conversation = try f.conversation(start: 0, end: 24_000)
        _ = try f.store.assign(try f.speaker(conversation, containing: batch[0]), to: dana)
        XCTAssertNil(try f.speaker(conversation, containing: batch[1]).personID)
        XCTAssertEqual(try f.diagnostic(conversation, containing: batch[1]).outcome, .sharedBatch)
    }

    func testUndoRestoresBothVoices() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        let c = try splitConversation(f, cosine: 0.55)
        let change = try f.store.assign(try f.speaker(c.conversation, containing: c.original), to: dana)
        XCTAssertEqual(try f.speaker(c.conversation, containing: c.split).personID, dana)
        try f.store.undo(change)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.original).personID)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.split).personID)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample"), 0)

        // Naming a group as a new person (VRB's exact undo) carries over and undoes the same way.
        let changes = try f.store.assign([try f.speaker(c.conversation, containing: c.original)], toNewPersonNamed: "Robin")
        let created = try XCTUnwrap(changes.first?.personID)
        XCTAssertEqual(try f.speaker(c.conversation, containing: c.split).personID, created)
        try f.store.undo(changes)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.original).personID)
        XCTAssertNil(try f.speaker(c.conversation, containing: c.split).personID)
    }

    /// Codex P2: the unit centroid picks the name, but each turn keeps its own score. Two turns whose deviations cancel
    /// out score 1.0 as a unit and only 0.55 each, so neither may reach the 0.75 bar for automatic training.
    func testCarriedTurnsKeepTheirOwnScoreAndNeverTrainTheProfile() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        let first = try f.batch(at: 0, [vector(0), vector(5)])
        // One diarizer label, two turns. Commit placeholder embeddings so the pair does not join Dana's library cluster
        // before tagging: the final pair's centroid matches Dana's voice.
        let pair = try f.batch(at: later, [vector(9), vector(9)], labels: ["S1", "S1"])
        let side = (1 - Float(0.55) * Float(0.55)).squareRoot()
        let up = vector(0, toward: 1, cosine: 0.55)
        var down = up
        down[1] = -side
        try f.database.queue.write { db in
            for (turn, embedding) in zip(pair, [up, down]) {
                try db.execute(sql: "UPDATE speaker_turn SET embedding=? WHERE id=?", arguments: [VoiceMath.encode(embedding), turn])
            }
        }
        let conversation = try f.conversation(start: 0, end: later + 24_000)
        XCTAssertNotEqual(try f.cluster(pair[0]), try f.cluster(first[0]))

        _ = try f.store.assign(try f.speaker(conversation, containing: first[0]), to: dana)
        XCTAssertEqual(try f.speaker(conversation, containing: pair[0]).personID, dana, "the unit centroid (1.0) still names the pair")
        for turn in pair {
            let confidence = try XCTUnwrap(try f.database.queue.read { try Double.fetchOne($0, sql: "SELECT confidence FROM speaker_turn WHERE id=?", arguments: [turn]) })
            XCTAssertEqual(confidence, 0.55, accuracy: 0.01, "each carried turn keeps its own score, under the 0.75 training bar")
        }
        try f.database.queue.write { try f.store.rebuildAutomaticSamples($0) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample WHERE kind='owner_auto'"), 0, "weak turns never train the profile")
    }

    /// Codex P2: a voice carried as A, then a tag of B that makes B its best match. The library rematch clears A, and the
    /// carry-over is derived again for every person tagged in the conversation, so the voice ends up B, not Unknown.
    func testARetagOfAnotherPersonRenamesTheCarriedVoice() throws {
        let f = try makeFixture()
        let alex = try f.person("Alex")
        let blair = try f.person("Blair")
        let first = try f.batch(at: 0, [vector(0), vector(5)])
        // 0.51 to Alex's voice, 0.59 to Blair's: under the library bars, over the conversation bar.
        var voice = vector(0, cosine: 0.51)
        voice[5] = 0.59
        let rest: Float = 1 - 0.51 * 0.51 - 0.59 * 0.59
        voice[7] = rest.squareRoot()
        let carried = try f.batch(at: later, [voice])
        let conversation = try f.conversation(start: 0, end: later + 12_000)

        _ = try f.store.assign(try f.speaker(conversation, containing: first[0]), to: alex)
        XCTAssertEqual(try f.speaker(conversation, containing: carried[0]).personID, alex, "only Alex has a voice yet")
        _ = try f.store.assign(try f.speaker(conversation, containing: first[1]), to: blair)
        XCTAssertEqual(try f.speaker(conversation, containing: carried[0]).personID, blair, "the clearer match after Blair's tag")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND assignment='auto'", [carried[0]]), 1)
    }

    /// Codex P2: a conversation boundary inside a diarizer batch. Dana is tagged as S1 in the previous conversation.
    /// S2 of the same batch opens this one, so the diarizer has already distinguished the two voices.
    func testATagUnderAnotherLabelOfTheBatchInThePreviousConversationBlocksTheCarry() throws {
        let f = try makeFixture()
        let dana = try f.person("Dana")
        let batch = try f.batch(at: 0, [vector(0), vector(0, toward: 1, cosine: 0.55)])
        let again = try f.batch(at: later, [vector(0)])
        let previous = try f.conversation(start: 0, end: 11_000)
        let current = try f.conversation(start: 12_000, end: later + 12_000)
        XCTAssertFalse(try f.store.speakers(conversationID: current).contains { $0.turnIDs.contains(batch[0]) }, "S1 sits in the previous conversation")

        _ = try f.store.assign(try f.speaker(previous, containing: batch[0]), to: dana)
        _ = try f.store.assign(try f.speaker(current, containing: again[0]), to: dana)
        XCTAssertNil(try f.speaker(current, containing: batch[1]).personID, "the diarizer separated S2 from her in their shared batch")
        XCTAssertEqual(try f.diagnostic(current, containing: batch[1]).outcome, .sharedBatch)
    }
}

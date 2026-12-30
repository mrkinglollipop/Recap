import XCTest
import GRDB
@testable import Recap

/// VOICE2: one library voice ("Voice N") is one person. After the owner tags one of its batch voices, its other batch
/// voices that clearly match the person by batch centroid take the name, in earlier and later conversations, even when
/// each short turn alone sits under 0.6 (VR2: the batch voice decides, so rematch names them too). Unclear leftovers
/// are asked on the person's page.
final class VoiceClusterCarryTests: XCTestCase {
    private let hour: Int64 = 3_600_000
    private func makeFixture() throws -> VoiceClusterTests.Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        return VoiceClusterTests.Fixture(repository: repository, store: SpeakerStore(database: repository.database))
    }
    private func vector(_ axis: Int, toward: Int? = nil, cosine: Float = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = cosine
        if let toward { v[toward] = (1 - cosine * cosine).squareRoot() }
        return v
    }
    /// One batch voice ("S1") of two short turns, each 0.58 from axis 0 on its own, 0.71 together.
    @discardableResult
    private func noisyBatch(_ f: VoiceClusterTests.Fixture, at start: Int64) throws -> [Int64] {
        let segment = try f.segment()
        let turns = [SpeakerStore.NewTurn(start: start, end: start + 3_000, label: "S1", embedding: vector(0, toward: 1, cosine: 0.58), loudness: -20),
                     SpeakerStore.NewTurn(start: start + 4_000, end: start + 7_000, label: "S1", embedding: vector(0, toward: 2, cosine: 0.58), loudness: -20)]
        return try f.store.commit(segmentID: segment, batchStart: start, turns: turns, through: start + 7_000, expectedForgetRevision: 0)
    }
    private func person(_ f: VoiceClusterTests.Fixture, _ turn: Int64) throws -> Int64? {
        try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT person_id FROM speaker_turn WHERE id=?", arguments: [turn]) }
    }

    func testTagReachesEarlierClearBatchesOfTheSameVoiceAndSurvivesRematchAndUndo() throws {
        let f = try makeFixture(), dan = try f.person("Dan")
        let tagged = try f.batch(at: 0, [vector(0)])
        let earlier = try noisyBatch(f, at: 5 * hour)
        let c1 = try f.conversation(start: 0, end: 12_000)
        _ = try f.conversation(start: 5 * hour, end: 5 * hour + 7_000)
        XCTAssertEqual(try f.cluster(earlier[0]), try f.cluster(tagged[0]), "one library voice")
        XCTAssertNil(try person(f, earlier[0]))

        let change = try f.store.assign(try f.speaker(c1, containing: tagged[0]), to: dan)
        for turn in earlier { XCTAssertEqual(try person(f, turn), dan, "a clear batch of the tagged voice is carried") }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND assignment='auto'", [earlier[0], earlier[1]]), 2)
        XCTAssertEqual(try f.samples(dan), 1, "carried turns are never owner samples")

        try f.database.queue.write { try f.store.rematch($0) }
        for turn in earlier { XCTAssertEqual(try person(f, turn), dan, "the library rematch re-derives the carried name") }

        try f.store.undo(change)
        for turn in earlier + tagged { XCTAssertNil(try person(f, turn)) }
    }

    /// Codex audit: an enrollment edit's bounded rematch keeps carried names instead of dropping them for good.
    func testAnEnrollmentRematchKeepsCarriedNames() throws {
        let f = try makeFixture(), dan = try f.person("Dan")
        let tagged = try f.batch(at: 0, [vector(0)])
        let earlier = try noisyBatch(f, at: 5 * hour)
        let c1 = try f.conversation(start: 0, end: 12_000)
        _ = try f.conversation(start: 5 * hour, end: 5 * hour + 7_000)
        _ = try f.store.assign(try f.speaker(c1, containing: tagged[0]), to: dan)
        for turn in earlier { XCTAssertEqual(try person(f, turn), dan) }
        try f.store.rematchEnrollment(personID: dan)
        for turn in earlier { XCTAssertEqual(try person(f, turn), dan, "the enrollment rematch re-derives the carried name") }
    }
    func testNewAudioOfATaggedVoiceIsNamedWhenItArrives() throws {
        let f = try makeFixture(), dan = try f.person("Dan")
        let tagged = try f.batch(at: 0, [vector(0)])
        let c1 = try f.conversation(start: 0, end: 12_000)
        _ = try f.store.assign(try f.speaker(c1, containing: tagged[0]), to: dan)
        let later = try noisyBatch(f, at: 8 * hour)
        for turn in later { XCTAssertEqual(try person(f, turn), dan) }
    }

    func testAVoiceTheOwnerNamedAsTwoPeopleCarriesNothing() throws {
        let f = try makeFixture(), dan = try f.person("Dan"), ray = try f.person("Ray")
        let a = try f.batch(at: 0, [vector(0)])
        let b = try f.batch(at: 2 * hour, [vector(0, toward: 3, cosine: 0.99)])
        let open = try noisyBatch(f, at: 5 * hour)
        let ca = try f.conversation(start: 0, end: 12_000), cb = try f.conversation(start: 2 * hour, end: 2 * hour + 12_000)
        _ = try f.conversation(start: 5 * hour, end: 5 * hour + 7_000)
        XCTAssertEqual(Set([try f.cluster(a[0]), try f.cluster(b[0]), try f.cluster(open[0])]).count, 1)
        try f.store.tag(try f.speaker(ca, containing: a[0]), as: dan)
        try f.store.tag(try f.speaker(cb, containing: b[0]), as: ray)
        for turn in open { XCTAssertNil(try person(f, turn), "the owner split this voice between two people") }
    }

    func testARejectedPersonIsNeverCarried() throws {
        let f = try makeFixture(), dan = try f.person("Dan")
        let tagged = try f.batch(at: 0, [vector(0)])
        let earlier = try noisyBatch(f, at: 5 * hour)
        let c1 = try f.conversation(start: 0, end: 12_000)
        _ = try f.conversation(start: 5 * hour, end: 5 * hour + 7_000)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(?,?)", arguments: [earlier[0], dan])
        }
        _ = try f.store.assign(try f.speaker(c1, containing: tagged[0]), to: dan)
        for turn in earlier { XCTAssertNil(try person(f, turn)) }
    }
}

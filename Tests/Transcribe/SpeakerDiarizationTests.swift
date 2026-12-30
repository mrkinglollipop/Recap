import XCTest
import FluidAudio
import GRDB
@testable import Recap

/// Turns and real WeSpeaker embeddings FluidAudio produced on this Mac for the two-voice fixtures
/// (tools/dz1-harness over the decoded audio of Tests/Fixtures/speakers-*.frames).
struct SpeakerFixture {
    struct Turn { let label: String; let start: Double; let end: Double; let embedding: [Float] }
    let turns: [String: [Turn]]
    static func load() throws -> SpeakerFixture {
        let url = try XCTUnwrap(Bundle(for: SpeakerDiarizationTests.self).url(forResource: "speakers-embeddings", withExtension: "json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [[String: Any]]])
        return SpeakerFixture(turns: json.mapValues { $0.map {
            Turn(label: $0["label"] as! String, start: $0["start"] as! Double, end: $0["end"] as! Double,
                 embedding: ($0["embedding"] as! [Double]).map(Float.init))
        } })
    }
}

/// Replays the fixture's diarization for each batch it is given, in order, and records what it heard.
final class ReplayDiarizer: SpeakerDiarizing {
    var queue: [[SpeakerFixture.Turn]]
    var heard: [[Float]] = []
    var prepared = 0, released = 0
    var failPrepare = false
    /// SPK4: thrown by every `turns` call when set (a model failing on its own, not on the audio).
    var failTurns: Error?
    var failTurnCalls: Set<Int> = []
    var turnCallErrors: [Int: Error] = [:]
    var turnCalls = 0
    init(_ queue: [[SpeakerFixture.Turn]]) { self.queue = queue }
    private var current: [SpeakerFixture.Turn] = []
    func prepare() async throws { prepared += 1; if failPrepare { throw URLError(.notConnectedToInternet) } }
    func turns(in samples: [Float]) async throws -> [DiarizedTurn] {
        heard.append(samples)
        turnCalls += 1
        if let error = turnCallErrors[turnCalls] { throw error }
        if failTurnCalls.contains(turnCalls) { throw OfflineDiarizationError.processingFailed("test") }
        if let failTurns { throw failTurns }
        current = queue.isEmpty ? [] : queue.removeFirst()
        return current.map { DiarizedTurn(label: $0.label, start: $0.start, end: $0.end) }
    }
    func embeddings(in samples: [Float], spans: [Range<Double>]) async throws -> [[Float]] {
        spans.map { span in
            current.max { min($0.end, span.upperBound) - max($0.start, span.lowerBound) < min($1.end, span.upperBound) - max($1.start, span.lowerBound) }!.embedding
        }
    }
    func release() { released += 1 }
}

/// SPK4: a diarizer failing on its own (a model, memory), not on the audio it was given.
private struct SPK4ModelFailure: Error {}

/// Emits one final line per scripted span (milliseconds from the batch start).
private final class ScriptedSTT: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private let lines: [(UInt64, UInt64, String)]
    init(_ lines: [(UInt64, UInt64, String)]) {
        self.lines = lines
        let stream = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = stream.stream; continuation = stream.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws {}
    func finish() async throws {
        for (start, end, text) in lines { continuation.yield(TimedTranscript(startUnixMilliseconds: start, endUnixMilliseconds: end, text: text, engine: "fake", isFinal: true)) }
        continuation.finish()
    }
}

/// The overnight task test runs no timer: nothing is scheduled after its pass.
@MainActor private final class SPK5IdleScheduler: TranscriptCatchUpScheduling {
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
}

final class SpeakerDiarizationTests: XCTestCase {
    struct Fixture {
        let root: URL
        let repository: TranscriptRepository
        var database: RecapDatabase { repository.database }
        var store: SpeakerStore
        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int {
            try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! }
        }
        /// Synchronous on purpose: in an async test GRDB's async overloads would be chosen.
        func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
        func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
        func selfID() throws -> Int64 { try database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE is_self=1")! } }
        func person(_ name: String) throws -> Int64 {
            try database.queue.write { db in try db.execute(sql: "INSERT INTO person(name) VALUES(?)", arguments: [name]); return db.lastInsertedRowID }
        }
        func conversation(start: Int64, end: Int64) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-12','closed')", arguments: [start, end])
                return db.lastInsertedRowID
            }
        }
    }
    func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        return Fixture(root: root, repository: repository, store: SpeakerStore(database: repository.database))
    }
    /// Writes a frames fixture as one closed capture file starting at `start` (wall ms) and registers it.
    @discardableResult
    func capture(_ name: String, at start: UInt64, into f: Fixture) throws -> Int64 {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "frames")))
        let directory = f.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try CaptureStore(directory: directory, rotationSeconds: 3600)
        var offset = 0, index = 0
        while offset + 2 <= data.count {
            let size = Int(data[offset]) | Int(data[offset + 1]) << 8
            try store.append(CapturedFrame(arrivalUnixMilliseconds: start + UInt64(index * 20), packetID: UInt16(truncatingIfNeeded: index), source: .live,
                                           opus: data.subdata(in: (offset + 2)..<(offset + 2 + size))))
            offset += 2 + size; index += 1
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        try f.repository.register(url: url)
        return try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT MAX(id) FROM segment")! }
    }
    /// One catch-up pass: scripted transcript lines at the fixture's turns, then diarization replaying it.
    func catchUp(_ f: Fixture, lines: [SpeakerFixture.Turn], diarizer: ReplayDiarizer, lease: HeavyModelLease = HeavyModelLease()) async throws -> SpeakerDiarizationPass {
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: lease) { diarizer }
        let script = lines.enumerated().map { (UInt64($1.start * 1000), UInt64($1.end * 1000), "line \($0 + 1)") }
        let coordinator = TranscriptionCoordinator(repository: f.repository) { ScriptedSTT(script) }
        try await coordinator.catchUp()
        try f.write { db in
            let hasConversation = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE state!='merged')")!
            if !hasConversation, let span = try Row.fetchOne(db, sql: "SELECT CAST(MIN(s.start_time)*1000 AS INTEGER) AS start,MAX(p.consumed_through_ms) AS end FROM segment s JOIN transcription_progress p ON p.segment_id=s.id") {
                let start: Int64 = span["start"], end: Int64? = span["end"]
                if let end {
                    try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-12','closed')", arguments: [start, end])
                }
            }
        }
        try await pass.run()
        return pass
    }

    // MARK: Real embeddings (two TTS voices)

    func testTwoVoicesClusterIntoTwoSpeakersAndEveryLineGetsOne() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        XCTAssertEqual(Set(turns.map(\.label)).count, 2, "FluidAudio found two voices in the fixture")
        try capture("speakers-a", at: 1_000_000, into: f)
        let diarizer = ReplayDiarizer([turns])
        _ = try await catchUp(f, lines: turns, diarizer: diarizer)
        XCTAssertEqual(diarizer.prepared, 1); XCTAssertEqual(diarizer.released, 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), turns.count)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE embedding IS NOT NULL"), turns.filter { $0.end - $0.start >= 1 }.count)
        let conversation = try f.conversation(start: 1_000_000, end: 1_030_000)
        let speakers = try f.store.speakers(conversationID: conversation)
        XCTAssertEqual(speakers.count, 2)
        XCTAssertEqual(speakers.map(\.number), [1, 2])
        // The loud voice (the "wearer", +12 dB) is learned as the owner; the quiet one stays unknown.
        XCTAssertTrue(speakers[0].isOwner); XCTAssertEqual(speakers[0].label, "Me"); XCTAssertEqual(speakers[0].assignment, .auto)
        XCTAssertEqual(speakers[1].label, "Voice 1"); XCTAssertNil(speakers[1].personID)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample WHERE kind='owner_auto'"), speakers[0].turnIDs.count)
        let lines = try ProcessingStore(database: f.database).transcriptLines(startTime: 1_000_000, endTime: 1_030_001)
        XCTAssertEqual(lines.count, turns.count)
        let expected = turns.map { $0.label == turns[0].label ? "Me" : "Voice 1" }
        XCTAssertEqual(lines.map(\.speaker), expected)
        // Diarized through the transcribed mark: the next pass has nothing to do.
        let again = ReplayDiarizer([])
        _ = try await catchUp(f, lines: [], diarizer: again)
        XCTAssertEqual(again.prepared, 0)
    }

    func testEnrollFromATagThenAutoMatchTheVoiceInALaterConversation() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"]), b = try XCTUnwrap(fixture.turns["speakers-b"])
        try capture("speakers-a", at: 1_000_000, into: f)
        _ = try await catchUp(f, lines: a, diarizer: ReplayDiarizer([a]))
        let first = try f.conversation(start: 1_000_000, end: 1_030_000)
        let daniel = try XCTUnwrap(try f.store.speakers(conversationID: first).first { !$0.isOwner })
        let dan = try f.store.tag(daniel, asNewPersonNamed: "Dan")
        XCTAssertEqual(try f.store.profile(personID: dan)?.samples, try f.count("SELECT COUNT(*) FROM speaker_turn WHERE person_id=? AND embedding IS NOT NULL", [dan]))
        XCTAssertEqual(try f.count("SELECT owner_named FROM person WHERE id=?", [dan]), 1)

        try capture("speakers-b", at: 2_000_000, into: f)
        let second = try f.conversation(start: 2_000_000, end: 2_020_000)
        _ = try await catchUp(f, lines: b, diarizer: ReplayDiarizer([b]))
        let speakers = try f.store.speakers(conversationID: second)
        XCTAssertEqual(speakers.count, 2)
        let matched = try XCTUnwrap(speakers.first { $0.personID == dan }, "Daniel's voice is recognized in the second conversation")
        XCTAssertEqual(matched.assignment, .auto)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(matched.confidence), 0.6)
        XCTAssertEqual(Set(matched.turnIDs), Set(try f.read { db in
            try Int64.fetchAll(db, sql: "SELECT t.id FROM speaker_turn t WHERE t.segment_id=(SELECT MAX(id) FROM segment) AND t.batch_label=?", arguments: [b[0].label])
        }), "the voice that opens speakers-b is Daniel")
        let moira = try XCTUnwrap(speakers.first { $0.personID != dan })
        XCTAssertNil(moira.personID, "an unknown voice stays unknown")
        XCTAssertEqual(moira.label, moira.displayLabel)
    }

    // MARK: Matching semantics (exact vectors)

    /// Unit vector along `axis`, tilted toward `toward` so that its cosine to `axis`'s unit vector is `cosine`.
    func vector(_ axis: Int, toward: Int? = nil, cosine: Float = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = cosine
        if let toward { v[toward] = (1 - cosine * cosine).squareRoot() }
        return v
    }
    /// A batch of one segment of two voices, 12 s each, the first `gap` dB louder.
    @discardableResult
    func batch(_ f: Fixture, segment: Int64, at start: Int64, _ voices: [[Float]], loudness: [Double] = [-20, -20]) throws -> [Int64] {
        let turns = voices.enumerated().map { index, vector in
            SpeakerStore.NewTurn(start: start + Int64(index) * 12_000, end: start + Int64(index + 1) * 12_000, label: "S\(index + 1)", embedding: vector, loudness: loudness[index])
        }
        return try f.store.commit(segmentID: segment, batchStart: start, turns: turns, through: start + Int64(voices.count) * 12_000, expectedForgetRevision: 0)
    }
    func segment(_ f: Fixture, _ name: String, import importID: Int64? = nil) throws -> Int64 {
        try f.database.queue.write { db in
            // The uid comes from the file name '<start>-<UUID>.opuslog' (R11).
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["\(name)/1000-\(UUID().uuidString).opuslog"])
            return db.lastInsertedRowID
        }
    }
    func speaker(_ f: Fixture, start: Int64, end: Int64, containing turnID: Int64) throws -> ConversationSpeaker {
        try XCTUnwrap(try f.store.speakers(conversationID: f.conversation(start: start, end: end)).first { $0.turnIDs.contains(turnID) })
    }

    func testCorrectionMovesTheMatch() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan"), bob = try f.person("Bob")
        let s1 = try segment(f, "a"), s2 = try segment(f, "b"), s3 = try segment(f, "c")
        // Dan is enrolled; Bob's voice is close enough to Dan's (0.7) to be matched as Dan.
        let first = try batch(f, segment: s1, at: 0, [vector(0), vector(5)])
        try f.store.tag(speaker(f, start: 0, end: 24_000, containing: first[0]), as: dan)
        let second = try batch(f, segment: s2, at: 100_000, [vector(0, toward: 1, cosine: 0.7), vector(9)])
        let wrong = try speaker(f, start: 100_000, end: 124_000, containing: second[0])
        XCTAssertEqual(wrong.personID, dan); XCTAssertEqual(wrong.assignment, .auto)
        XCTAssertEqual(try XCTUnwrap(wrong.confidence), 0.7, accuracy: 0.01)
        // "That's Bob": Bob is enrolled from it, Dan is rejected for it and gets it as a counter-example.
        try f.store.correct(wrong, to: bob)
        let fixed = try speaker(f, start: 100_000, end: 124_000, containing: second[0])
        XCTAssertEqual(fixed.personID, bob); XCTAssertEqual(fixed.assignment, .owner)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_rejection WHERE person_id=? AND turn_id=?", [dan, second[0]]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.kind='negative'", [dan]), 1)
        // The next time that voice speaks it is Bob, not Dan; Dan's own voice is still Dan.
        let third = try batch(f, segment: s3, at: 200_000, [vector(0, toward: 1, cosine: 0.69), vector(0, toward: 2, cosine: 0.98)])
        XCTAssertEqual(try speaker(f, start: 200_000, end: 224_000, containing: third[0]).personID, bob)
        XCTAssertEqual(try speaker(f, start: 200_000, end: 224_000, containing: third[1]).personID, dan)
    }

    func testCorrectionWithoutAPersonStopsTheMatchAndUntagKeepsNoSamples() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan")
        let s1 = try segment(f, "a"), s2 = try segment(f, "b")
        let first = try batch(f, segment: s1, at: 0, [vector(0), vector(5)])
        let tagged = try speaker(f, start: 0, end: 24_000, containing: first[0])
        try f.store.tag(tagged, as: dan)
        let second = try batch(f, segment: s2, at: 100_000, [vector(0, toward: 1, cosine: 0.8), vector(9)])
        try f.store.correct(try speaker(f, start: 100_000, end: 124_000, containing: second[0]), to: nil)
        XCTAssertNil(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID)
        XCTAssertEqual(try f.store.profile(personID: dan)?.samples, 1)
        // Untag: Dan's only sample leaves the profile; the voice is unknown again.
        try f.store.untag(try speaker(f, start: 0, end: 24_000, containing: first[0]))
        XCTAssertEqual(try f.store.profile(personID: dan)?.samples, 0)
        XCTAssertNil(try speaker(f, start: 0, end: 24_000, containing: first[0]).personID)
    }

    func testAmbiguousOrWeakMatchesStayUnknown() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan"), bob = try f.person("Bob")
        let s1 = try segment(f, "a"), s2 = try segment(f, "b")
        let first = try batch(f, segment: s1, at: 0, [vector(0), vector(1)])
        try f.store.tag(speaker(f, start: 0, end: 24_000, containing: first[0]), as: dan)
        try f.store.tag(speaker(f, start: 0, end: 24_000, containing: first[1]), as: bob)
        // Equally close to both (no margin), and far from both.
        var between = [Float](repeating: 0, count: 256); between[0] = 0.7; between[1] = 0.7
        let second = try batch(f, segment: s2, at: 100_000, [between, vector(3)])
        XCTAssertNil(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID)
        XCTAssertNil(try speaker(f, start: 100_000, end: 124_000, containing: second[1]).personID)
    }

    /// Catches PPL2: "New person" with a name People already has (any case, or an alias) making a second person.
    func testNamingAVoiceWithAnExistingNameOrAliasReusesThatPerson() throws {
        let f = try makeFixture()
        let people = PeopleTopicsStore(database: f.database)
        let rye = try people.addPerson(name: "Rye")
        try people.setPerson(id: rye, name: nil, aliases: ["Rai"])
        let s1 = try segment(f, "a"), s2 = try segment(f, "b")
        let first = try batch(f, segment: s1, at: 0, [vector(0), vector(5)])
        let change = try f.store.assign(speaker(f, start: 0, end: 24_000, containing: first[0]), toNewPersonNamed: "rai")
        XCTAssertEqual(change.personID, rye); XCTAssertNil(change.createdPersonID)
        let second = try batch(f, segment: s2, at: 100_000, [vector(7), vector(9)])
        XCTAssertEqual(try f.store.tag(speaker(f, start: 100_000, end: 124_000, containing: second[0]), asNewPersonNamed: "RYE"), rye)
        _ = try f.store.assign([speaker(f, start: 100_000, end: 124_000, containing: second[1])], toNewPersonNamed: "Rye")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE is_self=0"), 1)
        try f.store.undo(change)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE id=?", [rye]), 1, "Undo never deletes the person it reused")
    }

    func testOwnerIsLearnedOnlyFromAClearlyLoudestPendantVoice() throws {
        let f = try makeFixture()
        let me = try f.selfID()
        let s1 = try segment(f, "a"), s2 = try segment(f, "b"), s3 = try segment(f, "c")
        // Not clear: 3 dB apart.
        try batch(f, segment: s1, at: 0, [vector(0), vector(1)], loudness: [-20, -23])
        XCTAssertNil(try f.store.profile(personID: me))
        // Clear: 10 dB apart. The loud voice becomes the owner's.
        let clear = try batch(f, segment: s2, at: 100_000, [vector(0), vector(2)], loudness: [-18, -28])
        XCTAssertEqual(try f.store.profile(personID: me)?.samples, 1)
        XCTAssertEqual(try speaker(f, start: 100_000, end: 124_000, containing: clear[0]).label, "Me")
        // A louder voice that is not the owner's does not drag the profile away.
        try batch(f, segment: s3, at: 200_000, [vector(7), vector(0)], loudness: [-10, -25])
        XCTAssertEqual(try f.store.profile(personID: me)?.samples, 2, "the clean, confidently matched owner turn keeps teaching automatically")
    }

    /// NA1: "Name Automatically" off names the person only where the owner tags them; the saved voice stays and still
    /// competes (the voice stays unnamed, never handed to someone else), and turning it back on names the match again.
    func testNameAutomaticallyOffNamesThePersonOnlyWhereTagged() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan")
        let s1 = try segment(f, "a"), s2 = try segment(f, "b"), s3 = try segment(f, "c")
        let first = try batch(f, segment: s1, at: 0, [vector(0), vector(1)], loudness: [-25, -12])
        try f.store.tag(speaker(f, start: 0, end: 24_000, containing: first[0]), as: dan)
        let second = try batch(f, segment: s2, at: 100_000, [vector(0, toward: 3, cosine: 0.9), vector(4)])
        XCTAssertEqual(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID, dan)
        XCTAssertTrue(try f.store.namesAutomatically(personID: dan))

        try f.store.setNamesAutomatically(false, personID: dan)
        XCTAssertFalse(try f.store.namesAutomatically(personID: dan))
        XCTAssertNil(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID, "the automatic name is gone")
        XCTAssertEqual(try speaker(f, start: 0, end: 24_000, containing: first[0]).personID, dan, "the owner's own tag stays")
        XCTAssertNotNil(try f.store.profile(personID: dan), "the saved voice stays")
        let third = try batch(f, segment: s3, at: 200_000, [vector(0, toward: 5, cosine: 0.9), vector(6)])
        XCTAssertNil(try speaker(f, start: 200_000, end: 224_000, containing: third[0]).personID, "new audio is not named either")

        try f.store.setNamesAutomatically(true, personID: dan)
        XCTAssertEqual(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID, dan)
        XCTAssertEqual(try speaker(f, start: 200_000, end: 224_000, containing: third[0]).personID, dan)
    }

    func testForgetVoiceDeletesTheProfileAndItsEmbeddingsAndStopsOwnerLearning() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan"), me = try f.selfID()
        let s1 = try segment(f, "a"), s2 = try segment(f, "b"), s3 = try segment(f, "c")
        let first = try batch(f, segment: s1, at: 0, [vector(0), vector(1)], loudness: [-25, -12])
        try f.store.tag(speaker(f, start: 0, end: 24_000, containing: first[0]), as: dan)
        let second = try batch(f, segment: s2, at: 100_000, [vector(0, toward: 3, cosine: 0.9), vector(4)])
        XCTAssertEqual(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID, dan)
        try f.store.forgetVoice(personID: dan)
        XCTAssertNil(try f.store.profile(personID: dan))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample"), try f.count("SELECT COUNT(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=?", [me]))
        XCTAssertNil(try speaker(f, start: 100_000, end: 124_000, containing: second[0]).personID, "auto matches made by the profile are gone")
        XCTAssertEqual(try speaker(f, start: 0, end: 24_000, containing: first[0]).personID, dan, "the owner's own tag stays")
        // The owner's voice: forgetting it stops learning it until the owner tags it again.
        XCTAssertNotNil(try f.store.profile(personID: me))
        try f.store.forgetVoice(personID: me)
        XCTAssertNil(try f.store.profile(personID: me))
        try batch(f, segment: s3, at: 200_000, [vector(1), vector(6)], loudness: [-10, -30])
        XCTAssertNil(try f.store.profile(personID: me))
    }

    func testClipIsTheLongestTurnCutToEightSeconds() throws {
        let f = try makeFixture()
        let s1 = try segment(f, "clip")
        let ids = try f.store.commit(segmentID: s1, batchStart: 0, turns: [
            .init(start: 0, end: 3_000, label: "S1", embedding: vector(0), loudness: -20),
            .init(start: 5_000, end: 20_000, label: "S1", embedding: vector(0), loudness: -20),
            .init(start: 21_000, end: 23_000, label: "S2", embedding: vector(1), loudness: -20)], through: 23_000, expectedForgetRevision: 0)
        let clip = try f.store.clip(for: speaker(f, start: 0, end: 23_000, containing: ids[0]))
        XCTAssertEqual(clip?.segmentID, s1); XCTAssertTrue(clip?.audioPath.hasPrefix("clip/") == true)
        XCTAssertEqual(clip?.start, 5_000); XCTAssertEqual(clip?.end, 13_000)
    }

    // MARK: Forget (R6a) and the pass

    func testForgottenRangesAreSilencedBeforeDiarizationAndDropTurnsAfter() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        let segment = try capture("speakers-a", at: 1_000_000, into: f)
        // The owner forgot 2 s of the second turn before it was transcribed (rewrite already done).
        let second = turns[1]
        let forgetStart = 1_000_000 + Int64(second.start * 1000) + 500, forgetEnd = forgetStart + 2_000
        try f.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(?,?,?,'none')", arguments: [segment, forgetStart, forgetEnd])
        }
        let diarizer = ReplayDiarizer([turns])
        _ = try await catchUp(f, lines: turns, diarizer: diarizer)
        let heard = try XCTUnwrap(diarizer.heard.first)
        let lower = Int(forgetStart - 1_000_000) * 16, upper = Int(forgetEnd - 1_000_000) * 16
        XCTAssertTrue(heard[lower..<upper].allSatisfy { $0 == 0 }, "the diarizer never hears forgotten audio")
        XCTAssertTrue(heard[0..<lower].contains { $0 != 0 })
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE start_time<? AND end_time>?", [forgetEnd, forgetStart]), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=? AND batch_label=? AND start_time>=? AND end_time<=?",
                                   [segment, second.label, forgetEnd, 1_000_000 + Int64(second.end * 1000) + 20]), 1,
                       "the rest of the turn after the forgotten range is kept")
        // A Forget after diarization takes the turns it covers and the voice samples made from them.
        let conversation = try f.conversation(start: 1_000_000, end: 1_030_000)
        let quiet = try XCTUnwrap(try f.store.speakers(conversationID: conversation).first { !$0.isOwner })
        let dan = try f.store.tag(quiet, asNewPersonNamed: "Dan")
        let before = try XCTUnwrap(try f.store.profile(personID: dan)).samples
        let last = try XCTUnwrap(turns.last)
        try f.write { db in
            try f.repository.forget(segmentID: segment, start: 1_000_000 + Int64(last.start * 1000), end: 1_000_000 + Int64(last.end * 1000), in: db)
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=? AND start_time>=? AND end_time<=?",
                                   [segment, 1_000_000 + Int64(last.start * 1000), 1_000_000 + Int64(last.end * 1000)]), 0)
        XCTAssertEqual(try XCTUnwrap(try f.store.profile(personID: dan)).samples, before - 1)
    }

    func testPassRequestsTheHeavyModelLeaseAndSurvivesMissingModels() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        try capture("speakers-a", at: 1_000_000, into: f)
        let lease = HeavyModelLease()
        let token = try await lease.acquire()
        let held = ReplayDiarizer([turns])
        let waiting = Task { try await catchUp(f, lines: turns, diarizer: held, lease: lease) }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await lease.waitingCount > 0 { break }
            await Task.yield()
        }
        let waiterCount = await lease.waitingCount
        XCTAssertEqual(waiterCount, 1, "diarization asks, so an upgrade pass knows to yield at its next boundary")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), 0)
        await lease.release(token)
        _ = try await waiting.value
        XCTAssertEqual(held.prepared, 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), turns.count)
        try f.write { db in
            try db.execute(sql: "DELETE FROM speaker_turn")
            try db.execute(sql: "UPDATE diarization_progress SET through_ms=0")
        }
        let offline = ReplayDiarizer([turns]); offline.failPrepare = true
        let pass = try await catchUp(f, lines: [], diarizer: offline, lease: lease)
        XCTAssertNotNil(pass.lastError)
        XCTAssertEqual(offline.released, 1)
        let isHeld = await lease.isHeld
        XCTAssertFalse(isHeld, "the lease is given back after a failed load")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM diarization_progress WHERE failures>0"), 0, "a missing model is not the audio's fault")
        let ok = ReplayDiarizer([turns])
        _ = try await catchUp(f, lines: [], diarizer: ok, lease: lease)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), turns.count)
    }

    // MARK: SPK5: label a conversation that closed after the pass, and say why a pass failed

    func testDiarizeClosedLabelsAConversationClosedAfterThePassDiarized() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        try capture("speakers-a", at: 1_000_000, into: f)
        let open = try f.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1000000,9000000,'2026-11-12','open')")
            return db.lastInsertedRowID
        }
        let diarizer = ReplayDiarizer([turns])
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { diarizer }
        let script = turns.enumerated().map { (UInt64($1.start * 1000), UInt64($1.end * 1000), "line \($0 + 1)") }
        let coordinator = TranscriptionCoordinator(repository: f.repository, speakers: pass) { ScriptedSTT(script) }
        try await coordinator.catchUp()
        XCTAssertEqual(diarizer.prepared, 0, "the pass skips audio while its conversation is open")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), 0)

        // The drain after the pass closes it; without another pass nothing would label it off screen.
        try f.write { try $0.execute(sql: "UPDATE conversation SET state='closed' WHERE id=?", arguments: [open]) }
        let ran = try await coordinator.diarizeClosed()
        XCTAssertTrue(ran)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), turns.count)
        XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().count, 0)
        let ranAgain = try await coordinator.diarizeClosed()
        XCTAssertFalse(ranAgain, "the coordinator reports that no pass ran when there was no eligible audio")
    }

    func testDiarizationFailuresAreLoggedOncePerStageWithoutPathsAndThrottled() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        try capture("speakers-a", at: 1_000_000, into: f)
        try capture("speakers-b", at: 2_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        var clock = Date(timeIntervalSince1970: 1_794_405_720)
        func failingPass() -> SpeakerDiarizationPass {
            let broken = ReplayDiarizer([])
            broken.failTurns = NSError(domain: "com.apple.CoreML", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "Insufficient Permission (to submit GPU work from background) /private/var/mobile/x.rcap"])
            return SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease(),
                                          appState: { "background" }, clock: { clock }) { broken }
        }
        try await failingPass().run()
        let lines = try f.read { try Row.fetchAll($0, sql: "SELECT detail,app_state FROM connection_event WHERE kind=?", arguments: [SpeakerDiarizationPass.failureKind]) }
        XCTAssertEqual(lines.count, 1, "one line for the stage, not one per segment")
        let detail: String = try XCTUnwrap(lines.first?["detail"])
        XCTAssertTrue(detail.hasPrefix("stage=processing n=2 "), detail)
        XCTAssertTrue(detail.contains("code=com.apple.CoreML:0"), detail)
        XCTAssertTrue(detail.contains("GPU work from background"), detail)
        XCTAssertFalse(detail.contains("/"), "no file paths: \(detail)")
        XCTAssertEqual(lines.first?["app_state"] as String?, "background")

        clock += 60
        try await failingPass().run()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM connection_event WHERE kind=?", [SpeakerDiarizationPass.failureKind]), 1,
                       "a phone failing every pass writes one line per stage every ten minutes")
        clock += SpeakerDiarizationPass.failureEvery
        try await failingPass().run()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM connection_event WHERE kind=?", [SpeakerDiarizationPass.failureKind]), 2)
        clock += SpeakerDiarizationPass.failureRetention + 1
        try await failingPass().run()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM connection_event WHERE kind=?", [SpeakerDiarizationPass.failureKind]), 1,
                       "lines older than the retention go when a new one is written")
    }

    /// Release review L1 (#443): a Foundation file error quotes the capture file's name, which starts with the recording time.
    func testDiarizationFailureLinesDropFileNamesAndTimesButKeepTheMessage() {
        let name = "1794405720123-6F1C2A4B-0D3E-4F5A-8B9C-112233445566.opuslog"
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError,
                              userInfo: [NSFilePathErrorKey: "/var/mobile/Containers/Data/Application/X/Library/audio/live/" + name])
        let detail = SpeakerDiarizationPass.describe(SpeakerDiarizationPass.SegmentAudioError(underlying: missing))
        XCTAssertTrue(detail.contains("code=NSCocoaErrorDomain:260"), detail)
        XCTAssertTrue(detail.contains("msg="), "the framework's text is kept: \(detail)")
        XCTAssertFalse(detail.contains("1794405720"), "no recording time: \(detail)")
        XCTAssertFalse(detail.contains("opuslog"), "no file name: \(detail)")
        XCTAssertFalse(detail.contains("6F1C2A4B"), "no file name: \(detail)")

        let stated = NSError(domain: "com.example.decoder", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "Batch at 1794405720123 failed to read “clip.m4a” (offset 12.5 s)"])
        let line = SpeakerDiarizationPass.describe(stated)
        XCTAssertTrue(line.contains("msg=Batch at failed to read (offset 12.5 s)"), "a time or a file name anywhere goes, the rest stays: \(line)")
    }

    // MARK: Release review M1 (#443): the overnight task labels what its own drain closed

    /// Before, `runBackgroundCatchUp` ended in a plain drain: the conversation it closed there had been skipped by the
    /// pass's diarization (no closed conversation covered its audio yet), so its held recap waited the hour, unlabelled.
    @MainActor
    func testBackgroundCatchUpLabelsAConversationItsOwnDrainClosed() async throws {
        let fixture = try SpeakerFixture.load()
        let a = try XCTUnwrap(fixture.turns["speakers-a"]), b = try XCTUnwrap(fixture.turns["speakers-b"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root), repository = try TranscriptRepository(storage: storage)
        let f = Fixture(root: storage.root, repository: repository, store: SpeakerStore(database: repository.database))
        // An earlier talk this phone already labelled: diarization works here, so a first recap waits for its labels.
        try capture("speakers-b", at: 1_000_000, into: f)
        _ = try await catchUp(f, lines: b, diarizer: ReplayDiarizer([b]))
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM speaker_turn"), 0)
        // Two hours later, a talk the overnight task transcribes. No conversation covers it until that task's drain.
        let segment = try capture("speakers-a", at: 8_200_000, into: f)
        let diarizer = ReplayDiarizer([a])
        let pass = SpeakerDiarizationPass(repository: repository, store: f.store, lease: HeavyModelLease()) { diarizer }
        let script = a.enumerated().map { (UInt64($1.start * 1000), UInt64($1.end * 1000), "line \($0 + 1)") }
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, speakers: pass) { ScriptedSTT(script) },
            isActive: { false }, scheduler: SPK5IdleScheduler())

        _ = await model.runBackgroundCatchUp()

        let closed = try XCTUnwrap(try f.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE state='closed' AND start_time>=8200000 ORDER BY id LIMIT 1") },
                                   "the task's drain closed the talk")
        XCTAssertEqual(diarizer.prepared, 1, "one diarization pass, after the drain that closed it")
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [segment]), 0, "labelled in the task's own time")
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        XCTAssertEqual(try f.read { try SpeakerHold.state($0, conversation: closed, now: stamp) }, .done, "its held recap may go now, not at the hold's limit")
    }

    // MARK: SPK4: only a segment's own audio counts against it

    /// Transcribes everything captured, then closes one conversation over it. The coordinator's
    /// diarization pass has no eligible work before the conversation closes, leaving the audio pending
    /// for the failure test without manufacturing lease contention.
    func transcribeOnly(_ f: Fixture, lines: [SpeakerFixture.Turn]) async throws {
        let script = lines.enumerated().map { (UInt64($1.start * 1000), UInt64($1.end * 1000), "line \($0 + 1)") }
        let coordinator = TranscriptionCoordinator(repository: f.repository) { ScriptedSTT(script) }
        try await coordinator.catchUp()
        try f.write { db in
            if let span = try Row.fetchOne(db, sql: """
                SELECT CAST(MIN(s.start_time)*1000 AS INTEGER) AS start,MAX(p.consumed_through_ms) AS end
                FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
                """) {
                let start: Int64 = span["start"], end: Int64? = span["end"]
                if let end {
                    try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-12','closed')",
                                   arguments: [start, end])
                }
            }
        }
    }
    func failures(_ f: Fixture, _ segment: Int64) throws -> Int {
        try f.count("SELECT COALESCE((SELECT failures FROM diarization_progress WHERE segment_id=?),0)", [segment])
    }
    func passFailures(_ f: Fixture, _ segment: Int64) throws -> Int {
        try f.count("SELECT COALESCE((SELECT pass_failures FROM diarization_progress WHERE segment_id=?),0)", [segment])
    }

    func testPassWideProcessingFailuresDoNotQuarantineTheBacklog() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let first = try capture("speakers-a", at: 1_000_000, into: f)
        let second = try capture("speakers-b", at: 2_000_000, into: f)
        try await transcribeOnly(f, lines: a)

        for _ in 0..<5 {
            let broken = ReplayDiarizer([])
            broken.failTurns = OfflineDiarizationError.processingFailed("pass-wide test")
            let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { broken }
            try await pass.run()
            XCTAssertEqual(broken.turnCalls, 3, "both segments, then the probe after the last failure, which fails too")
        }

        XCTAssertEqual(try passFailures(f, first), 0)
        XCTAssertEqual(try passFailures(f, second), 0)
        XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().count, 2,
                       "a pass-wide failure leaves every segment eligible for the next pass")
    }

    func testUnreadableFirstRecordDoesNotMakePassWideFailuresLookSegmentSpecific() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let bad = try capture("speakers-a", at: 1_000_000, into: f)
        let second = try capture("speakers-b", at: 2_000_000, into: f)
        let third = try capture("speakers-a", at: 3_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        let badURL = try XCTUnwrap(try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().first?.url)
        var data = try Data(contentsOf: badURL)
        data[39] = 0xff // source byte of the first record: header remains valid, record does not.
        try data.write(to: badURL)

        let broken = ReplayDiarizer([])
        broken.failTurns = OfflineDiarizationError.processingFailed("pass-wide test")
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { broken }
        try await pass.run()

        XCTAssertEqual(broken.turnCalls, 3, "the two readable segments, then the probe, which fails too")
        XCTAssertEqual(try passFailures(f, bad), 0)
        XCTAssertEqual(try passFailures(f, second), 0)
        XCTAssertEqual(try passFailures(f, third), 0,
                       "an unreadable first record is not a commit and cannot justify charging the other segments")
    }

    func testEmptyCommitDoesNotMakeAProcessingFailureSegmentSpecific() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let empty = try capture("speakers-a", at: 1_000_000, into: f)
        let failing = try capture("speakers-b", at: 2_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        try f.write { db in
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=1000000 WHERE segment_id=?", arguments: [empty])
        }

        let broken = ReplayDiarizer([])
        broken.failTurns = OfflineDiarizationError.processingFailed("pass-wide test")
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { broken }
        try await pass.run()

        XCTAssertEqual(broken.turnCalls, 2, "the empty segment commits progress without invoking the model; the probe after the failure fails too")
        XCTAssertEqual(try passFailures(f, empty), 0)
        XCTAssertEqual(try passFailures(f, failing), 0, "a pass-level failure is never charged to a segment")
    }

    /// A commit before a failure proves nothing about it: a pass-wide failure that starts mid-pass (memory, the app
    /// leaving the foreground) fails every later segment, and none of them is charged.
    func testACommitBeforeAMidPassFailureDoesNotChargeTheSegmentsAfterIt() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let first = try capture("speakers-a", at: 1_000_000, into: f)
        let second = try capture("speakers-b", at: 2_000_000, into: f)
        let third = try capture("speakers-a", at: 3_000_000, into: f)
        try await transcribeOnly(f, lines: a)

        // The failure lasts (as memory or leaving the foreground does), so the probe after the last segment fails too.
        let diarizer = ReplayDiarizer([a]); diarizer.failTurnCalls = [2, 3, 4]
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { diarizer }
        try await pass.run()

        XCTAssertEqual(diarizer.turnCalls, 4)
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [first]), 0, "the first segment committed")
        XCTAssertEqual(try passFailures(f, second), 0, "the earlier commit does not show the failure is this segment's")
        XCTAssertEqual(try passFailures(f, third), 0)
        let pending = try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().map { $0.segment }
        XCTAssertEqual(pending, [second, third], "both stay eligible for the next pass")
    }

    func testAProcessingFailureIsQuarantinedAndDoesNotBlockLaterSegments() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"]), b = try XCTUnwrap(fixture.turns["speakers-b"])
        let first = try capture("speakers-a", at: 1_000_000, into: f)
        let second = try capture("speakers-b", at: 2_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        for attempt in 1...5 {
            if attempt > 1 {
                try f.write { db in
                    try db.execute(sql: "DELETE FROM speaker_turn WHERE segment_id=?", arguments: [second])
                    try db.execute(sql: "UPDATE diarization_progress SET through_ms=0 WHERE segment_id=?", arguments: [second])
                }
            }
            let broken = ReplayDiarizer([b]); broken.failTurnCalls = [1]
            let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { broken }
            try await pass.run()
            XCTAssertNotNil(pass.lastError)
            if attempt == 1 { XCTAssertEqual(broken.heard.count, 2, "the later segment is attempted in the same pass") }
            XCTAssertEqual(broken.released, 1)
        }
        XCTAssertEqual(try failures(f, first), 0, "a processing failure is not the audio's fault")
        XCTAssertEqual(try failures(f, second), 0)
        XCTAssertEqual(try passFailures(f, first), 5)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [first]), 0)
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [second]), 0,
                             "one persistently bad segment must not stall later labels")
        let pending = try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending()
        XCTAssertFalse(pending.contains { $0.segment == first }, "the fifth charged pass exhausts this segment's budget")
        let conversationID = try await f.database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE start_time<? AND end_time>?", arguments: [2_000_000, 1_000_000])
        }
        let conversation = try XCTUnwrap(conversationID)
        let state = try await f.database.queue.read { db in
            try SpeakerHold.state(db, conversation: conversation, now: 2_100_000)
        }
        XCTAssertEqual(state, .done, "the hold treats the exhausted segment as done once the other audio is labelled")
    }

    /// Catches the last segment of the work never being charged (release review L6): nothing followed its failure,
    /// so every pass loaded the models to retry it until newer audio came. The probe after it proves the models still
    /// run, so it is charged like any other and given up after five passes; a sixth pass does not load the models.
    func testAProcessingFailureOfTheLastSegmentIsChargedAndGivenUp() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let only = try capture("speakers-a", at: 1_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        for attempt in 1...5 {
            let diarizer = ReplayDiarizer([]); diarizer.failTurnCalls = [1]
            let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { diarizer }
            try await pass.run()
            XCTAssertEqual(diarizer.turnCalls, 2, "the segment, then the probe")
            XCTAssertEqual(diarizer.heard.last, SpeakerDiarizationPass.probe)
            XCTAssertEqual(try passFailures(f, only), attempt)
            XCTAssertEqual(try failures(f, only), 0, "a processing failure is not the audio's fault")
        }
        let idle = ReplayDiarizer([])
        let ran = try await SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { idle }.run()
        XCTAssertFalse(ran)
        XCTAssertEqual(idle.prepared, 0, "the given-up segment no longer loads the models every pass")
    }

    /// A successful silence probe or later segment commit proves the models ran, not that this segment saved.
    /// A busy database is never charged as a failed voice-label attempt, and the probe does not run for that failure.
    func testATransientDatabaseFailureIsNeverChargedToTheSegment() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let first = try capture("speakers-a", at: 1_000_000, into: f)
        _ = try capture("speakers-b", at: 2_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        let followed = ReplayDiarizer([]); followed.turnCallErrors[1] = DatabaseError(resultCode: .SQLITE_BUSY, message: "database is locked")
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { followed }
        try await pass.run()
        XCTAssertEqual(followed.turnCalls, 2, "both segments, and no probe")
        XCTAssertEqual(try passFailures(f, first), 0, "the second segment's commit does not prove the database worked for the first")
        XCTAssertEqual(try failures(f, first), 0)
        XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().map(\.segment), [first])

        for _ in 1...6 {
            let busy = ReplayDiarizer([]); busy.turnCallErrors[1] = DatabaseError(resultCode: .SQLITE_LOCKED)
            try await SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { busy }.run()
            XCTAssertEqual(busy.turnCalls, 1, "the last segment's database failure runs no probe")
        }
        XCTAssertEqual(try passFailures(f, first), 0)
        XCTAssertEqual(try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().map(\.segment), [first],
                       "still eligible after more than five passes")
    }

    func testOnlyTransientDatabaseCodesAreUncharged() {
        XCTAssertTrue(SpeakerDiarizationPass.isTransientDatabaseFailure(DatabaseError(resultCode: .SQLITE_BUSY)))
        XCTAssertTrue(SpeakerDiarizationPass.isTransientDatabaseFailure(DatabaseError(resultCode: .SQLITE_IOERR)))
        XCTAssertFalse(SpeakerDiarizationPass.isTransientDatabaseFailure(DatabaseError(resultCode: .SQLITE_CONSTRAINT)),
                       "a constraint can belong to the segment's rows")
        XCTAssertFalse(SpeakerDiarizationPass.isTransientDatabaseFailure(OfflineDiarizationError.processingFailed("x")))
    }

    func testSilentBatchCommitsAndSpeechAfterItGetsLabels() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let speech = try XCTUnwrap(fixture.turns["speakers-a"])
        let segment = try capture("speakers-a", at: 1_000_000, into: f)
        try await transcribeOnly(f, lines: speech)
        let diarizer = ReplayDiarizer([speech])
        diarizer.turnCallErrors[1] = OfflineDiarizationError.noSpeechDetected
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease(), maxBatchSeconds: 10) { diarizer }

        try await pass.run()

        XCTAssertNil(pass.lastError, "a quiet batch is valid progress, not a failure")
        XCTAssertEqual(try failures(f, segment), 0)
        XCTAssertEqual(try passFailures(f, segment), 0)
        XCTAssertGreaterThan(diarizer.turnCalls, 1, "the pass continues into the speech after silence")
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [segment]), 0)
        XCTAssertGreaterThan(try f.count("SELECT through_ms FROM diarization_progress WHERE segment_id=?", [segment]), 1_010_000,
                             "the silent first batch advances progress")
    }

    func testTranscriptionAdvancingClearsProcessingQuarantine() throws {
        let f = try makeFixture()
        // Registering the capture file already made its transcription_progress row (TranscriptRepository.register).
        let segment = try capture("speakers-a", at: 1_000_000, into: f)
        try f.write { db in
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=?", arguments: [1_010_000, segment])
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,pass_failures) VALUES(?,5)", arguments: [segment])
        }
        XCTAssertEqual(try passFailures(f, segment), 5)
        try f.write { db in
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=?", arguments: [1_010_000, segment])
        }
        XCTAssertEqual(try passFailures(f, segment), 5, "rewriting the same transcription point is not new audio")
        try f.write { db in
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=?", arguments: [1_020_000, segment])
        }
        XCTAssertEqual(try passFailures(f, segment), 0, "newly transcribed audio gives the segment its pass retries back")
    }

    func testAudioThatDoesNotDecodeCountsAgainstItsSegmentAndADiarizedBatchResetsTheCount() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let segment = try capture("speakers-a", at: 1_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        let item = try XCTUnwrap(try SpeakerDiarizationPass(repository: f.repository, store: f.store).pending().first)
        XCTAssertEqual(item.segment, segment)
        let original = try Data(contentsOf: item.url)
        var corrupt = original
        corrupt.replaceSubrange(0..<8, with: Data(count: 8))  // the capture header no longer reads
        try corrupt.write(to: item.url)

        let diarizer = ReplayDiarizer([a])
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { diarizer }
        try await pass.run()
        let error = try XCTUnwrap(pass.lastError)
        XCTAssertTrue(SpeakerDiarizationPass.isSegmentFailure(error))
        XCTAssertEqual(try failures(f, segment), 1, "audio that does not decode counts against its segment")
        XCTAssertEqual(diarizer.heard.count, 0)

        try original.write(to: item.url)
        try await pass.run()
        XCTAssertNil(pass.lastError)
        XCTAssertEqual(try failures(f, segment), 0, "a diarized batch resets the count")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), a.count)
    }

    func testDiarizationRunsAfterATranscriptionPassThatEndsUnavailable() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let a = try XCTUnwrap(fixture.turns["speakers-a"])
        let first = try capture("speakers-a", at: 1_000_000, into: f)
        try await transcribeOnly(f, lines: a)
        // New audio that Cloud cannot transcribe now (failing or deferred).
        let later = try capture("speakers-b", at: 2_000_000, into: f)
        let diarizer = ReplayDiarizer([a])
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { diarizer }
        let coordinator = TranscriptionCoordinator(repository: f.repository, speakers: pass) { () async throws -> any STTEngine in
            throw TranscriptionError.unavailable
        }
        do { try await coordinator.catchUp(); XCTFail("the unavailable transcription is still reported") }
        catch TranscriptionError.unavailable {}
        XCTAssertEqual(diarizer.prepared, 1, "labelling of transcribed audio does not wait for Cloud")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [first]), a.count)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [later]), 0)
        XCTAssertNil(try f.read { try Int64.fetchOne($0, sql: "SELECT consumed_through_ms FROM transcription_progress WHERE segment_id=?", arguments: [later]) },
                     "the audio Cloud could not take stays queued")
    }

    func testRepairGivesOnlyRecentlySkippedSegmentsTheirRetriesBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spk4-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "spk4-speaker-hold")
        try old.queue.write { db in
            let now = Date().timeIntervalSince1970
            let segments: [(Int64, String?)] = [(1, "audio/one.rcap"), (2, nil), (3, "audio/three.rcap"), (4, "audio/four.rcap")]
            for (id, audio) in segments {
                try db.execute(sql: "INSERT INTO segment(id,start_time,uid,audio_path) VALUES(?,?,?,?)",
                               arguments: [id, id == 3 ? now - 4 * 24 * 60 * 60 : now - Double(id),
                                           String(format: "00000000-0000-0000-0000-%012ld", Int(id)), audio])
            }
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms,failures) VALUES(1,0,3),(2,0,3),(3,5000,7),(4,0,2)")
        }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT segment_id,through_ms,failures FROM diarization_progress ORDER BY segment_id")
                .map { [$0["segment_id"] as Int64, $0["through_ms"] as Int64, $0["failures"] as Int64] }
            XCTAssertEqual(rows, [[1, 0, 0], [2, 0, 0], [3, 5000, 7], [4, 0, 2]],
                           "only failed-out segments from the last three days reset; audio_path and progress do not affect the repair")
            try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "spk4-speaker-hold")
        }
    }

    func testDiarizationIsDeferredWhileThermalStateIsSerious() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        let segment = try capture("speakers-a", at: 1_000_000, into: f)
        // Transcribed and closed, so only the heat stands between this audio and the voice models. (Holding the
        // lease around `catchUp` deadlocked: its pass waits for the very lease the test held.)
        try await transcribeOnly(f, lines: turns)

        let diarizer = ReplayDiarizer([turns]), thermal = Box(ProcessInfo.ThermalState.serious)
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease(),
                                           thermalState: { thermal.value }) { diarizer }
        let ranHot = try await pass.run()
        XCTAssertFalse(ranHot)
        XCTAssertEqual(diarizer.prepared, 0, "a hot phone must not load the voice models")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM diarization_progress"), 0)

        thermal.value = .nominal
        let ranCool = try await pass.run()
        XCTAssertTrue(ranCool)
        XCTAssertEqual(diarizer.prepared, 1, "the deferred audio is labelled once the phone cools down")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE segment_id=?", [segment]), turns.count)
    }

    func testDiarizationRunsOnlyOnceForTheSameRevision() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        try capture("speakers-a", at: 1_000_000, into: f)
        let diarizer = ReplayDiarizer([turns])
        let pass = try await catchUp(f, lines: turns, diarizer: diarizer)
        try await pass.run()
        XCTAssertEqual(diarizer.prepared, 1)
        XCTAssertEqual(diarizer.heard.count, 1, "the completed transcription revision is not diarized repeatedly")
    }

    func testGrowingSegmentWaitsForConversationCloseThenRunsOnce() async throws {
        let fixture = try SpeakerFixture.load(), f = try makeFixture()
        let turns = try XCTUnwrap(fixture.turns["speakers-a"])
        let segment = try capture("speakers-a", at: 1_000_000, into: f)
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1000000,1030000,'2026-11-12','open')")
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=1010000 WHERE segment_id=?", arguments: [segment])
        }
        let diarizer = ReplayDiarizer([turns])
        let pass = SpeakerDiarizationPass(repository: f.repository, store: f.store, lease: HeavyModelLease()) { diarizer }
        try await pass.run()
        XCTAssertEqual(diarizer.prepared, 0)

        try f.write { db in
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=1030000 WHERE segment_id=?", arguments: [segment])
        }
        try await pass.run()
        XCTAssertEqual(diarizer.prepared, 0, "growing live audio must not load FluidAudio")

        try f.write { try $0.execute(sql: "UPDATE conversation SET state='closed' WHERE state='open'") }
        try await pass.run()
        try await pass.run()
        XCTAssertEqual(diarizer.prepared, 1, "the finished conversation revision runs exactly once")
    }

    func testDeletingAnImportTakesItsTurns() throws {
        let f = try makeFixture()
        let s1 = try segment(f, "a")
        try batch(f, segment: s1, at: 0, [vector(0), vector(1)])
        try f.database.queue.write { db in
            try db.execute(sql: "DELETE FROM transcription_progress WHERE segment_id=?", arguments: [s1])
            try db.execute(sql: "DELETE FROM segment WHERE id=?", arguments: [s1])
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM diarization_progress"), 0)
    }

    // MARK: Extraction input

    func testExtractionLinesCarrySpeakerNames() throws {
        let line = { (start: Int64, text: String, speaker: String?) in
            ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "u", startTime: start, endTime: start + 1_000, text: text, speaker: speaker)
        }
        let context = ExtractionInputBuilder.Context(startTime: 0, endTime: 10_000, timeZone: TimeZone(secondsFromGMT: 0)!, placeName: nil, previous: nil,
                                                     people: [], threads: [], keep: [], dropped: [],
                                                     lines: [line(0, "I'll send it Friday.", "Me"), line(2_000, "Thanks!", "Speaker 2"), line(4_000, "Bye", nil)])
        let part = try XCTUnwrap(try ExtractionInputBuilder().build(context, identity: .init(target: "1", inputRevision: 1, provider: "xai", model: "m", effort: "low")).first)
        XCTAssertTrue(part.input.contains("[c1 12:00:00 AM] Me: I'll send it Friday."))
        XCTAssertTrue(part.input.contains("[c2 12:00:02 AM] Speaker 2: Thanks!"))
        XCTAssertTrue(part.input.contains("[c3 12:00:04 AM] Bye"))
        XCTAssertEqual(part.sourceMap["c1"]?.quote, "I'll send it Friday.", "the cited quote stays the words alone")
        let local = try LocalExtractionInput.build(startTime: 0, endTime: 10_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: context.lines)
        XCTAssertTrue(local.text.contains("[c2 12:00:02 AM] Speaker 2: Thanks!"))
    }
}

import XCTest
import GRDB
@testable import Recap

final class VoiceEnrollmentTests: XCTestCase {
    func vector(_ axis: Int) -> [Float] { var v = [Float](repeating: 0, count: 256); v[axis] = 1; return v }
    func fixture() throws -> PPL3VoiceEvidenceTests.Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let db = try RecapDatabase(path: root.appendingPathComponent("db.sqlite").path)
        addTeardownBlock { try db.queue.close(); try FileManager.default.removeItem(at: root) }
        let segment = try db.queue.write { d in
            try d.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'fixture.opuslog')"); return d.lastInsertedRowID
        }
        return .init(db: db, store: SpeakerStore(database: db), segment: segment)
    }
    func sample(_ vector: [Float], value: UInt8 = 1) -> VoiceEnrollment.UsableSample {
        .init(pcm: Data(repeating: value, count: 14 * 32000), embedding: vector, seconds: 14)
    }
    func testEnrollmentCorrectsMismatchAndNeverChangesOwnerAssignments() throws {
        let f = try fixture(), a = try f.person("Dana"), b = try f.person("Dan")
        let seed = try f.batch(0, [vector(0)])
        try f.store.tag(f.speaker(seed), as: a)
        var other = vector(1); other[1] = 0.8; other[2] = 0.6
        let seedB = try f.batch(30000, [other]); try f.store.tag(f.speaker(seedB), as: b)
        let unknown = try f.batch(60000, [vector(1)])
        XCTAssertEqual(try f.db.queue.read { try f.store.turns($0, ids: unknown).first?.personID }, b)
        let fixed = try f.batch(90000, [other]); try f.store.tag(f.speaker(fixed), as: b)
        try f.store.enroll(personID: a, id: "new-example", sample: sample(vector(1)), start: 100000, end: 114000)
        let turns = try f.db.queue.read { try f.store.turns($0, ids: unknown + fixed) }
        XCTAssertEqual(turns.first { $0.id == unknown[0] }?.personID, a)
        XCTAssertEqual(turns.first { $0.id == fixed[0] }?.personID, b)
        XCTAssertEqual(turns.first { $0.id == fixed[0] }?.assignment, .owner)
        XCTAssertTrue(try XCTUnwrap(f.store.profile(personID: a)).recognizesAutomatically)
    }
    func testWeightingContentIdempotencyAndDurability() throws {
        let f = try fixture(), person = try f.person("Dana"), id = "sample"
        let seed = try f.batch(0, [vector(0)]); try f.store.tag(f.speaker(seed), as: person)
        try f.store.enroll(personID: person, id: id, sample: sample(vector(1)), start: 1, end: 14001)
        try f.store.enroll(personID: person, id: id, sample: sample(vector(1)), start: 1, end: 14001)
        try f.store.enroll(personID: person, id: "same-bytes-new-id", sample: sample(vector(1)), start: 1, end: 14001)
        XCTAssertEqual(try f.store.enrolledSamples(personID: person).count, 1)
        XCTAssertEqual(try f.store.enrollmentAudio(id: id, personID: person), sample(vector(1)).pcm)
        try f.db.queue.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT weight FROM voice_sample WHERE enrollment_id=?", arguments: [id]), 40)
            let center = try XCTUnwrap(f.store.profiles(db).first { $0.personID == person }?.centroid)
            XCTAssertEqual(VoiceMath.cosine(center, vector(1)), 40 / sqrt(1700), accuracy: 0.001)
        }
    }
    func testDeleteRebuildsVoiceAndKeepsOtherRecordings() throws {
        let f = try fixture(), person = try f.person("Dana")
        try f.store.enroll(personID: person, id: "one", sample: sample(vector(0)), start: 0, end: 14000)
        try f.store.enroll(personID: person, id: "two", sample: sample(vector(1), value: 2), start: 20000, end: 34000)
        try f.store.deleteEnrollment(id: "two", personID: person)
        XCTAssertNil(try f.store.enrollmentAudio(id: "two", personID: person))
        XCTAssertEqual(try f.store.enrolledSamples(personID: person).map(\.id), ["one"])
        try f.db.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT kind FROM owner_action ORDER BY id DESC LIMIT 1"), "voice-sample-delete")
            let center = try XCTUnwrap(f.store.profiles(db).first { $0.personID == person }?.centroid)
            XCTAssertGreaterThan(VoiceMath.cosine(center, vector(0)), 0.999)
            XCTAssertLessThan(VoiceMath.cosine(center, vector(1)), 0.001)
        }
    }
    func testForgetVoiceRemovesAudioAndEmbeddings() throws {
        let f = try fixture(), person = try f.person("Dana")
        try f.store.enroll(personID: person, id: "one", sample: sample(vector(0)), start: 0, end: 14000)
        try f.store.forgetVoice(personID: person)
        XCTAssertEqual(try f.store.enrolledSamples(personID: person), [])
        XCTAssertNil(try f.store.enrollmentAudio(id: "one", personID: person))
        XCTAssertNil(try f.store.profile(personID: person))
    }
    final class Diarizer: SpeakerDiarizing {
        var heard: [DiarizedTurn] = []
        var embeds = [[Float]]()
        func prepare() async throws {}
        func turns(in samples: [Float]) async throws -> [DiarizedTurn] { heard }
        func embeddings(in samples: [Float], spans: [Range<Double>]) async throws -> [[Float]] { embeds }
        func release() {}
    }
    func testTwoSpeakersRejectedBeforeEmbedding() async throws {
        let d = Diarizer(); d.heard = [.init(label: "a", start: 0, end: 7), .init(label: "b", start: 7, end: 14)]
        do { _ = try await VoiceEnrollment.analyze([Float](repeating: 0.1, count: 14 * 16000), diarizer: d); XCTFail("accepted two speakers") }
        catch { XCTAssertEqual(error as? VoiceEnrollmentError, .multipleSpeakers) }
    }
    func testShortSpeechExplainsHowMuchMoreAndQuietDistortedAudioRejected() async throws {
        let d = Diarizer(); d.heard = [.init(label: "a", start: 0, end: 6)]
        do { _ = try await VoiceEnrollment.analyze([Float](repeating: 0.1, count: 6 * 16000), diarizer: d); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceEnrollmentError, .tooShort(2)) }
        d.heard = [.init(label: "a", start: 0, end: 14)]
        for value in [Float(0.0001), Float(1)] {
            do { _ = try await VoiceEnrollment.analyze([Float](repeating: value, count: 14 * 16000), diarizer: d); XCTFail() }
            catch { XCTAssertEqual(error as? VoiceEnrollmentError, .noisy) }
        }
    }
    func testUsablePartialSampleProducesOneNormalizedContribution() async throws {
        let d = Diarizer(); d.heard = [.init(label: "a", start: 0, end: 14)]; d.embeds = [vector(0).map { $0 * 10 }]
        let usable = try await VoiceEnrollment.analyze([Float](repeating: 0.1, count: 14 * 16000), diarizer: d)
        XCTAssertEqual(usable.seconds, 14); XCTAssertEqual(usable.pcm.count, 14 * 32000)
        XCTAssertEqual(usable.embedding, vector(0))
    }
    func testRerecordReplacesOnlyAfterUsableSave() throws {
        let f = try fixture(), person = try f.person("Dana")
        try f.store.enroll(personID: person, id: "original", sample: sample(vector(0)), start: 1, end: 14001)
        let short = VoiceEnrollment.UsableSample(pcm: Data(repeating: 2, count: 3 * 32000), embedding: vector(1), seconds: 3)
        XCTAssertThrowsError(try f.store.enroll(personID: person, id: "replacement", sample: short, start: 15000, end: 18000, replacingID: "original"))
        XCTAssertEqual(try f.store.enrolledSamples(personID: person).map(\.id), ["original"])
        try f.store.enroll(personID: person, id: "replacement", sample: sample(vector(1), value: 2), start: 15000, end: 29000, replacingID: "original")
        XCTAssertEqual(try f.store.enrolledSamples(personID: person).map(\.id), ["replacement"])
        XCTAssertNil(try f.store.enrollmentAudio(id: "original", personID: person))
    }
    /// Embeds each span on its own, like the real WeSpeaker call.
    final class SpanDiarizer: SpeakerDiarizing {
        var heard: [DiarizedTurn] = []
        var vector: (Range<Double>) -> [Float] = { _ in [] }
        func prepare() async throws {}
        func turns(in samples: [Float]) async throws -> [DiarizedTurn] { heard }
        func embeddings(in samples: [Float], spans: [Range<Double>]) async throws -> [[Float]] { spans.map(vector) }
        func release() {}
    }
    /// ENR1 audit: conversation turns under a second never get a voice vector (too unreliable).
    /// A short "yeah" in natural speech must not sink an otherwise clean sample as "too noisy".
    func testShortSpanDoesNotRejectAnOtherwiseCleanSample() async throws {
        let d = SpanDiarizer(), steady = vector(0), unreliable = vector(1)
        d.heard = [.init(label: "a", start: 0, end: 6), .init(label: "a", start: 6.5, end: 7), .init(label: "a", start: 7.5, end: 14)]
        d.vector = { $0.upperBound - $0.lowerBound < 1 ? unreliable : steady }
        let usable = try await VoiceEnrollment.analyze([Float](repeating: 0.1, count: 14 * 16000), diarizer: d)
        XCTAssertEqual(usable.embedding, steady)
        XCTAssertEqual(usable.seconds, 13, accuracy: 0.01)
    }
    /// ENR1 audit (never all or nothing): one quiet stretch is left out; the clean rest is kept.
    func testQuietStretchIsLeftOutAndTheCleanRestKept() async throws {
        let d = SpanDiarizer(), steady = vector(0)
        d.heard = [.init(label: "a", start: 0, end: 10), .init(label: "a", start: 10.5, end: 12.5)]
        d.vector = { _ in steady }
        var audio = [Float](repeating: 0.1, count: 13 * 16000)
        for index in Int(10.5 * 16000)..<Int(12.5 * 16000) { audio[index] = 0.0001 }
        let usable = try await VoiceEnrollment.analyze(audio, diarizer: d)
        XCTAssertEqual(usable.seconds, 10, accuracy: 0.01)
        XCTAssertEqual(usable.pcm.count, 10 * 32000)
    }
    func testBroadbandNoiseRejectedEvenWhenDiarizerSuggestsOneSpeaker() async throws {
        let d = Diarizer(); d.heard = [.init(label: "a", start: 0, end: 14)]; d.embeds = [vector(0)]
        var seed: UInt64 = 42
        let noise: [Float] = (0..<14 * 16000).map { _ in
            seed = seed &* 6364136223846793005 &+ 1
            return Float(Int64(bitPattern: seed)) / Float(Int64.max) * 0.15
        }
        do { _ = try await VoiceEnrollment.analyze(noise, diarizer: d); XCTFail("accepted broadband noise") }
        catch { XCTAssertEqual(error as? VoiceEnrollmentError, .noisy) }
    }

}

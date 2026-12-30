import XCTest
import GRDB
@testable import Recap

final class VoiceEnrollmentForgetTests: ForgetTestCase {
    func testTimeRangeForgetRemovesTheRecordingAndEmbeddingTogether() async throws {
        let f = try ForgetFixture()
        try f.chunk("A quiet afternoon", 1000, 15000)
        let person = try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dana',1)"); return db.lastInsertedRowID
        }
        let speakers = SpeakerStore(database: f.database)
        var vector = [Float](repeating: 0, count: 256); vector[0] = 1
        let sample = VoiceEnrollment.UsableSample(pcm: Data(repeating: 1, count: 14 * 32000), embedding: vector, seconds: 14)
        try speakers.enroll(personID: person, id: "forgotten-sample", sample: sample, start: 1000, end: 15000)
        XCTAssertEqual(try speakers.enrolledSamples(personID: person).count, 1)
        _ = try await f.forget(1000, 15000)
        XCTAssertTrue(try speakers.enrolledSamples(personID: person).isEmpty)
        XCTAssertNil(try speakers.enrollmentAudio(id: "forgotten-sample", personID: person))
        let center = try await f.database.queue.read { try speakers.profiles($0).first { $0.personID == person }?.centroid }
        XCTAssertNil(center)
    }
    func testTimeForgetFindsAPhoneOnlySampleWithoutAnyPendantSegment() async throws {
        let f = try ForgetFixture()
        let person = try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dana',1)"); return db.lastInsertedRowID
        }
        let speakers = SpeakerStore(database: f.database)
        var vector = [Float](repeating: 0, count: 256); vector[0] = 1
        try speakers.enroll(personID: person, id: "phone-only", sample: .init(pcm: Data(repeating: 1, count: 14 * 32000), embedding: vector, seconds: 14), start: 1000, end: 15000)
        let ranges = try f.forgetter().ranges(start: 1000, end: 15000)
        XCTAssertEqual(ranges.count, 1)
        _ = try await f.forget(1000, 15000)
        XCTAssertTrue(try speakers.enrolledSamples(personID: person).isEmpty)
        XCTAssertNil(try speakers.enrollmentAudio(id: "phone-only", personID: person))
    }

}

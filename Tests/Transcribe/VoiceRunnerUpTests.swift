import XCTest
import GRDB
@testable import Recap

/// VR2: the batch voice decides. A short turn keeps the batch's name and its own score as confidence, even when its
/// fingerprint is closer to another person than the batch centroid is.
final class VoiceRunnerUpTests: XCTestCase {
    private func vector(_ parts: [Int: Float]) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        for (axis, value) in parts { v[axis] = value }
        return v
    }

    func testAShortTurnKeepsTheBatchVoicesName() throws {
        let database = try RecapDatabase(path: ":memory:")
        let store = SpeakerStore(database: database)
        let people = PeopleTopicsStore(database: database)
        let ann = try people.addPerson(name: "Ann"), ben = try people.addPerson(name: "Ben")
        // t1 is 0.65 Ann and 0.62 Ben: too close to call on its own. t2 is clearly Ann, and leans toward Ben's counter-example,
        // which pulls the batch centroid closer to it than to Ben, so the batch alone never weighs Ben.
        let t1 = vector([0: 0.65, 1: 0.62, 3: 0.44]), t2 = vector([0: 0.7, 2: 0.714])
        var turns: [Int64] = []
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [ann])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(self.vector([0: 1]))])
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [ben])
            let profile = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [profile, VoiceMath.encode(self.vector([1: 1]))])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'negative',?,1,1)",
                           arguments: [profile, VoiceMath.encode(self.vector([2: 1]))])
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'runner-up')")
            let segment = db.lastInsertedRowID
            for (index, embedding) in [t1, t2].enumerated() {
                let start = Int64(index) * 10_000
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness)
                    VALUES(?,?,?,0,'S1',?,-20)
                    """, arguments: [segment, start, start + 8_000, VoiceMath.encode(embedding)])
                turns.append(db.lastInsertedRowID)
            }
            try store.rematch(db)
        }
        let named = try database.queue.read { db in
            try turns.map { try Int64.fetchOne(db, sql: "SELECT person_id FROM speaker_turn WHERE id=?", arguments: [$0]) }
        }
        let confidence = try database.queue.read { db in
            try turns.map { try Double.fetchOne(db, sql: "SELECT confidence FROM speaker_turn WHERE id=?", arguments: [$0]) ?? 0 }
        }
        XCTAssertEqual(named[1], ann, "the clear turn is named")
        XCTAssertEqual(named[0], ann, "the batch voice is Ann, so its unclear turn is Ann too")
        XCTAssertLessThan(confidence[0], confidence[1], "each turn keeps its own score")
    }
}

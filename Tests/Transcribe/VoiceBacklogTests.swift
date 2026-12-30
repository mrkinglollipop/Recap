import XCTest
import GRDB
@testable import Recap

/// VOICE3: the Unknown Voices page's sorting: TV-like voices, similar voices as one row, and the sorted count.
final class VoiceBacklogTests: XCTestCase {
    private func store() throws -> SpeakerStore {
        let database = try RecapDatabase(path: ":memory:")
        return SpeakerStore(database: database)
    }
    private func vector(_ cosine: Float, axis: Int = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[0] = cosine; v[axis] = (1 - cosine * cosine).squareRoot()
        return v
    }
    private func group(_ id: Int64) -> VoiceGroup {
        let speaker = ConversationSpeaker(number: Int(id), turnIDs: [], personID: nil, personName: nil, isOwner: false,
                                          assignment: .none, confidence: nil, seconds: 10, firstStart: 0, clusters: [id])
        return VoiceGroup(id: id, speaker: speaker, conversations: [], seconds: 10, isShort: false)
    }
    private func turn(_ store: SpeakerStore, cluster: Int64?, _ embedding: [Float], loudness: Double = -20, person: Int64? = nil,
                      assignment: String = "none", suppressed: Int64? = nil) throws {
        try store.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["fixture-\(UUID().uuidString)"])
            let segment = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,voice_cluster,person_id,assignment,suppressed_profile_id)
                VALUES(?,0,10000,0,'S1',?,?,?,?,?,?)
                """, arguments: [segment, VoiceMath.encode(embedding), loudness, cluster, person, assignment, suppressed])
        }
    }

    func testTVLikeVoicesSimilarVoicesAndSortedCount() throws {
        let store = try store()
        let me = try PeopleTopicsStore(database: store.database).addPerson(name: "Marcus")
        try store.database.queue.write { db in
            try db.execute(sql: "UPDATE person SET is_self=1 WHERE id=?", arguments: [me])
            try db.execute(sql: "INSERT INTO voice_profile(kind,reason,created_at,updated_at) VALUES('non_person','media',1,1)")
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(0, axis: 9))])
        }
        // The owner, close to the pendant, tagged once (one sorted voice).
        try turn(store, cluster: 1, vector(1), loudness: -20, person: me, assignment: "owner")
        // 2 sounds like the TV the owner marked before; 3 is far quieter than the owner and like no one known.
        try turn(store, cluster: 2, vector(0.1, axis: 9))
        try turn(store, cluster: 3, vector(0, axis: 20), loudness: -45)
        // 4 and 5 are close to each other (0.8); 6 is a different voice.
        try turn(store, cluster: 4, vector(0, axis: 30))
        var close = [Float](repeating: 0, count: 256); close[30] = 0.8; close[31] = 0.6
        try turn(store, cluster: 5, close)
        try turn(store, cluster: 6, vector(0, axis: 40))
        let backlog = try store.voiceBacklog(groups: [4, 2, 3, 5, 6].map(group))
        XCTAssertEqual(backlog.media, [2, 3])
        XCTAssertEqual(backlog.similar, [4: [4, 5]])
        XCTAssertEqual(backlog.sorted, 1)
    }

    /// Dismissing a TV-group voice persists after the review closes.
    func testAVoiceKeptAsAPersonLeavesTheTVGroupForGood() throws {
        let store = try store()
        try store.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(kind,reason,created_at,updated_at) VALUES('non_person','media',1,1)")
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(0, axis: 9))])
        }
        try turn(store, cluster: 2, vector(0.1, axis: 9))
        try turn(store, cluster: 7, vector(0.2, axis: 9))
        XCTAssertEqual(try store.voiceBacklog(groups: [2, 7].map(group)).media, [2, 7])
        try store.keepAsPerson(clusters: [2], kept: true)
        let kept = try store.voiceBacklog(groups: [2, 7].map(group))
        XCTAssertEqual(kept.media, [7])
        XCTAssertEqual(try store.database.queue.read { try Int64.fetchOne($0, sql: "SELECT person_id FROM speaker_turn WHERE voice_cluster=2") }, nil,
                       "kept voices stay unnamed, to name now or later")
        try store.keepAsPerson(clusters: [2], kept: false)
        XCTAssertEqual(try store.voiceBacklog(groups: [2, 7].map(group)).media, [2, 7], "the arrow puts it back")
    }
}

import XCTest
import GRDB
@testable import Recap

final class ConversationServerForgetTests: ForgetTestCase {
    func testDeletingLastConversationForgetsTheEntireServerRecording() throws {
        let fixture = try ForgetFixture()
        let first = try fixture.conversation([("The first conversation.", 10_000, 15_000)])
        let last = try fixture.conversation([("The other conversation.", 1_200_000, 1_205_000)])
        try fixture.database.queue.write { db in
            try db.execute(sql: """
                UPDATE segment SET start_time=3,end_time=1207 WHERE id=1;
                INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms,sealed)
                    VALUES(1,300,1207000,1)
                    ON CONFLICT(segment_id) DO UPDATE SET sealed=1,consumed_through_ms=1207000;
                INSERT INTO server_processing(segment_id,state,updated_at) VALUES(1,'applied',1);
                INSERT INTO hosted_audio_copy(origin,account,segment_uid)
                    SELECT 'https://cloud.example.com','fixture-account',uid FROM segment WHERE id=1;
                """)
        }
        let firstDelete = try fixture.commit(10_000, 15_000)
        XCTAssertEqual(firstDelete.deletedConversations, [first])
        XCTAssertEqual(try fixture.conversationID(at: 1_200_000), last)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk WHERE segment_id=1"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM hosted_audio_forget WHERE start_ms=3000"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_forget_outbox WHERE start_ms=3000"), 0)

        let lastDelete = try fixture.commit(1_200_000, 1_205_000)
        XCTAssertEqual(lastDelete.deletedConversations, [last])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM hosted_audio_forget WHERE start_ms=3000 AND end_ms=1207000"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_forget_outbox WHERE start_ms=3000 AND end_ms=1207000"), 1)
    }

    func testAnUnappliedServerRecordingDoesNotGetAWholeForget() throws {
        let fixture = try ForgetFixture()
        let conversation = try fixture.conversation([("A conversation still being processed.", 10_000, 15_000)])
        try fixture.database.queue.write { db in
            try db.execute(sql: """
                UPDATE segment SET start_time=3,end_time=17 WHERE id=1;
                INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms,sealed)
                    VALUES(1,300,17000,1)
                    ON CONFLICT(segment_id) DO UPDATE SET sealed=1,consumed_through_ms=17000;
                INSERT INTO server_processing(segment_id,state,updated_at) VALUES(1,'running',1);
                """)
        }
        let result = try fixture.commit(10_000, 15_000)
        XCTAssertEqual(result.deletedConversations, [conversation])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_forget_outbox WHERE start_ms=3000"), 0)
    }
    func testSealedPhoneRecordingGetsAWholeForgetBeforeOrDuringKeepOnlyUpload() throws {
        let cases: [(String, String?)] = [("phone", nil), ("keep_only", nil), ("keep_only", UUID().uuidString.lowercased())]
        for (state, uploadID) in cases {
            let fixture = try ForgetFixture()
            let conversation = try fixture.conversation([("A completed phone conversation.", 10_000, 15_000)])
            try seedPhoneRecording(fixture, state: state, uploadID: uploadID, sealed: true)
            let result = try fixture.commit(10_000, 15_000)
            XCTAssertEqual(result.deletedConversations, [conversation])
            let forgets = try ServerForgetOutbox(database: fixture.database).unconfirmed()
            XCTAssertTrue(forgets.contains { $0.startMs == 3_000 && $0.endMs == 17_000 },
                          "The full recording must be tombstoned before a \(state) upload can leave its edges behind.")
        }
    }

    func testUnsealedPhoneRecordingDoesNotGetAWholeForget() throws {
        for state in ["phone", "keep_only"] {
            let fixture = try ForgetFixture()
            let conversation = try fixture.conversation([("One finished conversation in an unfinished recording.", 10_000, 15_000)])
            try seedPhoneRecording(fixture, state: state, uploadID: nil, sealed: false)
            let result = try fixture.commit(10_000, 15_000)
            XCTAssertEqual(result.deletedConversations, [conversation])
            let forgets = try ServerForgetOutbox(database: fixture.database).unconfirmed()
            XCTAssertFalse(forgets.contains { $0.startMs == 3_000 })
        }
    }

    private func seedPhoneRecording(_ fixture: ForgetFixture, state: String, uploadID: String?, sealed: Bool) throws {
        try fixture.write { db in
            try db.execute(sql: """
                UPDATE segment SET start_time=3,end_time=17 WHERE id=1;
                INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms,sealed)
                    VALUES(1,300,17000,?) ON CONFLICT(segment_id) DO UPDATE SET sealed=excluded.sealed,consumed_through_ms=17000;
                INSERT INTO server_processing(segment_id,state,upload_id,updated_at) VALUES(1,?,?,1);
                """, arguments: [sealed, state, uploadID])
        }
    }
}

import XCTest
import GRDB
@testable import Recap

/// LCL2 (b): when Cloud's transcript of offline audio replaces the phone's, a written recap is kept
/// and offered for Update (the late-transcript pattern), a recap still being asked for is never
/// bought twice, and SET1's close hold neither waits forever nor waits on a recap. Real builder,
/// repository swap and processing queue; no paid network calls.
final class LCL2RecapTests: ForgetTestCase {
    let cloud = OpenRouterTranscriber.provenance(model: "x-ai/grok-stt-2.0")

    /// One sealed segment of phone-written words that fell back while Cloud was offline.
    func fixture() throws -> ForgetFixture {
        let f = try ForgetFixture()
        try f.chunk("Phone words of the offline stretch", t0, t0 + 60_000)
        try f.write { db in
            try db.execute(sql: "UPDATE segment SET start_time=?,end_time=?,audio_path='audio/fixture-1' WHERE id=1", arguments: [Double(t0) / 1000, Double(t0 + 60_000) / 1000])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed,consumed_through_ms) VALUES(1,3000,0,1,?)", arguments: [t0 + 60_000])
        }
        let phone = try f.repository.beginReplacement(segment: 1, provenance: .apple, now: f.now)
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_run SET state='current',finished_at=?,wants_rank=30 WHERE id=?", arguments: [f.now, phone.buildingRunID])
            try db.execute(sql: "UPDATE transcript_chunk SET run_id=?,engine_id=? WHERE segment_id=1", arguments: [phone.buildingRunID, phone.engineID])
            try OfflineCloudRetry.record(db, segment: 1, cause: .offline, now: f.now)
        }
        return f
    }
    /// What the upgrade queue's automatic send hands the repository.
    func send(_ f: ForgetFixture) throws {
        let snapshot = try f.repository.beginReplacement(segment: 1, provenance: cloud, now: f.now)
        let pieces = snapshot.chunks.map {
            TimedTranscript(startUnixMilliseconds: UInt64(($0.start * 1000).rounded()), endUnixMilliseconds: UInt64(($0.end * 1000).rounded()),
                            text: "Cloud words of the offline stretch", engine: cloud.model, isFinal: true)
        }
        try f.repository.swapReplacement(snapshot, accepted: pieces, rejected: [], frameCount: 3000, consumedFileSize: 0,
                                         consumedThrough: XCTUnwrap(snapshot.end), wantedRank: 30, offlineRetry: true, now: f.now)
    }
    func retryState(_ f: ForgetFixture) throws -> String? { try f.value("SELECT state FROM cloud_offline_retry WHERE segment_id=1") }
    func texts(_ f: ForgetFixture) throws -> [String] { try f.rows("SELECT text FROM transcript_chunk ORDER BY start_time").map { $0["text"] } }

    func testAWrittenRecapIsKeptAndOfferedForUpdateNotBoughtAgain() throws {
        let f = try fixture()
        try f.builder.drain()
        let id = try f.conversationID(at: t0)
        XCTAssertEqual(try f.value("SELECT state FROM conversation WHERE id=?", [id]) as String?, "closed")

        // The first recap is queued: a send now would make the builder buy it again, so it waits.
        let deferral = try f.database.queue.read { try OfflineCloudRetry.recapDeferral($0, segment: 1) }
        XCTAssertEqual(deferral, "recap_running")
        let held = try f.database.queue.read { try OfflineCloudRetry.heldBack($0, segment: 1) }
        XCTAssertTrue(held)
        XCTAssertThrowsError(try send(f)) { XCTAssertEqual($0 as? TranscriptRepository.WriteError, .recapInFlight) }
        XCTAssertEqual(try texts(f), ["Phone words of the offline stretch"])
        XCTAssertEqual(try retryState(f), "waiting")
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_run WHERE state='building'"), 0)

        try f.extract(id, extraction(title: "Meeting", gist: "The phone recap", items: []))
        let after = try f.database.queue.read { try OfflineCloudRetry.recapDeferral($0, segment: 1) }
        XCTAssertNil(after)
        let jobs = try f.count("SELECT count(*) FROM job_attempt")
        try send(f)
        try f.builder.drain()
        XCTAssertEqual(try texts(f), ["Cloud words of the offline stretch"])
        XCTAssertEqual(try retryState(f), "replaced")
        XCTAssertTrue(try f.desired(id).isEmpty, "a written recap is never rewritten automatically")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_attempt"), jobs, "nothing is billed")
        XCTAssertEqual(try f.value("SELECT json_extract(body,'$.gist') FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]) as String?, "The phone recap")
        XCTAssertEqual(try f.value("SELECT json_extract(update_hint,'$.transcript_improved') FROM conversation WHERE id=?", [id]) as Int?, 1,
                       "the card offers Better transcript · Update recap")
    }

    func testTheCloseWaitsForTheSendOnlyWhileItCanStillRun() throws {
        let f = try fixture()
        let builder = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                                          tuning: .init(settle: .init(aim: { .engine(self.cloud) })))
        try builder.drain()
        let id = try f.conversationID(at: t0)
        XCTAssertEqual(try f.value("SELECT state FROM conversation WHERE id=?", [id]) as String?, "open",
                       "SET1: the recap waits for Cloud's transcript, so it is written once")
        XCTAssertTrue(try f.desired(id).isEmpty)
        // Past the age limit the send will not run, so the hold lets go and the recap is written from the phone's words.
        try f.write { try OfflineCloudRetry.sweep($0, now: f.now) { _ in true } }
        XCTAssertEqual(try retryState(f), "expired")
        XCTAssertEqual(try f.value("SELECT wants_rank FROM transcript_run WHERE state='current'") as Int?, STTProvenance.apple.rank)
        try builder.drain()
        XCTAssertEqual(try f.value("SELECT state FROM conversation WHERE id=?", [id]) as String?, "closed")
        XCTAssertEqual(try f.desired(id).count, 1)
    }
}

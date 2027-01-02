import XCTest
import GRDB
@testable import Recap

/// A recording that was unsealed when its last conversation was forgotten must still be
/// tombstoned as a whole when it later seals and goes up as an ordinary keep-only copy.
final class SealedRecordingAfterForgetTests: XCTestCase {
    private struct Recording {
        let segment: Int64
        let uid: String
        let startMs: Int64
        let through: Int64
        let mid: Int64
    }

    private enum Mode: Equatable {
        case unsealedWithForget, untouchedSealed, missingEndTime, unfinishedConnectorDelete
        case survivingChunk, formingConversation
    }

    func testSealingAfterAnEarlierForgetTombstonesWholeRecordingBeforeKeepOnly() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let recording = try prepare(f, sealed: false)
        try f.execute("UPDATE transcription_progress SET sealed=1 WHERE segment_id=?", [recording.segment])

        _ = await f.engine.tick()

        let forget = ServerProcessingWire.Forget(forgetId: "fr-recording-\(recording.uid)-\(recording.startMs)-\(recording.through)",
                                                 segmentUid: recording.uid, startMs: recording.startMs, endMs: recording.through)
        XCTAssertEqual(f.server.forgetBatches.flatMap { $0 }, [forget])
        let forgetIndex = try XCTUnwrap(f.server.calls.firstIndex(of: "forgets"), "\(f.server.calls)")
        let beginIndex = try XCTUnwrap(f.server.calls.firstIndex(of: "begin"), "\(f.server.calls)")
        XCTAssertLessThan(forgetIndex, beginIndex, "the whole-recording tombstone must go before the keep-only upload")
        XCTAssertEqual(f.server.manifests.values.map(\.process), [false])
        XCTAssertEqual(try f.processingState(), "kept")
    }

    func testPendingWholeForgetFencesKeepOnlyUploadUntilConfirmed() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let recording = try prepare(f)
        f.server.forgetState = { _ in "pending" }

        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "keep_only")
        XCTAssertTrue(f.server.manifests.isEmpty, "no keep-only copy before its whole-recording tombstone is confirmed")
        XCTAssertEqual(f.server.forgetBatches.count, 1)

        // Another tick while the server still reports pending leaves the upload fenced and keeps one outbox row.
        _ = await f.engine.tick()
        XCTAssertTrue(f.server.manifests.isEmpty)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_forget_outbox WHERE start_ms=? AND end_ms=?",
                                 [recording.startMs, recording.through]), 1)

        f.server.forgetState = { _ in "done" }
        _ = await f.engine.tick()
        XCTAssertEqual(f.server.manifests.values.map(\.process), [false])
        XCTAssertEqual(try f.processingState(), "kept")
    }

    func testLatePersonalCatchUpDoesNotWriteHostedForgetForOlderHostedCopy() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let recording = try prepare(f, hostedCopy: true)
        let hostedBefore = try f.strings("SELECT start_ms||'-'||end_ms FROM hosted_audio_forget ORDER BY forget_id")
        XCTAssertEqual(hostedBefore, ["\(recording.mid)-\(recording.mid + 1000)"], "only the earlier partial hosted forget exists")

        _ = await f.engine.tick()

        XCTAssertEqual(f.server.forgetBatches.flatMap { $0 }.map { [$0.startMs, $0.endMs] },
                       [[recording.startMs, recording.through]], "the personal whole-recording forget went out")
        XCTAssertEqual(try f.strings("SELECT start_ms||'-'||end_ms FROM hosted_audio_forget ORDER BY forget_id"),
                       hostedBefore, "late personal catch-up must not add a hosted whole-recording forget")
    }

    func testSealingPreservesUnsealedUntouchedAndWantedRecordings() async throws {
        for mode in [Mode.unsealedWithForget, .untouchedSealed, .missingEndTime, .unfinishedConnectorDelete,
                     .survivingChunk, .formingConversation] {
            let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
            let recording = try prepare(f, sealed: mode != .unsealedWithForget,
                                        oldForget: mode != .untouchedSealed,
                                        connector: mode == .unfinishedConnectorDelete,
                                        endTime: mode != .missingEndTime)
            if mode == .survivingChunk {
                try f.execute("INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'kept words','fake')",
                              [recording.segment, Double(recording.startMs + 100) / 1000, Double(recording.startMs + 2000) / 1000])
            }
            if mode == .formingConversation {
                try f.execute("INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2023-11-14','open')",
                              [recording.startMs + 100, recording.startMs + 2000])
            }

            _ = await f.engine.tick()

            let whole = f.server.forgetBatches.flatMap { $0 }.filter {
                $0.segmentUid == recording.uid && $0.startMs == recording.startMs && $0.endMs == recording.through
            }
            switch mode {
            case .unsealedWithForget:
                XCTAssertEqual(whole, [], "an unsealed recording may still gain conversations")
                XCTAssertEqual(try f.processingState(), "phone")
                XCTAssertTrue(f.server.manifests.isEmpty)
            case .untouchedSealed, .missingEndTime, .unfinishedConnectorDelete, .survivingChunk, .formingConversation:
                XCTAssertEqual(whole, [], "\(mode) still has wanted audio or lacks closure evidence")
                XCTAssertEqual(f.server.manifests.values.map(\.process), [false])
                XCTAssertEqual(try f.processingState(), "kept")
            }
        }
    }

    func testSealedReleasedWithUploadCatchesUpWithoutAnotherUpload() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let recording = try prepare(f, sealed: false)
        try f.execute("UPDATE transcription_progress SET sealed=1 WHERE segment_id=?", [recording.segment])
        try f.execute("UPDATE server_processing SET state='released',upload_id='fixture-upload' WHERE segment_id=?",
                      [recording.segment])

        _ = await f.engine.tick()

        let forget = ServerProcessingWire.Forget(forgetId: "fr-recording-\(recording.uid)-\(recording.startMs)-\(recording.through)",
                                                 segmentUid: recording.uid, startMs: recording.startMs, endMs: recording.through)
        XCTAssertEqual(f.server.forgetBatches.flatMap { $0 }, [forget])
        XCTAssertTrue(f.server.manifests.isEmpty, "a released copy catches up its tombstone without another upload")
        XCTAssertEqual(try f.processingState(), "released")
    }

    func testThisIPhoneOnlyReleasedWithUploadCatchesUpWholeRecordingWithoutUpload() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let recording = try prepare(f, sealed: false)
        try f.execute("UPDATE transcription_progress SET sealed=1 WHERE segment_id=?", [recording.segment])
        try f.execute("UPDATE server_processing SET state='released',upload_id='fixture-upload' WHERE segment_id=?",
                      [recording.segment])

        // A separate phone-only recording must not get a tombstone just because the first has a receipt.
        let localStart = recording.through + 60_000, localEnd = localStart + 60_000
        try f.execute("""
            INSERT INTO segment(id,uid,kind,start_time,end_time) VALUES(99,'phone-only','audio',?,?);
            INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms,sealed) VALUES(99,300,?,1);
            INSERT INTO server_processing(segment_id,state,updated_at) VALUES(99,'phone',1);
            INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(99,?,?,'none');
            """, [Double(localStart) / 1_000, Double(localEnd) / 1_000, localEnd, localStart + 5_000, localStart + 6_000])
        try f.execute("UPDATE server_forget_outbox SET sent_state='done'")

        _ = await f.engine.tick()

        let forget = ServerProcessingWire.Forget(forgetId: "fr-recording-\(recording.uid)-\(recording.startMs)-\(recording.through)",
                                                 segmentUid: recording.uid, startMs: recording.startMs, endMs: recording.through)
        XCTAssertEqual(f.server.forgetBatches.flatMap { $0 }, [forget])
        XCTAssertTrue(f.server.manifests.isEmpty, "This iPhone only sends the tombstone without enabling uploads")
        XCTAssertEqual(try f.processingState(), "released")
    }

    private enum ReleasedCase: Equatable { case receiptless, unsealed, wanted }

    func testReleasedReceiptlessUnsealedAndWantedArePreserved() async throws {
        for mode in [ReleasedCase.receiptless, .unsealed, .wanted] {
            let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
            let recording = try prepare(f, sealed: mode != .unsealed, oldForget: true)
            let uploadID: String? = mode == .receiptless ? nil : "fixture-upload"
            try f.execute("UPDATE server_processing SET state='released',upload_id=? WHERE segment_id=?",
                          [uploadID, recording.segment])
            if mode == .wanted {
                try f.execute("INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'kept words','fake')",
                              [recording.segment, Double(recording.startMs + 100) / 1000, Double(recording.startMs + 2000) / 1000])
            }

            _ = await f.engine.tick()

            let whole = f.server.forgetBatches.flatMap { $0 }.filter {
                $0.segmentUid == recording.uid && $0.startMs == recording.startMs && $0.endMs == recording.through
            }
            XCTAssertEqual(whole, [], "\(mode) must not be caught up")
            XCTAssertTrue(f.server.manifests.isEmpty)
            XCTAssertEqual(try f.processingState(), "released")
        }
    }

    @discardableResult
    private func prepare(_ f: ServerProcessingFixture, sealed: Bool = true, oldForget: Bool = true,
                         connector: Bool = false, endTime: Bool = true, hostedCopy: Bool = false) throws -> Recording {
        let segment = try f.segmentID(), uid = try f.uid()
        let startMs = try XCTUnwrap(try f.int("SELECT CAST(round(start_time*1000) AS INTEGER) FROM segment WHERE id=?", [segment]))
        let bytes = try Data(contentsOf: f.url)
        let through = try XCTUnwrap(try ServerResultIngest.count(url: f.url, byteLimit: UInt64(bytes.count))).through
        let mid = startMs + (through - startMs) / 2
        try f.execute("UPDATE segment SET start_time=?,end_time=? WHERE id=?",
                      [Double(startMs) / 1000, Double(through) / 1000, segment])
        if !endTime { try f.execute("UPDATE segment SET end_time=NULL WHERE id=?", [segment]) }
        try f.execute("""
            INSERT INTO transcription_progress(segment_id,frame_count,consumed_through_ms,sealed)
            VALUES(?,300,?,?) ON CONFLICT(segment_id) DO UPDATE SET
                consumed_through_ms=excluded.consumed_through_ms,sealed=excluded.sealed
            """, [segment, through, sealed ? 1 : 0])
        try f.execute("INSERT INTO server_processing(segment_id,state,updated_at) VALUES(?,'phone',1)", [segment])
        if hostedCopy {
            try f.execute("INSERT INTO hosted_audio_copy(origin,account,segment_uid) VALUES('https://cloud.example.com','fixture-account',?)",
                          [uid])
        }
        if oldForget {
            if connector {
                try f.execute("""
                    INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio,connector_source_sha256)
                    VALUES(?,?,?,'none','fixture-sha')
                    """, [segment, mid, mid + 1000])
            } else {
                try f.execute("INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(?,?,?,'none')",
                              [segment, mid, mid + 1000])
            }
            try f.execute("UPDATE server_forget_outbox SET sent_state='done'")
        }
        return Recording(segment: segment, uid: uid, startMs: startMs, through: through, mid: mid)
    }
}

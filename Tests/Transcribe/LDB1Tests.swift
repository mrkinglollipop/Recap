import XCTest
import GRDB
@testable import Recap

/// LDB1: long recordings can resume a partially completed Cloud upgrade. These tests exercise the real upgrade
/// path on a long fixture written and partly upgraded by earlier schema versions.
final class LDB1Tests: XCTestCase {
    static let cloud = STTProvenance(engine: "openrouter-stt", model: "x-ai/grok-stt-2.0", quantization: "provider",
                                     version: "audio/transcriptions-v1", rank: 30)
    static let start: UInt64 = 1_796_360_100_000 // Fixture start in Unix milliseconds.
    static let minutes = 222

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ldb1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    /// Hours of 20 ms pendant frames; the capture store rotates them into 10-minute files.
    private func capture(_ root: URL, minutes: Int = LDB1Tests.minutes, rotation: UInt64 = 600) throws -> [URL] {
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: root.appendingPathComponent("audio/live"), rotationSeconds: rotation, synchronize: { _ in })
        for index in 0..<(minutes * 60 * 50) {
            try store.append(.init(arrivalUnixMilliseconds: Self.start + UInt64(index * 20), packetID: UInt16(truncatingIfNeeded: index), source: .live, opus: packet))
        }
        try store.close()
        return try store.segmentURLs()
    }
    /// Eight diarized pieces per 30-second batch: 3,552 for the complete recording.
    static func pieces(start: UInt64, duration: UInt64 = 30_000) -> [TimedTranscript] {
        (0..<8).map { turn in
            let lo = start + duration * UInt64(turn) / 8, hi = start + duration * UInt64(turn + 1) / 8
            let text = "Line \(lo).\(turn) about the quarterly plan, isn't it \"done\"?"
            return .init(startUnixMilliseconds: lo, endUnixMilliseconds: hi, text: text,
                         engine: cloud.model, isFinal: true,
                         words: [.init(startUnixMilliseconds: lo, endUnixMilliseconds: hi, text: text)],
                         providerSpeakerHints: [.init(startUnixMilliseconds: lo, endUnixMilliseconds: hi,
                             text: text, speaker: "speaker_\(turn % 3)", source: "provider")])
        }
    }
    private func cloudQueue(_ r: TranscriptRepository, calls: LDB1Counter = LDB1Counter(),
                            fail: @escaping (Int) -> Error? = { _ in nil },
                            during: @escaping (Int) throws -> Void = { _ in }) -> TranscriptionUpgradeQueue {
        TranscriptionUpgradeQueue(repository: r, settle: nil, brief: nil) {
            .init(provenance: Self.cloud, maxChunkSeconds: 30, makeEngines: { _ in {
                LDB1Engine { duration in
                    let call = calls.next()
                    try during(call)
                    if let error = fail(call) { throw error }
                    return Self.pieces(start: 0, duration: duration)
                }
            } })
        }
    }
    private func draft(_ r: TranscriptRepository) async throws {
        try await TranscriptionCoordinator(repository: r, maxChunkSeconds: 30) {
            ParakeetEngine(provenance: .apple) { _ in "Apple draft words for this stretch of the meeting" }
        }.catchUp()
    }
    private func failures(_ r: TranscriptRepository) throws -> [String] {
        try r.database.queue.read { try String.fetchAll($0, sql: "SELECT COALESCE(error,'') FROM transcript_run WHERE state='failed' ORDER BY id") }
    }
    private func cloudSegments(_ r: TranscriptRepository) throws -> Int {
        try r.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id WHERE r.state='current' AND e.engine='openrouter-stt'")!
        }
    }

    // MARK: Step 1: the failure explains itself

    func testDatabaseFailureDetailNamesCodesMessageAndStatementWithoutValues() throws {
        let error = DatabaseError(resultCode: .SQLITE_ERROR, message: "no such table: main.transcript_fts_old",
                                  sql: "INSERT INTO transcript_chunk(text,engine) VALUES(?, 'Secret words here') -- \"quoted text\"",
                                  arguments: ["private transcript text"], publicStatementArguments: true)
        let detail = TranscriptionUpgradeFailure.detail(error)
        XCTAssertTrue(detail.hasPrefix("SQLite 1/1: no such table: main.transcript_fts_old in: INSERT INTO transcript_chunk(text,engine)"), detail)
        XCTAssertFalse(detail.contains("Secret"), detail)
        XCTAssertFalse(detail.contains("private transcript"), detail)
        XCTAssertFalse(detail.contains("quoted text"), detail)
        let constraint = DatabaseError(resultCode: .SQLITE_CONSTRAINT_CHECK, message: "CHECK constraint failed: end_time >= start_time", sql: "UPDATE x SET a=?")
        XCTAssertEqual(TranscriptionUpgradeFailure.detail(constraint), "SQLite 19/275: CHECK constraint failed: end_time >= start_time in: UPDATE x SET a=?")
        XCTAssertEqual(TranscriptionUpgradeFailure.withoutLiterals(#"near "VALUES": syntax error"#), "near ?: syntax error")
        XCTAssertEqual(TranscriptionUpgradeFailure.withoutLiterals(#"fts5: syntax error near "two words""#), "fts5: syntax error near ?")
        XCTAssertEqual(TranscriptionUpgradeFailure.withoutLiterals("x'0102' and 'it''s'"), "? and ?")
        XCTAssertEqual(TranscriptionUpgradeFailure.withoutLiterals("SELECT \"Secret\", ? -- private comment\n/* more private text */ FROM t"), "SELECT ?, ?    FROM t")
        let longSQL = "INSERT INTO transcript_chunk(" + Array(repeating: "column", count: 50).joined(separator: ",") + ") VALUES(?)"
        XCTAssertTrue(TranscriptionUpgradeFailure.detail(DatabaseError(sql: longSQL)).contains(longSQL))
        // Stored as the run's error and shown on Home through `describe`.
        XCTAssertEqual(TranscriptionUpgradeFailure.describe(code: "engine_error: " + detail), detail)
    }

    // MARK: Step 2: reproduce

    func testLongRecordingFreshDatabaseUpgradesEverySegment() async throws {
        let root = try root()
        let r = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
        let files = try capture(root)
        XCTAssertEqual(files.count, 23)
        for file in files { try r.register(url: file) }
        try await draft(r)
        try await cloudQueue(r).catchUp()
        XCTAssertEqual(try failures(r), [])
        XCTAssertEqual(try cloudSegments(r), 23)
        try await r.database.queue.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk"), 3552)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE provider_speaker_hints IS NOT NULL"), 3552)
            try db.execute(sql: "INSERT INTO transcript_fts(transcript_fts,rank) VALUES('integrity-check',1)")
        }
    }
    /// Start with a legacy schema, an Apple draft and a resumable Cloud attempt. Test both the pre-CTX1 checkpoint
    /// migration and the 22c150c migration boundary.
    func testLongLegacyCheckpointSurvivesMigrationRestartAndCorrections() async throws {
        for boundary in ["calb1-calendar-events", "ctx1-transcription-pass"] {
            let root = try root(), path = root.appendingPathComponent("recap.sqlite").path
            let url = try XCTUnwrap(capture(root, rotation: 14_000).first)
            let old = try RecapDatabase(path: path, stopAfter: "v2-forget-chosen-bounds")
            let end = Self.start + UInt64(Self.minutes * 60_000)
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! NSNumber
            try await old.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path) VALUES(1,?,?,?)",
                    arguments: [Double(Self.start)/1000, Double(end)/1000, "audio/live/" + url.lastPathComponent])
                let apple = try Int64.fetchOne(db, sql: "SELECT id FROM stt_engine LIMIT 1") ?? { () -> Int64 in
                    try db.execute(sql: "INSERT INTO stt_engine(engine,model,quantization,version,rank) VALUES('apple-speech','SpeechTranscriber','system','old',10)")
                    return db.lastInsertedRowID
                }()
                try db.execute(sql: "INSERT INTO transcript_run(id,segment_id,engine_id,state,started_at,finished_at) VALUES(1,1,?,'current',1,2)", arguments: [apple])
                try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed,consumed_through_ms) VALUES(1,666000,?,1,?)", arguments: [size.int64Value,end])
                for batch in 0..<444 {
                    for piece in Self.pieces(start: Self.start + UInt64(batch * 30_000)) {
                        try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,run_id,engine_id) VALUES(1,?,?,?,'Apple',1,?)",
                            arguments: [Double(piece.startUnixMilliseconds)/1000, Double(piece.endUnixMilliseconds)/1000, "Apple draft " + piece.text,apple])
                    }
                }
                try db.execute(sql: "INSERT INTO bookmark(segment_id,time,label) VALUES(1,?,'Keep bookmark')", arguments: [Double(Self.start)/1000])
            }
            try old.queue.close()
            let previous = try RecapDatabase(path: path, stopAfter: boundary)
            let r = try TranscriptRepository(database: previous, root: root, rewriteAfterCommit: false)
            let snap = try r.beginReplacement(segment: 1, provenance: Self.cloud, now: 3)
            let identity = try TranscriptionCheckpoint.identity(snapshot: snap, provenance: Self.cloud, url: url, chunkSeconds: 30)
            let doneBatches = 418 // 94% of audio already transcribed on an older build.
            let staged = (0..<doneBatches).flatMap { Self.pieces(start: Self.start + UInt64($0 * 30_000)) }
            let checkpoint = TranscriptionCheckpoint(frames: doneBatches * 1500,
                through: Int64(Self.start) + Int64(doneBatches * 30_000), pieces: staged)
            try await previous.queue.write { db in
                let body = try JSONEncoder().encode(checkpoint)
                if boundary == "ctx1-transcription-pass" {
                    try db.execute(sql: "INSERT INTO transcription_checkpoint(segment_id,identity,frames,body,engine) VALUES(1,?,?,?,?)", arguments: [identity,checkpoint.frames,body,Self.cloud.checkpointKey])
                } else {
                    try db.execute(sql: "INSERT INTO transcription_checkpoint(segment_id,identity,frames,body) VALUES(1,?,?,?)", arguments: [identity,checkpoint.frames,body])
                }
                try db.execute(sql: "UPDATE transcript_run SET state='failed',finished_at=4,error='engine_error: DatabaseError (GRDB.DatabaseError 1)' WHERE id=?", arguments: [snap.buildingRunID])
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,?,?,'2026-12-03','closed')", arguments: [Self.start,end])
                try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'openrouter','fixture',1,1,'cloud',2)")
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{\"title\":\"Keep recap\"}',0,1)")
            }
            try previous.queue.close()
            let current = try TranscriptRepository(database: RecapDatabase(path: path), root: root, rewriteAfterCommit: false)
            let first = LDB1Counter()
            do {
                try await cloudQueue(current, calls: first, fail: { $0 == 2 ? CancellationError() : nil }).catchUp()
                XCTFail("Expected app expiry")
            } catch is CancellationError { }
            XCTAssertEqual(first.count, 2)
            try await current.database.queue.read { db in
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT frames FROM transcription_checkpoint"), (doneBatches + 1) * 1500)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE engine='Apple'"), 3552, "Partial output must leave the full draft visible")
            }
            try current.database.queue.close()
            let reopened = try TranscriptRepository(database: RecapDatabase(path: path), root: root, rewriteAfterCommit: false)
            let remaining = LDB1Counter()
            try await cloudQueue(reopened, calls: remaining, during: { call in
                if call == 1 {
                    try reopened.database.queue.write { db in
                        try db.execute(sql: "UPDATE transcript_chunk SET text='Owner corrected this line' WHERE id IN (1,2,3)")
                    }
                }
            }).catchUp()
            XCTAssertEqual(remaining.count, 25, "Resume only the uncommitted tail after both migration and restart")
            XCTAssertEqual(try cloudSegments(reopened), 1)
            try await reopened.database.queue.write { db in
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcription_checkpoint"), 0)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk"), 3552)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE id IN (1,2,3) AND text='Owner corrected this line'"), 3)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT body FROM summary"), "{\"title\":\"Keep recap\"}")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM bookmark"), 1)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_run WHERE state='failed'"), 1)
                XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
                try db.execute(sql: "INSERT INTO transcript_fts(transcript_fts,rank) VALUES('integrity-check',1)")
            }
            try reopened.database.queue.close()
        }
    }

    /// A real SQLite error inside swap's DELETE must reach the stored failure, without bound text.
    func testSQLFailureFromTriggerIsStoredWithStatementAndNoArguments() async throws {
        let root = try root()
        let r = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
        for file in try capture(root, minutes: 1) { try r.register(url: file) }
        try await draft(r)
        try await r.database.queue.write { db in
            try db.execute(sql: "CREATE TRIGGER ldb1_broken_delete AFTER DELETE ON transcript_chunk BEGIN INSERT INTO ldb1_missing_table VALUES(old.text); END")
        }
        try await cloudQueue(r).catchUp()
        let detail = try XCTUnwrap(failures(r).last)
        XCTAssertTrue(detail.contains("SQLite 1/1: no such table: main.ldb1_missing_table"), detail)
        XCTAssertTrue(detail.contains("DELETE FROM transcript_chunk"), detail)
        XCTAssertFalse(detail.contains("Apple draft words"), detail)
        XCTAssertEqual(try cloudSegments(r), 0)
    }

}

final class LDB1Counter: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
}

private final class LDB1Engine: ProvenancedSTTEngine {
    let provenance = LDB1Tests.cloud
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private let reply: (UInt64) throws -> [TimedTranscript]
    private var duration: UInt64 = 0
    init(reply: @escaping (UInt64) throws -> [TimedTranscript]) {
        self.reply = reply
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { duration += UInt64(pcm.samples.count / 16) }
    func finish() async throws {
        do {
            for piece in try reply(duration) { continuation.yield(piece) }
            continuation.finish()
        } catch { continuation.finish(throwing: error); throw error }
    }
}

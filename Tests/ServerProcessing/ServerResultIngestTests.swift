import XCTest
import GRDB
@testable import Recap

/// Contract 3.4 and 3.5: every check that rejects a result writes nothing; a result lands in the phone's own tables.
final class ServerResultIngestTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)

    /// A segment the server owns with its job `done`, its result not yet applied.
    private func doneFixture() async throws -> (ServerProcessingFixture, String) {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        _ = await f.engine.tick()
        let job = try f.job()
        try f.execute("UPDATE server_processing SET state='done'")
        return (f, job)
    }
    private func mutated(_ body: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }
    private func assertNothingWritten(_ f: ServerProcessingFixture, _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM transcript_chunk"), 0, message, file: file, line: line)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM transcript_run"), 0, message, file: file, line: line)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM speaker_turn"), 0, message, file: file, line: line)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM diarization_progress"), 0, message, file: file, line: line)
        XCTAssertEqual(try f.sealed(), 0, message, file: file, line: line)
        XCTAssertEqual(try f.processingState(), "done", message, file: file, line: line)
    }

    func testEveryRejectionWritesNothingAndAGoodResultThenApplies() async throws {
        let (f, job) = try await doneFixture()
        f.engine.ingest.compatibleEmbeddingModels = ["wespeaker-resnet34-fixture"]
        let segment = try f.segmentID()
        let good = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        let local = try XCTUnwrap(try ServerResultIngest.count(url: f.url, byteLimit: UInt64(try Data(contentsOf: f.url).count)))
        let cases: [(String, Data)] = [
            ("format-unknown", try f.resultBody(job: job, pieces: [], format: 2)),
            ("format-unknown", Data("not json".utf8)),
            ("out-of-span", try mutated(good) { $0["segment_uid"] = "00000000-0000-0000-0000-000000000000" }),
            ("sha-mismatch", try f.resultBody(job: job, pieces: [], sha: String(repeating: "0", count: 64))),
            ("forget-changed", try f.resultBody(job: job, pieces: [], forgetRevision: 7)),
            ("clock-mismatch", try f.resultBody(job: job, pieces: [], through: local.through + 20)),
            ("clock-mismatch", try mutated(good) { $0["frames"] = local.frames + 1 }),
            ("out-of-span", try f.resultBody(job: job, pieces: [(start + 100, local.through + 1_000, "past the end")])),
            ("out-of-span", try f.resultBody(job: job, pieces: [(start - 1_000, start + 100, "before the start")]))
        ]
        for (code, body) in cases {
            XCTAssertEqual(try f.engine.ingest.apply(segmentID: segment, body: body), .rejected(code), code)
            try assertNothingWritten(f, code)
        }
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: segment, body: good), .applied(nil))
        XCTAssertEqual(try f.chunkTexts(), ["server words"])
        XCTAssertEqual(try f.sealed(), 1)
        XCTAssertEqual(try f.int("SELECT through_ms FROM diarization_progress"), local.through, "voices through the same point, same transaction")
        XCTAssertEqual(try f.processingState(), "applied")
    }

    /// SRV-BRK: a result's boundary marks are saved for the file as it was checked, and only once the result applied.
    func testAppliedResultSavesTheServersBoundaryMarks() async throws {
        let (f, job) = try await doneFixture()
        let segment = try f.segmentID()
        let repository = f.engine.ingest.repository
        let found = try await repository.database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [segment]) }
        let path = try XCTUnwrap(found)
        let marks = BoundaryMarks(root: repository.root)
        defer { marks.remove(path) }
        let blocks: [[String: Any]] = [["start_ms": start, "speech": true, "frames": [3, 2]]]
        let good = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: segment, body: try mutated(good) { $0["activity"] = blocks; $0["frames"] = -1 }), .rejected("clock-mismatch"))
        let values = try f.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = try XCTUnwrap(values.fileSize)
        XCTAssertNil(marks.load(path, size: size, modified: values.contentModificationDate), "a refused result saves nothing")
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: segment, body: try mutated(good) { $0["activity"] = blocks }), .applied(nil))
        XCTAssertEqual(marks.load(path, size: size, modified: values.contentModificationDate),
                       [.init(start: start, end: start + 60, speech: true), .init(start: start + 60, end: start + 100, speech: false)])
    }

    /// WR1 for the server's voices: a result's batches read the voice clusters through the ingest's cache (one full read
    /// for the whole result, not two per batch inside the write) and land with exactly the labels uncached commits give.
    func testAResultsVoiceBatchesShareOneClusterReadAndKeepTheSameLabels() async throws {
        let (f, job) = try await doneFixture()
        let (plain, _) = try await doneFixture()
        f.engine.ingest.compatibleEmbeddingModels = ["wespeaker-resnet34-fixture"]
        let local = try XCTUnwrap(try ServerResultIngest.count(url: f.url, byteLimit: UInt64(try Data(contentsOf: f.url).count)))
        let middle = start + 2_500
        let spans: [(batch: Int64, through: Int64, turns: [(Int64, Int64, String, Int)])] = [
            (start, middle, [(start + 100, start + 1_200, "S1", 1), (start + 1_300, start + 2_400, "S2", 5)]),
            (middle, local.through, [(middle + 100, middle + 1_200, "S1", 1), (middle + 1_300, middle + 2_300, "S2", 5)])
        ]
        let batches: [[String: Any]] = spans.map { span -> [String: Any] in
            ["batch_start_ms": span.batch, "through_ms": span.through, "turns": span.turns.map { turn -> [String: Any] in
                ["start_ms": turn.0, "end_ms": turn.1, "label": turn.2, "embedding": ServerProcessingFixture.embedding(turn.3), "loudness_db": -20.0]
            }]
        }
        let body = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")], batches: batches)
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: try f.segmentID(), body: body), .applied(nil))
        let cache = try XCTUnwrap(f.engine.ingest.speakers.clusterCacheIfMade, "the result's commits read through the cache")
        XCTAssertEqual(cache.fullReads, 1, "one full read for the whole result")

        // The same turns through `SpeakerStore.commit` with no cache active: every cluster read in full, as before.
        let segment = try plain.segmentID(), store = SpeakerStore(database: plain.database)
        try plain.write { db in
            let revision = try TranscriptRepository.forgetRevision(in: db, segmentID: segment)
            for span in spans {
                let turns = span.turns.map { turn in
                    SpeakerStore.NewTurn(start: turn.0, end: turn.1, label: turn.2,
                                         embedding: Data(base64Encoded: ServerProcessingFixture.embedding(turn.3)).map(VoiceMath.decode), loudness: -20)
                }
                try store.commit(db, segmentID: segment, batchStart: span.batch, turns: turns, through: span.through, expectedForgetRevision: revision)
            }
            try store.commit(db, segmentID: segment, batchStart: local.through, turns: [], through: local.through, expectedForgetRevision: revision)
        }
        XCTAssertNil(store.clusterCacheIfMade)
        let labels = "SELECT start_time||','||batch_label||','||COALESCE(voice_cluster,'-')||','||COALESCE(person_id,'-')||','||mixed_clip FROM speaker_turn ORDER BY start_time"
        XCTAssertEqual(try f.strings(labels).count, 4)
        XCTAssertEqual(try f.strings(labels), try plain.strings(labels), "the same voice numbers, names and mixed marks")
    }

    func testAPieceOverARangeForgottenOnThePhoneIsNeverKept() async throws {
        let (f, job) = try await doneFixture()
        try f.forget(start + 2_500, start + 3_000, localAudio: "removed")
        let body = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "kept words"), (start + 2_600, start + 2_900, "forgotten words")])
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: try f.segmentID(), body: body), .applied(nil))
        XCTAssertEqual(try f.chunkTexts(), ["kept words"])
    }

    func testAPendingForgetRewriteWaits() async throws {
        let (f, job) = try await doneFixture()
        let body = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        try f.forget(start + 2_500, start + 3_000, localAudio: "pending")
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: try f.segmentID(), body: body), .notReady)
        try assertNothingWritten(f, "not ready")
    }

    func testAResultAfterThePhoneCommittedIsDropped() async throws {
        let (f, job) = try await doneFixture()
        try f.execute("UPDATE server_processing SET state='phone'")
        try await f.coordinator.catchUp()
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        try f.execute("UPDATE server_processing SET state='done'")
        let body = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: try f.segmentID(), body: body), .droppedPhoneFirst)
        XCTAssertEqual(try f.chunkEngines(), ["fake"])
        XCTAssertEqual(try f.processingState(), "released")
    }

    func testARowThePhoneOwnsIsNeverWritten() async throws {
        let (f, job) = try await doneFixture()
        let body = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        for state in ["phone", "released", "failed", "applied", "voices_waiting", "deleted"] {
            try f.execute("UPDATE server_processing SET state=?", [state])
            XCTAssertEqual(try f.engine.ingest.apply(segmentID: try f.segmentID(), body: body), .droppedPhoneFirst, state)
            XCTAssertEqual(try f.int("SELECT COUNT(*) FROM transcript_chunk"), 0, state)
        }
    }

    /// SYN-2: a result the phone drops anyway is decided before the local file is read (here the file is not even a
    /// capture file, so reading it would throw).
    func testADroppedResultNeverReadsTheLocalFile() async throws {
        let (f, job) = try await doneFixture()
        let body = try f.resultBody(job: job, pieces: [(start + 100, start + 2_000, "server words")])
        try Data("not a capture file".utf8).write(to: f.url)
        try f.execute("UPDATE server_processing SET state='phone'")
        XCTAssertEqual(try f.engine.ingest.apply(segmentID: try f.segmentID(), body: body), .droppedPhoneFirst)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM transcript_chunk"), 0)
    }

    /// SYN-2: check 4's count walks the file exactly as the decoding reader does (concealed gaps, a stored ring boundary
    /// marker, an undecodable frame, decoder resets) and gets the same frames, cursor and end, without running Opus.
    func testTheCountMatchesTheDecodingReaderWithoutDecoding() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("syn2-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        var packets: [Data] = [], offset = 0
        while offset < fixture.count {
            let size = try Int(fixture.integer(at: offset, as: UInt16.self))
            packets.append(fixture.subdata(in: (offset + 2)..<(offset + 2 + size))); offset += 2 + size
        }
        XCTAssertFalse(packets.isEmpty)
        let base = ServerProcessingFixture.start
        var stored: [CapturedFrame] = []
        func live(_ index: Int, at ms: UInt64, stream: UInt64 = 0, opus: Data? = nil) {
            stored.append(CapturedFrame(arrivalUnixMilliseconds: base + ms, packetID: UInt16(index), streamID: stream, source: .live,
                                        opus: opus ?? packets[index % packets.count]))
        }
        for index in 0..<40 { live(index, at: UInt64(index * 20)) }
        for index in 43..<60 { live(index, at: UInt64(index * 20)) }  // packets 40-42 lost: three concealed frames
        live(60, at: 1_200, opus: Data([0x00, 0x01, 0x02]))  // undecodable: concealed in its place
        live(61, at: 1_220, opus: CaptureSilence.packet)
        for index in 62..<70 { live(index, at: UInt64(4_000 + index * 20)) }  // more than 2 s later: a fresh decoder
        for index in 0..<10 { live(index, at: UInt64(6_000 + index * 20), stream: 1) }
        // One ring record whose last stored frame is its stale boundary marker (counted, never decoded), then the next.
        var used = 0
        var ring: [Data] = []
        while used + 1 + packets[ring.count % packets.count].count <= RingRecord.payloadBytes - 2 {
            let packet = packets[ring.count % packets.count]
            ring.append(packet); used += 1 + packet.count
        }
        ring.append(Data(repeating: 0xb4, count: RingRecord.payloadBytes - used - 1))
        let records = ring.map { (UInt16(300), $0) } + (0..<3).map { (UInt16(301), packets[$0 % packets.count]) }
        for (index, item) in records.enumerated() {
            stored.append(CapturedFrame(arrivalUnixMilliseconds: base + 8_000 + UInt64(index * 20), packetID: item.0, streamID: 9,
                                        source: .ring, opus: item.1))
        }
        let writer = try CaptureStore(directory: root.appendingPathComponent("audio"), rotationSeconds: 3600)
        for frame in stored { try writer.append(frame) }
        try writer.close()
        XCTAssertEqual(writer.segmentURLs().count, 1)
        let url = try XCTUnwrap(writer.segmentURLs().first)
        let size = try UInt64(Data(contentsOf: url).count)

        struct Step: Equatable { let wall: UInt64; let cursor: Int }
        func walk(decodes: Bool) throws -> (steps: [Step], decodeCalls: Int) {
            var calls = 0
            let reader = try SegmentAudioReader(url: url, byteLimit: size, onDecode: { calls += 1 }, decodes: decodes)
            var steps: [Step] = []
            while let group = try reader.nextGroup() { steps += group.map { Step(wall: $0.wallMilliseconds, cursor: $0.consumedFrames) } }
            return (steps, calls)
        }
        let decoded = try walk(decodes: true)
        let counted = try walk(decodes: false)
        XCTAssertEqual(decoded.steps.count, stored.count - 1 + 3, "the file has one boundary marker and three concealed frames")
        XCTAssertGreaterThan(decoded.decodeCalls, 0)
        XCTAssertEqual(counted.decodeCalls, 0, "counting never runs Opus")
        XCTAssertEqual(counted.steps, decoded.steps)
        let last = try XCTUnwrap(decoded.steps.last)
        let local = try ServerResultIngest.count(url: url, byteLimit: size)
        XCTAssertEqual(local, ServerResultIngest.LocalCount(through: Int64(last.wall + 20), frames: decoded.steps.count,
                                                            cursor: last.cursor, fileSize: size))
    }

    // MARK: Who drafts and who labels (contract 7.2)

    func testThePhoneDraftsOnlySegmentsTheServerDoesNotOwn() throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        let segment = try f.segmentID()
        XCTAssertEqual(try f.repository.segments().map { $0.0 }, [segment], "no row: the phone's, as today")
        try f.execute("INSERT INTO server_processing(segment_id,state,updated_at) VALUES(?,'waiting',0)", [segment])
        for state in ServerProcessingState.allCases {
            try f.execute("UPDATE server_processing SET state=?", [state.rawValue])
            XCTAssertEqual(try f.repository.segments().map { $0.0 }, state.isServerOwned ? [] : [segment], state.rawValue)
        }
        XCTAssertEqual(ServerProcessingState.allCases.filter(\.isServerOwned).map(\.rawValue), ["waiting", "uploading", "queued", "running", "done"])
    }

    func testThePhoneLabelsVoicesExceptForServerOwnedSegmentsAndServerOnlyVoicesWaiting() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        try await f.coordinator.catchUp()
        try f.closeConversation()
        let segment = try f.segmentID()
        let pass = SpeakerDiarizationPass(repository: f.repository)
        XCTAssertEqual(try pass.pending().map { $0.segment }, [segment])
        try f.execute("INSERT INTO server_processing(segment_id,state,updated_at) VALUES(?,'phone',0)", [segment])
        for mode in [ServerProcessingMode.iphone, .serverFallback, .serverOnly] {
            try f.setMode(mode)
            for state in ServerProcessingState.allCases {
                try f.execute("UPDATE server_processing SET state=?", [state.rawValue])
                let excluded = state.isServerOwned || (state == .voicesWaiting && mode == .serverOnly)
                XCTAssertEqual(try pass.pending().map { $0.segment }, excluded ? [] : [segment], "\(mode) \(state.rawValue)")
            }
        }
    }
}

import Foundation
import CryptoKit
import GRDB

/// Uploads one closed capture file byte for byte (contract 1.3 to 1.6): a manifest, 1 MiB chunks, complete.
/// Only pendant/phone capture segments go up (never imports, contract decision 5), and only in the two server modes.
final class ServerSegmentUploader {
    static let chunkBytes = 1_048_576
    static let maxBytes = 64 * 1_048_576
    static let maxDurationMilliseconds: Int64 = 900_000
    let repository: TranscriptRepository
    var database: RecapDatabase { repository.database }
    /// How chunk PUTs travel: the app's engine sends them as background upload tasks (`ServerBackgroundChunks`), set
    /// once before its first round; tests keep the foreground session.
    var chunks: ServerChunkTransport = ServerForegroundChunks()
    init(repository: TranscriptRepository) { self.repository = repository }

    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: Who owns a segment

    /// Called only by the transcription coordinator while no pass of its own is drafting (`TranscriptionCoordinator`),
    /// so a segment the phone has not started can never be drafted and claimed at once.
    /// - `waiting`: segments the phone has not started become server-owned (contract 7.2 "server-owned from creation";
    ///   7.4 "from This iPhone only to a server mode", oldest first by the uploader's order).
    /// - Every server mode: a segment the phone has started and not finished gets a `phone` row, so it goes up as
    ///   keep-only once the phone has processed it (7.4). Segments sealed before a server mode was chosen are left alone.
    static func claim(_ db: Database, waiting: Bool, now: Int64) throws {
        let pendant = "s.import_id IS NULL AND s.audio_path IS NOT NULL AND s.kind='audio' AND p.sealed=0 AND NOT EXISTS(SELECT 1 FROM server_processing sp WHERE sp.segment_id=s.id)"
        let unstarted = "p.frame_count=0 AND p.consumed_through_ms IS NULL AND p.draft_failures=0 AND NOT EXISTS(SELECT 1 FROM transcript_run r WHERE r.segment_id=s.id) AND NOT EXISTS(SELECT 1 FROM transcript_chunk c WHERE c.segment_id=s.id)"
        if waiting {
            try db.execute(sql: "INSERT INTO server_processing(segment_id,state,updated_at) SELECT s.id,'waiting',? FROM segment s JOIN transcription_progress p ON p.segment_id=s.id WHERE \(pendant) AND \(unstarted)",
                           arguments: [now])
        }
        try db.execute(sql: "INSERT INTO server_processing(segment_id,state,updated_at) SELECT s.id,'phone',? FROM segment s JOIN transcription_progress p ON p.segment_id=s.id WHERE \(pendant) AND NOT (\(unstarted))",
                       arguments: [now])
    }

    // MARK: Reading the file

    struct Prepared {
        let segmentID: Int64
        let uid: String
        let bytes: Data
        let manifest: ServerProcessingWire.Manifest
    }
    enum Preparation {
        case ready(Prepared)
        /// Not yet: the file is still being written or a forget rewrite of it is pending.
        case wait
        /// This file can never go up as it is (gone, empty, too long, wrong header): the phone keeps it.
        case notUploadable(String)
    }

    /// Reads the closed file once, under the rewriter's read hold, with the forget revision and ranges read while the
    /// file cannot change (contract 1.4 `forget_revision`). The manifest is the same for the same file and forget state,
    /// so a relaunch resumes the same `upload_id`.
    func prepare(segmentID: Int64, process: Bool, uploadID: String) throws -> Preparation {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("upload_prepare", heatCost) } // CPU per step (cloud-only audit)
        guard let row = try database.queue.read({ try Row.fetchOne($0, sql: "SELECT uid,audio_path,import_id FROM segment WHERE id=?", arguments: [segmentID]) }),
              let uid: String = row["uid"], let path: String = row["audio_path"], (row["import_id"] as Int64?) == nil else { return .notUploadable("no-audio") }
        let url = repository.audioURL(path: path)
        if repository.isOpen(url) { return .wait }
        guard FileManager.default.fileExists(atPath: url.path) else { return .notUploadable("missing") }
        if try repository.hasPendingRewrite(segmentID: segmentID) { return .wait }
        repository.rewriter.beginRead(url)
        defer { repository.rewriter.endRead(url) }
        if try repository.hasPendingRewrite(segmentID: segmentID) { return .wait }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= Self.maxBytes else { return .notUploadable("too-large") }
        let span: (codec: UInt8, start: Int64, end: Int64)
        do {
            guard let found = try Self.span(url: url, byteLimit: UInt64(bytes.count)) else { return .notUploadable("empty") }
            span = found
        } catch CaptureStoreError.invalidHeader { return .notUploadable("header") }
        guard span.end > span.start, span.end - span.start <= Self.maxDurationMilliseconds else { return .notUploadable("too-long") }
        return try database.queue.read { db -> Preparation in
            let revision = try TranscriptRepository.forgetRevision(in: db, segmentID: segmentID)
            let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=? ORDER BY start_time,id", arguments: [segmentID])
                .map { ServerProcessingWire.Span(startMs: $0["start_time"], endMs: $0["end_time"]) }
            let privateSpans = try Row.fetchAll(db, sql: """
                SELECT MAX(start_time,?) AS lo,MIN(COALESCE(end_time,?),?) AS hi,private_level FROM rule_processing_interval
                WHERE private_level IS NOT NULL AND start_time<? AND (end_time IS NULL OR end_time>?) ORDER BY start_time,id
                """, arguments: [span.start, span.end, span.end, span.end, span.start])
                .compactMap { row -> ServerProcessingWire.PrivateSpan? in
                    let lo: Int64 = row["lo"], hi: Int64 = row["hi"]
                    return hi > lo ? ServerProcessingWire.PrivateSpan(startMs: lo, endMs: hi, level: row["private_level"]) : nil
                }
            guard let library = try ServerProcessingSchema.libraryID(db) else { return .notUploadable("no-library") }
            let manifest = ServerProcessingWire.Manifest(
                uploadId: uploadID, libraryId: library, process: process, codec: Int(span.codec), startMs: span.start, endMs: span.end,
                bytes: bytes.count, sha256: Self.hex(bytes), chunkBytes: Self.chunkBytes,
                chunkCount: (bytes.count + Self.chunkBytes - 1) / Self.chunkBytes, forgetRevision: revision, forgotten: forgotten,
                private: privateSpans, recordedBy: "pendant")
            return .ready(Prepared(segmentID: segmentID, uid: uid, bytes: bytes, manifest: manifest))
        }
    }

    /// The header's codec and start, and the wall ms just after the last frame with audio (`CaptureWallClock`, as the
    /// phone's own reader maps every record). nil when the file holds no audio. A bad record ends the readable prefix.
    static func span(url: URL, byteLimit: UInt64) throws -> (codec: UInt8, start: Int64, end: Int64)? {
        let reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true, byteLimit: byteLimit)
        var clock = CaptureWallClock()
        var last: UInt64?
        while true {
            let frame: CapturedFrame?
            do { frame = try reader.next() } catch CaptureStoreError.invalidRecord { break }
            guard let frame else { break }
            let wall = clock.map(frame)
            if !frame.opus.isEmpty { last = wall }
        }
        guard let last else { return nil }
        return (reader.codec, Int64(clamping: reader.startUnixMilliseconds), Int64(clamping: last + 20))
    }

    // MARK: Sending it

    enum Outcome: Equatable {
        /// A process upload holds a job (`lease` server ms, when the answer gave one).
        case job(id: String, state: String, lease: Int64?, error: String?, pause: ServerProcessingWire.HostedPause?)
        /// A keep-only copy is stored.
        case kept
        /// The server already had these bytes and no job for them (a process upload that found none).
        case noJob
    }

    /// One upload attempt, resuming at the server's `next_index`. `track`: process uploads feed both reachability
    /// values; keep-only uploads (which may be kept off cellular) feed neither. Throws `ServerChunkInFlight` when a
    /// chunk is with iOS and not answered yet; its answer wakes the engine, whose next attempt resumes here.
    func upload(_ prepared: Prepared, api: ServerProcessingAPI, reachability: ServerReachability, now: () -> Int64,
                cellular: Bool, track: Bool, transport: ServerChunkTransport? = nil,
                hosted: Bool = false, authorize: () throws -> Void = {}) async throws -> Outcome {
        let manifest = prepared.manifest, uid = prepared.uid, uploadID = manifest.uploadId, chunks = transport ?? chunks
        // A chunk stored while the app slept ends an upload outage as one stored here does (`ServerReachability`).
        if chunks.takeDelivered(uploadID: uploadID), track { try await reachability.observe(.chunk, now: now) {} }
        let begun = try await reachability.observe(track ? .uploadRequest : .untracked, now: now) {
            try authorize()
            return try await api.beginUpload(segmentUID: uid, manifest: manifest, cellular: cellular)
        }
        if begun.upload.state == "duplicate" {
            guard manifest.process else { return .kept }
            let open = begun.segment?.jobs?.last {
                $0.kind == "process" && (["queued", "running", "done", "retry_wait"].contains($0.state)
                    || hosted && $0.error == "audio-too-long")
            }
            return open.map { .job(id: $0.jobId, state: $0.state, lease: hosted ? $0.leaseExpiresAt : nil,
                                   error: $0.error, pause: $0.hostedPause) } ?? .noJob
        }
        var next = begun.upload.nextIndex ?? 0
        while next < manifest.chunkCount {
            try Task.checkCancellation()
            let lower = next * Self.chunkBytes, upper = min(manifest.bytes, lower + Self.chunkBytes)
            let slice = prepared.bytes.subdata(in: lower..<upper)
            let chunk = ServerChunk(segmentID: prepared.segmentID, segmentUID: uid, uploadID: uploadID, index: next, bytes: slice,
                                    forgetRevision: manifest.forgetRevision, cellular: cellular)
            let status = try await reachability.observe(track ? .chunk : .untracked, now: now) {
                try authorize()
                return try await chunks.put(chunk, api: api)
            }
            // The server says where it is; never go backwards, never loop on an answer that does not move.
            let reported = status.upload.nextIndex ?? next + 1
            guard reported > next else { throw ServerProcessingError.malformed }
            next = reported
        }
        let completed = try await reachability.observe(track ? .uploadRequest : .untracked, now: now) {
            try authorize()
            return try await api.completeUpload(segmentUID: uid, uploadID: uploadID, cellular: cellular)
        }
        guard manifest.process else { return .kept }
        guard let job = completed.job else { return .noJob }
        return .job(id: job.jobId, state: job.state, lease: job.leaseExpiresAt, error: job.error, pause: job.hostedPause)
    }
}

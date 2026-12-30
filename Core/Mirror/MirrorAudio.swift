import Foundation
import AVFoundation
import CryptoKit
import GRDB

/// A source description, not a second audio library. Offsets stay on the conversation clock;
/// missing/forgotten spans become silence rather than shifting every later citation.
enum MirrorAudio {
    static let maxBytes = 4 * 1024 * 1024
    static let segmentMilliseconds: Int64 = 120_000
    struct Range: Codable, Equatable { let start: Int64; let end: Int64 }
    struct Source: Codable, Equatable {
        let id: Int64
        let path: String
        let start: Int64
        let end: Int64
        let revision: Int64
        let forgotten: [Range]
        /// AUDKEEP1: the file left this iPhone (the server holds it); nil, and left out of the fingerprint, otherwise.
        var freed: Bool? = nil

        /// Keep a margin for decoder warm-up, frame overlap and packet timing. Export still masks the full list.
        var fingerprintSource: Source {
            let decoderMargin: Int64 = 2_000
            return Source(id: id, path: path, start: start, end: end, revision: 0,
                          forgotten: forgotten.filter { $0.start < end + decoderMargin && $0.end > start - decoderMargin },
                          freed: freed)
        }
    }
    struct Recording: Codable, Equatable {
        let start: Int64
        let duration: Int64
        let sources: [Source]
        // The capture file's Forget counter changes even when this conversation's exported audio does not.
        var fingerprint: String {
            let identity = Recording(start: start, duration: duration, sources: sources.map(\.fingerprintSource))
            return MirrorAudio.digest(try! JSONEncoder.sorted.encode(identity))
        }
        /// An exact match lets an existing upload keep its receipt through the fingerprint change.
        var legacyFingerprint: String { MirrorAudio.digest(try! JSONEncoder.sorted.encode(self)) }
        var chunks: [Range] {
            // Even the server's 31-day maximum stays within its 10,000-segment limit.
            let step = max(MirrorAudio.segmentMilliseconds, ((duration + 9_999) / 10_000 + 19) / 20 * 20)
            return stride(from: Int64(0), to: duration, by: Int(step)).map {
                Range(start: $0, end: min(duration, $0 + step))
            }
        }
    }
    struct Receipt: Codable {
        var fingerprint: String
        let uploadID: String
        let duration: Int64
        let chunks: [Range]
        var next = 0
        var complete = false

        func manifestData() throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "upload_id": uploadID, "content_type": "audio/mp4",
                "duration_ms": duration, "chunk_count": chunks.count
            ], options: [.sortedKeys])
        }
    }
    struct Progress: Codable {
        let upload_id: String
        let content_type: String
        let duration_ms: Int64
        let chunk_count: Int
        let uploaded_chunks: Int
        let next_index: Int
        let next_start_ms: Int64
        let complete: Bool
        let max_chunk_bytes: Int
        func matches(_ receipt: Receipt) -> Bool {
            upload_id == receipt.uploadID && content_type == "audio/mp4" && duration_ms == receipt.duration &&
            chunk_count == receipt.chunks.count && next_index >= 0 && next_index <= chunk_count &&
            uploaded_chunks == next_index && complete == (next_index == chunk_count) &&
            next_start_ms == (next_index == chunk_count ? receipt.duration : receipt.chunks[next_index].start) &&
            max_chunk_bytes >= MirrorAudio.maxBytes
        }
    }
    struct Status: Decodable { let audio: Progress? }
    enum ExportError: Error {
        case invalid, changed
        /// AUDKEEP1: part of the recording left this iPhone (`AudioKeeping`); playing it brings it back first.
        case onServer
    }

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func read(_ db: Database, start: Int64, end: Int64, importID: Int64?, root: URL) throws -> Recording? {
        guard end > start, end - start <= 31 * 86_400_000 else { return nil }
        // AUDKEEP1: a recording that left this iPhone (`AudioKeeping`) is still part of the conversation's audio, under
        // its former path, so the description (and its fingerprint) stays what it was: the server holds that file.
        let rows = try Row.fetchAll(db, sql: """
            SELECT s.id,COALESCE(s.audio_path,o.audio_path) AS audio_path,s.audio_path IS NULL AS freed,
                   s.start_time,s.end_time,s.forget_mutations FROM segment s LEFT JOIN audio_offload o ON o.segment_id=s.id
            WHERE s.kind='audio' AND (s.audio_path IS NOT NULL OR o.segment_id IS NOT NULL) AND s.import_id IS ?
              AND s.start_time*1000 < ? AND COALESCE(s.end_time*1000,?) > ? ORDER BY s.start_time,s.id
            """, arguments: [importID,end,end,start])
        var sources: [Source] = []
        for row in rows {
            let id: Int64 = row["id"], path: String = row["audio_path"]
            let url = TranscriptRepository.audioURL(path: path, root: root)
            if !(row["freed"] as Bool) {
                guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 19 else { continue }
            }
            let low = max(start, Int64(((row["start_time"] as Double) * 1000).rounded()))
            let high = min(end, (row["end_time"] as Double?).map { Int64(($0 * 1000).rounded()) } ?? end)
            let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=? ORDER BY id", arguments: [id]).map { Range(start: $0["start_time"], end: $0["end_time"]) }
            var retainedStart = low
            for range in forgotten.sorted(by: { $0.start < $1.start }) where range.start <= retainedStart {
                retainedStart = max(retainedStart, range.end)
            }
            guard low < high, retainedStart < high else { continue }
            sources.append(Source(id: id, path: path, start: low, end: high, revision: row["forget_mutations"], forgotten: forgotten,
                                  freed: (row["freed"] as Bool) ? true : nil))
        }
        return sources.isEmpty ? nil : Recording(start: start, duration: end - start, sources: sources)
    }

    /// SRVAUD1: server segment states in which the Recap server holds the whole capture file (its upload completed).
    static let serverHeld: Set<String> = ["queued", "running", "done", "applied", "voices_waiting", "kept"]
    /// SRVAUD1: when the Recap server already holds every capture file of `recording`, the descriptor the conversation
    /// document carries instead of a phone-made copy (`server/recap_server/server_audio.py`), so this iPhone neither
    /// decodes, re-encodes nor uploads that audio again. Its forgotten ranges are this iPhone's own, so a Forget the
    /// server has not applied yet is silent there too. Nil when any part is only on this iPhone (an import, a segment
    /// recorded in This iPhone only): the phone makes and uploads its copy as before.
    enum Holder { case server([String: Any]), uploading, phone }
    /// `uploading`: some part is still on its way to the server (`waiting`, `uploading`), so neither copy is made yet;
    /// its transcript lands after the upload and the read that follows sees it held.
    static func holder(_ db: Database, _ recording: Recording) throws -> Holder {
        // AUDKEEP1: a file that left this iPhone can never become a phone copy, so where one would be needed the
        // answer is "neither copy yet" rather than an export that reads a missing file.
        let phone: Holder = recording.sources.contains { $0.freed == true } ? .uploading : .phone
        var uids: [String] = [], forgotten: [[Int64]] = [], uploading = false
        for source in recording.sources {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.uid, sp.state FROM segment s JOIN server_processing sp ON sp.segment_id=s.id
                WHERE s.id=? AND s.uid IS NOT NULL AND s.import_id IS NULL
                """, arguments: [source.id]), let uid: String = row["uid"], let state: String = row["state"] else { return phone }
            if state == "waiting" || state == "uploading" { uploading = true }
            else if !serverHeld.contains(state) { return phone }
            uids.append(uid)
            forgotten += source.forgotten.filter { $0.end > $0.start }.map { [$0.start, $0.end] }
        }
        guard !uids.isEmpty, Set(uids).count == uids.count else { return phone }
        if uploading { return .uploading }
        return .server(["start_ms": recording.start, "end_ms": recording.start + recording.duration, "segments": uids,
                        "forgotten": forgotten.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) }])
    }

    /// Bounded PCM (normally two minutes; at most 268 seconds), independent AAC container per request. Close the writer before
    /// reading bytes: its deinit writes the M4A trailer. A retry retains these exact bytes on disk.
    static func export(_ recording: Recording, range: Range, root: URL, destination: URL,
                       onDecode: (() -> Void)? = nil) throws -> Data {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("mirror_export", heatCost) } // CPU per step (cloud-only audit)
        guard range.start >= 0, range.end <= recording.duration, range.end > range.start else { throw ExportError.invalid }
        let samples = try decode(recording, range: range, root: root, onDecode: onDecode)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var directory = destination.deletingLastPathComponent(); try directory.setResourceValues(values)
        let partial = destination.deletingPathExtension().appendingPathExtension("partial.m4a")
        defer { try? FileManager.default.removeItem(at: partial) }
        try encode(samples, to: partial)
        try Task.checkCancellation()
        let data = try Data(contentsOf: partial)
        guard !data.isEmpty, data.count < maxBytes else { throw ExportError.invalid }
        try FileManager.default.moveItem(at: partial, to: destination)
        return data
    }

    /// Writes an entire conversation to one AAC file. Unlike `export`, memory and decode work are
    /// bounded by `chunkMilliseconds`; every decoded PCM chunk is appended to the same writer.
    static func exportWhole(_ recording: Recording, root: URL, destination: URL,
                            chunkMilliseconds: Int64 = segmentMilliseconds,
                            progress: @escaping @Sendable (Double) -> Void = { _ in }) throws {
        guard recording.duration > 0, chunkMilliseconds > 0 else { throw ExportError.invalid }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var directory = destination.deletingLastPathComponent()
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try directory.setResourceValues(values)
        let partial = destination.deletingPathExtension().appendingPathExtension("partial.m4a")
        defer { try? FileManager.default.removeItem(at: partial) }
        var file: AVAudioFile? = try AVAudioFile(forWriting: partial, settings: aacSettings,
                                                 commonFormat: .pcmFormatFloat32, interleaved: false)
        var start: Int64 = 0
        while start < recording.duration {
            try Task.checkCancellation()
            let end = min(recording.duration, start + chunkMilliseconds)
            try write(try decode(recording, range: Range(start: start, end: end), root: root), to: file!)
            start = end
            progress(Double(start) / Double(recording.duration))
        }
        try Task.checkCancellation()
        // AVAudioFile finalizes the container when released.
        file = nil
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    private static func decode(_ recording: Recording, range: Range, root: URL,
                               onDecode: (() -> Void)? = nil) throws -> [Int16] {
        guard range.start >= 0, range.end <= recording.duration, range.end > range.start else { throw ExportError.invalid }
        let low = recording.start + range.start, high = recording.start + range.end
        var samples = Array(repeating: Int16(0), count: Int(range.end - range.start) * 16)
        for source in recording.sources where source.start < high && source.end > low {
            try Task.checkCancellation()
            let url = TranscriptRepository.audioURL(path: source.path, root: root)
            // CELT needs a little overlap history, not every frame since byte 19.
            // Preserve masking during warm-up so forgotten speech never enters codec history.
            let warmup = UInt64(max(0, low - 100))
            let reader = try SegmentAudioReader(url: url,
                maskedRanges: source.forgotten.map { ForgottenRange(start: $0.start, end: $0.end) },
                decodeFromMilliseconds: warmup, onDecode: onDecode)
            while let frame = try reader.next() {
                try Task.checkCancellation()
                let wall = Int64(clamping: frame.wallMilliseconds)
                if wall >= high { break }
                let from = max(low, source.start, wall), to = min(high, source.end, wall + 20)
                guard from < to else { continue }
                // Mask complete overlapping frames: codec history may carry forgotten speech.
                guard !source.forgotten.contains(where: { $0.start < wall + 20 && $0.end > wall }) else { continue }
                for time in from..<to {
                    for index in 0..<16 { samples[Int(time - low) * 16 + index] = frame.samples[Int(time - wall) * 16 + index] }
                }
            }
        }
        return samples
    }
    private static var aacSettings: [String: Any] { [AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000] }
    private static func encode(_ samples: [Int16], to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: aacSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try write(samples, to: file)
    }
    private static func write(_ samples: [Int16], to file: AVAudioFile) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)), let channel = buffer.floatChannelData?[0] else { throw ExportError.invalid }
        buffer.frameLength = buffer.frameCapacity
        for index in samples.indices { channel[index] = Float(samples[index]) / 32768 }
        try file.write(from: buffer)
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return encoder }
}

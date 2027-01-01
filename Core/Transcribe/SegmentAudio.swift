import Foundation

/// RFC 6716 sections 3.1, 4.3: mono CELT 20 ms TOC plus explicit silence flag.
/// A zero-length frame requests PLC/DTX and can reproduce earlier speech.
/// 16 kHz mono output is selected by the decoder, independently of coded bandwidth.
enum CaptureSilence {
    static let packet = Data([0xf8, 0xff, 0xfe])
}

struct DecodedAudioFrame {
    let samples: [Int16]
    let wallMilliseconds: UInt64
    let consumedFrames: Int
    var isPendantAudio: Bool = true
}
/// The wall chain includes every physical frame, including frames later filtered out.
struct CaptureWallClock {
    private var previous: CapturedFrame?
    private var previousWall: UInt64?
    /// What `map` needs of the last frame, so a count of an append-only file can resume where it stopped
    /// (`TranscriptionProgressReader`) and give the same walls as mapping the whole file again.
    struct Tail: Codable, Equatable { let source: UInt8; let arrival: UInt64; let wall: UInt64 }
    var tail: Tail? {
        guard let previous, let previousWall else { return nil }
        return Tail(source: previous.source.rawValue, arrival: previous.arrivalUnixMilliseconds, wall: previousWall)
    }
    init() {}
    /// Continues after `tail`; nil (or an unknown source) starts fresh, as for a file's first frame.
    init(resuming tail: Tail?) {
        guard let tail, let source = CaptureSource(rawValue: tail.source) else { return }
        previous = CapturedFrame(arrivalUnixMilliseconds: tail.arrival, packetID: 0, source: source, opus: Data())
        previousWall = tail.wall
    }
    mutating func map(_ frame: CapturedFrame) -> UInt64 {
        var wall = frame.arrivalUnixMilliseconds
        if let previous, let previousWall, frame.source == .live, previous.source == .live,
           frame.arrivalUnixMilliseconds >= previous.arrivalUnixMilliseconds {
            wall = max(wall, previousWall + 20)
        }
        previous = frame; previousWall = wall
        return wall
    }
}
/// Ring files written before the `RingRecord` boundary fix (2026-11-24) hold, for each record the firmware filled up to
/// a boundary marker, that marker's stale bytes as the record's last frame. The frames of one pendant record are stored
/// in a row with the record's sequence as their packet ID, so the stored frame that brings its record's frames and size
/// bytes to exactly `RingRecord.payloadBytes` is that marker: the firmware never fills the last byte. Such a frame is
/// never decoded, so it neither conceals (reporting "Undecodable payload") nor adds 20 ms of noise; it is still counted,
/// so frame cursors saved before the fix keep pointing at the same audio. A record whose frames start in an earlier file
/// is not recognised and decodes as before.
struct RingMarkerFilter {
    private var stream: UInt64?
    private var packet: UInt16 = 0
    private var used = 0
    mutating func isMarker(_ frame: CapturedFrame) -> Bool {
        guard frame.source == .ring, !frame.opus.isEmpty else { stream = nil; used = 0; return false }
        let entry = 1 + frame.opus.count
        if stream == frame.streamID, packet == frame.packetID, used + entry <= RingRecord.payloadBytes { used += entry }
        else { stream = frame.streamID; packet = frame.packetID; used = entry }
        return used == RingRecord.payloadBytes
    }
}
/// Replays decoder history on resume, but only retains one <=10 minute batch.
/// IDs count notifications, so loss duration comes from timestamps, never ID distance.
final class SegmentAudioReader {
    private let reader: CaptureFileReader
    private let isPendantAudio: Bool
    /// nil when the reader only counts (`decodes: false`).
    private var decoder: OpusDecoder?
    private var previous: CapturedFrame?
    private var pending: [DecodedAudioFrame] = []
    private var pendingIndex = 0
    private var count = 0
    private var clock = CaptureWallClock()
    private var ringMarkers = RingMarkerFilter()
    private var previousWall: UInt64?
    private let onUndecodable: (() throws -> Void)?
    private let maskedRanges: [ForgottenRange]
    private var reportedUndecodable = false
    private let decodeFromMilliseconds: UInt64?
    /// TX-2: frames with a lower index are read and counted but never decoded.
    private let decodeFromFrame: Int?
    private let onDecode: (() -> Void)?
    var completeByteCount: UInt64 { reader.completeByteCount }
    var hasUndecodablePackets: Bool { reportedUndecodable }

    /// A full pendant read can continue into an append-only file without warming a new decoder.
    /// The tail owns the Opus state, not the file handle; the caller must not reuse it for another read.
    struct AppendTail {
        let offset: UInt64
        fileprivate let headerStart: UInt64
        fileprivate let decoder: OpusDecoder
        fileprivate let previous: CapturedFrame?
        fileprivate let previousWall: UInt64?
        fileprivate let count: Int
        fileprivate let clock: CaptureWallClock
        fileprivate let ringMarkers: RingMarkerFilter
    }

    func takeAppendTail() -> AppendTail? {
        guard let decoder, !reportedUndecodable, decodeFromMilliseconds == nil, decodeFromFrame == nil,
              maskedRanges.isEmpty, pendingIndex == pending.count, isPendantAudio else { return nil }
        self.decoder = nil
        return AppendTail(offset: reader.completeByteCount, headerStart: reader.startUnixMilliseconds, decoder: decoder,
                          previous: previous, previousWall: previousWall, count: count, clock: clock, ringMarkers: ringMarkers)
    }

    static func continuingAppend(url: URL, tail: AppendTail, onDecode: (() -> Void)?) throws -> SegmentAudioReader {
        let reader = try CaptureFileReader(url: url, resumingAt: tail.offset, tolerateTruncatedFinalRecord: true)
        guard reader.startUnixMilliseconds == tail.headerStart else { throw CaptureStoreError.invalidHeader }
        return SegmentAudioReader(reader: reader, tail: tail, onDecode: onDecode)
    }

    private init(reader: CaptureFileReader, tail: AppendTail, onDecode: (() -> Void)?) {
        self.reader = reader
        self.onDecode = onDecode
        isPendantAudio = true
        maskedRanges = []
        onUndecodable = nil
        decodeFromMilliseconds = nil
        decodeFromFrame = nil
        decoder = tail.decoder
        previous = tail.previous
        previousWall = tail.previousWall
        count = tail.count
        clock = tail.clock
        ringMarkers = tail.ringMarkers
    }
    /// Frames decoded before a resume point, so the decoder's history (and any loss concealment
    /// between the resume frame and the next) is warm by the first frame a caller keeps.
    static let resumeWarmupFrames = 100
    /// `resumingAfterFrame` is a frame cursor: the caller keeps only frames whose `consumedFrames`
    /// is above it. Earlier frames are still read, so frame counts, the wall clock and ring-marker
    /// detection stay exactly as in a full read, but only the warm-up before the cursor is decoded.
    /// It goes by frame index, not arrival time, because arrival times need not rise through a file.
    /// `decodes: false` walks the file exactly as decoding does (the wall clock, boundary markers, the frames loss
    /// concealment adds and the frame cursor) but never runs Opus, so `samples` are empty (a masked frame's zeros aside).
    /// For callers that need only the frames and their times (`ServerResultIngest.count`).
    init(url: URL, byteLimit: UInt64? = nil, isPendantAudio: Bool? = nil, onUndecodable: (() throws -> Void)? = nil, maskedRanges: [ForgottenRange] = [], decodeFromMilliseconds: UInt64? = nil, resumingAfterFrame: Int? = nil, onDecode: (() -> Void)? = nil, decodes: Bool = true) throws {
        self.maskedRanges = maskedRanges
        let components = url.standardizedFileURL.pathComponents
        self.isPendantAudio = isPendantAudio ?? !zip(components, components.dropFirst()).contains { $0 == "audio" && $1 == "external" }
        self.onUndecodable = onUndecodable
        self.decodeFromMilliseconds = decodeFromMilliseconds
        self.decodeFromFrame = resumingAfterFrame.flatMap { $0 > SegmentAudioReader.resumeWarmupFrames ? $0 - SegmentAudioReader.resumeWarmupFrames : nil }
        self.onDecode = onDecode
        reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true, byteLimit: byteLimit)
        decoder = decodes ? try OpusDecoder() : nil
    }
    /// A clean decoder history; nothing to reset when the reader only counts.
    private func resetDecoder() throws { if decoder != nil { decoder = try OpusDecoder() } }
    /// One 20 ms frame (nil: conceal one lost frame); empty when the reader only counts.
    private func decode(_ packet: Data?) throws -> [Int16] {
        guard let decoder else { return [] }
        onDecode?(); return try decoder.decode(packet)
    }
    func next() throws -> DecodedAudioFrame? {
        if pendingIndex < pending.count { defer { pendingIndex += 1 }; return pending[pendingIndex] }
        pending = try nextGroup() ?? []
        pendingIndex = 0
        guard !pending.isEmpty else { return nil }
        pendingIndex = 1; return pending[0]
    }
    func nextGroup() throws -> [DecodedAudioFrame]? {
        if pendingIndex < pending.count { let group = Array(pending[pendingIndex...]); pending = []; pendingIndex = 0; return group }
        pending = []; pendingIndex = 0
        var frame: CapturedFrame
        var wall: UInt64
        while true {
            guard let candidate = try reader.next(minimumPayloadTime: decodeFromMilliseconds) else { return nil }
            let candidateWall = clock.map(candidate)
            frame = candidate
            if ringMarkers.isMarker(candidate) { count += 1; continue }
            guard !candidate.opus.isEmpty else { continue }
            if let decodeFromFrame, count + 1 < decodeFromFrame {
                // Already consumed and before the warm-up: count it and keep it as the previous frame, but skip the decode.
                count += 1; previous = candidate; previousWall = candidateWall; continue
            }
            wall = candidateWall; break
        }
        count += 1
        if let old = previous, let oldWall = previousWall {
            let sameStream = frame.streamID == old.streamID && frame.source == old.source
            let backwards = frame.arrivalUnixMilliseconds < old.arrivalUnixMilliseconds
            let elapsed = Int64(clamping: wall) - Int64(clamping: oldWall)
            let distance = frame.packetID &- old.lastPacketID
            if !sameStream || backwards || elapsed > 2_000 || elapsed < 0 {
                try resetDecoder()
            } else if frame.source == .live, distance > 1, distance <= 32_768, elapsed >= 40 {
                let missing = min(Int(elapsed / 20) - 1, Int(distance) - 1)
                for index in 1...missing {
                    pending.append(DecodedAudioFrame(samples: try decode(nil), wallMilliseconds: oldWall + UInt64(index * 20), consumedFrames: count - 1, isPendantAudio: isPendantAudio))
                }
            }
        }
        let samples: [Int16]
        do {
            // CELT overlap-add can carry prior speech into an otherwise silent frame.
            // R63's canonical packet starts a clean decoder history for exact silence.
            let masked = maskedRanges.contains { $0.overlaps(start: wall, end: wall + 20) }
            if masked || frame.opus == CaptureSilence.packet { try resetDecoder() }
            if masked { samples = Array(repeating: 0, count: 320) }
            else { samples = try decode(frame.opus) }
        }
        catch {
            if !reportedUndecodable { try onUndecodable?(); reportedUndecodable = true }
            samples = try decode(nil)
        }
        pending.append(DecodedAudioFrame(samples: samples, wallMilliseconds: wall, consumedFrames: count, isPendantAudio: isPendantAudio))
        previous = frame; previousWall = wall
        let group = pending; pending = []
        return group
    }
}

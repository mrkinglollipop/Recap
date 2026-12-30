import Foundation
import CryptoKit
import GRDB

/// Prospective evidence seam for BNDS6. Call on the background database worker.
/// All times are recording UTC milliseconds, never inference/arrival time. No grouping decisions.
final class BoundarySoundWindows {
    enum Kind: String { case speech, music, mixed, unknown }
    enum Unknown: String { case coverage, corrupt, budget, classifier, uncertain }
    struct Window: Equatable {
        var start: Int64
        var end: Int64
        var kind: Kind
        var speech: Double?
        /// Includes music, singing, radio and television; not proof of a recorded speaker.
        var media: Double?
        var unknown: Unknown?
    }
    typealias Scores = ConversationLearningAudio.SoundScores
    static let duration: Int64 = 6_000
    static let radius: Int64 = 60_000
    static let maximumFrames = 60_000
    static let maximumSegments = 4
    static let maximumCacheEntries = 64
    private let classify: ([Int16]) -> Scores?
    private var cache: [String: Window] = [:]
    private var order: [String] = []
    private let lock = NSLock()
    init(classify: @escaping ([Int16]) -> Scores? = ConversationLearningAudio.soundScores) {
        self.classify = classify
    }

    /// Exactly one fully observed six-second clip. Version must change with any audio or
    /// masking revision; the PCM digest also prevents stale hits after a same-size rewrite.
    /// Bounded cache retains scores only, never PCM. Unknown classification failures retry.
    func analyze(start: Int64, samples: [Int16], version: String, coverageComplete: Bool) -> Window {
        guard start > 0, start <= Int64.max - Self.duration else {
            return unknown(start: start, reason: .uncertain)
        }
        guard coverageComplete, samples.count == 96_000 else { return unknown(start: start, reason: .coverage) }
        let digest = samples.withUnsafeBytes { SHA256.hash(data: Data($0)) }.map { String(format: "%02x", $0) }.joined()
        let key = "\(start):\(version):\(digest)"
        if let saved = locked({ cache[key] }) { return saved }
        guard let scores = classify(samples), scores.speech.isFinite, scores.media.isFinite,
              (0...1).contains(scores.speech), (0...1).contains(scores.media) else {
            return unknown(start: start, reason: .classifier)
        }
        // Supporting evidence only. Never treat a low score as observed acoustic silence.
        let speech = scores.speech >= 0.25, media = scores.media >= 0.25
        let kind: Kind = speech ? (media ? .mixed : .speech) : (media ? .music : .unknown)
        let result = Window(start: start, end: start + Self.duration, kind: kind,
                            speech: scores.speech, media: scores.media, unknown: kind == .unknown ? .uncertain : nil)
        locked {
            if order.count == Self.maximumCacheEntries { cache.removeValue(forKey: order.removeFirst()) }
            order.append(key); cache[key] = result
        }
        return result
    }
    /// WD1: a drain classifies outside its write transaction too, so the cache is shared across threads.
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func unknown(start: Int64, reason: Unknown) -> Window {
        Window(start: start, end: start.addingReportingOverflow(Self.duration).overflow ? start : start + Self.duration,
               kind: .unknown, speech: nil, media: nil, unknown: reason)
    }

    /// At most 120 s / 20 windows / four segments / 60,000 physical frames per candidate.
    /// Replay preserves decoder history; only real frames count, never loss concealment.
    /// Missing, forgotten, overlapping or unaligned frames make their window unknown.
    func read(_ db: Database, root: URL, candidate: Int64) throws -> [Window] {
        guard candidate > Self.radius, candidate < Int64.max - Self.radius else { return [] }
        let lo = candidate - Self.radius, hi = candidate + Self.radius
        let rows = try Row.fetchAll(db, sql: """
            SELECT id,audio_path FROM segment WHERE import_id IS NULL AND audio_path IS NOT NULL
            AND start_time<? AND (end_time IS NULL OR end_time>?) ORDER BY start_time,id LIMIT 5
            """, arguments: [Double(hi)/1000, Double(lo)/1000])
        guard rows.count <= Self.maximumSegments else {
            return stride(from: lo, to: hi, by: Int(Self.duration)).map { unknown(start: $0, reason: .budget) }
        }
        let sources: [Source] = try rows.map { row in
            let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=?", arguments: [row["id"] as Int64])
                .map { Source.Forgotten(start: $0["start_time"], end: $0["end_time"]) }
            return Source(path: row["audio_path"], forgotten: forgotten)
        }
        // WD1: inside a drain, decoded and classified outside its write transaction (`DrainAudio`).
        return try DrainAudio.value("sound:\(candidate)", inputs: sources, files: sources.map { root.appendingPathComponent($0.path) }, placeholder: []) {
            self.windows(sources, root: root, candidate: candidate)
        }
    }
    typealias Source = ConversationLearningAudio.Source
    /// The windows themselves, from files only.
    private func windows(_ sources: [Source], root: URL, candidate: Int64) -> [Window] {
        let lo = candidate - Self.radius, hi = candidate + Self.radius
        let starts = Array(stride(from: lo, to: hi, by: Int(Self.duration)))
        func failed(_ reason: Unknown) -> [Window] { starts.map { unknown(start: $0, reason: reason) } }
        var clips = Array(repeating: [Int16](), count: starts.count)
        var next = starts, invalid = Set<Int>(), visited = 0
        for source in sources {
            let forgotten = source.forgotten
            let url = root.appendingPathComponent(source.path)
            do {
                var corrupt = false
                let reader = try SegmentAudioReader(url: url, onUndecodable: { corrupt = true })
                while let group = try reader.nextGroup(), let frame = group.last {
                    visited += 1
                    if visited > Self.maximumFrames { return failed(.budget) }
                    let wall = Int64(clamping: frame.wallMilliseconds)
                    // Zero/unknown ring time cannot be aligned to the candidate.
                    if wall == 0 { return failed(.uncertain) }
                    if wall >= hi { break }
                    guard wall + 20 > lo else { continue }
                    let first = Int((max(wall, lo) - lo) / Self.duration)
                    let last = Int((min(wall + 20, hi) - 1 - lo) / Self.duration)
                    for index in first...last {
                        guard !invalid.contains(index) else { continue }
                        let a = max(wall, starts[index]), b = min(wall + 20, starts[index] + Self.duration)
                        guard a == next[index], frame.samples.count == 320,
                              !forgotten.contains(where: { $0.start < b && $0.end > a }) else {
                            invalid.insert(index); clips[index] = []; continue
                        }
                        // 16 samples per millisecond. Candidate line timestamps need not
                        // align with 20 ms packet edges; trim rather than invent a gap.
                        let sampleStart = Int((a - wall) * 16)
                        let sampleEnd = Int((b - wall) * 16)
                        clips[index].append(contentsOf: frame.samples[sampleStart..<sampleEnd])
                        next[index] = b
                    }
                }
                if corrupt { return failed(.corrupt) }
            } catch { return failed(.corrupt) }
        }
        return starts.enumerated().map { index, start in
            analyze(start: start, samples: clips[index], version: "pcm-v1",
                    coverageComplete: !invalid.contains(index) && next[index] == start + Self.duration)
        }
    }
}

import Foundation
import GRDB

/// CS1's deliberately small energy VAD. Unknown/missing audio is never silence.
/// It measures speech activity, not speaker identity; DZ1 owns diarization.
enum ConversationBoundarySignals {
    struct Tuning {
        var minimumGap: Int64 = 30_000
        var longNonSpeech: Int64 = 60_000
        var densityWindow: Int64 = 60_000
        var lowSpeechDensity = 0.25
        var continuationGap: Int64 = 90_000
        var speechRMS = 200.0 // signed 16-bit PCM, 16 kHz
        /// R173's pre-filter before any model call; nil turns it off (the unit-test host's default).
        var brief: ConversationRules.Brief? = ConversationRules.Brief.automatic
        /// SET1's settle before the cloud; nil keeps R3's close 120 s after the last line (the
        /// unit-test host's default).
        var settle: ConversationRules.Settle? = ConversationRules.Settle.automatic
    }
    struct Activity: Equatable {
        var start: Int64
        var end: Int64
        var speech: Bool
    }
    static func isSpeech(_ samples: [Int16], tuning: Tuning = .init()) -> Bool {
        guard !samples.isEmpty else { return false }
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        return energy.squareRoot() >= tuning.speechRMS
    }
    typealias PauseScorer = (_ end: Int64, _ start: Int64) -> Bool

    static func shouldSplit(after end: Int64, before start: Int64, activity: [Activity], tuning: Tuning = .init()) -> Bool {
        pauseScorer(activity: activity, tuning: tuning)(end, start)
    }

    /// One scorer per grouping pass. All its gaps share the decoded activity for that pass.
    static func pauseScorer(activity: [Activity], tuning: Tuning) -> PauseScorer {
        var scoredGap = false
        var index: PauseIndex?
        return { end, start in
            guard !activity.isEmpty, start > end, start - end >= tuning.minimumGap, tuning.densityWindow > 0 else { return false }
            let lo = max(end, start - max(tuning.densityWindow, tuning.longNonSpeech))
            let densityLo = max(end, start - tuning.densityWindow)
            let window = lo..<start
            if let index { return index.shouldSplit(in: window, densityLo: densityLo, tuning: tuning) }
            // A single pause only needs the frames that reach its window. Build the reusable
            // index on the second pause, when there is more than one window to answer.
            if !scoredGap {
                scoredGap = true
                let nearby = activity.filter { $0.end > lo && $0.start < start }
                return PauseIndex(nearby).shouldSplit(in: window, densityLo: densityLo, tuning: tuning)
            }
            let heatCost = HeatActivity.begin()
            let reusable = PauseIndex(activity)
            HeatActivity.end("boundary_pause_index", heatCost, scheduleFlush: false)
            index = reusable
            return reusable.shouldSplit(in: window, densityLo: densityLo, tuning: tuning)
        }
    }

    private struct PauseIndex {
        private var observed: [Range<Int64>] = []
        private var voiced: [Range<Int64>] = []

        init(_ activity: [Activity]) {
            func merge(_ range: Range<Int64>, into runs: inout [Range<Int64>]) {
                if let last = runs.last, range.lowerBound <= last.upperBound {
                    runs[runs.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
                } else {
                    runs.append(range)
                }
            }
            for frame in activity.sorted(by: { $0.start < $1.start }) where frame.end > frame.start {
                let range = frame.start..<frame.end
                merge(range, into: &observed)
                // Speech wins when a silent stream overlaps a speaking stream.
                if frame.speech { merge(range, into: &voiced) }
            }
        }

        private static func firstEnding(after time: Int64, in runs: [Range<Int64>]) -> Int {
            var lo = 0, hi = runs.count
            while lo < hi {
                let middle = lo + (hi - lo) / 2
                if runs[middle].upperBound <= time { lo = middle + 1 }
                else { hi = middle }
            }
            return lo
        }

        func shouldSplit(in window: Range<Int64>, densityLo: Int64, tuning: Tuning) -> Bool {
            let lo = window.lowerBound, start = window.upperBound
            let coverage = Self.firstEnding(after: lo, in: observed)
            // A missing frame breaks full coverage. The merged runs have no overlaps or touching ends.
            guard coverage < observed.count, observed[coverage].lowerBound <= lo,
                  observed[coverage].upperBound >= start else { return false }

            var cursor = lo, speech: Int64 = 0, longest: Int64 = 0
            for index in Self.firstEnding(after: lo, in: voiced)..<voiced.count {
                let run = voiced[index]
                if run.lowerBound >= start { break }
                let a = max(lo, run.lowerBound), b = min(start, run.upperBound)
                longest = max(longest, a - cursor)
                cursor = b
                speech += max(0, b - max(densityLo, a))
            }
            longest = max(longest, start - cursor)
            return longest >= tuning.longNonSpeech || (longest >= tuning.minimumGap && Double(speech) / Double(start - densityLo) <= tuning.lowSpeechDensity)
        }
    }

    // DZ1 HOOK: add a speaker-change signal here once DZ1 supplies stable turn identities.
    // A speaker change alone must not split ordinary back-and-forth dialogue.
}

/// Reads pendant PCM through the existing decoder, without changing transcription or persisting
/// speech/identity data. Cache invalidates on file size and modification time (including rewrites).
/// Inside one drain, `DrainAudio` moves any decode outside the writer and lets retries reuse it.
/// Across drains, an open capture's saved decoder state lets the next pass read just its new records.
final class ConversationAudioSignals {
    private struct Cached { let size: Int; let modified: Date?; let activity: [ConversationBoundarySignals.Activity] }
    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        init?(_ url: URL) {
            guard CaptureStore.isOpen(url),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
            self.device = device.uint64Value; self.inode = inode.uint64Value
        }
    }
    private struct Continuation {
        let path: String
        let file: FileIdentity
        let cached: Cached
        let tail: SegmentAudioReader.AppendTail
    }
    private var cache: [String: Cached] = [:]
    /// Retain just one live decoder, never a decoder per recording in the library.
    private var continuation: Continuation?
    /// WD1: decodes now run outside the writer too, so the cache is shared across threads.
    private let lock = NSLock()
    private let root: URL
    private let tuning: ConversationBoundarySignals.Tuning
    /// Tests: called as each recording's decode starts.
    var onDecode: (() -> Void)?
    var onDecodeFrame: (() -> Void)?
    /// SRV-BRK: saved marks (the server's, or this phone's own earlier decode). Only for the default threshold, which is
    /// the one the server measures with; nil keeps everything in memory, as the unit-test host does.
    private let marks: BoundaryMarks?
    init(root: URL, tuning: ConversationBoundarySignals.Tuning = .init(), marks: BoundaryMarks? = nil) {
        self.root = root; self.tuning = tuning
        self.marks = tuning.speechRMS == ConversationBoundarySignals.Tuning().speechRMS ? marks : nil
        if let marks = self.marks { DispatchQueue.global(qos: .utility).async { marks.prune() } }
    }
    func read(_ db: Database, chunks: [ConversationBuilder.Chunk]) throws -> [ConversationBoundarySignals.Activity] {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("boundary_audio_lookup", heatCost, scheduleFlush: false) }
        guard chunks.count > 1 else { return [] }
        // Only decode the recordings that overlap a pause the builder may score: a stretch no chunk covers,
        // measured from the latest end so far as `adjustedGroups` measures it, of at least `minimumGap` and under
        // `ConversationBuilder.gap`. The scorer reads activity only inside such a pause, so this is all it needs.
        // CRS1: do not decode the audio between pauses; a day-long open conversation can contain hours of it.
        let ordered = chunks.sorted(by: ConversationBuilder.order)
        var pauses: [(lo: Double, hi: Double)] = [], latestEnd = Int64.min
        for chunk in ordered {
            if latestEnd != .min, chunk.start - latestEnd >= tuning.minimumGap, chunk.start - latestEnd < ConversationBuilder.gap {
                pauses.append((Double(latestEnd) / 1000, Double(chunk.start) / 1000))
            }
            latestEnd = max(latestEnd, chunk.end)
        }
        guard let first = pauses.first, let last = pauses.last else { return [] }
        let rows = try Row.fetchAll(db, sql: "SELECT audio_path,start_time,end_time FROM segment WHERE import_id IS NULL AND audio_path IS NOT NULL AND start_time<=? AND (end_time IS NULL OR end_time>=?)", arguments: [last.hi, first.lo])
        var activity: [ConversationBoundarySignals.Activity] = []
        for row in rows {
            let start: Double = row["start_time"], end: Double? = row["end_time"]
            guard pauses.contains(where: { pause in start <= pause.hi && (end.map { $0 >= pause.lo } ?? true) }) else { continue }
            let path: String = row["audio_path"], url = root.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { continue }
            if let saved = cached(path), saved.size == size, saved.modified == values.contentModificationDate { activity += saved.activity; continue }
            // SRV-BRK: marks saved for the file as it is now (the server's with the transcript, or an earlier decode).
            if let parts = marks?.load(path, size: size, modified: values.contentModificationDate) {
                save(path, Cached(size: size, modified: values.contentModificationDate, activity: parts))
                activity += parts; continue
            }
            // Every recording this read misses is asked for at once, so one retry decodes them all.
            if let parts = try DrainAudio.lookup("signals:" + path, inputs: path, files: [url], decode: { self.decode(path, url: url) }) {
                activity += parts
            }
        }
        return activity
    }
    private func cached(_ path: String) -> Cached? { lock.lock(); defer { lock.unlock() }; return cache[path] }
    private func save(_ path: String, _ entry: Cached?) { lock.lock(); defer { lock.unlock() }; cache[path] = entry }
    private func takeContinuation(_ path: String, size: Int, file: FileIdentity?) -> Continuation? {
        lock.lock(); defer { lock.unlock() }
        guard let prior = continuation, prior.path == path else { return nil }
        // Opus decoder state is mutable. Concurrent requests cannot both resume the same decoder.
        continuation = nil
        guard prior.file == file, size > prior.cached.size, UInt64(size) >= prior.tail.offset else { return nil }
        return prior
    }

    /// One recording's activity, cached by the size and modification time read before decoding.
    private func decode(_ path: String, url: URL) -> [ConversationBoundarySignals.Activity] {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("boundary_decode", heatCost) } // CPU per step (cloud-only audit)
        // The stamp is read from disk now, not from values `read` cached on this URL before the decode was deferred.
        var url = url; url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { return [] }
        onDecode?()
        do {
            let file = FileIdentity(url)
            let prior = takeContinuation(path, size: size, file: file)
            let resumed = prior.flatMap { prior -> SegmentAudioReader? in
                guard let reader = try? SegmentAudioReader.continuingAppend(url: url, tail: prior.tail, onDecode: onDecodeFrame),
                      FileIdentity(url) == prior.file else { return nil }
                // A capture may have closed and been rewritten between the first identity check and opening it.
                return reader
            }
            let reader = try resumed ?? SegmentAudioReader(url: url, onDecode: onDecodeFrame)
            var parts: [ConversationBoundarySignals.Activity] = resumed == nil ? [] : prior?.cached.activity ?? []
            while let group = try reader.nextGroup(), let frame = group.last {
                let start = Int64(clamping: frame.wallMilliseconds)
                let speech = ConversationBoundarySignals.isSpeech(frame.samples, tuning: tuning)
                if let last = parts.last, last.end == start, last.speech == speech { parts[parts.count - 1].end = start + 20 }
                else { parts.append(.init(start: start, end: start + 20, speech: speech)) }
            }
            guard !reader.hasUndecodablePackets else { save(path, nil); return [] }
            let entry = Cached(size: size, modified: values.contentModificationDate, activity: parts)
            lock.lock()
            cache[path] = entry
            if let file, let tail = reader.takeAppendTail() {
                continuation = Continuation(path: path, file: file, cached: entry, tail: tail)
            }
            lock.unlock()
            marks?.save(path, size: size, modified: values.contentModificationDate, activity: parts)
            return parts
        } catch { save(path, nil); return [] } // absent or unreadable audio supplies no boundary evidence
    }
}

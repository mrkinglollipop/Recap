import Foundation
import GRDB

/// Work identity and a temporary blocker, scoped to the repository that owns the pass.
enum TranscriptionActivity {
    static let changed = Notification.Name("RecapTranscriptionActivityChanged")
    static func post(_ repository: TranscriptRepository, segmentID: Int64? = nil, at: Int64? = nil, reason: String? = nil) {
        var info: [String: Any] = [:]
        if let segmentID { info["segmentID"] = segmentID }
        if let at { info["at"] = at }
        if let reason { info["reason"] = reason }
        NotificationCenter.default.post(name: changed, object: repository.root, userInfo: info)
    }
}

struct TranscriptionProgress: Equatable {
    var completed: Double
    var total: Double
    var remainingSeconds: Double? = nil
    var fraction: Double { total > 0 ? min(1, max(0, completed / total)) : 0 }
    var percent: String { "\(Int(fraction * 100))%" }
    var timeLeft: String? {
        guard let remainingSeconds, remainingSeconds.isFinite, remainingSeconds > 0 else { return nil }
        return "About \(max(1, Int(ceil(remainingSeconds / 60)))) min left"
    }
    static func combined(_ values: [Self]) -> Self? {
        guard !values.isEmpty else { return nil }
        let pending = values.filter { $0.completed < $0.total }
        let estimates = pending.compactMap(\.remainingSeconds)
        return Self(completed: values.reduce(0) { $0 + $1.completed }, total: values.reduce(0) { $0 + $1.total },
                    remainingSeconds: !pending.isEmpty && estimates.count == pending.count ? estimates.reduce(0,+) : nil)
    }
}

/// The single presentation state used anywhere transcription progress is surfaced. A terminal
/// state deliberately has no percentage, so a checkmark can never accompany stale progress.
struct TranscriptionContentState: Equatable {
    let percent: String?
    let isDone: Bool

    init(progress: TranscriptionProgress, isDone: Bool) {
        self.isDone = isDone
        percent = isDone ? nil : progress.percent
    }
}

/// A fresh rate needs three similar samples and at least 15 seconds of actual work.
/// Resumes, stalls, changing totals and engine switches discard the estimate.
struct TranscriptionTimeEstimate {
    private var previous: (completed: Double, total: Double, at: Date)?
    private var rates: [Double] = []
    private var elapsed = 0.0
    private var stableRemaining: Double?
    /// CTX1: audio seconds finished per wall second, once stable. Lets a conversation whose own
    /// segments are still queued show time left from the queue's pace.
    private(set) var rate: Double?
    mutating func observe(_ value: TranscriptionProgress, at: Date) -> Double? {
        guard let previous, previous.total == value.total, value.completed >= previous.completed else {
            previous = (value.completed, value.total, at); rates = []; elapsed = 0; stableRemaining = nil
            return nil
        }
        let seconds = at.timeIntervalSince(previous.at)
        guard seconds > 0, seconds < 120 else {
            self.previous = (value.completed, value.total, at); rates = []; elapsed = 0; stableRemaining = nil; return nil
        }
        guard value.completed > previous.completed else { return stableRemaining }
        self.previous = (value.completed, value.total, at)
        let rate = (value.completed - previous.completed) / seconds
        rates.append(rate); rates = Array(rates.suffix(3)); elapsed += seconds
        guard rates.count == 3, elapsed >= 15, let low = rates.min(), let high = rates.max(), high <= low * 1.25 else { stableRemaining = nil; return nil }
        let pace = rates.reduce(0,+) / Double(rates.count)
        self.rate = pace
        stableRemaining = max(0, value.total - value.completed) / pace
        return stableRemaining
    }
}

struct TranscriptionAudioSpan: Equatable, Codable {
    let start: Int64
    let firstFrame: Int
    var count: Int
    var end: Int64 { start + Int64(count * 20) }
}

struct SegmentTranscriptionProgress: Equatable {
    let segmentID: Int64
    let importID: Int64?
    let start: Int64
    let end: Int64
    let progress: TranscriptionProgress
    let pending: Bool
    var audioSpans: [TranscriptionAudioSpan] = []
    var completedPassFrames: [Int] = []
    var timeKnown = true
    var sealed = false
    /// UPG1: the latest stored upgrade failures still above this segment's transcript, newest first.
    var failures: [String] = []
    /// CTX1: work the queue will do but cannot now (retry wait, model, no key or network). The
    /// segment is not pending: its transcript is complete, and Home shows this line instead.
    var blocked: String? = nil
    /// CTX1: the whole queue's stable pace (audio seconds per second), when known.
    var queueRate: Double? = nil
    func progress(start: Int64, end: Int64) -> TranscriptionProgress {
        guard !audioSpans.isEmpty, !completedPassFrames.isEmpty else { return progress }
        var total = 0, done = 0
        for span in audioSpans {
            let lower = max(span.start,start), upper = min(span.end,end)
            guard upper > lower else { continue }
            let first = Int((lower - span.start) / 20)
            let last = min(span.count,Int((upper - span.start + 19) / 20))
            total += (last - first) * completedPassFrames.count
            for cursor in completedPassFrames {
                done += max(0,min(last,cursor - span.firstFrame) - first)
            }
        }
        let remaining = progress.total - progress.completed
        return .init(completed: Double(done) * 0.02,total: Double(total) * 0.02,
                     remainingSeconds: remaining > 0 ? progress.remainingSeconds.map { $0 * (Double(total - done) * 0.02) / remaining } : nil)
    }
}

/// Counts physical 20ms audio records, never wall-clock gaps or compressed bytes.
/// Cache only the count; the durable cursor is read on every update.
///
/// BAT4: keep counts beside the database (`-audio-counts.plist`), keyed by the stored audio path, size and
/// modification time. Otherwise the first read after relaunch decodes every audio file, which can take
/// seconds of CPU. Recount changed files. The cache holds only frame counts and times and stays out of backups.
actor TranscriptionProgressReader {
    private struct Count: Codable {
        let size: UInt64; let modified: Double; let frames: Int; let spans: [TranscriptionAudioSpan]
        /// Where the count stopped (nil in counts saved before), so a file that only grew is counted from there.
        var resume: Resume? = nil
    }
    /// The end of the last complete record counted, the file header's start time (a different file at the same
    /// path never resumes) and the wall clock's state after that record.
    private struct Resume: Codable { let bytes: UInt64; let headerStart: UInt64; let clock: CaptureWallClock.Tail? }
    private static let suffix = "-audio-counts.plist"
    private var counts: [String: Count] = [:]
    /// The database file whose counts are loaded; nil until the first read.
    private var loadedFor: String?
    /// A growing capture can resume from the last saved count after a relaunch. Don't rewrite the
    /// whole library just to move that count forward; save the final count when the file closes.
    private var deferredOpenCounts: Set<String> = []
    private var unsaved = false
    private var lastSave: Date?
    private var estimates: [Int64: TranscriptionTimeEstimate] = [:]
    private var phases: [Int64: String] = [:]
    /// `work` is the queue's own `pendingWork()` (CTX1): only what it will do counts, and work it
    /// cannot do now carries a reason instead of holding a percentage. `upgradeTargets` (ranks of
    /// runnable work) and `targetRank` (the queue's rule against one engine) remain for callers
    /// without a queue.
    func read(repository: TranscriptRepository, targetRank: Int = 10, upgradeTargets: [Int64: Int]? = nil,
              work: [Int64: TranscriptionUpgradeQueue.PendingPass]? = nil, at: Date = .now) throws -> [SegmentTranscriptionProgress] {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("transcription_progress", cost) }
        let queryCost = HeatActivity.begin()
        let (rows, failures, checkpoints) = try repository.database.queue.read { db in
            (try Row.fetchAll(db, sql: """
                SELECT s.id,s.import_id,s.start_time,s.end_time,s.audio_path,
                       COALESCE((SELECT time_known FROM outside_import i WHERE i.id=s.import_id),1) AS time_known,
                       COALESCE(p.frame_count,0) AS frames,COALESCE(p.sealed,0) AS sealed,
                       COALESCE(e.rank,0) AS rank,r.wants_rank AS wants,
                       EXISTS(SELECT 1 FROM transcription_upgrade_request u WHERE u.segment_id=s.id) AS requested
                FROM segment s LEFT JOIN transcription_progress p ON p.segment_id=s.id
                LEFT JOIN transcript_run r ON r.segment_id=s.id AND r.state='current'
                LEFT JOIN stt_engine e ON e.id=r.engine_id
                WHERE s.audio_path IS NOT NULL AND (s.import_id IS NULL OR EXISTS
                    (SELECT 1 FROM outside_import i WHERE i.id=s.import_id AND i.state='ready' AND i.kind!='text' AND i.local_only=0))
                """), try TranscriptionUpgradeFailure.latest(db),
             Dictionary(grouping: try Row.fetchAll(db, sql: "SELECT segment_id,engine,frames FROM transcription_checkpoint"), by: { $0["segment_id"] as Int64 })
                .mapValues { rows in rows.map { (engine: $0["engine"] as String, frames: $0["frames"] as Int) } })
        }
        HeatActivity.end("transcription_progress.query", queryCost, scheduleFlush: false)
        let store = repository.database.filePath.map { URL(fileURLWithPath: $0 + Self.suffix) }
        if loadedFor != repository.database.filePath ?? "" {
            loadedFor = repository.database.filePath ?? ""
            counts = store.flatMap { try? Data(contentsOf: $0) }.flatMap { try? PropertyListDecoder().decode([String: Count].self, from: $0) } ?? [:]
            deferredOpenCounts = []
            unsaved = false
            lastSave = nil
        }
        let before = counts.count
        var counted = false
        var result: [SegmentTranscriptionProgress] = []
        var retained: Set<String> = []
        for row in rows {
            try Task.checkCancellation()
            let path: String = row["audio_path"]
            let url = repository.audioURL(path: path); retained.insert(path)
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = (attributes?[.size] as? NSNumber)?.uint64Value else { continue }
            let modified = (attributes?[.modificationDate] as? Date ?? .distantPast).timeIntervalSince1970
            let total: Int
            let spans: [TranscriptionAudioSpan]
            if let cached = counts[path], cached.size == size, cached.modified == modified { total = cached.frames; spans = cached.spans }
            else {
                // Capture files only grow. An open recording or pendant pull that grows is counted from where the
                // previous read stopped, with the same clock and spans. This avoids decoding it all on every progress read.
                let grown = counts[path].flatMap { cached in cached.size < size ? cached.resume.map { (cached, $0) } : nil }
                let cost = HeatActivity.begin(); defer { HeatActivity.end("transcription_progress.count", cost, scheduleFlush: false) }
                let opened = grown.flatMap { try? CaptureFileReader(url: url, resumingAt: $0.1.bytes, tolerateTruncatedFinalRecord: true, byteLimit: size) }
                let resumed = opened.flatMap { reader in grown.flatMap { reader.startUnixMilliseconds == $0.1.headerStart ? (reader, $0) : nil } }
                guard let reader = resumed?.0 ?? (try? CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true, byteLimit: size)) else { continue }
                var count = resumed?.1.0.frames ?? 0, clock = CaptureWallClock(resuming: resumed?.1.1.clock)
                var index: [TranscriptionAudioSpan] = resumed?.1.0.spans ?? []
                // Only the record headers are read: a count never needs the audio itself.
                while let frame = try? reader.next(minimumPayloadTime: .max) {
                    let wall = Int64(clamping: clock.map(frame))
                    if let last = index.last, last.end == wall { index[index.count - 1].count += 1 }
                    else { index.append(.init(start: wall,firstFrame: count,count: 1)) }
                    count += 1; try Task.checkCancellation()
                }
                total = count; spans = index
                counts[path] = Count(size: size, modified: modified, frames: total, spans: spans,
                                     resume: Resume(bytes: reader.completeByteCount, headerStart: reader.startUnixMilliseconds, clock: clock.tail))
                if resumed != nil, CaptureStore.isOpen(url) { deferredOpenCounts.insert(path) }
                else { counted = true }
            }
            let sealed: Bool = row["sealed"], rank: Int = row["rank"], id: Int64 = row["id"]
            let done: Int = row["frames"]
            let requested: Bool = row["requested"]
            // CTX1: the same work the queue will do, never a second rule from the global engine.
            let pass: TranscriptionUpgradeQueue.PendingPass?
            if let work { pass = work[id] }
            else if let upgradeTargets { pass = upgradeTargets[id].map { .init(rank: $0, engine: "") } }
            else {
                pass = targetRank > 10 && TranscriptionUpgradeQueue.needsPass(rank: rank, wants: row["wants"], requested: requested, target: targetRank)
                    ? .init(rank: targetRank, engine: "") : nil
            }
            let needsUpgrade = pass.map { $0.blocked == nil && !$0.routeBlocked } ?? false
            let saved = checkpoints[id] ?? []
            let upgraded = pass.map { pass in
                pass.engine.isEmpty ? saved.map(\.frames).max() ?? 0 : saved.first { $0.engine == pass.engine }?.frames ?? 0
            } ?? 0
            // An upgrade counts the finished first pass and its own pass, so sealing never drops the bar.
            let units = Double(total) * (needsUpgrade ? 2 : 1)
            let completed = needsUpgrade ? Double(min(total, done) + min(total, upgraded)) : Double(sealed ? total : min(total, done))
            var value = TranscriptionProgress(completed: completed * 0.02, total: units * 0.02)
            let phase = "\(pass?.rank ?? 0)-\(pass?.engine ?? "")-\(needsUpgrade)-\(rank)-\(sealed)-\(requested)"
            var estimate = phases[id] == phase ? (estimates[id] ?? TranscriptionTimeEstimate()) : TranscriptionTimeEstimate()
            phases[id] = phase
            value.remainingSeconds = estimate.observe(value, at: at); estimates[id] = estimate
            let start: Double = row["start_time"]
            let end = max(Int64(start * 1000),spans.map(\.end).max() ?? Int64(start * 1000))
            let cursors = needsUpgrade ? [min(total,done),min(total,upgraded)] : [sealed ? total : min(total,done)]
            let blocked = needsUpgrade || !sealed ? nil : pass?.blocked
            result.append(.init(segmentID: id, importID: row["import_id"], start: Int64(start * 1000), end: end, progress: value,
                                pending: !sealed || needsUpgrade, audioSpans: spans, completedPassFrames: cursors, timeKnown: row["time_known"], sealed: sealed,
                                failures: pass != nil ? failures[id] ?? [] : [], blocked: blocked))
        }
        counts = counts.filter { retained.contains($0.key) }
        let stillOpen = deferredOpenCounts.filter { retained.contains($0) && CaptureStore.isOpen(repository.audioURL(path: $0)) }
        unsaved = unsaved || counted || counts.count != before || stillOpen != deferredOpenCounts
        deferredOpenCounts = stillOpen
        if let store, unsaved, lastSave.map({ at.timeIntervalSince($0) >= 60 }) ?? true {
            save(store); lastSave = at; unsaved = false
            deferredOpenCounts = []
        }
        return result
    }

    private func save(_ store: URL) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            #if os(iOS)
            try encoder.encode(counts).write(to: store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try encoder.encode(counts).write(to: store, options: .atomic)
            #endif
            var file = store, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
        } catch {
            // Not saved: the next launch counts every file once, as before.
            try? FileManager.default.removeItem(at: store)
        }
    }
}

extension SegmentTranscriptionProgress {
    /// Audio a conversation covers: its import's, or pendant audio overlapping its span.
    func matches(_ conversation: RecapConversation) -> Bool {
        if let id = conversation.importID { return importID == id }
        return importID == nil && start < conversation.endMilliseconds && end > conversation.startMilliseconds
    }
}

extension Array where Element == SegmentTranscriptionProgress {
    func progress(for conversation: RecapConversation) -> TranscriptionProgress? {
        // Home asks this for every row on each redraw, over every stored segment: answer the usual "nothing pending
        // here" without building arrays (the main thread hung copying them).
        guard contains(where: { $0.pending && $0.matches(conversation) }) else { return nil }
        let matching = filter { $0.matches(conversation) }
        let values = matching.map { item in
            conversation.importID != nil ? item.progress : item.progress(start: conversation.startMilliseconds,end: conversation.endMilliseconds)
        }
        guard matching.contains(where: \.pending), values.contains(where: { $0.completed < $0.total }) else { return nil }
        var combined = TranscriptionProgress.combined(values)
        // CTX1: segments still queued behind others have no pace of their own. Use the queue's pace
        // over everything ahead of this conversation's end, which is the order both passes work in.
        if combined?.remainingSeconds == nil, let rate = first(where: { $0.queueRate != nil })?.queueRate, rate > 0 {
            let ahead = filter { $0.pending && $0.start < conversation.endMilliseconds }
                .reduce(0.0) { $0 + Swift.max(0, $1.progress.total - $1.progress.completed) }
            if ahead > 0 { combined?.remainingSeconds = ahead / rate }
        }
        return combined
    }
    /// CTX1: why work the queue will do for this conversation is not running, when none of it is.
    func blockedReason(for conversation: RecapConversation) -> String? {
        // One pass, no arrays: Home asks this for every row.
        var reason: String?
        for item in self where item.matches(conversation) {
            if item.pending { return nil }
            if reason == nil { reason = item.blocked }
        }
        return reason
    }
    /// Segments of this conversation whose automatic retry stopped for good, matching `blockedReason`.
    func stoppedSegmentIDs(for conversation: RecapConversation) -> Set<Int64> {
        Set(filter { $0.matches(conversation) && !$0.pending && $0.blocked == TranscriptionRetry.stoppedMessage }.map(\.segmentID))
    }
    /// UPG1: distinct stored upgrade failures, for the whole queue or one conversation's audio.
    func failureReasons(for conversation: RecapConversation? = nil) -> [String] {
        var seen: Set<String> = []
        return filter { item in
            guard let conversation else { return true }
            if let id = conversation.importID { return item.importID == id }
            return item.importID == nil && item.start < conversation.endMilliseconds && item.end > conversation.startMilliseconds
        }.flatMap(\.failures).filter { seen.insert($0).inserted }
    }
    func failureReasons(importID: Int64?) -> [String] {
        var seen: Set<String> = []
        return filter { importID == nil ? $0.importID != nil : $0.importID == importID }.flatMap(\.failures).filter { seen.insert($0).inserted }
    }
}

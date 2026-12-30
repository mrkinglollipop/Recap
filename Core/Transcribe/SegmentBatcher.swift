import Foundation

/// S3's reusable reader. Coordinator remains unchanged until its owning slice
/// adopts this seam; parity tests hold its batch and wall-clock behavior fixed.
final class SegmentBatcher {
    private(set) var skipReason: String?
    private let url: URL
    let snapshotFileSize: UInt64
    private let isFileOpen: (URL) -> Bool
    private var ended = false
    private let reader: SegmentAudioReader
    private let cursor: Int
    private let maxFrames: Int
    private var pending: [DecodedAudioFrame]?
    var completeByteCount: UInt64 { reader.completeByteCount }
    init(url: URL, cursor: Int = 0, byteLimit: UInt64? = nil, maxChunkSeconds: Int = 600,
         onUndecodable: (() throws -> Void)? = nil, isFileOpen: @escaping (URL) -> Bool = CaptureStore.isOpen) throws {
        self.url = url; self.isFileOpen = isFileOpen
        snapshotFileSize = try byteLimit ?? Self.fileSize(url)
        // TX-2: a resumed checkpoint decodes only a warm-up before its cursor, not the whole prefix.
        reader = try SegmentAudioReader(url: url,byteLimit: snapshotFileSize,onUndecodable: onUndecodable,resumingAfterFrame: cursor)
        self.cursor = cursor; maxFrames = min(600,max(1,maxChunkSeconds)) * 50
    }
    private static func fileSize(_ url: URL) throws -> UInt64 {
        // URL resource values may cache the initialization size across appends.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else { throw TranscriptionError.invalidAudio }
        return size.uint64Value
    }
    private func isClosedSnapshot() throws -> Bool {
        guard !isFileOpen(url) else { return false }
        return try Self.fileSize(url) == snapshotFileSize
    }
    func nextBatch() throws -> [DecodedAudioFrame]? {
        guard !ended else { return nil }
        var batch: [DecodedAudioFrame] = []
        while true {
            let next: [DecodedAudioFrame]?
            if let held = pending { next = held; pending = nil }
            else {
                do { next = try reader.nextGroup() }
                catch CaptureStoreError.invalidRecord {
                    ended = true
                    guard try isClosedSnapshot() else { throw CaptureStoreError.invalidRecord }
                    skipReason = "Invalid closed record; readable prefix retained"
                    return batch.isEmpty ? nil : batch
                }
            }
            guard let group = next else {
                ended = true
                if reader.completeByteCount < snapshotFileSize, try isClosedSnapshot() {
                    skipReason = "Incomplete closed record; readable prefix retained"
                }
                return batch.isEmpty ? nil : batch
            }
            try Task.checkCancellation()
            guard let first = group.first,group.last!.consumedFrames > cursor else { continue }
            if let last = batch.last,
               batch.count + group.count > maxFrames || first.wallMilliseconds > last.wallMilliseconds + 2_000 || first.wallMilliseconds < last.wallMilliseconds {
                pending = group; return batch
            }
            batch.append(contentsOf: group)
        }
    }
    static func samples(_ frames: [DecodedAudioFrame], forgotten: [ForgottenRange]) -> [Int16] {
        frames.flatMap { frame in
            // Match S2's frame-granular privacy envelope, including a partial
            // overlap from a restored range that has not been widened yet.
            forgotten.contains { $0.overlaps(start: frame.wallMilliseconds,end: frame.wallMilliseconds + 20) }
                ? Array(repeating: 0,count: frame.samples.count) : frame.samples
        }
    }
    /// Each engine owns a single analysis session. Forgotten hulls cut the input
    /// before creating those sessions, so even untimed text cannot bridge a forget.
    static func transcribe(_ frames: [DecodedAudioFrame], makeEngine: () -> any STTEngine,
                           forgotten: [ForgottenRange], forceCloudSend: Bool = false,
                           checkedNoSpeech: (Int64, Int64, String) throws -> Void = { _, _, _ in },
                           willTranscribe: () throws -> Void = {},
                           checkpoint: ([TimedTranscript], [DecodedAudioFrame]) throws -> Void = { _, _ in }) async throws -> [TimedTranscript] {
        var spans: [[DecodedAudioFrame]] = []
        var span: [DecodedAudioFrame] = []
        func flush() {
            if !span.isEmpty { spans.append(span); span = [] }
        }
        for frame in frames {
            try Task.checkCancellation()
            if forgotten.contains(where: { $0.overlaps(start: frame.wallMilliseconds,end: frame.wallMilliseconds + 20) }) {
                flush(); continue
            }
            // Also cut a forgotten interval that falls entirely in a clock gap.
            if let first = span.first,
               forgotten.contains(where: { $0.overlaps(start: first.wallMilliseconds,end: frame.wallMilliseconds + 20) }) { flush() }
            span.append(frame)
        }
        flush()
        var mapped: [TimedTranscript] = []
        for frames in spans {
            try Task.checkCancellation()
            try willTranscribe()
            let result = try await transcribeSpan(frames,makeEngine: makeEngine,forgotten: forgotten, forceCloudSend: forceCloudSend, checkedNoSpeech: checkedNoSpeech)
            try checkpoint(result, frames)
            mapped += result
        }
        return mapped
    }
    private static func transcribeSpan(_ frames: [DecodedAudioFrame], makeEngine: () -> any STTEngine,
                                       forgotten: [ForgottenRange], forceCloudSend: Bool,
                                       checkedNoSpeech: (Int64, Int64, String) throws -> Void) async throws -> [TimedTranscript] {
        guard !frames.isEmpty else { return [] }
        let output = try await TranscriptionAudio.transcribe(frames, forgotten: forgotten, forceCloudSend: forceCloudSend, makeEngine: makeEngine)
        if let reason = (output.engine as? CloudSpeechChecking)?.checkedNoSpeech {
            try checkedNoSpeech(Int64(clamping: frames.first!.wallMilliseconds), Int64(clamping: frames.last!.wallMilliseconds + 20), reason)
        }
        return try map(output.results, frames: frames, forgotten: forgotten)
    }
    static func map(_ results: [TimedTranscript], frames: [DecodedAudioFrame],
                    forgotten: [ForgottenRange]) throws -> [TimedTranscript] {
        guard !frames.isEmpty else {
            guard results.isEmpty else { throw TranscriptionError.invalidResult }
            return []
        }
        let duration = UInt64(frames.count * 20)
        func wall(_ offset: UInt64, end: Bool) -> UInt64 {
            if offset == duration { return frames.last!.wallMilliseconds + 20 }
            if end, offset > 0, offset % 20 == 0 { return frames[Int(offset / 20) - 1].wallMilliseconds + 20 }
            return frames[Int(offset / 20)].wallMilliseconds + offset % 20
        }
        var kept: [TimedTranscript] = []
        for result in results {
            // One malformed provider row must not discard valid paid siblings or make the
            // retry queue send the same audio again.
            guard result.endUnixMilliseconds >= result.startUnixMilliseconds else { continue }
            guard result.endUnixMilliseconds > result.startUnixMilliseconds else { continue }
            guard result.startUnixMilliseconds < duration,
                  !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let start = wall(result.startUnixMilliseconds, end: false)
            let end = max(start + 1,wall(min(result.endUnixMilliseconds, duration), end: true))
            let mappedWords = result.words?.compactMap { word -> TimedTranscript.Word? in
                let lo = max(word.startUnixMilliseconds, result.startUnixMilliseconds)
                let hi = min(word.endUnixMilliseconds, result.endUnixMilliseconds, duration)
                guard hi > lo, !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let mappedStart = wall(lo, end: false)
                return .init(startUnixMilliseconds: mappedStart,
                             endUnixMilliseconds: max(mappedStart + 1, wall(hi, end: true)), text: word.text)
            }
            let hints = result.providerSpeakerHints?.compactMap { hint -> TimedTranscript.ProviderSpeakerHint? in
                guard hint.startUnixMilliseconds < duration, hint.endUnixMilliseconds > hint.startUnixMilliseconds else { return nil }
                let lo = wall(hint.startUnixMilliseconds, end: false)
                let hi = wall(min(hint.endUnixMilliseconds, duration), end: true)
                guard hi > lo, !forgotten.contains(where: { $0.overlaps(start: lo, end: hi) }) else { return nil }
                return .init(startUnixMilliseconds: lo, endUnixMilliseconds: hi, text: hint.text, speaker: hint.speaker, source: hint.source)
            }
            if !forgotten.contains(where: { $0.overlaps(start: start, end: end) }) {
                kept.append(TimedTranscript(startUnixMilliseconds: start, endUnixMilliseconds: end, text: result.text, engine: result.engine, isFinal: true, words: mappedWords, providerSpeakerHints: hints))
                continue
            }
            // Edge trimming retains the safe span. An interior hole cannot safely divide
            // untimed text, so fail rather than silently losing paid transcript text.
            guard let words = result.words, !words.isEmpty else {
                var spans = [start..<end]
                for range in forgotten {
                    let low = UInt64(max(0,range.start)), high = UInt64(max(0,range.end))
                    spans = spans.flatMap { span -> [Range<UInt64>] in
                        guard low < span.upperBound, high > span.lowerBound else { return [span] }
                        var remaining: [Range<UInt64>] = []
                        if span.lowerBound < low { remaining.append(span.lowerBound..<min(low,span.upperBound)) }
                        if high < span.upperBound { remaining.append(max(high,span.lowerBound)..<span.upperBound) }
                        return remaining
                    }
                }
                guard spans.count <= 1 else { throw TranscriptionError.invalidResult }
                if let span = spans.first {
                    kept.append(TimedTranscript(startUnixMilliseconds: span.lowerBound,
                        endUnixMilliseconds: span.upperBound,text: result.text,engine: result.engine,isFinal: true))
                }
                continue
            }
            // Timed words keep their boundaries and never bridge a forgotten interval.
            var group: [TimedTranscript.Word] = []
            func flush() {
                defer { group.removeAll() }
                guard let first = group.first, let last = group.last,
                      last.endUnixMilliseconds > first.startUnixMilliseconds else { return }
                kept.append(TimedTranscript(startUnixMilliseconds: first.startUnixMilliseconds,
                    endUnixMilliseconds: last.endUnixMilliseconds,
                    text: group.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " "),
                    engine: result.engine, isFinal: true))
            }
            for word in words {
                let wordStart = max(word.startUnixMilliseconds,result.startUnixMilliseconds)
                let wordEnd = min(word.endUnixMilliseconds,result.endUnixMilliseconds,duration)
                guard wordEnd > wordStart,
                      !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { flush(); continue }
                let mappedStart = wall(wordStart,end: false)
                let mapped = TimedTranscript.Word(startUnixMilliseconds: mappedStart,
                    endUnixMilliseconds: max(mappedStart + 1,wall(wordEnd,end: true)),text: word.text)
                if forgotten.contains(where: { $0.overlaps(start: mapped.startUnixMilliseconds, end: mapped.endUnixMilliseconds) }) { flush(); continue }
                if let last = group.last, mapped.startUnixMilliseconds < last.endUnixMilliseconds { flush() }
                if let first = group.first,
                   forgotten.contains(where: { $0.overlaps(start: first.startUnixMilliseconds, end: mapped.endUnixMilliseconds) }) { flush() }
                group.append(mapped)
            }
            flush()
        }
        return kept
    }
}

import Foundation
import AVFoundation
import Speech

/// One bounded analysis session per instance. The coordinator supplies relative PCM
/// times, then maps final results back through the capture frames' stored clocks.
final class SpeechAnalyzerEngine: ProvenancedSTTEngine {
    // AssetInventory and SpeechTranscriber expose no installed asset version.
    // The OS version string includes the iOS build; model identity also records the locale.
    var provenance: STTProvenance {
        STTProvenance(engine: "apple-speech", model: "SpeechTranscriber \(locale.identifier(.bcp47))",
                      quantization: "system", version: ProcessInfo.processInfo.operatingSystemVersionString + "; asset version not exposed", rank: 10) // R84: no SpeechAnalyzer asset version API
    }
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private let locale: Locale
    private var pcm: [Int16] = []
    private var origin: UInt64 = 0
    init(locale: Locale = .current) {
        self.locale = locale
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ chunk: PCMChunk) async throws {
        guard chunk.sampleRate == 16_000, pcm.count + chunk.samples.count <= 600 * 16_000 else { throw TranscriptionError.invalidAudio }
        if pcm.isEmpty { origin = chunk.startUnixMilliseconds }
        pcm.append(contentsOf: chunk.samples)
    }
    func finish() async throws {
        do {
            #if targetEnvironment(simulator)
            throw TranscriptionError.unavailable
            #else
            if #available(iOS 26, *) { try await analyze() }
            else { throw TranscriptionError.unavailable }
            continuation.finish()
            #endif
        } catch { continuation.finish(throwing: error); throw error }
    }
    /// Shared with analyze so timing validation can be exercised without starting an analyzer.
    static func mapResult(start: Double, end: Double, text: String,
                          runs: [(text: String, start: Double?, end: Double?)],
                          origin: UInt64, duration: Double) throws -> TimedTranscript {
        // Speech timings are advisory. Keep the text and discard unsafe word alignment.
        let limit = duration.isFinite ? max(0, min(duration, 600)) : 0
        let tolerance = 0.001
        let clampedStart = start.isFinite ? max(0, min(start, limit)) : 0
        let clampedEnd = end.isFinite ? max(clampedStart, min(end, limit)) : clampedStart
        var hasAllTimings = start.isFinite && end.isFinite && start >= 0 && end > start && end <= limit + tolerance
        // R85a: unusable bounds cannot localize speech. Keep untimed text over the
        // complete batch; the coordinator maps its first/last frame into the segment.
        let unusable = !start.isFinite || !end.isFinite || end <= start ||
            (clampedEnd * 1000).rounded() <= (clampedStart * 1000).rounded()
        let safeStart: Double
        let safeEnd: Double
        if unusable {
            hasAllTimings = false
            safeStart = 0
            safeEnd = limit
        } else { safeStart = clampedStart; safeEnd = clampedEnd }
        var words: [TimedTranscript.Word] = []
        func milliseconds(_ seconds: Double) -> UInt64 {
            let offset = UInt64((seconds * 1000).rounded())
            return origin + min(offset, UInt64.max - origin)
        }
        var previousEnd: Double?
        for run in runs {
            guard !run.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard let wordStart = run.start, let wordEnd = run.end,
                  wordStart.isFinite, wordEnd.isFinite else { hasAllTimings = false; break }
            // Degenerate runs (often punctuation) do not erase neighboring alignment.
            guard wordEnd > wordStart else { continue }
            guard wordStart >= safeStart - tolerance, wordEnd <= safeEnd + tolerance else { hasAllTimings = false; break }
            let boundedStart = max(safeStart, min(wordStart, safeEnd))
            let boundedEnd = max(safeStart, min(wordEnd, safeEnd))
            guard milliseconds(boundedEnd) > milliseconds(boundedStart) else { continue }
            guard previousEnd.map({ boundedStart >= $0 }) ?? true else { hasAllTimings = false; break }
            words.append(.init(startUnixMilliseconds: milliseconds(boundedStart),
                               endUnixMilliseconds: milliseconds(boundedEnd), text: run.text))
            previousEnd = boundedEnd
        }
        return TimedTranscript(startUnixMilliseconds: milliseconds(safeStart),
            endUnixMilliseconds: milliseconds(safeEnd), text: text,
            engine: "Apple SpeechAnalyzer", isFinal: true, words: hasAllTimings ? words : nil)
    }

    @available(iOS 26, *)
    private func analyze() async throws {
        guard SpeechTranscriber.isAvailable else { throw TranscriptionError.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw TranscriptionError.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw TranscriptionError.assetInstallationFailed(error) }
        guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(pcm.count)),
              let converter = AVAudioConverter(from: source, to: target) else { throw TranscriptionError.invalidAudio }
        input.frameLength = input.frameCapacity
        pcm.withUnsafeBufferPointer { samples in
            if let base = samples.baseAddress { input.int16ChannelData![0].update(from: base, count: samples.count) }
        }
        // Disable priming so the analyzer's zero remains the original PCM zero.
        converter.primeMethod = .none
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let stream = AsyncStream<AnalyzerInput>.makeStream()
        let outputTask = Task {
            for try await result in transcriber.results where result.isFinal {
                continuation.yield(try Self.mapResult(start: result.range.start.seconds,
                    end: CMTimeRangeGetEnd(result.range).seconds, text: String(result.text.characters),
                    runs: result.text.runs.map { run in
                        let range = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self]
                        return (String(result.text[run.range].characters), range?.start.seconds,
                                range.map { CMTimeRangeGetEnd($0).seconds })
                    }, origin: origin, duration: Double(pcm.count) / 16_000))
            }
        }
        do {
            try await analyzer.start(inputSequence: stream.stream)
            var supplied = false
            while true {
                try Task.checkCancellation()
                guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else { throw TranscriptionError.invalidAudio }
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, state in
                    if supplied { state.pointee = .endOfStream; return nil }
                    supplied = true; state.pointee = .haveData; return input
                }
                if let error { throw error }
                if status == .error { throw TranscriptionError.invalidAudio }
                if output.frameLength > 0 { stream.continuation.yield(AnalyzerInput(buffer: output, bufferStartTime: nil)) }
                if status == .endOfStream { break }
            }
            stream.continuation.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await outputTask.value
        } catch {
            stream.continuation.finish(); outputTask.cancel()
            await analyzer.cancelAndFinishNow()
            _ = try? await outputTask.value
            throw error
        }
    }
}

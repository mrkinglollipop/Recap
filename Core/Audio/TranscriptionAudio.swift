import Foundation

/// Pendant-only ASR input. Stored Opus/playback and outside imports remain unchanged.
/// OpusDecoder/SegmentAudioReader supply 20 ms frames, using opus_decode(nil, 0)
/// for PLC (the pendant's CELT low-delay stream has no SILK in-band FEC).
enum TranscriptionAudio {
    static let targetDBFS = -20.0
    static let ceilingDBFS = -1.0
    static let kneeDBFS = -6.0
    static let maximumGainDB = 30.0
    /// The loudest share of a chunk's 20 ms frames, left out of its level and peak, so one clap,
    /// door or shout cannot hold the rest of the chunk's quiet speech down.
    static let loudestShare = 0.01
    static let frameSamples = 320

    /// Fourth-order Butterworth, -3 dB at 80 Hz. State is local to the ASR chunk:
    /// no gain follower, release tail, or previous chunk can change the next one.
    static func highPass(_ input: [Int16]) -> [Double] {
        var output = input.map { Double($0) / 32768 }
        let omega = 2 * Double.pi * 80 / 16_000
        let cosine = cos(omega), sine = sin(omega)
        for q in [0.541196100146197, 1.306562964876377] {
            let alpha = sine / (2 * q), a0 = 1 + alpha
            let b0 = (1 + cosine) / (2 * a0), b1 = -(1 + cosine) / a0
            let a1 = -2 * cosine / a0, a2 = (1 - alpha) / a0
            var z1 = 0.0, z2 = 0.0
            for index in output.indices {
                let x = output[index], y = b0 * x + z1
                z1 = b1 * x - a1 * y + z2
                z2 = b0 * x - a2 * y
                output[index] = y
            }
        }
        return output
    }

    /// RMS and peak of a chunk without its loudest `loudestShare` of 20 ms frames (the last frame may be
    /// shorter). Frames rank by energy, later frames first on a tie; a chunk under 100 frames (2 s) keeps them all.
    static func level(_ filtered: [Double]) -> (rms: Double, peak: Double) {
        let starts = Array(stride(from: 0, to: filtered.count, by: frameSamples))
        let energies = starts.map { start in
            filtered[start..<min(start + frameSamples, filtered.count)].reduce(0) { $0 + $1 * $1 }
        }
        let drop = Int((loudestShare * Double(energies.count)).rounded(.down))
        let ranked = energies.indices.sorted { energies[$0] != energies[$1] ? energies[$0] < energies[$1] : $0 < $1 }
        var energy = 0.0, count = 0, peak = 0.0
        for index in ranked.dropLast(drop).sorted() {
            let frame = filtered[starts[index]..<min(starts[index] + frameSamples, filtered.count)]
            energy += energies[index]; count += frame.count
            peak = frame.reduce(peak) { max($0, abs($1)) }
        }
        return (sqrt(energy / Double(count)), peak)
    }

    /// Linear up to the knee, then a tanh curve toward the ceiling that never passes it.
    static func limit(_ value: Double) -> Double {
        let knee = pow(10, kneeDBFS / 20), ceiling = pow(10, ceilingDBFS / 20), room = ceiling - knee
        let magnitude = abs(value)
        guard magnitude > knee else { return value }
        return (value < 0 ? -1 : 1) * (knee + room * tanh((magnitude - knee) / room))
    }

    static func process(_ input: [Int16]) -> [Int16] {
        guard !input.isEmpty else { return [] }
        let filtered = highPass(input)
        guard filtered.contains(where: { $0 != 0 }) else { return Array(repeating: 0, count: input.count) }
        // One fixed gain per chunk toward the target, capped so the chunk's speech peaks stay under the
        // ceiling. The loudest frames are left out of both measures and rounded off by `limit` instead.
        let (rms, peak) = level(filtered)
        var gain = pow(10, maximumGainDB / 20)
        if rms > 0 { gain = min(gain, pow(10, targetDBFS / 20) / rms) }
        if peak > 0 { gain = min(gain, pow(10, ceilingDBFS / 20) / peak) }
        return filtered.map { Int16(clamping: Int((limit($0 * gain) * 32768).rounded())) }
    }

    /// Mask before filtering, reset at forgotten/import boundaries, and leave
    /// forgotten samples exactly zero (IIR history must not fill a removed frame).
    static func samples(_ frames: [DecodedAudioFrame], forgotten: [ForgottenRange], raw: Bool = false) -> [Int16] {
        var result: [Int16] = [], span: [Int16] = []
        func flush() { result += raw ? span : process(span); span.removeAll(keepingCapacity: true) }
        for frame in frames {
            if forgotten.contains(where: { $0.overlaps(start: frame.wallMilliseconds, end: frame.wallMilliseconds + 20) }) {
                flush(); result += Array(repeating: 0, count: frame.samples.count)
            } else if !frame.isPendantAudio {
                flush(); result += frame.samples
            } else { span += frame.samples }
        }
        flush()
        return result
    }

    #if DEBUG
    /// Set RECAP_AUDIO_AB=1 in the debug process environment; no user setting.
    /// Opt-in only: transcript text is emitted to the local debug console.
    static var comparisonEnabled: Bool { ProcessInfo.processInfo.environment["RECAP_AUDIO_AB"] == "1" }
    #else
    static let comparisonEnabled = false
    #endif

    static func transcribe(_ frames: [DecodedAudioFrame], forgotten: [ForgottenRange],
                           compare: Bool = comparisonEnabled, forceCloudSend: Bool = false,
                           log: (String) -> Void = { print($0) },
                           makeEngine: () async throws -> any STTEngine) async throws -> (results: [TimedTranscript], engine: any STTEngine) {
        func run(_ pcm: [Int16]) async throws -> (results: [TimedTranscript], engine: any STTEngine) {
            let engine = try await makeEngine()
            (engine as? CloudSpeechChecking)?.prepareSpeechCheck(raw: samples(frames, forgotten: forgotten, raw: true), forceSend: forceCloudSend)
            let collector = Task { () throws -> [TimedTranscript] in
                var final: [TimedTranscript] = []
                for try await result in engine.results where result.isFinal { final.append(result) }
                return final
            }
            do {
                try Task.checkCancellation()
                try await engine.ingest(PCMChunk(samples: pcm, sampleRate: 16_000, startUnixMilliseconds: 0))
                try await engine.finish()
                let results = try await collector.value
                try Task.checkCancellation()
                return (results, engine)
            } catch { collector.cancel(); throw error }
        }
        let processed = try await run(samples(frames, forgotten: forgotten))
        #if DEBUG
        if compare, frames.contains(where: \.isPendantAudio) {
            let raw = try await run(samples(frames, forgotten: forgotten, raw: true))
            // One JSON record keeps multi-line transcripts unambiguous and pairs
            // both engines' output for exactly the same masked segment.
            let pair: [String: Any] = ["start_ms": frames.first?.wallMilliseconds ?? 0,
                "raw": raw.results.map(\.text), "preprocessed": processed.results.map(\.text)]
            let data = try JSONSerialization.data(withJSONObject: pair, options: [.sortedKeys])
            log("AUD1_AB " + String(decoding: data, as: UTF8.self))
        }
        #endif
        return processed
    }
}

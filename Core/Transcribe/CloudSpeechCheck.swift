import Foundation

/// SKP1: inspect raw, unnormalised PCM. An absence of a speech label is never enough.
/// Use BNDS4's Apple classifier, preserving independent speech/media maxima.
enum CloudSpeechCheck {
    static func reason(_ samples: [Int16],
                       classify: ([Int16]) -> ConversationLearningAudio.SoundScores? = ConversationLearningAudio.soundScores) -> String? {
        guard !samples.isEmpty else { return nil }
        let peak = samples.reduce(0) { max($0, abs(Int($1))) }
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        // Near digital zero only. A quiet voice must never disappear under an RMS average.
        if peak <= 1 && energy <= 0.25 { return "silence: raw peak <= 1 LSB and RMS <= 0.5 LSB" }
        // Short/quiet/variable audio is uncertain. Even a single short word vetoes the skip.
        guard samples.count >= 16_000, sqrt(energy) >= 100 else { return nil }
        var energies: [Double] = []
        for start in stride(from: 0, to: samples.count, by: 320) {
            let slice = samples[start..<min(start + 320, samples.count)]
            energies.append(slice.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(slice.count))
        }
        guard let low = energies.min(), let high = energies.max(), low > 0, high / low <= 1.5 else { return nil }
        // Overlapping six-second windows cover every sample, including the tail. A failed or
        // ambiguous window sends the entire chunk. Positive broadband-noise evidence is required
        // alongside low speech/media scores; low speech confidence alone cannot skip anything.
        let width = min(96_000, samples.count)
        var starts = Array(stride(from: 0, through: samples.count - width, by: 48_000))
        if starts.last != samples.count - width { starts.append(samples.count - width) }
        for start in starts {
            guard let scores = classify(Array(samples[start..<start + width])),
                  [scores.speech, scores.media].allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  scores.speech <= 0.05, scores.media <= 0.2,
                  ConversationLearningAudio.measure(Array(samples[start..<start + width])).1 >= 0.55 else { return nil }
        }
        return "non-speech: stationary broadband noise, flatness >= 0.55, speech <= 0.05 and media <= 0.2 in every window"
    }
}

/// Raw input travels alongside processed ASR input; it never replaces it or changes diarization.
protocol CloudSpeechChecking: STTEngine {
    func prepareSpeechCheck(raw: [Int16], forceSend: Bool)
    var checkedNoSpeech: String? { get }
}

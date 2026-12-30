import Foundation
import AVFoundation
import SoundAnalysis
import GRDB

/// A bounded six-second raw PCM sample; never normalise loudness before measuring it.
/// Missing/corrupt/unavailable audio is unknown, rather than manufactured silence.
enum ConversationLearningAudio {
    struct Measurement { var loudness: Double; var flatness: Double; var music: Double? }
    /// One recording the sample may read, with its forgotten ranges (never measured).
    struct Source: Hashable {
        struct Forgotten: Hashable { let start: Int64; let end: Int64 }
        let path: String
        let forgotten: [Forgotten]
    }
    static func read(_ db: Database, root: URL, start: Int64, end: Int64) throws -> Measurement? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id,audio_path FROM segment WHERE import_id IS NULL AND audio_path IS NOT NULL
            AND start_time<=? AND COALESCE(end_time,?)>=? ORDER BY start_time,id
            """, arguments: [Double(end) / 1000, Double(end) / 1000, Double(start) / 1000])
        let sources: [Source] = try rows.map { row in
            let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=?", arguments: [row["id"] as Int64])
                .map { Source.Forgotten(start: $0["start_time"], end: $0["end_time"]) }
            return Source(path: row["audio_path"], forgotten: forgotten)
        }
        // WD1: inside a drain, decoded outside its write transaction (`DrainAudio`).
        return try DrainAudio.value("learning:\(start):\(end)", inputs: sources, files: sources.map { root.appendingPathComponent($0.path) }, placeholder: nil) {
            try Self.sample(sources, root: root, start: start, end: end)
        }
    }
    /// The sample itself, from files only.
    static func sample(_ sources: [Source], root: URL, start: Int64, end: Int64) throws -> Measurement? {
        var pcm: [Int16] = [], lastWall: UInt64?, visited = 0
        for source in sources {
            var undecodable = false
            guard let reader = try? SegmentAudioReader(url: root.appendingPathComponent(source.path), onUndecodable: { undecodable = true }) else { continue }
            while pcm.count < 96_000, visited < 50_000, let group = try reader.nextGroup(), let frame = group.last {
                visited += 1
                let wall = Int64(clamping: frame.wallMilliseconds)
                if wall >= end { break }
                guard wall >= start, lastWall.map({ frame.wallMilliseconds > $0 }) ?? true,
                      !source.forgotten.contains(where: { $0.start < wall + 20 && $0.end > wall }) else { continue }
                pcm += frame.samples; lastWall = frame.wallMilliseconds
            }
            if undecodable { return nil }
            if pcm.count >= 96_000 || visited >= 50_000 { break }
        }
        guard pcm.count >= 16_000 else { return nil }
        let signal = Array(pcm.prefix(96_000))
        let stats = measure(signal)
        return Measurement(loudness: stats.0, flatness: stats.1, music: soundLikelihood(signal))
    }
    static let window = 128
    private static let cosines = (1...64).map { k in (0..<128).map { cos(2 * Double.pi * Double(k * $0) / 128) } }
    private static let sines = (1...64).map { k in (0..<128).map { sin(2 * Double.pi * Double(k * $0) / 128) } }
    static func measure(_ samples: [Int16]) -> (Double, Double) {
        guard !samples.isEmpty else { return (-100, 0) }
        let x = samples.map { Double($0) / 32768 }
        let energy = x.reduce(0) { $0 + $1 * $1 } / Double(x.count)
        if energy == 0 { return (-100, 0) }
        var flatness = 0.0, count = 0
        // One Hann-windowed spectrum per 200 ms. Geometric/arithmetic power ratio, excluding DC.
        for start in stride(from: 0, through: max(0, x.count - window), by: 3_200) where start + window <= x.count {
            let frame = (0..<window).map { x[start + $0] * (0.5 - 0.5 * cos(2 * .pi * Double($0) / 127)) }
            let powers = (0..<64).map { k -> Double in
                var re = 0.0, im = 0.0
                for n in 0..<window { re += frame[n] * cosines[k][n]; im += frame[n] * sines[k][n] }
                return max(1e-15, re * re + im * im)
            }
            flatness += exp(powers.reduce(0) { $0 + log($1) } / 64) / (powers.reduce(0, +) / 64)
            count += 1
        }
        return (max(-100, 10 * log10(max(1e-10, energy))), count > 0 ? flatness / Double(count) : 0)
    }
    private final class Observer: NSObject, SNResultsObserving {
        var values: [Double] = []
        var failed = false
        var identifiers: [String]
        init(identifiers: [String]) { self.identifiers = identifiers }
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            values.append(identifiers.compactMap { result.classification(forIdentifier: $0)?.confidence }.max() ?? 0)
        }
        func request(_ request: SNRequest, didFailWithError error: Error) { failed = true }
        func requestDidComplete(_ request: SNRequest) {}
    }
    /// Independent scores: a speech classification never erases simultaneous music/media.
    struct SoundScores: Equatable {
        var speech: Double
        var media: Double
    }
    private final class SoundObserver: NSObject, SNResultsObserving {
        var values: [SoundScores] = []
        var failed = false
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            func score(_ matches: (String) -> Bool) -> Double {
                result.classifications.filter { matches($0.identifier) }.map(\.confidence).max() ?? 0
            }
            values.append(.init(speech: score { $0 == "speech" || $0.hasSuffix("_speech") || $0 == "conversation" },
                                media: score { $0 == "music" || $0.contains("television") || $0 == "radio" || $0 == "singing" }))
        }
        func request(_ request: SNRequest, didFailWithError error: Error) { failed = true }
        func requestDidComplete(_ request: SNRequest) {}
    }
    static func soundScores(_ samples: [Int16]) -> SoundScores? {
        let observer = SoundObserver()
        guard analyze(samples, observer: observer), !observer.failed, !observer.values.isEmpty else { return nil }
        return .init(speech: observer.values.map(\.speech).max() ?? 0,
                     media: observer.values.map(\.media).max() ?? 0)
    }
    static func soundLikelihood(_ samples: [Int16]) -> Double? {
        let observer = Observer(identifiers: ["music", "television", "radio"])
        guard analyze(samples, observer: observer), !observer.failed, !observer.values.isEmpty else { return nil }
        return observer.values.reduce(0, +) / Double(observer.values.count)
    }
    private static func analyze(_ samples: [Int16], observer: SNResultsObserving) -> Bool {
        // Apple documents analyze() as synchronous; callers are background workers.
        guard !samples.isEmpty, samples.count <= 96_000 else { return false }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nc1-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            if let legacy = observer as? Observer {
                legacy.identifiers = request.knownClassifications.filter { $0 == "music" || $0.contains("television") || $0 == "radio" }
            }
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for index in samples.indices { buffer.floatChannelData![0][index] = Float(samples[index]) / 32768 }
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                try file.write(from: buffer)
            }
            let analyzer = try SNAudioFileAnalyzer(url: url)
            try analyzer.add(request, withObserver: observer)
            analyzer.analyze()
            return true
        } catch { return false }
    }
}

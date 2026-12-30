import Foundation

struct PCMChunk: Equatable {
    let samples: [Int16]
    let sampleRate: Int
    let startUnixMilliseconds: UInt64
}
struct TimedTranscript: Equatable, Codable {
    /// Provider-local labels, never identities or input to local speaker matching.
    struct ProviderSpeakerHint: Equatable, Codable {
        let startUnixMilliseconds: UInt64
        let endUnixMilliseconds: UInt64
        let text: String
        let speaker: String
        let source: String
    }
    struct Word: Equatable, Codable {
        let startUnixMilliseconds: UInt64
        let endUnixMilliseconds: UInt64
        let text: String
        var lowercasedAlphanumerics: String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
    }
    let startUnixMilliseconds: UInt64
    let endUnixMilliseconds: UInt64
    let text: String
    let engine: String
    let isFinal: Bool
    let words: [Word]?
    let providerSpeakerHints: [ProviderSpeakerHint]?
    init(startUnixMilliseconds: UInt64, endUnixMilliseconds: UInt64, text: String, engine: String, isFinal: Bool, words: [Word]? = nil, providerSpeakerHints: [ProviderSpeakerHint]? = nil) {
        self.startUnixMilliseconds = startUnixMilliseconds; self.endUnixMilliseconds = endUnixMilliseconds
        self.text = text; self.engine = engine; self.isFinal = isFinal; self.words = words; self.providerSpeakerHints = providerSpeakerHints
    }
}

/// Compact database representation: millisecond offsets from the owning chunk's start.
enum TranscriptWordCodec {
    static func encode(_ words: [TimedTranscript.Word]?, chunkStart: UInt64) throws -> String? {
        guard let words else { return nil }
        let rows: [[Any]] = words.map { [Int64($0.startUnixMilliseconds) - Int64(chunkStart), Int64($0.endUnixMilliseconds) - Int64(chunkStart), $0.text] }
        return String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
    }
    static func decode(_ json: String?, chunkStart: UInt64) -> [TimedTranscript.Word]? {
        guard let json else { return nil }
        let data = Data(json.utf8)
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else {
            // Reads the short-lived AIQ2 development format; every new write uses offsets above.
            return try? JSONDecoder().decode([TimedTranscript.Word].self, from: data)
        }
        let words = rows.compactMap { row -> TimedTranscript.Word? in
            guard row.count == 3, let start = row[0] as? NSNumber, let end = row[1] as? NSNumber, let text = row[2] as? String,
                  start.int64Value >= 0, end.int64Value >= start.int64Value else { return nil }
            return .init(startUnixMilliseconds: chunkStart + UInt64(start.int64Value), endUnixMilliseconds: chunkStart + UInt64(end.int64Value), text: text)
        }
        return words.count == rows.count ? words : nil
    }
}
protocol STTEngine: AnyObject {
    var results: AsyncThrowingStream<TimedTranscript, Error> { get }
    func ingest(_ pcm: PCMChunk) async throws
    func finish() async throws
}
struct CaptureEvent: Equatable {
    let unixMilliseconds: UInt64
    let kind: String
    let detail: String
    let appState: String
}
protocol CaptureSink: AnyObject {
    func append(_ frame: CapturedFrame) throws
    func record(_ event: CaptureEvent) throws
}

/// Capture stores report all held files without relying on file dates or age.
protocol CaptureFileReporting: AnyObject {
    var openFileURLs: [URL] { get }
}

struct STTProvenance: Equatable {
    let engine: String
    let model: String
    let quantization: String
    let version: String
    let rank: Int
    static var apple: STTProvenance {
        STTProvenance(engine: "apple-speech", model: "SpeechTranscriber \(Locale.current.identifier(.bcp47))",
                      quantization: "system", version: ProcessInfo.processInfo.operatingSystemVersionString, rank: 10)
    }
}
protocol ProvenancedSTTEngine: STTEngine {
    var provenance: STTProvenance { get }
}

import Foundation
import GRDB
import AVFoundation
import CoreFoundation

struct CloudTranscriberModel: Identifiable, Equatable {
    let id: String
    let name: String
    var pricePerSecond: Decimal? = nil
    var hourlyPrice: String? {
        pricePerSecond.map { ($0 * 3600).formatted(.currency(code: "USD").precision(.fractionLength(2...4))) + " / hour" }
    }
    var pickerTitle: String { name + (hourlyPrice.map { " · " + $0 } ?? "") }
}

/// UPG1: a non-200 transcription reply keeps its status and a short, key-free provider message,
/// so a failed upgrade can say why instead of only "could not finish".
enum CloudTranscriptionError: Error, Equatable, LocalizedError {
    case http(status: Int, message: String?)
    var errorDescription: String? {
        switch self {
        case let .http(status, message): return "HTTP \(status)" + (message.map { ": " + $0 } ?? "")
        }
    }
    /// Provider error text, one line, at most 160 characters, with anything key-shaped removed.
    static func message(in data: Data) -> String? {
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let error = root?["error"]
        var text = (error as? [String: Any])?["message"] as? String ?? error as? String ?? root?["message"] as? String
        if let raw = ((error as? [String: Any])?["metadata"] as? [String: Any])?["raw"] as? String, !raw.isEmpty, raw != text {
            text = [text, raw].compactMap { $0 }.joined(separator: " — ")
        }
        return sanitized(text)
    }
    static func sanitized(_ text: String?) -> String? {
        guard var text else { return nil }
        text = text.replacingOccurrences(of: #"(?i)(sk-[a-z0-9_\-]{6,}|bearer\s+\S+|[a-z0-9_\-]{32,})"#, with: "[redacted]", options: .regularExpression)
        text = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > 160 ? String(text.prefix(159)) + "…" : text
    }
}

/// A deliberately small, non-secret reason that can safely be kept in the support database.
enum CloudFailureKind: String, CaseIterable {
    case outOfCredit = "out_of_credit", keyRejected = "key_rejected", modelMissing = "model_missing"
    case rateLimited = "rate_limited", providerDown = "provider_down", noConnection = "no_connection", other
    var isPermanent: Bool { [.outOfCredit, .keyRejected, .modelMissing].contains(self) }
    var words: String {
        switch self {
        case .outOfCredit: return "OpenRouter is out of credit"
        case .keyRejected: return "OpenRouter rejected the key"
        case .modelMissing: return "This model is not available"
        case .rateLimited: return "OpenRouter is rate limiting requests"
        case .providerDown: return "OpenRouter is temporarily unavailable"
        case .noConnection: return "No network connection"
        case .other: return "Cloud transcription failed"
        }
    }
    static func classify(status: Int?, error: Error? = nil) -> Self {
        if let error = error as? URLError {
            return [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost].contains(error.code) ? .noConnection : .other
        }
        switch status {
        case 402: return .outOfCredit
        case 401, 403: return .keyRejected
        case 404: return .modelMissing
        case 429: return .rateLimited
        case let status? where (500...599).contains(status): return .providerDown
        default: return .other
        }
    }
    static func from(_ error: Error) -> Self {
        if case let CloudTranscriptionError.http(status, _) = error { return classify(status: status) }
        if let error = error as? ProviderError {
            switch error {
            case .authentication: return .keyRejected
            case .credits: return .outOfCredit
            case .modelUnavailable: return .modelMissing
            default: break
            }
        }
        return classify(status: nil, error: error)
    }
}

struct CloudTranscript {
    let text: String
    var speakerHints: [TimedTranscript.ProviderSpeakerHint]? = nil
    var words: [TimedTranscript.Word]? = nil
}

/// OpenRouter's documented STT endpoint, not a chat request that might answer the recording.
/// https://openrouter.ai/docs/guides/overview/multimodal/stt
final class OpenRouterTranscriber: @unchecked Sendable {
    private let session: URLSession
    // Process-local compatibility knowledge. No persistent provider capability guess.
    private let formatLock = NSLock()
    private var wavModels: Set<String> = []
    private var basicResponseModels: Set<String> = []
    private func prefersWav(_ model: String) -> Bool { formatLock.lock(); defer { formatLock.unlock() }; return wavModels.contains(model) }
    private func rememberWav(_ model: String) { formatLock.lock(); defer { formatLock.unlock() }; wavModels.insert(model) }
    private func supportsVerboseWords(_ model: String) -> Bool { formatLock.lock(); defer { formatLock.unlock() }; return !basicResponseModels.contains(model) }
    private func rememberBasicResponse(_ model: String) { formatLock.lock(); defer { formatLock.unlock() }; basicResponseModels.insert(model) }
    private let database: RecapDatabase?
    private let now: () -> Int64
    init(configuration: URLSessionConfiguration = .ephemeral, database: RecapDatabase? = nil,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        session = ProviderHTTPSession.make(configuration: configuration); self.database = database; self.now = now
    }
    deinit { session.invalidateAndCancel() }
    static func provenance(model: String) -> STTProvenance {
        .init(engine: "openrouter-stt", model: model, quantization: "provider", version: "audio/transcriptions-v1", rank: 30)
    }
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let transfer = Task { try await session.data(for: request) }
        let tokens = [TranscriptionSettingsChanges.transcriber, TranscriptionSettingsChanges.provider].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in transfer.cancel() }
        }
        defer { tokens.forEach(NotificationCenter.default.removeObserver) }
        let data: Data, response: URLResponse
        do { (data, response) = try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() } }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        return (data, http)
    }
    func models(key: String) async throws -> [CloudTranscriberModel] {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models?output_modalities=transcription")!, timeoutInterval: 60)
        request.setValue("Bearer \(try ProviderKeyValidation.normalized(key))", forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw response.statusCode == 401 ? ProviderError.authentication : ProviderError.transport }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let rows = root["data"] as? [[String: Any]] else { throw ProviderError.malformedResponse }
        return rows.compactMap { row -> CloudTranscriberModel? in
            guard let id = row["id"] as? String, !id.isEmpty,
                  let architecture = row["architecture"] as? [String: Any],
                  (architecture["input_modalities"] as? [String] ?? []).contains("audio"),
                  (architecture["output_modalities"] as? [String] ?? []).contains("transcription") else { return nil }
            let price = (row["pricing"] as? [String: Any])?["prompt"] as? String
            let rate = price.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }.flatMap { $0.isNaN || $0 < 0 ? nil : $0 }
            return .init(id: id, name: row["name"] as? String ?? id, pricePerSecond: rate)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
        func integer<T: FixedWidthInteger>(_ value: T) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        let size = UInt32(samples.count * 2)
        ascii("RIFF"); integer(size + 36); ascii("WAVEfmt "); integer(UInt32(16)); integer(UInt16(1)); integer(UInt16(1))
        integer(UInt32(16_000)); integer(UInt32(32_000)); integer(UInt16(2)); integer(UInt16(16)); ascii("data"); integer(size)
        for sample in samples { integer(Int16(max(-32768, min(32767, sample * 32768)))) }
        return data
    }
    /// Encode upload bytes only; the original PCM remains available to local diarization.
    static func m4a(_ samples: [Float], temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> Data {
        guard !samples.isEmpty else { throw TranscriptionError.invalidAudio }
        let url = temporaryDirectory.appendingPathComponent("recap-stt-" + UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw TranscriptionError.invalidAudio }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() { channel[index] = sample.isFinite ? max(-1, min(1, sample)) : 0 }
        // AVAudioFile closes/finalizes the MPEG-4 container before bytes are read.
        do {
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000],
                commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
            file.close()
        }
        return try Data(contentsOf: url)
    }
    private static func formatRejected(_ data: Data, status: Int) -> Bool {
        if status == 415 { return true }
        guard [400, 422].contains(status),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return false }
        let code = (error["code"] as? String ?? "").lowercased()
        let metadata = error["metadata"] as? [String: Any]
        let message = ((error["message"] as? String ?? "") + " " + (metadata?["raw"] as? String ?? "")).lowercased()
        return ["unsupported_audio_format", "invalid_audio_format", "unsupported_media_type"].contains(code)
            || ((message.contains("format") || message.contains("codec") || message.contains("file type"))
                && ["unsupported", "not supported", "invalid", "supported formats"].contains(where: message.contains)
                && !message.contains("response_format") && !message.contains("verbose_json"))
    }
    private static func verboseWordsRejected(_ data: Data, status: Int) -> Bool {
        status == 400
    }
    static func speakerHints(in data: Data, duration: Double) -> [TimedTranscript.ProviderSpeakerHint]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var hints: [TimedTranscript.ProviderSpeakerHint] = []
        for source in ["segments", "words"] {
            for row in root[source] as? [[String: Any]] ?? [] {
                guard let start = row["start"] as? Double, let end = row["end"] as? Double,
                      start.isFinite, end.isFinite, start >= 0, end > start, start < duration,
                      let text = (row[source == "words" ? "word" : "text"] ?? row["text"]) as? String else { continue }
                let speaker: String
                if let value = row["speaker"] as? String, !value.isEmpty { speaker = value }
                else if let value = row["speaker"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { speaker = value.stringValue }
                else { continue }
                hints.append(.init(startUnixMilliseconds: UInt64((start * 1000).rounded()),
                    endUnixMilliseconds: UInt64((min(end, duration) * 1000).rounded()), text: text, speaker: speaker, source: source))
            }
        }
        return hints.isEmpty ? nil : hints
    }
    static func words(in data: Data, duration: Double) -> [TimedTranscript.Word]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let words = (root["words"] as? [[String: Any]] ?? []).compactMap { row -> TimedTranscript.Word? in
            guard let start = row["start"] as? Double, let end = row["end"] as? Double,
                  start.isFinite, end.isFinite, start >= 0, end > start, start < duration,
                  let text = (row["word"] ?? row["text"]) as? String else { return nil }
            return .init(startUnixMilliseconds: UInt64((start * 1000).rounded()),
                         endUnixMilliseconds: UInt64((min(end, duration) * 1000).rounded()), text: text)
        }
        return words.isEmpty ? nil : words
    }
    /// `allowed` gates every send. `keep` gates a reply that has already been paid for: it is
    /// dropped only when that is false (the owner revoked cloud consent or forgot the audio).
    /// A route, model or key change after the send keeps the paid text (COST1 audit).
    func transcribe(_ samples: [Float], model: String, key: String,
                    allowed: @escaping @Sendable () async -> Bool,
                    keep: @escaping @Sendable () async -> Bool = { true }) async throws -> String {
        try await transcribeDetailed(samples, model: model, key: key, allowed: allowed, keep: keep).text
    }
    func transcribeDetailed(_ samples: [Float], model: String, key: String,
                           allowed: @escaping @Sendable () async -> Bool,
                           keep: @escaping @Sendable () async -> Bool = { true }) async throws -> CloudTranscript {
        try Task.checkCancellation()
        let useWav = prefersWav(model)
        let encoded = useWav ? Self.wav(samples) : try Self.m4a(samples)
        do {
            return try await requestWithWordFallback(encoded, format: useWav ? "wav" : "m4a", model: model, key: key,
                duration: Double(samples.count) / 16_000, mayRetryFormat: !useWav, allowed: allowed, keep: keep)
        } catch FormatError.rejected {
            // Exactly one compatibility retry, with its own receipt and permission check.
            rememberWav(model)
            return try await TranscriptionRetry.$isRetry.withValue(true) {
                try await requestWithWordFallback(Self.wav(samples), format: "wav", model: model, key: key,
                    duration: Double(samples.count) / 16_000, mayRetryFormat: false, allowed: allowed, keep: keep)
            }
        }
    }
    private enum FormatError: Error { case rejected }
    private enum VerboseWordsError: Error { case rejected }
    private func requestWithWordFallback(_ audio: Data, format: String, model: String, key: String, duration: Double,
                                         mayRetryFormat: Bool, allowed: @escaping @Sendable () async -> Bool,
                                         keep: @escaping @Sendable () async -> Bool) async throws -> CloudTranscript {
        let verboseWords = supportsVerboseWords(model)
        do {
            return try await request(audio, format: format, model: model, key: key, duration: duration,
                verboseWords: verboseWords, mayRetryFormat: mayRetryFormat, allowed: allowed, keep: keep)
        } catch VerboseWordsError.rejected {
            rememberBasicResponse(model)
            return try await TranscriptionRetry.$isRetry.withValue(true) {
                try await request(audio, format: format, model: model, key: key, duration: duration,
                    verboseWords: false, mayRetryFormat: mayRetryFormat, allowed: allowed, keep: keep)
            }
        }
    }
    /// Long recordings and WAV fallbacks need enough time to upload their base64-expanded body
    /// on a slow connection. Keep the old floor for short requests.
    static func requestTimeout(audioBytes: Int, duration: Double) -> TimeInterval {
        let base64Bytes = Double((audioBytes + 2) / 3 * 4)
        return max(60, duration * 2, base64Bytes / 32_768)
    }
    private func request(_ audio: Data, format: String, model: String, key: String, duration: Double,
                         verboseWords: Bool, mayRetryFormat: Bool, allowed: @escaping @Sendable () async -> Bool,
                         keep: @escaping @Sendable () async -> Bool) async throws -> CloudTranscript {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!,
                                 timeoutInterval: Self.requestTimeout(audioBytes: audio.count, duration: duration))
        request.httpMethod = "POST"
        request.setValue("Bearer \(try ProviderKeyValidation.normalized(key))", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model, "input_audio": ["data": audio.base64EncodedString(), "format": format]]
        if verboseWords {
            body["response_format"] = "verbose_json"
            body["timestamp_granularities"] = ["word"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        guard await allowed() else { throw CancellationError() }
        try Task.checkCancellation()
        let attempt = try await database?.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO transcription_attempt(started_at,model) VALUES(?,?)", arguments: [now(), model])
            let id = db.lastInsertedRowID
            if TranscriptionRetry.isRetry {
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1')", arguments: ["cost1.transcription.retry." + String(id)])
            }
            return id
        }
        do {
            let (data, response) = try await send(request)
            let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:]), usage = root["usage"]
            let tokens = ProviderUsage(inputTokens: usage?["input_tokens"]?.integer,
                                       cachedTokens: usage?["input_tokens_details"]?["cached_tokens"]?.integer,
                                       outputTokens: usage?["output_tokens"]?.integer,
                                       reasoningTokens: usage?["output_tokens_details"]?["reasoning_tokens"]?.integer)
            let cost = ProviderCostParser.cost(provider: .openrouter, usage: usage, model: model, tokens: tokens, batch: false)
            let successful = response.statusCode == 200 && root["text"]?.string != nil
            let failureKind = successful ? nil : CloudFailureKind.classify(status: response.statusCode)
            let failureMessage = successful ? nil : CloudTranscriptionError.message(in: data)
            if let database, let attempt {
                try await database.queue.write { db in
                    try db.execute(sql: """
                        UPDATE transcription_attempt SET ended_at=?,outcome=?,response_id=?,cost_microusd=?,cost_source=?,
                          input_tokens=?,cached_tokens=?,output_tokens=?,reasoning_tokens=?,http_status=?,error_kind=?,error_message=?
                          WHERE id=? AND ended_at IS NULL
                        """, arguments: [now(), successful ? "ok" : "error",
                                         root["id"]?.string ?? response.value(forHTTPHeaderField: "X-Generation-Id"), cost.microUSD, cost.source.rawValue,
                                         tokens.inputTokens, tokens.cachedTokens, tokens.outputTokens, tokens.reasoningTokens,
                                         successful ? nil : response.statusCode, failureKind?.rawValue, failureMessage, attempt])
                }
            }
            // Format first: `formatRejected` already ignores messages about response_format, so an
            // m4a refusal moves to WAV with word timings intact instead of dropping them for the model.
            if mayRetryFormat && Self.formatRejected(data, status: response.statusCode) { throw FormatError.rejected }
            if verboseWords && Self.verboseWordsRejected(data, status: response.statusCode) { throw VerboseWordsError.rejected }
            guard response.statusCode == 200 else {
                throw CloudTranscriptionError.http(status: response.statusCode, message: failureMessage)
            }
            // Paid already: a route, model or key change keeps the text; consent or forget drops it.
            guard await keep() else { throw CancellationError() }
            guard let text = root["text"]?.string else { throw ProviderError.malformedResponse }
            return CloudTranscript(text: text, speakerHints: Self.speakerHints(in: data, duration: duration), words: Self.words(in: data, duration: duration))
        } catch is CancellationError {
            if let database, let attempt {
                try? await database.queue.write { db in
                    try db.execute(sql: "UPDATE transcription_attempt SET ended_at=?,outcome='unknown' WHERE id=? AND ended_at IS NULL",
                                   arguments: [now(), attempt])
                }
            }
            throw CancellationError()
        } catch {
            if let database, let attempt {
                let kind = CloudFailureKind.from(error)
                let message = CloudTranscriptionError.sanitized(error.localizedDescription)
                try? await database.queue.write { db in
                    let unknown = (error as? URLError)?.code == .timedOut
                    try db.execute(sql: "UPDATE transcription_attempt SET ended_at=?,outcome=?,error_kind=?,error_message=? WHERE id=? AND ended_at IS NULL",
                                   arguments: [now(), unknown ? "unknown" : "error", kind.rawValue, message, attempt])
                }
            }
            throw error
        }
    }
}

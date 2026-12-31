import Foundation
import GRDB

/// CTX1: which engine transcribes new audio right now, and why when it is not the chosen one.
/// Pure, so tests and the settings screen read the same answer the transcriber acts on.
struct TranscriberRoute: Equatable {
    enum Engine: Equatable { case cloud(model: String), parakeet, apple }
    /// The engine that runs now.
    let engine: Engine
    /// The rank of the engine the owner chose. Output below it stays eligible for one pass of it.
    let wantedRank: Int
    /// Short, owner-facing reason the chosen engine is not running ("Waiting for network").
    var reason: String?
    /// The top line of Transcription settings.
    var line: String
    var allowsPhoneFallback = true
    /// The provider failure in plain words ("OpenRouter is out of credit"), for the lines people read; `reason` keeps
    /// the status code for diagnostics and the retry checks.
    var failureWords: String? = nil

    /// A provider failure has already started the runtime's bounded retry delay. Keep the
    /// Cloud route visible, but do not make another request until that delay expires.
    var cloudCallDeferred: Bool { reason?.hasPrefix("Cloud transcription failed") == true }

    /// `serverWaits`: Server only holds new recordings for the Recap server (`serverWaits(_:)`), so this iPhone does
    /// not transcribe them whatever the Cloud fallback switch says; the words say they wait, as Home and Settings do.
    mutating func presentCloudBlocker(fallback: Bool, serverWaits: Bool = false) {
        guard case .cloud = engine, let reason else { return }
        if reason == Self.offlineReason {
            self.line = serverWaits ? Self.offlineServerWaitLine
                : fallback ? "No network. Using this iPhone for now" : "No network. Recordings are waiting for Cloud"
        } else if reason.hasPrefix("Cloud transcription failed") {
            let next = serverWaits ? Self.serverWaitWords : fallback ? "Using this iPhone." : "Recordings are waiting."
            self.reason = reason + ". " + next
            self.line = (failureWords ?? reason) + ". " + next
        }
    }
    static let serverWaitWords = "Recordings wait safely on this iPhone."
    static let offlineServerWaitLine = "No network. " + serverWaitWords
    /// Server only, once its server has been ready on this iPhone: new recordings wait for the server and this iPhone
    /// transcribes none of them (`ServerProcessingEngine.presence`: a server mode whose server never became ready is
    /// `.unavailable`, and this iPhone does the work).
    static func serverWaits(_ presence: ServerProcessingPresence) -> Bool {
        presence.mode == .serverOnly && presence.state != .unavailable
    }

    static let cloudRank = 30, parakeetRank = STTProvenance.parakeet.rank, appleRank = 10
    static let offlineReason = "Waiting for network"

    static func modelName(_ id: String, catalog: [CloudTranscriberModel] = []) -> String {
        catalog.first { $0.id == id }?.name ?? (id == "x-ai/grok-stt-2.0" ? "Grok Speech to Text" : id)
    }

    static func resolve(choice: TranscriberChoice, onDeviceOnly: Bool, hasNetwork: Bool, hasKey: Bool,
                        parakeetCached: Bool, appleFallback: Bool, cloudFailure: CloudFailureKind? = nil,
                        cloudFailureStatus: Int? = nil,
                        model: String, modelName: String) -> TranscriberRoute {
        let local: Engine = parakeetCached && !appleFallback ? .parakeet : .apple
        switch choice {
        case .apple:
            return .init(engine: .apple, wantedRank: appleRank, reason: nil, line: "Using this iPhone · Apple")
        case .parakeet:
            guard parakeetCached else {
                return .init(engine: .apple, wantedRank: parakeetRank, reason: "Parakeet isn’t downloaded yet. Using Apple",
                             line: "Using Apple on this iPhone: Parakeet isn’t downloaded")
            }
            return .init(engine: .parakeet, wantedRank: parakeetRank, reason: nil, line: "Using this iPhone · Parakeet")
        case .cloud:
            if onDeviceOnly {
                return .init(engine: local, wantedRank: cloudRank, reason: "On-device only is on", line: "On-device only is on")
            }
            let why: (reason: String, line: String)?
            if !hasKey { why = ("Add an OpenRouter key to use Cloud", "Cloud waiting for an OpenRouter key") }
            else if !hasNetwork { why = (offlineReason, "no network") }
            else if let cloudFailure {
                let text = cloudFailure == .other
                    ? cloudFailureStatus.map { "Cloud transcription failed (HTTP \($0))" } ?? "Cloud transcription failed"
                    : "Cloud transcription failed (" + cloudFailure.words
                        + (cloudFailureStatus.map { "; HTTP \($0)" } ?? "") + ")"
                why = (text, cloudFailure.words)
            }
            else { why = nil }
            guard let why else {
                return .init(engine: .cloud(model: model), wantedRank: cloudRank, reason: nil, line: "Using Cloud · " + modelName)
            }
            return .init(engine: .cloud(model: model), wantedRank: cloudRank, reason: why.reason, line: why.line,
                         failureWords: cloudFailure?.words)
        }
    }
}

/// CTX1: a draft engine knows the rank the owner wanted, so a fallback's output stays eligible.
protocol DraftRoutedEngine: ProvenancedSTTEngine {
    var wantedRank: Int { get }
    /// LCL2: why a Cloud batch was written on this iPhone; nil when Cloud or a chosen engine wrote it.
    var cloudFallback: CloudFallbackCause? { get }
}
extension DraftRoutedEngine {
    var cloudFallback: CloudFallbackCause? { nil }
}

/// One batch's engine: the chosen engine first, then on-device when it fails. Results stream only
/// from the engine that succeeded, and `provenance` names that engine, so a run never claims Cloud
/// for words this iPhone wrote.
final class FallbackSTTEngine: DraftRoutedEngine, CloudSpeechChecking {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private(set) var provenance: STTProvenance
    private(set) var wantedRank: Int
    private(set) var cloudFallback: CloudFallbackCause?
    private let fallbackUsesOwnRank: Bool
    /// LCL2: the route had no network, so there is no primary to try and the batch is offline.
    private let primaryOffline: Bool
    private let primary: (() async throws -> any STTEngine)?
    private let fallback: () async throws -> any STTEngine
    private let primaryFailed: (Error) async -> Bool
    private let primarySucceeded: () async -> Void
    var pace: () async throws -> Void = { try await HeavyWorkPacing.pace() }
    private var chunks: [PCMChunk] = []
    private var rawForCheck: [Int16]?
    private var forceSend = false
    private(set) var checkedNoSpeech: String?
    func prepareSpeechCheck(raw: [Int16], forceSend: Bool) {
        rawForCheck = raw; self.forceSend = forceSend
    }
    init(wantedRank: Int, primary: (() async throws -> any STTEngine)?, fallback: @escaping () async throws -> any STTEngine,
         fallbackUsesOwnRank: Bool = false, primaryOffline: Bool = false,
         primaryFailed: @escaping (Error) async -> Bool = { _ in true }, primarySucceeded: @escaping () async -> Void = {}) {
        self.wantedRank = wantedRank; self.primary = primary; self.fallback = fallback; self.fallbackUsesOwnRank = fallbackUsesOwnRank; self.primaryFailed = primaryFailed
        self.primaryOffline = primaryOffline
        self.primarySucceeded = primarySucceeded
        provenance = .apple
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { chunks.append(pcm) }
    func finish() async throws {
        do {
            // LCL2: with no primary, the route was offline or Cloud is in its retry delay (a refusal).
            var cause: CloudFallbackCause = primaryOffline ? .offline : .refused
            if let primary {
                do {
                    let (final, engine) = try await run(primary, chunks)
                    await primarySucceeded()
                    provenance = (engine as? any ProvenancedSTTEngine)?.provenance ?? .apple
                    for item in final { continuation.yield(item) }
                    continuation.finish(); return
                } catch is CancellationError { throw CancellationError() }
                catch {
                    try Task.checkCancellation()
                    guard await primaryFailed(error) else { throw TranscriptionError.unavailable }
                    // Not reaching Cloud is not a Cloud refusal (the runtime does not count it either).
                    cause = CloudFailureKind.from(error) == .noConnection ? .offline : .refused
                }
            }
            // TSK1: the on-device stand-in runs slower when the iPhone is hot or on battery.
            try await pace()
            let (final, engine) = try await run(fallback, chunks)
            provenance = (engine as? any ProvenancedSTTEngine)?.provenance ?? .apple
            // A refused batch's fallback is a completed on-device transcription, not an implicit
            // paid upgrade request: only the owner's explicit Improve may send it again (LCL1).
            // LCL2: a batch written here only because Cloud could not be reached keeps wanting
            // Cloud, and goes there once (OfflineCloudRetry) when it can be reached again.
            if fallbackUsesOwnRank {
                cloudFallback = cause
                if cause != .offline { wantedRank = provenance.rank }
            }
            for item in final { continuation.yield(item) }
            continuation.finish()
        } catch { continuation.finish(throwing: error); throw error }
    }
    private func run(_ make: () async throws -> any STTEngine, _ chunks: [PCMChunk]) async throws -> ([TimedTranscript], any STTEngine) {
        let engine = try await make()
        if let rawForCheck { (engine as? CloudSpeechChecking)?.prepareSpeechCheck(raw: rawForCheck, forceSend: forceSend) }
        let collector = Task { () throws -> [TimedTranscript] in
            var final: [TimedTranscript] = []
            for try await result in engine.results where result.isFinal { final.append(result) }
            return final
        }
        do {
            for chunk in chunks { try await engine.ingest(chunk) }
            try await engine.finish()
            checkedNoSpeech = (engine as? CloudSpeechChecking)?.checkedNoSpeech
            return (try await collector.value, engine)
        } catch { collector.cancel(); throw error }
    }
}

/// CTX1: the first pass of new audio. Cloud mode sends each batch (30 s at most) to the cloud and
/// commits what returns, so live text is the cloud's; Parakeet mode uses Parakeet; Apple mode Apple.
/// Apple or Parakeet run only when the chosen engine cannot (no key, network or model) or fails.
/// A stretch a recording rule keeps private never leaves this iPhone.
final class DraftTranscriber: @unchecked Sendable {
    struct Engines {
        /// The route for the setting (nil) or for a recording rule's transcriber choice.
        var route: (TranscriberChoice?) async -> TranscriberRoute
        var cloud: (String) async throws -> any STTEngine
        /// nil when Parakeet cannot run now (not downloaded, or another heavy model holds the lease).
        var parakeet: () async throws -> (any STTEngine)?
        var apple: () -> any STTEngine
        /// The owner's selected On iPhone engine. Cloud fallback uses this, while an explicit
        /// recording-rule Parakeet route continues to use `parakeet` regardless of that setting.
        var phoneFallback: (() async throws -> any STTEngine)? = nil
        /// True once this refusal should use the phone; false leaves the audio queued for Cloud.
        var cloudFailed: (Error) async -> Bool = { _ in true }
        /// TSK1: a cloud batch that worked ends the on-device stand-in at once.
        var cloudSucceeded: () async -> Void = {}
        /// Unloads Parakeet and frees the heavy-model lease after the draft pass.
        var release: () async -> Void = {}
    }
    private let database: RecapDatabase?
    private let engines: Engines
    init(database: RecapDatabase?, engines: Engines) { self.database = database; self.engines = engines }

    /// A recording rule applies to its own audio, not every frame in the surrounding 30 s batch.
    /// Read interval bounds once, then group frames in memory; no per-frame database reads.
    func batches(_ frames: [DecodedAudioFrame]) throws -> [[DecodedAudioFrame]] {
        guard let database, let first = frames.first, let last = frames.last else { return [frames] }
        let bounds: [(start: Int64, end: Int64?)] = try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT start_time,end_time FROM rule_processing_interval
                WHERE start_time<=? AND (end_time IS NULL OR end_time>?) ORDER BY id
                """, arguments: [Int64(clamping: last.wallMilliseconds + 19), Int64(clamping: first.wallMilliseconds)])
                .map { (start: $0["start_time"], end: $0["end_time"]) }
        }
        guard !bounds.isEmpty else { return [frames] }
        var groups: [[DecodedAudioFrame]] = [], previous: [Int]?
        for frame in frames {
            let start = Int64(clamping: frame.wallMilliseconds), end = Int64(clamping: frame.wallMilliseconds + 19)
            let active = bounds.indices.filter { bounds[$0].start <= end && (bounds[$0].end.map { $0 > start } ?? true) }
            if active == previous { groups[groups.count - 1].append(frame) }
            else { groups.append([frame]); previous = active }
        }
        return groups
    }

    func engine(start: Int64, end: Int64, onPhoneOnly: Bool = false) async throws -> any STTEngine {
        let policy = try database.map { database in
            try database.queue.read { try RuleProcessingIntervals.policy($0, start: start, end: end) }
        } ?? RuleProcessingPolicy()
        let apple = engines.apple
        if policy.isKeptPrivate {
            return FallbackSTTEngine(wantedRank: TranscriberRoute.appleRank, primary: nil, fallback: { apple() })
        }
        if onPhoneOnly {
            if let phoneFallback = engines.phoneFallback { return try await phoneFallback() }
            return FallbackSTTEngine(wantedRank: TranscriberRoute.appleRank, primary: nil, fallback: { apple() })
        }
        let route = await engines.route(policy.transcriber.flatMap(TranscriberChoice.init(rawValue:)))
        let parakeet = engines.parakeet
        let parakeetThenApple: () async throws -> any STTEngine = {
            FallbackSTTEngine(wantedRank: route.wantedRank, primary: {
                guard let engine = try await parakeet() else { throw TranscriptionError.unavailable }
                return engine
            }, fallback: { apple() })
        }
        switch route.engine {
        case .cloud(let model):
            let cloud = engines.cloud, failed = engines.cloudFailed, succeeded = engines.cloudSucceeded
            let local = engines.phoneFallback ?? parakeetThenApple
            // An offline route goes directly to the selected phone engine. It is not a failed
            // provider attempt and must not lengthen the provider retry delay.
            let offline = route.reason == TranscriberRoute.offlineReason
            let primary: (() async throws -> any STTEngine)? = route.cloudCallDeferred || offline
                ? nil : { try await cloud(model) }
            // A refused draft batch is still unsealed here. Finish that same batch locally so
            // its checkpoint advances exactly once; only an explicit Improve may buy Cloud later.
            // Offline audio is finished locally too, and sent to Cloud once it can be reached (LCL2).
            return FallbackSTTEngine(wantedRank: route.wantedRank, primary: primary,
                                     fallback: route.allowsPhoneFallback ? local : { throw TranscriptionError.unavailable },
                                     fallbackUsesOwnRank: route.allowsPhoneFallback, primaryOffline: offline,
                                     primaryFailed: failed, primarySucceeded: succeeded)
        case .parakeet:
            return FallbackSTTEngine(wantedRank: route.wantedRank, primary: {
                guard let engine = try await parakeet() else { throw TranscriptionError.unavailable }
                return engine
            }, fallback: { apple() })
        case .apple:
            return FallbackSTTEngine(wantedRank: route.wantedRank, primary: nil, fallback: { apple() })
        }
    }
    func finishPass() async { await engines.release() }
}

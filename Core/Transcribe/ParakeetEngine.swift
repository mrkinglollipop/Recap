import Foundation
import CoreML
import FluidAudio
import Network

extension STTProvenance {
    static let parakeet = STTProvenance(engine: "parakeet", model: "parakeet-tdt-0.6b-v3",
                                      quantization: "int8", version: "FluidAudio 0.18.3", rank: 20)
}

/// One PCM session; the queue owns the loaded manager and the heavy-model lease.
final class ParakeetEngine: ProvenancedSTTEngine, CloudSpeechChecking {
    let provenance: STTProvenance
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private let transcribe: ([Float]) async throws -> CloudTranscript
    private var pcm: [Int16] = []
    private var origin: UInt64 = 0
    private var rawForCheck: [Int16]?
    private var forceSend = false
    private let speechCheck: (@Sendable ([Int16]) async -> String?)?
    private(set) var checkedNoSpeech: String?
    func prepareSpeechCheck(raw: [Int16], forceSend: Bool) {
        rawForCheck = raw; self.forceSend = forceSend
    }
    convenience init(provenance: STTProvenance = .parakeet, transcribe: @escaping ([Float]) async throws -> String) {
        self.init(transcribeDetailed: { CloudTranscript(text: try await transcribe($0)) }, provenance: provenance)
    }
    init(transcribeDetailed: @escaping ([Float]) async throws -> CloudTranscript, provenance: STTProvenance,
         speechCheck: (@Sendable ([Int16]) async -> String?)? = nil) {
        self.speechCheck = speechCheck
        self.provenance = provenance; self.transcribe = transcribeDetailed
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ chunk: PCMChunk) async throws {
        guard chunk.sampleRate == 16_000, pcm.count + chunk.samples.count <= 600 * 16_000 else { throw TranscriptionError.invalidAudio }
        if pcm.isEmpty { origin = chunk.startUnixMilliseconds }
        pcm += chunk.samples
    }
    func finish() async throws {
        do {
            try Task.checkCancellation()
            guard !pcm.isEmpty else { continuation.finish(); return }
            if provenance.engine == "openrouter-stt", !forceSend, let rawForCheck, let speechCheck,
               let reason = await speechCheck(rawForCheck) {
                try Task.checkCancellation()
                checkedNoSpeech = reason; pcm.removeAll(); self.rawForCheck = nil
                continuation.finish(); return
            }
            self.rawForCheck = nil
            let reply = try await transcribe(pcm.map { Float($0) / 32768 })
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let hints = reply.speakerHints?.map {
                TimedTranscript.ProviderSpeakerHint(startUnixMilliseconds: origin + $0.startUnixMilliseconds,
                    endUnixMilliseconds: origin + $0.endUnixMilliseconds, text: $0.text, speaker: $0.speaker, source: $0.source)
            }
            let words = reply.words?.map { TimedTranscript.Word(startUnixMilliseconds: origin + $0.startUnixMilliseconds,
                endUnixMilliseconds: origin + $0.endUnixMilliseconds, text: $0.text) }
            try Task.checkCancellation()
            if !text.isEmpty {
                continuation.yield(.init(startUnixMilliseconds: origin, endUnixMilliseconds: origin + UInt64(pcm.count / 16),
                    text: text, engine: provenance.model, isFinal: true, words: words, providerSpeakerHints: hints))
            }
            pcm.removeAll(); continuation.finish()
        } catch { pcm.removeAll(); continuation.finish(throwing: error); throw error }
    }
}

final class TranscriberWiFi: @unchecked Sendable {
    static let shared = TranscriberWiFi()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var available = false
    private var connected = false
    private var known = false
    var hasNetwork: Bool { lock.lock(); defer { lock.unlock() }; return connected }
    var isAvailable: Bool { lock.lock(); defer { lock.unlock() }; return available }
    /// CTX1: false until the monitor's first answer. Before it, `hasNetwork` is false whatever the
    /// network is, so a cold launch (background task) could pick this iPhone over Cloud.
    var pathKnown: Bool { lock.lock(); defer { lock.unlock() }; return known }
    private var reconnectHandler: (@Sendable () -> Void)?
    /// Called on the monitor's queue when the network comes back after being lost.
    var onReconnect: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return reconnectHandler }
        set { lock.lock(); reconnectHandler = newValue; lock.unlock() }
    }
    /// Waits briefly for the first answer; returns at once afterwards.
    func waitForPath(timeout: Duration = .seconds(2)) async {
        let clock = ContinuousClock(), deadline = clock.now + timeout
        while !pathKnown, clock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
    }
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            let returned = self.known && !self.connected && path.status == .satisfied
            self.connected = path.status == .satisfied; self.available = path.status == .satisfied && path.usesInterfaceType(.wifi) && !path.isExpensive
            self.known = true
            let reconnect = returned ? self.reconnectHandler : nil
            self.lock.unlock()
            reconnect?()
        }
        monitor.start(queue: DispatchQueue(label: "recap.transcriber.wifi"))
    }
}

/// A Wi-Fi loss cancels the actual library task, including its child requests.
func onTranscriberWiFi<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let download = Task { try await operation() }
    let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    monitor.pathUpdateHandler = { path in
        if path.status != .satisfied || path.isExpensive { download.cancel() }
    }
    monitor.start(queue: DispatchQueue(label: "recap.parakeet.download"))
    defer { monitor.cancel() }
    return try await withTaskCancellationHandler { try await download.value } onCancel: { download.cancel() }
}

actor ParakeetRuntime {
    private var manager: AsrManager?
    private var loadedModel: ParakeetModel?
    private var ctc: CtcModels?
    private var vocabulary: TranscriptionVocabulary?
    private var boosting: VocabularyBoostingSession?
    var vocabularyTermCount: Int { boosting?.vocabulary.terms.count ?? 0 }
    private let root: URL
    private let database: RecapDatabase?
    private let ensureDownloaded: @Sendable (ParakeetModel, Bool, Bool) async throws -> Void
    private let guardRail: ModelLoadGuard
    static let ctcGuardKey = "parakeet-ctc"
    init(directory: URL, database: RecapDatabase? = nil, guardRail: ModelLoadGuard = .shared,
         ensureDownloaded: @escaping @Sendable (ParakeetModel, Bool, Bool) async throws -> Void) {
        self.ensureDownloaded = ensureDownloaded; self.guardRail = guardRail
        root = directory.deletingLastPathComponent(); self.database = database
    }
    nonisolated var isCached: Bool { isCached(.standard) }
    nonisolated func isCached(_ model: ParakeetModel) -> Bool { model.isCached(in: root) }
    nonisolated static func excludeFromBackup(_ root: URL) throws {
        var root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }
    func prepare(model: ParakeetModel = .standard, wifi: Bool, allowCloudFallback: Bool = false,
                 status: @escaping @Sendable (String) async -> Void) async throws {
        if manager != nil && loadedModel == model { return }
        await unload()
        let cached = isCached(model)
        guard cached || wifi else {
            await status("Model needs Wi-Fi to download. Using Apple.")
            throw TranscriptionError.unavailable
        }
        try Self.excludeFromBackup(root)
        let directory = model.directory(in: root)
        await status(cached ? "Loading model…" : "Downloading model over Wi-Fi…")
        if !cached {
            try await ensureDownloaded(model, wifi, allowCloudFallback)
        }
        try Task.checkCancellation()
        // Core ML can crash the app while compiling the model for this phone. After a
        // crash the next load runs on the CPU alone; after a second one the model is off until iOS
        // changes or the model is removed and downloaded again.
        let loaded: AsrManager
        do {
            loaded = try await guardRail.load(model.loadGuardKey, steps: 2) { step in
                let configuration = AsrModels.defaultConfiguration()
                if step > 0 { configuration.computeUnits = .cpuOnly }
                let models = try AsrModels.loadLocal(from: directory, version: model.version, configuration: configuration)
                let loaded = AsrManager(config: .default)
                try await loaded.loadModels(models)
                return loaded
            }
        } catch let error as ModelLoadGuard.Disabled {
            await status("\(model.title) can't run on this version of iOS. Using Apple.")
            throw error
        }
        manager = loaded; loadedModel = model
        await status("Model ready")
    }
    func transcribe(_ audio: [Float]) async throws -> String {
        try await transcribeDetailed(audio).text
    }
    func transcribeDetailed(_ audio: [Float]) async throws -> CloudTranscript {
        guard let manager, let model = loadedModel else { throw TranscriptionError.unavailable }
        // Rebuild only when names/aliases/owner topics actually change. A failed read
        // aborts transcription rather than applying a stale vocabulary.
        let latest = try database.map { try TranscriptionVocabulary.read($0) }
        if latest != vocabulary { vocabulary = latest; boosting = nil }
        if let latest, !latest.names.isEmpty, boosting == nil {
            let directory = root.appendingPathComponent(Repo.parakeetCtc110m.folderName)
            if ctc == nil, guardRail.step(Self.ctcGuardKey) == 0 {
                if CtcModels.modelsExist(at: directory), FileManager.default.fileExists(atPath: directory.appendingPathComponent("tokenizer.json").path) {
                    ctc = try? await guardRail.load(Self.ctcGuardKey, steps: 1) { _ in try await CtcModels.loadDirect(from: directory) }
                } else if TranscriberWiFi.shared.isAvailable {
                    ctc = try? await onTranscriberWiFi { [guardRail] in
                        try await guardRail.load(Self.ctcGuardKey, steps: 1) { _ in try await CtcModels.downloadAndLoad(to: directory) }
                    }
                }
            }
            if let ctc {
                // FluidAudio recommends acoustic-only scoring for dictation. Its
                // recall-oriented boost changed ordinary speech in our fixture.
                boosting = try? await VocabularyBoostingSession(vocabulary: latest.context, ctcModels: ctc,
                    thresholds: .init(cbw: 0, minSimilarity: 0.7))
            }
        }
        try Task.checkCancellation()
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(audio, decoderState: &state)
        let text = model.clean(result.text)
        if let boosting, boosting.hasCTCRescoringCandidates(text: text, tokenTimings: result.tokenTimings ?? []) {
            let rescored = await boosting.rescore(text: text, tokenTimings: result.tokenTimings ?? [], audioSamples: audio)
            return CloudTranscript(text: model.clean(rescored?.text ?? text))
        }
        return CloudTranscript(text: text, words: Self.words(from: result.tokenTimings ?? [], matching: text))
    }
    static func words(from tokens: [TokenTiming], matching text: String) -> [TimedTranscript.Word]? {
        var words: [TimedTranscript.Word] = []
        for token in tokens {
            let begins = token.token.hasPrefix("▁") || token.token.first?.isWhitespace == true
            let piece = token.token.replacingOccurrences(of: "▁", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if begins || words.isEmpty {
                words.append(.init(startUnixMilliseconds: UInt64((token.startTime * 1000).rounded()), endUnixMilliseconds: UInt64((token.endTime * 1000).rounded()), text: piece))
            } else {
                let last = words.removeLast()
                words.append(.init(startUnixMilliseconds: last.startUnixMilliseconds, endUnixMilliseconds: UInt64((token.endTime * 1000).rounded()), text: last.text + piece))
            }
        }
        let normalized: (String) -> String = { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
        return !words.isEmpty && normalized(words.map(\.text).joined(separator: " ")) == normalized(text) ? words : nil
    }
    func unload() async {
        await manager?.cleanup(); manager = nil; loadedModel = nil
        ctc = nil; boosting = nil; vocabulary = nil
    }
}

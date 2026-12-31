import Foundation
import AVFoundation

/// Tap the mic to start and stop dictation. Audio goes to the service selected in AI › Dictation
/// and the text lands in the question field. The recording is not kept.
@MainActor final class CloudAskDictation: AskDictation {
    let available = true
    private let defaults: AccountSettings
    private let keys: any ProviderKeyStoring
    private let client: CloudDictationClient
    private let hosted: HostedCloudDictationPolicy
    private let groqKeys: DictationKeyStore
    private let recorder = DictationRecorder()
    private var continuation: AsyncThrowingStream<AskDictationResult, Error>.Continuation?
    private var work: Task<Void, Never>?
    /// Longest single recording, so a forgotten mic cannot run (and be paid for) for long.
    static let maxSeconds = 120
    init(defaults: AccountSettings = .standard, keys: any ProviderKeyStoring = KeyStore(),
         client: CloudDictationClient = CloudDictationClient(),
         hosted: HostedCloudDictationPolicy = HostedCloudDictationPolicy(),
         groqKeys: DictationKeyStore = DictationKeyStore()) {
        self.defaults = defaults; self.keys = keys; self.client = client
        self.hosted = hosted; self.groqKeys = groqKeys
    }
    /// Rechecks the privacy switch, hosted membership and personal choice/key whenever called.
    func currentPlan() throws -> DictationPlan {
        guard !defaults.bool(forKey: "processing.onDeviceOnly") else { throw DictationError.onDeviceOnly }
        return try DictationChoice(defaults: defaults).plan(keys: keys, groqKeys: groqKeys,
                                                            hostedRestriction: hosted.restrictsDictation)
    }
    func start() async throws -> AsyncThrowingStream<AskDictationResult, Error> {
        _ = try currentPlan()
        guard await AVAudioApplication.requestRecordPermission() else { throw DictationError.microphoneDenied }
        try recorder.start(limit: Self.maxSeconds) { [weak self] in Task { @MainActor in await self?.stop() } }
        return AsyncThrowingStream { continuation in
            self.continuation = continuation
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.work?.cancel(); self?.recorder.cancel() } }
            // The recorder finishes when `stop()` is called; this task then rechecks privacy and sends the audio.
            self.work = Task { [weak self] in
                guard let self else { return }
                let samples = await self.recorder.finished()
                do {
                    guard samples.count > 8_000 else { throw DictationError.nothingHeard }
                    let plan = try self.currentPlan()
                    let text = try await self.client.transcribe(samples, service: plan.service, model: plan.model, key: plan.key)
                    continuation.yield(.init(text: text, isFinal: true))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }
    /// Ends the recording; the text arrives on the stream a moment later.
    func stop() async { recorder.stop() }
}

/// Records the phone's microphone to 16 kHz mono samples. Separate from the pendant's capture.
@MainActor final class DictationRecorder {
    private let engine = AVAudioEngine()
    private var samples: [Float] = []
    private var waiter: CheckedContinuation<[Float], Never>?
    private var finishedSamples: [Float]?
    private var running = false
    private var limitTask: Task<Void, Never>?
    func start(limit: Int, onLimit: @escaping @Sendable () -> Void) throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true)
        samples = []; finishedSamples = nil
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else { throw DictationError.failed("The microphone isn’t available.") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / format.sampleRate) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var supplied = false
            converter.convert(to: out, error: nil) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return buffer
            }
            guard let channel = out.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
            Task { @MainActor in self?.samples.append(contentsOf: chunk) }
        }
        try engine.start()
        running = true
        limitTask = Task { try? await Task.sleep(for: .seconds(limit)); if !Task.isCancelled { onLimit() } }
    }
    func stop() {
        guard running else { return }
        running = false; limitTask?.cancel()
        engine.inputNode.removeTap(onBus: 0); engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let result = samples
        if let waiter { waiter.resume(returning: result); self.waiter = nil } else { finishedSamples = result }
    }
    func cancel() { if running { stop() }; samples = [] }
    func finished() async -> [Float] {
        if let finishedSamples { return finishedSamples }
        return await withCheckedContinuation { waiter = $0 }
    }
}

import SwiftUI
import AVFoundation
import Combine

@MainActor final class EnrollmentPlayer: ObservableObject, GatedPlayback {
    private var player: AVAudioPlayer?
    init() { PlaybackGate.shared.register(self) }
    func play(_ pcm: Data) throws {
        guard !PlaybackGate.shared.isClosed else { return }
        player?.stop()
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        player = try AVAudioPlayer(data: VoiceEnrollment.wav(pcm)); player?.play()
    }
    func stop() { player?.stop(); player = nil }
    func stopForGate() -> @MainActor () async -> Void { stop(); return {} }
}

@MainActor final class VoiceEnrollmentModel: ObservableObject {
    enum Stage: Equatable { case tutorial, guidance, ready, recording, paused, saving, done, failed(String) }
    @Published var stage: Stage
    @Published var length = 30
    @Published var passage = 0
    @Published var pendant = false
    @Published var elapsed = 0.0
    @Published var level = -60.0
    @Published var savedSeconds = 0
    /// Only the short database commit is uncancellable. Analysis can wait behind another
    /// on-device model (transcription, diarization) for minutes, so Cancel stays available.
    @Published private(set) var committing = false
    let personID: Int64
    let name: String
    let store: SpeakerStore?
    let player = EnrollmentPlayer()
    var onSaved: (() -> Void)?
    private let previewPendantAvailable: Bool?
    private let lease: HeavyModelLease
    private let captureSession: CaptureSession?
    private var liveWatch: AnyCancellable?
    private var samples: [Float] = []
    private var engine: AVAudioEngine?
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var decoder: OpusDecoder?
    private var task: Task<Void, Never>?
    private var replacingSampleID: String?
    private var recordingID = UUID().uuidString
    private var recordedStart: Int64 = 0
    private var lastPacket = Date()
    private var nextCheck = 20.0
    private var checking = false
    private var generation = 0
    private var activeSeconds = 0.0
    private var lastTick = Date()
    init(personID: Int64, name: String, store: SpeakerStore?, stage: Stage? = nil, pendantAvailable: Bool? = nil, lease: HeavyModelLease = .shared,
         captureSession: CaptureSession? = CaptureRuntime.shared.session) {
        self.captureSession = captureSession
        self.personID = personID; self.name = name; self.store = store; self.lease = lease
        self.previewPendantAvailable = pendantAvailable
        self.stage = stage ?? (AccountSettings.standard.bool(forKey: "enr1.tutorialSeen") ? .ready : .tutorial)
    }
    var pendantAvailable: Bool {
        if let previewPendantAvailable { return previewPendantAvailable }
        guard let session = captureSession, session.connected, let last = session.lastPacket else { return false }
        let now = Date().timeIntervalSince1970
        guard session.pauseStatus(at: UInt64(max(0, now * 1000)))?.isPaused != true else { return false }
        return now - Double(last) / 1000 < 3
    }
    /// Battery saver capture: while this screen is open, live pendant audio stays on so a pendant sample can record.
    /// Live audio returns asynchronously, so redraw whenever a live packet is published: the Pendant choice then
    /// appears however long the first frame takes, and goes again if packets stop.
    func holdPendantLiveAudio(_ active: Bool) {
        captureSession?.holdLiveAudio(VoiceEnrollmentView.liveAudioHold, active: active)
        guard active else { liveWatch = nil; return }
        liveWatch = captureSession?.$lastPacket.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
    }
    var levelHint: String { level < -38 ? "Too quiet" : level > -5 ? "Too loud" : "Good" }
    var remaining: Int { max(0, length - Int(elapsed)) }
    func tutorialFinished() { AccountSettings.standard.set(true, forKey: "enr1.tutorialSeen"); stage = .ready }
    func start() {
        cancelCapture(); player.stop(); generation += 1
        let token = generation
        pendant = pendant && pendantAvailable
        samples = []; elapsed = 0; activeSeconds = 0; recordedStart = Int64(Date().timeIntervalSince1970 * 1000)
        recordingID = UUID().uuidString; nextCheck = 20; checking = false
        stage = .recording
        task = Task {
            do {
                // A playing conversation clip must not become the microphone's example.
                await PlaybackGate.shared.stopAll()
                guard token == generation, !Task.isCancelled else { return }
                if pendant {
                    guard pendantAvailable else { throw NSError(domain: "Enrollment", code: 1, userInfo: [NSLocalizedDescriptionKey: "The pendant isn’t recording. Connect it and resume recording, or choose Phone mic."] ) }
                    decoder = try OpusDecoder(); lastPacket = .now
                    observer = NotificationCenter.default.addObserver(forName: CaptureSession.enrollmentFrame, object: captureSession, queue: .main) { [weak self] notification in
                        guard let data = notification.userInfo?["opus"] as? Data else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.stage == .recording else { return }
                            do { let pcm = try self.decoder?.decode(data) ?? []; self.lastPacket = .now; self.append(pcm.map { Float($0) / 32768 }) }
                            catch { self.finish() }
                        }
                    }
                } else {
                    guard await AVAudioApplication.requestRecordPermission() else {
                        throw NSError(domain: "Enrollment", code: 2, userInfo: [NSLocalizedDescriptionKey: "Microphone access is off. Allow it in Settings to record a voice sample."])
                    }
                    guard token == generation, !Task.isCancelled else { return }
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
                    try session.setActive(true)
                    let engine = AVAudioEngine()
                    let node = engine.inputNode, source = node.outputFormat(forBus: 0)
                    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
                          let converter = AVAudioConverter(from: source, to: format) else { throw VoiceEnrollmentError.unavailable }
                    node.installTap(onBus: 0, bufferSize: 2048, format: source) { [weak self] buffer, _ in
                        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * 16000 / source.sampleRate + 32)) else { return }
                        var sent = false
                        var error: NSError?
                        converter.convert(to: out, error: &error) { _, status in
                            if sent { status.pointee = .noDataNow; return nil }
                            sent = true; status.pointee = .haveData; return buffer
                        }
                        guard error == nil, let channel = out.floatChannelData?[0] else { return }
                        let values = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
                        Task { @MainActor [weak self] in self?.append(values) }
                    }
                    self.engine = engine; try engine.start()
                }
                guard token == generation else { cancelCapture(); return }
                stage = .recording; lastTick = .now
                timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.tick() }
                }
            } catch { if token == generation { fail(error.localizedDescription) } }
        }
    }
    private func append(_ values: [Float]) {
        guard stage == .recording else { return }
        samples.append(contentsOf: values.prefix(max(0, length * 16000 - samples.count)))
        level = VoiceMath.loudness(values[...])
        elapsed = Double(samples.count) / 16000
    }
    private func tick() {
        let now = Date(); defer { lastTick = now }
        guard stage == .recording else { return }
        activeSeconds += now.timeIntervalSince(lastTick)
        if pendant && now.timeIntervalSince(lastPacket) > 3 { finish(); return }
        if activeSeconds >= Double(length) || elapsed >= Double(length) { finish(); return }
        if elapsed >= nextCheck && !checking {
            nextCheck += 20; checking = true
            let pcm = samples, token = generation, end = Self.milliseconds()
            task = Task {
                do {
                    let usable = try await self.analyze(pcm)
                    guard token == generation, stage == .recording else { checking = false; return }
                    // A clean 20-second example is sufficient; longer choices allow for pauses/noise.
                    if usable.seconds >= 20 { cancelCapture(); stage = .saving; await save(usable, end: end, token: token) }
                } catch VoiceEnrollmentError.multipleSpeakers { if token == generation { fail(VoiceEnrollmentError.multipleSpeakers.localizedDescription) } }
                catch { /* Keep recording: short/noisy windows can improve before the selected limit. */ }
                checking = false
            }
        }
    }
    func pause() {
        if stage == .paused { stage = .recording; lastTick = .now; lastPacket = .now }
        else if stage == .recording { stage = .paused }
    }
    func finish() {
        guard stage == .recording || stage == .paused else { return }
        task?.cancel(); cancelCapture(); generation += 1; let token = generation
        let pcm = samples, end = Self.milliseconds(); stage = .saving
        task = Task {
            do {
                let usable = try await self.analyze(pcm)
                guard token == generation else { return }
                await save(usable, end: end, token: token)
            } catch { if token == generation { fail(error.localizedDescription) } }
        }
    }
    private func analyze(_ pcm: [Float]) async throws -> VoiceEnrollment.UsableSample {
        let lease = self.lease
        let worker = Task.detached { try await VoiceEnrollment.prepare(pcm, lease: lease) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
    /// The wall clock now, in milliseconds.
    private static func milliseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    /// `end` is when the analyzed audio stopped, taken before analysis waits for the model. Using the save
    /// time stretched the sample's Forget range over audio it never held, so an unrelated Forget deleted it.
    private func save(_ sample: VoiceEnrollment.UsableSample, end: Int64, token: Int) async {
        guard let store else { fail("Voice storage isn’t available. Please try again."); return }
        let id = recordingID, person = personID, start = recordedStart, replacing = replacingSampleID
        committing = true; defer { committing = false }
        do {
            let savedID = try await RecapSpeakers.background { try store.enroll(personID: person, id: id, sample: sample, start: start, end: end, replacingID: replacing) }
            recordingID = savedID; replacingSampleID = nil
            guard token == generation else { return }
            savedSeconds = Int(sample.seconds.rounded(.down)); samples = []; stage = .done; onSaved?()
        } catch { if token == generation { fail("Couldn’t finish saving the sample. \(error.localizedDescription)") } }
    }
    func playSaved() {
        guard let store else { return }
        do { if let pcm = try store.enrollmentAudio(id: recordingID, personID: personID) { try player.play(pcm) } }
        catch { stage = .failed(error.localizedDescription) }
    }
    func rerecord() {
        player.stop()
        // Replace only after the new audio and vector commit successfully.
        replacingSampleID = recordingID; stage = .ready
    }
    private func fail(_ message: String) { cancelCapture(); stage = .failed(message) }
    private func cancelCapture() {
        timer?.invalidate(); timer = nil
        engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        decoder = nil
    }
    func cancel() { generation += 1; task?.cancel(); task = nil; cancelCapture(); samples = []; player.stop() }
}

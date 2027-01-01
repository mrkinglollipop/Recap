import AVFoundation
import UIKit
import GRDB

enum PlaybackAudioError: LocalizedError {
    case archived, missing, noAudioAtTime, offline, updating
    var errorDescription: String? {
        switch self {
        case .offline: return "This audio is on Recap's server. Connect to the internet to play it."
        case .updating: return "This audio is being updated after a Forget. Try again in a minute."
        case .archived: return "This audio is in your archive and is not downloaded on this iPhone."
        case .missing: return "The audio file is missing from this iPhone."
        case .noAudioAtTime: return "No recorded audio is available at this time."
        }
    }
}

@MainActor
final class TranscriptPlayback: GatedPlayback {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()
    private var generation = 0
    private var preparation: Task<PreparedAudio, Error>?
    // Inject the app repository: playback must never open a second database queue.
    var repository: TranscriptRepository?
    // Deterministic concurrency probes; production leaves these checkpoints unset.
    var onLocalRead: ((Database) -> Void)?
    var onLocalReadHold: (() throws -> Void)?
    var onLocalWork: ((String) -> Void)?
    var onLocalLease: ((AudioLease) -> Void)?
    var onDecodeFrame: (() -> Void)?
    /// FG1: the process-wide gate a Forget closes. Every instance registers at init, so `close()` stops it.
    let gate: PlaybackGate
    /// Production asks the app; tests may answer for a host that is not frontmost.
    var isActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    /// Tests only: simulates a start that slipped past the gate (a player FG1's checks did not reach),
    /// so a test can prove Forget's stop after the commit still catches it. Production never sets it.
    var bypassesGateForTesting = false
    /// How many times sound was started (`engine.start`), for tests.
    private(set) var soundStarts = 0
    private(set) var lastStartedAtMilliseconds: Int64?
    var isPlaying: Bool { player.isPlaying }
    init(gate: PlaybackGate? = nil) {
        self.gate = gate ?? .shared
        engine.attach(player); engine.attach(pitch)
        self.gate.register(self)
    }
    private var gateRefuses: Bool { gate.isClosed && !bypassesGateForTesting }
    private var isPaused = false
    func stop() {
        generation += 1
        isPaused = false
        preparation?.cancel(); preparation = nil
        player.stop(); engine.stop()
    }
    /// Silences the sound and keeps the scheduled audio and the current generation, so `resume` continues in place.
    func pause() {
        guard player.isPlaying else { return }
        player.pause()
        isPaused = true
    }
    /// Continues a paused playback. False, and stopped, when a Forget has closed the gate or the app is not active.
    /// No `await` in here: the checks and `player.play()` run in one main-actor run, as in `play`.
    func resume() -> Bool {
        guard isPaused else { return false }
        guard !gateRefuses, isActive() else { stop(); return false }
        do { if !engine.isRunning { try engine.start() } }
        catch { stop(); return false }
        isPaused = false
        player.play()
        return true
    }
    /// Delete waits for the cancelled decoder to release its local read hold before draining rewrites.
    func stopAndWait() async { await stopForGate()() }
    /// FG1 fix 1: stops synchronously and returns the wait for the cancelled decoder, so the gate can
    /// stop every player before it awaits any of them.
    func stopForGate() -> @MainActor () async -> Void {
        let pending = preparation
        stop()
        return { _ = try? await pending?.value }
    }
    /// A6 can inject its archive lease here. The default only holds local audio;
    /// it never downloads or implements archive retention leases.
    struct AudioLease {
        let url: URL
        let forgotten: [ForgottenRange]
        let validate: () throws -> Void
        let release: () -> Void
    }
    struct PreparedAudio {
        let samples: [Int16]
        let validate: () async throws -> Void
    }
    var leaseAudio: ((Int64) async throws -> AudioLease)?
    func prepare(segment: Int64, start: Int64, end: Int64) async throws -> PreparedAudio {
        if let leaseAudio { return try await Self.prepare(segment: segment,start: start,end: end,onDecodeFrame: onDecodeFrame,lease: leaseAudio) }
        guard let repository else { throw TranscriptionError.invalidAudio }
        let onRead = onLocalRead, onHold = onLocalReadHold, onWork = onLocalWork, onLease = onLocalLease
        return try await Self.prepare(segment: segment,start: start,end: end,onDecodeFrame: onDecodeFrame) { id in
            let local = {
                try await Self.cancellableValue(Task.detached(priority: .userInitiated) {
                    try Self.localLease(segment: id,repository: repository,onRead: onRead,onHold: onHold,onWork: onWork,onLease: onLease)
                })
            }
            do { return try await local() }
            catch let error as PlaybackAudioError where error == .archived || error == .missing {
                // AUDKEEP1: audio older than 30 days may have left this iPhone; the Recap server sends it back on a tap.
                guard try await Self.bringBack(segment: id, repository: repository) else { throw error }
                return try await local()
            }
        }
    }
    /// AUDKEEP1: downloads a recording that left this iPhone (or one a Restore left in the backup) from the Recap server.
    /// False when this build or account has no server to ask; throws what the server's answer means for the person.
    nonisolated static func bringBack(segment id: Int64, repository: TranscriptRepository) async throws -> Bool {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, AccountConfiguration.enabled,
              let session = try? AccountConfiguration.ordinarySession() else { return false }
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        do {
            return try await AudioKeeping.restore(segment: id, repository: repository, api: ServerProcessingClient(token: session.token), now: now)
        } catch AudioKeeping.RestoreError.unreachable {
            throw PlaybackAudioError.offline
        } catch AudioKeeping.RestoreError.forgetPending {
            throw PlaybackAudioError.updating
        } catch AudioKeeping.RestoreError.notOnServer {
            return false
        }
    }
    /// This entire synchronous lease lifecycle is invoked only on detached tasks.
    /// In particular, neither GRDB's synchronous queue nor the rewriter gate may
    /// block the main actor while capture or a rewrite holds them.
    nonisolated private static func localLease(segment id: Int64, repository: TranscriptRepository,
                                               onRead: ((Database) -> Void)?,
                                               onHold: (() throws -> Void)?, onWork: ((String) -> Void)?,
                                               onLease: ((AudioLease) -> Void)?) throws -> AudioLease {
        try Task.checkCancellation()
        onWork?("audio_path")
        let row = try repository.database.queue.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT audio_path,local_state FROM segment WHERE id=?", arguments: [id])
            onRead?(db)
            return row
        }
        guard let row else { throw PlaybackAudioError.missing }
        guard let path: String = row["audio_path"] else {
            if (row["local_state"] as String) == "archived" { throw PlaybackAudioError.archived }
            throw PlaybackAudioError.missing
        }
        let url = repository.audioURL(path: path)
        func snapshot() throws -> TranscriptRepository.ForgetSnapshot {
            onWork?("forgetSnapshot")
            return try repository.forgetSnapshot(segmentID: id)
        }
        func pending() throws -> Bool {
            onWork?("hasPendingRewrite")
            return try repository.hasPendingRewrite(segmentID: id)
        }
        var forgotten = try snapshot()
        if try pending() {
            guard !repository.isOpen(url) else { throw TranscriptRepository.WriteError.forgottenAudioChanged }
            onWork?("drain")
            repository.rewriter.schedule(segmentID: id)
            repository.rewriter.waitForIdle()
            try Task.checkCancellation()
            forgotten = try snapshot()
            guard try !pending() else { throw TranscriptRepository.WriteError.forgottenAudioChanged }
        }
        try Task.checkCancellation()
        onWork?("beginRead")
        repository.rewriter.beginRead(url)
        func release() {
            onWork?("release")
            repository.rewriter.endRead(url)
            repository.rewriter.schedule(segmentID: id)
        }
        do {
            try Task.checkCancellation()
            try onHold?()
            // A forget or swap between the preflight and beginRead refuses this
            // lease; never decode bytes against a stale generation.
            guard try snapshot().revision == forgotten.revision, try !pending() else { throw TranscriptRepository.WriteError.forgottenAudioChanged }
            let revision = forgotten.revision
            let lease = AudioLease(url: url,forgotten: forgotten.ranges,validate: {
                onWork?("validate")
                guard try snapshot().revision == revision else { throw TranscriptRepository.WriteError.forgottenAudioChanged }
            },release: release)
            onLease?(lease)
            return lease
        } catch { release(); throw error }
    }
    nonisolated private static func cancellableValue<Value>(_ task: Task<Value, Error>) async throws -> Value {
        try await withTaskCancellationHandler(operation: { try await task.value },onCancel: { task.cancel() })
    }
    /// Decode, snapshot validation and release share one worker. Cancelling its
    /// parent reaches the per-frame checks before the hold can delay a rewrite.
    static func prepare(segment: Int64, start: Int64, end: Int64,
                        onDecodeFrame: (() -> Void)? = nil,
                        lease: (Int64) async throws -> AudioLease) async throws -> PreparedAudio {
        let hold = try await lease(segment)
        let decode = Task.detached(priority: .userInitiated) {
            defer { hold.release() }
            try Task.checkCancellation()
            guard FileManager.default.fileExists(atPath: hold.url.path) else { throw PlaybackAudioError.missing }
            let samples = try Self.samples(url: hold.url,start: start,end: end,forgotten: hold.forgotten,onDecodeFrame: onDecodeFrame)
            try Task.checkCancellation()
            try hold.validate()
            return samples
        }
        let samples = try await cancellableValue(decode)
        try Task.checkCancellation()
        return PreparedAudio(samples: samples,validate: {
            try await Self.cancellableValue(Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                try hold.validate()
            })
        })
    }
    func play(_ chunk: TranscriptChunk, offset: TimeInterval = 0, rate: Float = 1) async throws {
        try await play(segment: chunk.segmentID,start: Int64((chunk.start * 1000).rounded()),end: Int64((chunk.end * 1000).rounded()),offset: offset,rate: rate)
    }
    /// `gate` is asked once the audio is prepared and validated, just before sound starts; false plays nothing
    /// (P17: a day page's moment proves its citation is still eligible there).
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval = 0, rate: Float = 1,
              gate: (@MainActor () async -> Bool)? = nil) async throws {
        try await play(segment: segment, start: start, end: end, offset: offset, rate: rate, gate: gate, onFinish: nil)
    }
    /// `onFinish` runs on the main actor when the buffer played to its end and this is still the current playback.
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float,
              gate: (@MainActor () async -> Bool)?, onFinish: (@MainActor () -> Void)?) async throws {
        stop()
        // FG1: a Forget in flight refuses a new playback before any work. A cheap early exit only:
        // the late check below, after the last suspension, is the one that holds.
        if gateRefuses { throw CancellationError() }
        let request = generation
        guard offset.isFinite, offset >= 0, offset < Double(end - start) / 1000 else { throw PlaybackAudioError.noAudioAtTime }
        let seekStart = start + Int64((offset * 1000).rounded())
        // Source offsets are wall time. Decode from that wall time: gaps contain no PCM to drop.
        let decoding = Task { try await prepare(segment: segment,start: seekStart,end: end) }
        preparation = decoding
        defer { if request == generation { preparation = nil } }
        let prepared = try await Self.cancellableValue(decoding)
        let decoded = prepared.samples
        try await prepared.validate()
        if let gate, !(await gate()) { throw CancellationError() }
        // FG1 late check. This is the last suspension point in `play`: everything from here to
        // `player.play()` runs in this one main-actor run, so a Forget cannot close the gate (or stop
        // this player) between this check and the sound starting. Keep it that way: no `await` below.
        guard request == generation, !gateRefuses, isActive() else { throw CancellationError() }
        let samples = decoded
        guard !samples.isEmpty else { throw PlaybackAudioError.noAudioAtTime }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { throw TranscriptionError.invalidAudio }
        buffer.frameLength = buffer.frameCapacity
        for i in samples.indices { buffer.floatChannelData![0][i] = Float(samples[i]) / 32768 }
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        pitch.rate = rate
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        soundStarts += 1
        try engine.start()
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                // A stop (also a replay) bumped the generation; a pause keeps it and does not complete the buffer.
                guard let self, self.generation == request else { return }
                onFinish?()
            }
        }
        player.play()
        lastStartedAtMilliseconds = seekStart
    }
    /// Uses the same relocatable path resolution and tolerant decoding as transcription.
    nonisolated static func samples(for chunk: TranscriptChunk, root: URL) throws -> [Int16] {
        try samples(url: TranscriptRepository.audioURL(path: chunk.audioPath,root: root),
                    start: Int64((chunk.start * 1000).rounded()),end: Int64((chunk.end * 1000).rounded()),forgotten: [])
    }
    nonisolated static func samples(url: URL, start: Int64, end: Int64, forgotten: [ForgottenRange], onDecodeFrame: (() -> Void)? = nil) throws -> [Int16] {
        guard start >= 0,end > start else { throw TranscriptionError.invalidAudio }
        let reader = try SegmentAudioReader(url: url)
        var samples: [Int16] = []
        while let frame = try reader.next() {
            try Task.checkCancellation()
            onDecodeFrame?()
            try Task.checkCancellation()
            let wall = Int64(clamping: frame.wallMilliseconds)
            if wall >= end { break }
            guard wall + 20 > start else { continue }
            let low = max(0,Int(start - wall) * 16)
            let high = min(320,Int(end - wall) * 16)
            if low < high {
                samples.append(contentsOf: (low..<high).map { index in
                    forgotten.contains { $0.contains(frame.wallMilliseconds + UInt64(index / 16)) } ? 0 : frame.samples[index]
                })
            }
            if wall + 20 >= end { break }
        }
        return samples
    }
}

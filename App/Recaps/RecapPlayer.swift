import SwiftUI

@MainActor
protocol RecapAudioPlayback: AnyObject {
    func stop()
    func play(_ chunk: TranscriptChunk, offset: TimeInterval, rate: Float) async throws
}
extension TranscriptPlayback: RecapAudioPlayback {}

/// Separate from scroll/mark focus: a search open never carries this request.
struct RecapPlayRequest: Equatable {
    let id = UUID()
    let offset: TimeInterval
}

/// One transport for both the memory preview and the existing stored-audio player.
@MainActor
final class RecapPlayer: ObservableObject {
    @Published var elapsed: TimeInterval = 0
    @Published var isPlaying = false
    @Published var speed: Double = 1
    @Published var error: String?
    private var conversation: RecapConversation
    private let playback: (any RecapAudioPlayback)?
    private var clock: Task<Void, Never>?
    private var audioJob: Task<Void, Never>?
    private var activeChunk: Int64?
    private var generation = 0
    private var lastTick = Date()
    /// True from the moment sound is asked for until it starts (an older recording may first come back from the server).
    @Published private(set) var loading = false
    private var playedRequest: UUID?
    init(conversation: RecapConversation, playback: (any RecapAudioPlayback)?) {
        self.conversation = conversation; self.playback = playback
    }
    /// Home refreshes an open recap in place under the same id (an ongoing talk gains lines, Select Lines
    /// removes some), so taps and the clock must follow the current lines and length, not the first ones.
    func update(_ conversation: RecapConversation) {
        guard conversation != self.conversation else { return }
        let moved = conversation.startMilliseconds != self.conversation.startMilliseconds
        let lostLine = activeChunk.map { id in !conversation.lines.contains { $0.id == id } } ?? false
        self.conversation = conversation
        // Offsets count from the start, so a new start or a removed playing line can't keep playing.
        if moved || lostLine || elapsed > conversation.length {
            pause(); elapsed = min(elapsed, conversation.length)
        }
    }
    var currentLine: Int64? {
        guard isPlaying else { return nil }
        let wall = conversation.start.timeIntervalSince1970 + elapsed
        return conversation.lines.first { $0.start <= wall && $0.end > wall }?.id
    }
    var pausedLine: Int64? {
        guard hasPlayed, !isPlaying, elapsed < conversation.length else { return nil }
        let wall = conversation.start.timeIntervalSince1970 + elapsed
        return conversation.lines.first { $0.start <= wall && $0.end > wall }?.id
    }
    func tap(_ line: TranscriptChunk) {
        if currentLine == line.id || (hasPlayed && pausedLine == line.id) { toggle() }
        else { play(from: line.start - conversation.start.timeIntervalSince1970) }
    }
    private var hasPlayed = false
    func toggle() { isPlaying ? pause() : resume() }
    func play(from offset: TimeInterval) {
        seek(offset)
        if !isPlaying { toggle() }
    }
    /// Retain the request through an inactive cold launch; consume it once, only when the scene is active.
    @discardableResult func playOnOpen(_ request: RecapPlayRequest?, isActive: Bool) -> Bool {
        guard isActive, let request, playedRequest != request.id else { return false }
        playedRequest = request.id
        play(from: request.offset)
        return true
    }
    func pause() {
        isPlaying = false; generation += 1; clock?.cancel(); audioJob?.cancel(); playback?.stop(); activeChunk = nil; loading = false
    }
    func seek(_ value: TimeInterval) {
        let resumeAfter = isPlaying; pause(); elapsed = min(max(0, value), conversation.length)
        if resumeAfter, elapsed < conversation.length { resume() }
    }
    func cycleSpeed() {
        setSpeed(speed == 1 ? 1.5 : speed == 1.5 ? 2 : 1)
    }
    func setSpeed(_ value: Double) {
        let resumeAfter = isPlaying; pause(); speed = value
        if resumeAfter { resume() }
    }
    private func resume() {
        guard conversation.length > 0 else { return }
        if elapsed >= conversation.length { elapsed = 0 }
        error = nil; isPlaying = true; hasPlayed = true; lastTick = .now
        syncAudio()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.isPlaying else { return }
                let now = Date(); self.advance(seconds: now.timeIntervalSince(self.lastTick)); self.lastTick = now
                if self.elapsed >= self.conversation.length { self.pause(); return }
                self.syncAudio()
            }
        }
    }
    func advance(seconds: TimeInterval) {
        guard isPlaying, !loading else { return }
        elapsed = min(conversation.length, elapsed + max(0, seconds) * speed)
    }
    private func syncAudio() {
        guard let playback else { return }
        let wall = conversation.start.timeIntervalSince1970 + elapsed
        let chunk = conversation.lines.first { $0.start <= wall && $0.end > wall }
        guard chunk?.id != activeChunk else { return }
        audioJob?.cancel(); playback.stop(); activeChunk = chunk?.id
        loading = false
        guard let chunk else { return }
        generation += 1; let request = generation; let offset = wall - chunk.start; let rate = Float(speed)
        loading = true
        audioJob = Task { [weak self] in
            do {
                try await playback.play(chunk, offset: offset, rate: rate)
                guard let self, self.generation == request else { return }
                self.loading = false; self.lastTick = .now
            }
            catch is CancellationError {
                guard let self, self.generation == request else { return }
                self.pause(); self.error = "Playback stopped. Try again."
            }
            catch {
                guard let self, self.generation == request else { return }
                self.pause(); self.error = error.localizedDescription
            }
        }
    }
}

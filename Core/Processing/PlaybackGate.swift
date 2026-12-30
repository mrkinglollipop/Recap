import Foundation

/// A player the gate can stop. `TranscriptPlayback` (App) is the one production player; Core
/// names only this, so the gate does not depend on the audio engine.
@MainActor
protocol GatedPlayback: AnyObject {
    /// Stops at once (no suspension) and hands back a wait for the cancelled decoder, if any, to let go.
    func stopForGate() -> @MainActor () async -> Void
}

/// FG1 (R22, R142): one process-wide gate that a Forget closes for its whole critical section, so
/// no playback can start between Forget's playback stop and its commit, or between the commit and
/// the moment Forget's stop after the commit has run.
///
/// - Closed while at least one Forget is in flight (a count, not a Bool, so two engines nest).
/// - `close()` counts first, then stops every registered player and waits for each decoder to let go.
/// - Every player registers itself at init (weakly) and asks `isClosed` before sound starts.
@MainActor
final class PlaybackGate {
    static let shared = PlaybackGate()

    private struct Entry { weak var player: (any GatedPlayback)? }
    private var entries: [Entry] = []
    /// Forgets in flight.
    private(set) var closures = 0

    init() {}

    var isClosed: Bool { closures > 0 }

    /// Called by each player at init. Weak: the gate never keeps a player alive.
    func register(_ player: any GatedPlayback) {
        entries.removeAll { $0.player == nil }
        guard !entries.contains(where: { $0.player === player }) else { return }
        entries.append(Entry(player: player))
    }
    func isRegistered(_ player: any GatedPlayback) -> Bool { entries.contains { $0.player === player } }
    var players: [any GatedPlayback] { entries.compactMap(\.player) }

    /// Closes the gate (the count goes up before any suspension), then stops every registered player.
    func close() async {
        closures += 1
        await stopAll()
    }
    /// Stops every registered player once and waits for each to let go of its audio. Two phases (fix 1):
    /// every player is stopped in this one main-actor run before any decoder is awaited, so no player
    /// keeps sounding while another's blocked decoder unwinds.
    func stopAll() async {
        let waits = players.map { $0.stopForGate() }
        for wait in waits { await wait() }
    }
    /// Forget's way out (FG1): stops every registered player once more (a start that slipped past the
    /// checks), then opens. The gate stays closed until the last player has let go.
    func stopAllAndOpen() async {
        await stopAll()
        open()
    }
    /// One Forget leaves; the gate opens when none is left. Never below zero.
    func open() {
        closures = max(0, closures - 1)
    }
}

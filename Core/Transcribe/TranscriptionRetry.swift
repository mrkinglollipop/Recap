import Foundation
import GRDB

/// Durable per-segment, per-engine retry budget. Stored with local worker settings so it
/// survives a relaunch without changing the transcript or its checkpoint identity.
/// Automatic work retries after 15 min, 1 h, then every 6 h, or right away when the app opens or the
/// network returns. Only a result refused three times for the same audio stops: each refusal drops
/// the checkpoint and re-buys the whole segment, which is repeated identical paid work.
enum TranscriptionRetry {
    static let stoppedMessage = "Couldn't finish. Tap to retry"
    static let prefix = "cost1.transcription.budget."
    static let refusalLimit = 3
    struct State: Codable {
        var attempts = 0
        var lastAt: Int64 = 0
        /// Set before inference; cleared once output has a durable checkpoint. Informational:
        /// a retry resumes from the last checkpoint, so it never starts the segment over.
        var unsafe = false
        /// Failed attempts (any cause) and refused results. Optional so older rows decode.
        var failures: Int? = nil
        var refusals: Int? = nil
        var stopped: Bool { (refusals ?? 0) >= TranscriptionRetry.refusalLimit }
        /// "Extraction waits until the upgrade has finished or failed twice" (ConversationRules):
        /// a failing segment keeps retrying but no longer holds its conversation's recap.
        var releasesHold: Bool { stopped || (failures ?? 0) >= 2 }
        var delay: Int64 { [0, 900_000, 3_600_000, 21_600_000][min(attempts, 3)] }
        func wait(at now: Int64) -> Int64 {
            attempts == 0 || lastAt < TranscriptionRetry.wokeAt ? 0 : max(0, lastAt + delay - now)
        }
    }
    static func key(segment: Int64, engine: String) -> String { prefix + String(segment) + "." + engine }
    static func read(_ db: Database, segment: Int64, engine: String) throws -> State? {
        guard let value = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [key(segment: segment, engine: engine)]) else { return nil }
        return try JSONDecoder().decode(State.self, from: Data(value.utf8))
    }
    static func write(_ db: Database, segment: Int64, engine: String, state: State) throws {
        let value = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [key(segment: segment, engine: engine), value])
    }
    /// The segment IDs a Retry tap resets: the stopped draft spans when the page shows the
    /// draft notice, otherwise the stopped segments in transcription progress (imported
    /// recordings never have draft spans).
    static func stoppedSegmentIDs(for conversation: RecapConversation, progress: [SegmentTranscriptionProgress]) -> Set<Int64> {
        guard conversation.draftSpans.isEmpty else { return Set(conversation.stoppedDraftSpans.map(\.segmentID)) }
        return progress.stoppedSegmentIDs(for: conversation)
    }
    static func reset(_ db: Database, segment: Int64) throws {
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1') ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: ["cost1.transcription.reset." + String(segment)])
        try db.execute(sql: "DELETE FROM setting WHERE substr(key,1,?)=?", arguments: [(prefix + String(segment) + ".").count, prefix + String(segment) + "."])
    }
    @TaskLocal static var isRetry = false

    /// App launch, foreground and network return: an attempt that failed before this moment
    /// retries now instead of waiting out its backoff. Process memory only; 0 until woken.
    private static let wakeLock = NSLock()
    private static var wokeAtValue: Int64 = 0
    static var wokeAt: Int64 { wakeLock.lock(); defer { wakeLock.unlock() }; return wokeAtValue }
    static func wake(at now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        wakeLock.lock(); wokeAtValue = max(wokeAtValue, now); wakeLock.unlock()
    }
    /// Tests only: forget the last wake.
    static func resetWake() { wakeLock.lock(); wokeAtValue = 0; wakeLock.unlock() }
}

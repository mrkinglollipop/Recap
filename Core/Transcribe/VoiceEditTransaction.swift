import Foundation
import GRDB
import os

/// One voice edit (tag, confirm, correct, Forget, Undo) in one ordinary live write transaction.
///
/// VT1: DB1 used to plan an edit on a private database copy (`sqlite3_backup`) and replay it live. While
/// recording, intervening diarization writes could invalidate the plan and force repeated copies and library
/// rematches. One live write, like DB1's fallback, avoids the extra disk space and work; a kill leaves all
/// of it or none. The callers already run it off the main actor (`RecapSpeakers.background`, Ask's
/// detached Apply and Undo).
enum VoiceEditTransaction {
    /// Test and diagnostics instrumentation: how long the live write held the connection.
    struct Timing { let write: TimeInterval }
    static func run<T>(database: RecapDatabase, timing: ((Timing) -> Void)? = nil, _ edit: (Database) throws -> T) throws -> T {
        var held: TimeInterval = 0
        let result = try database.queue.write { db -> T in
            let start = CFAbsoluteTimeGetCurrent()
            defer { held = CFAbsoluteTimeGetCurrent() - start }
            let previous = SpeakerMatchCache.current
            SpeakerMatchCache.current = SpeakerMatchCache()
            defer { SpeakerMatchCache.current = previous }
            return try edit(db)
        }
        timing?(.init(write: held))
        if held >= 2 { log.notice("voice edit held the database \(held, format: .fixed(precision: 1), privacy: .public) s") }
        return result
    }
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Voice")
}

extension SpeakerStore {
    func editingVoice<T>(_ edit: (Database) throws -> T) throws -> T {
        try VoiceEditTransaction.run(database: database, edit)
    }
}

/// A retry retains the exact result of each unchanged batch/profile/rejection input. The
/// cache is scoped to one edit and the snapshot's database thread, never shared by callers.
final class SpeakerMatchCache {
    struct Entry {
        let turns: [SpeakerStore.Turn]
        let profiles: [SpeakerStore.Profile]
        let rejected: Set<Int64>
        let threshold: Float
        let margin: Float
        /// PPL3: each turn is matched on its own; a turn missing here is unmatched.
        let assignments: [Int64: Assignment]
    }
    struct Assignment { let person: Int64?; let suppressed: Int64?; let confidence: Double }
    var groups: [SpeakerStore.Turn.Key: Entry] = [:]
    static var current: SpeakerMatchCache? {
        get { Thread.current.threadDictionary["recap.db1.match"] as? SpeakerMatchCache }
        set { Thread.current.threadDictionary["recap.db1.match"] = newValue }
    }
}

import Foundation
import GRDB

/// SPK3: a pendant conversation's first recap waits briefly for the phone to work out who spoke.
///
/// Diarization and voice matching run on the phone after transcription. Without the hold, the first recap
/// can be requested before voices are labeled, naming no speakers even if the phone knows their voices.
///
/// The hold applies only where a wait can help: a first write (`new`, `late_audio`, `combined`)
/// of a pendant conversation whose request is not built yet, on a phone where diarization is
/// working (it made progress in the last day). It ends when every transcribed stretch of the
/// conversation's audio is diarized (or failed on its own audio three times), so a recap is never
/// lost to a stalled pass.
///
/// SPK4: a recap waits at most 2 hours from job creation; once the audio file is free it waits up
/// to 30 minutes more, `min(cap, ready+limit)`. The job is queued when the conversation closes or
/// late audio is added, after transcription and in the same transaction. While a still-open
/// conversation shares an audio file with it, the diarization pass cannot reach that file
/// (`SpeakerDiarizationPass.pending`).
enum SpeakerHold {
    /// The longest a first recap waits for speaker labels once labelling can run: 30 minutes,
    /// subject to the 2-hour `cap`.
    static let limit: Int64 = 30 * 60_000
    /// SPK4: the two-hour maximum a first recap waits at all, from the job's creation.
    static let cap: Int64 = 2 * 60 * 60_000
    /// How often a held job is looked at again while the app runs.
    static let recheck: Int64 = 2 * 60_000
    /// Diarization counts as working on this phone when it advanced within this window.
    static let activeWindow: Int64 = 24 * 60 * 60_000

    static let reasons: Set<String> = ["new", "late_audio", "combined"]

    /// SPK5: a first recap that replaces another over the same audio takes over that one's hold. Without this,
    /// parts split by the recap AI would each start a fresh hold. The hold counts from the earliest first-recap
    /// job, created at most `lookback` before the new job, whose queued span contains the new job's span.
    /// Plain overlap does not count: late audio extends a conversation and needs a fresh chance to be labelled.
    static let lookback: Int64 = 6 * 60 * 60_000
    /// The first-recap jobs containing `j`'s queued span (SQL over a `job` row aliased `j`), `j` included.
    /// These immutable spans matter when a split retains and shortens the original conversation row.
    private static func containing(_ j: String) -> String {
        """
        FROM job o JOIN speaker_hold_job_span os ON os.job_id=o.id
          JOIN speaker_hold_job_span js ON js.job_id=\(j).id
          WHERE o.kind='extract' AND o.reason IN ('new','late_audio','combined')
            AND o.created_at<=\(j).created_at AND o.created_at>=\(j).created_at-\(lookback)
            AND js.start_time>=os.start_time AND js.end_time<=os.end_time
        """
    }
    /// When the hold of `j` started: its own creation or that of the first recap it took over.
    static func originSQL(_ j: String) -> String {
        "COALESCE((SELECT MIN(o.created_at) \(containing(j))),\(j).created_at)"
    }
    static func origin(_ db: Database, job: ProcessingQueue.Job) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT \(originSQL("j")) FROM job j WHERE j.id=?", arguments: [job.id]) ?? job.createdAt
    }
    /// Where a conversation's speaker labels stand.
    enum Labels: Equatable {
        /// Nothing to wait for: no pendant audio, diarization not working on this phone, or every
        /// transcribed stretch diarized or failed on its own audio.
        case done
        /// The pass cannot reach the rest yet: an open conversation shares its audio file.
        case blocked
        /// The pass can label the rest now.
        case labelling
    }

    /// The time to look at the job again when it must wait now; nil when it may be sent.
    ///
    /// `speaker_hold` keeps, per held generation, that labelling was blocked (`ready_at` NULL) and
    /// then the first time it was seen able to run. A generation with no row gets that first-seen
    /// time now; repeatedly sharing the file never resets it.
    static func until(_ db: Database, job: ProcessingQueue.Job, now stamp: Int64) throws -> Int64? {
        guard job.kind == "extract", reasons.contains(job.reason), job.requestBody == nil,
              let conversationID = Int64(job.target) else { return nil }
        let cap = try origin(db, job: job) + Self.cap
        let labels: Labels = try stamp < cap ? state(db, conversation: conversationID, now: stamp) : .done
        switch labels {
        case .done:
            try release(db, generation: job.generation)
            return nil
        case .blocked:
            try db.execute(sql: "DELETE FROM speaker_hold WHERE NOT EXISTS(SELECT 1 FROM job j WHERE j.generation=speaker_hold.generation AND j.state='queued')")
            try db.execute(sql: "INSERT INTO speaker_hold(generation,ready_at) VALUES(?,NULL) ON CONFLICT(generation) DO NOTHING",
                           arguments: [job.generation])
            return min(cap, stamp + recheck)
        case .labelling:
            let ready: Int64
            if let row = try Row.fetchOne(db, sql: "SELECT ready_at FROM speaker_hold WHERE generation=?", arguments: [job.generation]) {
                if let seen = row["ready_at"] as Int64? { ready = seen } else {
                    ready = stamp
                    try db.execute(sql: "UPDATE speaker_hold SET ready_at=? WHERE generation=?", arguments: [stamp, job.generation])
                }
            } else {
                ready = stamp
                try db.execute(sql: "INSERT INTO speaker_hold(generation,ready_at) VALUES(?,?)", arguments: [job.generation, stamp])
            }
            let deadline = min(cap, ready + limit)
            guard stamp < deadline else {
                try release(db, generation: job.generation)
                return nil
            }
            return min(deadline, stamp + recheck)
        }
    }

    private static func release(_ db: Database, generation: String) throws {
        try db.execute(sql: "DELETE FROM speaker_hold WHERE generation=?", arguments: [generation])
    }

    /// The earliest future limit of a held first recap: when a background refresh must run so
    /// the recap goes out even if the app is never opened. Nil when nothing is held.
    static func nextDeadline(_ db: Database, now stamp: Int64) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT MIN(deadline) FROM (
              SELECT CASE WHEN h.generation IS NULL THEN MIN(?+?,\(originSQL("j"))+?)
                          WHEN h.ready_at IS NULL THEN \(originSQL("j"))+?
                          ELSE MIN(h.ready_at+?,\(originSQL("j"))+?) END AS deadline
              FROM job j LEFT JOIN speaker_hold h ON h.generation=j.generation
              WHERE j.kind='extract' AND j.state='queued' AND j.desired=1 AND j.request_body IS NULL
                AND j.reason IN ('new','late_audio','combined') AND j.next_attempt_at>?)
            WHERE deadline>?
            """, arguments: [stamp, limit, cap, cap, limit, cap, stamp, stamp])
    }

    /// SPK5: queued first recaps the hold applies to, with their conversation, never sent or built.
    private static func held(_ db: Database) throws -> [(generation: String, conversation: Int64, attempts: Int, next: Int64)] {
        try Row.fetchAll(db, sql: """
            SELECT generation,MIN(target) AS target,MAX(attempts) AS attempts,MIN(next_attempt_at) AS next FROM job
            WHERE kind='extract' AND state='queued' AND desired=1 AND request_body IS NULL
              AND reason IN ('new','late_audio','combined') AND target<>'' AND target NOT GLOB '*[^0-9]*'
            GROUP BY generation
            """).map { ($0["generation"], Int64($0["target"] as String) ?? 0, $0["attempts"], $0["next"]) }
    }

    /// SPK5: true when a held first recap waits for audio the diarization pass can label now. The app then runs one
    /// diarization pass right after the drain that closed it, in the same background time.
    static func labellingDue(_ db: Database, now stamp: Int64) throws -> Bool {
        try held(db).contains { try state(db, conversation: $0.conversation, now: stamp) == .labelling }
    }

    /// SPK5: after a diarization pass, a held first recap whose labels are now done is due at once, instead of at its
    /// next look (off screen that look is the refresh at its limit, up to 30 minutes away). Only a generation never attempted
    /// is moved: a retry keeps its backoff. Returns how many generations became due.
    @discardableResult
    static func wake(_ db: Database, now stamp: Int64) throws -> Int {
        var woken = 0
        for job in try held(db) where job.attempts == 0 && job.next > stamp {
            guard try state(db, conversation: job.conversation, now: stamp) == .done else { continue }
            try db.execute(sql: "UPDATE job SET next_attempt_at=?,updated_at=? WHERE generation=? AND state='queued'",
                           arguments: [stamp, stamp, job.generation])
            woken += 1
        }
        return woken
    }

    /// SPK5: what the app runs after each transcription pass, in the pass's own (background) time. The pass diarized
    /// before its conversations closed, so first `drain` closes them; then, only when a held first recap waits for
    /// audio that can be labelled now, one diarization pass (`diarize`, false when it did not run), then independently
    /// wakes and `send`s any recap whose labels are done. Returns true when the diarization pass ran.
    @discardableResult
    static func labelAfterClose(database: RecapDatabase, now: @escaping () -> Int64, drain: @MainActor () async -> Void,
                                diarize: () async throws -> Bool, send: @MainActor () -> Void) async -> Bool {
        await drain()
        var ran = false
        if (try? labellingDue(database, now: now())) == true {
            ran = (try? await diarize()) == true
        }
        let woken = (try? wake(database, now: now())) ?? 0
        if woken > 0 { await send() }
        return ran
    }
    // Synchronous on purpose: called from an async context, where GRDB's async overloads would be chosen.
    private static func labellingDue(_ database: RecapDatabase, now stamp: Int64) throws -> Bool {
        try database.queue.read { try labellingDue($0, now: stamp) }
    }
    private static func wake(_ database: RecapDatabase, now stamp: Int64) throws -> Int {
        try database.queue.write { try wake($0, now: stamp) }
    }

    /// VF1: true while the phone has not worked out who spoke in this conversation (`state` is not done), with no cap:
    /// the person glyph shows (`VoiceFill.status`) and profile learning waits (`ProfileLearning.enqueue`).
    static func waiting(_ db: Database, conversation id: Int64, now stamp: Int64) throws -> Bool {
        try state(db, conversation: id, now: stamp) != .done
    }

    /// Where the speaker labels of a pendant conversation stand (`Labels`).
    static func state(_ db: Database, conversation id: Int64, now stamp: Int64) throws -> Labels {
        guard let conv = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [id]),
              (conv["import_id"] as Int64?) == nil else { return .done }
        let start: Int64 = conv["start_time"], end: Int64 = conv["end_time"]
        // A phone whose diarization never runs (models missing, turned off) is not held.
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM diarization_progress d JOIN transcription_progress p ON p.segment_id=d.segment_id
              WHERE d.through_ms>0 AND d.through_ms>=?)
            """, arguments: [min(start, stamp) - activeWindow]) == true else { return .done }
        // Pendant audio of the conversation, transcribed and not yet diarized nor failed on its own audio. Cloud stage 1:
        // only audio the diarization pass will label; in Server only the voices of the server's text wait for the server
        // (`ServerProcessingSchema.diarizationCondition`), so a recap does not wait its whole limit for labels that never come.
        let server = try ServerProcessingSchema.diarizationCondition(db, segment: "s.id")
        let remaining = """
            FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
              LEFT JOIN diarization_progress d ON d.segment_id=s.id
              WHERE s.import_id IS NULL AND s.audio_path IS NOT NULL AND p.consumed_through_ms IS NOT NULL AND \(server)
                AND s.start_time*1000<? AND p.consumed_through_ms>?
                AND COALESCE(d.failures,0)<3
                AND COALESCE(d.pass_failures,0)<5
                AND COALESCE(d.through_ms,0)<MIN(?,p.consumed_through_ms)
            """
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 \(remaining))", arguments: [end, start, end]) == true else { return .done }
        // The pass leaves a file alone while any open pendant conversation overlaps it (`SpeakerDiarizationPass.pending`).
        let blocked = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 \(remaining)
                AND EXISTS(SELECT 1 FROM conversation c WHERE c.import_id IS NULL AND c.state='open'
                  AND c.start_time<p.consumed_through_ms AND c.end_time>s.start_time*1000))
            """, arguments: [end, start, end]) == true
        return blocked ? .blocked : .labelling
    }
}

import Foundation
import GRDB

/// LCL2: why a Cloud draft batch was written on this iPhone instead. `offline`: the network was
/// missing or Cloud could not be reached. `refused`: Cloud answered and failed, or is in its retry
/// delay after failing (LCL1). Nil for a batch Cloud wrote or an engine the owner chose.
enum CloudFallbackCause: String, Sendable { case offline, refused }

/// LCL2: audio Cloud could not be reached for keeps its on-phone transcript,
/// so nothing waits, and goes to Cloud once Cloud can be reached again; the Cloud transcript then
/// replaces it. A refusal (LCL1) and the owner's own on-phone choice are never sent again.
///
/// One row per recording segment, phone-local bookkeeping like `transcription_upgrade_request`
/// (never mirrored or snapshotted; it cascades with its segment). While a row is `waiting` the
/// segment's run keeps `wants_rank` at the Cloud rank, so the upgrade queue, SET1's close hold and
/// Home progress all see one pending pass. Every other state is final and lowers `wants_rank` to
/// the engine that wrote the run, so nothing waits for a pass that will not run.
enum OfflineCloudRetry {
    enum State: String {
        case waiting, replaced, refused, edited, expired
        case gaveUp = "gave_up"
    }
    /// Only audio recorded in the last three days is sent (from the segment's start).
    static let maxAgeMilliseconds: Int64 = 3 * 24 * 60 * 60 * 1_000
    /// Automatic sends of one segment, across launches. A passing failure (a timeout, a file or
    /// database error) counts one; a Cloud refusal ends the retry at once; finding no connection
    /// again counts none. Spacing is `TranscriptionRetry`'s backoff, and the age limit ends it.
    static let maxAttempts = 3
    static let logKind = "transcription_cloud_retry"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE cloud_offline_retry (
              segment_id INTEGER PRIMARY KEY REFERENCES segment(id) ON DELETE CASCADE,
              state TEXT NOT NULL DEFAULT 'waiting'
                CHECK(state IN ('waiting','replaced','refused','edited','expired','gave_up')),
              attempts INTEGER NOT NULL DEFAULT 0,
              deferred TEXT,                       -- why the last pass did not send it; NULL once sent
              first_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            """)
    }

    // MARK: Draft side (in the draft batch's commit transaction)

    /// Records one draft batch's fallback. A refusal anywhere in a segment wins over offline audio
    /// in it: replacement is per segment, and refused audio is never bought again automatically.
    static func record(_ db: Database, segment: Int64, cause: CloudFallbackCause?, now: Int64) throws {
        let before = try state(db, segment: segment)
        guard before != nil || cause != nil else { return }
        switch cause {
        case .offline?:
            guard before == nil else { break }
            try db.execute(sql: "INSERT INTO cloud_offline_retry(segment_id,state,first_at,updated_at) VALUES(?,'waiting',?,?)",
                           arguments: [segment, now, now])
            try log(db, segment: segment, state: .waiting, attempts: 0, now: now)
        case .refused?:
            if before == nil {
                try db.execute(sql: "INSERT INTO cloud_offline_retry(segment_id,state,first_at,updated_at) VALUES(?,'refused',?,?)",
                               arguments: [segment, now, now])
            } else if before == .waiting {
                try finish(db, segment: segment, as: .refused, now: now, reason: "draft_refused")
            }
        case nil: break
        }
        // A later offline batch raises the run's wants again; a finished retry keeps it down.
        try lowerWanted(db, segment: segment)
    }

    // MARK: Upgrade side

    static func state(_ db: Database, segment: Int64) throws -> State? {
        try String.fetchOne(db, sql: "SELECT state FROM cloud_offline_retry WHERE segment_id=?", arguments: [segment]).flatMap { State(rawValue: $0) }
    }
    static func waitingSegments(_ db: Database) throws -> Set<Int64> {
        try Set(Int64.fetchAll(db, sql: "SELECT segment_id FROM cloud_offline_retry WHERE state='waiting'"))
    }

    /// Ends the retries that may not run any more: audio older than the age limit or no longer on
    /// this iPhone, or a transcript the owner edited by hand. Used-up attempts are not ended here:
    /// `begin()` counts an attempt before its send starts, so a progress read during the last send
    /// would end a retry still in flight (its cancel could not refund it, and its swap could not
    /// mark it replaced). `failed()` ends it after the last send, and `begin()` before another one,
    /// which covers a send cut short by a kill.
    static func sweep(_ db: Database, now: Int64, audioExists: (String) -> Bool) throws {
        for ending in try endings(db, now: now, audioExists: audioExists) {
            try finish(db, segment: ending.segment, as: ending.state, now: now, reason: ending.reason)
        }
    }

    /// The same expiry and owner-edit checks as the sweep, without writing from progress.
    static func endings(_ db: Database, now: Int64, audioExists: (String) -> Bool)
        throws -> [(segment: Int64, state: State, reason: String?)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.segment_id,s.id AS present,s.start_time,s.audio_path,
              EXISTS(SELECT 1 FROM transcript_chunk t WHERE t.segment_id=m.segment_id AND t.owner_edited=1) AS edited
            FROM cloud_offline_retry m LEFT JOIN segment s ON s.id=m.segment_id WHERE m.state='waiting'
            """)
        return rows.compactMap { row in
            let segment: Int64 = row["segment_id"]
            let start: Double? = row["start_time"], path: String? = row["audio_path"]
            if (row["present"] as Int64?) == nil || start.map({ Int64(($0 * 1000).rounded()) < now - maxAgeMilliseconds }) ?? true {
                return (segment, .expired, "too_old")
            }
            if path.map(audioExists) != true { return (segment, .expired, "audio_gone") }
            if row["edited"] as Bool { return (segment, .edited, nil) }
            return nil
        }
    }

    /// Why a conversation holding this segment's time stops an automatic send now (nil: none).
    /// The send replaces the transcript, and the builder then queues a recap only for a closed
    /// conversation with no recap. So it waits while a recap request is queued or out, and while a
    /// closed conversation's first recap was asked for but not written; a written recap stays and
    /// is offered for Update (late transcript). An open conversation's close waits for this pass
    /// (SET1), so its recap is written once, from the Cloud transcript.
    static func recapDeferral(_ db: Database, segment: Int64) throws -> String? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.state,
              EXISTS(SELECT 1 FROM summary m WHERE m.scope='conversation' AND m.scope_key=CAST(c.id AS TEXT)) AS recap,
              EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(c.id AS TEXT)
                       AND j.state IN ('held','queued','sending','batched','received')) AS live,
              EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(c.id AS TEXT)) AS asked
            FROM segment s JOIN conversation c ON c.import_id IS NULL AND c.state!='merged'
              AND c.start_time<=CAST(round(COALESCE(s.end_time,s.start_time)*1000) AS INTEGER)
              AND c.end_time>=CAST(round(s.start_time*1000) AS INTEGER)
            WHERE s.id=?
            """, arguments: [segment])
        if rows.contains(where: { $0["live"] as Bool }) { return "recap_running" }
        if rows.contains(where: { ($0["state"] as String) == "closed" && !($0["recap"] as Bool) && ($0["asked"] as Bool) }) {
            return "first_recap_pending"
        }
        return nil
    }

    /// Right before an automatic send: counts the attempt durably (a kill still counts it), or
    /// returns nil and leaves it for a later pass. Logs a deferral only when its reason changes.
    static func begin(_ db: Database, segment: Int64, now: Int64) throws -> Int? {
        guard let row = try Row.fetchOne(db, sql: "SELECT attempts,deferred FROM cloud_offline_retry WHERE segment_id=? AND state='waiting'", arguments: [segment]) else { return nil }
        let attempts: Int = row["attempts"]
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM transcript_chunk WHERE segment_id=? AND owner_edited=1)", arguments: [segment]) == true {
            try finish(db, segment: segment, as: .edited, now: now)
            return nil
        }
        guard attempts < maxAttempts else {
            try finish(db, segment: segment, as: .gaveUp, now: now)
            return nil
        }
        if let reason = try recapDeferral(db, segment: segment) {
            if (row["deferred"] as String?) != reason {
                try db.execute(sql: "UPDATE cloud_offline_retry SET deferred=?,updated_at=? WHERE segment_id=?", arguments: [reason, now, segment])
                try log(db, segment: segment, state: .waiting, attempts: attempts, now: now, reason: reason)
            }
            return nil
        }
        try db.execute(sql: "UPDATE cloud_offline_retry SET attempts=attempts+1,deferred=NULL,updated_at=? WHERE segment_id=?", arguments: [now, segment])
        try log(db, segment: segment, state: .waiting, attempts: attempts + 1, now: now, reason: "sending")
        return attempts + 1
    }

    /// True while a waiting segment's send is put off for a recap. SET1's close hold then lets its
    /// open conversations close: the hold must not wait on a recap that waits on that close.
    static func heldBack(_ db: Database, segment: Int64) throws -> Bool {
        guard try state(db, segment: segment) == .waiting else { return false }
        return try recapDeferral(db, segment: segment) != nil
    }

    /// A stop (app backgrounded, setting changed) is not a failed attempt.
    static func cancelled(_ db: Database, segment: Int64, now: Int64) throws {
        try db.execute(sql: "UPDATE cloud_offline_retry SET attempts=MAX(0,attempts-1),updated_at=? WHERE segment_id=? AND state='waiting'", arguments: [now, segment])
    }

    /// In the swap's transaction, so the builder that drains this replacement sees it.
    static func replaced(_ db: Database, segment: Int64, now: Int64) throws {
        try finish(db, segment: segment, as: .replaced, now: now)
    }

    /// An automatic send failed. A Cloud refusal or a refused result ends the retry (LCL1); an
    /// owner edit during the send ends it too. Anything else waits for the backoff, up to the cap.
    static func failed(_ db: Database, segment: Int64, error: Error, now: Int64) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT attempts FROM cloud_offline_retry WHERE segment_id=? AND state='waiting'", arguments: [segment]) else { return }
        let attempts: Int = row["attempts"]
        let write = error as? TranscriptRepository.WriteError
        if write == .ownerEdited {
            try finish(db, segment: segment, as: .edited, now: now)
        } else if write == .recapInFlight || CloudFailureKind.from(error) == .noConnection {
            // A recap asked for during the send (its result is kept), or still no way to reach Cloud:
            // not a used attempt. The age limit and the retry backoff still bound these.
            try cancelled(db, segment: segment, now: now)
            try log(db, segment: segment, state: .waiting, attempts: max(0, attempts - 1), now: now,
                    reason: write == .recapInFlight ? "recap_running" : "no_connection")
        } else if isRefusal(error) {
            try finish(db, segment: segment, as: .refused, now: now, reason: "cloud_refused")
        } else if attempts >= maxAttempts {
            try finish(db, segment: segment, as: .gaveUp, now: now)
        } else {
            try log(db, segment: segment, state: .waiting, attempts: attempts, now: now, reason: "failed")
        }
    }

    /// Cloud answered and said no, or its answer was refused here. Not reaching Cloud is not one.
    static func isRefusal(_ error: Error) -> Bool {
        if error is URLError || CloudFailureKind.from(error) == .noConnection { return false }
        return error is CloudTranscriptionError || error is ProviderError || error is TranscriptRepository.ReplacementError
    }

    // MARK: Helpers

    private static func finish(_ db: Database, segment: Int64, as state: State, now: Int64, reason: String? = nil) throws {
        try db.execute(sql: "UPDATE cloud_offline_retry SET state=?,deferred=NULL,updated_at=? WHERE segment_id=? AND state='waiting'",
                       arguments: [state.rawValue, now, segment])
        guard db.changesCount > 0 else { return }
        let attempts = try Int.fetchOne(db, sql: "SELECT attempts FROM cloud_offline_retry WHERE segment_id=?", arguments: [segment]) ?? 0
        try lowerWanted(db, segment: segment)
        try log(db, segment: segment, state: state, attempts: attempts, now: now, reason: reason)
    }

    /// A finished retry (other than a replacement, whose run is Cloud's) leaves the current run
    /// wanting only the engine that wrote it.
    private static func lowerWanted(_ db: Database, segment: Int64) throws {
        try db.execute(sql: """
            UPDATE transcript_run SET wants_rank=(SELECT e.rank FROM stt_engine e WHERE e.id=transcript_run.engine_id)
            WHERE segment_id=? AND state='current'
              AND wants_rank>(SELECT e.rank FROM stt_engine e WHERE e.id=transcript_run.engine_id)
              AND EXISTS(SELECT 1 FROM cloud_offline_retry m WHERE m.segment_id=? AND m.state IN ('refused','edited','expired','gave_up'))
            """, arguments: [segment, segment])
    }

    /// Counts and status only: never transcript text, times or file names.
    private static func log(_ db: Database, segment: Int64, state: State, attempts: Int, now: Int64, reason: String? = nil) throws {
        let detail = "segment=\(segment) state=\(state.rawValue) attempts=\(attempts)" + (reason.map { " reason=" + $0 } ?? "")
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'active')",
                       arguments: [Double(now) / 1000, logKind, detail])
    }
}

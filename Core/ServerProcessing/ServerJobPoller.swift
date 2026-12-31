import Foundation
import GRDB

/// Follows the account's job events (contract 2.5): `GET /v1/processing/jobs?after=<cursor>` and the job state each
/// event names, applied to the phone's rows. The cursor is the truth; a push only makes the poll come sooner.
final class ServerJobPoller {
    static let pageLimit = 100
    static let maxPages = 20
    let database: RecapDatabase
    private let defaults: UserDefaults
    init(database: RecapDatabase, defaults: UserDefaults) { self.database = database; self.defaults = defaults }

    static func cursorKey(_ account: String) -> String { "serverProcessing.jobCursor." + account }
    private static let hostedPrefix = "hosted:"
    static func hostedCursorAccount(_ destination: HostedAudioStorage.Destination) -> String { hostedPrefix + destination.key }
    /// A Restore rolls `server_processing` back to the snapshot, but this cursor lives outside the database and stays
    /// ahead: the next poll would skip the events of jobs the restored rows still wait on. Reading from the start again
    /// is safe, since an event changes only a row the server still owns for that very job.
    static func forgetCursor(defaults: UserDefaults, account: String) { defaults.removeObject(forKey: cursorKey(account)) }
    static func resetAfterRestore(defaults: UserDefaults, account: String) {
        forgetCursor(defaults: defaults, account: account)
        // The snapshot replaces the whole database, including any hosted processing
        // rows kept after leaving. No device-local hosted cursor belongs to those rows.
        let prefix = cursorKey(hostedPrefix)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
    func cursor(account: String) -> Int64 { (defaults.object(forKey: Self.cursorKey(account)) as? NSNumber)?.int64Value ?? 0 }

    /// Reads every page, applies each job to its row and only then moves the cursor. Ownership changes notify the
    /// phone immediately, before another page can fail and consume the event's cursor.
    func poll(api: ServerProcessingAPI, account: String, mode: ServerProcessingMode, reachability: ServerReachability,
              now: () -> Int64, hosted: HostedAudioStorage.Destination? = nil, onReturned: @Sendable () async -> Void) async throws {
        var cursor = cursor(account: account)
        for _ in 0..<Self.maxPages {
            let after = cursor
            let page = try await reachability.observe(.request, now: now) { try await api.jobs(after: after, limit: Self.pageLimit) }
            let stamp = now()
            let changed = try await database.queue.write { db -> Bool in
                var any = false
                for job in page.jobs {
                    if try Self.apply(db, job: job, mode: mode, now: stamp, hosted: hosted) { any = true }
                }
                return any
            }
            if changed { await onReturned() }
            if let next = page.cursor, next > cursor { cursor = next }
            defaults.set(NSNumber(value: cursor), forKey: Self.cursorKey(account))
            guard page.more == true, page.cursor != nil else { break }
        }
    }

    /// One job's state on its row. Only a row the server still owns, for this very job, changes. True when the segment
    /// is the phone's again.
    static func apply(_ db: Database, job: ServerProcessingWire.Job, mode: ServerProcessingMode, now: Int64,
                      hosted: HostedAudioStorage.Destination? = nil) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT segment_id,state FROM server_processing
            WHERE job_id=? AND hosted_origin IS ? AND hosted_account IS ?
            """, arguments: [job.jobId, hosted?.origin, hosted?.account]),
              let state = ServerProcessingState(rawValue: row["state"]), [.queued, .running, .done].contains(state) else { return false }
        let segment: Int64 = row["segment_id"]
        if hosted != nil {
            if job.state == "retry_wait", let pause = job.hostedPause {
                try db.execute(sql: """
                    UPDATE server_processing SET state='queued',last_error=?,hosted_pause_reset=?,updated_at=? WHERE segment_id=?
                    """, arguments: ["hosted-pause:" + pause.error, pause.resetAtMs, now, segment])
                return false
            }
            if job.error == "audio-too-long" {
                try db.execute(sql: """
                    UPDATE server_processing SET state='queued',last_error='hosted-audio-too-long',
                        hosted_pause_reset=NULL,updated_at=? WHERE segment_id=?
                    """, arguments: [now, segment])
                return false
            }
            try db.execute(sql: "UPDATE server_processing SET hosted_pause_reset=NULL WHERE segment_id=?", arguments: [segment])
        }
        switch job.state {
        case "queued", "running":
            guard state != .done else { return false }
            try db.execute(sql: "UPDATE server_processing SET state=?,lease_expires_at=COALESCE(?,lease_expires_at),last_error=NULL,updated_at=? WHERE segment_id=?",
                           arguments: [job.state, job.leaseExpiresAt, now, segment])
        case "retry_wait":
            // Server only: show a failure unrelated to the audio as waiting on the server. In fallback mode, the engine
            // takes it back by the release path.
            try db.execute(sql: "UPDATE server_processing SET state='queued',last_error='retry_wait',updated_at=? WHERE segment_id=?", arguments: [now, segment])
        case "done":
            let clearPause = hosted == nil ? "" : ",last_error=NULL"
            try db.execute(sql: "UPDATE server_processing SET state='done',updated_at=?\(clearPause) WHERE segment_id=?",
                           arguments: [now, segment])
        case "cancelled" where mode == .serverOnly:
            // Superseded or deleted on the server: upload again (a whole-segment delete answers `segment-deleted`).
            try db.execute(sql: "UPDATE server_processing SET state='waiting',upload_id=NULL,sha256=NULL,job_id=NULL,lease_expires_at=NULL,last_error='cancelled',updated_at=? WHERE segment_id=?",
                           arguments: [now, segment])
        case _ where mode == .serverOnly:
            // Server only never processes on this iPhone, not even audio the server could not read. A `failed` job, an
            // unsolicited release (from an older mirrored mode) or an unknown state leaves the recording held until the
            // owner picks another mode (`ServerProcessingEngine.hold`). Its job id stays so that switch releases it.
            try db.execute(sql: "UPDATE server_processing SET state='queued',lease_expires_at=NULL,last_error=?,updated_at=? WHERE segment_id=?",
                           arguments: [ServerProcessingEngine.heldPrefix + (job.error ?? job.state), now, segment])
        default:
            // `failed` (an audio failure comes back to the phone in the other modes), `released`, `cancelled` in the
            // fallback mode, and any state this app does not know (contract 9: treated as failed). The job is over on
            // the server, so no release is owed: the phone processes the segment.
            try db.execute(sql: "UPDATE server_processing SET state='released',last_error=?,updated_at=? WHERE segment_id=?",
                           arguments: [job.error ?? job.state, now, segment])
            return true
        }
        return false
    }
}

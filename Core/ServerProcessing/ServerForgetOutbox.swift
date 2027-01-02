import Foundation
import GRDB

/// Contract 6.1: every forgotten range reaches the server, retried until the server answers `done` for it. The rows
/// are written by the `forgotten_range` triggers of `srv1-server-processing`; this sends them, 500 at a time.
final class ServerForgetOutbox {
    static let batch = 500
    /// Both endpoints reject a whole batch if even one recording ID is invalid. Keep old,
    /// pathless obligations on disk until they can be repaired, not in a batch they would block.
    static var wireUIDFunction: DatabaseFunction {
        DatabaseFunction("recap_accepts_forget_uid", argumentCount: 1, pure: true) { values in
            guard let uid = String.fromDatabaseValue(values[0]) else { return false }
            if let uuid = UUID(uuidString: uid), uuid.uuidString.lowercased() == uid { return true }
            guard uid.hasPrefix("enrollment:") else { return false }
            let id = uid.dropFirst("enrollment:".count).utf8
            return (1...128).contains(id.count) && id.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }
    }
    let database: RecapDatabase
    init(database: RecapDatabase) { self.database = database }

    struct Recording {
        let id: Int64
        let uid: String
        let start: Int64
        let end: Int64
    }

    /// A recording for which this phone finished transcription. The upload and segment start both
    /// come from the capture header; transcription's sealed cursor covers the recording through
    /// its last frame. A sealed phone recording can still be waiting for its keep-only upload:
    /// a whole forget must fence that upload too, even before it has an ID.
    static func completedRecordings(_ db: Database, touchedBy ranges: [ForgetRange]) throws -> [Recording] {
        var recordings: [Int64: Recording] = [:]
        for range in ranges where recordings[range.segmentID] == nil {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.id,s.uid,CAST(round(s.start_time*1000) AS INTEGER) AS start,p.consumed_through_ms AS end
                FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
                JOIN server_processing sp ON sp.segment_id=s.id
                WHERE s.id=? AND s.import_id IS NULL AND s.kind='audio'
                  AND p.sealed=1 AND p.consumed_through_ms IS NOT NULL
                  AND (sp.state IN ('applied','voices_waiting','kept','keep_only','phone') OR
                       (sp.state='released' AND (sp.upload_id IS NOT NULL
                        OR EXISTS(SELECT 1 FROM hosted_audio_copy h WHERE h.segment_uid=s.uid))))
                  AND EXISTS(SELECT 1 FROM transcript_chunk t WHERE t.segment_id=s.id AND t.start_time<? AND t.end_time>?)
                """, arguments: [range.segmentID, Double(range.end)/1000, Double(range.start)/1000]),
                  let uid: String = row["uid"] else { continue }
            let start: Int64 = row["start"], end: Int64 = row["end"]
            guard start >= 0, end > start else { continue }
            recordings[range.segmentID] = Recording(id: range.segmentID, uid: uid, start: start, end: end)
        }
        return recordings.values.sorted { $0.id < $1.id }
    }

    /// The recording has no surviving transcript chunk and no overlapping conversation (including one
    /// still forming). Returns its deterministic whole-recording id when nothing wanted remains.
    private static func unownedRecordingID(_ db: Database, recording: Recording) throws -> String? {
        guard try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM transcript_chunk WHERE segment_id=?)
               AND NOT EXISTS(SELECT 1 FROM conversation WHERE import_id IS NULL AND state!='merged'
                   AND start_time<? AND MAX(start_time+1,end_time)>?)
            """, arguments: [recording.id, recording.end, recording.start]) == true else { return nil }
        return "recording-\(recording.uid)-\(recording.start)-\(recording.end)"
    }

    private static func enqueuePersonalWholeRecording(_ db: Database, recording: Recording, id: String) throws -> Bool {
        try db.execute(sql: """
            INSERT OR IGNORE INTO server_forget_outbox(forget_id,segment_uid,start_ms,end_ms) VALUES(?,?,?,?)
            """, arguments: ["fr-" + id, recording.uid, recording.start, recording.end])
        return db.changesCount > 0
    }

    /// #51: the personal whole-recording forget also lets the hosted route purge an older copy.
    private static func enqueueHostedWholeRecording(_ db: Database, recording: Recording, id: String) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO hosted_audio_forget(origin,account,forget_id,segment_uid,start_ms,end_ms)
            SELECT origin,account,?,segment_uid,?,? FROM hosted_audio_copy WHERE segment_uid=?
            """, arguments: ["hosted-" + id, recording.start, recording.end, recording.uid])
    }

    /// The last conversation on a fully processed recording is gone. Let both server routes purge the
    /// whole copy, including the gaps and tails that don't belong to a conversation. Do not widen the
    /// phone's time-based Forget: it also matches other local and quarantined recordings by time.
    static func enqueueUnownedRecordings(_ db: Database, recordings: [Recording]) throws {
        for recording in recordings {
            guard let id = try unownedRecordingID(db, recording: recording) else { continue }
            try enqueuePersonalWholeRecording(db, recording: recording, id: id)
            try enqueueHostedWholeRecording(db, recording: recording, id: id)
        }
    }

    /// A recording that was still unsealed when its last conversation was forgotten could not get the
    /// whole-recording forget then (`completedRecordings`). Once it seals, its keep-only upload must not
    /// leave a copy behind when nothing is wanted: catch it up if an earlier forget touched this recording
    /// and no transcript chunk or conversation survives. A personal copy the phone released while it still
    /// has an upload id is covered the same way without another upload. This late check requires actual
    /// recording closure and no unfinished reversible connector delete, and writes only the personal
    /// outbox, never `hosted_audio_forget` (an older hosted copy has its own #51 route).
    static func enqueueUnownedKeepOnlyRecordings(_ db: Database, requireServerCopy: Bool = false) throws -> [(segment: Int64, forgetID: String, inserted: Bool)] {
        let recordings = try Row.fetchAll(db, sql: """
            SELECT s.id,s.uid,CAST(round(s.start_time*1000) AS INTEGER) AS start,p.consumed_through_ms AS end
            FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
            JOIN server_processing sp ON sp.segment_id=s.id
            WHERE s.import_id IS NULL AND s.kind='audio'
              AND sp.hosted_origin IS NULL
              AND (NOT ? OR sp.upload_id IS NOT NULL OR sp.job_id IS NOT NULL)
              AND (sp.state IN ('phone','keep_only') OR (sp.state='released' AND sp.upload_id IS NOT NULL))
              AND s.end_time IS NOT NULL AND p.sealed=1 AND p.consumed_through_ms IS NOT NULL
              AND EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id=s.id)
              AND NOT EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id=s.id AND f.connector_source_sha256 IS NOT NULL)
            """, arguments: [requireServerCopy]).compactMap { row -> Recording? in
                guard let uid: String = row["uid"] else { return nil }
                let start: Int64 = row["start"], end: Int64 = row["end"]
                guard start >= 0, end > start else { return nil }
                return Recording(id: row["id"], uid: uid, start: start, end: end)
            }
        var candidates: [(segment: Int64, forgetID: String, inserted: Bool)] = []
        for recording in recordings {
            guard let id = try unownedRecordingID(db, recording: recording) else { continue }
            let inserted = try enqueuePersonalWholeRecording(db, recording: recording, id: id)
            candidates.append((recording.id, "fr-" + id, inserted))
        }
        return candidates
    }

    /// Cloud stage 1: deleting an enrollment recording queues an `enrollment-<id>` forget
    /// (`ServerProcessingSchema.migrateEnrollmentForget`). Every Undo that can bring a recording back (a person deleted,
    /// Forget voice, a pet kind change, a merge) calls this after its restore: a forget not sent yet is withdrawn for each
    /// recording that is on the phone again. A forget already sent or on its way (`sending`, `send`) still goes through:
    /// the phone keeps the recording, and the server lacks that enrollment until it is recorded again. In a voice edit's
    /// private snapshot (`VoiceEditTransaction`), the delete is part of the row delta replayed to the live database; a send
    /// that marks the row in between makes the edit plan again, since it read the outbox.
    static func withdrawUnsentEnrollmentForgets(_ db: Database) throws {
        guard try db.tableExists("server_forget_outbox") else { return }
        try db.execute(sql: """
            DELETE FROM server_forget_outbox WHERE sent_state='new'
              AND forget_id IN (SELECT 'enrollment-'||enrollment_id FROM voice_sample WHERE enrollment_id IS NOT NULL)
            """)
    }

    /// Rows the server has not confirmed (`new`, `sending` while a request carries them, or `pending` while its purge
    /// finishes).
    func unconfirmed(limit: Int = ServerForgetOutbox.batch) throws -> [ServerProcessingWire.Forget] {
        try database.queue.read { try Self.unconfirmed($0, limit: limit) }
    }
    private static func unconfirmed(_ db: Database, limit: Int) throws -> [ServerProcessingWire.Forget] {
        try Row.fetchAll(db, sql: """
            SELECT forget_id,segment_uid,start_ms,end_ms FROM server_forget_outbox
            WHERE sent_state<>'done' AND recap_accepts_forget_uid(segment_uid)
            ORDER BY sent_state='pending',rowid LIMIT ?
            """,
                         arguments: [limit])
            .map { ServerProcessingWire.Forget(forgetId: $0["forget_id"], segmentUid: $0["segment_uid"], startMs: $0["start_ms"], endMs: $0["end_ms"]) }
    }
    func hasUnconfirmed() throws -> Bool {
        try database.queue.read { try Bool.fetchOne($0, sql: """
            SELECT EXISTS(SELECT 1 FROM server_forget_outbox WHERE sent_state<>'done' AND recap_accepts_forget_uid(segment_uid))
            """) ?? false }
    }

    /// Which of these forget ids are not confirmed `done` yet (used to fence a keep-only upload behind a
    /// whole-recording tombstone caught up at seal time).
    func unconfirmedIDs(_ ids: Set<String>) throws -> Set<String> {
        let ordered = ids.sorted()
        guard !ordered.isEmpty else { return [] }
        return try database.queue.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT forget_id FROM server_forget_outbox
                WHERE sent_state<>'done' AND forget_id IN (\(databaseQuestionMarks(count: ordered.count)))
                """, arguments: StatementArguments(ordered)))
        }
    }

    /// The next batch, read with its unsent rows marked `sending` in one write, so an Undo never withdraws a forget that
    /// may already be at the server. With `ids`, only those rows are taken (for a just-caught-up whole-recording forget).
    private func take(ids: Set<String>? = nil) throws -> [ServerProcessingWire.Forget] {
        try database.queue.write { db in
            let rows: [ServerProcessingWire.Forget]
            if let ids {
                let ordered = ids.sorted()
                guard !ordered.isEmpty else { return [] }
                rows = try Row.fetchAll(db, sql: """
                    SELECT forget_id,segment_uid,start_ms,end_ms FROM server_forget_outbox
                    WHERE sent_state<>'done' AND recap_accepts_forget_uid(segment_uid)
                      AND forget_id IN (\(databaseQuestionMarks(count: ordered.count)))
                    ORDER BY sent_state='pending',rowid LIMIT ?
                    """, arguments: StatementArguments(ordered) + [Self.batch])
                    .map { ServerProcessingWire.Forget(forgetId: $0["forget_id"], segmentUid: $0["segment_uid"],
                                                       startMs: $0["start_ms"], endMs: $0["end_ms"]) }
            } else {
                rows = try Self.unconfirmed(db, limit: Self.batch)
            }
            for row in rows {
                try db.execute(sql: "UPDATE server_forget_outbox SET sent_state='sending' WHERE forget_id=? AND sent_state='new'",
                               arguments: [row.forgetId])
            }
            return rows
        }
    }
    /// Rows of a batch the server did not take (no answer, a refusal, or left out of its answer) are unsent again, and
    /// an Undo that ran while they were on their way is applied now.
    private static func reopen(_ db: Database, _ ids: Set<String>) throws {
        for id in ids {
            try db.execute(sql: "UPDATE server_forget_outbox SET sent_state='new' WHERE forget_id=? AND sent_state='sending'", arguments: [id])
        }
        try withdrawUnsentEnrollmentForgets(db)
    }

    /// Sends one batch. True when every row it sent is now `done`. One send at a time (the engine's `inForgetTurn`).
    @discardableResult
    func send(api: ServerProcessingAPI, reachability: ServerReachability, now: () -> Int64,
              ids: Set<String>? = nil) async throws -> Bool {
        let rows = try take(ids: ids)
        guard !rows.isEmpty else { return true }
        let sent = Set(rows.map(\.forgetId))
        let states: [ServerProcessingWire.ForgetState]
        do {
            states = try await reachability.observe(.request, now: now) { try await api.forgets(rows) }
        } catch {
            _ = try? await database.queue.write { db in try Self.reopen(db, sent) }
            throw error
        }
        try await database.queue.write { db in
            for answer in states where sent.contains(answer.forgetId) && ["pending", "done"].contains(answer.state) {
                try db.execute(sql: "UPDATE server_forget_outbox SET sent_state=? WHERE forget_id=?", arguments: [answer.state, answer.forgetId])
            }
            try Self.reopen(db, sent)
        }
        return states.filter { sent.contains($0.forgetId) && $0.state == "done" }.count == rows.count
    }

    /// Once the server confirmed a range forget (`fr-…`) its row is history: the id names one range and hull, which no
    /// later Forget writes again (a hull that returns to it is only confirmed again). Confirmed enrollment forgets stay:
    /// that row is what keeps a later delete of a recording an Undo brought back from queueing a second forget
    /// (`INSERT OR IGNORE`). Unsent rows stay in every mode until they go (contract 6.2 step 2).
    func pruneConfirmedRanges() throws {
        let confirmed = try database.queue.read {
            try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM server_forget_outbox WHERE sent_state='done' AND forget_id LIKE 'fr-%')") ?? false
        }
        guard confirmed else { return }
        try database.queue.write { try $0.execute(sql: "DELETE FROM server_forget_outbox WHERE sent_state='done' AND forget_id LIKE 'fr-%'") }
    }
}

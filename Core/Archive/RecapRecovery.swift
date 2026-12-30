import Foundation
import GRDB

/// FGT2: recover recaps from encrypted backups after a delete's sweep queues rewrites it should not have (FGT1).
///
/// Restore only the recaps affected by the sweep that hold none of the forgotten words, with their layout,
/// untouched items, Versions and related links. Nothing quoting a range forgotten since the backup comes back.
/// Summaries of days and weeks fully before the backup can also come back. Rollups wait while recovery is pending.
///
/// FGT4: try earlier backups, newest first, before sending rewrites. Only recaps from the delete's own day are
/// rewritten automatically after those attempts. Older unmatched recaps stay held (`unmatchedError`) until the
/// owner chooses what to do; `waiting` counts them.
enum RecapRecovery {
    struct Outcome: Equatable {
        var restored = 0, released = 0, scopes = 0, waiting = 0
        static func + (a: Outcome, b: Outcome) -> Outcome {
            Outcome(restored: a.restored + b.restored, released: a.released + b.released, scopes: a.scopes + b.scopes, waiting: a.waiting + b.waiting)
        }
    }
    /// FGT3: the backup could not be used. Everything stays held (no AI cost) until the owner chooses.
    enum Problem: Error, Equatable {
        case backupUnreadable, noBackup, noArchive
        /// FGT4: every backup was tried; this many older recaps are in none of them.
        /// FGT6: also day and week summaries the gate holds (`summaries`).
        case unmatched(Int, summaries: Int = 0)
        var message: String {
            let later = " Recap will try again next time you open it, or the AI can rewrite them now (uses your API key)."
            switch self {
            case .backupUnreadable:
                return "Recap couldn't open your backup on this iPhone, so recaps from before the affected delete aren't back yet. Nothing has been rewritten or charged." + later
            case .noBackup, .noArchive:
                return "Recap found no backup from before the affected delete, so those recaps aren't back yet. Nothing has been rewritten or charged." + later
            case .unmatched(let count, let summaries):
                let one = count == 1, days = summaries == 1 ? "1 day summary" : "\(summaries) day summaries"
                guard count > 0 else {
                    return "\(days) from before this update \(summaries == 1 ? "is" : "are") waiting to be written from your recaps. "
                        + "Nothing has been charged. Write \(summaries == 1 ? "it" : "them") now (uses your API key), or not yet?"
                }
                return "\(one ? "1 recap" : "\(count) recaps") from before this update \(one ? "wasn't" : "weren't") restored from a backup, so "
                    + "\(one ? "it still shows" : "they still show") \u{201C}Writing recap\u{201D}. Nothing has been rewritten or charged. "
                    + "The AI can rewrite \(one ? "it" : "them") now (uses your API key), or you can keep \(one ? "it" : "them") as \(one ? "it is" : "they are")."
                    + (summaries > 0 ? " Either way, \(days) will be written from your recaps." : "")
            }
        }
    }

    /// A rewrite shaped like a delete's step-5 sweep (FGT1), in any state: queued at a forget's own
    /// stamp, for a conversation that overlaps none of that forget's ranges. Any delete's.
    static let sweepShape = """
        job.kind='extract' AND job.reason='transcript_replaced'
          AND EXISTS(SELECT 1 FROM owner_action a WHERE a.kind='forget' AND a.at=job.created_at)
          AND NOT EXISTS(
            SELECT 1 FROM owner_action a, json_each(a.payload,'$.ranges') r, conversation c
            WHERE a.kind='forget' AND a.at=job.created_at AND c.id=CAST(job.target AS INTEGER)
              AND c.start_time < json_extract(r.value,'$.end_time') AND json_extract(r.value,'$.start_time') < MAX(c.end_time, c.start_time + 1))
        """
    /// FGT8: recover the latest runaway sweep, not an earlier delete with similarly shaped jobs.
    /// The migration freezes its timestamp in `incidentKey` so later deletes do not move it.
    /// Until then, use the latest delete with sweep rows.
    static let incidentKey = "fgt8.recovery_delete_at"
    static let incidentMigration = "fgt8-recover-split-recaps"
    /// The migration uses this minimum number of distinct sweep targets to identify a runaway sweep (R140).
    static let runaway = 10
    static let incidentAt = "COALESCE((SELECT CAST(value AS INTEGER) FROM setting WHERE key='\(incidentKey)'),"
        + "(SELECT MAX(j.created_at) FROM job j WHERE " + sweepShape.replacingOccurrences(of: "job.", with: "j.") + "))"
    /// A rewrite queued by the sweep of the delete this recovery undoes (`incidentAt`), in any state.
    static let sweepJob = "(\(sweepShape)) AND job.created_at=\(incidentAt)"
    /// FGT4: match sweep jobs and later `transcript_replaced` or `late_audio` jobs for the same card.
    /// Re-queueing for a settings change or after relaunch can supersede the original sweep job.
    static let sweptSQL = "((\(sweepJob)) OR (job.kind='extract' AND job.reason IN ('transcript_replaced','late_audio') "
        + "AND EXISTS(SELECT 1 FROM job s WHERE s.target=job.target AND s.created_at<=job.created_at AND "
        + sweepJob.replacingOccurrences(of: "job.", with: "s.") + ")))"
    static let heldSQL = "job.state='held' AND job.error='\(ForgetSweepRepair.heldError)' AND job.desired=1"

    /// Held sweep rewrites remain: the recovery has not run yet, and rollups wait for it.
    static func pending(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE \(heldSQL)) OR EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: [rematchKey]) ?? false
    }
    /// FGT6: one more pass over every backup, matching by overlap for days before the delete (`rematchMigration`).
    static let rematchKey = "fgt6.recovery_rematch"
    static let rematchMigration = "fgt6-rematch-regrouped-recaps"
    /// Schedule another recovery pass on next launch if the database has a matching sweep.
    static func requestRematch(_ db: Database) throws {
        guard try deleteStamp(db) != nil else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,'1')", arguments: [rematchKey])
    }
    /// FGT9: the pass that sets cards back to the backup's boundaries (`pin`) runs once on the next launch.
    static let pinMigration = "fgt9-pin-backup-boundaries"
    /// FGT8 migration: freezes the delete this recovery undoes (the latest runaway sweep, `runaway`) and runs the
    /// recovery once more, now over every backup made before it. An account no runaway delete hit gets nothing.
    static func freezeIncident(_ db: Database) throws {
        let shape = sweepShape.replacingOccurrences(of: "job.", with: "j.")
        guard let at = try Int64.fetchOne(db, sql: """
            SELECT MAX(at) FROM (SELECT j.created_at AS at FROM job j WHERE \(shape) GROUP BY j.created_at HAVING COUNT(DISTINCT j.target) >= ?)
            """, arguments: [runaway]) else { return }
        try db.execute(sql: "INSERT OR REPLACE INTO setting(key,value) VALUES(?,?)", arguments: [incidentKey, String(at)])
        try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,'1')", arguments: [rematchKey])
    }
    static func rematchDone(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [rematchKey])
    }
    /// While rewrites are held, the delete that queued them: the backup must predate it.
    static func forgetStamp(_ db: Database) throws -> Int64? {
        guard try pending(db) else { return nil }
        return try deleteStamp(db)
    }
    /// The delete whose sweep queued the rewrites this recovery undoes (`incidentAt`), whatever became of them.
    static func deleteStamp(_ db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT MIN(job.created_at) FROM job WHERE \(sweepJob)")
    }
    /// When a snapshot object was made, from the UTC timestamp in its key (`db/YYYY/MM/yyyyMMdd'T'HHmmss'Z'-...`).
    static func snapshotTime(_ key: String) -> Int64? {
        let parts = key.split(separator: "/")
        guard parts.count == 4, parts[0] == "db", parts[3].count >= 16 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.date(from: String(parts[3].prefix(16))).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    /// FGT4: an older sweep rewrite no backup could cover, held until the owner chooses.
    static let unmatchedError = "held_no_backup"
    static let waitingSQL = "job.state='held' AND job.error='\(unmatchedError)' AND job.desired=1"
    static let migration = "fgt4-rehold-older-sweep-rewrites"
    /// The sweep job's conversation is from a day before the bound day (the delete's local day).
    static let olderSQL = "EXISTS(SELECT 1 FROM conversation c WHERE c.id=CAST(job.target AS INTEGER) AND c.day < ?)"

    /// Everything waiting on the owner: held by the recovery, unmatched, or stopped at the gate.
    static let ownerHeldSQL = "job.state='held' AND job.desired=1 AND job.error IN ('\(ForgetSweepRepair.heldError)','\(unmatchedError)','\(gatedError)')"
    /// The owner chose AI rewrites: everything held for the recovery goes ahead (written once) and the gate opens.
    @discardableResult
    static func releaseHeld(_ db: Database, now: Int64) throws -> Int {
        try db.execute(sql: "UPDATE job SET state='queued', error=NULL, next_attempt_at=MIN(next_attempt_at,?), updated_at=? WHERE \(ownerHeldSQL)", arguments: [now, now])
        let released = db.changesCount
        try openGate(db)
        return released
    }
    /// The owner chose to keep the recaps as they are: nothing held is sent, and the gate opens.
    @discardableResult
    static func keepAsTheyAre(_ db: Database, now: Int64) throws -> Int {
        let held = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job WHERE job.kind='extract' AND \(ownerHeldSQL)") ?? 0
        try ExtractionJobs.supersedeUnsent(db, where: "job.kind='extract' AND " + ownerHeldSQL, arguments: [], now: now)
        // FGT6: write day and week summaries from the recaps the owner keeps.
        try db.execute(sql: "UPDATE job SET state='queued', error=NULL, updated_at=? WHERE job.kind IN ('day','week') AND \(ownerHeldSQL)", arguments: [now])
        try openGate(db)
        return held
    }
    /// FGT6: day and week summaries the gate holds, counted in the owner's question.
    static func waitingSummaries(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(DISTINCT job.target) FROM job
            WHERE job.kind IN ('day','week') AND job.state='held' AND job.desired=1 AND job.error='\(gatedError)'
            """) ?? 0
    }
    /// Recaps waiting for the owner's choice: older ones no backup holds, and any the gate stopped.
    static func waiting(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(DISTINCT job.target) FROM job
            WHERE job.kind='extract' AND job.state='held' AND job.desired=1 AND job.error IN ('\(unmatchedError)','\(gatedError)')
            """) ?? 0
    }

    // MARK: The gate (FGT5)

    /// FGT5: on a database with an affected sweep, gate automatic recap and rollup requests for conversations or
    /// days that predate the migration's gate timestamp. The live and batch paths check the same gate. First recaps
    /// of recordings made after the delete and explicit owner actions (Improve, Ask, edits, Combine) pass.
    /// A stopped request is held (`gatedError`) and counted for the owner's choice.
    static let gateKey = "fgt5.recovery_gate.since"
    static let gatedError = "held_recovery_gate"
    static let gateMigration = "fgt5-recovery-gate"
    static let ownerReasons: Set<String> = ["improve", "ask", "owner_update", "combined"]
    static let ownerReasonsSQL = ownerReasons.sorted().map { "'\($0)'" }.joined(separator: ",")

    /// Migration: closes the gate on an account a delete's sweep hit. A fresh or untouched account gets none.
    static func installGate(_ db: Database, now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws {
        guard try deleteStamp(db) != nil else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO setting(key,value) VALUES(?,?)", arguments: [gateKey, String(now)])
    }
    /// FGT9: while a restore pass waits to run (`rematchKey`), nothing automatic goes out for talk from before the delete,
    /// even with the gate open: the pass may still put its original back.
    static func restoreBound(_ db: Database) throws -> Int64? {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: [rematchKey]) == true else { return nil }
        return try deleteStamp(db)
    }
    static func gateSince(_ db: Database) throws -> Int64? {
        try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [gateKey]).flatMap { Int64($0) }
    }
    static func openGate(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?)", arguments: [gateKey, rematchKey])
    }
    /// The gate stops this request: automatic, for a conversation or day from before the gate closed.
    static func gates(_ db: Database, kind: String, target: String, reason: String, timeZone: TimeZone) throws -> Bool {
        guard !ownerReasons.contains(reason), let since = try gateSince(db) ?? restoreBound(db) else { return false }
        switch kind {
        case "extract":
            guard let id = Int64(target) else { return true }
            guard let start = try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [id]) else { return true }
            // A first recap of talk recorded after the delete (pendant audio synced at this launch) was never
            // swept or restored: it passes.
            if reason == "new", let deleted = try deleteStamp(db), start >= deleted { return false }
            return start < since
        default:
            let today = day(since, timeZone: timeZone)
            let days = RollupScopes.kind(of: target) == "week" ? (RollupScopes.days(ofWeek: target, timeZone: timeZone) ?? [target]) : [target]
            return days.contains { $0 <= today }
        }
    }
    /// FGT7: the same gate for the other automatic AI uses (people learning, related links, topic
    /// summaries). While it is closed, nothing about talk from before it closed goes out on its own;
    /// talk recorded after the delete passes, as its first recap does. The owner's taps pass.
    static func gateBound(_ db: Database) throws -> Int64? {
        // FGT9: also while a restore pass waits (`restoreBound`), even with the gate open.
        guard let since = try gateSince(db) ?? restoreBound(db) else { return nil }
        return min(since, try deleteStamp(db) ?? since)
    }
    static func gatesConversation(_ db: Database, id: Int64) throws -> Bool {
        guard let bound = try gateBound(db) else { return false }
        guard let start = try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [id]) else { return true }
        return start < bound
    }
    static func gatesTopic(_ db: Database, id: Int64) throws -> Bool {
        guard let bound = try gateBound(db) else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_thread ct JOIN conversation c ON c.id=ct.conversation_id WHERE ct.thread_id=? AND c.start_time<?)
            """, arguments: [id, bound]) ?? false
    }
    /// At send: holds the request's whole generation when the gate stops it. Returns true when held.
    static func gate(_ db: Database, generation: String, kind: String, target: String, reason: String, timeZone: TimeZone, now: Int64) throws -> Bool {
        guard try gates(db, kind: kind, target: target, reason: reason, timeZone: timeZone) else { return false }
        try db.execute(sql: "UPDATE job SET state='held', error=?, updated_at=? WHERE generation=? AND state='queued'", arguments: [gatedError, now, generation])
        return true
    }
    /// A moment's local day, `yyyy-MM-dd`.
    static func day(_ stamp: Int64, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: Double(stamp) / 1000))
    }
    /// Held rewrites for days before the delete remain, so an older backup may still hold them.
    static func olderHeld(_ db: Database, timeZone: TimeZone) throws -> Bool {
        guard let stamp = try forgetStamp(db) else { return false }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE \(heldSQL) AND \(olderSQL))",
                                 arguments: [day(stamp, timeZone: timeZone)]) ?? false
    }

    /// An older sweep target no backup in this pass has restored yet: held, or already rewritten by AI.
    static func olderLeft(_ db: Database, timeZone: TimeZone, restored: Set<Int64>) throws -> Bool {
        guard let stamp = try deleteStamp(db) else { return false }
        // FGT8 (review): the same cards the restore takes, so a card under a new id keeps the search going too.
        let deleteDay = day(stamp, timeZone: timeZone)
        for id in try targetIDs(db, before: deleteDay, since: stamp) where !restored.contains(id) {
            if try String.fetchOne(db, sql: "SELECT day FROM conversation WHERE id=? AND state!='merged'", arguments: [id]).map({ $0 < deleteDay }) == true { return true }
        }
        return false
    }

    /// FGT4 migration: hold unsent sweep rewrites again for days before the delete. This includes queued,
    /// failed or interrupted sends, and jobs a spending sweep might release. Try other backups before asking the owner.
    /// Drop unsent rollups queued since the delete; the scheduler requeues them once their days are settled.
    /// Runs at database open, before `ProcessingQueue.recover()`. Returns how many rewrites were held.
    @discardableResult
    static func reholdOlder(_ db: Database, timeZone: TimeZone = .current,
                            now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws -> Int {
        guard let stamp = try deleteStamp(db) else { return 0 }
        try db.execute(sql: """
            UPDATE job SET state='held', error=?, updated_at=?
            WHERE job.desired=1 AND (job.state IN ('queued','failed','sending') OR (job.state='held' AND job.error='held_spend'))
              AND \(sweptSQL) AND \(olderSQL)
            """, arguments: [ForgetSweepRepair.heldError, now, day(stamp, timeZone: timeZone)])
        let held = db.changesCount
        try db.execute(sql: "UPDATE job SET state='queued', updated_at=? WHERE kind IN ('day','week') AND state='sending' AND created_at>=?", arguments: [now, stamp])
        try ExtractionJobs.supersedeUnsent(db, where: "job.kind IN ('day','week') AND job.created_at>=?", arguments: [stamp], now: now)
        return held
    }

    /// FGT4: days (and their weeks) holding a recap that waits for the backup restore or for the owner.
    /// No day or week summary is written for them from blank recaps.
    static func blockedDays(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: """
            SELECT DISTINCT c.day FROM job JOIN conversation c ON c.id=CAST(job.target AS INTEGER)
            WHERE job.kind='extract' AND ((\(heldSQL)) OR (\(waitingSQL)))
            """))
    }
    static func blocks(_ key: String, _ days: Set<String>, timeZone: TimeZone) -> Bool {
        guard !days.isEmpty else { return false }
        if days.contains(key) { return true }
        guard RollupScopes.kind(of: key) == "week", let week = RollupScopes.days(ofWeek: key, timeZone: timeZone) else { return false }
        return week.contains { days.contains($0) }
    }

    /// After every backup was tried: rewrites for the delete's own day go ahead, older ones wait for the owner.
    static func settle(_ db: Database, timeZone: TimeZone, now: Int64) throws -> Outcome {
        var outcome = Outcome()
        if let stamp = try forgetStamp(db) {
            try db.execute(sql: "UPDATE job SET error=?, updated_at=? WHERE \(heldSQL) AND \(olderSQL)",
                           arguments: [unmatchedError, now, day(stamp, timeZone: timeZone)])
            try db.execute(sql: "UPDATE job SET state='queued', error=NULL, updated_at=? WHERE \(heldSQL)", arguments: [now])
            outcome.released = db.changesCount
        }
        outcome.waiting = try waiting(db)
        return outcome
    }

    /// One backup, then settle (FGT2's single-backup path).
    static func apply(_ db: Database, snapshot s: Database, takenAt: Int64, timeZone: TimeZone, now: Int64) throws -> Outcome {
        var restored = Set<Int64>()
        return try restore(db, snapshot: s, takenAt: takenAt, timeZone: timeZone, now: now, first: true, restored: &restored)
            + settle(db, timeZone: timeZone, now: now)
    }

    /// Restores from `snapshot` (a backup made at `takenAt`) into `db`. The newest usable backup is
    /// `first`: it also puts back day and week summaries. Every backup restores conversations still
    /// held and ones whose sweep rewrite already went out (the original wins; the AI rewrite goes to
    /// Versions), except those an earlier, newer backup already restored in this pass (`restored`), so
    /// an older backup never replaces a newer recap. Nothing is released here; `settle` does that once
    /// every backup was tried.
    ///
    /// FGT8: on days before the delete, a card the relaunch's AI rewrites cut into pieces is put back together
    /// first (`pin`, newest backup only, with `regroup` rebuilding the cards), and a card that now has another id
    /// matches its backup by span (`backupCard`). Its model classification since the delete is undone too.
    static func restore(_ db: Database, snapshot s: Database, takenAt: Int64, timeZone: TimeZone, now: Int64,
                        first: Bool, restored: inout Set<Int64>, regroup: ((Database) throws -> Void)? = nil) throws -> Outcome {
        var outcome = Outcome()
        // Every range forgotten since the backup: nothing that holds or quotes one comes back.
        var forgotten: [(Int64, Int64)] = []
        for payload in try String.fetchAll(db, sql: "SELECT payload FROM owner_action WHERE kind='forget' AND at>=?", arguments: [takenAt]) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let ranges = object["ranges"] as? [[String: Any]] else { continue }
            for range in ranges {
                if let start = (range["start_time"] as? NSNumber)?.int64Value, let end = (range["end_time"] as? NSNumber)?.int64Value { forgotten.append((start, end)) }
            }
        }
        func clear(_ start: Int64?, _ end: Int64?) -> Bool {
            guard let start, let end else { return true }
            return !forgotten.contains { start < $0.1 && $0.0 < max(end, start + 1) }
        }
        let stamp = try deleteStamp(db)
        let deleteDay = stamp.map { day($0, timeZone: timeZone) }
        // Release review (FGT8): what was already waiting before this pass, so only what the pass itself marked is undone.
        let dirtyDays = Set(try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input WHERE dirty_recap=1"))
        let dirtyTopics = Set(try Int64.fetchAll(db, sql: "SELECT id FROM thread WHERE summary_dirty=1"))
        // FGT8: recover sweep targets in any state (a newer backup can replace a recap restored from an older backup).
        // Also consider older cards with automatic rewrites queued since the delete, including cards whose IDs regrouping
        // changed. Preserve edits and explicit redos.
        var targets = try targetIDs(db, before: deleteDay, since: stamp).filter { !restored.contains($0) }
        var pinned = false
        if first, let regroup, let stamp, let deleteDay {
            let (rejoined, gone) = try pin(db, s, takenAt: takenAt, before: deleteDay, since: stamp, clear: clear, now: now, regroup: regroup)
            for id in rejoined { outcome.restored += 1; restored.insert(id) }
            pinned = true
            // The pieces are part of a restored card now: no older backup is searched for them.
            restored.formUnion(gone)
            targets.removeAll { gone.contains($0) || rejoined.contains($0) }
        }
        for id in targets where !restored.contains(id) {
            if try restoreConversation(db, s, id: id, clear: clear, before: deleteDay, since: stamp, now: now) { outcome.restored += 1; restored.insert(id) }
        }
        if outcome.restored > 0 { try ConversationOperations.applyAmbient(db) }
        // FGT9: apply grouping changes inside this pass so a later regroup cannot trigger paid rollups for older days.
        // Drop what regrouping queues for those days; `settleMarks` clears the marks it left.
        if first, let regroup, let deleteDay, outcome.restored > 0 || pinned {
            try regroup(db)
            try ExtractionJobs.supersedeUnsent(db, where: """
                job.kind='extract' AND job.created_at>=?
                  AND EXISTS(SELECT 1 FROM conversation c WHERE c.id=CAST(job.target AS INTEGER) AND c.day<?)
                """, arguments: [now, deleteDay], now: now)
        }
        if first { outcome.scopes = try restoreRollups(db, s, takenAt: takenAt, timeZone: timeZone, forgotten: forgotten, since: stamp, now: now) }
        if let deleteDay, let stamp { try settleMarks(db, before: deleteDay, since: stamp, days: dirtyDays, topics: dirtyTopics) }
        return outcome
    }

    /// FGT8: include every card reached by the sweep, even if the job was superseded or an older backup restored it.
    /// Also include cards from days before the delete that received an automatic rewrite queued since the delete,
    /// even if regrouping gave them new IDs. Preserve owner edits, explicit redos and versions restored by the owner.
    static func targetIDs(_ db: Database, before deleteDay: String?, since stamp: Int64?) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT id FROM (
              SELECT CAST(job.target AS INTEGER) AS id FROM job WHERE \(sweptSQL)
              UNION
              SELECT c.id FROM conversation c
                JOIN summary x ON x.scope='conversation' AND x.scope_key=CAST(c.id AS TEXT)
                JOIN run r ON r.id=x.run_id JOIN job o ON o.id=r.job_id
              WHERE c.state!='merged' AND c.day<? AND o.kind='extract' AND o.created_at>=? AND o.reason NOT IN (\(ownerReasonsSQL))
            ) t
            WHERE NOT EXISTS(SELECT 1 FROM summary x WHERE x.scope='conversation' AND x.scope_key=CAST(t.id AS TEXT)
                             AND (x.title_owner_edited=1 OR x.gist_owner_edited=1 OR x.sections_owner_edited=1
                                  OR EXISTS(SELECT 1 FROM run r JOIN job o ON o.id=r.job_id WHERE r.id=x.run_id
                                            AND o.reason IN (\(ownerReasonsSQL)))))
              AND NOT EXISTS(SELECT 1 FROM recap_version v WHERE v.conversation_id=t.id AND v.source='Restore' AND v.created_at>=?)
            ORDER BY 1
            """, arguments: [deleteDay ?? "", stamp ?? Int64.max, stamp ?? Int64.max])
    }

    /// Release review (FGT8): putting originals back (and rejoining pieces) marks days and topics before the delete
    /// as changed, and with the gate already open nothing would stop the scheduler buying them again from the same
    /// talk. Only marks this pass made, only on days before the delete and topics holding talk from before it.
    /// A day with no summary is still written once, as before (the scheduler marks it again).
    static func settleMarks(_ db: Database, before deleteDay: String, since stamp: Int64, days: Set<String>, topics: Set<Int64>) throws {
        for key in try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input WHERE dirty_recap=1 AND scope_key<?", arguments: [deleteDay])
        where !days.contains(key) {
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0 WHERE scope_key=?", arguments: [key])
        }
        for id in try Int64.fetchAll(db, sql: """
            SELECT t.id FROM thread t WHERE t.summary_dirty=1 AND EXISTS(SELECT 1 FROM conversation_thread ct
              JOIN conversation c ON c.id=ct.conversation_id WHERE ct.thread_id=t.id AND c.start_time<?)
            """, arguments: [stamp]) where !topics.contains(id) {
            try db.execute(sql: "UPDATE thread SET summary_dirty=0 WHERE id=?", arguments: [id])
        }
    }

    // MARK: Cards back to the backup's boundaries (FGT8, FGT9)

    /// FGT9: automatic rewrites after a delete can split or join cards. For each backed-up card from a day before
    /// the delete whose current cards have a different span, split or recap, restore the backup's boundaries:
    ///
    /// - A group of backup cards sharing current cards is one unit. Leave it alone if any of those cards has an owner
    ///   edit or explicit redo since the delete that the backup does not hold.
    /// - Save current recaps to Versions unless they already match the backup, undo the model's splits, joins and
    ///   hiding since the delete, and restore each backup card over its original span with its recap and ID if possible.
    ///   Cards with recaps keep their spans during `regroup`; pieces without a recap fold in.
    /// - Check that every backup card comes back as one card over nearly its original span. Try all units in one
    ///   rebuild; if any fails, undo it and try each in its own savepoint so one failure does not stop the others.
    /// Drop jobs the rebuild queued for these days. Returns the cards restored and the current cards the units took in.
    static func pin(_ db: Database, _ s: Database, takenAt: Int64, before deleteDay: String, since stamp: Int64,
                    clear: (Int64?, Int64?) -> Bool, now: Int64,
                    regroup: (Database) throws -> Void) throws -> (restored: [Int64], gone: Set<Int64>) {
        let units = try pinUnits(db, s, takenAt: takenAt, before: deleteDay, since: stamp)
        guard !units.isEmpty else { return ([], []) }
        var result: (restored: [Int64], gone: Set<Int64>)?
        try db.inSavepoint {
            var restored: [Int64] = [], gone = Set<Int64>()
            for unit in units { guard try place(db, s, unit, since: stamp, clear: clear, now: now) else { return .rollback } }
            try regroup(db)
            for unit in units {
                guard let cards = try confirm(db, s, unit, before: deleteDay, since: stamp, clear: clear, now: now) else { return .rollback }
                restored += cards; gone.formUnion(unit.live)
            }
            result = (restored, gone)
            return .commit
        }
        if let result { return result }
        var restored: [Int64] = [], gone = Set<Int64>()
        for unit in units {
            try db.inSavepoint {
                guard try place(db, s, unit, since: stamp, clear: clear, now: now) else { return .rollback }
                try regroup(db)
                guard let cards = try confirm(db, s, unit, before: deleteDay, since: stamp, clear: clear, now: now) else { return .rollback }
                restored += cards; gone.formUnion(unit.live)
                return .commit
            }
        }
        return (restored, gone)
    }

    /// Backup cards sharing today's cards, and those cards.
    struct PinUnit {
        var olds: [(id: Int64, start: Int64, end: Int64)]
        var live: Set<Int64>
        var span: (start: Int64, end: Int64) { (olds.map { $0.start }.min()!, olds.map { $0.end }.max()!) }
    }

    /// Group backed-up recaps from before the delete by the current cards they overlap, when they differ.
    /// Leave out a unit that contains a card the owner has changed since the delete.
    static func pinUnits(_ db: Database, _ s: Database, takenAt: Int64, before deleteDay: String, since stamp: Int64) throws -> [PinUnit] {
        let olds = try Row.fetchAll(s, sql: """
            SELECT c.id,c.start_time,c.end_time,x.body FROM conversation c
            JOIN summary x ON x.scope='conversation' AND x.scope_key=CAST(c.id AS TEXT)
            WHERE c.state!='merged' AND c.import_id IS NULL AND c.day<? AND c.end_time>c.start_time
            ORDER BY c.start_time
            """, arguments: [deleteDay])
        var units: [PinUnit] = []
        for old in olds {
            let start: Int64 = old["start_time"], end: Int64 = old["end_time"], body: String = old["body"]
            let live = try overlapping(db, start, end)
            if live.count == 1, (live[0]["start_time"] as Int64) == start, (live[0]["end_time"] as Int64) == end,
               try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(live[0]["id"] as Int64)]) == body {
                continue
            }
            let ids = Set(live.map { $0["id"] as Int64 })
            let card = (id: old["id"] as Int64, start: start, end: end)
            // Join every unit that shares a card today.
            var joined = PinUnit(olds: [card], live: ids)
            units.removeAll { unit in
                guard !unit.live.isDisjoint(with: ids) else { return false }
                joined.olds += unit.olds; joined.live.formUnion(unit.live)
                return true
            }
            joined.olds.sort { $0.start < $1.start }
            units.append(joined)
        }
        // Leave a unit alone if it contains a card the owner has changed since the delete.
        // Do not recreate a backup card with no current counterpart.
        var settled: [PinUnit] = []
        for unit in units where !unit.live.isEmpty {
            if try unit.live.allSatisfy({ try replaceable(db, s, $0, olds: unit.olds.map { $0.id }, takenAt: takenAt, since: stamp) }) { settled.append(unit) }
        }
        return settled
    }

    private static func overlapping(_ db: Database, _ start: Int64, _ end: Int64) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            SELECT id,start_time,end_time FROM conversation
            WHERE state!='merged' AND import_id IS NULL AND start_time<? AND ?<MAX(end_time,start_time+1) ORDER BY start_time,id
            """, arguments: [end, start])
    }

    /// A current card can be replaced if it has no recap, has a recap from one of these backup cards, or has an
    /// unedited recap older than the backup or written by an automatic rewrite since the delete.
    /// Preserve the owner's edits, explicit redos and versions they restored since the delete.
    private static func replaceable(_ db: Database, _ s: Database, _ id: Int64, olds: [Int64], takenAt: Int64, since stamp: Int64) throws -> Bool {
        guard let summary = try Row.fetchOne(db, sql: """
            SELECT x.body, x.title_owner_edited+x.gist_owner_edited+x.sections_owner_edited AS edited, o.created_at, o.reason, r.finished_at
            FROM summary x LEFT JOIN run r ON r.id=x.run_id LEFT JOIN job o ON o.id=r.job_id
            WHERE x.scope='conversation' AND x.scope_key=?
            """, arguments: [String(id)]) else { return true }
        // Preserve a version restored by the owner since the delete, as in `targetIDs`.
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM recap_version WHERE conversation_id=? AND source='Restore' AND created_at>=?)",
                             arguments: [id, stamp]) == true { return false }
        let body: String = summary["body"]
        for old in olds {
            if try String.fetchOne(s, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(old)]) == body { return true }
        }
        guard (summary["edited"] as Int64) == 0 else { return false }
        if let finished = summary["finished_at"] as Int64?, finished < takenAt { return true }
        guard let created = summary["created_at"] as Int64?, created >= stamp else { return false }
        return !ownerReasons.contains(summary["reason"] as String? ?? "")
    }

    /// Before the rebuild: today's recaps in the unit go to Versions, the model's changes since the delete are undone,
    /// and each backup card gets a closed card over its span holding its original recap. False when a recap cannot come back.
    private static func place(_ db: Database, _ s: Database, _ unit: PinUnit, since stamp: Int64,
                              clear: (Int64?, Int64?) -> Bool, now: Int64) throws -> Bool {
        let backupBodies = Set(try unit.olds.compactMap { try String.fetchOne(s, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String($0.id)]) })
        for id in unit.live.sorted() {
            let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
            if let body, !backupBodies.contains(body) {
                try RecapVersionStore.saveCurrent(db, conversationID: id, source: "Redo", now: now)
                try dropRewriteItems(db, conversation: id, since: stamp)
            }
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
        }
        let span = unit.span
        try db.execute(sql: """
            UPDATE conversation_adjustment SET undone_at=?
            WHERE origin='model' AND undone_at IS NULL AND created_at>=?
              AND ((kind IN ('split','combine') AND at_time>=? AND at_time<=?) OR (kind='ambient' AND start_time>=? AND start_time<=?))
            """, arguments: [now, stamp, span.start, span.end, span.start, span.end])
        var free = unit.live
        for old in unit.olds {
            guard let backup = try Row.fetchOne(s, sql: "SELECT * FROM conversation WHERE id=?", arguments: [old.id]),
                  let summary = try Row.fetchOne(s, sql: "SELECT * FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(old.id)]),
                  clear(summary["coverage_start"] as Int64? ?? old.start, summary["coverage_end"] as Int64? ?? old.end),
                  try run(db, s, summary["run_id"] as Int64?, target: String(old.id)) else { return false }
            // Its own id when that is one of today's cards here, or no card at all; otherwise today's card it shares most with.
            let card: Int64
            if free.contains(old.id) {
                card = old.id
            } else if let state = try String.fetchOne(db, sql: "SELECT state FROM conversation WHERE id=?", arguments: [old.id]) {
                if state == "merged" {
                    card = old.id
                } else if let best = try free.max(by: { try share(db, $0, old) < share(db, $1, old) }), try share(db, best, old) > 0 {
                    card = best
                } else {
                    try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,'closed',?)",
                                   arguments: [old.start, old.end, backup["day"] as String, backup["transcript_rev"] as Int64])
                    card = db.lastInsertedRowID
                }
            } else {
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,?,'closed',?)",
                               arguments: [old.id, old.start, old.end, backup["day"] as String, backup["transcript_rev"] as Int64])
                card = old.id
            }
            free.remove(card)
            try db.execute(sql: "UPDATE conversation SET start_time=?,end_time=?,day=?,state='closed',merged_into=NULL WHERE id=?",
                           arguments: [old.start, old.end, backup["day"] as String, card])
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [card]) ?? 0
            var values = columns(summary, dropping: ["id"])
            values["scope_key"] = String(card).databaseValue
            values["input_rev"] = rev.databaseValue
            try upsert(db, table: "summary", values, conflict: ["scope", "scope_key"])
        }
        return true
    }

    private static func share(_ db: Database, _ id: Int64, _ old: (id: Int64, start: Int64, end: Int64)) throws -> Int64 {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [id]) else { return 0 }
        return min(row["end_time"] as Int64, old.end) - max(row["start_time"] as Int64, old.start)
    }

    /// After the rebuild: each backup card must be one card over (nearly) its span; it then gets the rest of its original
    /// (items, Versions, links, how it was shown). Nil when any card did not come back.
    private static func confirm(_ db: Database, _ s: Database, _ unit: PinUnit, before deleteDay: String, since stamp: Int64,
                               clear: (Int64?, Int64?) -> Bool, now: Int64) throws -> [Int64]? {
        var cards: [Int64] = []
        for old in unit.olds {
            let live = try overlapping(db, old.start, old.end)
            guard live.count == 1, close(old: (old.start, old.end), live: (live[0]["start_time"] as Int64, live[0]["end_time"] as Int64)) else { return nil }
            let id: Int64 = live[0]["id"]
            guard try restoreConversation(db, s, id: id, clear: clear, before: deleteDay, since: stamp, now: now, backup: old.id) else { return nil }
            // How the card read before the delete: no "Update recap" offer from the rebuild, its original coverage.
            if let backup = try Row.fetchOne(s, sql: "SELECT update_hint,recap_speech_ms FROM conversation WHERE id=?", arguments: [old.id]) {
                try db.execute(sql: "UPDATE conversation SET update_hint=?,recap_speech_ms=? WHERE id=?",
                               arguments: [backup["update_hint"] as String?, backup["recap_speech_ms"] as Int64?, id])
            }
            if let coverage = try Row.fetchOne(s, sql: "SELECT coverage_start,coverage_end FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(old.id)]) {
                try db.execute(sql: "UPDATE summary SET coverage_start=?,coverage_end=? WHERE scope='conversation' AND scope_key=?",
                               arguments: [coverage["coverage_start"] as Int64?, coverage["coverage_end"] as Int64?, String(id)])
            }
            cards.append(id)
        }
        // The rebuild queued recaps for these cards (whatever it called them); their originals are back, so none goes out.
        try ExtractionJobs.supersedeUnsent(db, where: """
            job.kind='extract' AND job.created_at>=?
              AND EXISTS(SELECT 1 FROM conversation c WHERE c.id=CAST(job.target AS INTEGER) AND c.day<?)
            """, arguments: [now, deleteDay], now: now)
        return cards
    }

    /// The rebuilt card is the backup card: they share at least nine tenths of the two spans together.
    static func close(old: (Int64, Int64), live: (Int64, Int64)) -> Bool {
        let shared = min(old.1, live.1) - max(old.0, live.0)
        let union = max(old.1, live.1) - min(old.0, live.0)
        return shared > 0 && union > 0 && shared * 10 >= union * 9
    }

    // MARK: Conversations

    /// `backup`: the card in the backup, when the caller already knows it (`pin`); otherwise `backupCard` finds it.
    private static func restoreConversation(_ db: Database, _ s: Database, id: Int64,
                                            clear: (Int64?, Int64?) -> Bool, before deleteDay: String? = nil, since stamp: Int64? = nil,
                                            now: Int64, backup known: Int64? = nil) throws -> Bool {
        let key = String(id)
        guard let live = try Row.fetchOne(db, sql: "SELECT start_time,end_time,day,state,transcript_rev FROM conversation WHERE id=?", arguments: [id]),
              (live["state"] as String) != "merged" else { return false }
        let older = deleteDay.map { (live["day"] as String) < $0 } ?? false
        // A recap with no coverage of its own covers its card in the backup (review: a card matched under a
        // new id can be shorter, and the part it lost may be words forgotten since).
        guard let source = try known ?? backupCard(db, s, id: id, live: (live["start_time"] as Int64, live["end_time"] as Int64), older: older),
              let card = try Row.fetchOne(s, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [source]),
              let summary = try Row.fetchOne(s, sql: "SELECT * FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(source)]),
              clear(summary["coverage_start"] as Int64? ?? (card["start_time"] as Int64), summary["coverage_end"] as Int64? ?? (card["end_time"] as Int64)),
              try run(db, s, summary["run_id"] as Int64?, target: String(source)) else { return false }
        let current = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [key])
        if current != (summary["body"] as String) {
            // The sweep's own rewrite (if it landed) stays in Versions; its untouched items go with it.
            try RecapVersionStore.saveCurrent(db, conversationID: id, source: "Redo", now: now)
            try dropRewriteItems(db, conversation: id, since: stamp)
            var values = columns(summary, dropping: ["id"])
            values["scope_key"] = key.databaseValue
            values["input_rev"] = (live["transcript_rev"] as Int64).databaseValue
            if source != id, summary["coverage_start"] as Int64? == nil {
                // What the recap quotes may reach past this card: Forget reads this coverage (as a restored Version).
                values["coverage_start"] = min(card["start_time"] as Int64, live["start_time"] as Int64).databaseValue
                values["coverage_end"] = max(card["end_time"] as Int64, live["end_time"] as Int64).databaseValue
            }
            try upsert(db, table: "summary", values, conflict: ["scope", "scope_key"])
        }
        try restoreItems(db, s, conversation: source, into: id, clear: clear)
        // Versions of this card and of rows merged into it, unless they quote forgotten words. A card that now has
        // another id (FGT8) keeps them under its own id, where its Versions list finds them.
        for version in try Row.fetchAll(s, sql: RecapVersionStore.lineageSQL + " SELECT * FROM recap_version WHERE conversation_id IN (SELECT id FROM lineage)", arguments: [source])
        where clear(version["span_start"], version["span_end"]) {
            let owner: Int64 = source == id ? version["conversation_id"] : id
            guard try exists(db, "conversation", owner),
                  try !(Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM recap_version WHERE conversation_id=? AND created_at=? AND source=?)",
                                       arguments: [owner, version["created_at"] as Int64, version["source"] as String]) ?? false) else { continue }
            var values = columns(version, dropping: ["id"])
            values["conversation_id"] = owner.databaseValue
            try insert(db, table: "recap_version", values)
        }
        if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recap_link WHERE conversation_id=?", arguments: [id]) == 0 {
            for link in try Row.fetchAll(s, sql: "SELECT * FROM recap_link WHERE conversation_id=? ORDER BY position", arguments: [source]) {
                var values = columns(link, dropping: ["id"])
                values["conversation_id"] = id.databaseValue
                try insert(db, table: "recap_link", values)
            }
            if let state = try Row.fetchOne(s, sql: "SELECT * FROM recap_link_state WHERE conversation_id=?", arguments: [source]) {
                var values = columns(state, dropping: [])
                values["conversation_id"] = id.databaseValue
                try upsert(db, table: "recap_link_state", values, conflict: ["conversation_id"])
            }
        }
        // FGT8: on a day before the delete, how the card was shown (hidden as TV, alone...) comes back too: the
        // model's classifications since the delete are undone, and `restore` replays the ledger once at the end.
        if older, let stamp, let start = live["start_time"] as Int64?, let end = live["end_time"] as Int64? {
            try db.execute(sql: """
                UPDATE conversation_adjustment SET undone_at=?
                WHERE kind='ambient' AND origin='model' AND undone_at IS NULL AND created_at>=? AND start_time>=? AND start_time<=?
                """, arguments: [now, stamp, start, end])
        }
        // The restored recap wins: the sweep's rewrite of this card is not sent, nor (FGT9, a day before the delete) any
        // other automatic recap waiting for it.
        try ExtractionJobs.supersedeUnsent(db, where: "job.target=? AND " + sweptSQL, arguments: [key], now: now)
        if older {
            try ExtractionJobs.supersedeUnsent(db, where: "job.kind='extract' AND job.target=? AND job.reason NOT IN (\(ownerReasonsSQL))",
                                               arguments: [key], now: now)
        }
        return true
    }

    /// The untouched items of the rewrite being replaced: the sweep's rewrite of this card, or (FGT8) any automatic
    /// rewrite since the delete. Items the owner touched stay.
    private static func dropRewriteItems(_ db: Database, conversation id: Int64, since stamp: Int64?) throws {
        try db.execute(sql: """
            DELETE FROM item WHERE conversation_id=? AND owner_state='none'
              AND run_id IN (SELECT r.id FROM run r JOIN job ON job.id=r.job_id
                             WHERE (\(sweptSQL) AND job.target=?)
                                OR (job.kind='extract' AND job.created_at>=? AND job.reason NOT IN (\(ownerReasonsSQL))))
            """, arguments: [id, String(id), stamp ?? Int64.max])
    }

    private static func restoreItems(_ db: Database, _ s: Database, conversation id: Int64, into target: Int64, clear: (Int64?, Int64?) -> Bool) throws {
        var restored: [(old: Row, new: Int64)] = []
        for item in try Row.fetchAll(s, sql: "SELECT * FROM item WHERE conversation_id=? ORDER BY id", arguments: [id]) {
            let sources = try Row.fetchAll(s, sql: "SELECT * FROM item_source WHERE item_id=?", arguments: [item["id"] as Int64])
            guard try !exists(db, "item", item["uid"] as String, column: "uid"),
                  sources.allSatisfy({ clear($0["start_time"], $0["end_time"]) }),
                  try exists(db, "run", item["run_id"] as Int64?) else { continue }
            var values = columns(item, dropping: ["id"])
            values["conversation_id"] = target.databaseValue
            values["dup_of"] = nil
            if let last = item["last_seen_run_id"] as Int64?, try !exists(db, "run", last) { values["last_seen_run_id"] = nil }
            values["person_id"] = try entity(db, s, table: "person", id: item["person_id"])?.databaseValue
            values["thread_id"] = try entity(db, s, table: "thread", id: item["thread_id"])?.databaseValue
            try insert(db, table: "item", values)
            let newID = db.lastInsertedRowID
            restored.append((item, newID))
            for source in sources {
                guard try exists(db, "segment", source["segment_id"] as Int64?) else { continue }
                var row = columns(source, dropping: [])
                row["item_id"] = newID.databaseValue
                try insert(db, table: "item_source", row)
            }
        }
        // A repeat points at its original again, wherever that original now lives.
        for (old, new) in restored {
            guard let dup = old["dup_of"] as Int64?,
                  let uid = try String.fetchOne(s, sql: "SELECT uid FROM item WHERE id=?", arguments: [dup]),
                  let target = try Int64.fetchOne(db, sql: "SELECT id FROM item WHERE uid=?", arguments: [uid]) else { continue }
            try db.execute(sql: "UPDATE item SET dup_of=? WHERE id=?", arguments: [target, new])
        }
    }

    /// A person or topic the item named: kept where it still exists, brought back with its own id when the
    /// cleanup removed it and the id is free, otherwise left off the item.
    private static func entity(_ db: Database, _ s: Database, table: String, id: Int64?) throws -> Int64? {
        guard let id else { return nil }
        if try exists(db, table, id) { return id }
        guard let row = try Row.fetchOne(s, sql: "SELECT * FROM \(table) WHERE id=?", arguments: [id]) else { return nil }
        var values = columns(row, dropping: [])
        if let run = row["run_id"] as Int64?, try !exists(db, "run", run) { values["run_id"] = nil }
        try insert(db, table: table, values)
        return id
    }

    // MARK: Day and week summaries

    /// Restore missing summaries for days and weeks wholly before the backup, so the scheduler need not rewrite them.
    /// FGT8: also replace automatic summaries written after the delete. They may reflect rewritten recaps and would
    /// otherwise be regenerated when the originals come back.
    private static func restoreRollups(_ db: Database, _ s: Database, takenAt: Int64, timeZone: TimeZone,
                                       forgotten: [(Int64, Int64)], since stamp: Int64? = nil, now: Int64) throws -> Int {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd"
        let backupDay = formatter.string(from: Date(timeIntervalSince1970: Double(takenAt) / 1000))
        // A day that held any words forgotten since the backup (and any week holding that day) is written
        // again from today's recaps instead: its backed-up summary could quote them.
        var touched = Set<String>()
        for (start, end) in forgotten {
            var moment = start
            while moment < max(end, start + 1) {
                touched.insert(formatter.string(from: Date(timeIntervalSince1970: Double(moment) / 1000)))
                moment += 3_600_000
            }
            touched.insert(formatter.string(from: Date(timeIntervalSince1970: Double(max(end - 1, start)) / 1000)))
        }
        var count = 0
        for summary in try Row.fetchAll(s, sql: "SELECT * FROM summary WHERE scope IN ('day','week') ORDER BY scope_key") {
            let scope: String = summary["scope"], key: String = summary["scope_key"]
            let days = scope == "day" ? [key] : (RollupScopes.days(ofWeek: key, timeZone: timeZone) ?? [backupDay])
            // Restore missing or automatic post-delete summaries (FGT8), never an explicit Improve.
            let current = try Row.fetchOne(db, sql: """
                SELECT x.id, r.finished_at, o.reason FROM summary x LEFT JOIN run r ON r.id=x.run_id LEFT JOIN job o ON o.id=r.job_id
                WHERE x.scope=? AND x.scope_key=?
                """, arguments: [scope, key])
            var replace = current == nil
            if let current, let stamp, let finished = current["finished_at"] as Int64? {
                replace = finished >= stamp && !ownerReasons.contains(current["reason"] as String? ?? "")
            }
            guard days.allSatisfy({ $0 < backupDay && !touched.contains($0) }), replace,
                  let run = summary["run_id"] as Int64?, try exists(db, "run", run) else { continue }
            var values = columns(summary, dropping: ["id"])
            if let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [key]) { values["input_rev"] = rev.databaseValue }
            if current == nil { try insert(db, table: "summary", values) } else { try upsert(db, table: "summary", values, conflict: ["scope", "scope_key"]) }
            if let fingerprint = try RefreshInputs.built(s, scope: key, run: run) {
                try RefreshInputs.saveBuilt(db, scope: key, run: run, fingerprint: fingerprint, content: try RefreshInputs.builtContent(s, scope: key, run: run))
            }
            if scope == "day" { try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0 WHERE scope_key=?", arguments: [key]) }
            try ExtractionJobs.supersedeUnsent(db, where: "job.kind=? AND job.target=?", arguments: [scope, key], now: now)
            count += 1
        }
        return count
    }

    /// FGT8: the card in the backup this card is. The same id with a matching span (`matches`); or, on a day before the
    /// delete, a backed-up card with a recap whose span this card shares at least half of, when no other card today
    /// shares more of it and its own id is not a card today (the relaunch gave many regrouped cards new ids).
    static func backupCard(_ db: Database, _ s: Database, id: Int64, live: (Int64, Int64), older: Bool) throws -> Int64? {
        if let old = try Row.fetchOne(s, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [id]),
           matches(old: (old["start_time"] as Int64, old["end_time"] as Int64), live: live, overlap: older) { return id }
        guard older else { return nil }
        func ratio(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> Double {
            let shared = min(a.1, b.1) - max(a.0, b.0), union = max(a.1, b.1) - min(a.0, b.0)
            return shared > 0 && union > 0 ? Double(shared) / Double(union) : 0
        }
        let candidates = try Row.fetchAll(s, sql: """
            SELECT c.id,c.start_time,c.end_time FROM conversation c
            WHERE c.state!='merged' AND c.import_id IS NULL AND c.start_time<? AND ?<MAX(c.end_time,c.start_time+1)
              AND EXISTS(SELECT 1 FROM summary x WHERE x.scope='conversation' AND x.scope_key=CAST(c.id AS TEXT))
            """, arguments: [live.1, live.0])
        func span(_ row: Row) -> (Int64, Int64) { (row["start_time"] as Int64, row["end_time"] as Int64) }
        guard let best = candidates.max(by: { ratio(span($0), live) < ratio(span($1), live) }) else { return nil }
        let old = span(best), oldID: Int64 = best["id"]
        let mine = ratio(old, live)
        guard mine * 2 >= 1,
              try !(Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND state!='merged')", arguments: [oldID]) ?? true) else { return nil }
        for other in try Row.fetchAll(db, sql: """
            SELECT start_time,end_time FROM conversation
            WHERE state!='merged' AND import_id IS NULL AND id!=? AND start_time<? AND ?<MAX(end_time,start_time+1)
            """, arguments: [id, old.1, old.0]) where ratio(old, span(other)) >= mine { return nil }
        return oldID
    }

    /// The same card in the backup: the same span, or (FGT6, days before the delete) a span the relaunch's
    /// regrouping moved, still overlapping at least half of the two spans together.
    static func matches(old: (Int64, Int64), live: (Int64, Int64), overlap: Bool) -> Bool {
        if old == live { return true }
        guard overlap else { return false }
        let shared = min(old.1, live.1) - max(old.0, live.0)
        let union = max(old.1, live.1) - min(old.0, live.0)
        return shared > 0 && union > 0 && shared * 2 >= union
    }

    // MARK: Rows

    /// The run a backed-up recap was written by. FGT4: when a later cleanup removed it, it comes back
    /// from the backup (without its job) while its id is still free, so the recap can be restored.
    private static func run(_ db: Database, _ s: Database, _ id: Int64?, target: String) throws -> Bool {
        guard let id else { return false }
        if try exists(db, "run", id) { return true }
        guard let row = try Row.fetchOne(s, sql: "SELECT * FROM run WHERE id=? AND target=?", arguments: [id, target]) else { return false }
        var values = columns(row, dropping: [])
        values["job_id"] = .null
        try insert(db, table: "run", values)
        return true
    }

    private static func exists(_ db: Database, _ table: String, _ value: DatabaseValueConvertible?, column: String = "id") throws -> Bool {
        guard let value else { return false }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE \(column)=?)", arguments: [value]) ?? false
    }
    private static func columns(_ row: Row, dropping: Set<String>) -> [String: DatabaseValue] {
        var values: [String: DatabaseValue] = [:]
        for column in row.columnNames where !dropping.contains(column) { values[column] = row[column] as DatabaseValue }
        return values
    }
    /// Only columns the live table has (the backup was migrated to this build's schema when opened).
    private static func live(_ db: Database, _ table: String, _ values: [String: DatabaseValue]) throws -> [(String, DatabaseValue)] {
        let known = Set(try db.columns(in: table).map(\.name))
        return values.filter { known.contains($0.key) }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    private static func insert(_ db: Database, table: String, _ values: [String: DatabaseValue]) throws {
        let pairs = try live(db, table, values)
        try db.execute(sql: "INSERT INTO \(table)(\(pairs.map(\.0).joined(separator: ","))) VALUES(\(pairs.map { _ in "?" }.joined(separator: ",")))",
                       arguments: StatementArguments(pairs.map(\.1)))
    }
    private static func upsert(_ db: Database, table: String, _ values: [String: DatabaseValue], conflict: [String]) throws {
        let pairs = try live(db, table, values)
        let updates = pairs.map(\.0).filter { !conflict.contains($0) }.map { "\($0)=excluded.\($0)" }.joined(separator: ",")
        try db.execute(sql: """
            INSERT INTO \(table)(\(pairs.map(\.0).joined(separator: ","))) VALUES(\(pairs.map { _ in "?" }.joined(separator: ",")))
            ON CONFLICT(\(conflict.joined(separator: ","))) DO UPDATE SET \(updates)
            """, arguments: StatementArguments(pairs.map(\.1)))
    }
}

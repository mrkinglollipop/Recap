import Foundation
import GRDB

/// The one processing refresh (decision 7). R7 names no identifier; P9 adds its batch deadlines
/// to the same `earliestBeginDate`.
enum ProcessingRefresh {
    static let identifier = RecapIdentity.id("processing.refresh")
    /// BLZ7: how soon the next refresh is requested when a pass stopped with work left (its
    /// background task expired, or it threw), or when the store could not be read. iOS treats
    /// it as the earliest begin date and may start the task later.
    static let resumeDelay: Int64 = 15 * 60_000
}

/// Requests the system's background refresh. The app uses `BGTaskScheduler`; tests use a fake.
protocol ProcessingRefreshScheduling: AnyObject {
    /// One `BGAppRefreshTaskRequest` no earlier than `earliest`; a new one replaces the pending one.
    func submit(earliest: Date)
    /// Cancels the pending request, if any.
    func cancel()
}

enum RollupJobs {
    /// A finished week is written once, plus at most one more write for recaps that land after that.
    /// This is the maximum number of week requests from the week's end on.
    static let weekWritesAfterEnd = 2

    /// Week requests bought for `key` from `since` on: on their way, or sent at least once. A job
    /// retired before it was sent (a settings change, a revision bump) bought nothing.
    static func weekWrites(_ db: Database, key: String, since: Int64) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM job j WHERE j.kind='week' AND j.target=? AND j.created_at>=?
              AND (j.state IN ('queued','sending','batched','received') OR EXISTS(SELECT 1 FROM job_attempt a WHERE a.job_id=j.id))
            """, arguments: [key, since]) ?? 0
    }

    /// Background wake while extraction settles. Active work always holds a paid rollup;
    /// held and failed work does not, and may refresh normally if it later lands.
    static let settlementGrace: Int64 = 2 * 60 * 60_000

    static func extractionPending(_ db: Database, key: String, timeZone: TimeZone, now: Int64) throws -> Bool {
        let days = RollupScopes.kind(of: key) == "week" ? (RollupScopes.days(ofWeek: key, timeZone: timeZone) ?? []) : [key]
        for day in days {
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM job j JOIN conversation c ON CAST(c.id AS TEXT)=j.target
                  WHERE j.kind='extract' AND j.desired=1 AND j.state IN ('queued','sending','batched','received')
                    AND c.state!='merged' AND c.day=?)
                """, arguments: [day]) == true { return true }
        }
        return false
    }

    /// Decision 3, for a scope whose input is empty: its `summary` row goes (an older rollup may
    /// quote an item the owner has since dropped) and a passed `due_at` is cleared. Nothing is
    /// written when there is no summary and `due_at` is NULL or still ahead.
    @discardableResult
    static func clearEmpty(_ db: Database, key: String, now: Int64) throws -> Bool {
        try db.execute(sql: "DELETE FROM summary WHERE scope=? AND scope_key=?", arguments: [RollupScopes.kind(of: key), key])
        let deleted = db.changesCount > 0
        if RollupScopes.kind(of: key) == "day" {
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0 WHERE scope_key=?", arguments: [key])
        }
        try db.execute(sql: "UPDATE rollup_input SET due_at=NULL WHERE scope_key=? AND due_at IS NOT NULL AND due_at<=?", arguments: [key, now])
        return deleted || db.changesCount > 0
    }
}

/// SCAN1: which days and weeks changed since the scheduler last looked. SQLite triggers write the marker,
/// so every write path is covered, including ones that never call `bumpScopes` (an item edit, a recap's
/// text, a raw repair). A trigger records the conversation's day; the scheduler maps a day to its ISO week.
/// It also keeps a week here itself while that week is waiting on time (its 30 minutes, its end, extraction,
/// a request in flight), so it is looked at again without a new edit. Derived bookkeeping: never in a
/// snapshot, never shown.
enum RollupTouch {
    static let migration = "scan1-rollup-touch"
    /// Watches exactly what a week's content fingerprint reads (`RollupInputBuilder.contentFingerprint`
    /// and the conversation filter of `collect`), plus a week summary removed, any scope revision bump, and a
    /// day or week request changing state (agy audit: a request retired unsent frees the write it held).
    static func migrate(_ db: Database) throws {
        // Each statement checks for the key itself rather than relying on OR IGNORE: SQLite
        // replaces a trigger's conflict clause with the firing statement's, and an upsert on
        // `rollup_input` (`bumpScopes`) would then abort on a key already marked.
        func mark(_ keys: String) -> String {
            "INSERT INTO rollup_touch(scope_key) SELECT k FROM (\(keys)) WHERE k IS NOT NULL AND k NOT IN (SELECT scope_key FROM rollup_touch);"
        }
        func day(_ id: String, when: String = "1") -> String { mark("SELECT day AS k FROM conversation WHERE id=\(id) AND \(when)") }
        try db.execute(sql: """
            CREATE TABLE rollup_touch (scope_key TEXT NOT NULL PRIMARY KEY);
            CREATE TRIGGER rollup_touch_conversation_i AFTER INSERT ON conversation BEGIN
              \(mark("SELECT NEW.day AS k")) END;
            CREATE TRIGGER rollup_touch_conversation_u AFTER UPDATE OF day,state,start_time,end_time,ambient,import_id ON conversation BEGIN
              \(mark("SELECT OLD.day AS k UNION SELECT NEW.day")) END;
            CREATE TRIGGER rollup_touch_conversation_d AFTER DELETE ON conversation BEGIN
              \(mark("SELECT OLD.day AS k")) END;
            CREATE TRIGGER rollup_touch_summary_i AFTER INSERT ON summary WHEN NEW.scope='conversation' BEGIN
              \(day("CAST(NEW.scope_key AS INTEGER)")) END;
            CREATE TRIGGER rollup_touch_summary_u AFTER UPDATE OF scope,scope_key,body,run_id ON summary
              WHEN OLD.scope='conversation' OR NEW.scope='conversation' BEGIN
              \(day("CAST(OLD.scope_key AS INTEGER)", when: "OLD.scope='conversation'"))
              \(day("CAST(NEW.scope_key AS INTEGER)", when: "NEW.scope='conversation'")) END;
            CREATE TRIGGER rollup_touch_summary_d AFTER DELETE ON summary WHEN OLD.scope IN ('conversation','week') BEGIN
              \(day("CAST(OLD.scope_key AS INTEGER)", when: "OLD.scope='conversation'"))
              \(mark("SELECT OLD.scope_key AS k WHERE OLD.scope='week'")) END;
            CREATE TRIGGER rollup_touch_item_i AFTER INSERT ON item BEGIN
              \(day("NEW.conversation_id")) END;
            CREATE TRIGGER rollup_touch_item_u AFTER UPDATE OF kind,text,person_id,thread_id,conversation_id,owner_state,dup_of ON item BEGIN
              \(mark("SELECT day AS k FROM conversation WHERE id IN (OLD.conversation_id, NEW.conversation_id)")) END;
            CREATE TRIGGER rollup_touch_item_d AFTER DELETE ON item BEGIN
              \(day("OLD.conversation_id")) END;
            CREATE TRIGGER rollup_touch_rollup_input_i AFTER INSERT ON rollup_input BEGIN
              \(mark("SELECT NEW.scope_key AS k")) END;
            CREATE TRIGGER rollup_touch_rollup_input_u AFTER UPDATE OF rev ON rollup_input BEGIN
              \(mark("SELECT NEW.scope_key AS k")) END;
            CREATE TRIGGER rollup_touch_job_u AFTER UPDATE OF state ON job WHEN NEW.kind IN ('day','week') AND NEW.state!=OLD.state BEGIN
              \(mark("SELECT NEW.target AS k")) END;
            """)
    }
}

/// When rollups are built (flow 8, R7). The transport calls `pass()` after it applies and before
/// each pick, so an extraction that just applied can queue its day in the same pass, and
/// `refresh()` after each pass. It is never called while "On-device only" is on (the transport's
/// pick loop does not run then), so it then queues nothing, clears no `due_at` and fires no hook
/// (decision 12).
///
/// A scope is stale when its rendered inputs differ from its successful summary's fingerprint.
/// - Days and weeks are queued at most once every 30 minutes, measured from the last attempt.
///   A new recap does not immediately queue its day. The day is rewritten when the owner opens the
///   app and it changed since its last write (`noteOwnerOpened`), at its 21:00 due time, and otherwise
///   at most once per 30 minutes. `refresh()` wakes the app when a held write comes free, so the last
///   recap of the day still reaches Today.
/// - Active extraction (including a device run's redo) holds a scope until that work lands.
/// - A talk still open holds its day for its first 30 minutes; after that the day is written
///   from what has closed, at most once per 30 minutes while it stays open (SPK3).
/// - A passed `due_at` builds at the first chance, even inside the 30 minutes, until it has been
///   served: an attempt for the target started or ended at or after `due_at` (decision 10).
/// - A week is written once it is over (from 00:00 local on the next Monday), never while it runs.
///   Late recaps for a finished week buy at most one more write (`RollupJobs.weekWritesAfterEnd`),
///   not one per recap. `requestWeek` (no caller in the app) still builds on request.
/// - A job already on its way, done, or failed at the current key is left alone: a failed
///   rollup keeps its key until the revision moves or the owner retries (decision 11).
/// - A current scope whose due time passed has `due_at` cleared, and a day fires P18's hook
///   (decision 2). An empty scope runs decision 3.
/// Clock and zone are injected; "21:00 local" is the store's zone (`RollupScopes`).
///
/// SCAN1: a pass looks only at days with an event (a new recap, a passed due time, a write still owed)
/// and weeks that `RollupTouch` marks. The safety net is a full scan on the first pass after launch,
/// once a day after that, and after a settings change, so a missed marker costs at most a day.
final class RollupScheduler {
    static let interval: Int64 = 30 * 60_000
    /// SCAN1: the longest a pass goes without reading every scope.
    static let fullScanInterval: Int64 = 24 * 60 * 60_000

    let queue: ProcessingQueue
    private let settings: () -> ConversationBuilder.JobSettings
    private let now: () -> Int64
    private let refresher: ProcessingRefreshScheduling?
    /// App-owned, non-content refresh deadline (OpenRouter credit); tests default to none.
    var additionalRefresh: () -> Int64? = { nil }
    /// Set by `noteOwnerOpened`, taken by the next `pass()`: that one pass may write each day
    /// whose recaps changed since its last write, inside the 30 minutes.
    private var opened = false
    private let openedLock = NSLock()
    /// SCAN1: when the last full scan ran, and under which settings. Read and written only inside
    /// the pass's write transaction, which the database serializes.
    private var lastFullScan: Int64?
    private var lastSettings: ConversationBuilder.JobSettings?
    /// SCAN1: weeks whose due time passed and that settled without clearing it (a failed request,
    /// writes spent), with that due time. Between full scans they are not read again until marked.
    private var settledPastDue: [String: Int64] = [:]
    /// What the last pass looked at, for tests and diagnostics.
    struct ScanReport: Equatable { var full = false; var scopes: [String] = [] }
    private(set) var lastScan = ScanReport()

    init(queue: ProcessingQueue, settings: @escaping () -> ConversationBuilder.JobSettings,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         refresher: ProcessingRefreshScheduling? = nil) {
        self.queue = queue; self.settings = settings; self.now = now; self.refresher = refresher
    }

    /// `settled`: a week whose outcome nothing but a new edit (or a full scan) can change, so its
    /// marker goes. `none` keeps a week's marker: it waits on time or on work in flight.
    private enum Decision { case none, settled, queued, dayDue }

    /// The owner opened the app: the next pass rewrites a day whose
    /// recaps changed since its last write, even inside the 30 minutes. One open, one such pass.
    func noteOwnerOpened() {
        openedLock.lock(); opened = true; openedLock.unlock()
    }

    private func takeOpened() -> Bool {
        openedLock.lock(); defer { opened = false; openedLock.unlock() }
        return opened
    }

    /// One transaction over every scope; P18's hook fires after it commits. Returns the number
    /// of rollup generations queued.
    @discardableResult
    func pass() throws -> Int {
        let stamp = now()
        let ownerOpened = takeOpened()
        var due: [String] = []
        // Kept in memory only once the write commits, so a failed or retried write leaves them as they were.
        var full = false, used: ConversationBuilder.JobSettings?, scanned: [String] = []
        var looked: [String] = [], settledNow: [String: Int64] = [:]
        let skip = settledPastDue
        let queued = try queue.store.database.queue.write { db -> Int in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("rollup_scan", cost) }
            due = []; full = false; used = nil; scanned = []; looked = []; settledNow = [:]
            // FGT2: while a delete's held rewrites wait for the backup restore, no day or week is written
            // from the blanked recaps (it would be bought again after the restore).
            if try RecapRecovery.pending(db) { return 0 }
            let settings = self.settings()
            used = settings
            var count = 0
            full = (lastFullScan.map { stamp - $0 >= Self.fullScanInterval || stamp < $0 } ?? true) || lastSettings != settings
            // SCAN1: between full scans the two repairs below only look at marked days.
            let touchedDays = full ? "" : " AND c.day IN (SELECT scope_key FROM rollup_touch)"
            let touchedRows = full ? "" : " AND rollup_input.scope_key IN (SELECT scope_key FROM rollup_touch)"
            // A day recorded before rollups existed has recaps but no `rollup_input` row, so it
            // would read "Not written yet" forever. Give it a row (no due time, no hook); it is
            // then written once, like any day without a summary (RFR1 audit).
            try db.execute(sql: """
                INSERT OR IGNORE INTO rollup_input(scope_key,rev,dirty_recap)
                SELECT DISTINCT c.day,0,1 FROM conversation c
                JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE \(DayLine.countedConversation) AND c.day IS NOT NULL\(touchedDays)
                  AND NOT EXISTS(SELECT 1 FROM rollup_input r WHERE r.scope_key=c.day)
                """)
            // A pre-AIQ1 row may already exist with the new column's default. If conversation
            // recaps exist but the day has never been written, it is dirty exactly once. A day
            // with a request in flight, or one already attempted, is not: re-dirtying it on every
            // pass would turn an edit that drains its request into an immediate re-buy. The
            // attempted case is owed through `retryingDay` under the 30-minute rule instead.
            try db.execute(sql: """
                UPDATE rollup_input SET dirty_recap=1 WHERE dirty_recap=0\(touchedRows)
                  AND NOT EXISTS(SELECT 1 FROM summary d WHERE d.scope='day' AND d.scope_key=rollup_input.scope_key)
                  AND NOT EXISTS(SELECT 1 FROM job j WHERE j.kind='day' AND j.target=rollup_input.scope_key
                    AND (j.state IN ('queued','sending','batched','received') OR EXISTS(SELECT 1 FROM job_attempt a WHERE a.job_id=j.id)))
                  AND EXISTS(SELECT 1 FROM conversation c JOIN summary s
                    ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                    WHERE c.day=rollup_input.scope_key AND \(DayLine.countedConversation))
                """)
            // FGT4: days whose recaps still wait for a backup or for the owner are not written from blanks.
            let blocked = try RecapRecovery.blockedDays(db)
            let rows = try full ? Row.fetchAll(db, sql: "SELECT scope_key,rev,due_at FROM rollup_input ORDER BY scope_key")
                                : marked(db, now: stamp, skip: skip)
            var waiting = Set<String>()
            for row in rows {
                let key: String = row["scope_key"]
                let week = RollupScopes.kind(of: key) == "week"
                if RecapRecovery.blocks(key, blocked, timeZone: queue.store.timeZone) {
                    if week { waiting.insert(key) }
                    continue
                }
                let decision = try consider(db, key: key, rev: row["rev"], due: row["due_at"], settings: settings, now: stamp, requested: false, opened: ownerOpened)
                if week && decision != .settled { waiting.insert(key) }
                if week { looked.append(key) }
                if week && decision == .settled,
                   let left = try Int64.fetchOne(db, sql: "SELECT due_at FROM rollup_input WHERE scope_key=?", arguments: [key]), left <= stamp {
                    settledNow[key] = left
                }
                switch decision {
                case .queued: count += 1
                case .dayDue: due.append(key)
                case .none, .settled: break
                }
            }
            // A week still waiting keeps its marker, so the next pass looks again. Every other marker
            // is spent, including one this pass's own revision bump wrote: a day acts on its own
            // events, and a settled week waits for a new edit. Only real changes are written.
            let marks = Set(try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_touch"))
            for key in marks.subtracting(waiting) { try db.execute(sql: "DELETE FROM rollup_touch WHERE scope_key=?", arguments: [key]) }
            for key in waiting.subtracting(marks) { try db.execute(sql: "INSERT INTO rollup_touch(scope_key) VALUES(?)", arguments: [key]) }
            scanned = rows.map { $0["scope_key"] as String }
            return count
        }
        if full, let used { lastFullScan = stamp; lastSettings = used }
        if used != nil { lastScan = ScanReport(full: full, scopes: scanned) }
        var kept = full ? [:] : settledPastDue
        for key in looked { kept[key] = nil }
        settledPastDue = kept.merging(settledNow) { $1 }
        for day in due { queue.onDayDue?(day) }
        return queued
    }

    /// SCAN1: the scopes a pass between full scans looks at, in key order. A day only acts on its
    /// own events (`consider`): a new recap (`dirty_recap`), a passed due time, or a write a failed
    /// or drained request still owes. A week is looked at when one of its days or the week itself is
    /// marked, or its due time has passed and it has not already settled with that due time (`skip`).
    private func marked(_ db: Database, now stamp: Int64, skip: [String: Int64]) throws -> [Row] {
        let zone = queue.store.timeZone
        var weeks = Set<String>()
        for key in try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_touch") {
            if RollupScopes.kind(of: key) == "week" { weeks.insert(key) } else if let week = RollupScopes.week(ofDay: key, timeZone: zone) { weeks.insert(week) }
        }
        let days = try Row.fetchAll(db, sql: """
            SELECT r.scope_key,r.rev,r.due_at FROM rollup_input r WHERE r.scope_key NOT LIKE '%-W%' AND (r.dirty_recap=1 OR r.due_at<=?
              OR EXISTS(SELECT 1 FROM job j WHERE j.kind='day' AND j.target=r.scope_key AND j.input_rev<=r.rev
                AND j.state IN ('failed','superseded') AND EXISTS(SELECT 1 FROM job_attempt a WHERE a.job_id=j.id)
                AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='day' AND s.scope_key=j.target AND s.input_rev>=j.input_rev)))
            """, arguments: [stamp])
        let weekRows = try Row.fetchAll(db, sql: "SELECT scope_key,rev,due_at FROM rollup_input WHERE scope_key LIKE '%-W%'")
            .filter { row in
                let key: String = row["scope_key"]
                if weeks.contains(key) { return true }
                guard let due = row["due_at"] as Int64?, due <= stamp else { return false }
                return skip[key] != due
            }
        return (days + weekRows).sorted { ($0["scope_key"] as String) < ($1["scope_key"] as String) }
    }

    /// On demand (for later callers; no UI in P8): queues the week now when its summary is
    /// missing or behind, ignoring the 30-minute rule and the due time. A failed job at the
    /// current key stays failed (decision 11). Returns true when a generation was queued.
    @discardableResult
    func requestWeek(_ key: String) throws -> Bool {
        guard RollupScopes.kind(of: key) == "week", RollupScopes.days(ofWeek: key, timeZone: queue.store.timeZone) != nil else { return false }
        let stamp = now()
        return try queue.store.database.queue.write { db -> Bool in
            guard let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [key]) else { return false }
            let due = try Int64.fetchOne(db, sql: "SELECT due_at FROM rollup_input WHERE scope_key=?", arguments: [key])
            return try consider(db, key: key, rev: rev, due: due, settings: settings(), now: stamp, requested: true) == .queued
        }
    }

    /// After each pass: one refresh request at the earliest future `due_at`, or none at all.
    /// BLZ7: a pass that `stopped` with work left (expiration, or an error) also asks for one
    /// `ProcessingRefresh.resumeDelay` from now, and a store that cannot be read asks for that
    /// instead of cancelling, so the chain of background refreshes never silently ends.
    func refresh(stopped: Bool = false) {
        guard let refresher else { return }
        let stamp = now()
        let resume = stopped ? stamp + ProcessingRefresh.resumeDelay : nil
        let next: Int64?
        do {
            next = try nextWake(after: stamp, resume: resume)
        } catch {
            HeatActivity.count(BackgroundRetryDiagnostics.rollupFallback)
            let failure = error as? BackgroundRetryDiagnostics.ReadFailure
            BackgroundRetryDiagnostics.record(failure?.operation ?? "rollup_wake_store", failure?.underlying ?? error, dataErrorsOnly: false)
            next = stamp + ProcessingRefresh.resumeDelay
        }
        if let next { refresher.submit(earliest: Date(timeIntervalSince1970: Double(next) / 1000)) } else { refresher.cancel() }
    }

    /// The actual deadline reads, without the scheduler's read-failure fallback.
    func nextWake(after stamp: Int64, resume: Int64? = nil) throws -> Int64? {
        var operation = "rollup_wake_store"
        do {
            return try queue.store.database.queue.read { db in
                operation = "rollup_due"
                // P9: the earlier of the rollup due time and the batch worker's next deadline.
                let due = try Int64.fetchOne(db, sql: "SELECT MIN(due_at) FROM rollup_input WHERE due_at>?", arguments: [stamp])
                // Installations upgraded from the Sunday-21:00 rule can still have that persisted
                // deadline. Include the authoritative Monday boundary until the week is over; a
                // stale legacy due_at must not strand the one post-week write while the app sleeps.
                operation = "rollup_week_boundary"
                let weekEnd = try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input WHERE scope_key LIKE '____-W__'")
                    .compactMap { RollupScopes.weekEnd($0, timeZone: queue.store.timeZone) }
                    .filter { $0 > stamp }
                    .min()
                operation = "batch_deadline"
                let batch = try BatchDeadlines.next(db, now: stamp)
                operation = "server_recap_poll"
                let serverRecap = try ProcessingQueue.nextServerRecapPoll(db, after: stamp)
                // SPK3: a recap held for speaker labels must still go out by its limit while the
                // app sleeps; diarization does not run in the background, so wake at the limit.
                operation = "speaker_hold_deadline"
                let speakers = try SpeakerHold.nextDeadline(db, now: stamp)
                // A passed due_at waits up to the grace for extraction to settle. A week is never written
                // before it is over (`consider`), so its grace runs from the later of due_at and the week's
                // end: a legacy Sunday-21:00 due_at, or one saved in another time zone, still gets its
                // settlement wake after the Monday boundary, and none before it.
                operation = "rollup_settlement"
                let settlement = try Row.fetchAll(db, sql: "SELECT scope_key,due_at FROM rollup_input WHERE due_at<=?", arguments: [stamp])
                    .map { row -> Int64 in
                        let key: String = row["scope_key"], due: Int64 = row["due_at"]
                        let end = RollupScopes.kind(of: key) == "week" ? RollupScopes.weekEnd(key, timeZone: queue.store.timeZone) : nil
                        return max(due, end ?? due) + RollupJobs.settlementGrace
                    }
                    .filter { $0 > stamp }
                    .min()
                // A day held by the 30-minute rule is written when the rule frees it, even with the app closed.
                operation = "rollup_held_day"
                let heldDay = try Int64.fetchOne(db, sql: """
                    SELECT MIN(latest + ?) FROM (SELECT MAX(a.started_at) AS latest FROM rollup_input r
                      JOIN job j ON j.kind='day' AND j.target=r.scope_key JOIN job_attempt a ON a.job_id=j.id
                      WHERE r.dirty_recap=1 GROUP BY r.scope_key) held WHERE latest + ? > ?
                    """, arguments: [Self.interval, Self.interval, stamp])
                return [due, weekEnd, settlement, heldDay, batch, speakers, serverRecap, additionalRefresh(), resume].compactMap { $0 }.min()
            }
        } catch {
            throw BackgroundRetryDiagnostics.ReadFailure(operation: operation, underlying: error)
        }
    }

    private func consider(_ db: Database, key: String, rev: Int64, due: Int64?, settings: ConversationBuilder.JobSettings,
                          now stamp: Int64, requested: Bool, opened: Bool = false) throws -> Decision {
        let kind = RollupScopes.kind(of: key)
        // A failed/superseded day still owes the write purchased by its recap event. Its dirty
        // marker was cleared when that generation was queued, so let it reach the attempt guard
        // until a result has actually been built at or after that generation's revision. This
        // includes a request drained as stale because an edit moved the revision while it was
        // out: the recap event was never written, so it is retried under the 30-minute rule
        // (never at once, and never forgotten).
        let retryingDay = try kind == "day" && (Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job j WHERE j.kind='day' AND j.target=? AND j.input_rev<=?
              AND j.state IN ('failed','superseded')
              AND EXISTS(SELECT 1 FROM job_attempt a WHERE a.job_id=j.id)
              AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='day' AND s.scope_key=j.target AND s.input_rev>=j.input_rev))
            """, arguments: [key, rev]) ?? false)
        // A talk still in progress briefly holds its day, so one write covers it once it closes.
        // SPK3: only briefly. A pendant that keeps a talk open for hours (a long drive, a meeting,
        // the TV) used to hold the day that long, so Today kept a morning-only summary all
        // afternoon. Once the open talk is older than the 30-minute interval, the day is written
        // from the closed conversations, at most once per interval while the talk stays open.
        if !requested, kind == "day",
           let openSince = try Int64.fetchOne(db, sql: "SELECT MIN(start_time) FROM conversation WHERE day=? AND state='open'", arguments: [key]) {
            if stamp - openSince < Self.interval { return .none }
            if let last = try Int64.fetchOne(db, sql: """
                SELECT MAX(a.started_at) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.kind='day' AND j.target=?
                """, arguments: [key]), stamp - last < Self.interval { return .none }
        }
        // A day is an event-driven rollup: only a newly applied/removed conversation recap (or an
        // owner request) may buy a call. Span growth, naming, topics, and item edits can change the
        // fingerprint, but wait for the next recap event instead of generating by themselves.
        let dirty = try kind == "day" && Bool.fetchOne(db, sql: "SELECT dirty_recap FROM rollup_input WHERE scope_key=?", arguments: [key]) == true
        if !requested, kind == "day", !retryingDay, !dirty {
            // Evening delivery is not a generation event. Serve its hook against the currently
            // stored day without letting unrelated fingerprint changes buy a replacement. Like a
            // build, it waits while extraction drains or a day request is still on its way: that
            // request's apply serves the delivery with the finished day.
            if let due, due <= stamp {
                if try RollupJobs.extractionPending(db, key: key, timeZone: queue.store.timeZone, now: stamp) { return .none }
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM job WHERE kind='day' AND target=? AND desired=1
                      AND state IN ('queued','sending','batched','received'))
                    """, arguments: [key]) == true { return .none }
                try db.execute(sql: "UPDATE rollup_input SET due_at=NULL WHERE scope_key=?", arguments: [key])
                return .dayDue
            }
            return .none
        }
        let passed = due.map { $0 <= stamp } ?? false
        let served = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job_attempt a JOIN job j ON j.id=a.job_id
              WHERE j.kind=? AND j.target=? AND (a.started_at>=? OR a.ended_at>=?))
            """, arguments: [kind, key, due ?? Int64.max, due ?? Int64.max]) ?? false
        let delivery = passed && !served
        // Keep due_at pending while the wave drains; the final revision still gets the due
        // delivery (including its hook), without buying intermediate rollups.
        if try RollupJobs.extractionPending(db, key: key, timeZone: queue.store.timeZone, now: stamp) { return .none }
        guard let material = try RollupInputBuilder.collect(db, key: key, timeZone: queue.store.timeZone) else { return .settled }
        if material.isEmpty {
            try RollupJobs.clearEmpty(db, key: key, now: stamp)
            return .settled
        }
        let template = kind == "day" ? try RecapTemplates.dayOutline(db, key: key) : nil
        let fingerprint = RollupInputBuilder.fingerprint(material, timeZone: queue.store.timeZone, template: template)
        let built = try Int64.fetchOne(db, sql: "SELECT input_rev FROM summary WHERE scope=? AND scope_key=?", arguments: [kind, key])
        let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM summary WHERE scope=? AND scope_key=?", arguments: [kind, key])
        let previous = try run.flatMap { try RefreshInputs.built(db, scope: key, run: $0) }
        // Audit 2 #16: a week's rendering carries the phone's current zone and current names, so a
        // trip or a rename changed the fingerprint of every past week at once and re-bought them
        // all. A week whose content is what its summary was built from is current; the new names
        // go in with its next real change. An owner request still rebuilds it.
        let content = kind == "week" ? RollupInputBuilder.contentFingerprint(material) : nil
        let savedContent = try run.flatMap { try RefreshInputs.builtContent(db, scope: key, run: $0) }
        let sameContent = !requested && content != nil && savedContent == content
        if previous == fingerprint || sameContent || (previous == nil && built.map { rev <= $0 } == true) {
            // Saved before #16 (or before fingerprints): record it now, while the input matches.
            if let run, previous == nil || (content != nil && savedContent == nil) {
                try RefreshInputs.saveBuilt(db, scope: key, run: run, fingerprint: fingerprint, content: content)
            }
            if let built, built < rev {
                try db.execute(sql: "UPDATE summary SET input_rev=? WHERE scope=? AND scope_key=?", arguments: [rev, kind, key])
            }
            // The stored day already reflects this input, so the recap event is consumed. A
            // lingering marker would let a later unrelated edit buy a refresh (v2 step 11).
            if kind == "day" { try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0 WHERE scope_key=?", arguments: [key]) }
            // Current (decision 2): no request; a passed due time is served now.
            guard passed else { return .settled }
            try db.execute(sql: "UPDATE rollup_input SET due_at=NULL WHERE scope_key=?", arguments: [key])
            return kind == "day" ? .dayDue : .settled
        }
        // An unrelated revision bump while a request is in flight cannot retire it or buy
        // another copy. Apply records the latest revision if its exact input still matches.
        var needsRevision = previous != nil && built.map { $0 >= rev } == true
        for row in try Row.fetchAll(db, sql: "SELECT generation,input_rev,request_body,state FROM job WHERE kind=? AND target=? AND desired=1 AND state IN ('queued','sending','batched','received','failed') AND request_body IS NOT NULL", arguments: [kind, key]) {
            let generation: String = row["generation"]
            let source = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: ["rollup.fingerprint." + generation])
            if source == fingerprint || (RefreshInputs.userInput(row["request_body"]).map(RefreshInputs.hash) == fingerprint) {
                return (row["state"] as String) == "failed" ? .settled : .none
            }
            if (row["input_rev"] as Int64) >= rev { needsRevision = true }
        }
        // Names and recap text can also change without a broad scope bump. A changed
        // fingerprint must get a new generation key even then.
        if needsRevision {
            try db.execute(sql: "UPDATE rollup_input SET rev=rev+1 WHERE scope_key=?", arguments: [key])
            return try consider(db, key: key, rev: rev + 1, due: due, settings: settings, now: stamp, requested: requested, opened: opened)
        }
        let wanted = settings.forKind(kind)
        let key1 = ConversationBuilder.jobKeys(kind: kind, target: key, part: 1, inputRev: rev, settings: wanted).key
        if let state = try String.fetchOne(db, sql: "SELECT state FROM job WHERE job_key=?", arguments: [key1]),
           state != "superseded", !(retryingDay && state == "failed") {
            if requested && state == "queued" {
                try db.execute(sql: "UPDATE job SET reason='improve' WHERE job_key=? AND reason='stale'", arguments: [key1])
            }
            // Queued, on its way, received, done, or failed (decision 11). Only work in flight can still move.
            return state == "done" || state == "failed" ? .settled : .none
        }
        // A template-only contract bump keeps stored day/week requests and failures at the
        // same revision. It must not buy another generation or reset a failed job's limits.
        if !retryingDay, let prior = try Row.fetchOne(db, sql: """
            SELECT * FROM job WHERE kind=? AND target=? AND input_rev=? AND desired=1
              AND state NOT IN ('superseded','done') ORDER BY id DESC LIMIT 1
            """, arguments: [kind, key, rev]).map(ProcessingQueue.Job.init), ProcessingQueue.matches(prior, settings) {
            if requested && prior.state == "queued" && prior.reason == "stale" {
                try db.execute(sql: "UPDATE job SET reason='improve' WHERE id=?", arguments: [prior.id])
            }
            return prior.state == "failed" ? .settled : .none
        }
        // A week is written once it is over, never during it. A finished week with a write and a follow-up
        // for late recaps buys nothing more.
        if !requested && kind == "week" {
            let hasSummary = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='week' AND scope_key=?)", arguments: [key]) == true
            guard let end = RollupScopes.weekEnd(key, timeZone: queue.store.timeZone) else { return .settled }
            guard stamp >= end else { return .none }
            // A finished week with its writes spent stays as it is until a new edit or a full scan.
            guard try !hasSummary || RollupJobs.weekWrites(db, key: key, since: end) < RollupJobs.weekWritesAfterEnd else { return .settled }
        }
        // A new recap does not immediately queue its day. Days and weeks are written at most once per 30 minutes.
        // Exceptions: the due time (21:00 for a day) and a day with a new recap in the pass right after the owner opens the app.
        if !requested && !delivery && !(opened && kind == "day" && dirty) {
            if let last = try Int64.fetchOne(db, sql: """
                SELECT MAX(a.started_at) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.kind=? AND j.target=?
                """, arguments: [kind, key]), stamp - last < Self.interval { return .none }
        }
        try ExtractionJobs.queue(db, kind: kind, target: key, rev: rev, reason: requested ? "improve" : "stale", settings: wanted, now: stamp)
        if kind == "day" {
            // Clear the event we just consumed, not a later event that may arrive while this
            // request is in flight. clearEmpty also clears its consumed event.
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0 WHERE scope_key=?", arguments: [key])
        }
        return .queued
    }

}

import SwiftUI
import GRDB
import EventKit

/// Reads for Home's day line and the day page. Every read runs off the main actor, behind a
/// generation counter, so a slow read never overwrites a newer one. It counts from SQL and shows
/// the stored rollup; it builds nothing.
@MainActor
final class DayModel: ObservableObject {
    /// The one model of the process, over the app database; inert when storage cannot open (the test host).
    static let shared: DayModel = {
        guard case .success(let storage) = RecapStorage.shared else { return DayModel(store: nil) }
        return DayModel(store: ProcessingStore(database: storage.database))
    }()

    /// Today's counts; nil while today has no conversation, which hides the line.
    @Published private(set) var today: DayLine.Counts?
    @Published private(set) var todayKey: String
    /// TRV1: when each conversation with an eligible hidden reminder started, so day navigation reaches reminder-only days.
    @Published private(set) var reminderStarts: [Date] = []
    /// The page of `pageDay`, once loaded. Only `page(for:)` hands it out, so a page is never shown under another day's key.
    @Published private(set) var page: DayPageContent?
    private(set) var pageDay: String?
    private(set) var loadedDay: String?
    /// How many pages of each day are on screen. When a split view rebuilds its detail column (closing Settings after
    /// Routines, for one), the new page appears before the old one of the same day disappears; only the last one to
    /// leave stops the page, or the new page's read was dropped and it stayed on "Loading day…".
    private var showing: [String: Int] = [:]
    /// The latest reload; a test awaits it after posting a notification.
    private(set) var latest: Task<Void, Never>?

    private let store: ProcessingStore?
    private let clock: () -> Date
    private let locale: Locale
    private let currentTimeZone: () -> TimeZone
    private let interval: Duration
    private var generation = 0
    /// OBS1: the read of the newest reload; a newer reload cancels it before it does more work.
    private var cancelRead: (() -> Void)?
    /// OBS1: the one waiting burst reload. While it waits, further capture/drain commits fold into it.
    private var burst: Task<Void, Never>?
    private let burstDelay: Duration
    private var observers: [NSObjectProtocol] = []
    private let center: NotificationCenter
    private var polling: Task<Void, Never>?
    private let isActive: @MainActor () -> Bool
    /// How the open page's poll waits between reads: `Task.sleep(for: interval)` in the app. A test passes its own
    /// wait so it can run each poll tick itself.
    private let pollWait: @MainActor (Duration) async throws -> Void
    /// Bumped by every Forget notification: a tap whose check started before one never plays.
    private var forgets = 0
    /// Counts the writes that can change a citation's eligibility, inside their transactions.
    private let eligibility: DayEligibility
    private let eligibilityReady: Task<Void, Never>?

    init(store: ProcessingStore?, clock: @escaping () -> Date = { Date() }, center: NotificationCenter = .default,
         locale: Locale = .current, currentTimeZone: @escaping () -> TimeZone = { .current }, pollInterval: Duration = .seconds(30), burstDelay: Duration = .seconds(1.5),
         isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
         pollWait: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.store = store; self.clock = clock; self.center = center; self.locale = locale; self.currentTimeZone = currentTimeZone; interval = pollInterval; self.burstDelay = burstDelay
        self.isActive = isActive; self.pollWait = pollWait
        let eligibility = DayEligibility()
        self.eligibility = eligibility
        eligibilityReady = store.map { store in
            let writer = store.database.queue
            // Home can be building its first scene while processing recovery holds the writer.
            return Task {
                await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
                    writer.asyncWriteWithoutTransaction { db in
                        db.add(transactionObserver: eligibility, extent: .observerLifetime)
                        ready.resume()
                    }
                }
            }
        }
        todayKey = DayLine.dayKey(for: clock(), timeZone: currentTimeZone())
        // No notification marks a rollup being applied, so the page also polls while it is visible.
        let names: [Notification.Name] = [UIApplication.significantTimeChangeNotification, .NSSystemTimeZoneDidChange,
                                          UIApplication.didBecomeActiveNotification,
                                          // CALU1: Coming up reads the calendar live; a calendar change redraws it.
                                          .EKEventStoreChanged]
        for name in names { observe(name) { $0.reload() } }
        // OBS1: capture and drain commits come in bursts, and in the background nobody sees the result.
        for name in [TranscriptsModel.didDrain, TranscriptionCoordinator.didCommitSegment] { observe(name) { $0.reloadSoon() } }
        // A Forget may have removed what the cached page says: drop it, visible or not, before reading again.
        observe(ProcessingForget.didCommit) { $0.forgetCommitted() }
    }
    private func observe(_ name: Notification.Name, _ action: @escaping @MainActor (DayModel) -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            // Posted on the main thread in the app and the tests; hop only when it is not.
            if Thread.isMainThread { MainActor.assumeIsolated { if let self { action(self) } } }
            else { Task { @MainActor in if let self { action(self) } } }
        })
    }
    deinit {
        for observer in observers { center.removeObserver(observer) }
        polling?.cancel()
    }

    /// The loaded page when it is `day`'s, else nil: content is never drawn under another key.
    func page(for day: String) -> DayPageContent? { loadedDay == day ? page : nil }

    /// Forgotten text must never be drawn again: the cached page goes at once, and the generation bump makes
    /// every read already in flight stale, so none of them can bring it back. A failed read afterwards keeps
    /// the empty page.
    func forgetCommitted() {
        forgets += 1
        page = nil; loadedDay = nil
        reload()
    }

    /// OBS1: a reload for a commit notification. Off screen it does nothing (becoming active reloads); on screen,
    /// commits within `burstDelay` of the first share one reload.
    func reloadSoon() {
        guard burst == nil, isActive() else { return }
        let delay = burstDelay
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.burst = nil
            await self.reload().value
        }
        burst = task
        latest = task
    }

    /// Recomputes "today" from the clock, then reads today's counts and the open page.
    @discardableResult
    func reload() -> Task<Void, Never> {
        generation += 1
        let request = generation
        guard let store else { let done = Task<Void, Never> {}; latest = done; return done }
        let now = clock(), locale = locale, day = pageDay, zone = currentTimeZone()
        let eligibilityReady = eligibilityReady
        // OBS1: an older read still running is superseded; it stops at its next step.
        cancelRead?()
        let read = Task.detached(priority: .userInitiated) { () -> (key: String, counts: DayLine.Counts, page: DayPageContent?, reminders: [Date]?)? in
            // Only a reload that can offer citation playback needs to wait for the observer.
            if day != nil { await eligibilityReady?.value }
            // Thread CPU time can only measure synchronous work.
            return HeatActivity.measure("today_reload") {
                guard !Task.isCancelled else { return nil }
                let key = DayLine.dayKey(for: now, timeZone: zone)
                guard let counts = try? DayLine.counts(store: store, day: key, timeZone: zone), !Task.isCancelled else { return nil }
                // A failed reminder read keeps the days already known.
                let reminders = try? store.database.queue.read { db in try DayRemember.reminderStarts(db) }
                var page: DayPageContent?
                if let day {
                    guard !Task.isCancelled,
                          let loaded = try? Self.loadPage(store: store, day: day, now: now, locale: locale, timeZone: zone) else { return nil }
                    page = loaded
                }
                return (key, counts, page, reminders)
            }
        }
        cancelRead = { read.cancel() }
        let task = Task { [weak self] in
            // A failed read keeps what is shown (nothing, after a Forget) and shows nothing new.
            guard let result = await read.value, let self, request == self.generation else { return }
            self.todayKey = result.key
            self.today = result.counts.conversations > 0 ? result.counts : nil
            if let reminders = result.reminders, reminders != self.reminderStarts { self.reminderStarts = reminders }
            if let page = result.page, let day, self.pageDay == day { self.page = page; self.loadedDay = day }
        }
        latest = task
        return task
    }

    /// Week look-back: one week, read off the main actor; nil when storage is closed or the read fails. It reads only
    /// what is stored and queues nothing.
    func week(_ key: String) async -> WeekPageContent? {
        guard let store else { return nil }
        let now = clock(), locale = locale, zone = currentTimeZone()
        return await Task.detached(priority: .userInitiated) {
            try? WeekPage.load(store: store, week: key, now: now, locale: locale, timeZone: zone)
        }.value
    }

    /// The page for a day key: the header from SQL counts, the paragraph and sections from the stored
    /// day rollup, if any. Throws when a read fails.
    nonisolated static func loadPage(store: ProcessingStore, day: String, now: Date, locale: Locale, timeZone: TimeZone = .current,
                                     events: (Date, TimeZone) -> [DayComingUp.Event] = { DayComingUp.calendarEvents(now: $0, timeZone: $1) }) throws -> DayPageContent {
        let counts = try DayLine.counts(store: store, day: day, timeZone: timeZone)
        var rollup: (paragraph: String, sections: [DayPageContent.Section])?
        var remember: [DayPageContent.Remembered] = []
        var alsoNoted: [DayPageContent.Remembered] = []
        var rollupRemember: [DayPageContent.Remembered] = []
        if let stored = try RollupStore(store: store).day(day) {
            // The moments are checked inside one read: the database handle never leaves it.
            let read = try store.database.queue.read { db -> ([DayPageContent.Section], [DayPageContent.Remembered]) in
                let checked = try DayMoments(db, day: day, runID: stored.runID, timeZone: timeZone)
                let sections = try stored.sections.map { section in
                    DayPageContent.Section(title: section.title, lines: try section.lines.map { line in
                        let item = try checked.proven(line)
                        return DayPageContent.Line(text: line.text, moment: item?.anchor,
                                                   cited: item.map { .init(itemID: $0.itemID, uid: $0.uid, day: day, rollupRunID: stored.runID) })
                    })
                }
                let remember = try DayRemember.lines(db, stored.remember, checked: checked, day: day, runID: stored.runID,
                                                     timeZone: timeZone, locale: locale)
                return (sections, remember)
            }
            rollup = (stored.paragraph, read.0)
            rollupRemember = read.1
        }
        // Key details on Today: Things to Remember leads with the important key details the day's recaps
        // marked, so Today and the recaps agree; the rollup's own lines stay only for conversations that marked none.
        // Read from stored recaps, with no AI call, so it can show before the day's summary is written.
        let fromRollup = rollupRemember
        let composed = try store.database.queue.read { db in
            try DayRemember.composed(db, rollup: fromRollup, day: day, timeZone: timeZone, locale: locale)
        }
        remember = composed.remember
        // TRV2: the few grounded details of passing exchanges the model hid as brief go to their own "Also noted"
        // list, never into Things to Remember. Composed here only: rollup inputs, topics and counts never see them.
        // Today's glance: the lighter key details lead it, good to know and one tap away.
        let shown = composed.remember + composed.goodToKnow
        alsoNoted = try composed.goodToKnow + store.database.queue.read { db in
            try DayRemember.alsoNoted(db, shown: shown, day: day, timeZone: timeZone, locale: locale)
        }
        // Commitments on Today: today's page only. A lighter detail said at the same moment as one of them
        // leaves Also noted (Also noted rule 3). Things to Remember keeps its important details whatever else is shown:
        // dropping one there would hide a needed detail from Today (release review #821).
        let today = DayLine.dayKey(for: now, timeZone: timeZone)
        var commitments: [DayPageContent.Remembered] = []
        var twins: [DayPageContent.Remembered] = []
        if day == today {
            let said = try store.database.queue.read { db in try DayCommitments.said(db, today: today, timeZone: timeZone) }
            commitments = DayCommitments.lines(said, today: today, timeZone: timeZone, locale: locale)
            twins = alsoNoted.filter { DayCommitments.twin($0.line, of: commitments) }
            alsoNoted = alsoNoted.filter { !DayCommitments.twin($0.line, of: commitments) }
        }
        // Today's glance: a summary section's line already in Things to Remember, Also noted or Commitments isn't said twice; a
        // section left with no lines goes.
        if let written = rollup {
            let listed = Set((remember + alsoNoted + twins + commitments).compactMap(\.line.cited?.itemID))
            rollup = (written.paragraph, written.sections.compactMap { section in
                let lines = section.lines.filter { $0.cited.map { !listed.contains($0.itemID) } ?? true }
                return lines.isEmpty ? nil : DayPageContent.Section(title: section.title, lines: lines)
            })
        }
        var page = DayPageContent.make(day: day, counts: counts, rollup: rollup, remember: remember, alsoNoted: alsoNoted,
                                       now: now, timeZone: timeZone, locale: locale)
        page.commitments = commitments
        if day == today {
            // Coming up is the calendar; commitments show only under Commitments.
            // Before you see them: an event with someone Recap clearly knows carries a line from the last talk (stored data only).
            let upcoming = events(now, timeZone)
            let withTalks = try store.database.queue.read { db in
                try BeforeYouSee.attaching(db, to: upcoming, now: now, timeZone: timeZone, locale: locale)
            }
            page.comingUp = DayComingUp.lines([], events: withTalks, today: today, now: now, timeZone: timeZone, locale: locale)
        }
        return page
    }

    /// What a play button plays: the line's moment, only if a fresh read proves it again now, plus the gate its
    /// playback must pass just before sound starts. The page may be older than the database (extraction marked the
    /// conversation ambient, the item id was reused, a refresh failed), so the tap reads the item, its conversation
    /// and the rollup again; on any doubt it plays nothing and reloads the page. A Forget, a hidden page or another
    /// day's page during the read also plays nothing.
    func verify(_ line: DayPageContent.Line) async -> DayMomentApproval? {
        // `loadedDay` also identifies the retained rendering used to avoid a foreground loading flash.
        // Playback, unlike presentation, is allowed only while that day is actually on screen.
        guard let store, let moment = line.moment, let cited = line.cited,
              pageDay == cited.day, loadedDay == cited.day else { return nil }
        // The zone the page was grouped in (R146), not `.current`: a model given another zone proves the same day.
        let zone = currentTimeZone()
        // Any Forget transaction from here on invalidates this tap, even before its notification arrives.
        let tap = (forgets: forgets, stamp: eligibility.stamp)
        func valid() -> Bool {
            tap.forgets == forgets && tap.stamp.forgets == eligibility.stamp.forgets
                && pageDay == cited.day && loadedDay == cited.day
        }
        func prove() async -> DayEligibility.Stamp? {
            let before = eligibility.stamp
            let ok = await Task.detached(priority: .userInitiated) { (try? Self.prove(store: store, cited: cited, anchor: moment, timeZone: zone)) ?? false }.value
            return ok ? before : nil
        }
        guard let proven = await prove(), valid() else {
            reload()
            return nil
        }
        return DayMomentApproval(anchor: moment, gate: { [weak self] in
            // Just before sound starts. Nothing that could change eligibility was written since the proof: play. Something
            // was (often a routine write to the same tables): prove again, a few times at most. A Forget: never.
            guard let self else { return false }
            var at = proven
            for _ in 0..<3 {
                guard valid() else { return false }
                if eligibility.stamp.changes == at.changes { return true }
                guard let again = await prove() else { reload(); return false }
                at = again
            }
            return false
        })
    }
    nonisolated static func prove(store: ProcessingStore, cited: DayPageContent.Cited, anchor: RollupStore.Anchor, timeZone: TimeZone = .current) throws -> Bool {
        try store.database.queue.read { db in
            if case .keyDetail(let conversationID) = cited.proof {
                // Key details on Today: the same reading as the page, for this one item and its local day.
                let removed = try DayRemember.removed(db)
                return try DayRemember.keyDetails(db, day: cited.day, timeZone: timeZone, itemID: cited.itemID).contains {
                    $0.uid == cited.uid && $0.conversationID == conversationID && $0.anchor == anchor && $0.important
                        && !removed.contains($0.uid)
                }
            }
            if case .commitment(let conversationID) = cited.proof {
                // Commitments on Today: the same reading as the page, for this one item, on the page's day.
                return try DayCommitments.said(db, today: cited.day, timeZone: timeZone, itemID: cited.itemID).contains {
                    $0.uid == cited.uid && $0.conversationID == conversationID && $0.anchor == anchor
                }
            }
            if case .hiddenItem(let conversationID, let segmentUID) = cited.proof {
                // TRV1: the same eligibility as the page read, for this one item, its source and its local day.
                let removed = try DayRemember.removed(db)
                return try DayRemember.hidden(db, day: cited.day, timeZone: timeZone, itemID: cited.itemID).contains {
                    $0.uid == cited.uid && $0.conversationID == conversationID && $0.segmentUID == segmentUID && $0.anchor == anchor
                        && !removed.contains($0.uid) && !removed.contains(DayRemember.detailKey($0.segmentUID, $0.anchor, $0.text))
                }
            }
            let item = RollupStore.CitedItem(itemID: cited.itemID, uid: cited.uid, anchor: anchor)
            return try DayMoments(db, day: cited.day, runID: cited.rollupRunID, timeZone: timeZone).proven(RollupStore.Line(text: "", items: [item])) == item
        }
    }

    /// TTR1: the owner removed a Things to Remember line. Its cited item stays hidden from that list on every later
    /// refresh of any day; the item itself, its recap and the day's sections are untouched.
    func removeRemembered(_ line: DayPageContent.Line) {
        guard let store, let uid = line.cited?.uid else { return }
        if var shown = page {
            shown.remember = shown.remember.filter { $0.line.cited?.uid != uid }
            shown.alsoNoted = shown.alsoNoted.filter { $0.line.cited?.uid != uid }
            shown.comingUp = shown.comingUp.filter { $0.line.cited?.uid != uid }
            shown.commitments = shown.commitments.filter { $0.line.cited?.uid != uid }
            page = shown
        }
        // TRV1: a hidden-source line also remembers its segment and span, so a Redo that gives the item a new
        // uid cannot bring the same moment back.
        var source: String?
        if case .hiddenItem(_, let segmentUID)? = line.cited?.proof, let moment = line.moment { source = DayRemember.detailKey(segmentUID, moment, line.text) }
        let sourceKey = source
        var isCommitment = false
        if case .commitment(_)? = line.cited?.proof { isCommitment = true }
        let commitment = isCommitment
        Task.detached(priority: .userInitiated) { [weak self] in
            _ = try? await store.database.queue.write { db in
                try DayRemember.remove(uid, db: db)
                if commitment { try DayCommitments.markDone(db, uid: uid) }
                if let sourceKey { try DayRemember.remove(sourceKey, db: db) }
            }
            await self?.reload()
        }
    }

    /// The page for `day` is on screen: load it, and keep it fresh until `hidePage(day:)`.
    @discardableResult
    func showPage(day: String) -> Task<Void, Never> {
        if loadedDay != day { page = nil; loadedDay = nil }
        showing[day, default: 0] += 1
        pageDay = day
        polling?.cancel()
        let interval = interval, pollWait = pollWait
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await pollWait(interval) } catch { return }
                // Off screen (the pendant keeps Recap awake) nobody sees the page; becoming active reloads it.
                if self?.isActive() == true { self?.reload() }
            }
        }
        return reload()
    }
    /// `day`'s page left the screen. Retain its last safe rendering so a split-view rebuild or foreground
    /// refresh can display it immediately; every reopen still starts a fresh read. Forget explicitly clears it.
    func hidePage(day: String) {
        let left = max(0, (showing[day] ?? 0) - 1)
        showing[day] = left == 0 ? nil : left
        guard left == 0, pageDay == day else { return }
        pageDay = nil
        polling?.cancel(); polling = nil
    }
}

/// Counts the writes that can change whether a cited moment may play: rows of the conversation, item, source,
/// summary and job tables. GRDB calls it on the writer during the transaction, before the commit, so a check that
/// reads an unchanged count has seen every such change that is visible. A Forget's `forgotten_range` rows also
/// count as a Forget. A rolled-back change still counts (it only costs a second proof).
final class DayEligibility: TransactionObserver, @unchecked Sendable {
    struct Stamp: Equatable {
        let changes: Int
        let forgets: Int
    }
    private static let tables: Set<String> = ["conversation", "item", "item_source", "summary", "job", "job_input"]
    private let lock = NSLock()
    private var changes = 0
    private var forgets = 0
    var stamp: Stamp { lock.withLock { Stamp(changes: changes, forgets: forgets) } }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        Self.tables.contains(eventKind.tableName) || eventKind.tableName == "forgotten_range"
    }
    func databaseDidChange(with event: DatabaseEvent) {
        let forget = event.tableName == "forgotten_range"
        lock.withLock { changes += 1; if forget { forgets += 1 } }
    }
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
}

/// Which cited items a stored day rollup may still play. Item ids are not AUTOINCREMENT, so once a
/// re-extraction deletes a cited item its `i<id>` can name a new item, even one in another counted conversation
/// of the same day whose span the day job recorded. With no schema change, a cited item plays only when it is
/// provably the row the rollup's job read, failing closed:
/// - the day's summary is still this run's, and the run has its job (a rollup with no job proves nothing);
/// - the item's run finished before that job was queued. The job read its inputs at or after queueing, and an
///   item row is inserted in its run's transaction, so the row existed then and its id named it. A row put on
///   a reused id later belongs to a later run;
/// - the item's run id is below the rollup's run id: runs that applied are never deleted, so a later run has a
///   higher id whatever the clock did;
/// - the run is not a journal replay (`retryPending` attaches new rows to an old replay run);
/// - the anchor is one of the item's sources and a span the job recorded (`job_input`), and the item belongs to
///   one of the day's counted conversations now.
/// A line with no proven item has no play button. Use it only inside the read that made it.
struct DayMoments {
    private let recorded: Set<[Int64]>
    private let day: String
    private let timeZone: TimeZone
    private let runID: Int64
    /// When the rollup's job was queued; nil when nothing can be proven.
    private let queuedAt: Int64?
    private let db: Database

    init(_ db: Database, day: String, runID: Int64, timeZone: TimeZone = .current) throws {
        self.db = db; self.day = day; self.runID = runID; self.timeZone = timeZone
        let current = try Int64.fetchOne(db, sql: "SELECT run_id FROM summary WHERE scope='day' AND scope_key=?", arguments: [day])
        guard current == runID,
              let job = try Row.fetchOne(db, sql: """
                SELECT j.id, j.created_at FROM run r JOIN job j ON j.id = r.job_id WHERE r.id = ? AND r.kind = 'day' AND r.target = ?
                """, arguments: [runID, day]) else {
            recorded = []; queuedAt = nil; return
        }
        queuedAt = job["created_at"]
        let rows = try Row.fetchAll(db, sql: "SELECT start_time, end_time FROM job_input WHERE job_id = ? AND start_time IS NOT NULL",
                                    arguments: [job["id"] as Int64])
        recorded = Set(rows.map { [$0["start_time"], $0["end_time"]] })
    }

    /// The first cited item that is proven, with its first source; nil when none is.
    func proven(_ line: RollupStore.Line) throws -> RollupStore.CitedItem? {
        guard let queuedAt, let bounds = DayLine.dayBounds(day, timeZone: timeZone) else { return nil }
        for item in line.items where recorded.contains([item.anchor.startTime, item.anchor.endTime]) {
            let ok = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM item i JOIN run made ON made.id = i.run_id JOIN conversation c ON c.id = i.conversation_id
                WHERE i.id = ? AND i.uid = ? AND made.origin != 'journal' AND made.id < ? AND made.finished_at < ?
                  AND EXISTS(SELECT 1 FROM item_source s WHERE s.item_id = i.id AND s.segment_id = ? AND s.start_time = ? AND s.end_time = ?)
                  AND \(DayLine.countedConversation) AND c.start_time >= ? AND c.start_time < ?)
                """, arguments: [item.itemID, item.uid, runID, queuedAt,
                                 item.anchor.segmentID, item.anchor.startTime, item.anchor.endTime, bounds.lowerBound, bounds.upperBound]) ?? false
            if ok { return item }
        }
        return nil
    }
}

/// TTR1: the day page's Things to Remember. A line shows only when one of its cited items is proven (it always has
/// a moment to play) and the owner hasn't removed that item. Its detail is when it was said and, when the item names
/// someone other than the owner, who.
enum DayRemember {
    static let removedKey = "day.remember.removed"
    /// The newest removals kept; older ones fall off so the setting stays small.
    static let removedLimit = 500

    static func removed(_ db: Database) throws -> Set<String> {
        Set((try AccountSettings.object(db, forKey: removedKey) as? [String]) ?? [])
    }
    static func remove(_ uid: String, db: Database) throws {
        var list = (try AccountSettings.object(db, forKey: removedKey) as? [String]) ?? []
        guard !list.contains(uid) else { return }
        list.append(uid)
        try AccountSettings.set(db, value: Array(list.suffix(removedLimit)), forKey: removedKey)
    }

    /// TRV2: the most details one hidden recording gives "Also noted", in the order the extraction listed them.
    static let perConversation = 3

    /// TRV1: a removal key for a hidden item's source, independent of the item's uid.
    static func sourceKey(_ segmentUID: String, _ anchor: RollupStore.Anchor) -> String {
        "source:\(segmentUID):\(anchor.startTime)-\(anchor.endTime)"
    }
    /// TRV2: a removal key for one "Also noted" detail. Details of one recording can cite the same chunk, so the
    /// key adds the detail's own text; it still survives a Redo that gives the item a new uid.
    static func detailKey(_ segmentUID: String, _ anchor: RollupStore.Anchor, _ text: String) -> String {
        "\(sourceKey(segmentUID, anchor)):\(normalized(text))"
    }
    static func normalized(_ text: String) -> String {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// TRV1, TRV2: a grounded detail of a recording the model hid as brief or alone.
    struct Hidden: Equatable {
        let itemID: Int64
        let uid: String
        let text: String
        let conversationID: Int64
        let segmentUID: String
        let anchor: RollupStore.Anchor
        /// Who it names, when that is someone other than the owner.
        let person: String?
    }

    /// TRV2: the first extraction contracts whose applied result can feed "Also noted": cloud 27 and device 6 carry
    /// `RecapNaming.privateDetails`, were applied by the all-window rule (TRV1), and tell agent dictation (alone) from
    /// a conversation and keep only a few items from a recording that is not one. Older runs never surface here. The
    /// item's own run is checked, not only the conversation's: a confirmed or edited item survives re-extraction with
    /// its original text and run.
    static let cloudPromptVersion = 27
    static let devicePromptVersion = 6

    /// TRV2: eligible items of the day's model-hidden `brief` pendant conversations. Excludes media, background, imports,
    /// anything the owner hid, and `alone`, which includes dictation to agents and talking to oneself.
    /// The conversation's applied extraction is current for its transcript and made under a contract at or past
    /// `cloudPromptVersion` / `devicePromptVersion`. Each item is a current, non-dropped, high-confidence decision or fact
    /// with a source in a local, playable audio segment that no Forget overlaps; a conversation gives at most
    /// `perConversation` of them, the first it listed. Each item comes back once, with its first source.
    /// `itemID` narrows the read for a tap's proof.
    static func hidden(_ db: Database, day: String, timeZone: TimeZone, itemID: Int64? = nil) throws -> [Hidden] {
        guard let bounds = DayLine.dayBounds(day, timeZone: timeZone) else { return [] }
        return try eligible(db, from: bounds.lowerBound, to: bounds.upperBound, itemID: itemID).map { $0.hidden }
    }

    /// TRV1, TRV2: when each conversation with at least one eligible, unremoved hidden item started (any day), so day
    /// navigation reaches a day whose only content is such a reminder. One query; counts never see it.
    static func reminderStarts(_ db: Database) throws -> [Date] {
        let removedKeys = try removed(db)
        let starts = try eligible(db, from: nil, to: nil, itemID: nil).filter {
            !removedKeys.contains($0.hidden.uid) && !removedKeys.contains(detailKey($0.hidden.segmentUID, $0.hidden.anchor, $0.hidden.text))
        }.map { $0.conversationStart }
        return Set(starts).sorted().map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    private static func eligible(_ db: Database, from: Int64?, to: Int64?, itemID: Int64?) throws -> [(hidden: Hidden, conversationStart: Int64)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT i.id, i.uid, i.text, c.id AS conversation_id, c.start_time AS conversation_start,
                   s.segment_id, s.start_time, s.end_time, seg.uid AS segment_uid,
                   CASE WHEN p.is_self = 0 THEN p.name END AS person
            FROM conversation c
            JOIN run r ON r.id = c.run_id
            JOIN item i ON i.conversation_id = c.id
            JOIN run ir ON ir.id = i.run_id
            JOIN item_source s ON s.item_id = i.id
            JOIN segment seg ON seg.id = s.segment_id
            LEFT JOIN person p ON p.id = i.person_id
            WHERE c.state != 'merged' AND c.import_id IS NULL AND c.ambient = 1 AND c.hidden_reason = 'brief'
              AND r.kind = 'extract' AND r.applied = 1 AND \(ConversationOperations.currentRecapSQL)
              AND ir.kind = 'extract' AND ir.applied = 1
              AND ((ir.origin = 'cloud' AND ir.prompt_version >= ?) OR (ir.origin = 'device' AND ir.prompt_version >= ?))
              AND (? IS NULL OR c.start_time >= ?) AND (? IS NULL OR c.start_time < ?)
              AND (SELECT a.origin FROM conversation_adjustment a WHERE a.kind = 'ambient' AND a.undone_at IS NULL
                     AND a.start_time <= c.start_time AND a.end_time >= c.start_time ORDER BY a.id DESC LIMIT 1) = 'model'
              AND NOT EXISTS(SELECT 1 FROM conversation_adjustment a WHERE a.kind = 'ambient' AND a.origin = 'manual' AND a.undone_at IS NULL
                     AND a.start_time <= c.start_time AND a.end_time >= c.start_time)
              AND i.kind IN ('decision','fact') AND i.confidence = 'high' AND i.owner_state != 'dropped' AND i.dup_of IS NULL
              AND seg.kind = 'audio' AND seg.uid IS NOT NULL AND \(AudioKeeping.playableSQL("seg")) AND seg.import_id IS NULL
              AND s.end_time > s.start_time
              AND NOT EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id = s.segment_id AND f.start_time < s.end_time AND s.start_time < f.end_time)
              AND (? IS NULL OR c.id = (SELECT n.conversation_id FROM item n WHERE n.id = ?))
            ORDER BY c.id, i.id, s.start_time, s.end_time
            """, arguments: [cloudPromptVersion, devicePromptVersion, from, from, to, to, itemID, itemID])
        // A tap's proof reads the item's whole conversation, so its place among that conversation's eligible items
        // is counted the same way as on the page.
        var seen: Set<Int64> = []
        var taken: [Int64: Int] = [:]
        var result: [(hidden: Hidden, conversationStart: Int64)] = []
        for row in rows {
            let id: Int64 = row["id"]
            guard seen.insert(id).inserted else { continue }
            let conversationID: Int64 = row["conversation_id"]
            let place = taken[conversationID, default: 0]
            guard place < perConversation else { continue }
            taken[conversationID] = place + 1
            if let itemID, id != itemID { continue }
            let name: String? = row["person"]
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let start: Int64 = row["conversation_start"]
            let item = Hidden(itemID: id, uid: row["uid"], text: row["text"], conversationID: conversationID,
                              segmentUID: row["segment_uid"],
                              anchor: RollupStore.Anchor(segmentID: row["segment_id"], startTime: row["start_time"], endTime: row["end_time"]),
                              person: trimmed?.isEmpty == false ? trimmed : nil)
            result.append((hidden: item, conversationStart: start))
        }
        return result
    }

    /// TRV2: the day's "Also noted" lines, every eligible hidden detail, newest first, skipping removed ones and any
    /// whose text repeats a Things to Remember line in `shown` or another detail. The page shows the first few.
    static func alsoNoted(_ db: Database, shown: [DayPageContent.Remembered], day: String, timeZone: TimeZone,
                          locale: Locale) throws -> [DayPageContent.Remembered] {
        let removedKeys = try removed(db)
        var texts = Set(shown.map { normalized($0.line.text) })
        let formatter = timeFormatter(timeZone: timeZone, locale: locale)
        let candidates = try hidden(db, day: day, timeZone: timeZone).sorted {
            $0.anchor.startTime != $1.anchor.startTime ? $0.anchor.startTime > $1.anchor.startTime : $0.itemID > $1.itemID
        }
        var result: [DayPageContent.Remembered] = []
        for item in candidates {
            guard !removedKeys.contains(item.uid), !removedKeys.contains(detailKey(item.segmentUID, item.anchor, item.text)) else { continue }
            let key = normalized(item.text)
            guard !key.isEmpty, texts.insert(key).inserted else { continue }
            let cited = DayPageContent.Cited(itemID: item.itemID, uid: item.uid, day: day, rollupRunID: 0,
                                             proof: .hiddenItem(conversationID: item.conversationID, segmentUID: item.segmentUID))
            result.append(.init(line: DayPageContent.Line(text: item.text, moment: item.anchor, cited: cited),
                                detail: detail(item.anchor, name: item.person, formatter: formatter), person: item.person))
        }
        return result
    }
    static func timeFormatter(timeZone: TimeZone, locale: Locale) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.dateStyle = .none; formatter.timeStyle = .short
        return formatter
    }
    /// When it was said, followed by the speaker's name when known.
    static func detail(_ anchor: RollupStore.Anchor, name: String?, formatter: DateFormatter) -> String {
        let when = formatter.string(from: Date(timeIntervalSince1970: Double(anchor.startTime) / 1000))
        return [when, name ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Key details on Today: a key detail one of the day's counted conversations' recaps marked (prompt 33+),
    /// as the recap lists it under Key details.
    struct KeyDetail: Equatable {
        let itemID: Int64
        let uid: String
        let text: String
        let conversationID: Int64
        let conversationStart: Int64
        /// Its first source in local, playable audio that no Forget overlaps; nil (no play chip) when it has none.
        let anchor: RollupStore.Anchor?
        /// Who it names, when that is someone other than the owner.
        let person: String?
        /// Prompt 34's `detail_type`; nil for older recaps.
        let type: String?
        /// The recap rated itself high (prompt 34).
        let highSignal: Bool
        /// The recap rated itself low (`RecapSignal.folds`) and isn't bookmarked: the conversation folds under the quiet line.
        let quiet: Bool
        /// What Today weighs it by (`DayRemember.weight`), with no AI call: how much the conversation mattered and what
        /// the detail changes.
        var weight = 0
        /// A said date on or after the day.
        var datedAhead = false

        /// Important details always show in Things to Remember: every key detail of a conversation that doesn't fold. A
        /// folded (everyday, low-signal) conversation's prices, small decisions and the like are available after opening
        /// the quiet line; only a date or a changed plan comes up to Today.
        var important: Bool { !quiet || DayRemember.foldedTodayTypes.contains(type ?? "") }
    }
    /// Today's glance weighs key details from the stored recap and owner edits, without an AI call, even for older recaps.
    /// The conversation: the owner marked it Matters (+3) or Not Important (-3), else the recap rated itself high (+2)
    /// or low (-2); the owner bookmarked it (+3). The detail: the
    /// owner confirmed or edited it (+3), a said date on or after the day (+3), its kind (prompt 34's type: a date or a
    /// changed plan +3, a decision +2, an amount or an instruction +1; older recaps without a type: a decision +2, a sum of
    /// money +1), and someone other than the owner in it (+1). A detail at `glanceWeight` or more is in Things to
    /// Remember; the rest are good to know and go to Also noted, one tap away. Fewer than three, or none, is better than
    /// padding.
    struct Weighed {
        let kind: String
        let type: String?
        let signal: String?
        /// IMP1: the owner's Matters or Not Important mark; it replaces the recap's own rating.
        var owner: String? = nil
        let bookmarked: Bool
        let ownerTouched: Bool
        let dueOnOrAfterDay: Bool
        let person: Bool
        let text: String
    }
    static let glanceWeight = 3
    static func weight(_ d: Weighed) -> Int {
        var total = 0
        switch d.owner {
        case ConversationImportance.matters?: total += 3
        case ConversationImportance.noise?: total -= 3
        default:
            switch d.signal { case "high": total += 2; case "low": total -= 2; default: break }
        }
        if d.bookmarked { total += 3 }
        if d.ownerTouched { total += 3 }
        if d.dueOnOrAfterDay { total += 3 }
        if let type = d.type, !type.isEmpty {
            switch type {
            case "date", "change": total += 3
            case "decision": total += 2
            case "amount", "instruction": total += 1
            default: break
            }
        } else {
            if d.kind == "decision" { total += 2 }
            if d.text.range(of: #"[$€£¥]\s?\d"#, options: .regularExpression) != nil { total += 1 }
        }
        if d.person { total += 1 }
        return total
    }
    /// The only kinds a folded conversation brings to Things to Remember: a date or a plan that replaces an earlier one.
    static let foldedTodayTypes: Set<String> = ["date", "change"]

    /// Also noted rule 1: a lighter detail is good to know only when it involves someone other than the owner,
    /// or names a date or a changed plan. A detail left out stays in its recap, which is still available from
    /// the quiet row if the conversation is quiet.
    static func goodToKnow(type: String?, person: Bool, datedAhead: Bool) -> Bool {
        person || datedAhead || type == "person" || foldedTodayTypes.contains(type ?? "")
    }

    /// Every key detail of the day's counted conversations, in conversation order, then item order; `itemID` narrows the
    /// items read for a tap's proof (every conversation is still read, so the fold is judged the same way). Items are
    /// current (not dropped, not duplicates, never a promise, which Coming up and the recap's Commitments carry) and marked
    /// key in the conversation's stored layout.
    static func keyDetails(_ db: Database, day: String, timeZone: TimeZone, itemID: Int64? = nil) throws -> [KeyDetail] {
        guard let bounds = DayLine.dayBounds(day, timeZone: timeZone) else { return [] }
        let conversations = try Row.fetchAll(db, sql: """
            SELECT c.id, c.start_time, c.import_id IS NULL AS pendant, s.layout, \(ConversationBookmarks.effectiveSQL) AS bookmarked,
                   c.state = 'open' AS open, \(try ProcessingStore.rewritingSQL("c.id", in: db)) AS rewriting, c.owner_signal,
                   CASE WHEN json_valid(s.layout) THEN \(RecapSignal.quietSQL(conversation: "c", layout: "s.layout")) ELSE 0 END AS quiet_rated
            FROM conversation c JOIN summary s ON s.scope = 'conversation' AND s.scope_key = CAST(c.id AS TEXT)
            WHERE \(DayLine.countedConversation) AND c.start_time >= ? AND c.start_time < ?
            ORDER BY c.start_time, c.id
            """, arguments: [bounds.lowerBound, bounds.upperBound])
        // The same fold the page makes (`RecapConversation.foldsAsQuiet`, `QuietConversations.minimum`): a pendant recap
        // rated low or brief with nothing kept (`RecapSignal.quietSQL`), not bookmarked, not still open and not being written again, and only on a
        // day with enough of them to fold.
        let read = conversations.map { row -> (row: Row, layout: RecapLayout?, quiet: Bool) in
            let text: String? = row["layout"]
            let layout = RecapLayout.decode(text)
            let pendant: Bool = row["pendant"]
            let bookmarked: Bool? = row["bookmarked"]
            let settled = !(row["open"] as Bool) && !(row["rewriting"] as Bool)
            // IMP1: the owner's Not Important folds it and Matters never does, whatever the recap rated itself.
            let owner: String? = row["owner_signal"]
            let rated = owner.map { $0 == ConversationImportance.noise }
                ?? ((row["quiet_rated"] as Int? ?? 0) == 1)
            let quiet = pendant && settled && bookmarked != true && rated
            return (row, layout, quiet)
        }
        let folds = read.filter { $0.quiet }.count >= QuietConversations.minimum
        var result: [KeyDetail] = []
        for (conversation, decoded, quietSignal) in read {
            guard let layout = decoded else { continue }
            let notes = (layout.notes ?? [:]).filter { $0.value.key == true }
            guard !notes.isEmpty else { continue }
            let id: Int64 = conversation["id"]
            let quiet = folds && quietSignal
            let rows = try Row.fetchAll(db, sql: """
                SELECT i.id, i.uid, i.text, i.kind, i.due_date, i.owner_state, CASE WHEN p.is_self = 0 THEN p.name END AS person
                FROM item i LEFT JOIN person p ON p.id = i.person_id
                WHERE i.conversation_id = ? AND i.kind != 'promise' AND i.dup_of IS NULL AND i.owner_state != 'dropped'
                  AND (? IS NULL OR i.id = ?)
                ORDER BY i.id
                """, arguments: [id, itemID, itemID])
            for row in rows {
                guard let uid = row["uid"] as String?, let note = notes[uid] else { continue }
                let item: Int64 = row["id"]
                let source = try Row.fetchOne(db, sql: """
                    SELECT s.segment_id, s.start_time, s.end_time FROM item_source s JOIN segment seg ON seg.id = s.segment_id
                    WHERE s.item_id = ? AND seg.kind = 'audio' AND \(AudioKeeping.playableSQL("seg"))
                      AND s.end_time > s.start_time
                      AND NOT EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id = s.segment_id
                                     AND f.start_time < s.end_time AND s.start_time < f.end_time)
                    ORDER BY s.start_time, s.end_time, s.segment_id LIMIT 1
                    """, arguments: [item])
                let text: String = row["text"]
                let name = (row["person"] as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let owner: String = row["owner_state"]
                let due: String = row["due_date"]
                let weight = DayRemember.weight(.init(kind: row["kind"], type: note.type, signal: layout.signal?.level,
                                                      owner: conversation["owner_signal"],
                                                      bookmarked: (conversation["bookmarked"] as Bool?) == true,
                                                      ownerTouched: owner == "confirmed" || owner == "edited",
                                                      dueOnOrAfterDay: !due.isEmpty && due >= day,
                                                      person: name?.isEmpty == false, text: text))
                result.append(KeyDetail(itemID: item, uid: uid,
                                        text: (row["owner_state"] as String) == "edited" ? text : SummaryNames.clean(text),
                                        conversationID: id, conversationStart: conversation["start_time"],
                                        anchor: source.map { RollupStore.Anchor(segmentID: $0["segment_id"], startTime: $0["start_time"], endTime: $0["end_time"]) },
                                        person: name?.isEmpty == false ? name : nil, type: note.type,
                                        highSignal: layout.signal?.level == "high", quiet: quiet, weight: weight,
                                        datedAhead: !due.isEmpty && due >= day))
            }
        }
        return result
    }

    /// One Today entry before ordering: its weight (`weight`; nil sorts last), when it was said, and the line.
    struct Entry {
        let weight: Int?
        let said: Int64
        let item: DayPageContent.Remembered
    }
    /// Heaviest first, then in the order said; the rollup's own lines after the key details, in the order said (B12).
    static func ordered(_ entries: [Entry]) -> [DayPageContent.Remembered] {
        entries.enumerated().sorted { lhs, rhs in
            let a = lhs.element, b = rhs.element
            if a.weight != b.weight { return (a.weight ?? .min) > (b.weight ?? .min) }
            return a.said != b.said ? a.said < b.said : lhs.offset < rhs.offset
        }.map(\.element.item)
    }

    /// Today's key details split for the glance: `remember` (Things to Remember) and `goodToKnow` (first in Also noted).
    struct Composed: Equatable {
        var remember: [DayPageContent.Remembered]
        var goodToKnow: [DayPageContent.Remembered]
    }
    /// Things to Remember: the day's key details that weigh `glanceWeight` or more (unremoved, each sentence once), then
    /// the rollup's lines whose cited conversation marked no key details (older recaps, or one with none), skipping a
    /// sentence already listed. A rollup line from a conversation that marked key details gives way to the recap's own
    /// pick, so the two agree. The lighter key details are good to know: Also noted lists them, one tap away.
    static func composed(_ db: Database, rollup: [DayPageContent.Remembered], day: String, timeZone: TimeZone,
                         locale: Locale) throws -> Composed {
        let removedKeys = try removed(db)
        let keys = try keyDetails(db, day: day, timeZone: timeZone)
        let marked = Set(keys.map(\.conversationID))
        let formatter = timeFormatter(timeZone: timeZone, locale: locale)
        var texts = Set<String>()
        var entries: [Entry] = []
        var light: [Entry] = []
        // The heaviest copy of a repeated sentence is the one kept, so a lighter twin never holds it out of the glance.
        let heaviestFirst = keys.enumerated().sorted {
            $0.element.weight != $1.element.weight ? $0.element.weight > $1.element.weight : $0.offset < $1.offset
        }.map(\.element)
        for key in heaviestFirst where key.important && !removedKeys.contains(key.uid) {
            let sentence = normalized(key.text)
            guard !sentence.isEmpty, texts.insert(sentence).inserted else { continue }
            let said = key.anchor?.startTime ?? key.conversationStart
            let when = formatter.string(from: Date(timeIntervalSince1970: Double(said) / 1000))
            let cited = DayPageContent.Cited(itemID: key.itemID, uid: key.uid, day: day, rollupRunID: 0,
                                             proof: .keyDetail(conversationID: key.conversationID))
            let entry = Entry(weight: key.weight, said: said,
                              item: .init(line: DayPageContent.Line(text: key.text, moment: key.anchor, cited: cited),
                                          detail: [when, key.person ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                                          person: key.person))
            if key.weight >= glanceWeight { entries.append(entry) }
            else if goodToKnow(type: key.type, person: key.person != nil, datedAhead: key.datedAhead) { light.append(entry) }
        }
        for line in rollup {
            if let cited = line.line.cited,
               let conversation = try Int64.fetchOne(db, sql: "SELECT conversation_id FROM item WHERE id = ?", arguments: [cited.itemID]),
               try marked.contains(conversation) || choseKeyDetails(db, conversation: conversation) { continue }
            guard texts.insert(normalized(line.line.text)).inserted else { continue }
            // Weigh the day summary's picks for older recaps like key details, using each cited item.
            // Only picks with enough weight stay in Things to Remember.
            let weight = try line.line.cited.map { try rollupWeight(db, itemID: $0.itemID, day: day) } ?? 0
            let entry = Entry(weight: weight, said: line.line.moment?.startTime ?? .max, item: line)
            if weight >= glanceWeight { entries.append(entry) }
            else if let cited = line.line.cited, try rollupGoodToKnow(db, itemID: cited.itemID, day: day) { light.append(entry) }
        }
        return Composed(remember: ordered(entries), goodToKnow: ordered(light))
    }

    /// Also noted rule 1 for a day-summary line of an older recap (no detail type): its cited item names someone other than
    /// the owner, or a date on or after the day.
    static func rollupGoodToKnow(_ db: Database, itemID: Int64, day: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM item i LEFT JOIN person p ON p.id = i.person_id
                          WHERE i.id = ? AND ((p.is_self = 0 AND TRIM(p.name) != '') OR (i.due_date != '' AND i.due_date >= ?)))
            """, arguments: [itemID, day]) ?? false
    }

    /// A day-summary line's weight, from the item it cites and that item's conversation: the same `weight`, with no
    /// detail type (older recaps have none).
    static func rollupWeight(_ db: Database, itemID: Int64, day: String) throws -> Int {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT i.kind, i.text, i.due_date, i.owner_state, CASE WHEN p.is_self = 0 THEN p.name END AS person,
                   c.owner_signal, s.layout, \(ConversationBookmarks.effectiveSQL) AS bookmarked
            FROM item i JOIN conversation c ON c.id = i.conversation_id LEFT JOIN person p ON p.id = i.person_id
            LEFT JOIN summary s ON s.scope = 'conversation' AND s.scope_key = CAST(c.id AS TEXT)
            WHERE i.id = ?
            """, arguments: [itemID]) else { return 0 }
        let owner: String = row["owner_state"]
        let due: String = row["due_date"]
        let name = (row["person"] as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return weight(.init(kind: row["kind"], type: nil, signal: RecapLayout.decode(row["layout"])?.signal?.level,
                            owner: row["owner_signal"], bookmarked: (row["bookmarked"] as Bool?) == true,
                            ownerTouched: owner == "confirmed" || owner == "edited",
                            dueOnOrAfterDay: !due.isEmpty && due >= day, person: name?.isEmpty == false, text: row["text"]))
    }

    /// A recap written by prompt 34 or later rates itself (`signal`), so it has already chosen its key details, even when
    /// it chose none (an everyday recording): the rollup's line never stands in for that choice. Older recaps carry no
    /// signal, and their rollup lines stay.
    static func choseKeyDetails(_ db: Database, conversation: Int64) throws -> Bool {
        let text = try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope = 'conversation' AND scope_key = ?",
                                       arguments: [String(conversation)])
        return RecapLayout.decode(text)?.signal != nil
    }

    static func lines(_ db: Database, _ stored: [RollupStore.Line], checked: DayMoments, day: String, runID: Int64,
                      timeZone: TimeZone, locale: Locale) throws -> [DayPageContent.Remembered] {
        guard !stored.isEmpty else { return [] }
        let hidden = try removed(db)
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.dateStyle = .none; formatter.timeStyle = .short
        var result: [DayPageContent.Remembered] = []
        for line in stored where !line.items.contains(where: { hidden.contains($0.uid) }) {
            guard let item = try checked.proven(line) else { continue }
            let person = try Row.fetchOne(db, sql: """
                SELECT p.name, p.is_self FROM item i JOIN person p ON p.id = i.person_id WHERE i.id = ?
                """, arguments: [item.itemID])
            let name = person.flatMap { (row: Row) -> String? in (row["is_self"] as Bool) ? nil : row["name"] }
            let when = formatter.string(from: Date(timeIntervalSince1970: Double(item.anchor.startTime) / 1000))
            let who = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = [when, who ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            result.append(.init(line: DayPageContent.Line(text: line.text, moment: item.anchor,
                                                          cited: .init(itemID: item.itemID, uid: item.uid, day: day, rollupRunID: runID)),
                                detail: detail, person: who?.isEmpty == false ? who : nil))
        }
        // B12: the day prompt asks for "at most 5" with no ranking, so the model's order means nothing. In the order they
        // were said, as the times on their chips read; ties keep the stored order.
        return result.enumerated().sorted {
            let first = $0.element.line.moment?.startTime ?? .max, second = $1.element.line.moment?.startTime ?? .max
            return first != second ? first < second : $0.offset < $1.offset
        }.map(\.element)
    }
}

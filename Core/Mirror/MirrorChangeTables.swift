import Foundation
import GRDB

/// Battery: which watched tables commits touched since the last whole-library read, and whether any of them
/// could change what that read returns. Each `mirror_read.change` read marks `mirror_change.<table>` once per
/// table, so the phone's reports name the writer. Table names only, no rows.
///
/// BAT2: a commit only triggers a read if it touches the previous read's selected tables and columns
/// (`MirrorDocument.readRegion`). Until the first read is adopted, every watched table is relevant.
final class MirrorChangeTables: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Set<String> = []
    /// A change GRDB could not describe row by row (`Database.notifyChanges(in:)`, as after a restore copy) touched the
    /// observed region in this transaction.
    private var pendingUndescribed = false
    private var committed: Set<String> = []
    /// What the last adopted read selected; nil: every watched table.
    private var region: DatabaseRegion?
    /// A relevant commit landed since `takeRelevant()` last ran. Starts true: commits before this observer was added
    /// went unseen here, so the first check after it is added counts as a change.
    private var relevant = true
    /// A `job` commit landed since `takeHealthChanged()` last ran, used to refresh `/v1/mirror/health` counts
    /// without waking a mirror library read when `job` is outside the recorded document region.
    private var pendingHealth = false
    private var healthChanged = false
    /// Set once the writer has added this observer; before that nothing is filtered.
    private var installed = false
    /// BAT3: the rows this transaction inserted or updated in tables `MirrorDirty` maps to recaps, by table.
    private var pendingRows: [String: Set<Int64>] = [:]
    /// BAT3: this transaction changed the observed region in a way no recap can be named for (an unmapped table, a delete).
    private var pendingUnmapped = false
    /// MIR-JOB: what made this transaction `full` (table names only), counted as `mirror_full.<why>` in heat telemetry so
    /// the whole-library reads left can be traced to the writes behind them.
    private var pendingWhy: Set<String> = []
    /// BAT3: this transaction wrote the transcript search index, which only `transcript_chunk`'s triggers keep.
    private var pendingSearchIndex = false
    /// BAT3: tables this transaction deleted rows from (a deleted row can't be looked up; see `MirrorDirty.deleteCovered`).
    private var pendingDeletes: Set<String> = []
    /// Monotonic count of relevant commits seen in `databaseDidCommit`. Never reset and never consumed.
    private var _relevantCommitRevision: UInt64 = 0
    /// BAT3: what committed changes may have touched since `takeDirty()` last ran. Starts `full`: commits before this
    /// observer was added went unseen.
    private var dirty = MirrorDirty(full: true)

    // MARK: Relaunch journal (BAT4)
    //
    // The uploader saves the last read's per-recap results on disk (`MirrorReadCheckpoint`). This journal records what
    // commits touched since the saved read began, so the next launch rebuilds only the affected recaps.
    // It is written on the writer's queue right after each commit (a small file: recap ids and time spans, no content),
    // and the database adds this observer as it opens, before anything else can write (`RecapDatabase.mirrorChanges`).

    /// What the journal file holds.
    struct Journal: Codable {
        /// The saved read (`MirrorReadCheckpoint`) these changes follow; nil: none, so the next launch reads everything.
        var base: String?
        /// Every commit since that read began, as `MirrorDirty`.
        var dirty: MirrorDirty
        /// True only while a watched commit is between `databaseWillCommit` and postcommit merge or rollback.
        /// Distinct from ordinary deferred `dirty.full`: `resume(in:)` fails closed by clearing `base` when this is true,
        /// so the next launch rejects the saved checkpoint even off screen without changing `MirrorUploader`.
        var interruptedCommit: Bool?
    }
    /// Beside the database file, named after it.
    static let journalSuffix = "-mirror-journal.json"
    private let journalURL: URL?
    /// The region's statements live beside it, written only when the region changes, so each commit writes a small file.
    private var regionURL: URL? { journalURL.map { URL(fileURLWithPath: $0.deletingPathExtension().path + "-region.json") } }
    /// The uploader keeps the journal while the mirror is on (`startJournal`); off, nothing is written.
    private var journaling = false
    private var base: String?
    /// Each `takeDirty()` closes what it took as one entry, until a saved read that began after it covers it (`covered`).
    private var taken: [(mark: Int, dirty: MirrorDirty)] = []
    private var mark = 0
    /// The SQL of the statements behind `region`, saved so a relaunch filters commits as before; nil: not known.
    private var regionStatements: Set<String>?
    private var lastWritten: Data?
    /// Kept set from `databaseWillCommit` until postcommit mapping merges in `databaseDidCommit` (or
    /// `databaseDidRollback` clears the transaction), so concurrent `covered` or `startJournal` writes keep `full = true`.
    private var precommitFull = false
    /// Added to the database (at its open or by the uploader); set once.
    private var added = false

    init(journal: URL? = nil) { journalURL = journal }

    /// At the database's open, before any other write: when the mirror kept a journal last time, pick it up and add this
    /// observer now, so no commit of this launch goes unseen. Without a journal nothing happens (the uploader adds the
    /// observer when the mirror is on, as before).
    func resume(in writer: any DatabaseWriter) {
        guard let url = journalURL, FileManager.default.fileExists(atPath: url.path) else { return }
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Journal.self, from: $0) }
        let statements = regionURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        // A statement the schema no longer takes (a migration) leaves every watched table relevant, as before a first read.
        let restored = statements.flatMap { sql in
            try? writer.read { db -> DatabaseRegion in
                var region = DatabaseRegion()
                for statement in sql { try region.formUnion(db.makeStatement(sql: statement).databaseRegion) }
                return region
            }
        }
        let interrupted = saved?.interruptedCommit == true
        lock.lock()
        journaling = true; added = true
        // An interrupted commit cannot prove what landed after the saved read: drop `base` so bind rebuilds even off screen.
        base = interrupted ? nil : saved?.base
        dirty = interrupted ? MirrorDirty(full: true) : (saved?.dirty ?? MirrorDirty(full: true))
        precommitFull = false
        if let restored, let statements { region = restored; regionStatements = Set(statements) }
        lock.unlock()
        let observing = (try? writer.writeWithoutTransaction { db -> Bool in
            db.add(transactionObserver: self, extent: .observerLifetime)
            return true
        }) ?? false
        guard observing else {
            // Not watching: nothing saved may be reused, and the uploader adds the observer later as before.
            lock.lock(); added = false; base = nil; dirty = MirrorDirty(full: true); lock.unlock()
            return
        }
        markInstalled()
    }
    /// True once, for whoever adds this observer to the database.
    func claimAdd() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !added else { return false }
        added = true
        return true
    }
    /// The saved read the journal follows, if any: the uploader reuses a saved read only when it is this one.
    var journalBase: String? {
        lock.lock(); defer { lock.unlock() }
        return journaling ? base : nil
    }
    /// The mirror is on: keep the journal from now on.
    func startJournal() {
        lock.lock(); defer { lock.unlock() }
        guard !journaling, journalURL != nil else { return }
        journaling = true
        writeLocked(); writeRegionLocked()
    }
    /// The mirror is off or signed out: forget the journal, so the next launch neither adds this observer early nor
    /// reuses a saved read.
    func endJournal() {
        lock.lock(); defer { lock.unlock() }
        journaling = false; base = nil; taken = []; lastWritten = nil
        for url in [journalURL, regionURL].compactMap({ $0 }) { try? FileManager.default.removeItem(at: url) }
    }
    /// A saved read becomes the last read again (a relaunch, or a second bind while a read was in flight): commits that
    /// reads since it took but never saved are pending again, so the next read covers everything since that saved read
    /// (Bugbot on #963).
    func restoreTaken() {
        lock.lock(); defer { lock.unlock() }
        for entry in taken { dirty.formUnion(entry.dirty) }
        taken = []
    }
    /// A saved read (`checkpoint`) that began at `mark` (`takeDirtyMarked`) is on disk: commits up to it are covered.
    func covered(by checkpoint: String, through mark: Int) {
        lock.lock(); defer { lock.unlock() }
        taken.removeAll { $0.mark <= mark }
        base = checkpoint
        writeLocked()
    }
    /// Writes the journal file. While `precommitFull` is set (from `databaseWillCommit` until the postcommit merge
    /// or rollback completes), every write forces `full = true`, so a kill before the exact write after commit leaves
    /// a journal that asks for a whole-library read, never one that misses the commit. A journal that cannot be written
    /// is removed: the next launch reads the whole library.
    private func writeLocked() {
        guard journaling, let url = journalURL else { return }
        var union = dirty
        for entry in taken { union.formUnion(entry.dirty) }
        if precommitFull { union.full = true }
        let journal = Journal(base: base, dirty: union, interruptedCommit: precommitFull ? true : nil)
        guard let data = try? JSONEncoder().encode(journal), data != lastWritten else { return }
        do { try data.write(to: url, options: Self.writeOptions); lastWritten = data } catch {
            lastWritten = nil
            try? FileManager.default.removeItem(at: url)
        }
    }
    private func writeRegionLocked() {
        guard journaling, let url = regionURL else { return }
        guard let statements = regionStatements, let data = try? JSONEncoder().encode(statements.sorted()) else {
            try? FileManager.default.removeItem(at: url); return
        }
        try? data.write(to: url, options: Self.writeOptions)
    }
    /// Readable in the background after the first unlock, like the database itself.
    static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        guard !MirrorDocument.unreadTables.contains(eventKind.tableName) else { return false }
        lock.lock(); defer { lock.unlock() }
        let observed = region?.isModified(byEventsOfKind: eventKind) ?? true
        let isJob = eventKind.tableName == "job"
        if isJob { pendingHealth = true }
        // An update is mapped by the row's new values only, so one that moves a row to another recap would leave the old
        // recap's document stale (release review addendum #833): such a statement names no recap. Called once per
        // statement before it runs; a rollback clears it, like every pending value.
        if observed, case .update(tableName: let table, columnNames: let columns) = eventKind, MirrorDirty.movesRows(table: table, columns: columns) {
            pendingUnmapped = true; pendingWhy.insert("moves." + table)
        }
        return observed || isJob
    }
    /// Undescribed changes come here instead of `databaseDidChange(with:)`, already filtered by `observes(eventsOfKind:)`.
    func databaseDidChange() {
        lock.lock(); pendingUndescribed = true; pendingUnmapped = true; pendingWhy.insert("undescribed"); lock.unlock()
    }
    func databaseDidChange(with event: DatabaseEvent) {
        let table = event.tableName
        lock.lock(); defer { lock.unlock() }
        if table == "job", let region, !region.isModified(byEventsOfKind: .insert(tableName: "job")) {
            pendingHealth = true
            return
        }
        pending.insert(table)
        if MirrorDirty.isSearchIndex(table) { pendingSearchIndex = true }
        else if event.kind == .delete { pendingDeletes.insert(table) }
        // A conversation's own columns and effective `pendantEndExclusive` are compared on every read
        // (`MirrorDocument.Cache.Entry.row`), so row and neighbor changes stay exact without broad invalidation.
        else if table == "conversation" { return }
        else if MirrorDirty.mapped.contains(table) { pendingRows[table, default: []].insert(event.rowID) }
        else { pendingUnmapped = true; pendingWhy.insert("table." + table) }
    }
    /// Relevance is set before the commit, so it is never behind the change observation's value, which is
    /// fetched only after every observer's `databaseDidCommit`. A rollback after this only costs a spare read.
    func databaseWillCommit() throws {
        lock.lock(); defer { lock.unlock() }
        guard !pending.isEmpty || pendingUndescribed else { return }
        relevant = true
        precommitFull = true
        writeLocked()
    }
    func databaseDidCommit(_ db: Database) {
        lock.lock()
        if pendingHealth {
            healthChanged = true
            pendingHealth = false
        }
        let hadPending = !pending.isEmpty || pendingUndescribed
        committed.formUnion(pending)
        if hadPending {
            relevant = true
            _relevantCommitRevision &+= 1
        }
        let rows = pendingRows
        // The search index alone (no chunk row of this transaction to map it by) names no recap.
        let bareIndex = pendingSearchIndex && rows["transcript_chunk"] == nil && rows["forgotten_range"] == nil
        let uncovered = pendingDeletes.filter { !MirrorDirty.deleteCovered($0, rows: rows) }
        let unmapped = pendingUnmapped || bareIndex || !uncovered.isEmpty
        let why = pendingWhy.union(uncovered.map { "delete." + $0 }).union(bareIndex ? ["search_index"] : [])
        pending = []; pendingUndescribed = false; pendingRows = [:]; pendingUnmapped = false; pendingSearchIndex = false; pendingDeletes = []
        pendingWhy = []
        if !unmapped && rows.isEmpty {
            if hadPending { precommitFull = false; writeLocked() }
            lock.unlock()
            for reason in why { HeatActivity.count("mirror_full." + reason) }
            return
        }
        lock.unlock()
        for reason in why { HeatActivity.count("mirror_full." + reason) }
        // The rows are read after the commit, outside the lock; a row gone by now (or any error) maps to `full`. They
        // are looked up even when another change in the transaction is `full` (Bugbot on #831): off screen that one
        // waits for a whole-library read, while the recaps these rows name are rebuilt by the next read.
        var changed = MirrorDirty()
        do { try changed.map(db, rows: rows) } catch { changed.full = true }
        if unmapped { changed.full = true }
        lock.lock()
        dirty.formUnion(changed)
        if hadPending { precommitFull = false }
        writeLocked()
        lock.unlock()
    }
    func databaseDidRollback(_ db: Database) {
        lock.lock()
        let hadPending = !pending.isEmpty || pendingUndescribed
        pendingHealth = false
        pending = []; pendingUndescribed = false; pendingRows = [:]; pendingUnmapped = false; pendingSearchIndex = false; pendingDeletes = []
        pendingWhy = []
        if hadPending { precommitFull = false }
        writeLocked()
        lock.unlock()
    }
    /// Monotonic count of relevant commits seen by `databaseDidCommit`. Never reset and never consumed.
    var relevantCommitRevision: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return _relevantCommitRevision
    }
    /// BAT3: what commits may have touched since the last call, and clears it.
    func takeDirty() -> MirrorDirty { takeDirtyMarked().dirty }
    /// `takeDirty()`, and the mark a saved read that begins now passes to `covered(by:through:)`.
    func takeDirtyMarked() -> (dirty: MirrorDirty, mark: Int) {
        lock.lock(); defer { lock.unlock() }
        let result = takeDirtyMarkedLocked()
        return (result.dirty, result.mark)
    }
    /// Atomically takes pending `dirty`, assigns the next checkpoint mark, and reads `relevantCommitRevision`.
    func takeDirtyMarkedWithRevision() -> (dirty: MirrorDirty, mark: Int, revision: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return takeDirtyMarkedLocked()
    }
    private func takeDirtyMarkedLocked() -> (dirty: MirrorDirty, mark: Int, revision: UInt64) {
        let value = dirty
        dirty = MirrorDirty()
        mark += 1
        taken.append((mark, value))
        // Reads that never get saved (failing, discarded) must not grow this: merging two keeps the later mark, so the
        // merged entry stays until a read that covers both is saved.
        if taken.count > 32 {
            var merged = taken.removeFirst().dirty
            merged.formUnion(taken[0].dirty)
            taken[0].dirty = merged
        }
        return (value, mark, _relevantCommitRevision)
    }
    /// The tables committed to since the last call, sorted, and clears them.
    func take() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let tables = committed.sorted()
        committed = []
        return tables
    }
    /// Whether a relevant commit landed since the last call, and clears it.
    func takeRelevant() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = relevant
        relevant = false
        return value
    }
    /// Whether a `job` commit landed since the last call, and clears it.
    func takeHealthChanged() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = healthChanged
        healthChanged = false
        return value
    }
    /// Whether commits are judged against an adopted read's region yet (false: every watched commit is relevant).
    var filtering: Bool {
        lock.lock(); defer { lock.unlock() }
        return installed && region != nil
    }
    /// Called on the writer's queue right after `add(transactionObserver:)`.
    func markInstalled() {
        lock.lock(); installed = true; lock.unlock()
    }
    /// BAT4: added only now. When a read already took what was pending (`takeDirtyMarked`), commits after it and before
    /// this went unseen, so what is pending is `full`. Before any read, `dirty` is still `full` from the start.
    func markUnseen() {
        lock.lock()
        if mark > 0 { dirty.full = true; writeLocked() }
        lock.unlock()
    }
    /// Watches what an applied read selected from now on. Returns true when that region reaches outside the one in
    /// force while the read ran: a commit there during the read was not judged relevant, so the caller reads again.
    /// `statements` are the SQL behind `next`, kept in the journal so a relaunch filters as this launch did.
    @discardableResult func adopt(_ next: DatabaseRegion, statements: Set<String>? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let widened = region.map { $0.union(next) != $0 } ?? false
        region = next
        if regionStatements != statements { regionStatements = statements; writeRegionLocked() }
        return widened
    }
    /// Back to every watched table (sign-out, switching off): the next read sets the region again. No saved read is
    /// reused after this.
    func reset() {
        lock.lock(); region = nil; dirty = MirrorDirty(full: true); base = nil; taken = []; regionStatements = nil
        pendingHealth = false; healthChanged = false
        writeLocked(); writeRegionLocked(); lock.unlock()
    }
    /// BAT3: a partial read selected only part of the library's region, so it widens the region in force instead of
    /// replacing it (the recaps it reused still read the rest). Returns what `adopt` returns.
    @discardableResult func widen(_ part: DatabaseRegion, statements: Set<String>? = nil) -> Bool {
        lock.lock(); let current = region, known = regionStatements; lock.unlock()
        // Still watching every table (no full read adopted yet): keep doing so.
        guard let current else { return false }
        return adopt(current.union(part), statements: known.flatMap { known in statements.map { known.union($0) } })
    }
}

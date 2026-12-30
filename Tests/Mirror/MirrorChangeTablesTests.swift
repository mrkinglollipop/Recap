import XCTest
import GRDB
@testable import Recap

/// Battery diagnostic: the mirror names the watched tables written since its last read, and only committed ones.
final class MirrorChangeTablesTests: XCTestCase {
    func testNamesCommittedWatchedTablesOnceAndSkipsUnreadAndRolledBack() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE conversation(id INTEGER PRIMARY KEY, title TEXT)")
            try db.execute(sql: "CREATE TABLE setting(key TEXT PRIMARY KEY, value TEXT)")
            try db.execute(sql: "CREATE TABLE capture_progress(id INTEGER PRIMARY KEY, n INTEGER)")
        }
        let tables = MirrorChangeTables()
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(title) VALUES('a')")
            try db.execute(sql: "INSERT INTO capture_progress(n) VALUES(1)")
        }
        try? queue.write { db in
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES('k','v')")
            throw DatabaseError(resultCode: .SQLITE_ABORT)
        }
        XCTAssertEqual(tables.take(), ["conversation"])
        XCTAssertEqual(tables.take(), [])
        try queue.write { db in try db.execute(sql: "INSERT INTO setting(key,value) VALUES('k','v')") }
        XCTAssertEqual(tables.take(), ["setting"])
    }

    /// MIR-JOB: recap-writing rows name the recaps of the extract jobs they lead to; a day job names none. Neither asks
    /// for a whole-library read. A row gone before it is looked up still does.
    func testRecapJobRowsNameTheirRecapsInsteadOfTheWholeLibrary() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE conversation(id INTEGER PRIMARY KEY, run_id INTEGER);
                CREATE TABLE job(id INTEGER PRIMARY KEY, kind TEXT, target TEXT, generation TEXT, state TEXT);
                CREATE TABLE run(id INTEGER PRIMARY KEY, kind TEXT, target TEXT, finished_at INTEGER);
                CREATE TABLE batch_submission(id INTEGER PRIMARY KEY, state TEXT);
                CREATE TABLE batch_member(submission_id INTEGER, job_id INTEGER, result_at INTEGER);
                CREATE TABLE server_first_recap_batch(submission_id INTEGER PRIMARY KEY, saved INTEGER);
                CREATE TABLE server_first_recap_handoff(id TEXT PRIMARY KEY, generation TEXT, body BLOB);
                INSERT INTO conversation(id) VALUES(7),(8),(9);
                INSERT INTO job(id,kind,target,generation,state) VALUES(1,'extract','7','g7','queued'),(2,'day','2026-12-08','gd','queued'),
                  (3,'extract','8','g8','batched'),(4,'extract','9','g9','queued');
                INSERT INTO batch_submission(id,state) VALUES(5,'creating');
                INSERT INTO batch_member(submission_id,job_id) VALUES(5,3);
                """)
        }
        let tables = MirrorChangeTables()
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        func dirty(_ sql: String) throws -> MirrorDirty {
            _ = tables.takeDirty()
            try queue.write { db in try db.execute(sql: sql) }
            return tables.takeDirty()
        }
        XCTAssertEqual(try dirty("UPDATE job SET state='sending' WHERE id IN (1,2)"), MirrorDirty(conversations: [7]))
        XCTAssertEqual(try dirty("UPDATE job SET state='done' WHERE id=2"), MirrorDirty())
        XCTAssertEqual(try dirty("""
            INSERT INTO run(id,kind,target,finished_at) VALUES(10,'extract','9',1); UPDATE conversation SET run_id=10 WHERE id=9
            """), MirrorDirty(conversations: [9]))
        XCTAssertEqual(try dirty("UPDATE batch_member SET result_at=1"), MirrorDirty(conversations: [8]))
        XCTAssertEqual(try dirty("UPDATE batch_submission SET state='open'"), MirrorDirty(conversations: [8]))
        XCTAssertEqual(try dirty("INSERT INTO server_first_recap_batch(submission_id,saved) VALUES(5,0)"), MirrorDirty(conversations: [8]))
        XCTAssertEqual(try dirty("INSERT INTO server_first_recap_handoff(id,generation,body) VALUES('h','g7',x'00')"),
                       MirrorDirty(conversations: [7]))
        // An unapplied run goes with an update to its own job, which places the recap.
        XCTAssertEqual(try dirty("DELETE FROM run WHERE id=10; UPDATE job SET state='queued' WHERE id=4"), MirrorDirty(conversations: [9]))
        XCTAssertTrue(try dirty("DELETE FROM server_first_recap_handoff").full, "a delete with nothing to place it")
        // A run names its own target and every recap whose stored writer it is (a split part keeps its parent's run).
        XCTAssertEqual(try dirty("""
            INSERT INTO run(id,kind,target,finished_at) VALUES(12,'extract','7',1); UPDATE conversation SET run_id=12 WHERE id=8
            """), MirrorDirty(conversations: [7, 8]))
        XCTAssertEqual(try dirty("UPDATE run SET finished_at=2 WHERE id=12"), MirrorDirty(conversations: [7, 8]))
        // A row gone before it is looked up.
        var gone = MirrorDirty()
        try queue.read { db in try gone.map(db, rows: ["job": [999]]) }
        XCTAssertTrue(gone.full)
    }

    /// BAT4 (Bugbot on #963): before a watched commit lands, the journal already asks for a whole-library read, so a kill
    /// between the commit and the exact journal write cannot leave a journal that misses the commit.
    func testJournalCoversACommitBeforeItLands() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let journal = dir.appendingPathComponent("db" + MirrorChangeTables.journalSuffix)
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE setting(key TEXT PRIMARY KEY, value TEXT);
                CREATE TABLE conversation(id INTEGER PRIMARY KEY, title TEXT);
                CREATE TABLE item(id INTEGER PRIMARY KEY, conversation_id INTEGER, text TEXT);
                INSERT INTO conversation(id,title) VALUES(1,'Before');
                INSERT INTO item(id,conversation_id,text) VALUES(10,1,'Initial');
                """)
        }
        let tables = MirrorChangeTables(journal: journal)
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        tables.startJournal()
        let initialMark = tables.takeDirtyMarked().mark
        tables.covered(by: "saved", through: initialMark)
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "saved", dirty: MirrorDirty(), interruptedCommit: nil))

        let seen = JournalAtCommit(journal) {
            tables.covered(by: "during-setting", through: initialMark)
        }
        queue.add(transactionObserver: seen, extent: .observerLifetime)
        try queue.write { db in try db.execute(sql: "INSERT INTO setting(key,value) VALUES('k','v')") }
        XCTAssertEqual(seen.full, true, "written before the commit")
        XCTAssertEqual(seen.interrupted, true, "interrupted marker written before commit")
        XCTAssertEqual(seen.baseAfterCover, "during-setting")
        XCTAssertEqual(seen.fullAfterCover, true, "covered() must keep the precommit full sentinel")
        XCTAssertEqual(seen.interruptedAfterCover, true, "covered() must keep the interrupted marker")
        // Normal deferred full keeps its base on resume (interruptedCommit is cleared after commit).
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "during-setting", dirty: MirrorDirty(full: true), interruptedCommit: nil))
        let deferredQueue = try DatabaseQueue()
        let reopenedDeferred = MirrorChangeTables(journal: journal)
        reopenedDeferred.resume(in: deferredQueue)
        XCTAssertEqual(reopenedDeferred.journalBase, "during-setting")
        XCTAssertTrue(reopenedDeferred.takeDirty().full)
        // A read that took the commit is replaced by the saved read: the commit is pending again.
        XCTAssertTrue(tables.takeDirtyMarked().dirty.full)
        XCTAssertTrue(tables.takeDirty().isEmpty)
        tables.restoreTaken()
        XCTAssertTrue(tables.takeDirty().full)

        // Mapped commit (item edit) interleaved with covered(): interrupted marker survives in the commit window
        // (so reopen fails closed with journalBase == nil), then postcommit mapping clears it and writes the exact recap id.
        let beforeItemMark = tables.takeDirtyMarked().mark
        tables.covered(by: "before-item", through: beforeItemMark)
        seen.onWillCommit = {
            tables.covered(by: "during-item", through: beforeItemMark)
            guard let reopenQueue = try? DatabaseQueue() else { return }
            let crashed = MirrorChangeTables(journal: journal)
            crashed.resume(in: reopenQueue)
            seen.reopenedBaseDuringCommit = crashed.journalBase
            seen.reopenedFullDuringCommit = crashed.takeDirty().full
        }
        try queue.write { db in try db.execute(sql: "UPDATE item SET text='Edited' WHERE id=10") }
        XCTAssertEqual(seen.full, true)
        XCTAssertEqual(seen.baseAfterCover, "during-item")
        XCTAssertEqual(seen.fullAfterCover, true)
        XCTAssertEqual(seen.interruptedAfterCover, true)
        XCTAssertNil(seen.reopenedBaseDuringCommit, "reopen during commit window fails closed and rejects checkpoint")
        XCTAssertEqual(seen.reopenedFullDuringCommit, true, "reopen during commit window sees full=true")
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "during-item", dirty: MirrorDirty(conversations: [1]), interruptedCommit: nil))
        let afterCommitQueue = try DatabaseQueue()
        let reopenedAfterCommit = MirrorChangeTables(journal: journal)
        reopenedAfterCommit.resume(in: afterCommitQueue)
        XCTAssertEqual(reopenedAfterCommit.journalBase, "during-item")
        XCTAssertEqual(reopenedAfterCommit.takeDirty(), MirrorDirty(conversations: [1]))

        // Rollback interleaved with covered(): sentinel and interrupted marker survive until rollback clears both.
        let beforeRollbackMark = tables.takeDirtyMarked().mark
        tables.covered(by: "before-rollback", through: beforeRollbackMark)
        seen.shouldRollback = true
        seen.onWillCommit = {
            tables.covered(by: "during-rollback", through: beforeRollbackMark)
        }
        XCTAssertThrowsError(try queue.write { db in try db.execute(sql: "UPDATE item SET text='Aborted' WHERE id=10") })
        XCTAssertEqual(seen.full, true)
        XCTAssertEqual(seen.baseAfterCover, "during-rollback")
        XCTAssertEqual(seen.fullAfterCover, true)
        XCTAssertEqual(seen.interruptedAfterCover, true)
        XCTAssertEqual(try queue.read { try String.fetchOne($0, sql: "SELECT text FROM item WHERE id=10") }, "Edited")
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "during-rollback", dirty: MirrorDirty(), interruptedCommit: nil))
        let afterRollbackQueue = try DatabaseQueue()
        let reopenedAfterRollback = MirrorChangeTables(journal: journal)
        reopenedAfterRollback.resume(in: afterRollbackQueue)
        XCTAssertEqual(reopenedAfterRollback.journalBase, "during-rollback")
        XCTAssertEqual(reopenedAfterRollback.takeDirty(), MirrorDirty())

        // A row-local conversation update sets and clears the sentinel without leaving full=true stuck on disk.
        seen.shouldRollback = false
        let beforeConversationMark = tables.takeDirtyMarked().mark
        tables.covered(by: "before-conversation", through: beforeConversationMark)
        seen.onWillCommit = {
            tables.covered(by: "during-conversation", through: beforeConversationMark)
        }
        try queue.write { db in try db.execute(sql: "UPDATE conversation SET title='After' WHERE id=1") }
        XCTAssertEqual(seen.full, true)
        XCTAssertEqual(seen.baseAfterCover, "during-conversation")
        XCTAssertEqual(seen.fullAfterCover, true)
        XCTAssertEqual(seen.interruptedAfterCover, true)
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "during-conversation", dirty: MirrorDirty(), interruptedCommit: nil))
        let afterConversationQueue = try DatabaseQueue()
        let reopenedAfterConversation = MirrorChangeTables(journal: journal)
        reopenedAfterConversation.resume(in: afterConversationQueue)
        XCTAssertEqual(reopenedAfterConversation.journalBase, "during-conversation")
        XCTAssertEqual(reopenedAfterConversation.takeDirty(), MirrorDirty())
    }

    /// `conversation` inserts and updates stay clean in the journal because `MirrorDocument.read` compares each
    /// row's columns and effective `pendantEndExclusive`; deletes stay ordinary deferred `full`.
    func testConversationUpdatesStayCleanAndDeletesStayFull() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let journal = dir.appendingPathComponent("db" + MirrorChangeTables.journalSuffix)
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE conversation(
                    id INTEGER PRIMARY KEY,
                    start_time INTEGER NOT NULL,
                    end_time INTEGER NOT NULL,
                    day TEXT NOT NULL DEFAULT '2026-12-25',
                    transcript_rev INTEGER NOT NULL DEFAULT 0,
                    state TEXT NOT NULL DEFAULT 'closed',
                    ambient INTEGER NOT NULL DEFAULT 0,
                    import_id INTEGER
                );
                INSERT INTO conversation(id,start_time,end_time,state,import_id) VALUES(1,1000,2500,'closed',NULL);
                INSERT INTO conversation(id,start_time,end_time,state,import_id) VALUES(2,2001,3500,'closed',NULL);
                """)
        }
        let tables = MirrorChangeTables(journal: journal)
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        tables.startJournal()
        func settle(_ name: String) {
            let mark = tables.takeDirtyMarked().mark
            tables.covered(by: name, through: mark)
        }
        func writeAndTake(_ sql: String) throws -> MirrorDirty {
            try queue.write { db in try db.execute(sql: sql) }
            return tables.takeDirty()
        }

        // Production-shaped update naming unchanged start_time stays clean (no full, no broad span).
        settle("local")
        XCTAssertEqual(try writeAndTake("UPDATE conversation SET start_time=1000,end_time=2600,day='2026-12-25',transcript_rev=transcript_rev+1 WHERE id=1"),
                       MirrorDirty())
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "local", dirty: MirrorDirty(), interruptedCommit: nil))

        // Insert and membership updates stay clean postcommit while keeping the precommit sentinel across covered().
        settle("before-insert")
        let seen = JournalAtCommit(journal) {
            tables.covered(by: "during-insert", through: 0)
        }
        queue.add(transactionObserver: seen, extent: .observerLifetime)
        XCTAssertEqual(try writeAndTake("INSERT INTO conversation(id,start_time,end_time,state,import_id) VALUES(3,2000,2200,'closed',NULL)"),
                       MirrorDirty())
        XCTAssertEqual(seen.fullAfterCover, true)
        XCTAssertEqual(seen.interruptedAfterCover, true)
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "during-insert", dirty: MirrorDirty(), interruptedCommit: nil))

        seen.onWillCommit = {}
        XCTAssertEqual(try writeAndTake("UPDATE conversation SET state='merged' WHERE id=3"), MirrorDirty())
        XCTAssertEqual(try writeAndTake("UPDATE conversation SET import_id=9 WHERE id=3"), MirrorDirty())
        XCTAssertEqual(try writeAndTake("UPDATE conversation SET start_time=2000 WHERE id=2"), MirrorDirty())

        // Delete stays ordinary deferred full (clears interruptedCommit once committed).
        settle("before-delete")
        let deletedDirty = try writeAndTake("DELETE FROM conversation WHERE id=3")
        XCTAssertEqual(deletedDirty, MirrorDirty(full: true))
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(
            base: "before-delete", dirty: MirrorDirty(full: true), interruptedCommit: nil))
        let reopenDeleteQueue = try DatabaseQueue()
        let reopenedDelete = MirrorChangeTables(journal: journal)
        reopenedDelete.resume(in: reopenDeleteQueue)
        XCTAssertEqual(reopenedDelete.journalBase, "before-delete")
        XCTAssertEqual(reopenedDelete.takeDirty(), MirrorDirty(full: true))
    }

    /// `relevantCommitRevision` increments once per relevant `databaseDidCommit`, never on irrelevant writes or
    /// rollbacks, and is never reset or consumed by dirty reads, `takeRelevant`, `reset`, or `endJournal`.
    func testRelevantCommitRevisionIsMonotonicAndNonConsuming() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let journal = dir.appendingPathComponent("db" + MirrorChangeTables.journalSuffix)
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE capture_progress(id INTEGER PRIMARY KEY, n INTEGER);
                CREATE TABLE conversation(id INTEGER PRIMARY KEY, start_time INTEGER, end_time INTEGER, state TEXT, import_id INTEGER);
                CREATE TABLE item(id INTEGER PRIMARY KEY, conversation_id INTEGER, text TEXT);
                CREATE TABLE setting(key TEXT PRIMARY KEY, value TEXT);
                INSERT INTO conversation(id,start_time,end_time,state,import_id) VALUES(1,1000,2000,'closed',NULL);
                INSERT INTO item(id,conversation_id,text) VALUES(10,1,'Initial');
                """)
        }
        let tables = MirrorChangeTables(journal: journal)
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        tables.startJournal()
        XCTAssertEqual(tables.relevantCommitRevision, 0)

        // Unread table write and rollback do not advance revision.
        try queue.write { db in try db.execute(sql: "INSERT INTO capture_progress(n) VALUES(1)") }
        XCTAssertEqual(tables.relevantCommitRevision, 0)
        try? queue.write { db in
            try db.execute(sql: "UPDATE item SET text='RolledBack' WHERE id=10")
            throw DatabaseError(resultCode: .SQLITE_ABORT)
        }
        XCTAssertEqual(tables.relevantCommitRevision, 0)

        let initial = tables.takeDirtyMarkedWithRevision()
        XCTAssertTrue(initial.dirty.full)
        XCTAssertEqual(initial.revision, 0)
        tables.covered(by: "cp0", through: initial.mark)

        // Mapped commit, row-local conversation update, and unmapped commit each increment by 1.
        try queue.write { db in try db.execute(sql: "UPDATE item SET text='One' WHERE id=10") }
        XCTAssertEqual(tables.relevantCommitRevision, 1)
        let afterItem = tables.takeDirtyMarkedWithRevision()
        XCTAssertEqual(afterItem.dirty, MirrorDirty(conversations: [1]))
        XCTAssertEqual(afterItem.revision, 1)
        XCTAssertEqual(tables.relevantCommitRevision, 1, "reading does not consume revision")
        XCTAssertEqual(tables.takeDirtyMarkedWithRevision().dirty, MirrorDirty())

        try queue.write { db in try db.execute(sql: "UPDATE conversation SET end_time=2100 WHERE id=1") }
        XCTAssertEqual(tables.relevantCommitRevision, 2)
        try queue.write { db in try db.execute(sql: "INSERT INTO setting(key,value) VALUES('k','v')") }
        XCTAssertEqual(tables.relevantCommitRevision, 3)

        _ = tables.takeRelevant()
        _ = tables.takeDirty()
        tables.restoreTaken()
        tables.covered(by: "cp1", through: afterItem.mark)
        tables.reset()
        tables.endJournal()
        XCTAssertEqual(tables.relevantCommitRevision, 3, "reset/endJournal/consumption never rewind revision")
    }

    /// If journaling starts between `databaseWillCommit` and `databaseDidCommit`, it still writes `full = true`
    /// until the postcommit mapping merges the exact change.
    func testStartJournalDuringCommitWritesPrecommitSentinel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let journal = dir.appendingPathComponent("db" + MirrorChangeTables.journalSuffix)
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE conversation(id INTEGER PRIMARY KEY, title TEXT);
                CREATE TABLE item(id INTEGER PRIMARY KEY, conversation_id INTEGER, text TEXT);
                INSERT INTO conversation(id,title) VALUES(1,'Before');
                INSERT INTO item(id,conversation_id,text) VALUES(10,1,'Initial');
                """)
        }
        let tables = MirrorChangeTables(journal: journal)
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        // Clear both dirty and taken so only the precommit sentinel can produce full=true when journaling starts mid-commit.
        let initialMark = tables.takeDirtyMarked().mark
        tables.covered(by: "pre", through: initialMark)
        let seen = JournalAtCommit(journal) {
            tables.startJournal()
        }
        queue.add(transactionObserver: seen, extent: .observerLifetime)
        try queue.write { db in try db.execute(sql: "UPDATE item SET text='Edited' WHERE id=10") }
        XCTAssertEqual(seen.fullAfterCover, true, "startJournal() mid-commit writes full=true")
        XCTAssertEqual(seen.interruptedAfterCover, true, "startJournal() mid-commit marks interruptedCommit=true")
        XCTAssertEqual(try readJournal(journal), JournalSnapshot(base: "pre", dirty: MirrorDirty(conversations: [1]), interruptedCommit: nil))
    }

    /// Checkpoints written by earlier format versions (before the precommit sentinel lock fix) are rejected once so
    /// the next launch rebuilds from the database.
    func testCheckpointRejectsOlderFormatVersion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("db" + MirrorReadCheckpoint.suffix)
        let identity = MirrorReadCheckpoint.Identity(account: "acct-test", migrations: "mig-test", databaseFile: "1@1")
        let built = MirrorDocument.Cache.Built(
            document: Data("{\"id\":1}".utf8), audio: nil, audioFingerprint: nil, serverAudio: false,
            extendedSemanticRange: nil, mirrored: MirrorProfiles.Conversation(start: 0, lines: [:]),
            named: [], carriesAccountSets: false)
        let cache = MirrorDocument.Cache(entries: [1: .init(row: [Int64(1).databaseValue], processed: true, built: built)])
        let checkpoint = MirrorReadCheckpoint(url: url)
        let captured = CapturedID()
        checkpoint.save(cache, identity: identity, wholeLibraryRead: nil, leftoverFull: false) { id in
            captured.value = id
        }
        checkpoint.drain()
        let savedID = try XCTUnwrap(captured.value)
        let loadedCurrent = await checkpoint.load(checkpoint: savedID, identity: identity)
        XCTAssertEqual(loadedCurrent?.cache, cache)

        do {
            let db = try DatabaseQueue(path: url.path)
            let storedFormat = try await db.read { try Int.fetchOne($0, sql: "SELECT format FROM meta WHERE id=1") }
            XCTAssertEqual(storedFormat, MirrorReadCheckpoint.format)
            XCTAssertGreaterThan(MirrorReadCheckpoint.format, 1, "format bump discards pre-fix checkpoints once")
            try await db.write { try $0.execute(sql: "UPDATE meta SET format=1 WHERE id=1") }
        }

        let reopened = MirrorReadCheckpoint(url: url)
        let loadedOld = await reopened.load(checkpoint: savedID, identity: identity)
        XCTAssertNil(loadedOld, "format 1 checkpoint is not reused")

        let freshCaptured = CapturedID()
        let freshCache = MirrorDocument.Cache(entries: [2: .init(row: [Int64(2).databaseValue], processed: true, built: nil)])
        reopened.save(freshCache, identity: identity, wholeLibraryRead: nil, leftoverFull: false) { id in
            freshCaptured.value = id
        }
        reopened.drain()
        let freshID = try XCTUnwrap(freshCaptured.value)
        let loadedFresh = await reopened.load(checkpoint: freshID, identity: identity)
        XCTAssertEqual(loadedFresh?.cache, freshCache)
    }

    private func readJournal(_ url: URL) throws -> JournalSnapshot {
        let decoded = try JSONDecoder().decode(MirrorChangeTables.Journal.self, from: Data(contentsOf: url))
        return JournalSnapshot(base: decoded.base, dirty: decoded.dirty, interruptedCommit: decoded.interruptedCommit)
    }
}

private struct JournalSnapshot: Equatable {
    var base: String?
    var dirty: MirrorDirty
    var interruptedCommit: Bool?
}

private final class CapturedID: @unchecked Sendable {
    var value: String?
}

/// Reads the journal as the commit is about to land (added after the journal's own observer, so it runs after it),
/// optionally invoking `covered` and rolling back to test interleaving deterministically.
private final class JournalAtCommit: TransactionObserver, @unchecked Sendable {
    let url: URL
    var onWillCommit: () -> Void
    var shouldRollback = false
    var full: Bool?
    var interrupted: Bool?
    var baseAfterCover: String?
    var fullAfterCover: Bool?
    var interruptedAfterCover: Bool?
    var reopenedBaseDuringCommit: String?
    var reopenedFullDuringCommit: Bool?

    init(_ url: URL, onWillCommit: @escaping () -> Void = {}) {
        self.url = url
        self.onWillCommit = onWillCommit
    }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseWillCommit() throws {
        let before = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(MirrorChangeTables.Journal.self, from: $0) }
        full = before?.dirty.full
        interrupted = before?.interruptedCommit
        onWillCommit()
        let after = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(MirrorChangeTables.Journal.self, from: $0) }
        baseAfterCover = after?.base
        fullAfterCover = after?.dirty.full
        interruptedAfterCover = after?.interruptedCommit
        if shouldRollback { throw DatabaseError(resultCode: .SQLITE_ABORT) }
    }
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
}

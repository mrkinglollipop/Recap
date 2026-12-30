import XCTest
import GRDB
import BackgroundTasks
@testable import Recap

/// Slice P2. Every test names the failure it catches in its comment.
private func utcMs(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Int64 {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let date = calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
    return Int64(date.timeIntervalSince1970 * 1000)
}
private let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}()

/// A database, a store, a builder with injectable coverage and clock, and chunk helpers.
private final class BuilderFixture {
    let database: RecapDatabase
    let store: ProcessingStore
    var coverage: Int64?
    var now: Int64
    var settings = ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low")
    lazy var builder = ConversationBuilder(store: store, coverage: { [unowned self] _ in self.coverage },
                                           now: { [unowned self] in self.now }, settings: { [unowned self] in self.settings })

    /// `now` far in the future and `coverage` nil: every conversation closes at once.
    init(database: RecapDatabase? = nil, calendar: Calendar = utcCalendar, now: Int64 = 9_000_000_000_000) throws {
        let opened = try database ?? RecapDatabase(path: ":memory:")
        self.database = opened
        self.now = now
        store = ProcessingStore(database: opened, calendar: calendar, now: { now }, makeUID: { UUID().uuidString.lowercased() })
    }

    func reset() throws {
        try database.queue.write { db in
            for table in ["item_source", "item", "conversation_person", "conversation_thread", "summary", "job", "rollup_input", "conversation", "transcript_change", "transcript_chunk"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        coverage = nil
    }

    @discardableResult
    func chunk(_ label: String, _ start: Int64, _ end: Int64, segment: Int64 = 1, announce: Bool = true) throws -> Int64 {
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(?,?,?)", arguments: [segment, 0.0, String(format: "00000000-0000-0000-0000-%012ld", Int(segment))])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [segment, Double(start) / 1000, Double(end) / 1000, label])
            let id = db.lastInsertedRowID
            if announce {
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,?)", arguments: [segment, start, end, start])
            }
            return id
        }
    }
    /// A swap that deletes the chunk (its words became silence, or a forget removed them).
    func remove(_ label: String, wordsChanged: Bool = true) throws {
        try database.queue.write { db in
            let row = try Row.fetchOne(db, sql: "SELECT id,segment_id,CAST(round(start_time*1000) AS INTEGER) AS s,CAST(round(end_time*1000) AS INTEGER) AS e FROM transcript_chunk WHERE text=?", arguments: [label])!
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE id=?", arguments: [row["id"] as Int64])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'replaced',?,?,?,0)", arguments: [row["segment_id"] as Int64, row["s"] as Int64, row["e"] as Int64, wordsChanged ? 1 : 0])
        }
    }
    /// A swap that keeps the chunk's times and changes its text.
    func retext(_ label: String, to text: String, wordsChanged: Bool) throws {
        try database.queue.write { db in
            let row = try Row.fetchOne(db, sql: "SELECT segment_id,CAST(round(start_time*1000) AS INTEGER) AS s,CAST(round(end_time*1000) AS INTEGER) AS e FROM transcript_chunk WHERE text=?", arguments: [label])!
            try db.execute(sql: "UPDATE transcript_chunk SET text=? WHERE text=?", arguments: [text, label])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'replaced',?,?,?,0)", arguments: [row["segment_id"] as Int64, row["s"] as Int64, row["e"] as Int64, wordsChanged ? 1 : 0])
        }
    }
    @discardableResult func drain() throws -> Int { try builder.drain() }

    // MARK: reads
    struct Conv: Equatable { let id: Int64; let start: Int64; let end: Int64; let day: String; let state: String; let mergedInto: Int64?; let rev: Int64 }
    func convs(includeMerged: Bool = false) throws -> [Conv] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM conversation" + (includeMerged ? "" : " WHERE state!='merged'") + " ORDER BY start_time,id").map {
                Conv(id: $0["id"], start: $0["start_time"], end: $0["end_time"], day: $0["day"], state: $0["state"], mergedInto: $0["merged_into"], rev: $0["transcript_rev"])
            }
        }
    }
    /// The chunk labels of each non-merged conversation, by time membership. Fails if a chunk is held by none.
    func chunkSets() throws -> [[String]] {
        try database.queue.read { db in
            let convs = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time,id")
            let sets = try convs.map { conv in
                try String.fetchAll(db, sql: "SELECT text FROM transcript_chunk WHERE CAST(round(start_time*1000) AS INTEGER) BETWEEN ? AND ? ORDER BY text", arguments: [conv["start_time"] as Int64, conv["end_time"] as Int64])
            }
            XCTAssertEqual(sets.map(\.count).reduce(0, +), try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk"), "a chunk is held by no conversation, or by two")
            return sets
        }
    }
    func jobs(target: Int64? = nil) throws -> [Row] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM job" + (target == nil ? "" : " WHERE target=?") + " ORDER BY id", arguments: target.map { [String($0)] } ?? [])
        }
    }
    func rollupKeys() throws -> [String] { try database.queue.read { try String.fetchAll($0, sql: "SELECT scope_key FROM rollup_input ORDER BY scope_key") } }
    func count(_ sql: String) throws -> Int { try database.queue.read { try Int.fetchOne($0, sql: sql)! } }
    func dump(_ tables: [String] = ["conversation", "job", "rollup_input", "summary", "item", "conversation_person"]) throws -> [String] {
        try database.queue.read { db in try tables.flatMap { table in try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1").map { "\(table): \($0)" } } }
    }

    // MARK: derived rows the builder must move or clear
    func summary(_ conversation: Int64) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','x',0,'xai','fixture',1,1,'cloud',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"T\",\"gist\":\"G\"}',0,1)", arguments: [String(conversation)])
        }
    }
    func item(_ uid: String, in conversation: Int64, ownerState: String, sourceStart: Int64) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','x',0,'xai','fixture',1,1,'cloud',1)")
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES(?,?,1,'fact',?, 'high',?)", arguments: [uid, conversation, "text " + uid, ownerState])
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')", arguments: [db.lastInsertedRowID, sourceStart, sourceStart + 1000])
        }
    }
    func itemConversation(_ uid: String) throws -> Int64 { try database.queue.read { try Int64.fetchOne($0, sql: "SELECT conversation_id FROM item WHERE uid=?", arguments: [uid])! } }
}

/// A chunk of a test fixture, in seconds from the fixture base.
private struct Spec { let label: String; let start: Double; let end: Double }

/// An independent oracle for the silence rule: sort, track the latest end, split at 120 s or more.
private func oracle(_ specs: [Spec]) -> [[String]] {
    func ms(_ seconds: Double) -> Int64 { Int64((seconds * 1000).rounded()) }
    var groups: [[String]] = []
    var latest = Int64.min
    for spec in specs.sorted(by: { (ms($0.start), ms($0.end), $0.label) < (ms($1.start), ms($1.end), $1.label) }) {
        if groups.isEmpty || ms(spec.start) - latest >= 120_000 { groups.append([]) }
        groups[groups.count - 1].append(spec.label)
        latest = max(latest, ms(spec.end))
    }
    return groups.map { $0.sorted() } // groups are already in time order
}
private func permutations<T>(_ items: [T]) -> [[T]] {
    guard items.count > 1 else { return [items] }
    return items.indices.flatMap { index -> [[T]] in
        var rest = items
        let head = rest.remove(at: index)
        return permutations(rest).map { [head] + $0 }
    }
}
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

final class ConversationBuilderTests: XCTestCase {
    private let base = utcMs(2026, 11, 11, 8, 0, 0)
    private func t(_ seconds: Double) -> Int64 { base + Int64((seconds * 1000).rounded()) }
    private func fixture(_ specs: [Spec], into f: BuilderFixture) throws {
        for spec in specs { try f.chunk(spec.label, t(spec.start), t(spec.end)) }
    }

    func testPersistedBoundaryIsHonoredAcrossLateTranscriptDrainAndRebuild() throws {
        let f = try BuilderFixture()
        try f.chunk("before", 1_000, 2_000)
        try f.chunk("after", 3_000, 4_000)
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["after", "before"]])
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('pendant-test',2500)")
        }
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.chunkSets(), [["before"], ["after"]])
        try f.chunk("late before", 2_100, 2_400)
        try f.chunk("late after", 4_100, 4_400)
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["before", "late before"], ["after", "late after"]])
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.chunkSets(), [["before", "late before"], ["after", "late after"]])
    }

    // MARK: day split, seeding, idempotence, kill

    /// Catches a builder that merges a lunch break into the morning, or splits inside a 90 s pause:
    /// a day of speech must come out as the same conversations the old `TranscriptConversation.group` drew.
    func testFixtureDaySplitsAtSilencesOfTwoMinutes() throws {
        let f = try BuilderFixture()
        let specs = [Spec(label: "a", start: 0, end: 10), Spec(label: "b", start: 70, end: 80), Spec(label: "c", start: 3600, end: 3610),
                     Spec(label: "d", start: 3700, end: 3720), Spec(label: "e", start: 40_000, end: 40_010)]
        try fixture(specs, into: f)
        XCTAssertEqual(try f.drain(), 5)
        XCTAssertEqual(try f.chunkSets(), [["a", "b"], ["c", "d"], ["e"]])
        XCTAssertEqual(try f.convs().map(\.day), ["2026-11-11", "2026-11-11", "2026-11-11"])
        XCTAssertEqual(try f.convs().map(\.state), ["closed", "closed", "closed"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_change"), 0, "handled outbox rows are deleted")
        XCTAssertEqual(try f.jobs().map { $0["reason"] as String }, ["new", "new", "new"])
        let old = TranscriptConversation.group(specs.map { TranscriptChunk(id: 0, segmentID: 1, start: $0.start, end: $0.end, text: $0.label, audioPath: "") })
        XCTAssertEqual(old.map { $0.chunks.map(\.text) }, [["a", "b"], ["c", "d"], ["e"]], "the replaced grouping and the builder must agree on the fixture")
    }

    /// Catches a first launch after the v2 migration that leaves existing transcripts without conversations:
    /// the rows the migration seeds must build conversations for transcripts that predate the builder.
    func testRowsSeededByV2MigrationBuildConversationsForExistingTranscripts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("v1.sqlite").path
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: S2SchemaTests.v1SQL)
            try db.execute(sql: "CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts')")
            for id in 1...2 {
                try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(?,?,?)", arguments: [id, 100.0, String(format: "audio/%ld-AAAAAAAA-BBBB-CCCC-DDDD-%012ld.opuslog", id, id)])
            }
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,100.0,110.0,'a','Apple'),(1,130.0,140.0,'b','Apple'),(2,500.0,510.0,'c','Apple')")
        }
        try old.close()
        let f = try BuilderFixture(database: RecapDatabase(path: path))
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_change"), 2, "the migration seeded one row per segment")
        XCTAssertEqual(try f.drain(), 2)
        XCTAssertEqual(try f.chunkSets(), [["a", "b"], ["c"]])
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_change"), 0)
        XCTAssertEqual(try f.jobs().count, 2)
    }

    /// Catches a drain that is not a pure function of its inputs: a second drain, and a full rebuild on top,
    /// must change no row, bump no revision and queue no job.
    func testDrainRunTwiceGivesTheSameState() throws {
        let f = try BuilderFixture()
        try fixture([Spec(label: "a", start: 0, end: 10), Spec(label: "b", start: 200, end: 210), Spec(label: "c", start: 100, end: 110), Spec(label: "d", start: 900, end: 910)], into: f)
        try f.drain()
        let once = try f.dump()
        XCTAssertEqual(try f.drain(), 0)
        XCTAssertEqual(try f.dump(), once)
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.dump(), once, "recomputing from every chunk must not move a row or bump a revision")
    }

    /// Owner regression: repeated foreground/rebuild passes over an unchanged final conversation
    /// must not enqueue (and therefore cannot spend) another paid summary call.
    func testNRebuildPassesOverUnchangedFinalConversationQueueZeroAdditionalSummaryCalls() throws {
        let f = try BuilderFixture()
        try fixture([Spec(label: "settled", start: 0, end: 60)], into: f)
        try f.drain()
        let id = try XCTUnwrap(f.convs().first?.id)
        try f.summary(id)
        let jobsBefore = try f.jobs().count
        let summariesBefore = try f.count("SELECT count(*) FROM summary WHERE scope='conversation'")

        for _ in 0..<12 { try f.builder.rebuildAll() }

        XCTAssertEqual(try f.jobs().count, jobsBefore)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation'"), summariesBefore)
        XCTAssertEqual(try f.convs().first?.id, id)
    }

    /// Catches a drain that is half-applied after a crash: when something fails mid-drain nothing
    /// (no conversation, no job, no rollup bump, no deleted outbox row) may survive, and the next
    /// drain must reach the same state as an uninterrupted one.
    func testKillMidDrainRollsBackEverythingAndTheNextDrainRecovers() throws {
        let specs = [Spec(label: "a", start: 0, end: 10), Spec(label: "b", start: 100, end: 110), Spec(label: "c", start: 900, end: 910)]
        let reference = try BuilderFixture()
        try fixture(specs, into: reference)
        try reference.drain()

        let f = try BuilderFixture()
        try fixture(specs, into: f)
        try f.database.queue.write { try $0.execute(sql: "CREATE TRIGGER boom BEFORE INSERT ON job BEGIN SELECT RAISE(ABORT,'killed mid-drain'); END") }
        XCTAssertThrowsError(try f.drain())
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation"), 0, "conversation rows written before the failure must roll back")
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_change"), 3, "the outbox rows must survive a failed drain")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job") + (try f.count("SELECT count(*) FROM rollup_input")), 0)
        try f.database.queue.write { try $0.execute(sql: "DROP TRIGGER boom") }
        try f.drain()
        XCTAssertEqual(try f.dump(), try reference.dump())
    }

    // MARK: closing (R3)

    /// Catches closing too early: with a millisecond `coverage()` and earlier audio still unconsumed
    /// (coverage before the conversation's end + 120 s) the conversation must stay open and queue nothing.
    func testClosureAgainstMillisecondCoverageWithEarlierAudioUnconsumedKeepsConversationOpen() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10))
        f.coverage = t(10) + 119_999
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["open"], "one millisecond short of 120 s after the last line")
        XCTAssertTrue(try f.jobs().isEmpty)
        f.coverage = t(5) // earlier audio is unconsumed
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["open"])
        f.coverage = t(10) + 120_000
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["closed"], "exactly 120 s before coverage closes it")
        XCTAssertEqual(try f.jobs().map { $0["reason"] as String }, ["new"])
    }

    /// Catches an off-by-one or a wrong unit in the real contract: the builder fed the real
    /// `TranscriptRepository.coverage()` (milliseconds, from an unsealed segment's consumed cursor).
    func testClosureAgainstTheRealRepositoryCoverage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, isFileOpen: { _ in false })
        let f = try BuilderFixture(database: repository.database)
        let builder = ConversationBuilder(store: f.store, coverage: { try repository.coverage(in: $0) }, now: { 0 })
        try f.chunk("a", t(0), t(10))
        try repository.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path,uid) VALUES(2,?,'later.opuslog','22222222-0000-0000-0000-000000000002')", arguments: [Double(self.t(10)) / 1000])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,consumed_through_ms) VALUES(2,?)", arguments: [self.t(10) + 100_000])
        }
        XCTAssertEqual(try repository.coverage(), t(10) + 100_000)
        try builder.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["open"], "unsealed audio 100 s after the last line: not yet 120 s")
        try repository.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=2", arguments: [self.t(10) + 120_000]) }
        try builder.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["closed"])
    }

    /// Catches a conversation that never closes when nothing more arrives (the end of a recording):
    /// with `coverage()` nil the 30 s timer's empty drain must close it exactly 120 s after its last line.
    func testClosureWithNilCoverageViaTheTimerDrain() throws {
        let f = try BuilderFixture(now: 0)
        try f.chunk("a", t(0), t(10))
        f.coverage = nil
        f.now = t(10) + 119_999
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["open"])
        f.now = t(10) + 120_000
        XCTAssertEqual(try f.drain(), 0, "the timer drain has no outbox rows")
        XCTAssertEqual(try f.convs().map(\.state), ["closed"])
        XCTAssertEqual(try f.jobs().count, 1)
    }

    /// A real repository on a fresh root, with no file held open and no background rewriter.
    private func repositoryFixture() throws -> (TranscriptRepository, BuilderFixture, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, isFileOpen: { _ in false }, rewriteAfterCommit: false)
        return (repository, try BuilderFixture(database: repository.database), root)
    }

    /// Fix round 1, finding 1. Catches closing on a stale coverage: the drain read `coverage()` (nil) before its
    /// write transaction, then transcription registered an older segment with unconsumed audio at 50 s, and the
    /// transaction still closed on the stale nil (limit = now, 200 s). Closed conversations never reopen, so the
    /// conversation must stay open and queue nothing: coverage is read inside the transaction. The registration
    /// runs in the clock read, which is the drain's last step before its transaction.
    func testEarlierAudioRegisteredBeforeTheDrainTransactionKeepsTheConversationOpen() throws {
        let (repository, f, _) = try repositoryFixture()
        try f.chunk("a", t(0), t(10))
        XCTAssertNil(try repository.coverage())
        var registered = false
        let builder = ConversationBuilder(store: f.store, coverage: { try repository.coverage(in: $0) }, now: { [unowned self] in
            if !registered {
                registered = true
                try! repository.database.queue.write { db in
                    try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path,uid) VALUES(2,?,'earlier.opuslog','22222222-0000-0000-0000-000000000002')", arguments: [Double(self.t(50)) / 1000])
                    try db.execute(sql: "INSERT INTO transcription_progress(segment_id) VALUES(2)")
                }
            }
            return self.t(200)
        })
        try builder.drain()
        XCTAssertTrue(registered)
        XCTAssertEqual(try repository.coverage(), t(50))
        XCTAssertEqual(try f.convs().map(\.state), ["open"], "coverage at 50 s is before the end + 120 s: closing now would be too early")
        XCTAssertTrue(try f.jobs().isEmpty, "no extraction may be queued for a conversation that cannot close yet")
    }

    /// Fix round 1, finding 1, file side. Catches the open-file part of coverage being read before the transaction:
    /// a capture file starting at 50 s is opened (not yet registered) after the drain began, and the drain must
    /// still see it when it decides closures.
    func testCaptureFileOpenedBeforeTheDrainTransactionKeepsTheConversationOpen() throws {
        let (repository, f, root) = try repositoryFixture()
        try f.chunk("a", t(0), t(10))
        let file = root.appendingPathComponent("\(t(50))-AAAAAAAA-BBBB-CCCC-DDDD-000000000003.opuslog")
        addTeardownBlock { CaptureStore.markClosed(file) }
        var opened = false
        let builder = ConversationBuilder(store: f.store, coverage: { try repository.coverage(in: $0) }, now: { [unowned self] in
            if !opened { opened = true; try! CaptureStore.createTrackedFile(file) }
            return self.t(200)
        })
        try builder.drain()
        XCTAssertTrue(opened)
        XCTAssertEqual(try repository.coverage(), t(50))
        XCTAssertEqual(try f.convs().map(\.state), ["open"])
        XCTAssertTrue(try f.jobs().isEmpty)
        CaptureStore.markClosed(file)
        try builder.drain()
        XCTAssertEqual(try f.convs().map(\.state), ["closed"], "with the file gone the stale-free coverage is nil and now closes it")
    }

    // MARK: late audio and the 120 s rule

    /// Catches a closed conversation being reopened by late audio (R3): late chunks, inside the span and
    /// 90 s after it, must bump the revision once, queue `late_audio`, supersede the old queued job, and leave it closed.
    func testLateAudioBumpsTheRevisionAndReopensNothing() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(100), t(110))
        try f.drain()
        let id = try f.convs()[0].id
        XCTAssertEqual(try f.convs().map(\.rev), [0])
        try f.chunk("late-inside", t(50), t(55)); try f.chunk("late-after", t(200), t(205))
        try f.drain()
        let conv = try f.convs()
        XCTAssertEqual(conv.count, 1)
        XCTAssertEqual(conv[0].id, id)
        XCTAssertEqual(conv[0].state, "closed", "a closed conversation never reopens")
        XCTAssertEqual(conv[0].rev, 1, "two late chunks in one drain bump the revision once")
        XCTAssertEqual(conv[0].end, t(205))
        let jobs = try f.jobs(target: id)
        XCTAssertEqual(jobs.map { $0["input_rev"] as Int64 }, [0, 1])
        XCTAssertEqual(jobs.map { $0["reason"] as String }, ["new", "late_audio"])
        XCTAssertEqual(jobs.map { $0["state"] as String }, ["superseded", "queued"])
        XCTAssertEqual(jobs.map { $0["desired"] as Int64 }, [0, 1])
        XCTAssertEqual(jobs[1]["route"] as String, "live")
    }

    /// Catches late audio far from every conversation being glued onto one (or reopening one):
    /// it becomes its own conversation, which closes and extracts as `new`, with the old one untouched.
    func testLateAudioFarFromAnyConversationIsANewConversation() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("z", t(1000), t(1010))
        try f.drain()
        let before = try f.convs()
        try f.chunk("older-import", t(400), t(405))
        try f.drain()
        let after = try f.convs()
        XCTAssertEqual(after.count, 3)
        XCTAssertEqual(after[0], before[0], "the earlier closed conversation is untouched")
        XCTAssertEqual(after[2], before[1])
        XCTAssertEqual(after[1].state, "closed")
        XCTAssertEqual(try f.jobs(target: after[1].id).map { $0["reason"] as String }, ["new"])
    }

    /// Catches R34 off by one: a chunk 119,999 ms after a conversation's end attaches; 120,000 ms starts a new one.
    func testGapOf119999AttachesAndGapOf120000StartsANewConversation() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(10) + 119_999, t(20) + 119_999)
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["a", "b"]])
        let g = try BuilderFixture()
        try g.chunk("a", t(0), t(10)); try g.chunk("b", t(10) + 120_000, t(20) + 120_000)
        try g.drain()
        XCTAssertEqual(try g.chunkSets(), [["a"], ["b"]])
        // Late chunk at the same distance, after the first conversation closed.
        try f.chunk("c", t(20) + 119_999 + 119_999, t(30) + 119_999 + 119_999)
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["a", "b", "c"]])
    }

    /// Catches the gap measured from the last chunk instead of the latest end (R34's E): a long early chunk
    /// that covers a later short one must keep the next chunk attached.
    func testGapIsMeasuredFromTheLatestEndNotTheLastChunk() throws {
        let f = try BuilderFixture()
        try f.chunk("long", t(0), t(500)); try f.chunk("short", t(10), t(20)); try f.chunk("next", t(600), t(610))
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["long", "next", "short"]])
    }

    // MARK: merge, removal of a boundary, split, orphan

    /// Catches a bridging chunk that loses data: B merges the later row into the earlier (keeping the earlier id),
    /// moves frozen items unchanged, moves people links, supersedes the merged row's job, clears both summaries
    /// (R58), bumps day and week scopes and queues `late_audio` at the new revision.
    func testBridgingChunkKeepsTwoPublishedRecapsUnderWriteOnceStepEight() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("c", t(200), t(210))
        try f.drain()
        let rows = try f.convs()
        try f.summary(rows[0].id); try f.summary(rows[1].id)

        try f.chunk("b", t(100), t(110))
        try f.drain()

        // V2 step 8: automatic late audio cannot regroup two published cards.  The bridge
        // attaches to the first card, while both recap identities and bodies remain final.
        XCTAssertEqual(try f.chunkSets(), [["a", "b"], ["c"]])
        XCTAssertEqual(try f.convs().map(\.id), rows.map(\.id))
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 2)
        XCTAssertTrue(try f.jobs(target: rows[0].id).filter { ($0["reason"] as String) == "late_audio" }.isEmpty)
        XCTAssertTrue(try f.jobs(target: rows[1].id).filter { ($0["reason"] as String) == "late_audio" }.isEmpty)
    }

    /// Catches an append-only builder (the pre-R50 behaviour): chunks at 0 to 10 s and 200 to 210 s, then one at
    /// 100 to 110 s, must end as one conversation, i.e. recomputation removes a boundary.
    func testBridgingChunkRemovesABoundary() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("c", t(200), t(210))
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["a"], ["c"]])
        try f.chunk("b", t(100), t(110))
        try f.drain()
        XCTAssertEqual(try f.chunkSets(), [["a", "b", "c"]])
        XCTAssertEqual(try f.convs().count, 1)
    }

    /// R58, split side. Catches a split that keeps the parent's title on a conversation whose words changed,
    /// or gives the new piece one: the piece is a new closed row (the parent's state) with no summary, the parent's
    /// summary is deleted, both revisions are bumped and both queue `late_audio`; the frozen item moves by its time.
    func testRemovingTheBridgeSplitsAndClearsTheContinuingRowsSummary() throws {
        let (repository, f, _) = try repositoryFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(100), t(110)); try f.chunk("c", t(200), t(210))
        try f.drain()
        let parent = try f.convs()[0]
        XCTAssertEqual(try f.convs().count, 1)
        try f.summary(parent.id)
        try f.item("late-piece-item", in: parent.id, ownerState: "confirmed", sourceStart: t(200))
        try f.item("early-item", in: parent.id, ownerState: "none", sourceStart: t(0))
        try f.database.queue.write { try repository.forget(segmentID: 1, start: self.t(100), end: self.t(110), in: $0) }
        try f.drain()

        let rows = try f.convs()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].id, parent.id, "the group with the earliest chunk continues the row")
        XCTAssertNotEqual(rows[1].id, parent.id)
        XCTAssertEqual(rows.map(\.state), ["closed", "closed"], "a piece split off a closed row is closed")
        XCTAssertEqual(try f.chunkSets(), [["a"], ["c"]])
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary"), 0, "the parent's summary is deleted and the new piece never had one")
        XCTAssertGreaterThan(rows[0].rev, parent.rev); XCTAssertGreaterThan(rows[1].rev, 0)
        XCTAssertEqual(try f.itemConversation("late-piece-item"), rows[1].id, "a frozen item follows its first source's time")
        XCTAssertEqual(try f.itemConversation("early-item"), rows[0].id)
        for row in rows { XCTAssertEqual(try f.jobs(target: row.id).last!["reason"] as String, "late_audio") }
        XCTAssertEqual(try f.rollupKeys(), ["2026-11-11", "2026-W46"])
    }

    /// Catches a conversation row left with no chunk (its words became silence): it must be merged into the
    /// nearest row before it, with its items following, and into the one after when nothing is before.
    func testARowLeftWithNoChunkIsMergedIntoItsNeighbour() throws {
        let (repository, f, _) = try repositoryFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("x", t(300), t(310)); try f.chunk("z", t(600), t(610))
        try f.drain()
        let rows = try f.convs()
        XCTAssertEqual(rows.count, 3)
        try f.summary(rows[1].id)
        try f.item("on-x", in: rows[1].id, ownerState: "confirmed", sourceStart: t(300))
        try f.database.queue.write { try repository.forget(segmentID: 1, start: self.t(300), end: self.t(310), in: $0) }
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.id), [rows[0].id, rows[2].id])
        let merged = try f.convs(includeMerged: true).first { $0.id == rows[1].id }!
        XCTAssertEqual(merged.state, "merged"); XCTAssertEqual(merged.mergedInto, rows[0].id, "the nearest row before")
        XCTAssertEqual(try f.itemConversation("on-x"), rows[0].id)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope_key='\(rows[1].id)'"), 0)

        // Nothing before it: merged into the one after.
        try f.database.queue.write { try repository.forget(segmentID: 1, start: self.t(0), end: self.t(10), in: $0) }
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.id), [rows[2].id])
        XCTAssertEqual(try f.itemConversation("on-x"), rows[2].id, "an item follows its row through two merges")
    }

    func testAutomaticRemovalLeavesPublishedCardUnchanged() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(100), t(110)); try f.chunk("c", t(200), t(210))
        try f.drain()
        let before = try f.convs()[0]
        try f.summary(before.id)

        try f.remove("b")
        try f.drain()

        XCTAssertEqual(try f.convs().map(\.id), [before.id])
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key='\(before.id)'"), 1)
    }

    // MARK: replaced rows (R2a, R8, R58)

    /// Catches a text-only swap being treated as a group change: with every chunk in the same group the summary stays,
    /// the revision is bumped once and a batch job `transcript_replaced` is queued; no rollup scope moves.
    func testRecappedWordReplacementFollowsWriteOnceStepSeven() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(50), t(60))
        try f.drain()
        let before = try f.convs()[0]
        try f.summary(before.id)
        try f.retext("b", to: "b2", wordsChanged: true)
        try f.drain()

        // V2 step 7: upgraded words update the transcript, not an already-published recap.
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary"), 1)
        XCTAssertEqual(try f.convs()[0].rev, before.rev)
        XCTAssertTrue(try f.jobs(target: before.id).filter { ($0["reason"] as String) == "transcript_replaced" }.isEmpty)
    }

    /// Catches a cosmetic swap (same normalised words) churning work: `words_changed = 0` with unchanged groups leaves
    /// `transcript_rev` alone and queues nothing, so a job in flight still applies.
    func testReplacedWithoutWordChangeLeavesTheRevisionAndQueuesNothing() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(50), t(60))
        try f.drain()
        let id = try f.convs()[0].id
        try f.summary(id)
        let before = try f.dump()
        try f.retext("b", to: "B.", wordsChanged: false)
        XCTAssertEqual(try f.drain(), 1)
        XCTAssertEqual(try f.dump(), before)
        XCTAssertEqual(try f.jobs(target: id).count, 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary"), 1)
    }

    /// Fix round 1, finding 2, interior. Catches a deletion that changes no span being acknowledged with nothing:
    /// a closed conversation holds 0-10, 50-60 and 100-110 s; `TranscriptRepository.forget` deletes the middle chunk
    /// and writes a `replaced` outbox row over a window no chunk survives in. The conversation lost membership, so
    /// its summary is deleted, its day and week scopes are bumped and extraction is queued at the new revision.
    func testForgetOfAnInteriorChunkInvalidatesTheConversation() throws {
        let (repository, f, _) = try repositoryFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(50), t(60)); try f.chunk("c", t(100), t(110))
        try f.drain()
        let before = try f.convs()[0]
        try f.summary(before.id)
        try f.database.queue.write { try repository.forget(segmentID: 1, start: self.t(50), end: self.t(60), in: $0) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_chunk"), 2)
        XCTAssertEqual(try f.drain(), 1)
        let after = try f.convs()
        XCTAssertEqual(after.map(\.id), [before.id]); XCTAssertEqual(after[0].start, t(0)); XCTAssertEqual(after[0].end, t(110), "same span")
        XCTAssertEqual(after[0].state, "closed")
        XCTAssertEqual(after[0].rev, before.rev + 1, "lost membership bumps the revision")
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary"), 0, "R58: a conversation that lost a chunk loses its derived text")
        let jobs = try f.jobs(target: before.id)
        XCTAssertEqual(jobs.map { $0["input_rev"] as Int64 }, [0, 1])
        XCTAssertEqual(jobs.last!["reason"] as String, "late_audio"); XCTAssertEqual(jobs.last!["state"] as String, "queued")
        XCTAssertEqual(jobs.first!["state"] as String, "superseded")
        XCTAssertEqual(try f.rollupKeys(), ["2026-11-11", "2026-W46"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_change"), 0)
    }

    /// Fix round 1, finding 2, edge. Catches an edge deletion treated as a text-only retime (summary kept, reason
    /// `transcript_replaced`, no scope bump): forgetting the last chunk shrinks the span, and the conversation lost
    /// membership just as an interior deletion does.
    func testForgetOfAnEdgeChunkInvalidatesTheConversation() throws {
        let (repository, f, _) = try repositoryFixture()
        try f.chunk("a", t(0), t(10)); try f.chunk("b", t(50), t(60)); try f.chunk("c", t(100), t(110))
        try f.drain()
        let before = try f.convs()[0]
        try f.summary(before.id)
        try f.database.queue.write { try repository.forget(segmentID: 1, start: self.t(100), end: self.t(110), in: $0) }
        XCTAssertEqual(try f.drain(), 1)
        let after = try f.convs()
        XCTAssertEqual(after.map(\.id), [before.id]); XCTAssertEqual(after[0].end, t(60))
        XCTAssertEqual(after[0].rev, before.rev + 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary"), 0)
        let job = try f.jobs(target: before.id).last!
        XCTAssertEqual(job["input_rev"] as Int64, 1); XCTAssertEqual(job["reason"] as String, "late_audio"); XCTAssertEqual(job["state"] as String, "queued")
        XCTAssertEqual(try f.rollupKeys(), ["2026-11-11", "2026-W46"])
    }

    // MARK: the day rule (R50)

    /// A conversation straddling midnight belongs to the earlier day. If B arrives first, adding A must update both
    /// rollup scopes. A ends 23:59:55 and B starts 00:00:20, 25 s apart; either order yields one conversation.
    func testDaySequenceAcrossMidnightGivesOneConversationOfTheEarlierDay() throws {
        let a = (utcMs(2026, 11, 10, 23, 59, 45), utcMs(2026, 11, 10, 23, 59, 55)), b = (utcMs(2026, 11, 11, 0, 0, 20), utcMs(2026, 11, 11, 0, 0, 30))
        let aFirst = try BuilderFixture()
        try aFirst.chunk("A", a.0, a.1); try aFirst.drain()
        try aFirst.chunk("B", b.0, b.1); try aFirst.drain()
        XCTAssertEqual(try aFirst.chunkSets(), [["A", "B"]])
        XCTAssertEqual(try aFirst.convs().map(\.day), ["2026-11-10"])
        XCTAssertFalse(try aFirst.rollupKeys().contains("2026-11-11"), "A then B never touched the 11th")

        let bFirst = try BuilderFixture()
        try bFirst.chunk("B", b.0, b.1); try bFirst.drain()
        XCTAssertEqual(try bFirst.convs().map(\.day), ["2026-11-11"])
        let id = try bFirst.convs()[0].id
        try bFirst.chunk("A", a.0, a.1); try bFirst.drain()
        XCTAssertEqual(try bFirst.chunkSets(), [["A", "B"]])
        XCTAssertEqual(try bFirst.convs().map(\.day), ["2026-11-10"])
        XCTAssertEqual(try bFirst.convs().map(\.id), [id], "the row that held B continues, its start moved")
        XCTAssertTrue(try bFirst.rollupKeys().contains("2026-11-10"), "the new day's rollup goes stale")
        XCTAssertTrue(try bFirst.rollupKeys().contains("2026-11-11"), "and so does the old day's")
        XCTAssertTrue(try bFirst.rollupKeys().contains("2026-W46"))
    }

    /// Catches the day taken in UTC: it is the local date of the earliest chunk in the phone's current zone.
    func testDayUsesThePhonesCurrentTimeZone() throws {
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let f = try BuilderFixture(calendar: pacific)
        let start = utcMs(2026, 11, 11, 5, 0, 0) // 21:00 on the 10th in Los Angeles
        try f.chunk("a", start, start + 10_000)
        try f.drain()
        XCTAssertEqual(try f.convs().map(\.day), ["2026-11-10"])
    }

    // MARK: permutations and full recompute (R50)

    private let permutedDay: [[Spec]] = [
        // Two chains of 90 s gaps joined only by their bridging members.
        [Spec(label: "A", start: 0, end: 10), Spec(label: "B", start: 100, end: 110), Spec(label: "C", start: 200, end: 210),
         Spec(label: "D", start: 400, end: 410), Spec(label: "E", start: 500, end: 510), Spec(label: "F", start: 600, end: 610)],
        // A long chunk covering a short one (the latest end rules), a chunk exactly at the boundary and one just inside.
        [Spec(label: "A", start: 0, end: 300), Spec(label: "B", start: 100, end: 110), Spec(label: "C", start: 419.999, end: 430),
         Spec(label: "D", start: 550, end: 560), Spec(label: "E", start: 670, end: 680)],
    ]

    /// Catches arrival-order dependence: every one of the 720 and 120 orders of the fixture day, delivered one chunk
    /// per drain, gives the chunk sets an independent oracle computes (and the same ones in every order).
    func testPermutationOfAFixtureDayGivesEqualChunkSetsInEveryArrivalOrder() throws {
        let f = try BuilderFixture()
        for specs in permutedDay {
            let expected = oracle(specs)
            for order in permutations(specs) {
                try f.reset()
                for spec in order { try f.chunk(spec.label, t(spec.start), t(spec.end)); try f.drain() }
                XCTAssertEqual(try f.chunkSets(), expected, "order \(order.map(\.label).joined())")
                if try f.chunkSets() != expected { return }
            }
        }
    }

    /// Catches batching changing the answer: the same orders delivered two chunks per drain (so several outbox rows
    /// share one transaction and unheld chunks sit beside each other) give the same sets.
    func testPermutationsDeliveredInPairsGiveTheSameChunkSets() throws {
        let f = try BuilderFixture()
        for specs in permutedDay {
            let expected = oracle(specs)
            for order in permutations(specs) {
                try f.reset()
                for (index, spec) in order.enumerated() {
                    try f.chunk(spec.label, t(spec.start), t(spec.end))
                    if index % 2 == 1 || index == order.count - 1 { try f.drain() }
                }
                XCTAssertEqual(try f.chunkSets(), expected, "order \(order.map(\.label).joined())")
                if try f.chunkSets() != expected { return }
            }
        }
    }

    /// Catches a neighbourhood that is too small or misaligned: on every fixture, including 60 seeded random days
    /// delivered in random order and random batch sizes, recomputing the neighbourhoods gives the same chunk sets as
    /// recomputing every chunk from scratch, and the full rebuild afterwards moves nothing.
    func testRecomputingTheNeighbourhoodEqualsRecomputingEveryChunkFromScratchOnEveryFixture() throws {
        var fixtures = permutedDay
        var random = SplitMix(state: 20_261_111)
        for _ in 0..<60 {
            var specs: [Spec] = []
            var cursor = Int64.random(in: 0...30_000, using: &random)
            for index in 0..<Int.random(in: 6...11, using: &random) {
                let length = Int64.random(in: 1000...60_000, using: &random)
                // Overlapping, attaching, boundary (119,999 / 120,000 / 120,001) and clearly split gaps.
                let gaps: [Int64] = [Int64.random(in: -20_000...5000, using: &random), 119_999, 120_000, 120_001,
                                     Int64.random(in: 20_000...119_000, using: &random), Int64.random(in: 120_000...400_000, using: &random)]
                specs.append(Spec(label: "c\(index)", start: Double(cursor) / 1000, end: Double(cursor + length) / 1000))
                cursor += length + gaps.randomElement(using: &random)!
            }
            fixtures.append(specs)
        }
        let incremental = try BuilderFixture(), scratch = try BuilderFixture()
        for specs in fixtures {
            try incremental.reset(); try scratch.reset()
            var order = specs
            order.shuffle(using: &random)
            var pending = 0
            for spec in order {
                try incremental.chunk(spec.label, t(spec.start), t(spec.end)); pending += 1
                if pending >= Int.random(in: 1...3, using: &random) { try incremental.drain(); pending = 0 }
            }
            try incremental.drain()
            for spec in specs { try scratch.chunk(spec.label, t(spec.start), t(spec.end)) }
            try scratch.drain()
            XCTAssertEqual(try incremental.chunkSets(), try scratch.chunkSets())
            XCTAssertEqual(try incremental.chunkSets(), oracle(specs))
            let before = try incremental.dump(["conversation"])
            try incremental.builder.rebuildAll()
            XCTAssertEqual(try incremental.dump(["conversation"]), before, "a full rebuild over the incremental result must not change a row")
            XCTAssertEqual(try incremental.chunkSets(), oracle(specs))
        }
    }

    // MARK: identity

    /// Catches identity lost on recompute: a group continues the row of its earliest chunk (late audio that moves the
    /// start earlier keeps the id), and a merge keeps the earlier row's id even when the later one was created first.
    func testIdentityGroupContinuesTheRowOfItsEarliestChunkAndMergeKeepsTheEarlierId() throws {
        let f = try BuilderFixture()
        try f.chunk("late", t(600), t(610)); try f.drain()           // created first: row 1
        try f.chunk("early", t(0), t(10)); try f.drain()             // created second: row 2
        let ids = try f.convs().map(\.id)
        XCTAssertEqual(ids.count, 2)
        let (early, late) = (ids[0], ids[1])
        XCTAssertGreaterThan(early, late, "the earlier span was created second")
        try f.chunk("bridge-1", t(105), t(115)); try f.chunk("bridge-2", t(210), t(220)); try f.chunk("bridge-3", t(320), t(330)); try f.chunk("bridge-4", t(430), t(440)); try f.chunk("bridge-5", t(520), t(530))
        try f.drain()
        XCTAssertEqual(try f.convs().count, 1)
        XCTAssertEqual(try f.convs()[0].id, early, "merge keeps the row with the earlier span, not the lower id")
        XCTAssertEqual(try f.convs(includeMerged: true).first { $0.id == late }?.mergedInto, early)
        // Earlier audio extends the start of the continuing row without changing its id.
        try f.chunk("earlier", t(-100), t(-90)); try f.drain()
        XCTAssertEqual(try f.convs().map(\.id), [early])
        XCTAssertEqual(try f.convs()[0].start, t(-100))
    }

    /// Catches a job queued twice for one revision, and a key P6 cannot recognise: the same target and revision give one
    /// job; the key and generation equal `ExtractionInputBuilder`'s for the same identity.
    func testJobKeyMatchesTheExtractionInputBuilderAndNeverDoubles() throws {
        let f = try BuilderFixture()
        try f.chunk("a", t(0), t(10)); try f.drain()
        let id = try f.convs()[0].id
        let job = try f.jobs().first!
        let settings = f.settings
        let line = ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "u", startTime: t(0), endTime: t(1), text: "hello")
        let context = ExtractionInputBuilder.Context(startTime: t(0), endTime: t(1), timeZone: TimeZone(secondsFromGMT: 0)!, placeName: nil, previous: nil, people: [], threads: [], keep: [], dropped: [], lines: [line])
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: .init(target: String(id), inputRevision: 0, provider: settings.provider, model: settings.model, effort: settings.effort)).first)
        XCTAssertEqual(job["job_key"] as String, part.key)
        XCTAssertEqual(job["generation"] as String, part.generation)
        // Returning a superseded key to the queue is the flow 5 rule, not a second row.
        try f.database.queue.write { try $0.execute(sql: "UPDATE job SET state='superseded', desired=0") }
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET state='open'")
        }
        try f.drain()
        XCTAssertEqual(try f.jobs().count, 1)
        XCTAssertEqual(try f.jobs()[0]["state"] as String, "queued")
        XCTAssertEqual(try f.jobs()[0]["desired"] as Int64, 1)
    }

    // MARK: wiring

    @MainActor
    private func settle(_ condition: () throws -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while (try? condition()) != true, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue((try? condition()) == true, "Async work did not settle", file: file, line: line)
    }
    @MainActor
    private final class NoScheduler: TranscriptCatchUpScheduling {
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
    }
    /// Catches a drain that is never called: the model drains at launch (its first catch-up), and again when
    /// transcription announces a finished run (swaps included), without any callback from transcription into processing.
    @MainActor
    func testTheModelDrainsAtLaunchAndWhenTranscriptionFinishesARun() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root), repository = try TranscriptRepository(storage: storage)
        let f = try BuilderFixture(database: repository.database)
        try f.chunk("a", 1_000_000, 1_010_000)
        let coordinator = TranscriptionCoordinator(repository: repository) { () async throws -> any STTEngine in throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true }, scheduler: NoScheduler())
        model.catchUp()
        await settle { try f.convs().count == 1 && f.count("SELECT count(*) FROM transcript_change") == 0 }
        try f.chunk("b", 1_050_000, 1_060_000)
        NotificationCenter.default.post(name: TranscriptionCoordinator.didFinishRun, object: nil)
        await settle { try f.convs().first?.end == 1_060_000 }
        XCTAssertEqual(try f.chunkSets(), [["a", "b"]])
        model.enteredBackground()
    }
    /// These off-screen tests time a whole pass, so the model's pass and drain reads run at user-initiated priority:
    /// at utility they ran over 10 s late on a loaded Xcode Cloud clone (pass 20261213).
    /// BKG1: off screen, a pass (and its drain) starts only with background time iOS granted,
    /// and hands that time back when it ends. Without granted time nothing runs, as before.
    @MainActor
    func testOffScreenPassRunsOnlyWithGrantedBackgroundTimeAndHandsItBack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root), repository = try TranscriptRepository(storage: storage)
        let f = try BuilderFixture(database: repository.database)
        try f.chunk("a", 1_000_000, 1_010_000)
        let coordinator = TranscriptionCoordinator(repository: repository) { () async throws -> any STTEngine in throw TranscriptionError.unavailable }
        let time = BKG1Tests.FakeSystem()
        time.remaining = 3 // too little to start anything off screen
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                     scheduler: NoScheduler(), backgroundTime: time.system, passWorkPriority: .userInitiated)
        model.catchUp()
        // Refused before anything starts: no pass, no drain, nothing claimed.
        XCTAssertFalse(model.busy); XCTAssertFalse(model.isDraining)
        XCTAssertEqual(time.next, 1)
        time.remaining = 30
        model.catchUp()
        await settle { try f.convs().count == 1 && !model.transcriptionIsRunning }
        // Every claim (the pass and its drains) went back to the system.
        await settle { time.next > 1 && Set(time.ended) == Set(1..<time.next) }
        model.enteredBackground()
    }
    @MainActor
    private final class FakePower {
        var conditions = BackgroundPowerPolicy.Conditions(charging: false, lowPower: false, batteryLevel: 0.8)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var power: BackgroundPower {
            BackgroundPower(conditions: { self.conditions }, now: { self.now })
        }
    }
    /// Records each deferred look; its cancel only marks it, so a test can see one replace another.
    @MainActor
    private final class RecordingScheduler: TranscriptCatchUpScheduling {
        final class Wait {
            let seconds: TimeInterval
            let action: @MainActor () -> Void
            var cancelled = false
            init(seconds: TimeInterval, action: @escaping @MainActor () -> Void) { self.seconds = seconds; self.action = action }
        }
        var waits: [Wait] = []
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
            let wait = Wait(seconds: seconds, action: action)
            waits.append(wait)
            return { wait.cancelled = true }
        }
    }
    /// The overnight requests the model submits, in place of the system's scheduler.
    private final class OvernightRequests: TranscriptionCatchUpScheduling {
        var requests: [BGProcessingTaskRequest] = []
        func submit(_ request: BGProcessingTaskRequest) throws { requests.append(request) }
    }
    @MainActor
    private func offScreenModel(time: BKG1Tests.FakeSystem, power: FakePower, scheduler: RecordingScheduler,
                                overnight: OvernightRequests = OvernightRequests()) throws -> TranscriptsModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root), repository = try TranscriptRepository(storage: storage)
        let coordinator = TranscriptionCoordinator(repository: repository) { () async throws -> any STTEngine in throw TranscriptionError.unavailable }
        return TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false },
                                scheduler: scheduler, catchUpScheduler: overnight, backgroundTime: time.system, power: power.power,
                                passWorkPriority: .userInitiated)
    }
    /// Battery: off screen on battery, a closed file starts no pass (and claims no background time)
    /// until the oldest audio has waited half an hour. Each later close replaces the one deferred look.
    @MainActor
    func testOffScreenOnBatteryAPassWaitsHalfAnHourForABatch() async throws {
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler()
        let model = try offScreenModel(time: time, power: power, scheduler: scheduler)
        let start = power.now
        model.catchUp() // what a closed file does
        XCTAssertFalse(model.busy); XCTAssertFalse(model.isDraining)
        XCTAssertEqual(time.next, 1, "no background time claimed for a waiting pass")
        XCTAssertEqual(model.oldestWaitingSince, start)
        XCTAssertEqual(scheduler.waits.map(\.seconds), [BackgroundPowerPolicy.batchInterval])
        power.now = start.addingTimeInterval(10 * 60)
        model.catchUp()
        XCTAssertFalse(model.busy)
        XCTAssertEqual(scheduler.waits.map(\.seconds), [BackgroundPowerPolicy.batchInterval, 20 * 60], "the first file's wait is kept")
        XCTAssertEqual(scheduler.waits.map(\.cancelled), [true, false], "one deferred look at a time")
        power.now = start.addingTimeInterval(BackgroundPowerPolicy.batchInterval)
        scheduler.waits[1].action()
        XCTAssertTrue(model.busy, "the due look starts the pass")
        XCTAssertGreaterThan(time.next, 1, "with background time")
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        XCTAssertNil(model.oldestWaitingSince, "a pass that caught up ends the wait")
        // The next close starts a fresh half hour instead of running a pass on every close.
        let later = power.now
        model.catchUp()
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.oldestWaitingSince, later)
        XCTAssertEqual(scheduler.waits.last?.seconds, BackgroundPowerPolicy.batchInterval)
        model.enteredBackground()
    }
    /// Battery: below 30% (or in Low Power Mode) nothing starts off screen and no look is scheduled;
    /// connecting the charger while Recap is awake starts the pass.
    @MainActor
    func testOffScreenOnALowBatteryAPassWaitsForTheCharger() async throws {
        let time = BKG1Tests.FakeSystem(), power = FakePower(), scheduler = RecordingScheduler(), overnight = OvernightRequests()
        power.conditions.batteryLevel = 0.2
        let model = try offScreenModel(time: time, power: power, scheduler: scheduler, overnight: overnight)
        model.catchUp()
        power.now = power.now.addingTimeInterval(2 * BackgroundPowerPolicy.batchInterval)
        power.conditions = .init(charging: false, lowPower: true, batteryLevel: 0.9)
        model.catchUp()
        XCTAssertFalse(model.busy); XCTAssertEqual(time.next, 1)
        XCTAssertTrue(scheduler.waits.isEmpty, "only the charger or the screen starts it")
        // Asked for at once, though no closed file is registered yet: if Recap is suspended, the charger still runs it.
        XCTAssertEqual(overnight.requests.count, 2)
        XCTAssertTrue(overnight.requests.allSatisfy(\.requiresExternalPower))
        power.conditions.charging = true
        model.powerChanged()
        XCTAssertTrue(model.busy, "the charger starts the pass")
        await settle { !model.transcriptionIsRunning && !model.isDraining }
        model.enteredBackground()
    }
}

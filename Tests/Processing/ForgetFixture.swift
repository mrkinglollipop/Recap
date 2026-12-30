import XCTest
import GRDB
@testable import Recap

/// P10's fixture: the real storage open (`RecapStorage` on a temporary root, so the open's FTS
/// option, checkpoint and launch cleanup run), the real repository, builder, store, queue and
/// forget engine. Fakes only for the network (`FakeProcessingHTTP`), the Keychain (`FakeKeys`),
/// playback (a closure) and time. The temporary directory is the fixture's own, so the uploads
/// folder is `<tmp>/processing` and the batch folder `<tmp>/batch`, as in the app.
///
/// Lifetime (fix 3). Swift may release a local after its last use, so a fixture could be destroyed
/// (and its folder removed) before the test's final filesystem assertions ran, and a "file is
/// gone" check would pass for the wrong reason. Every fixture is therefore registered here and
/// kept alive until the test's `tearDown` (`ForgetTestCase`), which drains the background
/// rewriter, closes the database, fails the test if the close fails, and only then removes the folder.
final class ForgetFixture {
    private static let registryLock = NSLock()
    private static var registry: [ForgetFixture] = []
    /// Closes every fixture made during the test, then removes their folders. Throws the first close error.
    static func tearDownAll() throws {
        registryLock.lock(); let fixtures = registry; registry = []; registryLock.unlock()
        var first: Error?
        for fixture in fixtures {
            // Fix 4: the folder goes only after a successful close; a failed close leaves it (and fails the test).
            do { try fixture.close(); try? FileManager.default.removeItem(at: fixture.root.deletingLastPathComponent()) }
            catch { if first == nil { first = error } }
        }
        if let first { throw first }
    }

    let root: URL
    let tmp: URL
    private(set) var storage: RecapStorage
    private(set) var store: ProcessingStore
    private(set) var repository: TranscriptRepository
    var database: RecapDatabase { storage.database }
    var uploads: URL { tmp.appendingPathComponent("processing", isDirectory: true) }
    var now: Int64 = 9_000_000_000_000
    var settings = ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low")
    let pauses = MemoryPauses()
    lazy var queue = makeQueue()
    lazy var builder = makeBuilder()
    /// What the forget's playback stop saw: the segments, and the `forgotten_range` count then.
    var stops: [(segments: Set<Int64>, ranges: Int)] = []
    /// Runs inside the playback stop, after it is recorded (a test can suspend there).
    var onStop: () async -> Void = {}
    var cancelTransfers: () async -> Void = {}
    var dependents: [DependentForget] = []
    var afterCommit: (Bool) throws -> Void = { _ in }
    /// FG1: runs with the playback gate closed, just before the transaction.
    var beforeCommit: () async throws -> Void = {}
    /// FG1: the playback gate the engine closes; nil is the process-wide one.
    var gate: PlaybackGate?
    private var uidCounter = 0

    init(rewriteAfterCommit: Bool = false) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("p10-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("root", isDirectory: true)
        tmp = base.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        storage = try RecapStorage(root: root, temporaryDirectory: tmp)
        store = Self.makeStore(storage.database)
        repository = try TranscriptRepository(database: storage.database, root: root, isFileOpen: { _ in false }, rewriteAfterCommit: rewriteAfterCommit)
        self.rewriteAfterCommit = rewriteAfterCommit
        Self.registryLock.lock(); Self.registry.append(self); Self.registryLock.unlock()
    }
    private let rewriteAfterCommit: Bool
    /// True once the current connection was closed without error; the folder may go only then (fix 4).
    private var closedCleanly = false
    deinit { if closedCleanly { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) } }

    /// Drains the repository's pending rewrites, then closes the current database connection.
    /// Throws if the close fails (an open statement or transaction), so the failure is a test failure.
    func close() throws {
        repository.rewriter.waitForIdle()
        try storage.database.queue.close()
        closedCleanly = true
    }

    private static func makeStore(_ database: RecapDatabase) -> ProcessingStore {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return ProcessingStore(database: database, calendar: calendar, now: { 9_000_000_000_000 as Int64 })
    }
    func makeQueue() -> ProcessingQueue {
        ProcessingQueue(store: store, uploads: uploads, now: { [unowned self] in self.now }, snapshot: { _, _ in nil })
    }
    func makeBuilder() -> ConversationBuilder {
        ConversationBuilder(store: store, coverage: { _ in nil }, now: { [unowned self] in self.now }, settings: { [unowned self] in self.settings })
    }
    /// A relaunch after a kill: the storage opens again (its launch cleanup runs), with a new
    /// store, repository, queue and builder. Nothing of the killed process is reused.
    func relaunch() throws {
        try close()   // the killed process's connection goes first; two writers on one file would hide errors
        closedCleanly = false
        storage = try RecapStorage(root: root, temporaryDirectory: tmp)
        store = Self.makeStore(storage.database)
        repository = try TranscriptRepository(database: storage.database, root: root, isFileOpen: { _ in false }, rewriteAfterCommit: rewriteAfterCommit)
        queue = makeQueue()
        builder = makeBuilder()
    }

    func forgetter() -> ProcessingForget {
        let engine = ProcessingForget(database: database, repository: repository, builder: builder, store: store,
                                      settings: { [unowned self] in self.settings },
                                      stopPlayback: { [unowned self] segments in
                                          let count = (try? self.count("SELECT COUNT(*) FROM forgotten_range")) ?? -1
                                          self.stops.append((segments, count))
                                          await self.onStop()
                                      },
                                      cancelTransfers: { [unowned self] in await self.cancelTransfers() },
                                      root: root, temporaryDirectory: tmp, now: { [unowned self] in self.now },
                                      makeUID: { [unowned self] in self.uidCounter += 1; return "forget-\(self.uidCounter)" },
                                      dependents: dependents, gate: gate)
        engine.afterCommitHook = { [unowned self] in try self.afterCommit($0) }
        engine.beforeCommitHook = { [unowned self] in try await self.beforeCommit() }
        return engine
    }
    /// Forgets the wall-clock span on every pendant segment it overlaps.
    @discardableResult
    func forget(_ start: Int64, _ end: Int64) async throws -> ProcessingForget.Result {
        let engine = forgetter()
        return try await engine.forget(ranges: try engine.ranges(start: start, end: end))
    }
    /// The transaction alone (steps 1 to 7), as a transport hook calls it.
    @discardableResult
    func commit(_ start: Int64, _ end: Int64) throws -> ForgetSteps.Outcome {
        let engine = forgetter()
        return try engine.commit(ranges: try engine.ranges(start: start, end: end))
    }

    func transport(_ http: FakeProcessingHTTP, onDevice: Flag = Flag(), maxLive: Int = 4) -> ProcessingTransport {
        ProcessingTransport(queue: queue, http: http, keys: FakeKeys(), pauses: pauses, isOnDeviceOnly: { onDevice.value }, maxLive: maxLive, now: { [unowned self] in self.now })
    }

    static func segmentUID(_ segment: Int64) -> String { String(format: "00000000-0000-0000-0000-%012ld", Int(segment)) }
    func chunk(_ text: String, _ start: Int64, _ end: Int64, segment: Int64 = 1) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(?,?,?)", arguments: [segment, 0.0, Self.segmentUID(segment)])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [segment, Double(start) / 1000, Double(end) / 1000, text])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)", arguments: [segment, start, end])
        }
    }
    /// Chunks, then a drain: the conversation closes with one `new` job.
    @discardableResult
    func conversation(_ chunks: [(String, Int64, Int64)], segment: Int64 = 1) throws -> Int64 {
        for (text, start, end) in chunks { try chunk(text, start, end, segment: segment) }
        try builder.drain()
        return try conversationID(at: chunks[0].1)
    }
    func conversationID(at time: Int64) throws -> Int64 {
        try XCTUnwrap(try database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE state!='merged' AND start_time<=? AND end_time>=?", arguments: [time, time]) })
    }

    func jobs(_ conversation: Int64) throws -> [ProcessingQueue.Job] {
        try database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE target=? ORDER BY id", arguments: [String(conversation)]).map(ProcessingQueue.Job.init) }
    }
    func desired(_ conversation: Int64) throws -> [ProcessingQueue.Job] { try jobs(conversation).filter { $0.desired && !["superseded", "done"].contains($0.state) } }
    func prepare(_ job: ProcessingQueue.Job) throws -> ProcessingQueue.Prepared { try XCTUnwrap(queue.prepare(jobID: job.id, gate: { true })) }
    @discardableResult
    func respond(_ prepared: ProcessingQueue.Prepared, _ text: String) throws -> ProcessingQueue.Receipt {
        let data = prepared.provider == .openrouter ? router(text) : xai(text)
        return try queue.receive(prepared, .response(status: 200, data: data, headers: [:]), pauses: pauses)
    }
    /// Sends and applies the conversation's queued single-part generation through the queue API.
    func extract(_ conversation: Int64, _ text: String) throws {
        let job = try XCTUnwrap(try desired(conversation).first { $0.state == "queued" }, "a queued job for \(conversation)")
        let prepared = try prepare(job)
        XCTAssertEqual(try respond(prepared, text), .received)
        try queue.applyReady()
    }
    /// `extract`, returning the request's input text (what left the phone).
    @discardableResult
    func extractCapturing(_ conversation: Int64, _ text: String) throws -> String {
        let job = try XCTUnwrap(try desired(conversation).first { $0.state == "queued" }, "a queued job for \(conversation)")
        let prepared = try prepare(job)
        let request = input(of: prepared.body)
        XCTAssertEqual(try respond(prepared, text), .received)
        try queue.applyReady()
        return request
    }

    func write(_ body: (Database) throws -> Void) throws { try database.queue.write(body) }
    func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int { try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! } }
    func rows(_ sql: String, _ arguments: StatementArguments = []) throws -> [Row] { try database.queue.read { try Row.fetchAll($0, sql: sql, arguments: arguments) } }
    func value<T: DatabaseValueConvertible>(_ sql: String, _ arguments: StatementArguments = []) throws -> T? { try database.queue.read { try T.fetchOne($0, sql: sql, arguments: arguments) } }
    func items(_ conversation: Int64) throws -> [ProcessingStore.Item] { try store.items(conversationID: conversation, includeDropped: true) }
    func uploadFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: uploads.path)) ?? []).sorted() }
    func transcriptRev(_ conversation: Int64) throws -> Int64 { try XCTUnwrap(value("SELECT transcript_rev FROM conversation WHERE id=?", [conversation])) }

    // MARK: Direct rows

    /// A run row (and its done job when `kind` is a rollup), for outputs inserted directly.
    @discardableResult
    func insertRun(kind: String = "extract", target: String, applied: Bool = true, jobState: String = "done",
                   spans: [(Int64, Int64)] = [], people: [Int64] = [], threads: [Int64] = []) throws -> (job: Int64, run: Int64?) {
        var result: (Int64, Int64?) = (0, nil)
        try write { db in
            uidCounter += 1
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,desired,provider,model,effort,prompt_version,schema_version,request_body,created_at,updated_at)
                VALUES(?,?,?,?,1,'new','live',?,1,'xai','grok-4.7','low',1,1,?,0,0)
                """, arguments: ["direct-\(uidCounter)", "gen-direct-\(uidCounter)", kind, target, jobState, jobState == "done" ? nil : Data("body".utf8)])
            let job = db.lastInsertedRowID
            for span in spans { try db.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(?,?,?)", arguments: [job, span.0, span.1]) }
            for person in people { try db.execute(sql: "INSERT INTO job_input(job_id,person_id) VALUES(?,?)", arguments: [job, person]) }
            for thread in threads { try db.execute(sql: "INSERT INTO job_input(job_id,thread_id) VALUES(?,?)", arguments: [job, thread]) }
            var run: Int64?
            if jobState == "done" {
                try db.execute(sql: """
                    INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,applied,finished_at)
                    VALUES(?,?,?,1,'xai','grok-4.7',1,1,'low','cloud',?,0)
                    """, arguments: [job, kind, target, applied])
                run = db.lastInsertedRowID
            }
            result = (job, run)
        }
        return result
    }
    func insertSummary(scope: String, key: String, body: String, run: Int64) throws {
        try write { try $0.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,body,input_rev,run_id) VALUES(?,?,?,1,?)", arguments: [scope, key, body, run]) }
    }
    /// A journal row as the live store writes it, sorted keys.
    func journal(kind: String, itemUID: String?, payload: [String: Any], at: Int64 = 1, replayed: Bool = true, uid: String? = nil) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        uidCounter += 1
        try write { try $0.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,?,?,?,?,?)",
                                   arguments: [uid ?? "journal-\(uidCounter)", kind, at, itemUID, json, replayed ? at : nil]) }
    }
    func payloads(_ kind: String? = nil) throws -> [[String: Any]] {
        try rows("SELECT payload FROM owner_action" + (kind.map { " WHERE kind='\($0)'" } ?? "") + " ORDER BY id").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(($0["payload"] as String).utf8)) as? [String: Any])
        }
    }
}

/// Seconds after `t0`, in wall-clock ms.
func at(_ seconds: Int64) -> Int64 { t0 + seconds * 1000 }

/// A raw-bytes search of a file, for the R38 checks.
func fileContains(_ url: URL, _ marker: String) -> Bool {
    guard let data = try? Data(contentsOf: url) else { return false }
    return data.range(of: Data(marker.utf8)) != nil
}

/// Base class of the P10 test classes: closes every `ForgetFixture` made by the test before its
/// folder is removed, and fails the test when a close fails.
class ForgetTestCase: XCTestCase {
    override func tearDownWithError() throws {
        try ForgetFixture.tearDownAll()
        try super.tearDownWithError()
    }
}

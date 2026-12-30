import XCTest
import GRDB
@testable import Recap

/// Shared by P6's `ProcessingQueueTests` and P8's `RollupTests`: moved from
/// `ProcessingQueueTests.swift` unchanged except that the top-level declarations are no longer
/// `private`. No fake here reaches the network; the key is `TestProviderSecrets.value` only.
let t0: Int64 = 1_794_405_720_000 // 2026-11-11 14:02:00 UTC
struct SimulatedKill: Error {}

final class MemoryPauses: ProcessingPausing {
    var providers: [ProcessingProvider: ProviderError] = [:]
    var models: [String: ProviderError] = [:]
    func pause(provider: ProcessingProvider, model: String) -> ProviderError? { providers[provider] ?? models["\(provider.rawValue)|\(model)"] }
    func pauseProvider(_ provider: ProcessingProvider, _ reason: ProviderError) { providers[provider] = reason }
    func pauseModel(_ provider: ProcessingProvider, model: String, _ reason: ProviderError) { models["\(provider.rawValue)|\(model)"] = reason }
    func clearProvider(_ provider: ProcessingProvider) { providers[provider] = nil }
    func clearModel(_ provider: ProcessingProvider, model: String) { models["\(provider.rawValue)|\(model)"] = nil }
}

struct FakeKeys: ProviderKeyStoring {
    func save(_ key: String, for provider: ProcessingProvider) throws {}
    func read(for provider: ProcessingProvider) throws -> String? { TestProviderSecrets.value }
    func contains(_ provider: ProcessingProvider) throws -> Bool { true }
    func delete(for provider: ProcessingProvider) throws {}
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: T
    init(_ value: T) { stored = value }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return stored } set { lock.lock(); stored = newValue; lock.unlock() } }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var stored = false
    var value: Bool { get { lock.lock(); defer { lock.unlock() }; return stored } set { lock.lock(); stored = newValue; lock.unlock() } }
}

/// Records every upload (the request and the bytes of its file) and every probe; answers from closures.
final class FakeProcessingHTTP: ProcessingHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var uploadsStore: [(request: URLRequest, body: Data)] = []
    private var probesStore: [URLRequest] = []
    var respond: (URLRequest, Data) async throws -> (Data, Int, [String: String])
    var probe: (URLRequest) async throws -> (Data, Int) = { _ in (Data(), 500) }
    init(respond: @escaping (URLRequest, Data) async throws -> (Data, Int, [String: String])) { self.respond = respond }
    var uploads: [(request: URLRequest, body: Data)] { lock.lock(); defer { lock.unlock() }; return uploadsStore }
    var probes: [URLRequest] { lock.lock(); defer { lock.unlock() }; return probesStore }
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        let body = try Data(contentsOf: file)
        lock.lock(); uploadsStore.append((request, body)); lock.unlock()
        let (data, status, headers) = try await respond(request, body)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
    func get(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); probesStore.append(request); lock.unlock()
        let (data, status) = try await probe(request)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
    }
}

struct XItem {
    var kind = "fact"; var text: String; var chunks = ["c1"]; var person = ""; var thread = ""; var sameAs = ""
}
func extraction(title: String = "Title", gist: String = "Gist", people: [(String, String)] = [], threads: [(String, String)] = [], items: [XItem]) -> String {
    let object: [String: Any] = [
        "title": title, "gist": gist, "ambient": false, "continues_previous": false, "looks_like_two": false,
        "people": people.map { ["ref": $0.0, "name": $0.1] }, "threads": threads.map { ["ref": $0.0, "title": $0.1] },
        "items": items.map { ["evidence": "quoted", "kind": $0.kind, "text": $0.text, "direction": $0.kind == "promise" ? "owed_to_me" : "none", "person_ref": $0.person,
                              "due_date": "", "thread_ref": $0.thread, "chunks": $0.chunks, "confidence": "high", "same_as": $0.sameAs] }]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
/// An xAI Responses body; `ticks` of 1e9 is 100,000 micro-USD.
func xai(_ text: String, status: String = "completed", ticks: Int64 = 1_000_000_000) -> Data {
    let escaped = String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
    return Data("{\"id\":\"resp-fixture\",\"status\":\"\(status)\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\(escaped)}]}],\"usage\":{\"input_tokens\":100,\"output_tokens\":50,\"cost_in_usd_ticks\":\(ticks)}}".utf8)
}
func router(_ text: String, finish: String = "stop") -> Data {
    let escaped = String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
    return Data("{\"id\":\"gen-fixture\",\"choices\":[{\"finish_reason\":\"\(finish)\",\"message\":{\"role\":\"assistant\",\"content\":\(escaped)}}],\"usage\":{\"cost\":0.01}}".utf8)
}
func input(of body: Data) -> String {
    let object = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
    if let input = object["input"] as? [[String: Any]] { return input[0]["content"] as! String }
    return ((object["messages"] as! [[String: Any]])[1]["content"] as! String)
}

final class QueueFixture {
    private(set) var database: RecapDatabase
    private(set) var store: ProcessingStore
    let uploads: URL
    /// The database file of an on-disk fixture; nil for `:memory:`.
    let path: String?
    let testPilot: Box<ServerFirstRecapPilot.Admission>
    private let firstRecapAdmission: @Sendable () -> ServerFirstRecapPilot.Admission
    var now: Int64 = 9_000_000_000_000
    var settings = ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low")
    let pauses = MemoryPauses()
    var estimate: ((String) -> Int)?
    var snapshot: (ProcessingProvider, String) -> ProviderModel? = { _, _ in nil }
    lazy var queue = makeQueue()
    lazy var builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { [unowned self] in self.now }, settings: { [unowned self] in self.settings }, markAutomaticTemplateEligible: true)

    init(onDisk: Bool = false, uploads: URL? = nil, pilot: ServerFirstRecapPilot? = nil) throws {
        path = onDisk ? FileManager.default.temporaryDirectory.appendingPathComponent("p6-db-\(UUID().uuidString).sqlite").path : nil
        let testPilot = Box<ServerFirstRecapPilot.Admission>(.off)
        self.testPilot = testPilot
        let admission: @Sendable () -> ServerFirstRecapPilot.Admission = { pilot?.admission ?? testPilot.value }
        firstRecapAdmission = admission
        database = try RecapDatabase(path: path ?? ":memory:", firstRecapAdmission: admission)
        store = Self.makeStore(database)
        self.uploads = uploads ?? FileManager.default.temporaryDirectory.appendingPathComponent("p6-tests-\(UUID().uuidString)", isDirectory: true)
    }
    deinit {
        // Most fixtures never materialize their upload directory. Avoid asking Foundation to
        // remove a path that does not exist: XCTest can surface that Cocoa error during teardown.
        if FileManager.default.fileExists(atPath: uploads.path) {
            try? FileManager.default.removeItem(at: uploads)
        }
        if let path {
            for suffix in ["", "-journal", "-wal", "-shm"] where FileManager.default.fileExists(atPath: path + suffix) {
                do {
                    try FileManager.default.removeItem(atPath: path + suffix)
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    // SQLite may have removed a sidecar after the existence check.
                } catch {
                    XCTFail("Could not remove fixture database file: \(error)")
                }
            }
        }
    }
    private static func makeStore(_ database: RecapDatabase) -> ProcessingStore {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return ProcessingStore(database: database, calendar: calendar, now: { 9_000_000_000_000 as Int64 })
    }
    /// A relaunch after a kill: a new connection to the same file, and a new store, queue and
    /// builder. Nothing the killed process held in memory is reused.
    func reopen() throws {
        guard let path else { throw XCTSkip("reopen needs an on-disk fixture") }
        database = try RecapDatabase(path: path, firstRecapAdmission: firstRecapAdmission)
        store = Self.makeStore(database)
        queue = makeQueue()
        builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { [unowned self] in self.now }, settings: { [unowned self] in self.settings }, markAutomaticTemplateEligible: true)
    }

    /// A fresh queue over the same database: what a relaunch has after a kill.
    func makeQueue() -> ProcessingQueue {
        let queue = ProcessingQueue(store: store, uploads: uploads, now: { [unowned self] in self.now }, snapshot: { [unowned self] in self.snapshot($0, $1) })
        queue.estimateTokens = estimate
        return queue
    }
    func transport(_ http: FakeProcessingHTTP, onDevice: Flag = Flag(), maxLive: Int = 4,
                   settings: (@Sendable () -> ConversationBuilder.JobSettings)? = nil) -> ProcessingTransport {
        ProcessingTransport(queue: queue, http: http, keys: FakeKeys(), pauses: pauses, isOnDeviceOnly: { onDevice.value }, maxLive: maxLive, settings: settings, now: { [unowned self] in self.now })
    }

    func chunk(_ text: String, _ start: Int64, _ end: Int64, segment: Int64 = 1) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(?,?,?)", arguments: [segment, 0.0, String(format: "00000000-0000-0000-0000-%012ld", Int(segment))])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [segment, Double(start) / 1000, Double(end) / 1000, text])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)", arguments: [segment, start, end])
        }
    }
    /// Chunks, then a drain: the conversation closes (coverage nil, `now` far ahead) with one `new` job.
    @discardableResult
    func conversation(_ chunks: [(String, Int64, Int64)]) throws -> Int64 {
        for (text, start, end) in chunks { try chunk(text, start, end) }
        try builder.drain()
        return try database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE state!='merged' AND start_time<=? AND end_time>=?", arguments: [chunks[0].1, chunks[0].1])! }
    }

    func jobs(_ conversation: Int64) throws -> [ProcessingQueue.Job] {
        try database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE target=? ORDER BY id", arguments: [String(conversation)]).map(ProcessingQueue.Job.init) }
    }
    func desired(_ conversation: Int64) throws -> [ProcessingQueue.Job] { try jobs(conversation).filter { $0.desired && !["superseded", "done"].contains($0.state) } }
    func prepare(_ job: ProcessingQueue.Job) throws -> ProcessingQueue.Prepared { try XCTUnwrap(queue.prepare(jobID: job.id, gate: { true })) }
    @discardableResult
    func respond(_ prepared: ProcessingQueue.Prepared, _ text: String, status: String = "completed", ticks: Int64 = 1_000_000_000) throws -> ProcessingQueue.Receipt {
        try queue.receive(prepared, .response(status: 200, data: prepared.provider == .openrouter ? router(text, finish: status == "incomplete" ? "length" : "stop") : xai(text, status: status, ticks: ticks), headers: [:]), pauses: pauses)
    }
    /// Sends and applies one single-part generation through the queue API.
    func extract(_ conversation: Int64, _ text: String) throws {
        let job = try XCTUnwrap(try desired(conversation).first { $0.state == "queued" })
        let prepared = try prepare(job)
        XCTAssertEqual(try respond(prepared, text), .received)
        try queue.applyReady()
    }
    /// A done conversation is re-extracted only on request ("improve"); a settings change alone
    /// replaces unfinished generations (R53), so these tests queue the new generation explicitly.
    func reextract(_ conversation: Int64, model: String) throws {
        settings.model = model
        try database.queue.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation])!
            try ExtractionJobs.queue(db, target: String(conversation), rev: rev, reason: "improve", settings: settings, now: now)
        }
    }
    func changeSettings(model: String) throws {
        settings.model = model
        try queue.replaceGenerations(settings: settings)
    }
    /// A synchronous write, also from async tests (GRDB would pick its async overload there).
    func write(_ body: (Database) throws -> Void) throws { try database.queue.write(body) }
    func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int { try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! } }
    func rows(_ sql: String, _ arguments: StatementArguments = []) throws -> [Row] { try database.queue.read { try Row.fetchAll($0, sql: sql, arguments: arguments) } }
    func items(_ conversation: Int64) throws -> [ProcessingStore.Item] { try store.items(conversationID: conversation, includeDropped: true) }
    func uploadFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: uploads.path)) ?? []).sorted() }
    func inputs(_ job: Int64) throws -> (spans: [[Int64]], people: [Int64], threads: [Int64]) {
        let rows = try rows("SELECT start_time,end_time,person_id,thread_id FROM job_input WHERE job_id=?", [job])
        return (rows.compactMap { row in (row["start_time"] as Int64?).map { [$0, row["end_time"] as Int64] } }.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) },
                rows.compactMap { $0["person_id"] as Int64? }.sorted(), rows.compactMap { $0["thread_id"] as Int64? }.sorted())
    }
}

extension QueueFixture {
    /// Place evidence as the phone stores it (`boundary_place_observation`, what `BoundaryPlaceSource` writes): a
    /// significant-change fix or a visit report, at a latitude on one meridian (0.01° is about 1.1 km).
    func place(_ kind: BoundaryPlaceObservation.Kind, _ time: Int64, lat: Double, accuracy: Double = 20) throws {
        let value = BoundaryPlaceObservation(kind: kind, time: time, latitude: lat, longitude: -75.0, accuracy: accuracy)
        XCTAssertTrue(try BoundaryPlaceEvidence.save(value, receivedAt: max(time, now), database: database))
    }
}

extension ConversationBuilder.JobSettings {
    /// R175 made Claude the app's only provider; these runtime tests keep exercising the OpenRouter wire.
    static let openRouterFixture = ConversationBuilder.JobSettings(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
}

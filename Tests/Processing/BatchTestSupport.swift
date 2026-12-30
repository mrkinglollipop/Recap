import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9's fake xAI Files and Batch API, in memory. Nothing reaches the network. Batch and result
/// lists page by 2 (`pageSize`); the file list honours `limit` (the worker sends 100), so its
/// pages end by the short-page rule. Every request is logged with its Authorization header kept
/// apart, so tests can prove the key travels nowhere else.
final class FakeXAIBatch: BatchHTTP, @unchecked Sendable {
    struct Logged { let method: String; let path: String; let url: String; let authorization: String?; let body: Data }
    struct File { let id: String; let filename: String; let jsonl: Data; let multipart: Data; var deleted = false }
    struct Batch {
        let id: String; let name: String; let fileID: String?; var createTime: ProviderJSON; var expireTime: ProviderJSON
        var lines: [(customID: String, body: ProviderJSON)]
        var results: [ProviderJSON] = []
        var pending: Int; var cancelled = false; var xaiMessage: String?
    }

    private let lock = NSLock()
    private var logStore: [Logged] = []
    private var filesStore: [File] = []
    private var batchesStore: [Batch] = []
    private var counter = 0
    var pageSize = 2
    /// A status (or a thrown error) for the next request matching the predicate, once each.
    private var failures: [(match: (String, String) -> Bool, status: Int?, error: Error?)] = []
    /// Called inside an upload, before the file is stored (a forget or the switch mid-upload).
    var duringUpload: (() async -> Void)?
    /// A cancel leaves `pending` alone until `drainCancel` (R74); default: pending goes to 0.
    var slowCancel = false
    /// The result line for one request line; default a completed Responses body with ticks.
    var result: (String, ProviderJSON) -> ProviderJSON = { id, _ in FakeXAIBatch.completedLine(id) }
    var createTime: ProviderJSON = .string("2026-11-11T14:02:00Z")
    var expireTime: ProviderJSON = .null
    /// Called inside a create, before the batch is made (a forget or the switch mid-create).
    var duringCreate: (() async -> Void)?
    /// The next N creates make the batch, then answer 500: the response is lost (R73).
    var loseCreateResponses = 0
    /// New batches stay out of the batch list until `reveal()` (the list lags, R73).
    var listLags = false
    private var hidden: Set<String> = []
    func reveal() { lock.lock(); hidden = []; lock.unlock() }
    /// Reveal just one lost create while other batches remain list-hidden.
    func reveal(_ id: String) { lock.lock(); hidden.remove(id); lock.unlock() }
    /// xAI's expiry for one batch, read at the next poll (R70).
    func setExpiry(_ id: String, _ value: ProviderJSON) {
        lock.lock(); defer { lock.unlock() }
        if let index = batchesStore.firstIndex(where: { $0.id == id }) { batchesStore[index].expireTime = value }
    }

    var log: [Logged] { lock.lock(); defer { lock.unlock() }; return logStore }
    var files: [File] { lock.lock(); defer { lock.unlock() }; return filesStore }
    var batches: [Batch] { lock.lock(); defer { lock.unlock() }; return batchesStore }
    var liveFiles: [File] { files.filter { !$0.deleted } }
    func calls(_ method: String, _ prefix: String) -> Int { log.filter { $0.method == method && $0.path.hasPrefix(prefix) }.count }

    func fail(_ method: String, _ prefix: String, status: Int? = nil, error: Error? = nil) {
        lock.lock(); failures.append(({ $0 == method && $1.hasPrefix(prefix) }, status, error)); lock.unlock()
    }
    /// Another app's files and batches, which the worker must never touch.
    func seedFile(filename: String) {
        lock.lock(); counter += 1
        filesStore.append(File(id: "file-other-\(counter)", filename: filename, jsonl: Data(), multipart: Data())); lock.unlock()
    }
    func seedBatch(name: String, createTime: ProviderJSON? = nil, fileID: String? = nil) -> String {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        let id = "batch-\(counter)"
        batchesStore.append(Batch(id: id, name: name, fileID: fileID, createTime: createTime ?? self.createTime, expireTime: expireTime, lines: [], pending: 0))
        return id
    }
    /// P9 fix 2: a batch under `name` made from an uploaded file (its lines pending), as a lost
    /// create that xAI did make would be (a duplicate, R73).
    func seedBatch(name: String, createTime: ProviderJSON, linesFrom fileID: String) -> String {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        let id = "batch-\(counter)"
        let jsonl = filesStore.first { $0.id == fileID }?.jsonl ?? Data()
        let lines = String(decoding: jsonl, as: UTF8.self).split(separator: "\n").map { line -> (String, ProviderJSON) in
            let json = try! JSONDecoder().decode(ProviderJSON.self, from: Data(line.utf8))
            return (json["custom_id"]!.string!, json["body"]!)
        }
        batchesStore.append(Batch(id: id, name: name, fileID: fileID, createTime: createTime, expireTime: expireTime, lines: lines, pending: lines.count))
        return id
    }
    /// P9 fix 2 (Muse New 3): batch list pages overlap by one entry, as a list read while creates land can.
    var overlapBatchPages = false

    /// Every pending line of every open batch gets its result (or only `ids`); with `batch`, only
    /// that batch's lines, cancelled or not (requests already running finish, R74).
    func complete(only ids: Set<String>? = nil, in batch: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        for index in batchesStore.indices where batch.map({ batchesStore[index].id == $0 }) ?? !batchesStore[index].cancelled {
            var batch = batchesStore[index]
            for line in batch.lines where ids?.contains(line.customID) ?? true {
                guard !batch.results.contains(where: { $0["batch_request_id"]?.string == line.customID }) else { continue }
                batch.results.append(result(line.customID, line.body))
            }
            batch.pending = batch.lines.count - batch.results.count
            batchesStore[index] = batch
        }
    }
    func cancelByXAI(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if let index = batchesStore.firstIndex(where: { $0.id == id }) {
            batchesStore[index].xaiMessage = "Line 2 is invalid: secret detail"; batchesStore[index].cancelled = true; batchesStore[index].pending = 0
        }
    }
    /// P9 fix 3: the batch is gone at xAI (its GET, results and cancel answer 404 from now on).
    func vanish(_ id: String) { lock.lock(); batchesStore.removeAll { $0.id == id }; lock.unlock() }
    func drainCancel() {
        lock.lock(); defer { lock.unlock() }
        for index in batchesStore.indices where batchesStore[index].cancelled { batchesStore[index].pending = 0 }
    }

    static func responsesBody(_ text: String, status: String = "completed", ticks: Int64? = 1_000_000_000) -> ProviderJSON {
        var data = String(decoding: xai(text, status: status, ticks: ticks ?? 0), as: UTF8.self)
        if ticks == nil { data = data.replacingOccurrences(of: ",\"cost_in_usd_ticks\":0", with: "") }
        return try! JSONDecoder().decode(ProviderJSON.self, from: Data(data.utf8))
    }
    static let validText = extraction(items: [XItem(text: "Batch fact")])
    static func completedLine(_ id: String, body: ProviderJSON = responsesBody(validText)) -> ProviderJSON {
        .object(["batch_request_id": .string(id), "batch_result": .object(["response": .object(["chat_get_completion": body])])])
    }
    static func errorLine(_ id: String) -> ProviderJSON {
        .object(["batch_request_id": .string(id), "batch_result": .object(["error": .string("upstream failure: private words")])])
    }

    private func batchJSON(_ batch: Batch) -> ProviderJSON {
        var object: [String: ProviderJSON] = [
            "batch_id": .string(batch.id), "name": .string(batch.name), "create_time": batch.createTime, "expire_time": batch.expireTime,
            "state": .object(["num_requests": .number(Decimal(batch.lines.count)), "num_pending": .number(Decimal(batch.pending)),
                              "num_success": .number(Decimal(batch.results.count)), "num_error": .number(0), "num_cancelled": .number(0)]),
        ]
        object["cancel_by_xai_message"] = batch.xaiMessage.map(ProviderJSON.string) ?? .null
        return .object(object)
    }
    private func encode(_ json: ProviderJSON) -> Data { try! JSONEncoder().encode(json) }
    private func respond(_ request: URLRequest, _ status: Int, _ json: ProviderJSON) -> (Data, HTTPURLResponse) {
        (encode(json), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    private func page<T>(_ items: [T], token: String?, size: Int) -> ([T], String?) {
        let start = token.flatMap(Int.init) ?? 0
        let end = min(items.count, start + size)
        return (Array(items[min(start, items.count)..<end]), end < items.count ? String(end) : "")
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.httpMethod == "POST", request.url?.path == "/v1/batches", let duringCreate {
            await duringCreate()
            try Task.checkCancellation()
        }
        return try handle(request, body: request.httpBody ?? Data())
    }
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        let body = try Data(contentsOf: file)
        if let duringUpload { await duringUpload() }
        try Task.checkCancellation()
        return try handle(request, body: body)
    }

    private func handle(_ request: URLRequest, body: Data) throws -> (Data, HTTPURLResponse) {
        lock.lock(); defer { lock.unlock() }
        let url = request.url!, method = request.httpMethod ?? "GET", path = url.path
        logStore.append(Logged(method: method, path: path, url: url.absoluteString, authorization: request.value(forHTTPHeaderField: "Authorization"), body: body))
        if let index = failures.firstIndex(where: { $0.match(method, path) }) {
            let failure = failures.remove(at: index)
            if let error = failure.error { throw error }
            if let status = failure.status { return respond(request, status, .object(["error": .string("refused")])) }
        }
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        counter += 1
        switch (method, path) {
        case ("POST", "/v1/files"):
            guard let form = Self.parseMultipart(body, contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "") else {
                return respond(request, 400, .object(["error": .string("bad form")]))
            }
            let (filename, jsonl) = form
            let id = "file-\(counter)"
            filesStore.append(File(id: id, filename: filename, jsonl: jsonl, multipart: body))
            return respond(request, 200, .object(["id": .string(id), "filename": .string(filename), "expires_at": .number(1_794_664_920)]))
        case ("GET", "/v1/files"):
            let limit = Int(query["limit"] ?? "") ?? 100
            let (items, next) = page(filesStore.filter { !$0.deleted }, token: query["pagination_token"], size: limit)
            return respond(request, 200, .object(["data": .array(items.map { .object(["id": .string($0.id), "filename": .string($0.filename)]) }),
                                                  "pagination_token": .string(next ?? "")]))
        case ("POST", "/v1/batches"):
            let object = try JSONDecoder().decode(ProviderJSON.self, from: body)
            guard let name = object["name"]?.string, let fileID = object["input_file_id"]?.string,
                  let file = filesStore.first(where: { $0.id == fileID && !$0.deleted }) else { return respond(request, 400, .object([:])) }
            let lines = String(decoding: file.jsonl, as: UTF8.self).split(separator: "\n").map { line -> (String, ProviderJSON) in
                let json = try! JSONDecoder().decode(ProviderJSON.self, from: Data(line.utf8))
                return (json["custom_id"]!.string!, json["body"]!)
            }
            let batch = Batch(id: "batch-\(counter)", name: name, fileID: fileID, createTime: createTime, expireTime: expireTime, lines: lines, pending: lines.count)
            batchesStore.append(batch)
            if listLags { hidden.insert(batch.id) }
            if loseCreateResponses > 0 { loseCreateResponses -= 1; return respond(request, 500, .object([:])) }
            return respond(request, 200, batchJSON(batch))
        case ("GET", "/v1/batches"):
            let listed = batchesStore.filter { !hidden.contains($0.id) }
            var (items, next) = page(listed, token: query["pagination_token"], size: pageSize)
            if overlapBatchPages, let token = next, let end = Int(token) { next = String(end - 1) }
            return respond(request, 200, .object(["batches": .array(items.map(batchJSON)), "pagination_token": .string(next ?? "")]))
        default: break
        }
        if method == "DELETE", path.hasPrefix("/v1/files/") {
            let id = String(path.dropFirst("/v1/files/".count))
            guard let index = filesStore.firstIndex(where: { $0.id == id && !$0.deleted }) else { return respond(request, 404, .object([:])) }
            filesStore[index].deleted = true
            return respond(request, 200, .object(["id": .string(id), "deleted": .bool(true)]))
        }
        if path.hasPrefix("/v1/batches/") {
            var rest = String(path.dropFirst("/v1/batches/".count))
            if method == "POST", rest.hasSuffix(":cancel") {
                rest.removeLast(":cancel".count)
                guard let index = batchesStore.firstIndex(where: { $0.id == rest }) else { return respond(request, 404, .object([:])) }
                batchesStore[index].cancelled = true
                if !slowCancel { batchesStore[index].pending = 0 }
                return respond(request, 200, batchJSON(batchesStore[index]))
            }
            if rest.hasSuffix("/results") {
                rest.removeLast("/results".count)
                guard let batch = batchesStore.first(where: { $0.id == rest }) else { return respond(request, 404, .object([:])) }
                let (items, next) = page(batch.results, token: query["pagination_token"], size: pageSize)
                return respond(request, 200, .object(["results": .array(items), "pagination_token": .string(next ?? "")]))
            }
            guard let batch = batchesStore.first(where: { $0.id == rest }) else { return respond(request, 404, .object([:])) }
            return respond(request, 200, batchJSON(batch))
        }
        return respond(request, 404, .object([:]))
    }

    /// The form as xAI reads it: `expires_after` must come before `file` (else 400).
    static func parseMultipart(_ body: Data, contentType: String) -> (filename: String, jsonl: Data)? {
        // Byte ranges, not Strings: "\r\n" is one Character, which would eat a newline.
        guard let range = contentType.range(of: "boundary=") else { return nil }
        let marker = Data(("--" + contentType[range.upperBound...]).utf8)
        guard let expires = body.range(of: Data("name=\"expires_after\"".utf8)),
              let fileHeader = body.range(of: Data("name=\"file\"; filename=\"".utf8)), expires.lowerBound < fileHeader.lowerBound,
              let nameEnd = body.range(of: Data("\"".utf8), in: fileHeader.upperBound..<body.endIndex),
              let headersEnd = body.range(of: Data("\r\n\r\n".utf8), in: fileHeader.upperBound..<body.endIndex),
              let closing = body.range(of: Data("\r\n".utf8) + marker + Data("--".utf8), options: .backwards),
              closing.lowerBound >= headersEnd.upperBound else { return nil }
        var parts = 0, from = body.startIndex
        while let hit = body.range(of: marker, in: from..<body.endIndex) { parts += 1; from = hit.upperBound }
        guard parts == 3 else { return nil }
        return (String(decoding: body[fileHeader.upperBound..<nameEnd.lowerBound], as: UTF8.self), Data(body[headersEnd.upperBound..<closing.lowerBound]))
    }
}

/// A queue fixture on disk, a private `tmp`, an isolated defaults suite with the route verified,
/// the fake server and a worker factory (a new worker is what a relaunch has).
final class BatchFixture {
    let q: QueueFixture
    let tmp: URL
    let suite = "p9-tests-\(UUID().uuidString)"
    let defaults: AccountSettings
    let route: BatchRouteState
    let fake = FakeXAIBatch()
    let onDevice = Flag()
    var keys: ProviderKeyStoring = FakeKeys()

    init(verified: Bool = true) throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("p9-tmp-\(UUID().uuidString)", isDirectory: true)
        q = try QueueFixture(onDisk: true, uploads: tmp.appendingPathComponent("processing", isDirectory: true))
        q.now = t0
        defaults = AccountSettings(suiteName: suite)!
        route = BatchRouteState(defaults: defaults, appVersion: "1.0 (1)")
        if verified { route.set(.verified) }
        wire()
    }
    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tmp)
    }
    /// The runtime's two queue closures, on whichever queue the fixture has now.
    func wire() {
        let route = self.route
        q.queue.batchRouteLive = { !route.isUsable(for: $0) }
    }
    /// A relaunch: the killed process's connection is gone (closed here), then a new one opens.
    func reopen() throws { try q.database.queue.close(); try q.reopen(); wire() }

    func worker(hook: ((BatchStep) throws -> Void)? = nil, write: ((Data, URL) throws -> Void)? = nil,
                settings: (@Sendable () -> ConversationBuilder.JobSettings)? = nil, name: (() -> String)? = nil) async -> BatchWorker {
        let onDevice = self.onDevice
        let worker = BatchWorker(queue: q.queue, http: fake, keys: keys, pauses: q.pauses, isOnDeviceOnly: { onDevice.value }, settings: settings,
                                 route: route, tmp: tmp, now: { [unowned q] in q.now },
                                 write: write ?? { try $0.write(to: $1, options: .atomic) },
                                 makeName: name ?? { "recap-" + UUID().uuidString.lowercased() })
        if let hook { await worker.setHook(hook) }
        return worker
    }

    /// A closed conversation whose one `queued` extraction job is on the batch route.
    @discardableResult
    func batchConversation(_ text: String = "hello batch words", at start: Int64 = 1_000, reason: String = "new") throws -> Int64 {
        let id = try q.conversation([(text, start, start + 2_000)])
        try q.write { db in try db.execute(sql: "UPDATE job SET route='batch', reason=? WHERE target=? AND state='queued'", arguments: [reason, String(id)]) }
        return id
    }
    func jobState(_ conversation: Int64) throws -> String { try XCTUnwrap(q.jobs(conversation).last?.state) }
    func submission(_ column: String = "state") throws -> [String?] {
        try q.rows("SELECT \(column) AS v FROM batch_submission ORDER BY id").map { $0["v"] }
    }
    func stamps(_ column: String) throws -> [Int64?] {
        try q.rows("SELECT \(column) AS v FROM batch_submission ORDER BY id").map { $0["v"] }
    }
    /// GRDB's synchronous read and write, also from async tests.
    func read<T>(_ body: (Database) throws -> T) throws -> T { try q.database.queue.read(body) }
    func write<T>(_ body: (Database) throws -> T) throws -> T { try q.database.queue.write(body) }
    func batchFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: tmp.appendingPathComponent("batch").path)) ?? []).sorted() }
}

struct InjectedFailure: Error {}

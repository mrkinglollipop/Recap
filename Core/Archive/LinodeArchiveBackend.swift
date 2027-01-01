import Foundation
import CryptoKit

/// The injected seam uses the same requests as the background transport; no network in queue tests.
protocol ArchiveHTTPTransport: AccountHTTPTransport {
    var events: AsyncStream<BackendEvent> { get }
    func download(_ request: URLRequest, into target: URL) async throws -> URLResponse
    func upload(_ request: URLRequest, file: URL, objectKey: String) async throws -> String
    func reconcile(_ rows: [ArchiveObjectRow], authorization: String?) async
}
extension ArchiveHTTPTransport {
    func download(_ request: URLRequest, into target: URL) async throws -> URLResponse {
        let (bytes, response) = try await data(for: request)
        try ArchiveFiles.write(bytes, to: target); return response
    }
}
@MainActor final class LinodeArchiveBackend: ArchiveBackend {
    let kind = StoreKind.linode
    var events: AsyncStream<BackendEvent> { http.events }
    private var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    private let http: any ArchiveHTTPTransport
    private let session: () throws -> AccountSession?
    private(set) var accountState: ArchiveAccountState?
    // HTTP Date is the server clock, in whole seconds. LIST deliberately has no lock metadata.
    private(set) var serverTime: Int64?
    var allowsCellular = false
    private var latestStatus = StoreStatus.signedOut
    init(baseURL: URL? = nil, http: any ArchiveHTTPTransport,
         session: @escaping () throws -> AccountSession?) {
        self.pinnedBaseURL = baseURL; self.http = http; self.session = session
    }
    private func request(_ path: String, method: String) throws -> URLRequest {
        guard let session = try session()?.ordinaryAccountSession else { throw ArchiveBackendError.refused(401, "signed-out") }
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }
    private func send(_ request: URLRequest, allowing: Set<Int> = []) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ArchiveBackendError.response }
        let clock = DateFormatter(); clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0); clock.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        serverTime = response.value(forHTTPHeaderField: "Date").flatMap(clock.date(from:)).map { Int64($0.timeIntervalSince1970 * 1000) }
        guard (200..<300).contains(response.statusCode) || allowing.contains(response.statusCode) else {
            struct Refusal: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(Refusal.self, from: data).error) ?? "response"
            throw ArchiveBackendError.refused(response.statusCode, code)
        }
        return (data, response)
    }
    func state() async throws -> ArchiveAccountState {
        let captured = try session()
        let (data, _) = try await send(request("v1/me", method: "GET"))
        let state = try JSONDecoder().decode(ArchiveAccountState.self, from: data)
        guard captured == (try session()), state.accountId == captured?.accountID, !state.epoch.isEmpty else { throw ArchiveBackendError.response }
        accountState = state; latestStatus = state.writer ? .ready : .notWriter
        return state
    }
    func status() async -> StoreStatus {
        do { _ = try await state(); return latestStatus }
        catch ArchiveBackendError.refused(401, _) { latestStatus = .signedOut }
        catch { latestStatus = .unreachable }
        return latestStatus
    }
    func acknowledge(upTo: Int64) async throws {
        var req = try request("v1/me/events/ack", method: "POST")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["upTo": upTo]); req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try await send(req)
    }
    /// Explicit UI action only. Never steal the role automatically after not-writer.
    func claimWriter() async throws { _ = try await send(request("v1/me/writer", method: "POST")) }
    func put(objectKey: String, file: URL, digest: ObjectDigest, keyID: Data) async throws -> PutOutcome {
        guard !objectKey.hasPrefix("audio/") else { throw ArchiveBackendError.refused(422, "invalid-key") }
        guard keyID.count == 16 else { throw ArchiveBackendError.response }
        var req = try request("v1/objects/" + objectKey, method: "PUT")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(String(digest.size), forHTTPHeaderField: "Content-Length")
        req.setValue(digest.sha256, forHTTPHeaderField: "X-Recap-SHA256")
        req.setValue(keyID.map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "X-Recap-Key-Id")
        req.setValue("*", forHTTPHeaderField: "If-None-Match")
        // Journal alone has its own slot and bypasses cellular / Low Data restrictions.
        req.allowsCellularAccess = objectKey.hasPrefix("journal/") || allowsCellular; req.allowsConstrainedNetworkAccess = objectKey.hasPrefix("journal/")
        return .started(transportID: try await http.upload(req, file: file, objectKey: objectKey))
    }
    func verify(objectKey: String, expected: ObjectDigest) async throws -> VerifyOutcome {
        let (_, response) = try await send(request("v1/objects/" + objectKey, method: "HEAD"), allowing: [404])
        if response.statusCode == 404 { return .missing }
        return response.value(forHTTPHeaderField: "X-Recap-SHA256") == expected.sha256
            && Int64(response.value(forHTTPHeaderField: "Content-Length") ?? "") == expected.size ? .match : .mismatch
    }
    func get(objectKey: String, into tmp: URL) async throws -> ObjectDigest {
        let response = try await http.download(request("v1/objects/" + objectKey, method: "GET"), into: tmp)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tmp); throw ArchiveBackendError.response
        }
        let digest = try ArchiveFiles.digest(tmp)
        guard response.value(forHTTPHeaderField: "X-Recap-SHA256") == digest.sha256,
              Int64(response.value(forHTTPHeaderField: "Content-Length") ?? "") == digest.size else {
            try? FileManager.default.removeItem(at: tmp); throw ArchiveBackendError.mismatch
        }
        return digest
    }
    func list(prefix: String, after: String?, order: ListOrder) async throws -> (items: [(key: String, size: Int64)], next: String?) {
        var req = try request("v1/objects", method: "GET")
        var url = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "prefix", value: prefix), URLQueryItem(name: "order", value: order.rawValue), URLQueryItem(name: "limit", value: "1000")]
        if let after { url.queryItems!.append(URLQueryItem(name: "after", value: after)) }; req.url = url.url
        struct Page: Decodable { struct Item: Decodable { let key: String; let size: Int64 }; let items: [Item]; let next: String? }
        let (bytes, _) = try await send(req); let page = try JSONDecoder().decode(Page.self, from: bytes)
        return (page.items.map { ($0.key, $0.size) }, page.next)
    }
    func delete(objectKey: String) async throws -> Bool {
        let (bytes, response) = try await send(request("v1/objects/" + objectKey, method: "DELETE"), allowing: [404, 409])
        if response.statusCode == 409 {
            let code = (try? JSONSerialization.jsonObject(with: bytes) as? [String: String])?["error"] ?? "response"
            if code == "locked" { return false }; throw ArchiveBackendError.refused(409, code)
        }
        return true
    }
    func reconcile(inFlight: [ArchiveObjectRow]) async throws {
        await http.reconcile(inFlight, authorization: (try session()?.ordinaryAccountSession).map { "Bearer " + $0.token })
    }
}

/// URLSession retains the file until completion. Its delegate emits only an object key and a bounded error code.
final class ArchiveBackgroundHTTP: NSObject, ArchiveHTTPTransport, URLSessionDataDelegate {
    static let identifier = RecapIdentity.id("archive")
    let events: AsyncStream<BackendEvent>
    private let continuation: AsyncStream<BackendEvent>.Continuation
    private let foreground = AccountURLSession()
    private var bodies: [Int: Data] = [:]
    private var cancelled: Set<Int> = []
    private let lock = NSLock()
    var finishedEvents: (() -> Void)?
    private lazy var background: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.isDiscretionary = false; config.sessionSendsLaunchEvents = true
        config.httpMaximumConnectionsPerHost = 3; config.urlCache = nil
        config.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    override init() {
        var captured: AsyncStream<BackendEvent>.Continuation!
        events = AsyncStream { captured = $0 }; continuation = captured
        super.init()
    }
    func activate() { _ = background }
    func download(_ request: URLRequest, into target: URL) async throws -> URLResponse { try await foreground.download(for: request, into: target) }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) { try await foreground.data(for: request) }
    func upload(_ request: URLRequest, file: URL, objectKey: String) async throws -> String {
        try AccountConfiguration.requireReachableServer(request)
        let task = background.uploadTask(with: request, fromFile: file)
        task.taskDescription = objectKey; task.resume(); return String(task.taskIdentifier)
    }
    func reconcile(_ rows: [ArchiveObjectRow], authorization: String?) async {
        let tasks = await background.allTasks
        let known = Set(rows.filter { $0.state == "uploading" }.map(\.objectKey))
        for task in tasks where !known.contains(task.taskDescription ?? "") || task.originalRequest?.value(forHTTPHeaderField: "Authorization") != authorization {
            lock.withLock { cancelled.insert(task.taskIdentifier) }
            task.cancel()
        }
        let live = Set(tasks.filter { $0.state != .canceling && $0.state != .completed }.compactMap(\.taskDescription))
        for row in rows where row.state == "uploading" && !live.contains(row.objectKey) {
            // A lost completion is checked by HEAD before the queue considers sending again.
            continuation.yield(BackendEvent(objectKey: row.objectKey, error: nil))
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); defer { lock.unlock() }
        if (bodies[dataTask.taskIdentifier]?.count ?? 0) < 16384 { bodies[dataTask.taskIdentifier, default: Data()].append(data.prefix(16384)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let body = bodies.removeValue(forKey: task.taskIdentifier) ?? Data()
        let ignored = cancelled.remove(task.taskIdentifier) != nil; lock.unlock()
        if ignored { return }
        var failure = error
        if failure == nil {
            if let response = task.response as? HTTPURLResponse {
                if !(200..<300).contains(response.statusCode) && response.statusCode != 412 {
                    let code = (try? JSONSerialization.jsonObject(with: body) as? [String: String])?["error"] ?? "response"
                    failure = ArchiveBackendError.refused(response.statusCode, code)
                }
            } else { failure = ArchiveBackendError.response }
        }
        if let key = task.taskDescription { continuation.yield(BackendEvent(objectKey: key, error: failure)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) { DispatchQueue.main.async { self.finishedEvents?() } }
}

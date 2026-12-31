import Foundation

/// The `/v1/processing/` wire (contract sections 1, 2, 6.1 and 9), as plain values. Keys arrive in snake case.
enum ServerProcessingWire {
    struct Capabilities: Decodable, Equatable {
        var api: Int
        var minClientApi: Int?
        var resultFormats: [Int]?
        var processing: Bool
        var voices: Bool?
        var hostedAudioScope: Bool? = nil
    }
    struct Span: Codable, Equatable { var startMs: Int64; var endMs: Int64 }
    struct PrivateSpan: Codable, Equatable { var startMs: Int64; var endMs: Int64; var level: String }
    /// Begin-upload request (contract 1.4). Encoded in snake case; identical fields resume the same `upload_id`.
    struct Manifest: Codable, Equatable {
        var uploadId: String
        var libraryId: String
        var process: Bool
        var codec: Int
        var startMs: Int64
        var endMs: Int64
        var bytes: Int
        var sha256: String
        var chunkBytes: Int
        var chunkCount: Int
        var forgetRevision: Int64
        var forgotten: [Span]
        var `private`: [PrivateSpan]
        var recordedBy: String
    }
    struct Upload: Decodable, Equatable {
        var uploadId: String?
        var state: String
        var nextIndex: Int?
        var chunkCount: Int?
    }
    struct SegmentJob: Decodable, Equatable {
        var jobId: String; var kind: String; var state: String
        var error: String? = nil
        var hostedPause: HostedPause? = nil
        var leaseExpiresAt: Int64? = nil
    }
    struct SegmentForget: Decodable, Equatable { var forgetId: String?; var state: String }
    struct Segment: Decodable, Equatable {
        var segmentUid: String?
        var present: Bool?
        var generation: Int?
        var sha256: String?
        var jobs: [SegmentJob]?
        /// `GET /v1/processing/segments/{uid}` only: the server's forgets of this segment and their states.
        var forgotten: [SegmentForget]?
        /// `GET /v1/processing/segments/{uid}` only (AUDKEEP2): where the file is now (`bucket`, `host`, `missing`,
        /// `forget-pending`), and true only when the server just read the whole file back from the bucket and checked
        /// it. A server without this answers nil: nothing is held.
        var audio: String?
        var audioHeld: Bool?
    }
    /// AUDKEEP1: a segment's capture file, as the server holds it now, with the sha256 it checked it against.
    struct SegmentAudio: Equatable { var data: Data; var sha256: String }
    struct UploadStatus: Decodable, Equatable { var upload: Upload; var segment: Segment? }
    struct HostedPause: Decodable, Equatable { var error: String; var resetAtMs: Int64? }
    struct Job: Decodable, Equatable {
        var jobId: String
        var segmentUid: String?
        var kind: String?
        var state: String
        var error: String?
        var leaseExpiresAt: Int64?
        var seq: Int64?
        var hostedPause: HostedPause? = nil
    }
    struct Completed: Decodable, Equatable { var segment: Segment?; var job: Job? }
    struct JobPage: Decodable, Equatable { var jobs: [Job]; var cursor: Int64?; var more: Bool? }
    struct FirstRecapJob: Decodable, Equatable {
        struct Approval: Codable, Equatable { let part: Int; let attempt: Int }
        let jobId: String
        let libraryId: String?
        let conversationId: Int64?
        let inputSha256: String?
        let state: String
        let resolution: String?
        var requestParts: Int? = nil
        var cancelledBeforeSend: Bool? = nil
        var providerRefused: Bool? = nil
        var accountApproval: Approval? = nil
        var writerChangedBeforeSend: Bool? = nil
    }
    struct FirstRecapPage: Decodable, Equatable { let jobs: [FirstRecapJob]; let cursor: Int64; let more: Bool }
    struct FirstRecapReply: Decodable, Equatable { let status: Int; let headers: [String: String]; let body: Data }
    struct Status: Decodable, Equatable { var worker: String?; var waiting: Int?; var estimatedWaitMs: Int64? }
    /// `GET /v1/processing/usage` (contract 7.5): the stored size of this account's kept audio. Only `audio.bytes` is read.
    struct Usage: Decodable, Equatable {
        struct Audio: Decodable, Equatable { var bytes: Int64? }
        var audio: Audio?
    }
    struct Forget: Codable, Equatable { var forgetId: String; var segmentUid: String; var startMs: Int64; var endMs: Int64 }
    /// A voice named in Footnote (`GET /v1/processing/footnote-people`): one the phone has not taken (`linked` false,
    /// `personKey` is Footnote's pick), or one it holds (`linked` true, the person and name it last sent).
    struct FootnotePerson: Decodable, Equatable {
        var voiceId: String; var name: String; var personKey: String?; var linked: Bool = false
    }
    /// Whose a Footnote voice is on this iPhone: the person's id and their name here now.
    struct FootnoteLink: Codable, Equatable { var person: String; var name: String }
    struct ForgetState: Decodable, Equatable { var forgetId: String; var state: String }
    struct Naming: Codable, Equatable { var turns: Int; var agreed: Int }
    struct Ack: Codable, Equatable { var outcome: String; var code: String?; var naming: Naming? }
    enum Release: Equatable { case released, done, leased(Int64?), gone }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase; return decoder
    }()
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase; encoder.outputFormatting = [.sortedKeys]; return encoder
    }()
}

/// What a processing request taught (contract 2.2): "can't be reached" (no network, TLS, a 30 s timeout, 5xx
/// including 503 `busy` and `processing-unavailable`, or 507) versus an answer (any other 4xx).
enum ServerProcessingError: Error, Equatable {
    case unreachable
    case answer(status: Int, code: String?)
    case malformed
    var code: String? { if case .answer(_, let code) = self { return code }; return nil }
    var status: Int? { if case .answer(let status, _) = self { return status }; return nil }
    /// The server cannot do processing for this app (an app below `min_client_api`, or this iPhone not the account's
    /// writer): the app behaves as This iPhone only. A 404 on `capabilities` means the same (checked there).
    var meansUnavailable: Bool {
        guard case .answer(let status, let code) = self else { return false }
        return status == 426 || code == "not-writer" || code == "upgrade-required"
    }
}

/// Every route the engine uses. The app's implementation is `ServerProcessingClient`; tests use an in-memory server.
protocol ServerProcessingAPI: AnyObject {
    /// `server_time_ms - local midpoint` from the latest answer (contract 1.1); nil before the first.
    var serverOffsetMilliseconds: Int64? { get }
    func capabilities() async throws -> ServerProcessingWire.Capabilities
    /// `cellular`: false keeps the request off cellular (keep-only uploads follow `upload_on_cellular`).
    func beginUpload(segmentUID: String, manifest: ServerProcessingWire.Manifest, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus
    func putChunk(segmentUID: String, uploadID: String, index: Int, bytes: Data, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus
    func completeUpload(segmentUID: String, uploadID: String, cellular: Bool) async throws -> ServerProcessingWire.Completed
    func jobs(after cursor: Int64, limit: Int) async throws -> ServerProcessingWire.JobPage
    /// The raw result body (format 1, contract 3.1); `ServerResultIngest` decodes it.
    func result(jobID: String) async throws -> Data
    func ack(jobID: String, _ ack: ServerProcessingWire.Ack) async throws
    func release(jobID: String, reason: String) async throws -> ServerProcessingWire.Release
    /// Server only: asks the server to run a job waiting in `retry_wait` now.
    func requeue(jobID: String) async throws
    func status() async throws -> ServerProcessingWire.Status
    /// `PUT /v1/processing/settings` (contract 7.1): the account's mode, mirrored so the server follows it.
    func settings(mode: String) async throws
    func forgets(_ forgets: [ServerProcessingWire.Forget]) async throws -> [ServerProcessingWire.ForgetState]
    /// The chunk PUT of contract 1.5 as a request without its body, for a background upload task that sends the
    /// chunk from a file (`ServerBackgroundChunks`). nil: this API sends chunks only with `putChunk`.
    func chunkRequest(segmentUID: String, uploadID: String, index: Int, sha256: String, cellular: Bool) -> URLRequest?
    /// AUDKEEP1: what the server holds of one segment (`GET /v1/processing/segments/{uid}`); nil when it never heard of it.
    func segment(uid: String) async throws -> ServerProcessingWire.Segment?
    /// AUDKEEP1: the segment's capture file, for an iPhone that freed its own copy. 409 `forget-pending` while a Forget
    /// of the segment is unfinished there; 404 when the server has none.
    func segmentAudio(uid: String, cellular: Bool) async throws -> ServerProcessingWire.SegmentAudio
    /// Footnote voices (`FootnotePeople`): voices named in Footnote, taken by this iPhone or not.
    func footnotePeople() async throws -> [ServerProcessingWire.FootnotePerson]
    /// Footnote voices: this iPhone's whole link set and the voices it let go since the last send; answers the ids in
    /// the set that the server does not have.
    func footnoteLinks(_ links: [String: ServerProcessingWire.FootnoteLink], dropped: [String]) async throws -> [String]
}
extension ServerProcessingAPI {
    func footnotePeople() async throws -> [ServerProcessingWire.FootnotePerson] { [] }
    func footnoteLinks(_ links: [String: ServerProcessingWire.FootnoteLink], dropped: [String]) async throws -> [String] { [] }
    func chunkRequest(segmentUID: String, uploadID: String, index: Int, sha256: String, cellular: Bool) -> URLRequest? { nil }
    func segment(uid: String) async throws -> ServerProcessingWire.Segment? { nil }
    func segmentAudio(uid: String, cellular: Bool) async throws -> ServerProcessingWire.SegmentAudio {
        throw ServerProcessingError.answer(status: 404, code: "not-found")
    }
}

/// The `/v1/processing/` client over the app's account transport, with the account's session token.
final class ServerProcessingClient: ServerProcessingAPI {
    static let apiVersion = "1"
    static let resultFormat = "1"
    private let http: any AccountHTTPTransport
    private var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    private let token: String
    private let hosted: Bool
    private let clock: () -> Int64
    private let lock = NSLock()
    private var offset: Int64?
    var serverOffsetMilliseconds: Int64? { lock.lock(); defer { lock.unlock() }; return offset }

    init(http: any AccountHTTPTransport = AccountURLSession(), baseURL: URL? = nil, token: String, hosted: Bool = false,
         clock: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.http = http; self.pinnedBaseURL = baseURL; self.token = token; self.hosted = hosted; self.clock = clock
    }

    func capabilities() async throws -> ServerProcessingWire.Capabilities {
        try decode(await send("v1/processing/capabilities"))
    }
    func beginUpload(segmentUID: String, manifest: ServerProcessingWire.Manifest, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus {
        try decode(await send("v1/processing/segments/\(segmentUID)/uploads", method: "POST",
                              body: try ServerProcessingWire.encoder.encode(manifest), cellular: cellular))
    }
    func putChunk(segmentUID: String, uploadID: String, index: Int, bytes: Data, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus {
        try decode(await send(Self.chunkPath(segmentUID: segmentUID, uploadID: uploadID, index: index), method: "PUT", body: bytes,
                              contentType: "application/octet-stream", headers: ["X-Chunk-Sha256": ServerSegmentUploader.hex(bytes)], cellular: cellular))
    }
    /// The same request `putChunk` sends, with no body: a background task sends the bytes from a file.
    func chunkRequest(segmentUID: String, uploadID: String, index: Int, sha256: String, cellular: Bool) -> URLRequest? {
        try? request(Self.chunkPath(segmentUID: segmentUID, uploadID: uploadID, index: index), method: "PUT", hasBody: true,
                     contentType: "application/octet-stream", headers: ["X-Chunk-Sha256": sha256], cellular: cellular)
    }
    static func chunkPath(segmentUID: String, uploadID: String, index: Int) -> String {
        "v1/processing/segments/\(segmentUID)/uploads/\(uploadID)/chunks/\(index)"
    }
    /// A chunk answer that arrived through a background task, read exactly as `putChunk` reads its own (no clock offset:
    /// the request may have waited hours for iOS to send it, so its midpoint says nothing about the server's clock).
    static func chunkAnswer(status: Int, body: Data) throws -> ServerProcessingWire.UploadStatus {
        let data = try answer(status: status, body: body, path: "chunks")
        do { return try ServerProcessingWire.decoder.decode(ServerProcessingWire.UploadStatus.self, from: data) } catch { throw ServerProcessingError.malformed }
    }
    func completeUpload(segmentUID: String, uploadID: String, cellular: Bool) async throws -> ServerProcessingWire.Completed {
        try decode(await send("v1/processing/segments/\(segmentUID)/uploads/\(uploadID)/complete", method: "POST", body: Data("{}".utf8), cellular: cellular))
    }
    func jobs(after cursor: Int64, limit: Int) async throws -> ServerProcessingWire.JobPage {
        try decode(await send("v1/processing/jobs", query: [URLQueryItem(name: "after", value: String(cursor)), URLQueryItem(name: "limit", value: String(limit))]))
    }
    func result(jobID: String) async throws -> Data { try await send("v1/processing/jobs/\(jobID)/result") }
    func ack(jobID: String, _ ack: ServerProcessingWire.Ack) async throws {
        _ = try await send("v1/processing/jobs/\(jobID)/ack", method: "POST", body: try ServerProcessingWire.encoder.encode(ack))
    }
    func release(jobID: String, reason: String) async throws -> ServerProcessingWire.Release {
        do {
            _ = try await send("v1/processing/jobs/\(jobID)/release", method: "POST",
                               body: try JSONSerialization.data(withJSONObject: ["reason": reason]))
            return .released
        } catch let failure as ReleaseConflict {
            return failure.release
        } catch ServerProcessingError.answer(let status, _) where status == 404 { return .gone }
    }
    func requeue(jobID: String) async throws {
        _ = try await send("v1/processing/jobs/\(jobID)/requeue", method: "POST", body: Data("{}".utf8))
    }
    func status() async throws -> ServerProcessingWire.Status { try decode(await send("v1/processing/status")) }
    func settings(mode: String) async throws {
        _ = try await send("v1/processing/settings", method: "PUT", body: try JSONSerialization.data(withJSONObject: ["mode": mode]))
    }
    /// Any session of the account may read it, not only the writer (contract 7.5).
    func usage() async throws -> ServerProcessingWire.Usage { try decode(await send("v1/processing/usage")) }
    func forgets(_ forgets: [ServerProcessingWire.Forget]) async throws -> [ServerProcessingWire.ForgetState] {
        struct Body: Encodable { let forgets: [ServerProcessingWire.Forget] }
        struct Reply: Decodable { let forgets: [ServerProcessingWire.ForgetState] }
        let reply: Reply = try decode(await send("v1/processing/forgets", method: "POST", body: try ServerProcessingWire.encoder.encode(Body(forgets: forgets))))
        return reply.forgets
    }

    func footnotePeople() async throws -> [ServerProcessingWire.FootnotePerson] {
        struct Reply: Decodable { let people: [ServerProcessingWire.FootnotePerson] }
        let reply: Reply = try decode(await send("v1/processing/footnote-people"))
        return reply.people
    }
    func footnoteLinks(_ links: [String: ServerProcessingWire.FootnoteLink], dropped: [String]) async throws -> [String] {
        let body: [String: Any] = [
            "links": links.sorted { $0.key < $1.key }.map { ["voice_id": $0.key, "person_key": $0.value.person, "name": $0.value.name] },
            "dropped": dropped.sorted()]
        struct Reply: Decodable { let unknown: [String] }
        let reply: Reply = try decode(await send("v1/processing/footnote-people/links", method: "PUT",
                                                 body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])))
        return reply.unknown
    }

    func segment(uid: String) async throws -> ServerProcessingWire.Segment? {
        struct Reply: Decodable { let segment: ServerProcessingWire.Segment }
        do {
            let reply: Reply = try decode(await send("v1/processing/segments/\(uid)"))
            return reply.segment
        } catch ServerProcessingError.answer(let status, _) where status == 404 { return nil }
    }
    func segmentAudio(uid: String, cellular: Bool) async throws -> ServerProcessingWire.SegmentAudio {
        var request = try self.request("v1/processing/segments/\(uid)/audio", method: "GET", hasBody: false,
                                       contentType: "application/json", headers: [:], cellular: cellular)
        request.timeoutInterval = 120  // a whole capture file, read back from the bucket when it is older than 30 days
        let data: Data, response: URLResponse
        do { (data, response) = try await http.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw ServerProcessingError.unreachable }
        try Task.checkCancellation()
        guard let reply = response as? HTTPURLResponse else { throw ServerProcessingError.unreachable }
        let body = try Self.answer(status: reply.statusCode, body: data, path: "audio")
        guard let sha = reply.value(forHTTPHeaderField: "X-Recap-Sha256"), ServerSegmentUploader.hex(body) == sha else {
            throw ServerProcessingError.malformed
        }
        return .init(data: body, sha256: sha)
    }

    /// A release answered 409 `done` or `leased` (contract 2.2), carried out of `send` with its lease.
    private struct ReleaseConflict: Error { let release: ServerProcessingWire.Release }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try ServerProcessingWire.decoder.decode(T.self, from: data) } catch { throw ServerProcessingError.malformed }
    }
    private func request(_ path: String, method: String, hasBody: Bool, contentType: String, headers: [String: String],
                         query: [URLQueryItem] = [], cellular: Bool) throws -> URLRequest {
        if hosted && pinnedBaseURL == nil { throw ServerProcessingError.malformed }
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw ServerProcessingError.malformed }
        var request = URLRequest(url: url)
        request.httpMethod = method; request.timeoutInterval = 30
        request.allowsCellularAccess = cellular
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "X-Recap-Processing-Api")
        request.setValue(Self.resultFormat, forHTTPHeaderField: "Accept-Result-Format")
        if hosted { request.setValue("hosted", forHTTPHeaderField: "X-Recap-Processing-Scope") }
        if hasBody { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }
    private func send(_ path: String, method: String = "GET", body: Data? = nil, contentType: String = "application/json",
                      headers: [String: String] = [:], query: [URLQueryItem] = [], cellular: Bool = true,
                      timeout: TimeInterval = 30) async throws -> Data {
        var request = try self.request(path, method: method, hasBody: body != nil, contentType: contentType, headers: headers,
                                  query: query, cellular: cellular)
        request.httpBody = body
        request.timeoutInterval = timeout
        let sent = clock()
        let data: Data, response: URLResponse
        do { (data, response) = try await http.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw ServerProcessingError.unreachable }
        try Task.checkCancellation()
        guard let reply = response as? HTTPURLResponse else { throw ServerProcessingError.unreachable }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let server = (object?["server_time_ms"] as? NSNumber)?.int64Value {
            let midpoint = sent + (clock() - sent) / 2
            lock.lock(); offset = server - midpoint; lock.unlock()
        }
        return try Self.answer(status: reply.statusCode, body: data, path: path)
    }
    /// What an HTTP answer means (contract 2.2): the body of a 2xx, else "can't be reached" or the server's answer.
    private static func answer(status: Int, body data: Data, path: String) throws -> Data {
        if (200..<300).contains(status) { return data }
        if status >= 500 || status == 507 { throw ServerProcessingError.unreachable }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let code = object?["error"] as? String
        if status == 409, path.hasSuffix("/release"), code == "done" || code == "leased" {
            let job = object?["job"] as? [String: Any]
            let lease = ((object?["lease_expires_at"] ?? job?["lease_expires_at"]) as? NSNumber)?.int64Value
            throw ReleaseConflict(release: code == "done" ? .done : .leased(lease))
        }
        throw ServerProcessingError.answer(status: status, code: code)
    }
}

extension ServerProcessingClient {
    private static let firstRecapsPath = "v1/processing/first-recaps"
    static let firstRecapPartTimeout: TimeInterval = 300
    private struct FirstRecapAnswer: Decodable { let job: ServerProcessingWire.FirstRecapJob }

    func firstRecapPilotEnabled() async throws -> Bool {
        struct Answer: Decodable { let enabled: Bool }
        do {
            let reply: Answer = try decode(await send(Self.firstRecapsPath + "/pilot", timeout: 5))
            return reply.enabled
        } catch ServerProcessingError.answer(let status, _) where status == 404 {
            // An older server gives no pilot permission.
            return false
        }
    }

    func submitFirstRecap(_ id: UUID, reference: ServerFirstRecapReference) async throws -> ServerProcessingWire.FirstRecapJob {
        let reply: FirstRecapAnswer = try decode(await send(firstRecapPath(id), method: "PUT", body: try JSONEncoder().encode(reference)))
        return reply.job
    }

    func lookupFirstRecap(_ id: UUID) async throws -> ServerProcessingWire.FirstRecapJob? {
        do {
            let reply: FirstRecapAnswer = try decode(await send(firstRecapPath(id)))
            return reply.job
        } catch ServerProcessingError.answer(let status, _) where status == 404 { return nil }
    }

    func putFirstRecapRequest(_ id: UUID, part: Int, envelope: Data) async throws {
        // A part with photos is megabytes; the server reads it for as long as it keeps arriving (15 min at most).
        _ = try await send(firstRecapPath(id) + "/requests/\(part)", method: "PUT",
                           body: envelope, contentType: "application/octet-stream", timeout: Self.firstRecapPartTimeout)
    }

    func completeFirstRecapUpload(_ id: UUID, parts: Int) async throws {
        struct Body: Encodable { let parts: Int }
        _ = try await send(firstRecapPath(id) + "/requests/complete", method: "POST", body: try JSONEncoder().encode(Body(parts: parts)))
    }

    func approveFirstRecapAccount(_ id: UUID, approval: ServerProcessingWire.FirstRecapJob.Approval) async throws {
        _ = try await send(firstRecapPath(id) + "/accounts/approve", method: "POST", body: try JSONEncoder().encode(approval))
    }

    func firstRecapJobs(after cursor: Int64, limit: Int) async throws -> ServerProcessingWire.FirstRecapPage {
        let query = [URLQueryItem(name: "after", value: String(cursor)), URLQueryItem(name: "limit", value: String(limit))]
        return try decode(await send(Self.firstRecapsPath, query: query))
    }

    func firstRecapReply(_ id: UUID, part: Int) async throws -> ServerProcessingWire.FirstRecapReply? {
        do {
            return try decode(await send(firstRecapPath(id) + "/result/\(part)"))
        } catch ServerProcessingError.answer(let status, _) where status == 404 { return nil }
    }

    func acknowledgeFirstRecap(_ id: UUID) async throws {
        _ = try await send(firstRecapPath(id) + "/ack", method: "POST")
    }

    func cancelFirstRecap(_ id: UUID) async throws -> ServerProcessingWire.FirstRecapJob {
        let reply: FirstRecapAnswer = try decode(await send(firstRecapPath(id), method: "DELETE"))
        return reply.job
    }

    func firstRecapPurchased(conversation: Int64, library: String?) async throws -> Bool {
        struct Answer: Decodable { let purchased: Bool }
        var query = [URLQueryItem(name: "conversation_id", value: String(conversation))]
        if let library { query.append(URLQueryItem(name: "library_id", value: library)) }
        do {
            let reply: Answer = try decode(await send(Self.firstRecapsPath + "/purchases", query: query, timeout: 10))
            return reply.purchased
        } catch ServerProcessingError.answer(let status, _) where status == 404 || status == 405 {
            // An older server has no proof to give.
            return true
        }
    }

    private func firstRecapPath(_ id: UUID) -> String { Self.firstRecapsPath + "/" + id.uuidString.lowercased() }
}

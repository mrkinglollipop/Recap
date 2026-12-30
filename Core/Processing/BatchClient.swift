import Foundation

/// The batch worker's HTTP seam (P9). Production uses `URLSessionBatchHTTP`; tests a fake that
/// keeps files and batches in memory. Nothing here logs a request, a header or a body.
protocol BatchHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Streams the request body from `fromFile` (the multipart file, section 2 step 2).
    func upload(_ request: URLRequest, fromFile: URL) async throws -> (Data, HTTPURLResponse)
}

/// Foreground, like P6's transport (the design's background session is a recorded gap). Built
/// through `ProviderHTTPSession.make`, which refuses every redirect, from an ephemeral
/// configuration: no cache, no cookies.
final class URLSessionBatchHTTP: BatchHTTP, @unchecked Sendable {
    private let session: URLSession
    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 3600
        session = ProviderHTTPSession.make(configuration: configuration)
    }
    deinit { session.invalidateAndCancel() }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        return (data, http)
    }
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.upload(for: request, fromFile: file)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        return (data, http)
    }
}

/// Every xAI Batch and Files request, based on:
/// docs.x.ai/developers/advanced-api-usage/batch-api, .../rest-api-reference/inference/batches,
/// .../files/managing-files (and .../rest-api-reference/files/upload, .../manage). The key is a
/// parameter, read by the caller into a local; it goes only into `Authorization`. Ids are checked
/// against a fixed character set before they enter a path, so a path never carries anything else.
enum XAIBatchWire {
    static let base = "https://api.x.ai"
    /// R75: the upload file expires 72 h after upload, equal to the cancel cap (API: 3600 to 2592000).
    static let fileExpirySeconds = 259_200
    /// Page sizes: files are capped at 100 a page; batches and results take up to 1000.
    static let filePage = 100, batchPage = 100, resultPage = 100

    struct WireError: Error {}

    private static let idCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
    static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 200 && id.unicodeScalars.allSatisfy { idCharacters.contains($0) } && id != "." && id != ".."
    }

    private static func request(_ method: String, path: String, query: [URLQueryItem] = [], key: String) throws -> URLRequest {
        guard let normalized = try? ProviderKeyValidation.normalized(key), normalized == key else { throw ProviderError.authentication }
        var components = URLComponents(string: base)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw WireError() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
    private static func page(_ limit: Int, _ token: String?) -> [URLQueryItem] {
        [URLQueryItem(name: "limit", value: String(limit))] + (token.map { [URLQueryItem(name: "pagination_token", value: $0)] } ?? [])
    }

    /// `POST /v1/files`, multipart. The body is the file built by `multipart(...)`.
    static func upload(key: String, boundary: String) throws -> URLRequest {
        var request = try request("POST", path: "/v1/files", key: key)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return request
    }
    /// The form: `expires_after` first (the Files page: it must come before `file`, or 400), then
    /// `file`, whose `filename` xAI records and the lost-id recovery lists by (R75).
    static func multipart(boundary: String, filename: String, jsonl: Data) -> Data {
        var data = Data()
        data.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"expires_after\"\r\n\r\n\(fileExpirySeconds)\r\n".utf8))
        data.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: application/jsonl\r\n\r\n".utf8))
        data.append(jsonl)
        data.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return data
    }
    /// `GET /v1/files`, oldest first, paginated by `pagination_token`.
    static func listFiles(key: String, token: String?) throws -> URLRequest {
        try request("GET", path: "/v1/files", query: page(filePage, token) + [URLQueryItem(name: "order", value: "asc"), URLQueryItem(name: "sort_by", value: "created_at")], key: key)
    }
    static func deleteFile(key: String, id: String) throws -> URLRequest {
        guard safeID(id) else { throw WireError() }
        return try request("DELETE", path: "/v1/files/\(id)", key: key)
    }
    /// `POST /v1/batches` with `name` and `input_file_id` (the guide's file route).
    static func createBatch(key: String, name: String, fileID: String) throws -> URLRequest {
        guard safeID(name), safeID(fileID) else { throw WireError() }
        var request = try request("POST", path: "/v1/batches", key: key)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "input_file_id": fileID], options: [.sortedKeys])
        return request
    }
    static func listBatches(key: String, token: String?) throws -> URLRequest {
        try request("GET", path: "/v1/batches", query: page(batchPage, token), key: key)
    }
    static func getBatch(key: String, id: String) throws -> URLRequest {
        guard safeID(id) else { throw WireError() }
        return try request("GET", path: "/v1/batches/\(id)", key: key)
    }
    static func results(key: String, id: String, token: String?) throws -> URLRequest {
        guard safeID(id) else { throw WireError() }
        return try request("GET", path: "/v1/batches/\(id)/results", query: page(resultPage, token), key: key)
    }
    static func cancel(key: String, id: String) throws -> URLRequest {
        guard safeID(id) else { throw WireError() }
        return try request("POST", path: "/v1/batches/\(id):cancel", key: key)
    }

    // MARK: Responses

    /// What the worker keeps of a batch object. `cancelledByXAI` is presence only: the message is
    /// compared, never copied into a string that outlives this parse (R71).
    struct Batch: Equatable {
        let batchID: String
        let name: String?
        let createTime: Int64?
        let expiry: ProviderJSON?
        let numRequests: Int64?
        let numPending: Int64?
        let cancelledByXAI: Bool
    }
    static func json(_ data: Data) -> ProviderJSON? { try? JSONDecoder().decode(ProviderJSON.self, from: data) }
    static func batch(_ object: ProviderJSON) -> Batch? {
        guard let id = object["batch_id"]?.string, safeID(id) else { return nil }
        var cancelled = false
        if case .string(let message)? = object["cancel_by_xai_message"] { cancelled = !message.isEmpty }
        // `expire_time` (REST), else `expires_at` (the guide's spelling, R70).
        let expiry = object["expire_time"].flatMap { $0 == .null ? nil : $0 } ?? object["expires_at"]
        return Batch(batchID: id, name: object["name"]?.string,
                     createTime: object["create_time"].flatMap { BatchExpiry.instant($0) },
                     expiry: expiry, numRequests: object["state"]?["num_requests"]?.integer,
                     numPending: object["state"]?["num_pending"]?.integer, cancelledByXAI: cancelled)
    }
    static func batch(_ data: Data) -> Batch? { json(data).flatMap(batch) }
    /// A page token, or nil on the last page (null or empty).
    static func nextToken(_ root: ProviderJSON) -> String? {
        guard let token = root["pagination_token"]?.string, !token.isEmpty else { return nil }
        return token
    }
    static func batchList(_ data: Data) -> (batches: [Batch], next: String?)? {
        guard let root = json(data), let list = root["batches"]?.array else { return nil }
        return (list.compactMap(batch), nextToken(root))
    }
    static func fileID(_ data: Data) -> String? {
        guard let id = json(data)?["id"]?.string, safeID(id) else { return nil }
        return id
    }
    /// `{data[{id, filename}], pagination_token}`. The REST page also ends when `data` is shorter
    /// than `limit`; the guide says the token is null or empty on the last page. Either ends it.
    static func fileList(_ data: Data) -> (files: [(id: String, filename: String)], next: String?)? {
        guard let root = json(data), let list = root["data"]?.array else { return nil }
        let files = list.compactMap { file -> (String, String)? in
            guard let id = file["id"]?.string, safeID(id), let name = file["filename"]?.string else { return nil }
            return (id, name)
        }
        return (files, list.count < filePage ? nil : nextToken(root))
    }
}

/// R70 and decision 7: expiry and the cancel deadline.
enum BatchExpiry {
    static let defaultLife: Int64 = 86_400_000
    static let cancelMargin: Int64 = 21_600_000
    static let cap: Int64 = 259_200_000

    /// An instant in ms from an RFC 3339 string (fractional seconds allowed), a date-only string
    /// (00:00 UTC that day), or an integer (1e12 or more is milliseconds, less is seconds; the
    /// integer heuristic is Not verified). Anything else is nil.
    static func instant(_ value: ProviderJSON) -> Int64? {
        switch value {
        case .number:
            return value.integer.map(integer)
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber), let number = Int64(trimmed) { return integer(number) }
            for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = options
                if let date = formatter.date(from: trimmed) { return Int64((date.timeIntervalSince1970 * 1000).rounded()) }
            }
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX"); day.timeZone = TimeZone(secondsFromGMT: 0)
            day.calendar = Calendar(identifier: .gregorian); day.dateFormat = "yyyy-MM-dd"; day.isLenient = false
            if trimmed.count == 10, let date = day.date(from: trimmed) { return Int64((date.timeIntervalSince1970 * 1000).rounded()) }
            return nil
        default:
            return nil
        }
    }
    private static func integer(_ number: Int64) -> Int64 { number >= 1_000_000_000_000 ? number : number * 1000 }

    /// The stored `expires_at`: the parsed value, else `created_at` + 24 h.
    static func expiresAt(_ value: ProviderJSON?, createdAt: Int64) -> Int64 {
        value.flatMap(instant) ?? createdAt + defaultLife
    }
    /// The earlier of expiry − 6 h and created + 72 h.
    static func deadline(expiresAt: Int64?, createdAt: Int64) -> Int64 {
        min((expiresAt ?? createdAt + defaultLife) - cancelMargin, createdAt + cap)
    }
}

/// Flow 5 step 4, R69 and R72. One function finds the body by the documented path,
/// `batch_result.response.chat_get_completion`. A body with `output` is a Responses body, one with
/// `choices` a Chat Completions body; a line with no body and a non-empty error string is an
/// error; anything else is unknown. The error string is compared for presence only and never
/// copied into anything that outlives this call (R71, R72).
enum BatchResultParser {
    enum Shape: Equatable { case responses, chat }
    enum Outcome {
        case body(Result<StructuredResult, ProviderFailure>, Shape)
        case error
        case unknown
    }

    /// The line's custom id, `batch_request_id` (REST), else `custom_id`.
    static func customID(_ line: ProviderJSON) -> String? {
        line["batch_request_id"]?.string ?? line["custom_id"]?.string
    }

    static func parse(line: ProviderJSON, model: String, kind: ProcessingRequestKind = .extract) -> Outcome {
        let result = line["batch_result"]
        if let body = result?["response"]?["chat_get_completion"], case .object = body {
            if body["output"] != nil { return .body(responses(body, model: model, kind: kind), .responses) }
            if body["choices"] != nil { return .body(chat(body, model: model), .chat) }
            return .unknown
        }
        for error in [result?["error"], line["error_message"]] {
            if case .string(let text)? = error, !text.isEmpty { return .error }
        }
        return .unknown
    }

    /// Through the live adapter, at the batch price (`batch: true`), as `receive` builds its request.
    private static func responses(_ body: ProviderJSON, model: String, kind: ProcessingRequestKind) -> Result<StructuredResult, ProviderFailure> {
        let request = StructuredRequest(model: model, system: "", input: "", schemaName: ProcessingQueue.schemaName(kind), schema: .object([:]), kind: kind)
        guard let data = try? JSONEncoder().encode(body) else { return .failure(ProviderFailure(error: .malformedResponse, usage: ProviderUsage(), cost: .unknown, responseID: nil)) }
        do { return .success(try XAIProviderAdapter().parse(status: 200, data: data, headers: [:], request: request, batch: true, now: Date())) }
        catch let failure as ProviderFailure { return .failure(failure) }
        catch { return .failure(ProviderFailure(error: .malformedResponse, usage: ProviderUsage(), cost: .unknown, responseID: nil)) }
    }

    /// A Chat Completions body. `completion_tokens` excludes reasoning in this shape (the REST
    /// example: 706 + 22 + 99 reasoning = 827 total), so output is recorded as completion plus
    /// reasoning, the same meaning as a Responses body's `output_tokens`, and priced that way.
    static func chat(_ body: ProviderJSON, model: String) -> Result<StructuredResult, ProviderFailure> {
        let u = body["usage"]
        let completion = u?["completion_tokens"]?.integer, reasoning = u?["completion_tokens_details"]?["reasoning_tokens"]?.integer
        let usage = ProviderUsage(inputTokens: u?["prompt_tokens"]?.integer,
                                  cachedTokens: u?["prompt_tokens_details"]?["cached_tokens"]?.integer,
                                  outputTokens: completion.map { $0 + (reasoning ?? 0) },
                                  reasoningTokens: reasoning)
        let cost = ProviderCostParser.cost(provider: .xai, usage: u, model: model, tokens: usage, batch: true)
        let id = body["id"]?.string
        func failure(_ error: ProviderError) -> Result<StructuredResult, ProviderFailure> {
            .failure(ProviderFailure(error: error, usage: usage, cost: cost, responseID: id))
        }
        guard let choice = body["choices"]?.array?.first else { return failure(.malformedResponse) }
        // R67: `length` is incomplete, keyed off the finish reason only.
        if choice["finish_reason"]?.string == "length" {
            return .success(StructuredResult(json: nil, usage: usage, cost: cost, responseID: id, outcome: .incomplete))
        }
        let refusal = choice["message"]?["refusal"]
        guard choice["finish_reason"]?.string == "stop", refusal == nil || refusal == .null else { return failure(.rejected(status: 200)) }
        guard let text = choice["message"]?["content"]?.string,
              let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) else { return failure(.malformedResponse) }
        switch json {
        case .object, .array: return .success(StructuredResult(json: json, usage: usage, cost: cost, responseID: id, outcome: .completed))
        default: return failure(.malformedResponse)
        }
    }

    /// Each line of a results page with its custom id. The page itself is dropped by the caller
    /// once every line is parsed.
    static func page(_ data: Data) -> (lines: [(customID: String, line: ProviderJSON)], next: String?)? {
        guard let root = XAIBatchWire.json(data), let results = root["results"]?.array else { return nil }
        return (results.compactMap { line in customID(line).map { ($0, line) } }, XAIBatchWire.nextToken(root))
    }
}

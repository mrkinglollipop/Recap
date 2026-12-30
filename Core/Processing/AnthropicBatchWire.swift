import Foundation

/// Claude's Message Batches API (SO-F), documented at platform.claude.com/docs:
/// api/creating-message-batches, retrieving-message-batches, retrieving-message-batch-results,
/// canceling-message-batches and build-with-claude/batch-processing.
/// - `POST /v1/messages/batches` with `{"requests":[{"custom_id","params"}]}`; `custom_id` matches
///   `^[a-zA-Z0-9_-]{1,64}$`. A phone-only batch uses its job keys. Server-capable first
///   recaps use unique member IDs so a lost create can be recovered on a shared account.
/// - `params` is the live Messages body. Batches refuse `stream`, `speed` and `fallbacks`, so the
///   stored body's `fallbacks` is dropped; everything else (system with cache control, effort,
///   the structured-output format with its schema's property order, `max_tokens`) is sent as the live call
///   would send it.
/// - The batch object: `id`, `processing_status` (`in_progress`, `canceling`, `ended`),
///   `request_counts` (`processing`, `succeeded`, `errored`, `canceled`, `expired`), `created_at`,
///   `expires_at` (24 h after creation), `ended_at`, `results_url` (only once ended).
/// - Results: `GET /v1/messages/batches/{id}/results`, JSONL, any order, one
///   `{"custom_id", "result": {"type": succeeded|errored|canceled|expired, ...}}` per line; a
///   succeeded line carries `result.message`, a Messages response.
/// - Cancel: `POST /v1/messages/batches/{id}/cancel`; the batch goes `canceling`, then `ended`.
/// - Price: every batch call is half the live price (`ClaudeAPI.cost(batch: true)`).
/// Lists carry no name and no custom ids, so a lost create is recovered by reading an ended
/// batch's results and matching its custom ids to a submission's members (the worker does that).
enum AnthropicBatchWire {
    static let base = "https://api.anthropic.com/v1/messages/batches"
    private static let recoveryPrefix = "recap-"

    static func newRecoveryID() -> String { recoveryPrefix + UUID().uuidString.lowercased() }
    static func isRecoveryID(_ id: String) -> Bool {
        id.hasPrefix(recoveryPrefix) && UUID(uuidString: String(id.dropFirst(recoveryPrefix.count))) != nil
    }

    /// The account a submission's batch belongs to rides in its name (`<name>.<account>`), so a
    /// relaunch polls with the key that created it.
    static func name(_ base: String, account: String) -> String { base + "." + account }
    static func account(fromName name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), dot < name.index(before: name.endIndex) else { return nil }
        return String(name[name.index(after: dot)...])
    }

    static func request(_ method: String, path: String = "", query: [URLQueryItem] = [], key: String) throws -> URLRequest {
        guard (try? ProviderKeyValidation.normalized(key)) == key else { throw ProviderError.authentication }
        var components = URLComponents(string: base + path)!
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ProviderError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        request.httpMethod = method
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeAPI.version, forHTTPHeaderField: "anthropic-version")
        return request
    }
    private static func path(_ id: String, _ suffix: String = "") throws -> String {
        guard XAIBatchWire.safeID(id) else { throw ProviderError.invalidRequest }
        return "/" + id + suffix
    }
    static func get(key: String, id: String) throws -> URLRequest { try request("GET", path: path(id), key: key) }
    static func results(key: String, id: String) throws -> URLRequest { try request("GET", path: path(id, "/results"), key: key) }
    static func cancel(key: String, id: String) throws -> URLRequest { try request("POST", path: path(id, "/cancel"), key: key) }
    static func list(key: String, after: String?) throws -> URLRequest {
        try request("GET", query: [URLQueryItem(name: "limit", value: "100")] + (after.map { [URLQueryItem(name: "after_id", value: $0)] } ?? []), key: key)
    }

    /// One request per stored line (`ProcessingQueue.batchLine`'s `{"custom_id", ..., "body"}`). The output schema goes
    /// out as the live call sends it (`ClaudeProviderAdapter`): rendered by `ClaudeSchema.bytes`, with its properties in
    /// the contract's required order (evidence before labels), and spliced in through a marker after the sorted-keys
    /// serialization, which would alphabetize them (RQ-1).
    static func create(key: String, lines: [Data]) throws -> URLRequest {
        var body = Data("{\"requests\":[".utf8)
        for (index, data) in lines.enumerated() {
            guard let line = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = line["custom_id"] as? String, id.range(of: "^[a-zA-Z0-9_-]{1,64}$", options: .regularExpression) != nil,
                  var params = line["body"] as? [String: Any] else { throw ProviderError.invalidRequest }
            params.removeValue(forKey: "fallbacks")
            params.removeValue(forKey: "stream")
            // No "/" in the marker: JSONSerialization would escape it.
            let marker = "recap-batch-schema-" + UUID().uuidString
            var schema: Data?
            if var config = params["output_config"] as? [String: Any], var format = config["format"] as? [String: Any],
               let value = format["schema"] as? [String: Any] {
                schema = try ClaudeSchema.bytes(JSONDecoder().decode(ProviderJSON.self, from: JSONSerialization.data(withJSONObject: value)))
                format["schema"] = marker; config["format"] = format; params["output_config"] = config
            }
            var entry = try JSONSerialization.data(withJSONObject: ["custom_id": id, "params": params], options: [.sortedKeys])
            if let schema {
                let needle = Data("\"\(marker)\"".utf8)
                guard let found = entry.range(of: needle),
                      entry.range(of: needle, in: found.upperBound..<entry.endIndex) == nil else { throw ProviderError.invalidRequest }
                entry.replaceSubrange(found, with: schema)
            }
            if index > 0 { body.append(UInt8(ascii: ",")) }
            body.append(entry)
        }
        body.append(Data("]}".utf8))
        var request = try request("POST", key: key)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func ended(_ root: ProviderJSON) -> Bool { root["processing_status"]?.string == "ended" }

    static func batch(_ data: Data) -> XAIBatchWire.Batch? { XAIBatchWire.json(data).flatMap(batch) }
    static func batch(_ root: ProviderJSON) -> XAIBatchWire.Batch? {
        guard let id = root["id"]?.string, XAIBatchWire.safeID(id), let status = root["processing_status"]?.string,
              ["in_progress", "canceling", "ended"].contains(status) else { return nil }
        let counts = root["request_counts"]
        let processing = counts?["processing"]?.integer ?? 0
        let total = ["processing", "succeeded", "errored", "canceled", "expired"].reduce(Int64(0)) { $0 + (counts?[$1]?.integer ?? 0) }
        let ended = status == "ended"
        return .init(batchID: id, name: nil, createTime: root["created_at"].flatMap(BatchExpiry.instant), expiry: root["expires_at"],
                     numRequests: ended ? max(1, total) : total, numPending: ended ? 0 : max(1, processing), cancelledByXAI: false)
    }

    /// `{data[...], has_more, last_id}`.
    static func listPage(_ data: Data) -> (batches: [ProviderJSON], next: String?)? {
        guard let root = XAIBatchWire.json(data), let list = root["data"]?.array else { return nil }
        let next = root["has_more"] == .bool(true) ? root["last_id"]?.string : nil
        return (list, next)
    }

    /// The JSONL results. Canceled and expired lines carry nothing to apply or charge: they are
    /// left out, so the worker settles those members on the live route like any member with no line.
    /// An empty body is an unfinished batch's (no results yet).
    static func page(_ data: Data) -> (lines: [(customID: String, line: ProviderJSON)], next: String?)? {
        var lines: [(String, ProviderJSON)] = []
        for raw in data.split(separator: 0x0A) where !raw.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) {
            guard let line = try? JSONDecoder().decode(ProviderJSON.self, from: Data(raw)), let id = line["custom_id"]?.string else { return nil }
            guard ["succeeded", "errored"].contains(line["result"]?["type"]?.string ?? "") else { continue }
            lines.append((id, line))
        }
        return (lines, nil)
    }

    /// A succeeded line through the live adapter at the batch price; an errored line is an error.
    static func parse(_ line: ProviderJSON, model: String, kind: ProcessingRequestKind, account: String? = nil) -> BatchResultParser.Outcome {
        switch line["result"]?["type"]?.string {
        case "succeeded":
            guard let message = line["result"]?["message"], case .object = message, let data = try? JSONEncoder().encode(message) else { return .unknown }
            let request = StructuredRequest(model: model, system: "", input: "", schemaName: ProcessingQueue.schemaName(kind), schema: .object([:]), kind: kind)
            let headers = account.map { ["X-Recap-Account": $0] } ?? [:]
            do { return .body(.success(try ClaudeProviderAdapter().parse(status: 200, data: data, headers: headers, request: request, batch: true, now: Date())), .responses) }
            catch let failure as ProviderFailure { return .body(.failure(failure), .responses) }
            catch { return .unknown }
        case "errored": return .error
        default: return .unknown
        }
    }
}

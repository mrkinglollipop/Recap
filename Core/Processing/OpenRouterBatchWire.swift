import Foundation

/// OpenRouter Batch API: requests and results are inline.
/// List metadata has no name; a submission prefix in custom_id recovers terminal lost creates.
enum OpenRouterBatchWire {
    static let terminal = ["completed", "failed", "expired", "cancelled"]
    static func request(_ method: String, id: String? = nil, after: String? = nil, key: String) throws -> URLRequest {
        guard (try? ProviderKeyValidation.normalized(key)) == key else { throw ProviderError.authentication }
        if let id, !XAIBatchWire.safeID(id) { throw ProviderError.invalidRequest }
        var url = URLComponents(string: "https://openrouter.ai/api/v1/batches")!
        if let id { url.path += "/" + id }
        if method == "GET", id == nil {
            url.queryItems = [URLQueryItem(name: "limit", value: "100")] + (after.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
        }
        var request = URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
    static func create(key: String, name: String, model: String, lines: [Data]) throws -> URLRequest {
        let requests = try lines.map { data -> ProviderJSON in
            let line = try JSONDecoder().decode(ProviderJSON.self, from: data)
            guard let id = line["custom_id"]?.string, let original = line["body"],
                  let messages = original["messages"]?.array else { throw ProviderError.invalidRequest }
            // The persisted live OpenRouter body remains Chat Completions; batch uses Responses.
            var body: [String: ProviderJSON] = ["input": .array(messages.map { Self.responsesMessage($0) }), "stream": .bool(false)]
            if let schema = original["response_format"]?["json_schema"], case .object(var format) = schema {
                format["type"] = .string("json_schema")
                body["text"] = .object(["format": .object(format)])
            }
            if let cap = original["max_tokens"] { body["max_output_tokens"] = cap }
            if let reasoning = original["reasoning"] { body["reasoning"] = reasoning }
            if let cache = original["session_id"] { body["prompt_cache_key"] = cache }
            return .object(["custom_id": .string(name + ":" + id), "body": .object(body)])
        }
        var request = try request("POST", key: key)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ProviderJSON.object([
            "model": .string(model), "endpoint": .string("/v1/responses"), "requests": .array(requests)]))
        return request
    }
    /// CTXI2: a chat message as Responses input. String content (every request without photos) is
    /// unchanged; a list of parts becomes Responses parts: text to `input_text`, an image to `input_image`.
    static func responsesMessage(_ message: ProviderJSON) -> ProviderJSON {
        guard case .object(var object) = message, let parts = message["content"]?.array else { return message }
        object["content"] = .array(parts.map { part in
            switch part["type"]?.string {
            case "text": return .object(["type": .string("input_text"), "text": part["text"] ?? .string("")])
            case "image_url":
                return .object(["type": .string("input_image"), "image_url": part["image_url"]?["url"] ?? .string(""), "detail": .string("auto")])
            default: return part
            }
        })
        return .object(object)
    }
    static func batch(_ data: Data) -> XAIBatchWire.Batch? {
        guard let root = XAIBatchWire.json(data), let id = root["id"]?.string, XAIBatchWire.safeID(id),
              let status = root["status"]?.string,
              (terminal + ["validating", "in_progress", "finalizing", "cancelling"]).contains(status) else { return nil }
        let total = root["request_counts"]?["total"]?.integer ?? 0
        let completed = root["request_counts"]?["completed"]?.integer ?? 0
        let failed = root["request_counts"]?["failed"]?.integer ?? 0
        return .init(batchID: id, name: name(root), createTime: root["created_at"].flatMap(BatchExpiry.instant),
                     expiry: root["expires_at"], numRequests: terminal.contains(status) ? max(1, total) : total,
                     numPending: terminal.contains(status) ? 0 : max(1, total - completed - failed), cancelledByXAI: false)
    }
    static func name(_ root: ProviderJSON) -> String? {
        guard let results = root["results"]?.array else { return nil }
        for line in results {
            if let id = line["custom_id"]?.string, let separator = id.firstIndex(of: ":") {
                return String(id[..<separator])
            }
        }
        return nil
    }
    static func page(_ data: Data) -> (lines: [(customID: String, line: ProviderJSON)], next: String?)? {
        guard let root = XAIBatchWire.json(data), let status = root["status"]?.string else { return nil }
        guard terminal.contains(status) else { return ([], nil) }
        guard let results = root["results"]?.array else {
            // Failed validation can have no per-request results.
            if status == "completed" { return nil }
            return ([], nil)
        }
        return (results.compactMap { line in
            guard let id = line["custom_id"]?.string,
                  let separator = id.firstIndex(of: ":") else { return nil }
            return (String(id[id.index(after: separator)...]), line)
        }, nil)
    }
    static func parse(_ line: ProviderJSON, model: String, kind: ProcessingRequestKind) -> BatchResultParser.Outcome {
        guard let body = line["response"]?["body"], case .object = body else {
            return line["error"] != nil && line["error"] != .null ? .error : .unknown
        }
        let request = StructuredRequest(model: model, system: "", input: "", schemaName: ProcessingQueue.schemaName(kind), schema: .object([:]), kind: kind)
        do {
            let data = try JSONEncoder().encode(body)
            let status = Int(line["response"]?["status_code"]?.integer ?? 200)
            return .body(.success(try OpenRouterProviderAdapter().parseResponses(status: status, data: data, request: request, batch: true)), .responses)
        } catch let failure as ProviderFailure { return .body(.failure(failure), .responses) }
        catch { return .unknown }
    }
}

/// The worker owns one state machine. This seam selects provider URLs, parsers and capabilities.
/// Requests go inline (in the create body) for OpenRouter and Claude; xAI uploads a file.
struct BatchWire {
    let provider: ProcessingProvider
    var inline: Bool { provider != .xai }
    var claude: Bool { provider == .anthropic }
    /// OpenRouter has no remote cancel.
    var cancels: Bool { provider != .openrouter }
    func get(key: String, id: String) throws -> URLRequest {
        if claude { return try AnthropicBatchWire.get(key: key, id: id) }
        return try inline ? OpenRouterBatchWire.request("GET", id: id, key: key) : XAIBatchWire.getBatch(key: key, id: id)
    }
    func list(key: String, token: String?) throws -> URLRequest {
        if claude { return try AnthropicBatchWire.list(key: key, after: token) }
        return try inline ? OpenRouterBatchWire.request("GET", after: token, key: key) : XAIBatchWire.listBatches(key: key, token: token)
    }
    func cancel(key: String, id: String) throws -> URLRequest {
        try claude ? AnthropicBatchWire.cancel(key: key, id: id) : XAIBatchWire.cancel(key: key, id: id)
    }
    func batch(_ data: Data) -> XAIBatchWire.Batch? {
        if claude { return AnthropicBatchWire.batch(data) }
        return inline ? OpenRouterBatchWire.batch(data) : XAIBatchWire.batch(data)
    }
    func page(_ data: Data) -> (lines: [(customID: String, line: ProviderJSON)], next: String?)? {
        if claude { return AnthropicBatchWire.page(data) }
        return inline ? OpenRouterBatchWire.page(data) : BatchResultParser.page(data)
    }
    func parse(_ line: ProviderJSON, model: String, kind: ProcessingRequestKind) -> BatchResultParser.Outcome {
        if claude { return AnthropicBatchWire.parse(line, model: model, kind: kind) }
        return inline ? OpenRouterBatchWire.parse(line, model: model, kind: kind) : BatchResultParser.parse(line: line, model: model, kind: kind)
    }
}

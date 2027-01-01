import Foundation

/// A model server runtime learned from native metadata in this request only. It is never saved
/// with the selected model, so a restored or moved profile stays untouched until metadata says so.
enum OwnModelRuntime: String, Sendable, Equatable { case ollama }

struct OwnModelDescription: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var context: Int? = nil
    var toolCalls: Bool? = nil
    var runtime: OwnModelRuntime? = nil
    private enum CodingKeys: String, CodingKey { case id, context, toolCalls }
}

struct OwnModelClient: Sendable {
    enum Purpose: Sendable { case check, inference }
    typealias Send = @Sendable (URLRequest, OwnModelEndpoint, Purpose) async throws -> (Int, Data)
    typealias Recheck = @Sendable () throws -> Void
    typealias Transport = @Sendable (URLRequest, OwnModelEndpoint, Purpose, Recheck?) async throws -> (Int, Data)
    private let transport: Transport

    init() {
        self.transport = { request, endpoint, purpose, recheck in
            try await OwnModelHTTP.transmit(request, endpoint, purpose, recheck: recheck)
        }
    }

    init(send: @escaping Send) {
        self.transport = { request, endpoint, purpose, _ in
            try await send(request, endpoint, purpose)
        }
    }

    static func withTransport(_ transport: @escaping Transport) -> OwnModelClient {
        OwnModelClient(transport: transport)
    }

    private init(transport: @escaping Transport) { self.transport = transport }

    private func exchange(_ request: URLRequest, _ endpoint: OwnModelEndpoint, _ purpose: Purpose,
                          recheck: Recheck? = nil) async throws -> (Int, Data) {
        let (status, data) = try await transport(request, endpoint, purpose, recheck)
        if status == 502 || status == 503 { throw OwnModelError.unreachable }
        return (status, data)
    }

    /// Recheck the selected route and privacy at every request, including native metadata,
    /// a synthetic warm-up, and each later turn; the HTTP transport runs the same check again
    /// after a local probe, just before the request is sent.
    func gated(by permitsRequest: @escaping @Sendable () throws -> Bool) -> OwnModelClient {
        let inner = transport
        return OwnModelClient.withTransport { request, endpoint, purpose, recheck in
            let check: Recheck = {
                try Task.checkCancellation()
                guard try permitsRequest() else { throw CancellationError() }
                try recheck?()
            }
            try check()
            return try await inner(request, endpoint, purpose, check)
        }
    }

    func check(_ endpoint: OwnModelEndpoint, key: String?) async throws -> [OwnModelDescription] {
        let request = Self.request(endpoint.url(for: .models), key: key, timeout: 12)
        let (status, data) = try await exchange(request, endpoint, .check)
        if status == 401 || status == 403 { throw OwnModelError.authentication }
        guard status == 200, let list = try? JSONDecoder().decode(ModelList.self, from: data),
              list.object == nil || list.object == "list" else { throw OwnModelError.wrongServer }
        var seen = Set<String>()
        let descriptions = list.data.compactMap { model -> OwnModelDescription? in
            guard !model.id.isEmpty, model.id.utf8.count < 512, seen.insert(model.id).inserted,
                  !model.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return OwnModelDescription(id: model.id, context: Self.validContext(model.contextLength),
                                       toolCalls: model.supportsTools)
        }
        guard !descriptions.isEmpty else { throw OwnModelError.noModels }
        return descriptions
    }

    /// The official OpenAI-compatible `/v1/models` response has no context size. Read native
    /// metadata at the same origin only when it is not a custom proxy path. Use the running
    /// context length, never the theoretical maximum in the model file.
    func metadata(_ model: OwnModelDescription, endpoint: OwnModelEndpoint, key: String?,
                  allowWarmup: Bool = false) async throws -> OwnModelDescription {
        guard endpoint.base.path == "/v1" else { return model }
        var result = model
        result.runtime = nil
        let origin = endpoint.base.deletingLastPathComponent()
        if let lm: LMStudioList = try await optionalMetadata(origin.appending(path: "api/v1/models"), endpoint, key),
           let info = lm.models.first(where: { $0.key == model.id || $0.loadedInstances.contains { $0.id == model.id } }) {
            let running = info.loadedInstances.filter { $0.id == model.id || info.key == model.id }
            result.context = running.compactMap { Self.validContext($0.config.contextLength) }.min() ?? result.context
            result.toolCalls = info.capabilities?.trainedForToolUse ?? result.toolCalls
            if allowWarmup, result.context == nil, running.isEmpty, info.type == "llm" {
                try await warmup(result, endpoint: endpoint, key: key)
                return try await metadata(result, endpoint: endpoint, key: key)
            }
            return result
        }
        if let ps: OllamaList = try await optionalMetadata(origin.appending(path: "api/ps"), endpoint, key) {
            result.runtime = .ollama
            let running = ps.models.filter { $0.name == model.id || $0.model == model.id }
            result.context = running.compactMap { Self.validContext($0.contextLength) }.min() ?? result.context
            if allowWarmup, result.context == nil, running.isEmpty {
                try await warmup(result, endpoint: endpoint, key: key)
                return try await metadata(result, endpoint: endpoint, key: key)
            }
        }
        return result
    }

    @discardableResult
    private func warmup(_ model: OwnModelDescription, endpoint: OwnModelEndpoint, key: String?) async throws -> ChatChoice {
        try Task.checkCancellation()
        // On-demand engines report their effective context only when loaded. This request
        // may load the chosen model after the user activates it; it contains no library text.
        return try await chat(endpoint, key: key, body: [
            "model": model.id, "stream": false, "max_tokens": 1,
            "messages": [["role": "user", "content": "OK"]]
        ], runtime: model.runtime)
    }

    private func optionalMetadata<T: Decodable>(_ url: URL, _ endpoint: OwnModelEndpoint, _ key: String?) async throws -> T? {
        do {
            let (status, data) = try await exchange(Self.request(url, key: key, timeout: 4), endpoint, .check)
            let decoder = JSONDecoder()
            if T.self == LMStudioList.self { decoder.keyDecodingStrategy = .convertFromSnakeCase }
            return status == 200 ? try? decoder.decode(T.self, from: data) : nil
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as OwnModelError where [.unreachable, .localNetworkDenied, .secureConnection, .publicHTTP].contains(error) {
            throw error
        } catch {
            return nil
        }
    }

    /// The same system, user text and schema as the normal recap prompt, with the schema expressed
    /// as a text instruction. Compatibility does not depend on structured-output or tool support.
    /// The caller must still run Recap's usual schema and transcript validation before applying it.
    func recap(_ endpoint: OwnModelEndpoint, key: String?, model: String, context: Int?, system: String,
               input: String, schema: String, outputCap: Int, runtime: OwnModelRuntime? = nil) async throws -> Data {
        let instructions = Self.recapInstructions(system: system, schema: schema)
        let messages = [["role": "system", "content": instructions], ["role": "user", "content": input]]
        let cap = try Self.outputBudget(context: context, requested: outputCap,
                                        inputTokens: Self.tokenEstimate(instructions) + Self.tokenEstimate(input))
        let body: [String: Any] = ["model": model, "messages": messages, "max_tokens": cap, "stream": false]
        let reply = try await chat(endpoint, key: key, body: body, runtime: runtime)
        try Self.requireUnclippedPrompt(reply, context: context, outputCap: cap)
        let visible = (reply.message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if visible.isEmpty, reply.message.hasReasoning, ["length", "stop"].contains(reply.finishReason ?? "") {
            // Ollama thinking models count reasoning against the output limit. Doubling the cap
            // would only buy more thinking, so report this distinctly and fail the job for good.
            throw OwnModelError.thinkingOnly
        }
        if reply.finishReason == "length" { throw OwnModelError.outputLimit }
        guard reply.finishReason == "stop", let content = reply.message.content else { throw OwnModelError.invalidReply }
        return try Self.recapObject(content)
    }

    static func recapInstructions(system: String, schema: String) -> String {
        system + "\n\nReturn one JSON object only, with no commentary. Follow this JSON schema:\n" + schema
    }

    static let defaultContext = 4096
    static let framingReserve = 256

    /// A conservative estimate, not a tokenizer. Treat every high byte as one token so that
    /// languages without word spaces and emoji aren't budgeted like English prose.
    static func tokenEstimate(_ text: String) -> Int {
        let high = text.utf8.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
        return (text.utf8.count - high + 2) / 3 + high
    }

    static func outputBudget(context: Int?, requested: Int, inputTokens: Int) throws -> Int {
        let window = validContext(context) ?? defaultContext
        let cap = min(requested, window / 3)
        guard cap > 0, inputTokens <= window - cap - framingReserve else { throw OwnModelError.contextLimit }
        return cap
    }

    /// Some engines trim a prompt to the configured window and still say "stop".
    /// Refuse a reply when their token count shows the input consumed the answer's space.
    static func requireUnclippedPrompt(_ reply: ChatChoice, context: Int?, outputCap: Int) throws {
        guard let context = validContext(context), let prompt = reply.promptTokens else { return }
        if prompt > context - outputCap { throw OwnModelError.contextLimit }
    }

    static func recapObject(_ content: String) throws -> Data {
        var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let newline = text.firstIndex(of: "\n"), text.hasSuffix("```"),
           ["```", "```json"].contains(String(text[..<newline]).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)) {
            text = String(text[text.index(after: newline)...].dropLast(3))
        }
        let data = Data(text.utf8)
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw OwnModelError.invalidReply }
        return data
    }

    func chat(_ endpoint: OwnModelEndpoint, key: String?, body: [String: Any],
              runtime: OwnModelRuntime? = nil) async throws -> ChatChoice {
        try Task.checkCancellation()
        var request = Self.request(endpoint.url(for: .chat), key: key, timeout: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = body
        if runtime == .ollama {
            // Ollama 0.40.26 accepts this on the OpenAI-compatible endpoint to turn thinking off.
            body["reasoning_effort"] = "none"
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: body) else { throw OwnModelError.invalidReply }
        request.httpBody = encoded
        let (status, data) = try await exchange(request, endpoint, .inference)
        guard status == 200 else { throw Self.rejection(status, data: data, tools: body["tools"] != nil) }
        guard let reply = try? JSONDecoder().decode(ChatCompletion.self, from: data),
              var choice = reply.choices.first else { throw OwnModelError.invalidReply }
        choice.promptTokens = reply.usage?.promptTokens
        return choice
    }

    private static func rejection(_ status: Int, data: Data, tools: Bool) -> OwnModelError {
        if status == 401 || status == 403 { return .authentication }
        if [408, 502, 503, 504].contains(status) { return .unreachable }
        if status == 413 { return .contextLimit }
        // Inspect but never retain or display upstream text, which can include the prompt.
        if [400, 422, 500].contains(status),
           let error = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let child = error["error"] as? [String: Any]
            let message = (child?["message"] as? String ?? error["error"] as? String ?? "").lowercased()
            if child?["code"] as? String == "context_length_exceeded"
                || message.contains("context length") || message.contains("context window") { return .contextLimit }
            if tools && message.contains("tool")
                && (message.contains("not support") || message.contains("unsupported")) { return .doesNotUseTools }
        }
        return .unavailable
    }

    private static func request(_ url: URL, key: String?, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private static func validContext(_ length: Int?) -> Int? {
        length.flatMap { (512...2_000_000).contains($0) ? $0 : nil }
    }

    private struct ModelList: Decodable {
        let object: String?
        let data: [Entry]
        struct Entry: Decodable {
            let id: String
            let contextLength: Int?
            let supportsTools: Bool?
            enum CodingKeys: String, CodingKey {
                case id
                case contextLength = "context_length"
                case supportsTools = "supports_tools"
            }
        }
    }
    private struct LMStudioList: Decodable {
        let models: [Entry]
        struct Entry: Decodable {
            let key: String
            let type: String?
            let loadedInstances: [Instance]
            let capabilities: Capabilities?
            struct Instance: Decodable {
                let id: String
                let config: Config
                struct Config: Decodable { let contextLength: Int? }
            }
            struct Capabilities: Decodable { let trainedForToolUse: Bool? }
        }
    }
    private struct OllamaList: Decodable {
        let models: [Entry]
        struct Entry: Decodable {
            let name: String?
            let model: String?
            let contextLength: Int?
            enum CodingKeys: String, CodingKey { case name, model; case contextLength = "context_length" }
        }
    }
    private struct ChatCompletion: Decodable {
        let choices: [ChatChoice]
        let usage: Usage?
        struct Usage: Decodable {
            let promptTokens: Int?
            enum CodingKeys: String, CodingKey { case promptTokens = "prompt_tokens" }
        }
    }
    struct ChatChoice: Decodable {
        let finishReason: String?
        let message: Message
        var promptTokens: Int? = nil
        enum CodingKeys: String, CodingKey { case message; case finishReason = "finish_reason" }
        struct Message: Decodable {
            let content: String?
            let toolCalls: [ToolCall]?
            let reasoning: String?
            let reasoningContent: String?
            enum CodingKeys: String, CodingKey {
                case content
                case toolCalls = "tool_calls"
                case reasoning
                case reasoningContent = "reasoning_content"
            }
            var hasReasoning: Bool {
                [reasoning, reasoningContent].contains { value in
                    guard let value else { return false }
                    return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
            }
        }
        struct ToolCall: Codable, Equatable {
            let id: String
            let type: String
            let function: Function
            struct Function: Codable, Equatable {
                let name: String
                let arguments: String
            }
        }
    }
}
extension OwnModelClient {
    /// An OpenAI-style model listing doesn't prove tool calls work. Test the configured model
    /// with a made-up request before any real question is sent, unless metadata already rules it out.
    func checkTools(_ endpoint: OwnModelEndpoint, key: String?, model: OwnModelDescription) async throws {
        guard model.toolCalls != false else { throw OwnModelError.doesNotUseTools }
        let tool: [String: Any] = [
            "type": "function", "function": [
                "name": "recap_tool_check",
                "description": "A setup check. It takes no arguments and makes no changes.",
                "parameters": ["type": "object", "properties": [String: String](), "additionalProperties": false]
            ]
        ]
        let response = try await chat(endpoint, key: key, body: [
            "model": model.id, "stream": false, "max_tokens": 256, "tools": [tool], "tool_choice": "auto",
            "messages": [["role": "user", "content": "Call recap_tool_check exactly once. Do not reply in text."]]
        ], runtime: model.runtime)
        guard let calls = response.message.toolCalls, calls.count == 1, let call = calls.first,
              call.type == "function", !call.id.isEmpty, call.function.name == "recap_tool_check",
              let object = (try? JSONSerialization.jsonObject(with: Data(call.function.arguments.utf8))) as? [String: Any],
              object.isEmpty else { throw OwnModelError.doesNotUseTools }
    }
}
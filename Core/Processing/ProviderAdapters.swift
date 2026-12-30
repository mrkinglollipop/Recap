import Foundation

struct XAIProviderAdapter: ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest {
        guard [.low, .medium, .high, .xhigh].contains(request.effectiveEffort) else { throw ProviderError.invalidRequest }
        let slot = try ProviderWire.schemaSlot(request)
        let body: [String: Any] = [
            "model": request.model, "instructions": request.system,
            "input": [["role": "user", "content": PhotoAttachments.content(.responses, photos: request.photos, input: request.input)]],
            "text": ["format": ["type": "json_schema", "name": request.schemaName, "strict": true, "schema": slot.value]],
            "store": false, "stream": false, "reasoning": ["effort": request.effectiveEffort.rawValue],
            "max_output_tokens": request.effectiveOutputCap, "prompt_cache_key": request.cacheKey
        ]
        return try ProviderWire.request(url: "https://api.x.ai/v1/responses", body: body, slot: slot, key: key, input: request)
    }
    func parse(status: Int, data: Data, headers: [String: String] = [:], request: StructuredRequest, batch: Bool = false, now: Date = Date()) throws -> StructuredResult {
        let root = try ProviderWire.root(data), metadata = ProviderWire.metadata(root, provider: .xai, request: request, batch: batch)
        if let error = ProviderErrorMapper.map(status: status, root: root, provider: .xai, headers: headers, now: now) { throw metadata.failure(error) }
        if root["status"]?.string == "incomplete" {
            return metadata.result(json: nil, outcome: .incomplete)
        }
        guard root["status"]?.string == "completed" else { throw metadata.failure(.malformedResponse) }
        let messages = (root["output"]?.array ?? []).filter { $0["type"]?.string == "message" && $0["role"]?.string == "assistant" }
        let parts = messages.flatMap { $0["content"]?.array ?? [] }
        guard !parts.contains(where: { $0["type"]?.string == "refusal" }) else { throw metadata.failure(.rejected(status: status)) }
        let text = parts.filter { $0["type"]?.string == "output_text" }.compactMap { $0["text"]?.string }.joined()
        guard let json = ProviderWire.structuredJSON(text) else { throw metadata.failure(.malformedResponse) }
        return metadata.result(json: json, outcome: .completed)
    }
}

struct OpenRouterProviderAdapter: ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest {
        let (outputCap, overflow) = request.effectiveOutputCap.multipliedReportingOverflow(by: 2)
        guard !overflow else { throw ProviderError.invalidRequest }
        let slot = try ProviderWire.schemaSlot(request)
        // CTXI2: with photos, image blocks then the text; without, the same string as before.
        let messages: [[String: Any]] = [["role": "system", "content": request.system],
                                         ["role": "user", "content": PhotoAttachments.content(.chat, photos: request.photos, input: request.input)]]
        var body: [String: Any] = [
            "model": request.model,
            "messages": messages,
            "response_format": ["type": "json_schema", "json_schema": ["name": request.schemaName, "strict": true, "schema": slot.value]],
            "provider": ["require_parameters": true, "data_collection": "deny"], "stream": false,
            "max_tokens": outputCap, "session_id": request.cacheKey
        ]
        let builtIn = ProviderModel.builtInSnapshot(for: request.model)
        let capabilities = request.supportedParameters.isEmpty ? builtIn?.supportedParameters ?? [] : request.supportedParameters
        let metadata = request.reasoning ?? builtIn?.reasoning
        if capabilities.contains("reasoning"), let metadata,
           let effort = ProviderReasoning(supportedEfforts: metadata.supportedEfforts,
                                          mandatory: metadata.mandatory || builtIn?.reasoning?.mandatory == true).effort(for: request.effectiveEffort) {
            body["reasoning"] = ["effort": effort.rawValue]
        }
        return try ProviderWire.request(url: "https://openrouter.ai/api/v1/chat/completions", body: body, slot: slot, key: key, input: request)
    }
    func parseResponses(status: Int, data: Data, request: StructuredRequest, batch: Bool) throws -> StructuredResult {
        let root = try ProviderWire.root(data)
        let metadata = ProviderWire.metadata(root, provider: .openrouter, request: request, batch: batch, responses: true)
        if let error = ProviderErrorMapper.map(status: status, root: root, provider: .openrouter, headers: [:], now: Date()) { throw metadata.failure(error) }
        if root["status"]?.string == "incomplete" { return metadata.result(json: nil, outcome: .incomplete) }
        guard root["status"]?.string == "completed" else { throw metadata.failure(.malformedResponse) }
        let parts = (root["output"]?.array ?? []).filter { $0["type"]?.string == "message" && $0["role"]?.string == "assistant" }.flatMap { $0["content"]?.array ?? [] }
        guard !parts.contains(where: { $0["type"]?.string == "refusal" }) else { throw metadata.failure(.rejected(status: status)) }
        let text = parts.filter { $0["type"]?.string == "output_text" }.compactMap { $0["text"]?.string }.joined()
        guard let json = ProviderWire.structuredJSON(text) else { throw metadata.failure(.malformedResponse) }
        return metadata.result(json: json, outcome: .completed)
    }

    func parse(status: Int, data: Data, headers: [String: String] = [:], request: StructuredRequest, batch: Bool = false, now: Date = Date()) throws -> StructuredResult {
        let root = try ProviderWire.root(data), metadata = ProviderWire.metadata(root, provider: .openrouter, request: request, batch: false)
        if let error = ProviderErrorMapper.map(status: status, root: root, provider: .openrouter, headers: headers, now: now) { throw metadata.failure(error) }
        guard let choice = root["choices"]?.array?.first else { throw metadata.failure(.malformedResponse) }
        if choice["finish_reason"]?.string == "length" { return metadata.result(json: nil, outcome: .incomplete) }
        guard choice["finish_reason"]?.string == "stop", choice["message"]?["refusal"]?.string == nil else { throw metadata.failure(.rejected(status: status)) }
        guard let text = choice["message"]?["content"]?.string, let json = ProviderWire.structuredJSON(text) else { throw metadata.failure(.malformedResponse) }
        return metadata.result(json: json, outcome: .completed)
    }
}

enum ProviderErrorMapper {
    static func map(status: Int, root: ProviderJSON, provider: ProcessingProvider, headers: [String: String], now: Date) -> ProviderError? {
        let rootError = root["error"]
        let envelope = (rootError == nil || rootError == .null) ? root["choices"]?.array?.first?["error"] : rootError
        let hasError = envelope != nil && envelope != .null
        guard !(200..<300).contains(status) || hasError else { return nil }
        // An actual non-2xx status wins over a contradictory body. On 200 use the embedded code.
        if (200..<300).contains(status),
           let code = envelope?["code"]?.string, ["server_error", "rate_limit_exceeded"].contains(code) {
            return .retry(after: retryAfter(headers, now: now))
        }
        let embedded = envelope?["code"]?.integer.flatMap(Int.init(exactly:))
        let code = (200..<300).contains(status) ? (embedded ?? 0) : status
        switch code {
        case 401: return .authentication
        case 403:
            if provider == .openrouter, let source = envelope?["metadata"]?["limit_source"]?.string,
               ["openrouter_guardrail_budget", "openrouter_workspace_budget", "openrouter_key_limit"].contains(source) { return .credits }
            return .authentication
        case 402:
            if provider == .openrouter,
               envelope?["metadata"]?["limit_source"]?.string == "openrouter_in_flight_budget",
               let delay = retryAfter(headers, now: now) { return .retry(after: delay) }
            return .credits
        case 400, 404: return provider == .openrouter ? .modelUnavailable : .rejected(status: code)
        case 503 where provider == .openrouter && status == 503: return .routingUnavailable(after: retryAfter(headers, now: now))
        case 408, 429, 500...599: return .retry(after: retryAfter(headers, now: now))
        default: return .rejected(status: code)
        }
    }
    static func retryAfter(_ headers: [String: String], now: Date) -> TimeInterval? {
        guard let text = headers.first(where: { $0.key.lowercased() == "retry-after" })?.value.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let seconds = TimeInterval(text), seconds.isFinite, seconds >= 0 { return min(seconds, 6 * 60 * 60) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: text).map { min(6 * 60 * 60, max(0, $0.timeIntervalSince(now))) }
    }
}

private enum ProviderWire {
    struct Metadata {
        let usage: ProviderUsage
        let cost: ProviderCost
        let id: String?
        func result(json: ProviderJSON?, outcome: StructuredResult.Outcome) -> StructuredResult {
            StructuredResult(json: json, usage: usage, cost: cost, responseID: id, outcome: outcome)
        }
        func failure(_ error: ProviderError) -> ProviderFailure { ProviderFailure(error: error, usage: usage, cost: cost, responseID: id) }
    }
    static func metadata(_ root: ProviderJSON, provider: ProcessingProvider, request: StructuredRequest, batch: Bool, responses: Bool = false) -> Metadata {
        let u = root["usage"], xai = provider == .xai || responses
        let usage = ProviderUsage(inputTokens: u?[xai ? "input_tokens" : "prompt_tokens"]?.integer,
                                  cachedTokens: u?[xai ? "input_tokens_details" : "prompt_tokens_details"]?["cached_tokens"]?.integer,
                                  outputTokens: u?[xai ? "output_tokens" : "completion_tokens"]?.integer,
                                  reasoningTokens: u?[xai ? "output_tokens_details" : "completion_tokens_details"]?["reasoning_tokens"]?.integer)
        return Metadata(usage: usage, cost: ProviderCostParser.cost(provider: provider, usage: u, model: request.model, tokens: usage, batch: batch), id: root["id"]?.string)
    }
    static func root(_ data: Data) throws -> ProviderJSON {
        // Invalid error pages must still map from HTTP status; an empty object allows that.
        (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
    }
    static func structuredJSON(_ text: String) -> ProviderJSON? {
        guard let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) else { return nil }
        switch json { case .object, .array: return json; default: return nil }
    }
    static func foundation(_ json: ProviderJSON) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(json), options: [.fragmentsAllowed]) }

    /// What goes in the body where the schema belongs. With `schemaText` it is a unique marker
    /// that `request` replaces with the text's own bytes after serializing, so the schema keeps
    /// its written key order while every other key stays sorted and deterministic.
    struct SchemaSlot {
        let value: Any
        let splice: (marker: String, text: String)?
    }
    static func schemaSlot(_ request: StructuredRequest) throws -> SchemaSlot {
        guard let text = request.schemaText else { return SchemaSlot(value: try foundation(request.schema), splice: nil) }
        // One source of truth: the text must mean exactly what `schema` means.
        guard let parsed = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)),
              case .object = parsed, parsed == request.schema else { throw ProviderError.invalidRequest }
        // No "/" in the marker: JSONSerialization would escape it.
        let marker = "recap-schema-" + UUID().uuidString
        return SchemaSlot(value: marker, splice: (marker, text))
    }
    static func request(url: String, body: [String: Any], slot: SchemaSlot, key: String, input: StructuredRequest) throws -> URLRequest {
        guard let normalized = try? ProviderKeyValidation.normalized(key), normalized == key, !input.model.isEmpty, input.effectiveOutputCap > 0,
              case .object = input.schema else { throw ProviderError.invalidRequest }
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        var data: Data
        do { data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) }
        catch { throw ProviderError.invalidRequest }
        if let splice = slot.splice {
            let needle = Data("\"\(splice.marker)\"".utf8)
            guard let found = data.range(of: needle),
                  data.range(of: needle, in: found.upperBound..<data.endIndex) == nil else { throw ProviderError.invalidRequest }
            data.replaceSubrange(found, with: Data(splice.text.utf8))
        }
        request.httpBody = data
        return request
    }
}

/// P6 ProcessingTransport must record the paid routingUnavailable attempt and persist the
/// two-retry cap per job across restart before calling decision. Retry with the same
/// privacy-constrained adapter; after two retries, GET endpointRequest using ProviderHTTPSession
/// and the normal permission/cancellation gate, then call pauseReason(status:data:).
/// A 404 pauses modelUnavailable. A successful probe with no endpoints pauses modelUnavailable;
/// one with endpoints pauses dataCollectionDenied. Persist either model pause before inference.
/// Other non-2xx statuses, transport failures (nil status), and malformed successful bodies
/// require re-probing later and must never trigger an inference resend. P6 owns that scheduling.
enum OpenRouterRoutingDecision: Equatable { case retry(after: TimeInterval?), probeEndpoints }
enum OpenRouterProbeOutcome: Equatable { case pause(ProviderError), reprobeLater }
enum OpenRouterRoutingPolicy {
    static func decision(retriesUsed: Int, retryAfter: TimeInterval?) -> OpenRouterRoutingDecision {
        guard retriesUsed < 2 else { return .probeEndpoints }
        let capped = retryAfter.flatMap { $0.isFinite && $0 >= 0 ? min($0, 6 * 60 * 60) : nil }
        return .retry(after: capped)
    }
    static func endpointRequest(model: String, key: String) throws -> URLRequest {
        let segments = model.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-:@/")
        guard segments.count >= 2, segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              model.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let normalized = try? ProviderKeyValidation.normalized(key), normalized == key else { throw ProviderError.invalidRequest }
        var components = URLComponents(string: "https://openrouter.ai")!
        components.path = "/api/v1/models/\(model)/endpoints"
        guard let url = components.url else { throw ProviderError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
    static func pauseReason(status: Int?, data: Data) -> OpenRouterProbeOutcome {
        if status == 404 { return .pause(.modelUnavailable) }
        guard let status, (200..<300).contains(status),
              let reason = try? pauseReason(endpointData: data) else { return .reprobeLater }
        return .pause(reason)
    }
    private static func pauseReason(endpointData: Data) throws -> ProviderError {
        guard let root = try? JSONDecoder().decode(ProviderJSON.self, from: endpointData),
              let endpoints = root["data"]?["endpoints"]?.array else { throw ProviderError.malformedResponse }
        return endpoints.isEmpty ? .modelUnavailable : .dataCollectionDenied
    }
}

// MARK: - Ask, OpenRouter Responses only (R161). Processing above is unchanged.
extension OpenRouterProviderAdapter {
    func request(for input: AskWireRequest, round: ProviderToolRequest, key: String, streaming: Bool = false) throws -> URLRequest {
        guard !input.model.isEmpty, let normalized = try? ProviderKeyValidation.normalized(key), normalized == key,
              input.snapshot?.supportedParameters.contains("tools") != false else { throw ProviderError.invalidRequest }
        let functions: [[String: Any]] = try round.tools.map { tool in
            var entry: [String: Any] = ["type": "function", "name": tool.name, "description": tool.description, "parameters": try ProviderWire.foundation(tool.parameters)]
            // OpenAI's Responses API makes functions strict unless told otherwise, and strict mode
            // refuses optional properties. Recap checks every tool's arguments locally (exact keys and types).
            if input.provider == .openai { entry["strict"] = false }
            return entry
        }
        // xAI and OpenAI (GPT1) take their own hosted web search, only on AskWebSearch's own request
        // (Audit 2 #19); OpenRouter takes its server tools.
        let servers: [[String: Any]] = input.provider == .xai || input.provider == .openai ? (AskServerTools.includesWeb(round.serverTools) ? [["type": "web_search"]] : []) : try round.serverTools.map { ["type": $0.type, "parameters": try ProviderWire.foundation($0.parameters)] }
        let marker = "recap-input-" + UUID().uuidString
        var body: [String: Any] = ["model": input.model, "instructions": input.instructions, "input": marker,
            "tools": functions + servers, "tool_choice": "auto", "store": false, "stream": streaming,
            "prompt_cache_key": input.cacheKey,
            "provider": ["require_parameters": true, "data_collection": "deny"]]
        if input.provider == .xai { body.removeValue(forKey: "provider"); body["reasoning"] = ["effort": input.effort.rawValue] }
        if input.provider == .openai {
            // GPT1: reasoning items come back encrypted (nothing is stored) and are replayed each round.
            guard AIModels.vendor(of: input.model) == .openai else { throw ProviderError.invalidRequest }
            body.removeValue(forKey: "provider")
            body["reasoning"] = ["effort": AIModels.effort(input.effort, for: input.model).rawValue]
            body["include"] = ["reasoning.encrypted_content"]
        }
        let model = input.snapshot ?? ProviderModel.builtInSnapshot(for: input.model)
        if input.provider != .openai, model?.supportedParameters.contains("reasoning") == true,
           let effort = (model?.reasoning ?? ProviderReasoning(supportedEfforts: nil, mandatory: false)).effort(for: input.effort) {
            body["reasoning"] = ["effort": effort.rawValue]
            body["include"] = ["reasoning.encrypted_content"]
        }
        var items = [try JSONSerialization.data(withJSONObject: ["role": "user", "content": input.attachments.isEmpty ? input.input as Any : input.contentParts], options: [.sortedKeys])]
        for turn in round.priorTurns {
            guard turn.rawOutputs.allSatisfy(ProviderRawJSON.isObject) else { throw ProviderError.invalidRequest }
            items += turn.rawOutputs
            for output in turn.outputs {
                items.append(try JSONSerialization.data(withJSONObject: ["type": "function_call_output", "call_id": output.callID, "output": output.output], options: [.sortedKeys]))
            }
        }
        var replay = Data("[".utf8)
        for (index, item) in items.enumerated() { if index > 0 { replay.append(44) }; replay.append(item) }
        replay.append(93)
        var data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        guard let range = data.range(of: Data("\"\(marker)\"".utf8)) else { throw ProviderError.invalidRequest }
        data.replaceSubrange(range, with: replay)
        let url = input.provider == .openai ? OpenAIAPI.endpoint : URL(string: input.provider == .xai ? "https://api.x.ai/v1/responses" : "https://openrouter.ai/api/v1/responses")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization"); request.httpBody = data
        return request
    }
    func parseToolRound(status: Int, data: Data, headers: [String: String] = [:], request: AskWireRequest, now: Date = Date()) throws -> ProviderToolRound {
        let root = try ProviderWire.root(data), u = root["usage"]
        let openAI = request.provider == .openai
        let usage = openAI ? OpenAIAPI.usage(root, headers: headers)
            : ProviderUsage(inputTokens: u?["input_tokens"]?.integer, cachedTokens: u?["input_tokens_details"]?["cached_tokens"]?.integer,
                            outputTokens: u?["output_tokens"]?.integer, reasoningTokens: u?["output_tokens_details"]?["reasoning_tokens"]?.integer)
        var cost: ProviderCost
        if openAI {
            // Hosted web search is billed per call on top of tokens ($10 per 1,000 calls).
            cost = OpenAIAPI.cost(model: root["model"]?.string ?? request.model, usage: usage)
            let searches = (root["output"]?.array ?? []).filter { $0["type"]?.string == "web_search_call" }.count
            if let amount = cost.microUSD { cost = .init(microUSD: amount + Int64(searches) * 10_000, source: .priceTable) }
        } else {
            cost = request.provider == .xai ? ProviderCostParser.cost(provider: .xai, usage: u, model: request.model, tokens: usage, batch: false) : ProviderCostParser.askCost(root: root, model: request.model, tokens: usage, snapshot: request.snapshot)
        }
        func failure(_ error: ProviderError) -> ProviderFailure { .init(error: error, usage: usage, cost: cost, responseID: root["id"]?.string) }
        let mapped = openAI ? OpenAIAPI.error(status: status, root: root, headers: headers) : ProviderErrorMapper.map(status: status, root: root, provider: request.provider, headers: headers, now: now)
        if let error = mapped { throw failure(error) }
        guard ["completed", "incomplete"].contains(root["status"]?.string ?? ""), let output = root["output"]?.array,
              let raw = ProviderRawJSON.arrayElements(data, key: "output"), raw.allSatisfy(ProviderRawJSON.isObject) else { throw failure(.malformedResponse) }
        var calls: [ProviderToolCall] = [], ids = Set<String>(), text = "", annotations: [ProviderToolRound.Annotation] = [], images: [Data] = [], imageTitles: [String] = [], files: [ProviderToolRound.ShellFile] = []
        func collectFiles(_ value: ProviderJSON, container: String?) {
            if let listed = value["files"]?.array {
                for file in listed {
                    if let path = file["path"]?.string ?? file["filename"]?.string ?? file.string,
                       let cid = file["container_id"]?.string ?? value["container_id"]?.string ?? container {
                        files.append(.init(containerID: cid, path: path))
                    }
                }
            }
            if case .object(let object) = value {
                for (key, child) in object where key != "files" { collectFiles(child, container: value["container_id"]?.string ?? container) }
            } else if let values = value.array { for child in values { collectFiles(child, container: container) } }
            else if let string = value.string, let embedded = try? JSONDecoder().decode(ProviderJSON.self, from: Data(string.utf8)), embedded.string == nil { collectFiles(embedded, container: container) }
        }
        for item in output {
            switch item["type"]?.string {
            case "function_call":
                guard let id = item["call_id"]?.string, !id.isEmpty, ids.insert(id).inserted,
                      let name = item["name"]?.string, let args = item["arguments"]?.string else { throw failure(.malformedResponse) }
                calls.append(.init(callID: id, name: name, arguments: args))
            case "message":
                for part in item["content"]?.array ?? [] {
                    if part["type"]?.string == "refusal" { throw failure(.rejected(status: status)) }
                    if part["type"]?.string == "output_text", let value = part["text"]?.string {
                        let offset = text.utf16.count; text += value
                        for annotation in part["annotations"]?.array ?? [] where annotation["type"]?.string == "url_citation" {
                            let citation = annotation["url_citation"] ?? annotation
                            if let url = citation["url"]?.string {
                                annotations.append(.init(url: url, title: citation["title"]?.string ?? url,
                                    start: offset + Int(citation["start_index"]?.integer ?? 0), end: offset + Int(citation["end_index"]?.integer ?? 0)))
                            }
                        }
                    }
                }
            case "image_generation_call":
                guard let result = item["result"]?.string, let image = Data(base64Encoded: result) else { throw failure(.malformedResponse) }
                images.append(image); imageTitles.append(item["prompt"]?.string ?? item["revised_prompt"]?.string ?? "Generated image")
            default: break
            }
            collectFiles(item, container: nil)
        }
        return .init(calls: calls, text: text, incomplete: root["status"]?.string == "incomplete", annotations: annotations,
                     images: images, imageTitles: imageTitles, files: files, rawOutputs: raw, usage: usage, cost: cost, responseID: root["id"]?.string)
    }
    func containerFileRequest(_ file: ProviderToolRound.ShellFile, key: String) throws -> URLRequest {
        guard !file.containerID.isEmpty, !file.containerID.contains("/"), file.containerID != ".", file.containerID != ".." else { throw ProviderError.invalidRequest }
        var components = URLComponents(string: "https://openrouter.ai")!
        components.path = "/api/v1/containers/\(file.containerID)/files"
        components.queryItems = [URLQueryItem(name: "path", value: file.path)]
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
}

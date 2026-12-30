import Foundation

/// GEM1: Gemini is available alongside Claude and ChatGPT with a Gemini API key.
/// Public API contract (aistudio.google.com/docs): the OpenAI-compatible Chat Completions endpoint
/// (one fixed URL, the key as a Bearer token, so it never appears in a URL or a log), JSON-schema
/// structured output, `reasoning_effort` low/medium/high, and the models list for the live catalog.
/// This endpoint does not handle questions or related links; see `GeminiNative`.
enum GeminiAPI {
    static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!
    /// The native models list: the compatible list has no display names or supported methods.
    static let modelsEndpoint = "https://generativelanguage.googleapis.com/v1beta/models"
    /// Shown before the first refresh, so Google works as soon as a key is added.
    static let models = ["gemini-4-hydrogen", "gemini-4-carbon", "gemini-4-argon", "gemini-4-neon", "gemini-3.8-flash"]
    static let titles = ["Gemini 4 Hydrogen", "Gemini 4 Carbon", "Gemini 4 Argon", "Gemini 4 Neon", "Gemini 3.8 Flash"]
    /// `reasoning_effort` on the compatible endpoint.
    static let efforts: [ProcessingEffort] = [.low, .medium, .high]
    static let maxOutputTokens = 65_536
    static func title(model: String) -> String { models.firstIndex(of: model).map { titles[$0] } ?? ModelCatalog.title(model, vendor: .google) }

    /// Paid-tier USD per million tokens (input, output, cache read), with the date a listed change
    /// takes effect. Batch is not used for Gemini. A model missing here has no known price.
    struct Rates { let input: Decimal; let output: Decimal; let cached: Decimal }
    static func rates(model: String, at date: Date = Date()) -> Rates? {
        let dec1 = Date(timeIntervalSince1970: 1_796_083_200) // 2026-12-01 00:00 UTC
        let jan1 = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01 00:00 UTC
        func r(_ i: String, _ o: String, _ c: String) -> Rates { .init(input: Decimal(string: i)!, output: Decimal(string: o)!, cached: Decimal(string: c)!) }
        switch canonical(model) {
        case "gemini-4-neon": return r("3", "15", "0.15")
        case "gemini-4-carbon", "gemini-4-argon": return date < dec1 ? r("2", "10", "0.10") : r("4", "20", "0.20")
        case "gemini-4-hydrogen": return r("1.5", "7.5", "0.075")
        case "gemini-3.8-flash", "gemini-3.6-flash": return date < jan1 ? r("0.75", "3.75", "0.075") : r("1.5", "7.5", "0.15")
        case "gemini-3.5-flash-lite": return r("0.30", "2.50", "0.03")
        case "gemini-3.1-flash-lite": return r("0.25", "1.50", "0.025")
        case "gemini-2.5-flash": return r("0.30", "2.50", "0.03")
        case "gemini-2.5-flash-lite": return r("0.10", "0.40", "0.01")
        default: return nil
        }
    }
    /// A response can name "models/gemini-4-hydrogen"; price it as its model.
    static func canonical(_ model: String) -> String { model.hasPrefix("models/") ? String(model.dropFirst(7)) : model }

    /// `prompt_tokens` includes cached tokens, like the common ledger. Thinking is billed as output;
    /// whether the endpoint counts it in `completion_tokens` or only in the total, the difference
    /// between the total and the prompt is what was produced.
    static func usage(_ root: ProviderJSON, headers: [String: String] = [:]) -> ProviderUsage {
        let u = root["usage"]
        let prompt = u?["prompt_tokens"]?.integer, completion = u?["completion_tokens"]?.integer
        var output = completion
        if let total = u?["total_tokens"]?.integer, let prompt, total - prompt > (completion ?? 0) { output = total - prompt }
        return .init(inputTokens: prompt, cachedTokens: u?["prompt_tokens_details"]?["cached_tokens"]?.integer ?? 0,
                     outputTokens: output, reasoningTokens: u?["completion_tokens_details"]?["reasoning_tokens"]?.integer,
                     accountID: headers["X-Recap-Account"], paidProvider: "google", paidModel: root["model"]?.string.map(canonical))
    }
    static func cost(model: String, usage: ProviderUsage, at date: Date = Date()) -> ProviderCost {
        guard let input = usage.inputTokens, let output = usage.outputTokens, let price = Self.rates(model: model, at: date) else { return .unknown }
        let read = usage.cachedTokens ?? 0
        guard read <= input else { return .unknown }
        let value = Decimal(input - read) * price.input + Decimal(read) * price.cached + Decimal(output) * price.output
        return .init(microUSD: ProviderCostParser.roundedMicroUSD(value), source: .priceTable)
    }

    /// Google answers a bad key with 400 INVALID_ARGUMENT ("API key not valid"), not 401, and an
    /// exhausted prepaid balance with 429 RESOURCE_EXHAUSTED naming billing. Errors can come wrapped
    /// in a one-element array.
    static func error(status: Int, root: ProviderJSON, headers: [String: String] = [:]) -> ProviderError? {
        let envelope = root["error"] ?? root.array?.first?["error"]
        let hasError = envelope != nil && envelope != .null
        guard !(200..<300).contains(status) || hasError else { return nil }
        let state = envelope?["status"]?.string ?? ""
        let message = (envelope?["message"]?.string ?? "").lowercased()
        let reasons = (envelope?["details"]?.array ?? []).compactMap { $0["reason"]?.string }
        if reasons.contains("API_KEY_INVALID") || message.contains("api key not valid") || state == "UNAUTHENTICATED" || status == 401 { return .authentication }
        if status == 403 || state == "PERMISSION_DENIED" { return .authentication }
        if status == 402 || message.contains("billing") || message.contains("prepay") || message.contains("credits") { return .credits }
        if status == 404 || state == "NOT_FOUND" { return .rejected(status: 404) }
        return ProviderErrorMapper.map(status: (200..<300).contains(status) ? 500 : status, root: .object([:]), provider: .google, headers: headers, now: Date())
    }

    /// The effort sent to Gemini: the selected level when the model takes it, else the nearest lower one.
    static func effort(_ effort: ProcessingEffort, model: String) -> ProcessingEffort {
        ProviderReasoning(supportedEfforts: AIModels.efforts(model: model), mandatory: true).effort(for: effort) ?? .medium
    }
}

/// Recaps, rollups, topic summaries and templates on Gemini with a strict JSON schema.
struct GoogleProviderAdapter: ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest {
        guard AIModels.vendor(of: request.model) == .google else { throw ProviderError.invalidRequest }
        let (cap, overflow) = request.effectiveOutputCap.multipliedReportingOverflow(by: 2)
        guard !overflow else { throw ProviderError.invalidRequest }
        let schemaMarker = "gem1-schema-" + UUID().uuidString
        let messages: [[String: Any]] = [["role": "system", "content": request.system],
                                         ["role": "user", "content": PhotoAttachments.content(.chat, photos: request.photos, input: request.input)]]
        // `max_tokens` (thinking shares it) is the name `ProcessingQueue.doubledBody` rewrites.
        let body: [String: Any] = ["model": request.model, "messages": messages, "stream": false,
            "response_format": ["type": "json_schema", "json_schema": ["name": request.schemaName, "strict": true, "schema": schemaMarker]],
            "reasoning_effort": GeminiAPI.effort(request.effort ?? .medium, model: request.model).rawValue,
            "max_tokens": min(cap, AIModels.maxOutputTokens(model: request.model))]
        var wire = try ProcessingWire.request(provider: .google, key: key)
        wire.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let schema: Data
        if let text = request.schemaText {
            guard try JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) == request.schema else { throw ProviderError.invalidRequest }
            schema = Data(text.utf8)
        } else { schema = try JSONSerialization.data(withJSONObject: ClaudeAPI.foundation(request.schema), options: [.sortedKeys]) }
        guard var bytes = wire.httpBody, let slot = bytes.range(of: Data("\"\(schemaMarker)\"".utf8)) else { throw ProviderError.invalidRequest }
        bytes.replaceSubrange(slot, with: schema); wire.httpBody = bytes
        return wire
    }

    func parse(status: Int, data: Data, headers: [String: String] = [:], request: StructuredRequest, batch: Bool = false, now: Date = Date()) throws -> StructuredResult {
        let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
        let usage = GeminiAPI.usage(root, headers: headers)
        let cost = GeminiAPI.cost(model: request.model, usage: usage, at: now)
        func failure(_ error: ProviderError) -> ProviderFailure { .init(error: error, usage: usage, cost: cost, responseID: root["id"]?.string) }
        if let error = GeminiAPI.error(status: status, root: root, headers: headers) { throw failure(error) }
        guard let choice = root["choices"]?.array?.first else { throw failure(.malformedResponse) }
        switch choice["finish_reason"]?.string {
        case "length": return .init(json: nil, usage: usage, cost: cost, responseID: root["id"]?.string, outcome: .incomplete, stopReason: "length")
        case "stop": break
        case "content_filter": throw failure(.rejected(status: status))
        default: throw failure(.malformedResponse)
        }
        guard choice["message"]?["refusal"]?.string == nil else { throw failure(.rejected(status: status)) }
        guard let text = choice["message"]?["content"]?.string,
              let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) else { throw failure(.malformedResponse) }
        switch json { case .object, .array: break; default: throw failure(.malformedResponse) }
        return .init(json: json, usage: usage, cost: cost, responseID: root["id"]?.string, outcome: .completed)
    }
}

import Foundation

/// Public API contract: platform.claude.com/docs.
enum ClaudeAPI {
    static let version = "2026-10-21"
    static let fallbackBeta = "server-side-fallback-2026-07-01"
    /// FABLE1: Fable 5.2 is available; Opus 5.5 stays the default.
    /// New models go at the end: `models[0...2]` are referenced by index.
    static let models = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2"]
    static let titles = ["Opus 5.5", "Sonnet 5.5", "Haiku 5.5", "Fable 5.2"]
    static let efforts: [ProcessingEffort] = [.low, .medium, .high, .xhigh, .max]
    /// Messages output limits are model capabilities, not a global Ask setting.
    /// Keep this exhaustive with `models` so adding a lower-cap model cannot silently
    /// inherit the 5.x limit and produce a deterministic 400.
    static let maxOutputTokens = [
        "claude-opus-5-5": 128_000,
        "claude-sonnet-5-5": 128_000,
        "claude-haiku-5-5": 128_000,
        "claude-fable-5-2": 128_000
    ]
    static func title(_ effort: ProcessingEffort) -> String {
        effort == .xhigh ? "Extra High" : effort.rawValue.capitalized
    }
    static func title(model: String) -> String { models.firstIndex(of: model).map { titles[$0] } ?? ModelCatalog.title(model, vendor: .anthropic) }
    /// The same Claude model on OpenRouter (R175): "claude-opus-5-5" is "anthropic/claude-opus-5.5".
    static func openRouterModel(_ model: String) -> String {
        guard models.contains(model) else { return model }
        var parts = model.split(separator: "-").map(String.init)
        guard parts.count >= 2 else { return "anthropic/" + model }
        let minor = parts.removeLast(), major = parts.removeLast()
        return "anthropic/" + (parts + ["\(major).\(minor)"]).joined(separator: "-")
    }
    static var openRouterModels: [String] { models.map(openRouterModel) }
    static func foundation(_ value: ProviderJSON) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed]) }
    static func request(body: [String: Any], key: String) throws -> URLRequest {
        var wire = try ProcessingWire.request(provider: .anthropic, key: key)
        wire.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return wire
    }
    static func base(model: String, system: String, effort: ProcessingEffort, maxTokens: Int) throws -> [String: Any] {
        // LIVE1: any Claude model the catalog offers; an effort it does not take goes to the nearest lower one.
        guard AIModels.vendor(of: model) == .anthropic, effort != .none, maxTokens > 0 else { throw ProviderError.invalidRequest }
        var body: [String: Any] = ["model": model, "max_tokens": min(maxTokens, AIModels.maxOutputTokens(model: model)),
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "output_config": ["effort": AIModels.effort(effort, for: model).rawValue]]
        if model == models[0] { body["fallbacks"] = [["model": "claude-opus-4-8"]] }
        else if model == models[1] { body["fallbacks"] = [["model": "claude-sonnet-5"]] }
        return body
    }
    /// Claude input_tokens excludes cache reads/writes. Store the total in the common ledger.
    static func usage(_ root: ProviderJSON, headers: [String: String] = [:]) -> ProviderUsage {
        let u = root["usage"]
        let read = u?["cache_read_input_tokens"]?.integer ?? 0, write = u?["cache_creation_input_tokens"]?.integer ?? 0
        return .init(inputTokens: u?["input_tokens"]?.integer.map { $0 + read + write }, cachedTokens: read,
                     outputTokens: u?["output_tokens"]?.integer, reasoningTokens: nil, cacheWriteTokens: write,
                     accountID: headers["X-Recap-Account"], paidProvider: "anthropic", paidModel: root["model"]?.string)
    }
    static func cost(model: String, usage: ProviderUsage, batch: Bool = false) -> ProviderCost {
        guard let input = usage.inputTokens, let output = usage.outputTokens else { return .unknown }
        let read = usage.cachedTokens ?? 0, write = usage.cacheWriteTokens ?? 0
        guard read + write <= input else { return .unknown }
        guard let price = Self.rates(model: model, inputTokens: input) else { return .unknown }
        let value = (Decimal(input - read - write) * price.input + Decimal(output) * price.output + Decimal(read) * price.cached + Decimal(write) * price.write) * (batch ? Decimal(string: "0.5")! : 1)
        return .init(microUSD: ProviderCostParser.roundedMicroUSD(value), source: .priceTable)
    }
    /// USD per million tokens: input, output, cache read and 5-minute cache write. Haiku 5.5 doubles past
    /// 100K input tokens. LIVE1: the older models a refresh can list have their published prices too;
    /// a model missing here has no known price.
    struct Rates { let input: Decimal; let output: Decimal; let cached: Decimal; let write: Decimal }
    static func rates(model: String, inputTokens: Int64 = 0) -> Rates? {
        func r(_ i: String, _ o: String, _ c: String, _ w: String) -> Rates {
            .init(input: Decimal(string: i)!, output: Decimal(string: o)!, cached: Decimal(string: c)!, write: Decimal(string: w)!)
        }
        switch model {
        case models[0]: return r("4", "20", "0.20", "5")
        case models[1]: return r("2", "10", "0.10", "2.5")
        case models[2]: return inputTokens > 100_000 ? r("0.5", "2.5", "0.05", "0.625") : r("0.1", "0.5", "0.01", "0.125")
        case models[3]: return r("8", "40", "0.20", "10")
        // The server-side fallbacks `base` names (never picked, but billed when a refusal hands off).
        case "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6", "claude-opus-5": return r("5", "25", "0.50", "6.25")
        case "claude-sonnet-5": return r("2", "10", "0.20", "2.5")
        case "claude-sonnet-4-6": return r("3", "15", "0.30", "3.75")
        case "claude-fable-5-1": return r("10", "50", "0.25", "12.5")
        case "claude-fable-5": return r("10", "50", "1", "12.5")
        default: return nil
        }
    }
    static func error(status: Int, root: ProviderJSON, headers: [String: String] = [:]) -> ProviderError? {
        guard !(200..<300).contains(status) || root["error"] != nil else { return nil }
        let type = root["error"]?["type"]?.string
        // 400 alone is never enough: invalid schemas and model settings must not switch accounts.
        if status == 402 || type == "billing_error" { return .credits }
        return ProviderErrorMapper.map(status: status, root: root, provider: .anthropic, headers: headers, now: Date())
    }
    static func metadata(_ root: ProviderJSON, headers: [String: String], model: String, batch: Bool = false) -> (ProviderUsage, ProviderCost) {
        let usage = usage(root, headers: headers)
        // Iterations can include differently priced fallback models. Do not invent a total.
        if let iterations = root["usage"]?["iterations"]?.array, !iterations.isEmpty {
            var total: Int64 = 0
            var combined = usage
            combined.inputTokens = 0; combined.cachedTokens = 0; combined.cacheWriteTokens = 0; combined.outputTokens = 0
            for item in iterations {
                let wrapped = ProviderJSON.object(["usage": item])
                let tokens = self.usage(wrapped)
                combined.inputTokens! += tokens.inputTokens ?? 0; combined.cachedTokens! += tokens.cachedTokens ?? 0
                combined.cacheWriteTokens! += tokens.cacheWriteTokens ?? 0; combined.outputTokens! += tokens.outputTokens ?? 0
                let cost = cost(model: item["model"]?.string ?? model, usage: tokens, batch: batch)
                guard let amount = cost.microUSD else { return (combined, .unknown) }
                // A pre-output refusal in these categories is not billed (documented fallback contract).
                let hop = (root["content"]?.array ?? []).first { $0["type"]?.string == "fallback" && $0["from"]?["model"]?.string == item["model"]?.string }
                let category = hop?["trigger"]?["category"]?.string
                if (tokens.outputTokens ?? 0) == 0, hop != nil, !["bio", "frontier_llm", "reasoning_extraction"].contains(category ?? "") { continue }
                total += amount
            }
            return (combined, .init(microUSD: total, source: .priceTable))
        }
        if root["stop_reason"]?.string == "refusal", usage.outputTokens == 0,
           !["bio", "frontier_llm", "reasoning_extraction"].contains(root["stop_details"]?["category"]?.string ?? "") {
            return (usage, .init(microUSD: 0, source: .priceTable))
        }
        return (usage, cost(model: root["model"]?.string ?? model, usage: usage, batch: batch))
    }
}

enum ClaudePreferences {
    /// The recaps model (AI › Model).
    static func model(_ defaults: AccountSettings = .standard) -> String {
        defaults.string(forKey: "processing.model.anthropic").flatMap { AIModels.vendor(of: $0, defaults: defaults) == .anthropic ? $0 : nil } ?? ProcessingProvider.anthropic.defaultModel
    }
    /// AI › Advanced › Questions › Model; nil is "Same as Recaps" (R175 decision 1).
    static func askModelChoice(_ defaults: AccountSettings = .standard) -> String? {
        defaults.string(forKey: "ask.model.anthropic").flatMap { AIModels.vendor(of: $0, defaults: defaults) == .anthropic ? $0 : nil }
    }
    static func askModel(_ defaults: AccountSettings = .standard) -> String { askModelChoice(defaults) ?? AIPreferences.inherited(model(defaults)) }
    static func effort(_ defaults: AccountSettings = .standard, ask: Bool) -> ProcessingEffort {
        let saved = defaults.string(forKey: ask ? "ask.effort.anthropic" : "processing.effort.anthropic")
        return saved.flatMap(ProcessingEffort.init(rawValue:)).flatMap { ClaudeAPI.efforts.contains($0) ? $0 : nil } ?? (ask ? .high : .medium)
    }
}

struct ClaudeProviderAdapter: ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest {
        if let text = request.schemaText {
            guard try JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) == request.schema else { throw ProviderError.invalidRequest }
        }
        var body = try ClaudeAPI.base(model: request.model, system: request.system, effort: request.effort ?? .medium, maxTokens: request.effectiveOutputCap * 2)
        let schemaMarker = "cla1-schema-" + UUID().uuidString
        body["output_config"] = ["effort": (request.effort ?? .medium).rawValue,
                                 "format": ["type": "json_schema", "schema": schemaMarker]]
        // CTXI2: with photos, image blocks then the text; without, the same string as before.
        let message: [String: Any] = ["role": "user", "content": PhotoAttachments.content(.anthropic, photos: request.photos, input: request.input)]
        body["messages"] = [message]
        var wire = try ClaudeAPI.request(body: body, key: key)
        let schema = try ClaudeSchema.bytes(request.schema)
        guard var bytes = wire.httpBody, let slot = bytes.range(of: Data("\"\(schemaMarker)\"".utf8)) else { throw ProviderError.invalidRequest }
        bytes.replaceSubrange(slot, with: schema); wire.httpBody = bytes
        return wire
    }
    func parse(status: Int, data: Data, headers: [String: String], request: StructuredRequest, batch: Bool, now: Date) throws -> StructuredResult {
        if headers["X-Recap-Provider"] == "openrouter" {
            var forwarded = request; forwarded.model = headers["X-Recap-Model"] ?? ProcessingProvider.openrouter.defaultModel
            let parsed: StructuredResult
            do { parsed = try OpenRouterProviderAdapter().parse(status: status, data: data, headers: headers, request: forwarded, batch: false, now: now) }
            catch let failure as ProviderFailure {
                var usage = failure.usage; usage.paidProvider = "openrouter"; usage.paidModel = forwarded.model
                throw ProviderFailure(error: failure.error, usage: usage, cost: failure.cost, responseID: failure.responseID)
            }
            var result = parsed
            var usage = result.usage; usage.paidProvider = "openrouter"; usage.paidModel = forwarded.model
            result = .init(json: result.json, usage: usage, cost: result.cost, responseID: result.responseID, outcome: result.outcome, stopReason: result.stopReason)
            return result
        }
        let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
        let (usage, cost) = ClaudeAPI.metadata(root, headers: headers, model: request.model, batch: batch)
        func failure(_ error: ProviderError) -> ProviderFailure { .init(error: error, usage: usage, cost: cost, responseID: root["id"]?.string) }
        if let error = ClaudeAPI.error(status: status, root: root, headers: headers) { throw failure(error) }
        switch root["stop_reason"]?.string {
        case "refusal": throw failure(.rejected(status: 200))
        case "max_tokens", "model_context_window_exceeded":
            return .init(json: nil, usage: usage, cost: cost, responseID: root["id"]?.string,
                         outcome: .incomplete, stopReason: root["stop_reason"]?.string)
        case "end_turn": break
        default: throw failure(.malformedResponse)
        }
        let text = (root["content"]?.array ?? []).filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }.joined()
        guard let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) else { throw failure(.malformedResponse) }
        return .init(json: json, usage: usage, cost: cost, responseID: root["id"]?.string, outcome: .completed)
    }
}

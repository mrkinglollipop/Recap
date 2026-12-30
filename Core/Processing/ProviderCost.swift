import Foundation

enum ProviderCostParser {
    static func cost(provider: ProcessingProvider, usage: ProviderJSON?, model: String, tokens: ProviderUsage, batch: Bool) -> ProviderCost {
        if provider == .anthropic { return ClaudeAPI.cost(model: model, usage: tokens, batch: batch) }
        if provider == .openai { return OpenAIAPI.cost(model: model, usage: tokens, batch: batch) }
        if provider == .google { return GeminiAPI.cost(model: model, usage: tokens) }
        if provider == .openrouter {
            // R79: credits recorded at the assumed 1 credit = 1 USD rate, not a documented FX rate.
            guard let field = usage?["cost"], field != .null else {
                guard batch, model == "x-ai/grok-4.7", let input = tokens.inputTokens, let output = tokens.outputTokens else { return .unknown }
                let cached = tokens.cachedTokens ?? 0
                guard cached <= input else { return .unknown }
                let value = Decimal(input - cached) * Decimal(string: "1.6")! + Decimal(cached) * Decimal(string: "0.4")! + Decimal(output) * Decimal(string: "4.8")!
                guard let micro = roundedMicroUSD(value) else { return .unknown }
                return ProviderCost(microUSD: micro, source: .priceTable)
            }
            guard let value = field.decimal, let result = roundedMicroUSD(value * 1_000_000) else { return .unknown }
            return ProviderCost(microUSD: result, source: .provider)
        }
        if let ticksField = usage?["cost_in_usd_ticks"], ticksField != .null {
            // A null/absent field uses the price table; malformed non-null ticks stay unknown.
            guard let ticks = ticksField.integer else { return .unknown }
            let micro = ticks / 10_000 + (ticks % 10_000 >= 5000 ? 1 : 0)
            return ProviderCost(microUSD: micro, source: .provider)
        }
        guard model == "grok-4.7", let input = tokens.inputTokens, let output = tokens.outputTokens else { return .unknown }
        if let field = usage?["input_tokens_details"]?["cached_tokens"], field != .null, field.integer == nil { return .unknown }
        let cached = tokens.cachedTokens ?? 0
        guard cached <= input else { return .unknown }
        // Output usage already includes reasoning; never add the detail count twice.
        let tier: Decimal = input >= 200_000 ? 2 : 1
        let discount: Decimal = batch ? Decimal(string: "0.8")! : 1
        let value = (Decimal(input - cached) * 2 + Decimal(cached) / 2 + Decimal(output) * 6) * tier * discount
        guard let result = roundedMicroUSD(value) else { return .unknown }
        return ProviderCost(microUSD: result, source: .priceTable)
    }
    static func roundedMicroUSD(_ value: Decimal) -> Int64? {
        guard !value.isNaN, value >= 0 else { return nil }
        var value = value, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        guard rounded <= Decimal(Int64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}

extension ProviderCostParser {
    /// Ask-only fallback. Plain processing's cost behaviour above is unchanged.
    static func askCost(root: ProviderJSON, model: String, tokens: ProviderUsage, snapshot: ProviderModel?) -> ProviderCost {
        let usage = root["usage"]
        if let value = usage?["cost"], value != .null {
            guard let decimal = value.decimal, let micro = roundedMicroUSD(decimal * 1_000_000) else { return .unknown }
            return .init(microUSD: micro, source: .provider)
        }
        guard let input = tokens.inputTokens, let output = tokens.outputTokens else { return .unknown }
        let cached = tokens.cachedTokens ?? 0
        guard cached <= input else { return .unknown }
        var micro: Decimal
        if model == "x-ai/grok-4.7" {
            let tier: Decimal = input >= 200_000 ? 2 : 1
            micro = (Decimal(input - cached) * 2 + Decimal(cached) / 2 + Decimal(output) * 6) * tier
        } else {
            guard let p = snapshot?.price.prompt.flatMap({ Decimal(string: $0) }),
                  let c = snapshot?.price.completion.flatMap({ Decimal(string: $0) }) else { return .unknown }
            let cache = snapshot?.price.cached.flatMap { Decimal(string: $0) } ?? p
            micro = (Decimal(input - cached) * p + Decimal(cached) * cache + Decimal(output) * c) * 1_000_000
        }
        let details = usage?["server_tool_use_details"] ?? root["server_side_tool_usage"]
        // Listed rates in microUSD. Unknown tools with unpriced usage keep the cost unknown.
        let rates: [String: Decimal] = ["web_search": 5000, "x_search": 5000, "x_search_posts": 5000, "x_search_profiles": 10000,
            "code_interpreter": 5000, "code_execution": 5000, "image_generation": 40000, "shell_seconds": 100, "exa": 7000]
        func fee(_ name: String, count: Decimal) -> Decimal? { rates[name.replacingOccurrences(of: "openrouter:", with: "")].map { $0 * count } }
        if case .object(let object)? = details {
            for (name, value) in object {
                if let cost = value["cost"]?.decimal { micro += cost * 1_000_000 }
                else if let count = value.decimal ?? value["count"]?.decimal ?? value["calls"]?.decimal, let amount = fee(name, count: count) { micro += amount }
                else { return .unknown }
            }
        } else if let entries = details?.array {
            for entry in entries {
                if let cost = entry["cost"]?.decimal { micro += cost * 1_000_000 }
                else if let name = entry["name"]?.string ?? entry["type"]?.string,
                        let count = entry["count"]?.decimal ?? entry["calls"]?.decimal, let amount = fee(name, count: count) { micro += amount }
                else { return .unknown }
            }
        }
        guard let result = roundedMicroUSD(micro) else { return .unknown }
        return .init(microUSD: result, source: .priceTable)
    }
}

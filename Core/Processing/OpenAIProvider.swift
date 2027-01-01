import Foundation
import GRDB

/// GPT1: OpenAI (ChatGPT models) beside Claude, with the owner's own API keys.
/// The Responses API supports GPT-6.2 Sol and GPT-6.2 Astra, reasoning efforts low through max (`none` is refused),
/// structured outputs, 128K output tokens, and prompt caching with explicit cache-write usage.
enum OpenAIAPI {
    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    static let models = ["gpt-6.2-sol", "gpt-6.2-astra"]
    static let titles = ["GPT-6.2 Sol", "GPT-6.2 Astra"]
    /// The API's levels for these models. ChatGPT's "Standard" is the API's `medium`.
    static let efforts: [ProcessingEffort] = [.low, .medium, .high, .xhigh, .max]
    static let maxOutputTokens = 128_000
    /// Above this many input tokens a whole request is billed at the long-context rates.
    static let longContext: Int64 = 272_000
    static func title(model: String) -> String { models.firstIndex(of: model).map { titles[$0] } ?? ModelCatalog.title(model, vendor: .openai) }
    /// Standard-tier input and output USD per million tokens of the models with a known price.
    static func rates(model: String) -> (input: Decimal, output: Decimal)? {
        switch canonical(model) {
        case models[0]: return (2, 10)
        case models[1]: return (8, 40)
        default: return nil
        }
    }

    static func request(body: [String: Any], key: String) throws -> URLRequest {
        var wire = try ProcessingWire.request(provider: .openai, key: key)
        wire.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return wire
    }

    /// Responses `input_tokens` already includes cache reads and writes, like the common ledger.
    static func usage(_ root: ProviderJSON, headers: [String: String] = [:]) -> ProviderUsage {
        let u = root["usage"]
        return .init(inputTokens: u?["input_tokens"]?.integer, cachedTokens: u?["input_tokens_details"]?["cached_tokens"]?.integer ?? 0,
                     outputTokens: u?["output_tokens"]?.integer, reasoningTokens: u?["output_tokens_details"]?["reasoning_tokens"]?.integer,
                     cacheWriteTokens: u?["input_tokens_details"]?["cache_write_tokens"]?.integer ?? 0,
                     accountID: headers["X-Recap-Account"], paidProvider: "openai", paidModel: root["model"]?.string)
    }

    /// Standard-tier prices per million tokens: input, cached input (0.05×), 30-minute cache
    /// writes (1.25×) and output. Long requests double input rates and pay 1.5× for output.
    static func cost(model: String, usage: ProviderUsage, batch: Bool = false) -> ProviderCost {
        guard let input = usage.inputTokens, let output = usage.outputTokens else { return .unknown }
        let read = usage.cachedTokens ?? 0, write = usage.cacheWriteTokens ?? 0
        guard read + write <= input else { return .unknown }
        guard let base = rates(model: model)?.input else { return .unknown }
        let long = input > longContext
        let inputRate = base * (long ? 2 : 1), outputRate = base * 5 * (long ? Decimal(string: "1.5")! : 1)
        let value = (Decimal(input - read - write) * inputRate + Decimal(read) * inputRate * Decimal(string: "0.05")!
            + Decimal(write) * inputRate * Decimal(string: "1.25")! + Decimal(output) * outputRate) * (batch ? Decimal(string: "0.5")! : 1)
        return .init(microUSD: ProviderCostParser.roundedMicroUSD(value), source: .priceTable)
    }
    /// A response names a dated snapshot ("gpt-6.2-sol-2026-11-01"); price it as its model.
    static func canonical(_ model: String) -> String { models.first { model == $0 || model.hasPrefix($0 + "-") } ?? model }

    /// Out of credit is a 429 with `insufficient_quota`, not a busy server: it moves to the next account.
    static func error(status: Int, root: ProviderJSON, headers: [String: String] = [:]) -> ProviderError? {
        guard !(200..<300).contains(status) || (root["error"] != nil && root["error"] != .null) else { return nil }
        let code = root["error"]?["code"]?.string ?? root["error"]?["type"]?.string
        if status == 402 || code == "insufficient_quota" || code == "billing_hard_limit_reached" { return .credits }
        return ProviderErrorMapper.map(status: status, root: root, provider: .openai, headers: headers, now: Date())
    }

    static func base(model: String, instructions: String, effort: ProcessingEffort) throws -> [String: Any] {
        // LIVE1: any OpenAI model the catalog offers; an effort it does not take goes to the nearest lower one.
        guard AIModels.vendor(of: model) == .openai, effort != .none else { throw ProviderError.invalidRequest }
        return ["model": model, "instructions": instructions, "store": false,
                "reasoning": ["effort": AIModels.effort(effort, for: model).rawValue], "prompt_cache_key": "recap"]
    }
}

/// Recaps, rollups, topic summaries and templates on the Responses API with a strict JSON schema.
struct OpenAIProviderAdapter: ProviderAdapter {
    func request(for request: StructuredRequest, key: String) throws -> URLRequest {
        let effort = request.effort ?? .medium
        let (cap, overflow) = request.effectiveOutputCap.multipliedReportingOverflow(by: 2)
        guard !overflow else { throw ProviderError.invalidRequest }
        var body = try OpenAIAPI.base(model: request.model, instructions: request.system, effort: effort)
        let schemaMarker = "gpt1-schema-" + UUID().uuidString
        // CTXI2: with photos, image blocks then the text; without, the same string as before.
        let message: [String: Any] = ["role": "user", "content": PhotoAttachments.content(.responses, photos: request.photos, input: request.input)]
        body["input"] = [message]
        body["text"] = ["format": ["type": "json_schema", "name": request.schemaName, "strict": true, "schema": schemaMarker]]
        // Reasoning shares this budget, so leave the same headroom Claude gets.
        body["max_output_tokens"] = min(cap, AIModels.maxOutputTokens(model: request.model))
        body["prompt_cache_key"] = request.cacheKey
        body["stream"] = false
        var wire = try OpenAIAPI.request(body: body, key: key)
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
        let usage = OpenAIAPI.usage(root, headers: headers)
        let cost = OpenAIAPI.cost(model: root["model"]?.string ?? request.model, usage: usage, batch: batch)
        func failure(_ error: ProviderError) -> ProviderFailure { .init(error: error, usage: usage, cost: cost, responseID: root["id"]?.string) }
        if let error = OpenAIAPI.error(status: status, root: root, headers: headers) { throw failure(error) }
        if root["status"]?.string == "incomplete" {
            return .init(json: nil, usage: usage, cost: cost, responseID: root["id"]?.string, outcome: .incomplete,
                         stopReason: root["incomplete_details"]?["reason"]?.string)
        }
        guard root["status"]?.string == "completed" else { throw failure(.malformedResponse) }
        let parts = (root["output"]?.array ?? []).filter { $0["type"]?.string == "message" }.flatMap { $0["content"]?.array ?? [] }
        guard !parts.contains(where: { $0["type"]?.string == "refusal" }) else { throw failure(.rejected(status: status)) }
        let text = parts.filter { $0["type"]?.string == "output_text" }.compactMap { $0["text"]?.string }.joined()
        guard let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)) else { throw failure(.malformedResponse) }
        switch json { case .object, .array: break; default: throw failure(.malformedResponse) }
        return .init(json: json, usage: usage, cost: cost, responseID: root["id"]?.string, outcome: .completed)
    }
}

/// GPT1: which AI vendor and model recaps and questions use. Each use stores one model id from
/// any vendor's catalog; the vendor follows from the id. Nothing saved (every install before GPT1)
/// reads the old Claude choice, so Claude Opus at Medium stays the default.
/// LIVE1: each vendor offers its built-in models plus whatever its models list last returned (`ModelCatalog`);
/// GEM1 adds Google's Gemini.
enum AIModels {
    static let vendors: [ProcessingProvider] = [.anthropic, .openai, .google]
    /// The models shipped with the app, always offered.
    static func builtIn(_ vendor: ProcessingProvider) -> [String] {
        switch vendor {
        case .openai: return OpenAIAPI.models
        case .google: return GeminiAPI.models
        default: return ClaudeAPI.models
        }
    }
    /// Built-in models first, then the ones the last refresh found.
    static func models(_ vendor: ProcessingProvider, defaults: AccountSettings = .standard) -> [String] {
        builtIn(vendor) + ModelCatalog.fetched(vendor, defaults: defaults).map(\.id)
    }
    /// The vendor of a model the app offers now; nil for anything else (an old id, or one a refresh dropped).
    static func vendor(of model: String, defaults: AccountSettings = .standard) -> ProcessingProvider? {
        if ClaudeAPI.models.contains(model) { return .anthropic }
        if OpenAIAPI.models.contains(model) { return .openai }
        if GeminiAPI.models.contains(model) { return .google }
        guard let family = ModelCatalog.family(of: model),
              ModelCatalog.fetched(family, defaults: defaults).contains(where: { $0.id == model }) else { return nil }
        return family
    }
    static func title(model: String) -> String {
        if OwnModelSelection.isModelID(model) { return "Your Own Model" }
        switch vendor(of: model) ?? ModelCatalog.family(of: model) {
        case .openai?: return OpenAIAPI.title(model: model)
        case .google?: return GeminiAPI.title(model: model)
        default: return ClaudeAPI.title(model: model)
        }
    }
    /// The name a sentence uses: "Claude Haiku 5.5", "GPT-6.2 Sol", "Gemini 4 Hydrogen" (their titles already name them).
    static func fullTitle(model: String) -> String {
        if OwnModelSelection.isModelID(model) { return "Your Own Model" }
        switch vendor(of: model) {
        case .anthropic?: return "Claude " + ClaudeAPI.title(model: model)
        case .openai?: return OpenAIAPI.title(model: model)
        case .google?: return GeminiAPI.title(model: model)
        default: return model
        }
    }
    /// Every model the app offers, Claude's first.
    static var all: [String] { vendors.flatMap { models($0) } }
    /// Models that can actually be sent now. A model picker that queues work must not offer a
    /// vendor with no active account/key: that job would remain paused indefinitely.
    static func usable(defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> [String] {
        vendors.filter { AIPreferences.hasAccount($0, defaults, keys) }.flatMap { models($0, defaults: defaults) }
    }
    /// A short menu (the wand's Rewrite With, a routine's Write Recap With) lists the owner's favorites
    /// if they have any, or the built-in models otherwise.
    static func menu(_ candidates: [String], defaults: AccountSettings = .standard) -> [String] {
        let favorites = Set(ModelCatalog.favorites(defaults))
        let picked = candidates.filter { favorites.contains($0) }
        if !picked.isEmpty { return picked }
        let shipped = Set(vendors.flatMap(builtIn))
        return candidates.filter { shipped.contains($0) }
    }
    /// The wand's Rewrite With list puts the Improve With model first, so the default is one tap away.
    /// Then it lists the owner's favorites among `usable`, in their order. With no favorites, it lists only
    /// Improve With. The full list is in Settings › AI, where the owner can choose and star models.
    /// The Improve With model is listed only when it can be sent.
    static func wand(_ usable: [String], improve: String, defaults: AccountSettings = .standard) -> [String] {
        let sendable = Set(usable)
        let favorites = ModelCatalog.favorites(defaults).filter { sendable.contains($0) && $0 != improve }
        return (sendable.contains(improve) ? [improve] : []) + favorites
    }
    static func efforts(_ vendor: ProcessingProvider) -> [ProcessingEffort] {
        switch vendor {
        case .openai: return OpenAIAPI.efforts
        case .google: return GeminiAPI.efforts
        default: return ClaudeAPI.efforts
        }
    }
    /// The levels `model` takes: the built-in models' known levels, a Claude model's own list from
    /// its capabilities, else Low, Medium and High, which every reasoning model takes.
    static func efforts(model: String) -> [ProcessingEffort] {
        let vendor = vendor(of: model) ?? .anthropic
        if builtIn(vendor).contains(model) { return efforts(vendor) }
        let listed = ModelCatalog.model(model)?.efforts ?? []
        return listed.isEmpty ? ModelCatalog.safeEfforts : listed
    }
    /// `effort` when `model` takes it, else the nearest lower level it takes.
    static func effort(_ effort: ProcessingEffort, for model: String) -> ProcessingEffort {
        ProviderReasoning(supportedEfforts: efforts(model: model), mandatory: true).effort(for: effort) ?? .medium
    }
    static func maxOutputTokens(model: String) -> Int {
        if let cap = ClaudeAPI.maxOutputTokens[model] { return cap }
        if OpenAIAPI.models.contains(model) { return OpenAIAPI.maxOutputTokens }
        if GeminiAPI.models.contains(model) { return GeminiAPI.maxOutputTokens }
        return ModelCatalog.model(model)?.maxOutput.flatMap { $0 > 0 ? $0 : nil } ?? 32_000
    }

    // MARK: Prices (LIVE1)

    /// USD per million input and output tokens, when Recap knows them.
    static func price(model: String) -> (input: Decimal, output: Decimal)? {
        switch vendor(of: model) ?? ModelCatalog.family(of: model) {
        case .anthropic?: return ClaudeAPI.rates(model: model).map { ($0.input, $0.output) }
        case .openai?: return OpenAIAPI.rates(model: model)
        case .google?: return GeminiAPI.rates(model: model).map { ($0.input, $0.output) }
        default: return nil
        }
    }
    /// Opus 5.5's rates: the most a step may cost when it follows another choice.
    static let ceiling = (input: Decimal(4), output: Decimal(20))
    /// Known, and no more than Opus for input and output.
    static func withinCeiling(_ model: String) -> Bool {
        guard let price = price(model: model) else { return false }
        return price.input <= ceiling.input && price.output <= ceiling.output
    }
    /// A row's price line: "$4 in · $20 out per million tokens", or "Price not known".
    static func priceLine(model: String) -> String {
        guard let price = Self.price(model: model) else { return "Price not known" }
        func dollars(_ value: Decimal) -> String {
            let number = NSDecimalNumber(decimal: value)
            let formatter = NumberFormatter()
            formatter.numberStyle = .currency; formatter.currencyCode = "USD"; formatter.locale = Locale(identifier: "en_US")
            formatter.minimumFractionDigits = value == value.rounded0 ? 0 : 2; formatter.maximumFractionDigits = 3
            return formatter.string(from: number) ?? "$\(number)"
        }
        return "\(dollars(price.input)) in · \(dollars(price.output)) out per million tokens"
    }
    /// The vendor's name in Settings: "Claude", "ChatGPT" or "Gemini".
    static func name(_ vendor: ProcessingProvider) -> String {
        switch vendor {
        case .openai: return "ChatGPT"
        case .google: return "Gemini"
        default: return "Claude"
        }
    }
}

private extension Decimal {
    var rounded0: Decimal { var value = self, result = Decimal(); NSDecimalRound(&result, &value, 0, .plain); return result }
}

enum AIPreferences {
    static let modelKey = "processing.ai.model"
    static let askModelKey = "ask.ai.model"
    /// Improve With: a saved choice (including from older builds) always wins. With no choice
    /// and no Claude key, follow a usable First Recap model or the sole configured provider.
    /// This is a live default, not a preference write.
    static func model(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> String {
        if let saved = defaults.string(forKey: modelKey) {
            return AIModels.vendor(of: saved) == nil ? ClaudePreferences.model(defaults) : saved
        }
        let claude = ClaudePreferences.model(defaults)
        guard defaults.object(forKey: "processing.model.anthropic") == nil else { return claude }
        let available = [ProcessingProvider.openai, .google].filter {
            ClaudeAccounts(defaults: defaults, keys: keys, vendor: $0).savedKeyAvailable == true
        }
        guard !available.isEmpty, ClaudeAccounts(defaults: defaults, keys: keys).savedKeyAvailable == false else { return claude }
        if let first = firstRecapModelChoice(defaults),
           let vendor = AIModels.vendor(of: first, defaults: defaults), available.contains(vendor) {
            return inherited(first, defaults: defaults)
        }
        return available.count == 1 ? available[0].defaultModel : claude
    }
    static func vendor(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> ProcessingProvider {
        AIModels.vendor(of: model(defaults, keys: keys), defaults: defaults) ?? .anthropic
    }

    // MARK: Fable only where picked

    static let fable = "claude-fable-5-2"
    /// What a step that follows another choice runs on. Fable (about twice Opus) is used only where the owner
    /// picks it directly. A step that follows Improve With or the questions model gets Opus instead.
    /// LIVE1 makes that general, since a live list can offer any model: a followed model that costs more than
    /// Opus, or whose price Recap does not know, is replaced by its vendor's standard model (Opus 5.5,
    /// GPT-6.2 Sol, Gemini 4 Hydrogen), none of which costs more than Opus.
    static func inherited(_ model: String, defaults: AccountSettings = .standard) -> String {
        guard let vendor = AIModels.vendor(of: model, defaults: defaults), !AIModels.withinCeiling(model) else { return model }
        return vendor.defaultModel
    }
    /// What questions run on when they follow another choice. GEM2: every vendor can answer questions
    /// (Gemini through `GeminiAskAdapter`), so a followed model is used as it is.
    static func askable(_ model: String, _ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> String { model }
    /// Once per launch: Claude's own model key, which Claude-only readers still use, can hold an old
    /// Fable pick after Improve With moved to ChatGPT (setModel writes it only for a Claude choice).
    /// It is cleared then, so nothing reads Fable from it.
    static func settleStaleFable(defaults: AccountSettings) {
        let claudeKey = "processing.model.anthropic"
        guard defaults.string(forKey: claudeKey) == fable, let saved = defaults.string(forKey: modelKey),
              AIModels.vendor(of: saved) != nil, saved != fable else { return }
        defaults.removeObject(forKey: claudeKey)
    }

    // MARK: First recap

    /// AI › Recaps › First Recap: the model that writes every conversation's first recap. The recaps
    /// model above (`model`, shown as Improve With) writes Improve, Redo and library-wide Improve.
    static let firstRecapModelKey = "processing.firstRecapModel"
    private static let firstRecapSeedKey = "device.firstRecapSeeded"
    static func firstRecapWasSeeded(_ defaults: AccountSettings) -> Bool {
        defaults.bool(forKey: firstRecapSeedKey) && defaults.string(forKey: firstRecapModelKey) == defaultFirstRecapModel
    }
    static let firstRecapEffortKey = "processing.firstRecapEffort"
    /// The First Recap model for a new install. `settleFirstRecap` saves it once, on a new install only.
    static let defaultFirstRecapModel = "claude-sonnet-5-5"
    /// Saved by `settleFirstRecap` on an install that already had conversations or jobs. Its First Recap
    /// follows Improve With so an upgrade keeps the existing model for both.
    static let firstRecapFollowsImprove = "improve"
    /// The saved First Recap choice, when it is a model the app offers.
    static func firstRecapModelChoice(_ defaults: AccountSettings = .standard) -> String? {
        defaults.string(forKey: firstRecapModelKey).flatMap { AIModels.vendor(of: $0) == nil ? nil : $0 }
    }
    /// Nothing usable saved (before `settleFirstRecap`, or an upgrade) is the improve model.
    static func firstRecapModel(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> String {
        firstRecapModelChoice(defaults) ?? inherited(model(defaults, keys: keys), defaults: defaults)
    }
    static func firstRecapVendor(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> ProcessingProvider {
        AIModels.vendor(of: firstRecapModel(defaults, keys: keys), defaults: defaults) ?? .anthropic
    }
    /// Nothing saved is the improve effort, so an upgrade changes nothing.
    static func firstRecapEffort(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> ProcessingEffort {
        let model = firstRecapModel(defaults, keys: keys), efforts = AIModels.efforts(model: model)
        if let saved = defaults.string(forKey: firstRecapEffortKey).flatMap(ProcessingEffort.init(rawValue:)), efforts.contains(saved) { return saved }
        return AIModels.effort(effort(defaults, ask: false, keys: keys), for: model)
    }
    @discardableResult static func setFirstRecapModel(_ id: String, defaults: AccountSettings = .standard) -> Bool {
        guard AIModels.vendor(of: id) != nil, defaults.set(nil, forKey: firstRecapSeedKey) else { return false }
        return defaults.set(id, forKey: firstRecapModelKey)
    }
    /// Once per install, before its first recap is queued (called where the runtime is made, like
    /// `SpendThreshold.settle`): with no conversation and no job yet it saves `defaultFirstRecapModel`;
    /// otherwise it saves `firstRecapFollowsImprove`, so an upgrade keeps one model for both. A saved
    /// value is never changed, even if the owner later deletes every conversation.
    static func settleFirstRecap(defaults: AccountSettings, existingData: Bool) {
        guard defaults.object(forKey: firstRecapModelKey) == nil else { return }
        if defaults.set(existingData ? firstRecapFollowsImprove : defaultFirstRecapModel, forKey: firstRecapModelKey, onlyIfMissing: true),
           !existingData { defaults.set(true, forKey: firstRecapSeedKey) }
    }
    static func settleFirstRecap(defaults: AccountSettings, database: RecapDatabase) {
        guard defaults.object(forKey: firstRecapModelKey) == nil else { return }
        let existing = (try? database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation) OR EXISTS(SELECT 1 FROM job)") ?? false
        }) ?? true
        settleFirstRecap(defaults: defaults, existingData: existing)
    }
    /// First Recap, Improve With and each Other Uses step have their own effort. Where no effort is saved, this
    /// saves the effort the step already uses. An upgrade keeps every value and the pickers are independent
    /// from then on. Idempotent; never overwrites a pick.
    static func settleEfforts(defaults: AccountSettings) {
        let improve = ClaudePreferences.effort(defaults, ask: false)
        if defaults.string(forKey: firstRecapEffortKey) == nil { defaults.set(improve.rawValue, forKey: firstRecapEffortKey) }
        for use in Use.allCases where defaults.string(forKey: use.effortKey) == nil {
            defaults.set((use == .people ? ProcessingEffort.medium : improve).rawValue, forKey: use.effortKey)
        }
    }
    @discardableResult static func setFirstRecapEffort(_ effort: ProcessingEffort, defaults: AccountSettings = .standard) -> Bool {
        defaults.set(effort.rawValue, forKey: firstRecapEffortKey)
    }

    // MARK: Other uses

    /// AI › Other Uses: the AI steps that are not a recap or a question, each with its own model.
    /// Without a saved choice, each use has its own default (see `defaultModel`).
    enum Use: String, CaseIterable, Identifiable {
        /// Day and week summaries (rollups).
        case summaries
        /// Learning details about people and writing their About paragraphs.
        case people
        /// Related links under a recap: a web search through Claude, ChatGPT or (GEM2) Gemini's
        /// Grounding with Google Search. Default Sonnet.
        case links
        /// Topic summaries.
        case topics
        /// Topic groups, template ideas and Suggest Sections.
        case ideas
        var id: String { rawValue }
        var key: String { "processing.useModel." + rawValue }
        /// AI › Other Uses › each use's Effort. Nothing saved keeps what the step used before.
        var effortKey: String { "processing.useEffort." + rawValue }
        /// The vendors a use can run on: every vendor (GEM2; each has a hosted web search for links).
        var vendors: [ProcessingProvider] { AIModels.vendors }
    }
    /// People's default model when the owner has not picked one.
    static let defaultPeopleModel = "gpt-6.2-sol"
    static let sonnet = "claude-sonnet-5-5"
    /// The saved choice for `use`, when it is a model the app offers.
    static func modelChoice(_ use: Use, _ defaults: AccountSettings = .standard) -> String? {
        guard let saved = defaults.string(forKey: use.key), let vendor = AIModels.vendor(of: saved) else { return nil }
        return use.vendors.contains(vendor) ? saved : nil
    }
    /// What `use` runs on with nothing saved. Summaries and topics follow Improve With, as before
    /// (never Fable, `inherited`). Related links keep Sonnet with a Claude key, otherwise follow
    /// Improve With. Ideas use Sonnet on Claude and follow Improve With on the other providers.
    /// People use GPT-6.2 Sol with an OpenAI key, else Sonnet on Claude, else Improve With.
    static func defaultModel(_ use: Use, _ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> String {
        switch use {
        case .summaries, .topics: return inherited(model(defaults, keys: keys), defaults: defaults)
        case .links:
            if ClaudeAccounts(defaults: defaults, keys: keys).savedKeyAvailable != false { return sonnet }
            return inherited(model(defaults, keys: keys), defaults: defaults)
        case .ideas: return vendor(defaults, keys: keys) == .anthropic ? sonnet : inherited(model(defaults, keys: keys), defaults: defaults)
        case .people:
            if hasAccount(.openai, defaults, keys) { return defaultPeopleModel }
            if vendor(defaults, keys: keys) == .anthropic || hasAccount(.anthropic, defaults, keys) { return sonnet }
            return inherited(model(defaults, keys: keys), defaults: defaults)
        }
    }
    /// An account of `vendor` is in use and its key is saved.
    static func hasAccount(_ vendor: ProcessingProvider, _ defaults: AccountSettings, _ keys: ProviderKeyStoring = KeyStore()) -> Bool {
        guard let account = ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor).inUse else { return false }
        return (try? keys.containsAccountKey(account: account, vendor: vendor)) == true
    }
    static func model(for use: Use, _ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> String {
        modelChoice(use, defaults) ?? defaultModel(use, defaults, keys: keys)
    }
    /// The Improve With effort, or medium when the use's vendor has no such level.
    static func effort(for model: String, _ defaults: AccountSettings = .standard) -> ProcessingEffort {
        AIModels.effort(ClaudePreferences.effort(defaults, ask: false), for: model)
    }
    /// nil goes back to the default.
    @discardableResult static func setModel(_ id: String?, for use: Use, defaults: AccountSettings = .standard) -> Bool {
        guard let id else { return defaults.removeObject(forKey: use.key) }
        guard let vendor = AIModels.vendor(of: id), use.vendors.contains(vendor) else { return false }
        return defaults.set(id, forKey: use.key)
    }
    /// The effort the owner picked for `use`, if any.
    static func effortChoice(_ use: Use, _ defaults: AccountSettings = .standard) -> ProcessingEffort? {
        defaults.string(forKey: use.effortKey).flatMap(ProcessingEffort.init(rawValue:))
    }
    /// The effort `use` runs at: the owner's pick (moved to the nearest level the model takes), else what the
    /// step used before: the Improve With effort, or for People the learning pass's Medium.
    static func effort(for use: Use, _ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> ProcessingEffort {
        let model = model(for: use, defaults, keys: keys)
        if let saved = effortChoice(use, defaults) { return AIModels.effort(saved, for: model) }
        return use == .people ? AIModels.effort(.medium, for: model) : effort(for: model, defaults)
    }
    @discardableResult static func setEffort(_ effort: ProcessingEffort, for use: Use, defaults: AccountSettings = .standard) -> Bool {
        defaults.set(effort.rawValue, forKey: use.effortKey)
    }

    /// AI › Advanced › Questions › Model; nil is "Same as Recaps".
    static func askModelChoice(_ defaults: AccountSettings = .standard) -> String? {
        if let saved = defaults.string(forKey: askModelKey) { return AIModels.vendor(of: saved, defaults: defaults) != nil ? saved : nil }
        return ClaudePreferences.askModelChoice(defaults)
    }
    static func askModel(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> String {
        askModelChoice(defaults) ?? defaultAskModel(defaults, keys: keys)
    }
    static func defaultAskModel(_ defaults: AccountSettings, keys: ProviderKeyStoring) -> String {
        askable(inherited(model(defaults, keys: keys), defaults: defaults), defaults, keys: keys)
    }
    static func askVendor(_ defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore()) -> ProcessingProvider {
        AIModels.vendor(of: askModel(defaults, keys: keys), defaults: defaults) ?? .anthropic
    }
    /// The effective model's supported effort.
    static func effort(_ defaults: AccountSettings = .standard, ask: Bool, keys: ProviderKeyStoring = KeyStore()) -> ProcessingEffort {
        AIModels.effort(ClaudePreferences.effort(defaults, ask: ask), for: ask ? askModel(defaults, keys: keys) : model(defaults, keys: keys))
    }
    /// Saves the recaps model. A Claude choice is also written to Claude's own key, which
    /// Claude-only paths (batches, older readers) still read.
    @discardableResult static func setModel(_ id: String, defaults: AccountSettings = .standard) -> Bool {
        guard let vendor = AIModels.vendor(of: id), defaults.set(id, forKey: modelKey) else { return false }
        if vendor == .anthropic { defaults.set(id, forKey: "processing.model.anthropic") }
        return true
    }
    /// nil is "Same as Recaps".
    @discardableResult static func setAskModel(_ id: String?, defaults: AccountSettings = .standard) -> Bool {
        if let id, AIModels.vendor(of: id, defaults: defaults) == nil { return false }
        // An empty string, not a removal, records "Same as Recaps" so the old Claude key is not read again.
        guard defaults.set(id ?? "", forKey: askModelKey) else { return false }
        defaults.set(id.flatMap { AIModels.vendor(of: $0) == .anthropic ? $0 : nil }, forKey: "ask.model.anthropic")
        return true
    }
}

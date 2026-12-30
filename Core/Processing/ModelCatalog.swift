import Foundation

/// LIVE1: The model picker can refresh each vendor's catalog and mark models as favorites. The vendor's list
/// is fetched with the in-use account's key, filtered to models that can write a structured recap, and kept
/// with the account's settings. The built-in models (`ClaudeAPI.models`, `OpenAIAPI.models`, `GeminiAPI.models`)
/// are always offered, so a failed or never-run refresh changes nothing.
///
/// A saved pick that a later refresh no longer lists stops being a model the app offers
/// (`AIModels.vendor(of:)` is nil), so every reader falls back to that step's default, which is
/// never a model that costs more than Opus (`AIPreferences.inherited`).
struct CatalogModel: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let vendor: ProcessingProvider
    let name: String
    /// The effort levels this model takes. Empty means the vendor's safe set (`ModelCatalog.safeEfforts`).
    let efforts: [ProcessingEffort]
    let maxOutput: Int?
}

enum ModelCatalog {
    static let vendors: [ProcessingProvider] = [.anthropic, .openai, .google]
    static func key(_ vendor: ProcessingProvider) -> String { "processing.catalog." + vendor.rawValue }
    /// Comma-separated model ids, so the picker can read it with `AccountText` (key-scoped) under its hold menus.
    static let favoritesKey = "processing.favoriteModels"

    struct Stored: Codable, Equatable {
        let fetchedAt: Date
        let models: [CatalogModel]
    }

    // MARK: Reading

    private static let lock = NSLock()
    /// Decoded lists by settings store and vendor, kept while the stored bytes are unchanged:
    /// `AIModels.vendor(of:)` runs often and must not decode JSON each time.
    nonisolated(unsafe) private static var cache: [String: (raw: Data, stored: Stored)] = [:]

    static func stored(_ vendor: ProcessingProvider, defaults: AccountSettings = .standard) -> Stored? {
        guard let raw = defaults.data(forKey: key(vendor)) else { return nil }
        let slot = "\(ObjectIdentifier(defaults).hashValue).\(vendor.rawValue)"
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[slot], hit.raw == raw { return hit.stored }
        guard let decoded = try? JSONDecoder().decode(Stored.self, from: raw) else { return nil }
        cache[slot] = (raw, decoded)
        return decoded
    }
    /// The fetched models of `vendor` that are not built in, in the vendor's order.
    static func fetched(_ vendor: ProcessingProvider, defaults: AccountSettings = .standard) -> [CatalogModel] {
        let builtIn = Set(AIModels.builtIn(vendor))
        return (stored(vendor, defaults: defaults)?.models ?? []).filter { !builtIn.contains($0.id) && $0.vendor == vendor }
    }
    static func model(_ id: String, defaults: AccountSettings = .standard) -> CatalogModel? {
        guard let vendor = family(of: id) else { return nil }
        return fetched(vendor, defaults: defaults).first { $0.id == id }
    }
    @discardableResult static func save(_ models: [CatalogModel], vendor: ProcessingProvider, defaults: AccountSettings, now: Date = Date()) -> Bool {
        guard let data = try? JSONEncoder().encode(Stored(fetchedAt: now, models: models)) else { return false }
        return defaults.set(data, forKey: key(vendor))
    }

    /// The vendor an id's name belongs to, whether or not it is offered.
    static func family(of id: String) -> ProcessingProvider? {
        if id.hasPrefix("claude-") { return .anthropic }
        if id.hasPrefix("gpt-") { return .openai }
        if id.hasPrefix("gemini-") { return .google }
        return nil
    }

    // MARK: Favorites

    static func favorites(_ defaults: AccountSettings = .standard) -> [String] { parse(defaults.string(forKey: favoritesKey) ?? "") }
    static func parse(_ text: String) -> [String] { text.split(separator: ",").map(String.init).filter { !$0.isEmpty } }
    static func joined(_ ids: [String]) -> String { ids.joined(separator: ",") }
    /// The favorites text with `id` added (at the end) or removed.
    static func toggled(_ id: String, in text: String) -> String {
        var ids = parse(text)
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) } else { ids.append(id) }
        return joined(ids)
    }

    // MARK: Recently used (audit P4/F5)

    static let recentKey = "processing.recentModels"
    /// Models picked from a model menu, most recent first.
    static func recent(_ defaults: AccountSettings = .standard) -> [String] { parse(defaults.string(forKey: recentKey) ?? "") }
    static func noteUse(_ id: String, _ defaults: AccountSettings = .standard) {
        let ids = [id] + recent(defaults).filter { $0 != id }
        defaults.set(joined(Array(ids.prefix(8))), forKey: recentKey)
    }
    /// A short model menu: `keep` (the default) first, then the `count` others used most recently (topped up in
    /// list order), then everything else under More Models, in list order.
    static func shortMenu(_ models: [String], keep: String?, recent: [String], count: Int = 3) -> (top: [String], more: [String]) {
        let others = models.filter { $0 != keep }
        let ranked = recent.filter { others.contains($0) } + others.filter { !recent.contains($0) }
        let picked = Array(ranked.prefix(count))
        let head = keep.map { models.contains($0) ? [$0] : [] } ?? []
        return (head + picked, others.filter { !picked.contains($0) })
    }

    // MARK: Names

    /// A list's name for a model with no built-in title: Claude's display name without "Claude",
    /// Google's display name, or OpenAI's id written out ("gpt-6.1-sol" is "GPT-6.1 Sol").
    static func title(_ id: String, vendor: ProcessingProvider, defaults: AccountSettings = .standard) -> String {
        if let name = fetched(vendor, defaults: defaults).first(where: { $0.id == id })?.name, !name.isEmpty { return name }
        return spelled(id)
    }
    static func spelled(_ id: String) -> String {
        var parts = id.split(separator: "-").map(String.init)
        guard let first = parts.first else { return id }
        if first == "gpt", parts.count > 1 { parts[0] = "GPT-" + parts.remove(at: 1) }
        else if first == "claude" { parts.removeFirst() }
        return parts.map { $0.hasPrefix("GPT-") || $0.first?.isNumber == true ? $0 : $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    // MARK: Filtering (what can write a recap: structured JSON output and a reasoning effort)

    static let safeEfforts: [ProcessingEffort] = [.low, .medium, .high]
    private static let skipped = ["audio", "realtime", "tts", "transcribe", "image", "search", "embed", "instruct", "codex",
                                  "oss", "chat", "live", "robotics", "computer-use", "omni", "banana", "decision",
                                  "translate", "genie", "lyria", "imagen", "veo", "aqa", "-exp", "mythos", "deep-research"]
    private static func dated(_ id: String) -> Bool { id.range(of: #"-\d{4}-?\d{2}-?\d{2}$"#, options: .regularExpression) != nil }
    private static func plain(_ id: String) -> Bool { !skipped.contains { id.contains($0) } && !dated(id) }

    /// One Claude models-list entry: adaptive thinking, structured outputs and effort. Mythos (verified
    /// organizations only) is left out.
    static func claude(_ entry: ProviderJSON) -> CatalogModel? {
        guard let id = entry["id"]?.string, id.hasPrefix("claude-"), plain(id) else { return nil }
        let caps = entry["capabilities"]
        guard caps?["structured_outputs"]?["supported"] == .bool(true),
              caps?["thinking"]?["types"]?["adaptive"]?["supported"] == .bool(true),
              caps?["effort"]?["supported"] == .bool(true) else { return nil }
        let efforts = ClaudeAPI.efforts.filter { caps?["effort"]?[$0.rawValue]?["supported"] == .bool(true) }
        guard !efforts.isEmpty else { return nil }
        var name = entry["display_name"]?.string ?? spelled(id)
        if name.hasPrefix("Claude ") { name.removeFirst(7) }
        return CatalogModel(id: id, vendor: .anthropic, name: name, efforts: efforts, maxOutput: entry["max_tokens"]?.integer.map { Int($0) })
    }
    /// OpenAI's list names models only. GPT-5 and later answer the Responses API with a strict JSON
    /// schema and reasoning; audio, realtime, image, search, codex, open-weight, Pro and dated
    /// snapshots are left out.
    static func openAI(_ entry: ProviderJSON) -> CatalogModel? {
        // Pro models answer only in background mode, at many times the price.
        guard let id = entry["id"]?.string, plain(id), !id.contains("-pro"),
              let match = id.range(of: #"^gpt-(\d+)(\.\d+)?(-[a-z]+)*$"#, options: .regularExpression), match.lowerBound == id.startIndex,
              let major = Int(id.dropFirst(4).prefix { $0.isNumber }), major >= 5 else { return nil }
        return CatalogModel(id: id, vendor: .openai, name: spelled(id), efforts: [], maxOutput: nil)
    }
    /// Gemini's native list: text models that take `generateContent` and think.
    static func google(_ entry: ProviderJSON) -> CatalogModel? {
        guard let name = entry["name"]?.string, name.hasPrefix("models/gemini-") else { return nil }
        let id = String(name.dropFirst(7))
        guard plain(id), (entry["supportedGenerationMethods"]?.array ?? []).contains(.string("generateContent")),
              entry["thinking"] == .bool(true) else { return nil }
        return CatalogModel(id: id, vendor: .google, name: entry["displayName"]?.string ?? spelled(id), efforts: [],
                            maxOutput: entry["outputTokenLimit"]?.integer.map { Int($0) })
    }

    // MARK: Refresh

    /// Fetches `vendor`'s list with `key` and keeps it. Throws on any failure, leaving the kept list as it was.
    @discardableResult
    /// `keep: false` only checks the key (Add Account, Check Again), so a new or narrower key never replaces the in-use account's list.
    static func refresh(_ vendor: ProcessingProvider, key: String, defaults: AccountSettings, keep: Bool = true,
                        send: (URLRequest) async throws -> (Data, HTTPURLResponse)) async throws -> [CatalogModel] {
        guard let normalized = try? ProviderKeyValidation.normalized(key), normalized == key else { throw ProviderError.authentication }
        var models: [CatalogModel] = [], cursor: String?
        for _ in 0..<20 {
            try Task.checkCancellation()
            let (data, response) = try await send(try request(vendor, key: key, cursor: cursor))
            let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
            switch vendor {
            case .anthropic:
                if let error = ClaudeAPI.error(status: response.statusCode, root: root) { throw error }
                guard let entries = root["data"]?.array else { throw ProviderError.malformedResponse }
                models += entries.compactMap(claude)
                cursor = root["has_more"] == .bool(true) ? root["last_id"]?.string : nil
            case .openai:
                if let error = OpenAIAPI.error(status: response.statusCode, root: root) { throw error }
                guard let entries = root["data"]?.array else { throw ProviderError.malformedResponse }
                models += entries.compactMap(openAI).sorted { $0.id.localizedStandardCompare($1.id) == .orderedDescending }
                cursor = nil
            case .google:
                if let error = GeminiAPI.error(status: response.statusCode, root: root) { throw error }
                guard let entries = root["models"]?.array else { throw ProviderError.malformedResponse }
                models += entries.compactMap(google)
                cursor = root["nextPageToken"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            default: throw ProviderError.invalidRequest
            }
            if cursor == nil {
                var seen = Set<String>()
                let unique = models.filter { seen.insert($0.id).inserted }
                guard !keep || save(unique, vendor: vendor, defaults: defaults) else { throw ProviderError.transport }
                return unique
            }
        }
        throw ProviderError.malformedResponse
    }
    /// A fixed host per vendor; the key goes only in a header, never in the URL.
    static func request(_ vendor: ProcessingProvider, key: String, cursor: String?) throws -> URLRequest {
        var components: URLComponents
        switch vendor {
        case .anthropic:
            components = URLComponents(string: "https://api.anthropic.com/v1/models")!
            components.queryItems = [URLQueryItem(name: "limit", value: "1000")] + (cursor.map { [URLQueryItem(name: "after_id", value: $0)] } ?? [])
        case .openai: components = URLComponents(string: "https://api.openai.com/v1/models")!
        case .google:
            components = URLComponents(string: GeminiAPI.modelsEndpoint)!
            components.queryItems = [URLQueryItem(name: "pageSize", value: "1000")] + (cursor.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
        default: throw ProviderError.invalidRequest
        }
        guard let url = components.url else { throw ProviderError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "GET"
        switch vendor {
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(ClaudeAPI.version, forHTTPHeaderField: "anthropic-version")
        case .google: request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        default: request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

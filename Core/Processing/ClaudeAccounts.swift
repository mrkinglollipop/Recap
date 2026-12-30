import Foundation

/// What Recap last learned about one account's key (R175). Unknown until the first check or call.
enum ClaudeAccountStatus: String, Equatable, Sendable {
    case unknown, working, outOfCredit = "credits", keyRejected = "rejected"
    var title: String {
        switch self {
        case .unknown: return "Not Checked"
        case .working: return "Working"
        case .outOfCredit: return "Out of credit"
        case .keyRejected: return "Key not accepted"
        }
    }
    var failed: Bool { self == .outOfCredit || self == .keyRejected }
    /// The account failures that move down the list (R175 decision 3): out of credit, or a key
    /// Anthropic refuses (401/403). Busy, offline and bad requests are not the key's fault.
    static func failure(status: Int, error: ProviderError?) -> ClaudeAccountStatus? {
        if error == .credits { return .outOfCredit }
        if error == .authentication && (status == 401 || status == 403) { return .keyRejected }
        return nil
    }
}

enum ClaudeAccountsError: Error, LocalizedError {
    case notSaved
    var errorDescription: String? { "Couldn’t save the account. Try again." }
}

/// One Claude account in the owner's list. `id` is what `ProviderUsage.accountID` records, so
/// Spending can add each account up: the two migrated slots keep "1" and "2", new ones get a UUID.
struct ClaudeAccount: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var status: ClaudeAccountStatus
}

/// R175: Claude accounts are a list of any length, in order. GPT1: OpenAI accounts work the same
/// way under their own keys (`vendor: .openai`), without the legacy slots or the OpenRouter backup. The first account that works is in use;
/// with Switch Automatically on, a refused key or an out-of-credit account moves to the next one.
/// Non-secret names, order and statuses live with account settings. Key values live only in Keychain.
struct ClaudeAccounts {
    static let listKey = "processing.claude.accounts"
    static let switchKey = "processing.claude.switchAutomatically"
    static let fallbackKey = "processing.claude.openrouterFallback"
    static let activityKey = "processing.claude.activity"
    static let datedActivityKey = "processing.claude.activityLog"
    static let legacyActiveKey = "processing.claude.active"
    let defaults: AccountSettings
    let keys: ProviderKeyStoring
    /// `.anthropic` (Claude), `.openai` or (GEM1) `.google`.
    let vendor: ProcessingProvider
    init(defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore(), vendor: ProcessingProvider = .anthropic) {
        self.defaults = defaults; self.keys = keys; self.vendor = vendor == .openai || vendor == .google ? vendor : .anthropic
    }
    private var claude: Bool { vendor == .anthropic }
    /// Settings keys: "processing.claude.…" for Claude (unchanged), "processing.openai.…" for OpenAI, "processing.google.…" for Google.
    private func key(_ suffix: String) -> String { (claude ? "processing.claude." : "processing.\(vendor.rawValue).") + suffix }
    var listKey: String { claude ? Self.listKey : key("accounts") }
    var activityKey: String { claude ? Self.activityKey : key("activity") }
    var datedActivityKey: String { claude ? Self.datedActivityKey : key("activityLog") }
    private func hasKey(_ id: String) throws -> Bool { try keys.containsAccountKey(account: id, vendor: vendor) }
    static let lock = NSRecursiveLock()

    // MARK: The list

    /// The account ids in the owner's order. The first read after upgrade migrates the two fixed
    /// slots once: the active slot first, then the other, each only if it has a saved key.
    var ids: [String] {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let saved = defaults.object(forKey: listKey) as? [String] { return saved }
        guard claude else { return [] }
        let legacyActive = defaults.string(forKey: "processing.claude.active") == "2" ? "2" : "1"
        let slots = [legacyActive, legacyActive == "1" ? "2" : "1"]
        do {
            let migrated = try slots.filter { try hasKey($0) }
            // Not saved if the write fails: the next read tries again with the same result.
            defaults.set(migrated, forKey: Self.listKey)
            return migrated
        } catch {
            // Keychain locked or unavailable: keep the slots without deciding, and migrate later.
            return slots
        }
    }
    /// Read-only for model defaults, including reads inside the job queue's database transaction.
    /// Unlike `ids`, this does not migrate or take the account mutation lock. Nil means Keychain
    /// could not confirm that no key exists (for example, while the phone is locked).
    var savedKeyAvailable: Bool? {
        let candidates = (defaults.object(forKey: listKey) as? [String]) ?? (claude ? ["1", "2"] : [])
        var unknown = false
        for id in candidates {
            do { if try hasKey(id) { return true } }
            catch { unknown = true }
        }
        return unknown ? nil : false
    }
    /// Every account, in order, with its name and last known status. Spending reads this (SO-F).
    var all: [ClaudeAccount] { ids.map { ClaudeAccount(id: $0, name: name($0), status: status($0)) } }
    func name(_ id: String) -> String { defaults.string(forKey: key("name.\(id)")) ?? (Int(id).map { "Account \($0)" } ?? (claude ? "Claude Account" : vendor == .google ? "Gemini Account" : "OpenAI Account")) }
    func status(_ id: String) -> ClaudeAccountStatus { defaults.string(forKey: key("status.\(id)")).flatMap(ClaudeAccountStatus.init(rawValue:)) ?? .unknown }
    var switchAutomatically: Bool { (defaults.object(forKey: claude ? Self.switchKey : key("switchAutomatically")) as? NSNumber)?.boolValue ?? true }
    @discardableResult func setSwitchAutomatically(_ on: Bool) -> Bool { defaults.set(on, forKey: claude ? Self.switchKey : key("switchAutomatically")) }
    /// The OpenRouter backup runs the same Claude model, so it exists only for Claude.
    var fallbackEnabled: Bool { claude && defaults.bool(forKey: Self.fallbackKey) }

    /// The account Recap sends with now: with Switch Automatically on, the first one that has not
    /// failed (or the first saved key when every one has); with it off, the first saved key.
    var inUse: String? {
        // Account settings can be restored without the device-only Keychain items. A missing
        // local key cannot be In Use; an unavailable Keychain still defers the decision.
        let ids = ids.filter { (try? hasKey($0)) != false }
        guard switchAutomatically else { return ids.first }
        // The two-slot selector is still written by restored settings and older account UI.
        // Honor it when that account remains usable; otherwise a confirmed redo for slot 2 is
        // silently sent (or paused) against slot 1 after the list migration has already run.
        if claude, let selected = defaults.string(forKey: "processing.claude.active"), ids.contains(selected), !status(selected).failed {
            return selected
        }
        return ids.first { !status($0).failed } ?? ids.first
    }
    /// The in-use id, or "1" with no accounts so legacy readers find no key and pause as before.
    var active: String { inUse ?? "1" }

    /// The order one request walks: the account in use, then the rest of the list after it,
    /// wrapping to the top. Each account is tried at most once per request.
    var sendOrder: [String] {
        let ids = ids
        guard let first = inUse, let index = ids.firstIndex(of: first) else { return [] }
        guard switchAutomatically else { return [first] }
        return Array(ids[index...] + ids[..<index])
    }

    // MARK: Changes

    @discardableResult func setName(_ name: String, for id: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return defaults.set(clean, forKey: key("name.\(id)"))
    }
    /// Records a status; true only when it changed (so concurrent failures post one notice).
    @discardableResult func setStatus(_ status: ClaudeAccountStatus, for id: String) -> Bool {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard self.status(id) != status else { return false }
        defaults.set(status == .unknown ? nil : status.rawValue, forKey: key("status.\(id)"))
        return true
    }
    /// Saves the key first, then the account at the end of the list. Returns the new account.
    func add(name: String, key: String, status: ClaudeAccountStatus, id: String = UUID().uuidString) throws -> ClaudeAccount {
        try keys.saveAccountKey(key, account: id, vendor: vendor)
        Self.lock.lock(); defer { Self.lock.unlock() }
        setName(name, for: id)
        setStatus(status, for: id)
        var list = ids.filter { $0 != id }
        list.append(id)
        guard defaults.set(list, forKey: listKey) else {
            try? keys.deleteAccountKey(account: id, vendor: vendor)
            throw ClaudeAccountsError.notSaved
        }
        return ClaudeAccount(id: id, name: self.name(id), status: status)
    }
    func replaceKey(_ id: String, key: String, status: ClaudeAccountStatus) throws {
        try keys.saveAccountKey(key, account: id, vendor: vendor)
        setStatus(status, for: id)
    }
    /// Removes the key from this iPhone and the account from the list. Spend already booked to the
    /// id stays in the ledger.
    func remove(_ id: String) throws {
        try keys.deleteAccountKey(account: id, vendor: vendor)
        Self.lock.lock(); defer { Self.lock.unlock() }
        defaults.set(ids.filter { $0 != id }, forKey: listKey)
        defaults.removeObject(forKey: key("name.\(id)"))
        defaults.removeObject(forKey: key("status.\(id)"))
    }
    /// The owner's order is their choice of default. The old two-slot selector would otherwise
    /// keep winning in `inUse` whenever Switch Automatically is on, so a new order clears it.
    @discardableResult func setOrder(_ order: [String]) -> Bool {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let current = ids
        guard Set(order) == Set(current), order.count == current.count else { return false }
        guard defaults.set(order, forKey: listKey) else { return false }
        if claude { defaults.removeObject(forKey: Self.legacyActiveKey) }
        return true
    }

    // MARK: Activity

    struct Activity: Equatable { let date: Date; let text: String }
    /// One earlier day's kept activity, newest entry first.
    struct ActivityDay: Equatable { let day: Date; let items: [Activity] }
    static let bannerKey = "banner"
    /// Logs to today's activity. `banner` false (a success the user just saw happen) stays out of the top banner,
    /// which is only for real problems: a failing key, a failover, a fallback.
    func notice(_ message: String, at date: Date = Date(), banner: Bool = true) {
        Self.lock.lock()
        var history = defaults.object(forKey: activityKey) as? [String] ?? []
        history.append(message)
        defaults.set(Array(history.suffix(30)), forKey: activityKey)
        var dated = defaults.object(forKey: datedActivityKey) as? [[String: Any]] ?? []
        dated.append(["date": date, "text": message])
        defaults.set(Array(dated.suffix(100)), forKey: datedActivityKey)
        Self.lock.unlock()
        DispatchQueue.main.async { NotificationCenter.default.post(name: .claudeProviderNotice, object: message, userInfo: [Self.bannerKey: banner]) }
    }
    /// This vendor's activity on the day of `now` in `calendar`, newest first.
    func activity(on now: Date = Date(), calendar: Calendar = .current) -> [Activity] {
        datedActivity().filter { calendar.isDate($0.date, inSameDayAs: now) }
    }
    /// The kept activity that is not from the day of `now`, grouped by day, newest day and newest entry first, so
    /// last night's failover or refused key is still visible today.
    func earlierActivity(than now: Date = Date(), calendar: Calendar = .current) -> [ActivityDay] {
        let earlier = datedActivity().filter { !calendar.isDate($0.date, inSameDayAs: now) }
        let days = Dictionary(grouping: earlier) { calendar.startOfDay(for: $0.date) }
        return days.keys.sorted(by: >).map { ActivityDay(day: $0, items: days[$0] ?? []) }
    }
    /// Every kept entry, newest first (the log is appended in time order).
    private func datedActivity() -> [Activity] {
        let dated = defaults.object(forKey: datedActivityKey) as? [[String: Any]] ?? []
        let entries = dated.compactMap { item -> Activity? in
            guard let date = item["date"] as? Date, let text = item["text"] as? String else { return nil }
            return Activity(date: date, text: text)
        }
        return Array(entries.reversed())
    }

    // MARK: Sending

    /// Walks the list (R175 decision 3): on out-of-credit or a refused key the account is marked and,
    /// with Switch Automatically on, the next account is tried. Busy or offline Claude is returned
    /// as it is, never a switch. After the last account, only the opted-in OpenRouter backup is
    /// tried, with the same Claude model. The closure owns the transport so tests never touch the network.
    /// `makeRequest` builds the request for a key when the vendor's usual endpoint is not the one
    /// (GEM2: Gemini's generateContent for related links).
    func send(body: Data, keys: ProviderKeyStoring? = nil, makeRequest: ((String) throws -> URLRequest)? = nil,
              send: (URLRequest) async throws -> (Data, HTTPURLResponse)) async throws -> (Data, HTTPURLResponse) {
        let store = keys ?? self.keys
        let accounts = ClaudeAccounts(defaults: defaults, keys: store, vendor: vendor)
        let order = accounts.sendOrder
        for (index, account) in order.enumerated() {
            try Task.checkCancellation()
            guard let key = try store.readAccountKey(account: account, vendor: vendor) else { continue }
            var wire = try makeRequest?(key) ?? ProcessingWire.request(provider: vendor, key: key); wire.httpBody = body
            let (data, response) = try await send(wire)
            let error = providerError(status: response.statusCode, data: data)
            if error == nil { accounts.setStatus(.working, for: account) }
            // Google refuses a bad key with 400 (GeminiAPI.error), which is the key's fault like a 401.
            let status = vendor == .google && error == .authentication ? 401 : response.statusCode
            if let failure = ClaudeAccountStatus.failure(status: status, error: error) {
                let changed = accounts.setStatus(failure, for: account)
                if accounts.switchAutomatically, let next = order[(index + 1)...].first(where: { (try? store.containsAccountKey(account: $0, vendor: vendor)) == true }) {
                    if changed { accounts.notice(Self.switchNotice(from: accounts.name(account), to: accounts.name(next), error: error!)) }
                    continue
                }
            }
            if error == .credits || error == .authentication {
                accounts.notice("\(AIModels.name(vendor)): \(accounts.name(account)): \(error!.errorDescription!)")
                // Turning account switching off must not jump past saved keys to a paid backup.
                let triedAllKeys = accounts.switchAutomatically || !accounts.ids.contains {
                    $0 != account && (try? store.containsAccountKey(account: $0, vendor: vendor)) != false
                }
                if triedAllKeys, accounts.fallbackEnabled, let key = try store.read(for: .openrouter) {
                    try Task.checkCancellation()  // An expired task starts no paid fallback call.
                    // A conversion failure must preserve Claude's original failure and spend nothing.
                    guard let fallback = try? fallbackRequest(body: body, key: key) else { throw error! }
                    let (data, response) = try await send(fallback)
                    accounts.notice("Claude failed; used OpenRouter as requested.")
                    return (data, decorated(response, account: nil, provider: "openrouter", model: Self.fallbackModel(body)))
                }
            }
            return (data, decorated(response, account: account, provider: vendor.rawValue, model: nil))
        }
        // No account had a key: nothing was sent, and the queue pauses Claude as for a refused key.
        throw ProviderError.authentication
    }

    private func providerError(status: Int, data: Data) -> ProviderError? {
        let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
        switch vendor {
        case .openai: return OpenAIAPI.error(status: status, root: root)
        case .google: return GeminiAPI.error(status: status, root: root)
        default: return ClaudeAPI.error(status: status, root: root)
        }
    }

    func recordServerReply(account: String, previous: [(String, ClaudeAccountStatus)], status: Int, data: Data) {
        for (index, refusal) in previous.enumerated() where setStatus(refusal.1, for: refusal.0) {
            let next = index + 1 < previous.count ? previous[index + 1].0 : account
            let error: ProviderError = refusal.1 == .outOfCredit ? .credits : .authentication
            notice(Self.switchNotice(from: name(refusal.0), to: name(next), error: error))
        }
        let error = providerError(status: status, data: data)
        if error == nil { setStatus(.working, for: account) }
        let statusForAccount = vendor == .google && error == .authentication ? 401 : status
        if let failure = ClaudeAccountStatus.failure(status: statusForAccount, error: error) {
            setStatus(failure, for: account)
        }
        if let error, error == .credits || error == .authentication, let description = error.errorDescription {
            notice("\(AIModels.name(vendor)): \(name(account)): \(description)")
        }
    }
    static func switchNotice(from: String, to: String, error: ProviderError) -> String {
        error == .credits ? "\(from) is out of credit; switched to \(to)." : "\(from)’s key wasn’t accepted; switched to \(to)."
    }
    func decorated(_ response: HTTPURLResponse, account: String?, provider: String, model: String?) -> HTTPURLResponse {
        var headers = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
        headers["X-Recap-Account"] = account; headers["X-Recap-Provider"] = provider; headers["X-Recap-Model"] = model
        return HTTPURLResponse(url: response.url!, statusCode: response.statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
    /// The OpenRouter id of the Claude model in this Messages body (R175: the backup never sends another model).
    static func fallbackModel(_ body: Data) -> String {
        let model = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["model"] as? String
        return ClaudeAPI.openRouterModel(model ?? ProcessingProvider.anthropic.defaultModel)
    }
    func fallbackRequest(body: Data, key: String) throws -> URLRequest {
        guard let original = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              Set(original.keys).isSubset(of: ["model", "max_tokens", "system", "messages", "output_config", "fallbacks"]),
              let messages = original["messages"] as? [[String: Any]],
              messages.count == 1, let message = messages.first,
              Set(message.keys) == ["role", "content"], message["role"] as? String == "user",
              let input = message["content"] as? String,
              let blocks = original["system"] as? [[String: Any]], blocks.count == 1,
              let block = blocks.first, block["type"] as? String == "text",
              Set(block.keys).isSubset(of: ["type", "text", "cache_control"]),
              let system = block["text"] as? String,
              let config = original["output_config"] as? [String: Any],
              let format = config["format"] as? [String: Any],
              let schema = format["schema"] else { throw ProviderError.invalidRequest }
        // Only the single-turn text shape emitted by ClaudeProviderAdapter is convertible here.
        // Refuse blocks, conversation history and tools rather than silently dropping their content.
        let effort = (config["effort"] as? String).flatMap(ProcessingEffort.init(rawValue:)) ?? .medium
        let request = StructuredRequest(model: Self.fallbackModel(body),
            system: system, input: input, schemaName: "recap", schema: try JSONDecoder().decode(ProviderJSON.self, from: JSONSerialization.data(withJSONObject: schema)),
            effort: effort, outputCap: (original["max_tokens"] as? Int).map { max(1, $0 / 2) })
        return try OpenRouterProviderAdapter().request(for: request, key: key)
    }
}
extension Notification.Name { static let claudeProviderNotice = Notification.Name("recap.claudeProviderNotice") }

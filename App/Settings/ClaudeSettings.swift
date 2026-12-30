import SwiftUI
import GRDB

/// The AI screen's model (R175): models and efforts, the ordered account list, Switch
/// Automatically, the OpenRouter backup and its key. Keys go only to Keychain. GPT1: one instance
/// per vendor with accounts; `vendor` picks Claude's or OpenAI's list, while the model and effort
/// choices are shared (any Claude or ChatGPT model).
@MainActor final class ClaudeSettings: ObservableObject {
    @Published private(set) var accounts: [ClaudeAccount] = []
    @Published private(set) var inUse: String?
    /// Accounts whose key is being checked now.
    @Published private(set) var checking: Set<String> = []
    /// The last check's problem for an account, when it could not say Working, Out of credit or Key not accepted.
    @Published private(set) var checkMessages: [String: String] = [:]
    @Published private(set) var keyHints: [String: String] = [:]
    @Published private(set) var monthSpend: [String: Int64] = [:]
    @Published var switchAutomatically: Bool {
        didSet { guard store.setSwitchAutomatically(switchAutomatically) else { return }; refresh(); changed("key") }
    }
    @Published private(set) var model: String
    func chooseImprove(model id: String) {
        guard AIPreferences.setModel(id, defaults: defaults) else { return }
        ProviderSettings.cloudSetupSaved(defaults)
        refreshModelChoices()
        changed("model", provider: AIModels.vendor(of: id, defaults: defaults), model: id)
    }
    private func refreshModelChoices() {
        let improve = AIPreferences.model(defaults, keys: keys)
        if model != improve { model = improve }
        refreshFirstRecap()
        refreshUses()
    }
    /// AI › Other Uses: the model each other AI step runs on and the owner's saved picks.
    @Published private(set) var useModels: [AIPreferences.Use: String] = [:]
    @Published private(set) var useChoices: [AIPreferences.Use: String] = [:]
    /// The effort each use runs at: the owner's pick or the previous default.
    @Published private(set) var useEfforts: [AIPreferences.Use: ProcessingEffort] = [:]
    func chooseEffort(_ effort: ProcessingEffort, for use: AIPreferences.Use) {
        guard AIPreferences.setEffort(effort, for: use, defaults: defaults) else { return }
        refreshUses()
        let now = AIPreferences.model(for: use, defaults, keys: keys)
        changed("model", provider: AIModels.vendor(of: now), model: now)
    }
    /// nil goes back to the use's default.
    func choose(_ id: String?, for use: AIPreferences.Use) {
        guard AIPreferences.setModel(id, for: use, defaults: defaults) else { return }
        if id != nil { ProviderSettings.cloudSetupSaved(defaults) }
        refreshUses()
        let now = AIPreferences.model(for: use, defaults, keys: keys)
        changed("model", provider: AIModels.vendor(of: now), model: now)
    }
    private func refreshUses() {
        var models: [AIPreferences.Use: String] = [:], choices: [AIPreferences.Use: String] = [:]
        var efforts: [AIPreferences.Use: ProcessingEffort] = [:]
        for use in AIPreferences.Use.allCases {
            models[use] = AIPreferences.model(for: use, defaults, keys: keys)
            choices[use] = AIPreferences.modelChoice(use, defaults)
            efforts[use] = AIPreferences.effort(for: use, defaults, keys: keys)
        }
        if useModels != models { useModels = models }
        if useChoices != choices { useChoices = choices }
        if useEfforts != efforts { useEfforts = efforts }
    }
    /// AI › Recaps › First Recap: the model that writes each conversation's first recap.
    /// `model` above is Improve With. A new install starts on `AIPreferences.defaultFirstRecapModel`;
    /// an upgraded one follows Improve With (`AIPreferences.settleFirstRecap`).
    /// Set with `chooseFirstRecap`; read again whenever Improve With changes, which it follows until chosen.
    @Published private(set) var firstRecapModel: String
    @Published private(set) var firstRecapEffort: ProcessingEffort
    /// Saves the owner's First Recap pick, even if it equals the current inherited value.
    func chooseFirstRecap(model id: String) {
        guard AIPreferences.setFirstRecapModel(id, defaults: defaults) else { return }
        ProviderSettings.cloudSetupSaved(defaults)
        refreshModelChoices()
        changed("model", provider: AIModels.vendor(of: id), model: id)
    }
    func chooseFirstRecap(effort: ProcessingEffort) {
        guard AIPreferences.setFirstRecapEffort(effort, defaults: defaults) else { return }
        refreshFirstRecap()
        changed("model", provider: AIModels.vendor(of: firstRecapModel), model: firstRecapModel)
    }
    private func refreshFirstRecap() {
        let model = AIPreferences.firstRecapModel(defaults, keys: keys), effort = AIPreferences.firstRecapEffort(defaults, keys: keys)
        if firstRecapModel != model { firstRecapModel = model }
        if firstRecapEffort != effort { firstRecapEffort = effort }
    }
    /// nil is "Same as Recaps".
    @Published var askModelChoice: String? {
        didSet {
            guard AIPreferences.setAskModel(askModelChoice, defaults: defaults) else { return }
            if askModelChoice != nil { ProviderSettings.cloudSetupSaved(defaults) }
            changed("askModel")
        }
    }
    @Published var summaryEffort: ProcessingEffort {
        didSet { defaults.set(summaryEffort.rawValue, forKey: "processing.effort.anthropic"); refreshFirstRecap(); changed("model", provider: AIModels.vendor(of: model)) }
    }
    @Published var askEffort: ProcessingEffort { didSet { defaults.set(askEffort.rawValue, forKey: "ask.effort.anthropic"); changed("askEffort") } }
    @Published var fallback: Bool {
        didSet {
            guard defaults.set(fallback, forKey: ClaudeAccounts.fallbackKey) else { return }
            if fallback { changed("key") } // Retry recaps paused before the backup was enabled.
        }
    }
    @Published private(set) var openRouterKeySaved = false
    @Published private(set) var openRouterKeyHint: String?
    @Published var openRouterDraft = ""
    @Published private(set) var openRouterMessage: String?
    @Published private(set) var todayActivity: [ClaudeAccounts.Activity] = []
    /// Kept activity from before today, by day, so an overnight failover or refused key stays visible.
    @Published private(set) var earlierActivity: [ClaudeAccounts.ActivityDay] = []
    /// Today's Claude requests by kind and account, from the spend ledger.
    @Published private(set) var todayUsage: [ClaudeLedger.Usage] = []
    /// Average recap cost per model, from this account's own recent recaps.
    @Published private(set) var estimates: [String: Int64] = [:]
    /// Kept for Settings' scene-phase clearing; the key fields now live in their own sheets.
    @Published var keyDraft = ""
    let defaults: AccountSettings
    let keys: ProviderKeyStoring
    let http: AskHTTP
    private let database: () throws -> RecapDatabase
    private let now: () -> Date
    /// `.anthropic` (Claude Accounts) or `.openai` (OpenAI Accounts).
    let vendor: ProcessingProvider
    private var store: ClaudeAccounts { ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor) }
    init(defaults: AccountSettings = .standard, keys: ProviderKeyStoring = KeyStore(), http: AskHTTP = URLSessionAskHTTP(),
         database: @escaping () throws -> RecapDatabase = { try RecapStorage.shared.get().database }, now: @escaping () -> Date = Date.init,
         vendor: ProcessingProvider = .anthropic) {
        self.defaults = defaults; self.keys = keys; self.http = http; self.database = database; self.now = now
        self.vendor = [.openai, .google].contains(vendor) ? vendor : .anthropic
        AIPreferences.settleEfforts(defaults: defaults)
        model = AIPreferences.model(defaults, keys: keys)
        askModelChoice = AIPreferences.askModelChoice(defaults)
        firstRecapModel = AIPreferences.firstRecapModel(defaults, keys: keys)
        firstRecapEffort = AIPreferences.firstRecapEffort(defaults, keys: keys)
        summaryEffort = ClaudePreferences.effort(defaults, ask: false); askEffort = ClaudePreferences.effort(defaults, ask: true)
        fallback = defaults.bool(forKey: ClaudeAccounts.fallbackKey)
        switchAutomatically = ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor).switchAutomatically
        refresh()
    }
    var onDeviceOnly: Bool { defaults.bool(forKey: "processing.onDeviceOnly") }
    func name(_ id: String) -> String { store.name(id) }
    var inUseName: String? { inUse.map(name) }
    var askModel: String { askModelChoice ?? defaultAskModel }
    var defaultAskModel: String { AIPreferences.defaultAskModel(defaults, keys: keys) }
    /// "Claude" or "ChatGPT", for this list's labels.
    var vendorName: String { AIModels.name(vendor) }
    /// Who issues this list's keys: "Anthropic" or "OpenAI".
    var company: String { Self.company(vendor) }
    nonisolated static func company(_ vendor: ProcessingProvider) -> String {
        switch vendor { case .openai: "OpenAI"; case .google: "Google"; default: "Anthropic" }
    }
    /// "Claude Account", "OpenAI Account" or "Gemini Account".
    var accountNoun: String {
        switch vendor { case .openai: "OpenAI Account"; case .google: "Gemini Account"; default: "Claude Account" }
    }
    var keyPlaceholder: String {
        switch vendor { case .openai: "Paste from OpenAI Platform"; case .google: "Paste from Google AI Studio"; default: "Paste from Anthropic Console" }
    }
    var consoleTitle: String {
        switch vendor { case .openai: "Open OpenAI Platform"; case .google: "Open Google AI Studio"; default: "Open Anthropic Console" }
    }
    var consoleURL: URL {
        switch vendor {
        case .openai: URL(string: "https://platform.openai.com/api-keys")!
        case .google: URL(string: "https://aistudio.google.com/apikey")!
        default: URL(string: "https://console.anthropic.com/settings/keys")!
        }
    }
    /// Recaps or questions use this list: a chosen model is from this vendor.
    var inUseForRecaps: Bool {
        [model, firstRecapModel, askModel].contains { AIModels.vendor(of: $0, defaults: defaults) == vendor }
            || useModels.values.contains { AIModels.vendor(of: $0, defaults: defaults) == vendor }
    }

    func refresh() {
        let store = store
        accounts = store.all; inUse = accounts.isEmpty ? nil : store.inUse
        refreshModelChoices()
        todayActivity = store.activity(on: now())
        earlierActivity = store.earlierActivity(than: now())
        openRouterKeySaved = (try? keys.contains(.openrouter)) == true
        if let usage = defaults.summaryTokenAverage() {
            let claude = ClaudeAPI.models.compactMap { id in ClaudeAPI.cost(model: id, usage: usage).microUSD.map { (id, $0) } }
            let openAI = OpenAIAPI.models.compactMap { id in OpenAIAPI.cost(model: id, usage: usage).microUSD.map { (id, $0) } }
            let gemini = GeminiAPI.models.compactMap { id in GeminiAPI.cost(model: id, usage: usage).microUSD.map { (id, $0) } }
            estimates = Dictionary(uniqueKeysWithValues: claude + openAI + gemini)
        } else { estimates = [:] }
        let stamp = Int64(now().timeIntervalSince1970 * 1000), bounds = SpendLedger.monthBounds(now: stamp, timeZone: .current)
        let vendor = self.vendor.rawValue
        monthSpend = (try? database().queue.read { try ClaudeLedger.accounts($0, start: bounds.start, end: bounds.end, provider: vendor) }) ?? [:]
        let day = Self.dayBounds(now(), calendar: .current)
        todayUsage = (try? database().queue.read { try ClaudeLedger.usage($0, start: day.start, end: day.end, provider: vendor) }) ?? []
    }
    /// Local midnight to the next midnight, in milliseconds, for the day containing `date`.
    nonisolated static func dayBounds(_ date: Date, calendar: Calendar) -> (start: Int64, end: Int64) {
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return (Int64(start.timeIntervalSince1970 * 1000), Int64(end.timeIntervalSince1970 * 1000))
    }
    /// Reads each saved key once to show "sk-ant-…4f2A"; the full key is never kept.
    func loadKeyHints() {
        var hints: [String: String] = [:]
        for account in accounts { if let key = try? keys.readAccountKey(account: account.id, vendor: vendor) { hints[account.id] = Self.hint(key) } }
        keyHints = hints
        openRouterKeyHint = (try? keys.read(for: .openrouter)).flatMap { $0 }.map(Self.hint)
    }
    static func hint(_ key: String) -> String {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        let prefix = parts.count > 2 ? parts.prefix(2).joined(separator: "-") + "-" : String(key.prefix(3))
        return prefix + "…" + key.suffix(4)
    }

    // MARK: Checks

    enum CheckResult: Equatable { case status(ClaudeAccountStatus), problem(String) }
    /// One tiny Haiku request (about 0.003¢), booked to `account` as a key check.
    func probe(_ raw: String, account: String, saving: Bool = false) async -> CheckResult {
        guard !Task.isCancelled else { return .problem("Key check cancelled.") }
        guard !onDeviceOnly || (saving && ProviderSettings.isAutomatic(defaults)) else { return .problem("Turn off On-Device Only in Privacy to check keys.") }
        let key: String
        do { key = try ProviderKeyValidation.normalized(raw) } catch { return .problem((error as? KeyStoreError)?.errorDescription ?? "Enter an API key.") }
        if vendor == .openai { return await probeOpenAI(key, account: account) }
        if vendor == .google { return await probeGoogle(key) }
        var attempt: Int64?, usage = ProviderUsage(accountID: account, paidProvider: "anthropic", paidModel: ClaudeAPI.models[2])
        var cost = ProviderCost.unknown, responseID: String?, ok = false
        defer { if let attempt { defaults.finishClaudeKeyTest(attempt, ok: ok, usage: usage, cost: cost, responseID: responseID) } }
        do {
            var body = try ClaudeAPI.base(model: ClaudeAPI.models[2], system: "Reply OK.", effort: .low, maxTokens: 8)
            body["messages"] = [["role": "user", "content": "Hi"]]
            let wire = try ClaudeAPI.request(body: body, key: key)
            attempt = try defaults.beginClaudeKeyTest(account: account)
            let (data, response) = try await http.send(wire)
            let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
            (usage, cost) = ClaudeAPI.metadata(root, headers: ["X-Recap-Account": account], model: ClaudeAPI.models[2])
            responseID = root["id"]?.string
            let error = ClaudeAPI.error(status: response.statusCode, root: root)
            // A 403 key is known but lacks permission: re-pasting it cannot help (sends still switch on 403).
            if let failed = ClaudeAccountStatus.failure(status: response.statusCode, error: error), !(error == .authentication && response.statusCode == 403) { return .status(failed) }
            if error == .authentication { return .problem("This key can’t use Claude. Check its permissions in the Anthropic Console.") }
            if let error { return .problem(error.errorDescription ?? "Couldn’t check the key.") }
            guard root["id"]?.string != nil, root["content"]?.array != nil else { return .problem(ProviderError.malformedResponse.errorDescription!) }
            ok = true
            return .status(.working)
        } catch { return .problem((error as? ProviderError)?.errorDescription ?? "Couldn’t reach Anthropic. Try again.") }
    }
    /// GPT1: one tiny GPT-6.2 Sol request at Low effort (well under 1¢), booked to `account` as a key check.
    private func probeOpenAI(_ key: String, account: String) async -> CheckResult {
        let model = OpenAIAPI.models[0]
        var attempt: Int64?, usage = ProviderUsage(accountID: account, paidProvider: "openai", paidModel: model)
        var cost = ProviderCost.unknown, responseID: String?, ok = false
        defer { if let attempt { defaults.finishClaudeKeyTest(attempt, ok: ok, usage: usage, cost: cost, responseID: responseID) } }
        do {
            var body = try OpenAIAPI.base(model: model, instructions: "Reply OK.", effort: .low)
            body["input"] = "Hi"; body["max_output_tokens"] = 64
            let wire = try OpenAIAPI.request(body: body, key: key)
            attempt = try defaults.beginClaudeKeyTest(account: account, provider: "openai", model: model)
            let (data, response) = try await http.send(wire)
            let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
            usage = OpenAIAPI.usage(root, headers: ["X-Recap-Account": account])
            cost = OpenAIAPI.cost(model: model, usage: usage)
            responseID = root["id"]?.string
            let error = OpenAIAPI.error(status: response.statusCode, root: root)
            if let failed = ClaudeAccountStatus.failure(status: response.statusCode, error: error), !(error == .authentication && response.statusCode == 403) { return .status(failed) }
            if error == .authentication { return .problem("This key can’t use these models. Check its permissions on the OpenAI platform.") }
            if error == .rejected(status: 404) || error == .rejected(status: 400) { return .problem("This key’s project can’t use GPT-6.2 Sol. Check its model access on the OpenAI platform.") }
            if let error { return .problem(error.errorDescription ?? "Couldn’t check the key.") }
            guard root["id"]?.string != nil, root["output"]?.array != nil else { return .problem(ProviderError.malformedResponse.errorDescription!) }
            ok = true
            return .status(.working)
        } catch { return .problem((error as? ProviderError)?.errorDescription ?? "Couldn’t reach OpenAI. Try again.") }
    }
    /// GEM1: Google's models list, which is free, so no key check is booked. Nothing is kept: the
    /// picker's list comes only from the in-use account (`refreshModels`).
    private func probeGoogle(_ key: String) async -> CheckResult {
        do {
            let http = self.http
            _ = try await ModelCatalog.refresh(.google, key: key, defaults: defaults, keep: false) { try await http.send($0) }
            return .status(.working)
        } catch let error as ProviderError {
            switch error {
            case .authentication: return .status(.keyRejected)
            case .credits: return .status(.outOfCredit)
            default: return .problem(error.errorDescription ?? "Couldn’t check the key.")
            }
        } catch is CancellationError { return .problem("Key check cancelled.") }
        catch { return .problem("Couldn’t reach Google. Try again.") }
    }
    /// Check Again: re-checks a saved key and shows what the vendor says.
    func check(_ id: String) async {
        guard !checking.contains(id) else { return }
        guard let key = (try? keys.readAccountKey(account: id, vendor: vendor)) ?? nil else { checkMessages[id] = "No key is saved for this account."; return }
        checking.insert(id); defer { checking.remove(id) }
        let result = await probe(key, account: id)
        // A check of the old key must not overwrite a replacement's status or recreate a
        // deleted account's status after its HTTP reply arrives.
        guard !Task.isCancelled, store.ids.contains(id), (try? keys.readAccountKey(account: id, vendor: vendor)) == key else { return }
        record(result, for: id)
    }
    /// Accounts never checked (the two migrated slots) are checked when the list opens.
    func checkUnchecked() async {
        for account in accounts where account.status == .unknown && checkMessages[account.id] == nil { await check(account.id) }
    }
    private func record(_ result: CheckResult, for id: String) {
        let store = store
        switch result {
        case .status(let status):
            checkMessages[id] = nil
            if store.setStatus(status, for: id) { store.notice("\(store.name(id)): \(status == .working ? "key checked, working" : status.title.lowercased()).", banner: status != .working) }
            changed("key")
        case .problem(let message): checkMessages[id] = message
        }
        refresh()
    }
    /// Add Claude Account: the key is checked first and saved only if Anthropic knows it. A key that
    /// works but has no credit is saved as Out of credit. Returns the problem to show, or nil when saved.
    func addAccount(name: String, key: String) async -> String? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "Enter a name." }
        let id = UUID().uuidString
        let result = await probe(key, account: id, saving: true)
        guard !Task.isCancelled else { return "Key check cancelled." }
        switch result {
        case .problem(let message): return message
        case .status(.keyRejected): return "\(company) didn’t accept this key. Paste it again."
        case .status(let status):
            let first = ProviderSettings.isAutomatic(defaults) && store.savedKeyAvailable == false
            do {
                _ = try store.add(name: clean, key: try ProviderKeyValidation.normalized(key), status: status, id: id)
                store.notice("Added \(clean) (\(status.title.lowercased())).", banner: status != .working)
            } catch { return (error as? LocalizedError)?.errorDescription ?? "Couldn’t save the key." }
            ProviderSettings.cloudSetupSaved(defaults, firstKey: first && AIPreferences.vendor(defaults, keys: keys) == vendor ? vendor : nil)
            refresh(); changed("key")
            return nil
        }
    }
    /// Replace Key: same check as adding; the old key stays until the new one is accepted.
    func replaceKey(_ id: String, key: String) async -> String? {
        let result = await probe(key, account: id, saving: true)
        guard !Task.isCancelled else { return "Key check cancelled." }
        switch result {
        case .problem(let message): return message
        case .status(.keyRejected): return "\(company) didn’t accept this key. Paste it again."
        case .status(let status):
            do { try store.replaceKey(id, key: try ProviderKeyValidation.normalized(key), status: status) }
            catch { return (error as? LocalizedError)?.errorDescription ?? "Couldn’t save the key." }
            ProviderSettings.cloudSetupSaved(defaults)
            checkMessages[id] = nil
            store.notice("Replaced the key for \(store.name(id)).", banner: false)
            refresh(); loadKeyHints(); changed("key")
            return nil
        }
    }
    func rename(_ id: String, to name: String) {
        guard store.setName(name, for: id) else { return }
        refresh()
    }
    func delete(_ id: String) {
        let name = store.name(id)
        do { try store.remove(id); store.notice("Deleted \(name).", banner: false) }
        catch { checkMessages[id] = (error as? KeyStoreError)?.errorDescription ?? "Couldn’t delete the key." }
        refresh(); changed("keyRemoved")
    }
    func move(from source: IndexSet, to destination: Int) {
        var order = accounts.map(\.id)
        order.move(fromOffsets: source, toOffset: destination)
        guard store.setOrder(order) else { return }
        refresh(); changed("key")
    }

    // MARK: OpenRouter key (AI › Advanced › OpenRouter)

    func saveOpenRouterKey() {
        defer { openRouterDraft = "" }
        do {
            try keys.save(ProviderKeyValidation.normalized(openRouterDraft), for: .openrouter)
            ProviderSettings.cloudSetupSaved(defaults)
            openRouterMessage = nil; refresh(); loadKeyHints()
            NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "key", "provider": "openrouter"])
            if fallback { changed("key") } // The backup key also unblocks the Claude queue.
        } catch { openRouterMessage = (error as? KeyStoreError)?.errorDescription ?? "Couldn’t save the key." }
    }
    func removeOpenRouterKey() {
        do {
            try keys.delete(for: .openrouter)
            openRouterMessage = nil; refresh(); openRouterKeyHint = nil
            NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "keyRemoved", "provider": "openrouter"])
        } catch { openRouterMessage = (error as? KeyStoreError)?.errorDescription ?? "Couldn’t remove the key." }
    }

    // MARK: Model list (LIVE1)

    @Published private(set) var refreshingModels = false
    /// The last refresh's problem, shown under the model list.
    @Published private(set) var modelsMessage: String?
    /// When the newest kept list was fetched.
    var modelsUpdated: Date? { ModelCatalog.vendors.compactMap { ModelCatalog.stored($0, defaults: defaults)?.fetchedAt }.max() }
    /// Fetches each vendor's models list with its in-use account's key (free list calls, no model
    /// runs). With `olderThan`, only when the kept list is that old or missing. A failure keeps the old list.
    func refreshModels(olderThan age: TimeInterval? = nil) async {
        guard !refreshingModels, !onDeviceOnly else { return }
        if let age, let updated = modelsUpdated, now().timeIntervalSince(updated) < age { return }
        refreshingModels = true; defer { refreshingModels = false }
        var failed: [String] = []
        let http = self.http
        for vendor in ModelCatalog.vendors {
            let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor)
            guard let id = accounts.inUse ?? accounts.all.first?.id,
                  let key = (try? keys.readAccountKey(account: id, vendor: vendor)) ?? nil else { continue }
            do { _ = try await ModelCatalog.refresh(vendor, key: key, defaults: defaults) { try await http.send($0) } }
            catch is CancellationError { return }
            catch { failed.append(AIModels.name(vendor)) }
        }
        modelsMessage = failed.isEmpty ? nil : "Couldn’t update the \(failed.joined(separator: " and ")) list. Pull down to try again."
        objectWillChange.send()
        refreshUses(); refreshFirstRecap()
    }

    // MARK: Model costs

    /// The second line of a model row: "Default · about 4¢ a recap".
    func modelDetail(_ id: String, firstRecap: Bool = false) -> String {
        let captions = firstRecap
            ? ["Most Thorough", "Default", "Fastest", "Most Capable", "Everyday", "Most Capable"]
            : ["Default", "Faster", "Fastest", "Most Capable", "Everyday", "Most Capable"]
        let descriptions = Dictionary(uniqueKeysWithValues: zip(ClaudeAPI.models + OpenAIAPI.models, captions))
        // LIVE1: a model from the live list says what it costs per million tokens, or "Price not known".
        guard let kind = descriptions[id] else {
            guard let cost = estimates[id] else { return AIModels.priceLine(model: id) }
            let line = Self.perRecap(cost)
            return line.prefix(1).uppercased() + String(line.dropFirst())
        }
        guard let cost = estimates[id] else { return kind }
        return kind + " · " + Self.perRecap(cost)
    }
    static func perRecap(_ microUSD: Int64) -> String {
        let cents = Double(microUSD) / 10_000
        if cents < 1 { return "under 1¢ a recap" }
        if cents < 100 { return "about \(Int(cents.rounded()))¢ a recap" }
        return String(format: "about $%.2f a recap", cents / 100)
    }
    /// Older callers' one-line note.
    func estimate(_ model: String) -> String {
        guard let cost = estimates[model] else { return "Cost per recap appears after your first recaps." }
        return Self.perRecap(cost).prefix(1).uppercased() + Self.perRecap(cost).dropFirst() + "."
    }
    /// `provider` names whose pauses a change clears: this list's vendor unless given.
    private func changed(_ change: String, provider: ProcessingProvider? = nil, model changedModel: String? = nil) {
        NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil,
            userInfo: ["change": change, "provider": (provider ?? vendor).rawValue, "model": changedModel ?? model])
    }
}

/// Settings' old Claude section, now one row into the AI screen until SO-A's top level replaces it.
struct ClaudeSettingsSection: View {
    @ObservedObject var provider: ProviderSettings
    @ObservedObject var model: ClaudeSettings
    var estimates: [String: String] = [:]
    var body: some View {
        Section {
            NavigationLink { AISettingsScreen(provider: provider, claude: model) } label: {
                LabeledContent("AI", value: provider.onDeviceOnly ? "On-Device" : AIModels.title(model: model.model))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .claudeProviderNotice)) { _ in model.refresh() }
    }
}

struct ClaudeNoticeBanner: ViewModifier {
    @State private var notice: String?
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top) {
            if let notice {
                HStack(alignment: .top) {
                    Label(notice, systemImage: "exclamationmark.triangle.fill").font(.subheadline)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { self.notice = nil }.labelStyle(.iconOnly)
                }.padding().glassEffect(.regular, in: .rect)
            }
        }.onReceive(NotificationCenter.default.publisher(for: .claudeProviderNotice)) { message in
            // Successes are logged in Settings but never shown here.
            guard message.userInfo?[ClaudeAccounts.bannerKey] as? Bool != false else { return }
            notice = message.object as? String
        }
    }
}

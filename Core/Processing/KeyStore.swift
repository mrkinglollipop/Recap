import Foundation
import Security

enum ProcessingProvider: String, CaseIterable, Codable, Identifiable {
    case xai, openrouter, anthropic, openai
    /// GEM1: Google's Gemini uses the owner's Gemini API keys.
    case google
    case ownModel = "own_model"
    /// Cloud menus and provider-account sweeps still list just the existing vendors.
    static let allCases: [Self] = [.xai, .openrouter, .anthropic, .openai, .google]
    /// DEF1 + R175 (SO-B): recaps and questions always use Claude (`JobSettings.current`), so a saved
    /// Claude key means Claude Opus unless the owner picked another model (Fable 5.2 is one, FABLE1). A missing or
    /// obsolete Claude id resolves to Opus 5.5; questions default to "Same as Recaps".
    func selectedModel(defaults: AccountSettings, ask: Bool = false) -> String {
        if self == .anthropic { return ask ? ClaudePreferences.askModel(defaults) : ClaudePreferences.model(defaults) }
        if self == .openai || self == .google { return ask ? AIPreferences.askModel(defaults) : AIPreferences.model(defaults) }
        return defaults.string(forKey: ask ? (self == .openrouter ? "ask.model" : "ask.model.\(rawValue)") : "processing.model.\(rawValue)") ?? defaultModel
    }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .anthropic: return "Claude"
        case .openai: return "OpenAI"
        case .google: return "Google"
        case .ownModel: return "Your Own Model"
        case .xai: return "xAI"
        case .openrouter: return "OpenRouter"
        }
    }
    var defaultModel: String {
        switch self {
        case .anthropic: return "claude-opus-5-5"
        case .openai: return "gpt-6.2-sol"
        case .google: return "gemini-4-hydrogen"
        case .ownModel: return "Your Own Model"
        case .xai: return "grok-4.7"
        case .openrouter: return "x-ai/grok-4.7"
        }
    }
    /// The vendors that keep an ordered list of accounts (R175, GPT1, GEM1).
    var hasAccounts: Bool { self == .anthropic || self == .openai || self == .google }
}

enum KeyStoreError: Error, Equatable, LocalizedError {
    case emptyKey, invalidKey, missingEntitlement, unavailable(OSStatus), invalidData
    static func status(_ status: OSStatus) -> KeyStoreError {
        status == errSecMissingEntitlement ? .missingEntitlement : .unavailable(status)
    }
    var errorDescription: String? {
        switch self {
        case .emptyKey: return "Enter an API key."
        case .invalidKey: return "API keys cannot contain spaces or control characters."
        case .missingEntitlement: return "This app cannot access Keychain. Use a signed build on your iPhone."
        case .unavailable: return "Keychain is unavailable. Unlock your device and try again."
        case .invalidData: return "The saved key could not be read. Save it again."
        }
    }
}

enum ProviderKeyValidation {
    static func normalized(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw KeyStoreError.emptyKey }
        guard !trimmed.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }) else { throw KeyStoreError.invalidKey }
        return trimmed
    }
}

protocol ProviderKeyStoring {
    func save(_ key: String, for provider: ProcessingProvider) throws
    func read(for provider: ProcessingProvider) throws -> String?
    func contains(_ provider: ProcessingProvider) throws -> Bool
    func delete(for provider: ProcessingProvider) throws
    func saveClaude(_ key: String, account: String) throws
    func readClaude(account: String) throws -> String?
    func containsClaude(account: String) throws -> Bool
    func deleteClaude(account: String) throws
    func saveOpenAI(_ key: String, account: String) throws
    func readOpenAI(account: String) throws -> String?
    func containsOpenAI(account: String) throws -> Bool
    func deleteOpenAI(account: String) throws
    func saveGoogle(_ key: String, account: String) throws
    func readGoogle(account: String) throws -> String?
    func containsGoogle(account: String) throws -> Bool
    func deleteGoogle(account: String) throws
}

/// Provider keys follow the owner through a phone switch. Each key is a synchronizable iCloud Keychain item,
/// `AfterFirstUnlock` (a synchronizable item cannot use a `ThisDeviceOnly` class, and those items do not
/// migrate between devices). iCloud Keychain is end-to-end encrypted by Apple; a key never goes to Recap's
/// server this way. `migrateToICloudKeychain()` moves legacy device-only items on launch. If a synced write
/// fails, the key is kept on this iPhone only.
/// Updating or deleting a synced item changes it on every device of that Apple Account (Apple, kSecAttrSynchronizable).
/// No value is ever logged, printed or stored outside Keychain.
struct KeyStore: ProviderKeyStoring {
    let service: String
    private let secItems: any ArchiveSecItemAccess
    init(service: String = "recap.provider-key", secItems: any ArchiveSecItemAccess = SystemArchiveSecItems()) {
        self.service = service; self.secItems = secItems
    }
    /// `synced` nil matches both the synced and the device-only item (`kSecAttrSynchronizableAny`).
    func query(for provider: ProcessingProvider, synced: Bool? = nil) -> [String: Any] {
        Self.query(service: service, account: provider.rawValue, synced: synced)
    }
    private static func query(service: String, account: String, synced: Bool?) -> [String: Any] {
        let sync: Any
        if let synced { sync = synced } else { sync = kSecAttrSynchronizableAny }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service, kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: sync]
    }
    func save(_ key: String, for provider: ProcessingProvider) throws {
        let data = Data(try ProviderKeyValidation.normalized(key).utf8)
        if Self.write(data, service: service, account: provider.rawValue, synced: true, secItems: secItems) == errSecSuccess {
            // Reads prefer the device-only item, so an older one must go once the synced item holds the new key.
            let removed = secItems.delete(query(for: provider, synced: false))
            guard removed == errSecSuccess || removed == errSecItemNotFound else { throw KeyStoreError.status(removed) }
            return
        }
        // iCloud Keychain refused the item: keep the key on this iPhone only.
        let status = Self.write(data, service: service, account: provider.rawValue, synced: false, secItems: secItems)
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
    }
    private static func write(_ data: Data, service: String, account: String, synced: Bool,
                              secItems: any ArchiveSecItemAccess) -> OSStatus {
        let base = query(service: service, account: account, synced: synced)
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String:
            synced ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = secItems.update(base, attributes: attributes)
        if status == errSecItemNotFound {
            status = secItems.add(base.merging(attributes) { _, new in new })
            // Another device's copy can arrive between the update and the add.
            if status == errSecDuplicateItem { status = secItems.update(base, attributes: attributes) }
        }
        return status
    }
    private static func readData(service: String, account: String, synced: Bool, secItems: any ArchiveSecItemAccess) throws -> Data? {
        var query = query(service: service, account: account, synced: synced)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = secItems.copyMatching(query, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
        guard let data = result as? Data else { throw KeyStoreError.invalidData }
        return data
    }
    func read(for provider: ProcessingProvider) throws -> String? {
        // Both kinds are read: a device-only item (not yet moved, or saved while iCloud Keychain refused) wins,
        // because it is this iPhone's newest save; otherwise the synced item, which a new iPhone receives.
        guard let data = try Self.readData(service: service, account: provider.rawValue, synced: false, secItems: secItems)
                ?? Self.readData(service: service, account: provider.rawValue, synced: true, secItems: secItems) else { return nil }
        guard let key = String(data: data, encoding: .utf8) else { throw KeyStoreError.invalidData }
        return key
    }
    func contains(_ provider: ProcessingProvider) throws -> Bool {
        // Never fetch the value to populate a saved/not-saved label.
        var query = query(for: provider)
        query[kSecReturnAttributes as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = secItems.copyMatching(query, result: &result)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
        return true
    }
    /// Removes both copies. The synced one is removed on every device of that Apple Account: the owner removed the key.
    func delete(for provider: ProcessingProvider) throws {
        let status = secItems.delete(query(for: provider))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError.status(status) }
    }

    /// Account deletion: every provider key of this store, both kinds, including the per-account `service.*` items
    /// (the synced ones go from every device of that Apple Account). Throws if the list cannot be read or a delete fails,
    /// so the eraser reports it instead of leaving keys behind silently.
    func deleteEveryKey() throws {
        var failure: OSStatus?
        for (itemService, account) in try storedItems(synced: nil) {
            let status = secItems.delete(Self.query(service: itemService, account: account, synced: nil))
            if status != errSecSuccess && status != errSecItemNotFound { failure = failure ?? status }
        }
        if let failure { throw KeyStoreError.status(failure) }
    }

    /// (service, account) of this store's items, never their values.
    func allAIKeysAbsent() throws -> Bool { try storedItems(synced: nil, checkingAbsence: true).isEmpty }

    private func storedItems(synced: Bool?, checkingAbsence: Bool = false) throws -> [(String, String)] {
        let sync: Any
        if let synced { sync = synced } else { sync = kSecAttrSynchronizableAny }
        let list: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrSynchronizable as String: sync,
                                   kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = secItems.copyMatching(list, result: &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
        guard let found = result as? [[String: Any]] else { throw KeyStoreError.invalidData }
        return found.compactMap { item in
            guard let itemService = item[kSecAttrService as String] as? String else { return nil }
            if checkingAbsence, itemService == DictationKeyStore.service || itemService == service || itemService.hasPrefix(service + ".") { return (itemService, "") }
            guard itemService == service || itemService.hasPrefix(service + "."),
                  let account = item[kSecAttrAccount as String] as? String,
                  ProcessingProvider(rawValue: account) != nil else { return nil }
            return (itemService, account)
        }
    }

    /// Launch step: every device-only provider key of this store (`service` and its per-account `service.*` items)
    /// becomes a synced item. It only ever adds: a synced item that is already there (saved on another device after
    /// its update) is never overwritten. The old item is deleted only once the synced copy reads back with the same
    /// bytes; a different synced value keeps both, and this iPhone goes on reading its own device-only key until the
    /// owner saves one. Any failure leaves the device-only item for the next launch. Returns the number moved.
    @discardableResult func migrateToICloudKeychain() -> Int {
        guard let items = try? storedItems(synced: false) else { return 0 }
        var moved = 0
        for (itemService, account) in items {
            guard let local = try? Self.readData(service: itemService, account: account, synced: false, secItems: secItems) else { continue }
            let attributes: [String: Any] = [kSecValueData as String: local, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
            let added = secItems.add(Self.query(service: itemService, account: account, synced: true).merging(attributes) { _, new in new })
            guard added == errSecSuccess || added == errSecDuplicateItem,
                  let copy = try? Self.readData(service: itemService, account: account, synced: true, secItems: secItems),
                  copy == local else { continue }
            let removed = secItems.delete(Self.query(service: itemService, account: account, synced: false))
            if removed == errSecSuccess || removed == errSecItemNotFound { moved += 1 }
        }
        return moved
    }
}

// Defaults keep existing injected stores source-compatible; account-aware fakes override these.
extension ProviderKeyStoring {
    func saveClaude(_ key: String, account: String) throws { try save(key, for: .anthropic) }
    func readClaude(account: String) throws -> String? { account == "1" ? try read(for: .anthropic) : nil }
    func containsClaude(account: String) throws -> Bool { account == "1" ? try contains(.anthropic) : false }
    func deleteClaude(account: String) throws { try delete(for: .anthropic) }
    // GPT1: injected stores without per-account OpenAI support keep one key per account id.
    func saveOpenAI(_ key: String, account: String) throws { try save(key, for: .openai) }
    func readOpenAI(account: String) throws -> String? { try read(for: .openai) }
    func containsOpenAI(account: String) throws -> Bool { try contains(.openai) }
    func deleteOpenAI(account: String) throws { try delete(for: .openai) }
    func saveGoogle(_ key: String, account: String) throws { try save(key, for: .google) }
    func readGoogle(account: String) throws -> String? { try read(for: .google) }
    func containsGoogle(account: String) throws -> Bool { try contains(.google) }
    func deleteGoogle(account: String) throws { try delete(for: .google) }
    /// One account's key for a vendor with an account list (Claude, OpenAI or Google).
    func saveAccountKey(_ key: String, account: String, vendor: ProcessingProvider) throws {
        switch vendor {
        case .openai: try saveOpenAI(key, account: account)
        case .google: try saveGoogle(key, account: account)
        default: try saveClaude(key, account: account)
        }
    }
    func readAccountKey(account: String, vendor: ProcessingProvider) throws -> String? {
        switch vendor {
        case .openai: return try readOpenAI(account: account)
        case .google: return try readGoogle(account: account)
        default: return try readClaude(account: account)
        }
    }
    func containsAccountKey(account: String, vendor: ProcessingProvider) throws -> Bool {
        switch vendor {
        case .openai: return try containsOpenAI(account: account)
        case .google: return try containsGoogle(account: account)
        default: return try containsClaude(account: account)
        }
    }
    func deleteAccountKey(account: String, vendor: ProcessingProvider) throws {
        switch vendor {
        case .openai: try deleteOpenAI(account: account)
        case .google: try deleteGoogle(account: account)
        default: try deleteClaude(account: account)
        }
    }
}
extension KeyStore {
    private func claudeStore(_ account: String) -> KeyStore { KeyStore(service: service + ".claude." + account, secItems: secItems) }
    func saveClaude(_ key: String, account: String) throws { try claudeStore(account).save(key, for: .anthropic) }
    func readClaude(account: String) throws -> String? { try claudeStore(account).read(for: .anthropic) }
    func containsClaude(account: String) throws -> Bool { try claudeStore(account).contains(.anthropic) }
    func deleteClaude(account: String) throws { try claudeStore(account).delete(for: .anthropic) }
    private func openAIStore(_ account: String) -> KeyStore { KeyStore(service: service + ".openai." + account, secItems: secItems) }
    func saveOpenAI(_ key: String, account: String) throws { try openAIStore(account).save(key, for: .openai) }
    func readOpenAI(account: String) throws -> String? { try openAIStore(account).read(for: .openai) }
    func containsOpenAI(account: String) throws -> Bool { try openAIStore(account).contains(.openai) }
    func deleteOpenAI(account: String) throws { try openAIStore(account).delete(for: .openai) }
    private func googleStore(_ account: String) -> KeyStore { KeyStore(service: service + ".google." + account, secItems: secItems) }
    func saveGoogle(_ key: String, account: String) throws { try googleStore(account).save(key, for: .google) }
    func readGoogle(account: String) throws -> String? { try googleStore(account).read(for: .google) }
    func containsGoogle(account: String) throws -> Bool { try googleStore(account).contains(.google) }
    func deleteGoogle(account: String) throws { try googleStore(account).delete(for: .google) }
}

import Foundation
import Security

/// Never interpolate or reflect a profile in diagnostic output.
struct OwnModelProfile: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let id: UUID
    let endpoint: OwnModelEndpoint
    let model: OwnModelDescription
    let key: String?

    var description: String { "Personal model configuration (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Settings contain only an opaque choice. Keeping that choice separate is important: if this
/// iPhone's Keychain is locked or somebody restored settings onto a new phone, the saved route
/// still blocks paid or hosted fallback. The address, model and access key live in one local item.
struct OwnModelSelection: @unchecked Sendable {
    static let settingKey = "processing.ownModel.selection"
    static let service = "recap.own-model"
    static let changed = Notification.Name("recap.ownModel.changed")

    private let defaults: AccountSettings
    private let items: any ArchiveSecItemAccess

    init(defaults: AccountSettings, items: any ArchiveSecItemAccess = SystemArchiveSecItems()) {
        self.defaults = defaults
        self.items = items
    }

    static let modelPrefix = "own-model:"
    static func modelID(_ id: UUID) -> String { modelPrefix + id.uuidString }
    static func isModelID(_ model: String) -> Bool {
        model.hasPrefix(modelPrefix) && UUID(uuidString: String(model.dropFirst(modelPrefix.count))) != nil
    }

    var id: UUID? { defaults.string(forKey: Self.settingKey).flatMap(UUID.init(uuidString:)) }

    @discardableResult
    func activate(endpoint: OwnModelEndpoint, model: OwnModelDescription, key: String?) throws -> UUID {
        let prior = id
        let next = UUID()
        let normalized = try key.map(ProviderKeyValidation.normalized)
        let data = try JSONEncoder().encode(Saved(address: endpoint.base.absoluteString, model: model, key: normalized))
        var attributes = Self.query(id: next)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = items.add(attributes)
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
        guard defaults.set(next.uuidString, forKey: Self.settingKey) else {
            try? remove(next)
            throw OwnModelError.settingsUnavailable
        }
        if let prior { try? remove(prior) }
        NotificationCenter.default.post(name: Self.changed, object: defaults)
        return next
    }

    func deactivate() throws {
        guard let current = id else { return }
        guard defaults.removeObject(forKey: Self.settingKey) else { throw OwnModelError.settingsUnavailable }
        try? remove(current)
        NotificationCenter.default.post(name: Self.changed, object: defaults)
    }

    func profile() throws -> OwnModelProfile? {
        guard let selected = id else { return nil }
        var query = Self.query(id: selected)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = items.copyMatching(query, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
        guard let data = result as? Data, let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
            throw KeyStoreError.invalidData
        }
        return try OwnModelProfile(id: selected, endpoint: OwnModelEndpoint(saved.address), model: saved.model, key: saved.key)
    }

    static func erase(items: any ArchiveSecItemAccess) throws {
        let status = items.delete(query())
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError.status(status) }
    }

    private func remove(_ id: UUID) throws {
        let status = items.delete(Self.query(id: id))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError.status(status) }
    }

    private static func query(id: UUID? = nil) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        if let id { query[kSecAttrAccount as String] = id.uuidString }
        return query
    }

    private struct Saved: Codable {
        let address: String
        let model: OwnModelDescription
        let key: String?
    }
}
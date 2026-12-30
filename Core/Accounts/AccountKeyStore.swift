import Foundation
import Security

/// Registry ordinals are durable alongside each secret, including after a server restore.
struct StoredAccountKey: Codable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let accountID: String
    let keyID: String
    let ordinal: UInt8
    let bytes: Data
    var description: String { "Account key (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Key items are add-only. The only narrow removal is for a local candidate.
protocol AccountKeyStoring {
    func addSynced(_ key: StoredAccountKey) throws
    func addDevice(_ key: StoredAccountKey) throws
    func addCandidate(_ key: StoredAccountKey) throws
    func readKey(accountID: String, keyID: String) throws -> StoredAccountKey?
    func keys(accountID: String) throws -> [StoredAccountKey]
    func candidates(accountID: String) throws -> [StoredAccountKey]
    func deleteCandidate(accountID: String, keyID: String) throws
    func addProfileID(_ id: String) throws
    func readProfileID() throws -> String?
    func replaceR2KeyPair(_ pair: R2KeyPair) throws
    func readR2KeyPair() throws -> R2KeyPair?
}

struct AccountKeyStore: AccountKeyStoring {
    private let items: any ArchiveSecItemAccess
    private let service: String
    init(service: String = "recap.archive-key", items: any ArchiveSecItemAccess = SystemArchiveSecItems()) {
        self.items = items; self.service = service
    }
    func addSynced(_ key: StoredAccountKey) throws { try add(key, kind: .synced) }
    func addDevice(_ key: StoredAccountKey) throws { try add(key, kind: .device) }
    func addCandidate(_ key: StoredAccountKey) throws { try add(key, kind: .candidate) }
    func readKey(accountID: String, keyID: String) throws -> StoredAccountKey? {
        try read(accountID: accountID, keyID: keyID, kind: .device) ?? read(accountID: accountID, keyID: keyID, kind: .synced)
    }
    func keys(accountID: String) throws -> [StoredAccountKey] {
        let device = try list(accountID: accountID, kind: .device)
        let synced: [StoredAccountKey]
        do { synced = try list(accountID: accountID, kind: .synced) }
        catch let error as ArchiveKeychainError where error.syncUnavailable && !device.isEmpty {
            // Keep using known local keys when Keychain sync is unavailable.
            // Without a local key, propagate the error; never mistake it for an empty account.
            return device
        }
        return device + synced.filter { key in !device.contains { $0.keyID == key.keyID } }
    }
    /// Destructive callers must never treat a temporarily unavailable synchronized namespace as complete.
    func strictKeys(accountID: String) throws -> [StoredAccountKey] {
        let device = try list(accountID: accountID, kind: .device)
        let synced = try list(accountID: accountID, kind: .synced)
        return device + synced.filter { key in !device.contains { $0.keyID == key.keyID } }
    }

    func recoveryStatus(accountID: String, keyID: String) -> ArchiveKeyRecoveryStatus {
        do {
            let local = try read(accountID: accountID, keyID: keyID, kind: .device)
            do {
                guard let synced = try read(accountID: accountID, keyID: keyID, kind: .synced) else {
                    return local == nil ? .missing : .deviceOnly
                }
                if let local, local.ordinal != synced.ordinal || !ArchiveIdentity.constantTimeEqual(local.bytes, synced.bytes) {
                    return .conflict
                }
                return .syncRequested
            } catch { return local == nil ? .unavailable : .deviceOnly }
        } catch { return .unavailable }
    }
    func candidates(accountID: String) throws -> [StoredAccountKey] { try list(accountID: accountID, kind: .candidate) }
    func deleteCandidate(accountID: String, keyID: String) throws {
        // Read binds the globally random candidate id to its account before removal.
        guard try read(accountID: accountID, keyID: keyID, kind: .candidate) != nil else { return }
        defer { AccountKeyWrites.bump() }
        let status = items.delete(query(name: AccountKeyItem.name(accountID, keyID, .candidate), synced: false))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
    }
    func addProfileID(_ id: String) throws { try KeychainStore(service: service, secItems: items).addProfileID(id) }
    func readProfileID() throws -> String? { try KeychainStore(service: service, secItems: items).readProfileID() }
    func replaceR2KeyPair(_ pair: R2KeyPair) throws {
        let normalized = R2KeyPair(accessKeyID: try ProviderKeyValidation.normalized(pair.accessKeyID),
                                  secretAccessKey: try ProviderKeyValidation.normalized(pair.secretAccessKey))
        let q = query(name: "r2-key-pair", synced: true)
        defer { AccountKeyWrites.bump() }
        let attrs: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(normalized),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        var status = items.update(q, attributes: attrs)
        if status == errSecItemNotFound {
            status = items.add(q.merging(attrs) { _, new in new })
            if status == errSecDuplicateItem { status = items.update(q, attributes: attrs) }
        }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }
    func readR2KeyPair() throws -> R2KeyPair? {
        guard let data = try data(name: "r2-key-pair", synced: true) else { return nil }
        guard let pair = try? JSONDecoder().decode(R2KeyPair.self, from: data),
              (try? ProviderKeyValidation.normalized(pair.accessKeyID)) == pair.accessKeyID,
              (try? ProviderKeyValidation.normalized(pair.secretAccessKey)) == pair.secretAccessKey else { throw ArchiveKeychainError.invalidData }
        return pair
    }
    private func query(name: String? = nil, synced: Bool) -> [String: Any] {
        AccountKeyItem.query(service: service, name: name, synced: synced)
    }
    private func data(name: String, synced: Bool) throws -> Data? {
        var q = query(name: name, synced: synced)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = items.copyMatching(q, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let bytes = result as? Data else { throw ArchiveKeychainError.invalidData }
        return bytes
    }
    private func read(accountID: String, keyID: String, kind: AccountKeyItem.Kind) throws -> StoredAccountKey? {
        guard let data = try data(name: AccountKeyItem.name(accountID, keyID, kind), synced: kind == .synced) else { return nil }
        guard let key = try? JSONDecoder().decode(StoredAccountKey.self, from: data) else { throw ArchiveKeychainError.invalidData }
        try AccountKeyItem.validate(key)
        guard key.accountID == accountID, key.keyID == keyID else { throw ArchiveKeychainError.invalidData }
        return key
    }
    private func list(accountID: String, kind: AccountKeyItem.Kind) throws -> [StoredAccountKey] {
        var q = query(synced: kind == .synced)
        q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = items.copyMatching(q, result: &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let attrs = result as? [[String: Any]] else { throw ArchiveKeychainError.invalidData }
        var keys: [StoredAccountKey] = []
        for attr in attrs {
            guard let name = attr[kSecAttrAccount as String] as? String,
                  AccountKeyItem.matches(name, accountID, kind) else { continue }
            guard let data = try data(name: name, synced: kind == .synced) else { throw ArchiveKeychainError.invalidData }
            guard let key = try? JSONDecoder().decode(StoredAccountKey.self, from: data) else { throw ArchiveKeychainError.invalidData }
            try AccountKeyItem.validate(key)
            guard AccountKeyItem.name(key.accountID, key.keyID, kind) == name else { throw ArchiveKeychainError.invalidData }
            if key.accountID == accountID { keys.append(key) }
        }
        return keys.sorted { $0.ordinal < $1.ordinal }
    }
    private func add(_ key: StoredAccountKey, kind: AccountKeyItem.Kind, allowExisting: Bool = true) throws {
        try AccountKeyItem.validate(key)
        let name = AccountKeyItem.name(key.accountID, key.keyID, kind)
        var q = query(name: name, synced: kind == .synced)
        q[kSecValueData as String] = try JSONEncoder().encode(key)
        q[kSecAttrAccessible as String] = kind == .synced ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        defer { AccountKeyWrites.bump() }
        let status = items.add(q)
        // Idempotent retry, never replacement. A different value under the same id is an error.
        if status == errSecDuplicateItem {
            guard allowExisting else { throw ArchiveKeychainError.duplicateItem }
            guard let old = try read(accountID: key.accountID, keyID: key.keyID, kind: kind),
                  old.ordinal == key.ordinal, ArchiveIdentity.constantTimeEqual(old.bytes, key.bytes) else { throw ArchiveKeychainError.invalidData }
        } else if status != errSecSuccess { throw ArchiveKeychainError.status(status) }
    }
}

/// Recovery adds are strict; K2a adoption keeps its equality-checked idempotent retries.
extension AccountKeyStore: RecoveryKeyItems {
    func readKeyBytes(accountID: String, keyID: String) throws -> Data? {
        try readKey(accountID: accountID, keyID: keyID)?.bytes
    }
    func addDevice(accountID: String, keyID: String, ordinal: Int, key: Data) throws {
        try add(recoveryKey(accountID, keyID, ordinal, key), kind: .device, allowExisting: false)
    }
    func addSynced(accountID: String, keyID: String, ordinal: Int, key: Data) throws {
        try add(recoveryKey(accountID, keyID, ordinal, key), kind: .synced, allowExisting: false)
    }
    func addCandidate(accountID: String, keyID: String, ordinal: Int, key: Data) throws {
        try add(recoveryKey(accountID, keyID, ordinal, key), kind: .candidate, allowExisting: false)
    }
    func readCandidate(accountID: String, keyID: String) throws -> Data? {
        try read(accountID: accountID, keyID: keyID, kind: .candidate)?.bytes
    }
    private func recoveryKey(_ accountID: String, _ keyID: String, _ ordinal: Int, _ bytes: Data) throws -> StoredAccountKey {
        guard let ordinal = UInt8(exactly: ordinal), ordinal > 0 else { throw ArchiveKeychainError.invalidData }
        return StoredAccountKey(accountID: accountID, keyID: keyID, ordinal: ordinal, bytes: bytes)
    }
}

private enum AccountKeyItem {
    enum Kind { case synced, device, candidate }
    static func validate(_ key: StoredAccountKey) throws {
        guard !key.accountID.isEmpty, !key.accountID.contains("."), key.accountID.utf8.count <= 128,
              ArchiveIdentity.isValidProfileID(key.keyID), key.ordinal > 0, key.bytes.count == 32 else { throw ArchiveKeychainError.invalidData }
    }
    static func name(_ account: String, _ id: String, _ kind: Kind) -> String {
        kind == .candidate ? "recap.account-key-candidate.\(id)" : "recap.account-key.\(account).\(id)" + (kind == .device ? ".device" : "")
    }
    static func matches(_ name: String, _ account: String, _ kind: Kind) -> Bool {
        if kind == .candidate { return name.hasPrefix("recap.account-key-candidate.") }
        return name.hasPrefix("recap.account-key.\(account).") && name.hasSuffix(".device") == (kind == .device)
    }
    static func query(service: String, name: String?, synced: Bool) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrSynchronizable as String: synced]
        if let name { q[kSecAttrAccount as String] = name }
        return q
    }
}

/// Destructive capability. Only the future account-deletion / local-erase flows construct this.
struct AccountKeyEraser {
    private let items: any ArchiveSecItemAccess
    private let service: String
    private let deviceOnly: Bool
    init(deviceOnly: Bool = false, service: String = "recap.archive-key", items: any ArchiveSecItemAccess = SystemArchiveSecItems()) {
        self.deviceOnly = deviceOnly; self.service = service; self.items = items
    }
    func eraseAll(accountID: String) throws {
        let store = AccountKeyStore(service: service, items: items)
        let keys = try deviceOnly ? store.keys(accountID: accountID) : store.strictKeys(accountID: accountID)
        for key in keys {
            for synced in deviceOnly ? [false] : [false, true] {
                try remove(AccountKeyItem.name(accountID, key.keyID, synced ? .synced : .device), synced: synced)
            }
        }
        for key in try store.candidates(accountID: accountID) { try store.deleteCandidate(accountID: accountID, keyID: key.keyID) }
        try remove("profile-id", synced: false)
        try remove("r2-key-pair", synced: false)
        if !deviceOnly { try remove("r2-key-pair", synced: true) }
    }
    private func remove(_ name: String, synced: Bool) throws {
        defer { AccountKeyWrites.bump() }
        let status = items.delete(AccountKeyItem.query(service: service, name: name, synced: synced))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
    }
}

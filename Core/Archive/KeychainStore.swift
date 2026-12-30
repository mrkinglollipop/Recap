import Foundation
import Security

enum ArchiveKeychainError: Error, Equatable {
    case invalidMasterKey, invalidProfileID, invalidData, duplicateItem
    case missingEntitlement, unavailable(OSStatus)

    var syncUnavailable: Bool {
        switch self {
        case .missingEntitlement, .unavailable: return true
        default: return false
        }
    }

    static func status(_ status: OSStatus) -> Self {
        switch status {
        case errSecDuplicateItem: return .duplicateItem
        case errSecMissingEntitlement: return .missingEntitlement
        default: return .unavailable(status)
        }
    }
}

/// One encoded item ensures replacement can never leave half of an old pair behind.
struct R2KeyPair: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let accessKeyID: String
    let secretAccessKey: String
    var description: String { "R2 credentials (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// No replace/delete operation exists for either installation identity item.
protocol ArchiveKeyStoring {
    func addMasterKey(_ key: Data) throws
    func readMasterKey() throws -> Data?
    func addProfileID(_ id: String) throws
    func readProfileID() throws -> String?
    func replaceR2KeyPair(_ pair: R2KeyPair) throws
    func readR2KeyPair() throws -> R2KeyPair?
}

/// The only boundary to Security; tests supply an isolated in-memory implementation.
protocol ArchiveSecItemAccess {
    func add(_ attributes: [String: Any]) -> OSStatus
    func copyMatching(_ query: [String: Any], result: inout CFTypeRef?) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemArchiveSecItems: ArchiveSecItemAccess {
    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }
    func copyMatching(_ query: [String: Any], result: inout CFTypeRef?) -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, &result)
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// A synchronizable item is eligible for iCloud Keychain, not a server receipt.
/// Security exposes neither the user's Keychain sync switch nor delivery confirmation.
enum ArchiveKeyRecoveryStatus: Equatable {
    case syncRequested, deviceOnly, unavailable, missing, conflict

    var message: String {
        switch self {
        case .syncRequested:
            return "Saved to iCloud Keychain"
        case .deviceOnly:
            return "Your key is saved on this iPhone only. Keep your recovery code to restore on a new iPhone."
        case .unavailable:
            return "Couldn’t check iCloud Keychain. Unlock this iPhone and try again. Keep your recovery code."
        case .missing:
            return "Your key isn’t on this iPhone yet. Give iCloud Keychain a minute, or enter your recovery code."
        case .conflict:
            return "The keys on this iPhone and in iCloud Keychain don’t match. Your existing key is kept. Keep your recovery code."
        }
    }
}

/// The legacy master key syncs; profile/provider items retain their existing policy.
/// No values belong in logs, SQLite, preferences or URLs.
struct KeychainStore: ArchiveKeyStoring {
    private let service: String
    private let secItems: any ArchiveSecItemAccess
    init(service: String = "recap.archive-key", secItems: any ArchiveSecItemAccess = SystemArchiveSecItems()) {
        self.service = service
        self.secItems = secItems
    }

    func addMasterKey(_ key: Data) throws {
        guard key.count == 32 else { throw ArchiveKeychainError.invalidMasterKey }
        // Preserve add-only semantics even when the original has already migrated.
        do {
            if try readMasterKey() != nil { throw ArchiveKeychainError.duplicateItem }
        } catch let error as ArchiveKeychainError where error.syncUnavailable {
            // A refused sync read must not prevent a durable local save. Add is
            // still strict, so an unreadable existing local item cannot be replaced.
        }
        try add(key, account: "master-key")
        _ = migrateMasterKeyToiCloud()
    }
    func readMasterKey() throws -> Data? {
        // Always prefer the original while a migration is incomplete or conflicted.
        guard let key = try read(account: "master-key") ?? read(account: "master-key", synced: true) else { return nil }
        guard key.count == 32 else { throw ArchiveKeychainError.invalidData }
        return key
    }

    /// Retry on launch. Never update either key; delete ONLY the old local item,
    /// after an independent read has proved the synchronizable bytes identical.
    @discardableResult func migrateMasterKeyToiCloud() -> ArchiveKeyRecoveryStatus {
        do {
            guard let local = try read(account: "master-key") else {
                guard let synced = try read(account: "master-key", synced: true) else { return .missing }
                return synced.count == 32 ? .syncRequested : .conflict
            }
            guard local.count == 32 else { return .conflict }
            do {
                var syncedQuery = query(account: "master-key", synced: true)
                syncedQuery[kSecValueData as String] = local
                syncedQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                let status = secItems.add(syncedQuery)
                guard status == errSecSuccess || status == errSecDuplicateItem else { return .deviceOnly }
                guard let saved = try read(account: "master-key", synced: true),
                      ArchiveIdentity.constantTimeEqual(local, saved) else { return .conflict }
                let removed = secItems.delete(query(account: "master-key"))
                guard removed == errSecSuccess || removed == errSecItemNotFound else { return .deviceOnly }
                return .syncRequested
            } catch { return .deviceOnly }
        } catch { return .unavailable }
    }
    func addProfileID(_ id: String) throws {
        let canonical = id.lowercased()
        guard Self.validProfileID(canonical) else { throw ArchiveKeychainError.invalidProfileID }
        try add(Data(canonical.utf8), account: "profile-id")
    }
    func readProfileID() throws -> String? {
        guard let data = try read(account: "profile-id") else { return nil }
        guard let id = String(data: data, encoding: .utf8), Self.validProfileID(id) else {
            throw ArchiveKeychainError.invalidData
        }
        return id
    }
    func replaceR2KeyPair(_ pair: R2KeyPair) throws {
        let normalized = R2KeyPair(accessKeyID: try ProviderKeyValidation.normalized(pair.accessKeyID),
                                   secretAccessKey: try ProviderKeyValidation.normalized(pair.secretAccessKey))
        let attributes = attributes(try JSONEncoder().encode(normalized))
        // Update the entire item atomically, removing both old values without a delete/add gap.
        var status = secItems.update(query(account: "r2-key-pair"), attributes: attributes)
        if status == errSecItemNotFound {
            status = secItems.add(query(account: "r2-key-pair").merging(attributes) { _, new in new })
            // Another writer may have added it between update and add. Still replace as one pair.
            if status == errSecDuplicateItem {
                status = secItems.update(query(account: "r2-key-pair"), attributes: attributes)
            }
        }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }
    func readR2KeyPair() throws -> R2KeyPair? {
        guard let data = try read(account: "r2-key-pair") else { return nil }
        guard let pair = try? JSONDecoder().decode(R2KeyPair.self, from: data),
              let access = try? ProviderKeyValidation.normalized(pair.accessKeyID), access == pair.accessKeyID,
              let secret = try? ProviderKeyValidation.normalized(pair.secretAccessKey), secret == pair.secretAccessKey else {
            throw ArchiveKeychainError.invalidData
        }
        return pair
    }

    private static func validProfileID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func query(account: String, synced: Bool = false) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: synced]
    }
    private func attributes(_ data: Data) -> [String: Any] {
        [kSecValueData as String: data,
         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    }
    private func add(_ data: Data, account: String) throws {
        let status = secItems.add(query(account: account).merging(attributes(data)) { _, new in new })
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }
    private func read(account: String, synced: Bool = false) throws -> Data? {
        var query = query(account: account, synced: synced)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = secItems.copyMatching(query, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = result as? Data else { throw ArchiveKeychainError.invalidData }
        return data
    }
}

import CryptoKit
import Foundation
import Security

/// A single installation secret, readable during background work after the first unlock.
struct ServerFirstRecapSecretStore {
    private let items: any ArchiveSecItemAccess

    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.first-recap",
         kSecAttrAccount as String: "request-authentication", kSecAttrSynchronizable as String: false]
    }

    func read() throws -> SymmetricKey? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = items.copyMatching(query, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = result as? Data, data.count == 32 else { throw ArchiveKeychainError.invalidData }
        return SymmetricKey(data: data)
    }

    func loadOrCreate() throws -> SymmetricKey {
        if let saved = try read() { return saved }
        let key = SymmetricKey(size: .bits256)
        var attributes = query
        attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = items.add(attributes)
        if status == errSecDuplicateItem, let saved = try read() { return saved }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        return key
    }

    enum Purpose: String { case credential, envelope }

    static func authenticationKey(_ secret: SymmetricKey, for purpose: Purpose) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data(), info: Data(("recap.first-recap." + purpose.rawValue).utf8),
                               outputByteCount: 32)
    }
}

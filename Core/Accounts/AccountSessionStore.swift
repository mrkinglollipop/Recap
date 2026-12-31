import Foundation
import Security

/// One atomic device-only Keychain item. No account credential is mirrored into the database or preferences.
struct AccountSession: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let token: String
    let accountID: String
    let appleUser: String
    let created: Bool
    /// Set only for a hosted enrollment session, so sign-out and session revocation reach the server that issued it.
    var issuingOrigin: URL? = nil
    var description: String { "Recap session" }
    var debugDescription: String { description }
}
protocol AccountSessionStoring {
    func read() throws -> AccountSession?
    func save(_ session: AccountSession) throws
    func remove() throws
}
struct AccountSessionStore: AccountSessionStoring {
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.session",
         kSecAttrAccount as String: "session", kSecAttrSynchronizable as String: false]
    }
    func read() throws -> AccountSession? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = items.copyMatching(q, result: &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = found as? Data else { throw ArchiveKeychainError.invalidData }
        return try JSONDecoder().decode(AccountSession.self, from: data)
    }
    func save(_ session: AccountSession) throws {
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(session),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = items.update(query, attributes: attributes)
        if status == errSecItemNotFound { status = items.add(query.merging(attributes) { _, new in new }) }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        if items is SystemArchiveSecItems { ServerFirstRecapPilot.shared.reset() }
    }
    func remove() throws {
        let status = items.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
        if items is SystemArchiveSecItems { ServerFirstRecapPilot.shared.reset() }
    }
}

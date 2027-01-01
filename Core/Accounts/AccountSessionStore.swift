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
    var ordinaryAccountSession: AccountSession? { issuingOrigin == nil ? self : nil }
    var description: String { "Recap session" }
    var debugDescription: String { description }
}
protocol AccountSessionStoring {
    func read() throws -> AccountSession?
    func save(_ session: AccountSession) throws
    func remove() throws
    func retainedIssuingOrigin() throws -> URL?
    func retainIssuingOrigin(_ origin: URL) throws
}
struct AccountSessionStore: AccountSessionStoring {
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.session",
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }
    private func read(_ account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = items.copyMatching(q, result: &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = found as? Data else { throw ArchiveKeychainError.invalidData }
        return data
    }
    private func save(_ data: Data, account: String) throws {
        let q = query(account)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = items.update(q, attributes: attributes)
        if status == errSecItemNotFound { status = items.add(q.merging(attributes) { _, new in new }) }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }
    func read() throws -> AccountSession? {
        try read("session").map { try JSONDecoder().decode(AccountSession.self, from: $0) }
    }
    func save(_ session: AccountSession) throws {
        try save(JSONEncoder().encode(session), account: "session")
        if items is SystemArchiveSecItems { ServerFirstRecapPilot.shared.reset() }
    }
    /// Keep the account server, not its bearer, after hosted-only deletion and sign-out.
    /// Full local erasure clears both items through the existing `recap.session` service pass.
    func retainedIssuingOrigin() throws -> URL? {
        guard let data = try read("issuer") else { return nil }
        guard let raw = String(data: data, encoding: .utf8), let host = RecapServerChoice.normalized(raw),
              let url = URL(string: "https://" + host) else { throw ArchiveKeychainError.invalidData }
        return url
    }
    func retainIssuingOrigin(_ origin: URL) throws {
        try save(Data(origin.absoluteString.utf8), account: "issuer")
    }
    func remove() throws {
        let status = items.delete(query("session"))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
        if items is SystemArchiveSecItems { ServerFirstRecapPilot.shared.reset() }
    }
}

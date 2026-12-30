import Foundation
import Security

/// The Recap server this iPhone's account uses when it is not the one the build names (Info.plist RecapServerURL).
/// Someone who installs the owner's build can sign in to a server they run. The choice is made only before sign-in
/// and kept in the Keychain beside the session (same accessibility, this device only), so a reinstall that keeps the
/// session also keeps its server: a saved session is never sent to a different server.
struct RecapServerChoiceStore {
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.server",
         kSecAttrAccount as String: "host", kSecAttrSynchronizable as String: false]
    }
    /// The chosen host (and port, if any), or nil for the build's own server.
    func read() throws -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = items.copyMatching(q, result: &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = found as? Data, let host = String(data: data, encoding: .utf8),
              RecapServerChoice.normalized(host) == host else { throw ArchiveKeychainError.invalidData }
        return host
    }
    func save(_ host: String?) throws {
        guard let host else {
            let status = items.delete(query)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(host.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = items.update(query, attributes: attributes)
        if status == errSecItemNotFound { status = items.add(query.merging(attributes) { _, new in new }) }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }
}

enum RecapServerChoice {
    /// What the Keychain says. `unreadable` (locked since restart, or a damaged item) fails closed: account calls go
    /// to an address that never resolves rather than to the build's server, and the read is tried again next time.
    enum State: Equatable { case build, chosen(String), unreadable }
    private static let lock = NSLock()
    private static var loaded: State?

    static var state: State {
        lock.lock(); defer { lock.unlock() }
        if let loaded { return loaded }
        // Unit tests run in a host whose Keychain refuses reads; they start on the build's server like a fresh
        // install, and a test that chooses a server goes through `set`.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { loaded = .build; return .build }
        do {
            let value: State = try RecapServerChoiceStore().read().map { State.chosen($0) } ?? State.build
            loaded = value
            return value
        } catch { return .unreadable }
    }
    /// The chosen host, or nil for the build's own server (or while the choice can't be read).
    static var host: String? { if case .chosen(let host) = state { return host }; return nil }

    /// Saves the choice (nil: the build's own server). Callers allow this only while signed out.
    static func set(_ host: String?, store: RecapServerChoiceStore = RecapServerChoiceStore()) throws {
        lock.lock(); defer { lock.unlock() }
        try store.save(host)
        loaded = host.map { State.chosen($0) } ?? State.build
    }

    /// What a person typed, as "host" or "host:port": https only, no account, path, query or fragment.
    /// Nil when it is not such an address. "https://" may be left out.
    static func normalized(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while text.hasSuffix("/") { text.removeLast() }
        if !text.contains("://") { text = "https://" + text }
        guard text.allSatisfy(\.isASCII), let parts = URLComponents(string: text), parts.scheme == "https",
              let host = parts.host, host.count <= 253, parts.user == nil, parts.password == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil else { return nil }
        // A DNS name of two or more labels: letters, digits and inner hyphens, 1-63 each, and a top-level label
        // that isn't all digits (no IPv4 literals or their odd spellings).
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ label in
                  (1...63).contains(label.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                      && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }), let top = labels.last, !top.allSatisfy(\.isNumber) else { return nil }
        guard let port = parts.port, port != 443 else { return host }
        guard (1...65535).contains(port) else { return nil }
        return host + ":" + String(port)
    }
}

/// Before a typed server is used: is a Recap server answering there? `GET /v1/health` must return 200 with
/// `{"ok": true}`. Nothing about the account is sent.
struct RecapServerCheck {
    let http: any AccountHTTPTransport
    init(http: any AccountHTTPTransport = AccountURLSession(timeout: 10)) { self.http = http }
    func answers(host: String) async -> Bool {
        guard let url = URL(string: "https://" + host + "/v1/health") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        guard let (data, response) = try? await http.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return body["ok"] as? Bool == true
    }
}

import Foundation

struct AppleNonce: Decodable { let nonce: String; let expiresAt: Int64 }
struct AppleSignInBody: Encodable {
    let identityToken: String
    let nonce: String
    let user: String
    let authorizationCode: String
    let deviceLabel: String
    /// Present only during invitation enrollment. Ordinary sign-in requests keep the same JSON they always had.
    let inviteCode: String?
    /// Bound to the Apple-verified account before the server spends a replacement invitation.
    let expectedAccountId: String?

    init(identityToken: String, nonce: String, user: String, authorizationCode: String, deviceLabel: String,
         inviteCode: String? = nil, expectedAccountId: String? = nil) {
        self.identityToken = identityToken
        self.nonce = nonce
        self.user = user
        self.authorizationCode = authorizationCode
        self.deviceLabel = deviceLabel
        self.inviteCode = inviteCode
        self.expectedAccountId = expectedAccountId
    }
}
struct AppleSignInReply: Decodable { let token: String; let accountId: String; let created: Bool }

protocol AccountTransport {
    func nonce() async throws -> AppleNonce
    func signIn(_ body: AppleSignInBody) async throws -> AppleSignInReply
    func endSession(token: String) async throws
}
protocol AccountHTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}
struct AccountURLSession: AccountHTTPTransport {
    private let session: URLSession
    init(timeout: TimeInterval? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = timeout ?? 30
        if let timeout { configuration.timeoutIntervalForResource = timeout }
        session = URLSession(configuration: configuration, delegate: NoAccountRedirects(), delegateQueue: nil)
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try AccountConfiguration.requireReachableServer(request)
        return try await session.data(for: request)
    }
    func download(for request: URLRequest, into target: URL) async throws -> URLResponse {
        try AccountConfiguration.requireReachableServer(request)
        let (temp, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temp) }
        try ArchiveFiles.directory(target.deletingLastPathComponent())
        try FileManager.default.setAttributes([.protectionKey: ArchiveFiles.protection], ofItemAtPath: temp.path)
        guard rename(temp.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return response
    }
}
private final class NoAccountRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
enum AccountError: Error { case response, signupsClosed, inviteInvalid, deletionInProgress, expiredNonce, missingCredential, cancelled, differentAccount, unavailable, busy, invalidName }

struct RecapAccountTransport: AccountTransport {
    private struct SignInFailure: Decodable { let error: String }
    /// Read at each request: the server can be chosen on the sign-in page after this transport was made.
    var baseURL: URL { pinnedURL ?? selectedServer() }
    private let pinnedURL: URL?
    private let selectedServer: () -> URL
    let http: any AccountHTTPTransport
    init(baseURL: URL? = nil, http: any AccountHTTPTransport = AccountURLSession(),
         selectedServer: @escaping () -> URL = { AccountConfiguration.serverURL }) {
        self.pinnedURL = baseURL; self.http = http; self.selectedServer = selectedServer
    }
    private func send(_ path: String, method: String = "POST", body: Data? = nil, token: String? = nil) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw AccountError.response }
        if path == "v1/auth/apple", (response.statusCode == 401 || response.statusCode == 409) {
            let error = (try? JSONDecoder().decode(SignInFailure.self, from: data))?.error
            if response.statusCode == 401 && error == "apple-signups-closed" { throw AccountError.signupsClosed }
            if response.statusCode == 401 && error == "invite-invalid" { throw AccountError.inviteInvalid }
            if response.statusCode == 409 && error == "different-account" { throw AccountError.differentAccount }
            if response.statusCode == 409 && error == "deletion-in-progress" { throw AccountError.deletionInProgress }
        }
        guard (200..<300).contains(response.statusCode) || (method == "DELETE" && response.statusCode == 401) else { throw AccountError.response }
        return data
    }
    func nonce() async throws -> AppleNonce {
        try JSONDecoder().decode(AppleNonce.self, from: await send("v1/auth/apple/nonce"))
    }
    func signIn(_ body: AppleSignInBody) async throws -> AppleSignInReply {
        try JSONDecoder().decode(AppleSignInReply.self, from: await send("v1/auth/apple", body: JSONEncoder().encode(body)))
    }
    func endSession(token: String) async throws { _ = try await send("v1/me/sessions/current", method: "DELETE", token: token) }
}

enum AccountConfiguration {
    // The signing capability can ship before the server. All live account, passkey,
    // mirror and Claude-push entry points share this configuration gate.
    static var enabled: Bool { enabled(info: Bundle.main.infoDictionary ?? [:]) }
    static func enabled(info: [String: Any]) -> Bool {
        info["RecapSignInWithApple"] as? Bool == true && info["RecapServerEnabled"] as? Bool == true
    }
    /// Ordinary clients never use a hosted bearer or its issuer. Hosted operations pin their own
    /// origin explicitly; this sentinel also prevents an accidental fallback to a bundled server.
    static var serverURL: URL {
        resolveServerURL(choice: RecapServerChoice.state, bundled: bundledServerURL) {
            try savedSession()?.issuingOrigin
        }
    }

    static func resolveServerURL(choice: RecapServerChoice.State, bundled: URL,
                                 issuingOrigin: () throws -> URL?) -> URL {
        do { guard try issuingOrigin() == nil else { return unreachableServerURL } }
        catch { return unreachableServerURL }
        switch choice {
        case .build: return bundled
        case .chosen(let host): return URL(string: "https://" + host) ?? unreachableServerURL
        case .unreadable: return unreachableServerURL
        }
    }

    static func savedSession(sessions: any AccountSessionStoring = AccountSessionStore(),
                             membership: HostedCloudMembershipStore = HostedCloudMembershipStore()) throws -> AccountSession? {
        guard var session = try sessions.read() else { return nil }
        if session.issuingOrigin == nil, let member = try membership.read(), member.session.token == session.token {
            session.issuingOrigin = member.origin
        }
        return session
    }

    static func ordinarySession() throws -> AccountSession? { try savedSession()?.ordinaryAccountSession }

    static func requireReachableServer(_ request: URLRequest) throws {
        if request.url?.host() == unreachableServerURL.host() { throw AccountError.unavailable }
    }

    /// Reject ordinary account calls locally when the server choice or account is unavailable.
    static let unreachableServerURL = URL(string: "https://server-choice-unreadable.invalid")!
    /// The public app-only configuration uses this placeholder instead of an account server.
    static let placeholderServerHost = "recap.example.com"
    /// The build's own server: "https://" + RECAP_SERVER_HOST (Config/Recap.xcconfig), which is also the passkey
    /// relying party and associated domain.
    static var bundledServerURL: URL {
        URL(string: Bundle.main.object(forInfoDictionaryKey: "RecapServerURL") as? String ?? "https://" + placeholderServerHost)!
    }
    /// False on a server someone chose: passkeys (tied to the build's associated domain) and the build's push key
    /// don't reach it.
    static var usesBundledServer: Bool { RecapServerChoice.state == .build && serverURL == bundledServerURL }
}

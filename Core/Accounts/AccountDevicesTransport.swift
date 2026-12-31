import Foundation

// K4. Shapes are copied from server/recap_server (me.py, app.py `whoami`, oauth.py `/v1/me/connections`, auth.py
// `/v1/me/proof/apple*`) and the server tests, not from the addendum prose.

struct AccountSessionInfo: Decodable, Equatable, Identifiable {
    let id: String
    let deviceLabel: String
    let method: String
    let createdAt: Int64
    let lastUsedAt: Int64
    let current: Bool
    let writer: Bool
}
private struct AccountSessionList: Decodable { let sessions: [AccountSessionInfo] }

/// `method` is `apple` or `passkey` for a session start and null for every other kind.
struct AccountEvent: Decodable, Equatable, Identifiable {
    let id: Int64
    let kind: String
    let at: Int64
    let deviceLabel: String
    let method: String?
}
/// The parts of `GET /v1/me` K4 reads. The reply also carries `epoch` and `methods`, which other slices own.
struct AccountOverview: Decodable, Equatable {
    let accountId: String
    let writer: Bool
    let deletion: AccountDeletionState
    let events: [AccountEvent]
}
/// A Claude connector grant. `lastUsedAt` is never null on the server.
struct AccountConnection: Decodable, Equatable, Identifiable {
    let id: String
    let clientName: String
    let scope: String
    let createdAt: Int64
    let lastUsedAt: Int64
}
private struct AccountConnectionList: Decodable { let connections: [AccountConnection] }

struct AppleProofBody: Encodable, Equatable { let identityToken: String; let nonce: String; let user: String }
private struct EventAck: Encodable { let upTo: Int64 }
private struct ServerError: Decodable { let error: String? }

enum AccountCallError: Error, Equatable {
    /// 401 `signed-out`: this session has ended.
    case signedOut
    /// 403 `proof-needed`: the action needs a sign-in within the last 5 minutes.
    case proofNeeded
    /// 403 `apple-refused` from `POST /v1/me/proof/apple`: Apple's token was not accepted for this account.
    case proofRefused
    /// 404, which the server also answers for another account's id.
    case notFound
    case unavailable
}

protocol AccountDevicesTransport {
    func overview(token: String) async throws -> AccountOverview
    func acknowledgeEvents(upTo: Int64, token: String) async throws
    func sessions(token: String) async throws -> [AccountSessionInfo]
    /// `DELETE /v1/me/sessions/{id}` for another phone's session. Needs fresh proof; ending an ended one is 204.
    func endOtherSession(id: String, token: String) async throws
    func connections(token: String) async throws -> [AccountConnection]
    /// `DELETE /v1/me/connections/{id}`. Needs fresh proof.
    func revokeConnection(id: String, token: String) async throws
    func proofNonce(token: String) async throws -> AppleNonce
    func proveWithApple(_ body: AppleProofBody, token: String) async throws
}

/// The writer role check and claim used when joining Recap Cloud as an existing Recap account.
protocol AccountWriterTransport: AccountDevicesTransport {
    func claimWriter(token: String) async throws
}

extension RecapAccountTransport: AccountDevicesTransport {
    private func call(_ path: String, method: String = "GET", body: Data? = nil, token: String) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw AccountError.response }
        switch response.statusCode {
        case 200..<300: return data
        case 401: throw AccountCallError.signedOut
        case 403:
            switch (try? JSONDecoder().decode(ServerError.self, from: data))?.error {
            case "proof-needed": throw AccountCallError.proofNeeded
            case "apple-refused": throw AccountCallError.proofRefused
            default: throw AccountCallError.unavailable
            }
        case 404: throw AccountCallError.notFound
        default: throw AccountCallError.unavailable
        }
    }
    /// Server ids are UUIDs. Anything else never becomes part of a path.
    private func uuid(_ id: String) throws -> String {
        guard UUID(uuidString: id) != nil else { throw AccountCallError.notFound }
        return id
    }
    func overview(token: String) async throws -> AccountOverview {
        try JSONDecoder().decode(AccountOverview.self, from: await call("v1/me", token: token))
    }
    func acknowledgeEvents(upTo: Int64, token: String) async throws {
        _ = try await call("v1/me/events/ack", method: "POST", body: JSONEncoder().encode(EventAck(upTo: upTo)), token: token)
    }
    func sessions(token: String) async throws -> [AccountSessionInfo] {
        try JSONDecoder().decode(AccountSessionList.self, from: await call("v1/me/sessions", token: token)).sessions
    }
    func endOtherSession(id: String, token: String) async throws {
        _ = try await call("v1/me/sessions/" + (try uuid(id)), method: "DELETE", token: token)
    }
    func connections(token: String) async throws -> [AccountConnection] {
        try JSONDecoder().decode(AccountConnectionList.self, from: await call("v1/me/connections", token: token)).connections
    }
    func revokeConnection(id: String, token: String) async throws {
        _ = try await call("v1/me/connections/" + (try uuid(id)), method: "DELETE", token: token)
    }
    func proofNonce(token: String) async throws -> AppleNonce {
        try JSONDecoder().decode(AppleNonce.self, from: await call("v1/me/proof/apple/nonce", method: "POST", token: token))
    }
    func proveWithApple(_ body: AppleProofBody, token: String) async throws {
        _ = try await call("v1/me/proof/apple", method: "POST", body: JSONEncoder().encode(body), token: token)
    }
}

extension RecapAccountTransport: AccountWriterTransport {
    func claimWriter(token: String) async throws {
        _ = try await call("v1/me/writer", method: "POST", token: token)
    }
}

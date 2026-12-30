import CryptoKit
import Foundation

// MARK: - The one seam to K2a

/// Add-only recovery access to K2a's account key items. Writes carry the registry ordinal and
/// candidates carry their account binding, so recovery preserves K2a's durable key format.
protocol RecoveryKeyItems {
    /// The key for this account and registry id, from the synced or the device item, or nil.
    func readKeyBytes(accountID: String, keyID: String) throws -> Data?
    /// `recap.account-key.<account>.<key>.device`: not synchronizable, `AfterFirstUnlockThisDeviceOnly`. Add-only.
    func addDevice(accountID: String, keyID: String, ordinal: Int, key: Data) throws
    /// `recap.account-key.<account>.<key>`: synchronizable, `AfterFirstUnlock`. Add-only.
    func addSynced(accountID: String, keyID: String, ordinal: Int, key: Data) throws
    /// `recap.account-key-candidate.<key>`, device-only: written before the server hears of a key.
    func addCandidate(accountID: String, keyID: String, ordinal: Int, key: Data) throws
    /// The candidate, so a Start fresh killed after the server stored it adopts the same key.
    func readCandidate(accountID: String, keyID: String) throws -> Data?
    func readProfileID() throws -> String?
    func addProfileID(_ id: String) throws
}

// MARK: - The server routes K3 calls

struct RecoveryServerKey: Decodable, Equatable {
    let keyId: String
    let ordinal: Int
    let anchored: Bool
    let superseded: Bool
}
struct RecoveryServerKeyList: Decodable, Equatable {
    struct Count: Decodable, Equatable { let keyId: String; let count: Int }
    let keys: [RecoveryServerKey]
    let current: String?
    let objects: [Count]
    var currentKey: RecoveryServerKey? { keys.first { $0.keyId == current } }
    func ordinal(of keyID: String) -> Int? { keys.first { $0.keyId == keyID }?.ordinal }
    func objectCount(of keyID: String) -> Int { objects.first { $0.keyId == keyID }?.count ?? 0 }
}
struct RecoveryServerWrap: Decodable, Equatable {
    let keyId: String
    let codeId: String
    let wrap: String
    var bytes: Data? { Data(base64Encoded: wrap) }
}
struct RecoveryServerState: Decodable, Equatable {
    let revision: Int
    let changedAt: Int64?
    let wraps: [RecoveryServerWrap]
    func wrap(for keyID: String) -> RecoveryServerWrap? { wraps.first { $0.keyId == keyID } }
}
struct RecoveryWrapBody: Encodable, Equatable {
    let codeId: String
    let wrap: String
    let expectedRevision: Int
    let opId: String
}
struct StartFreshBody: Encodable, Equatable {
    let keyId: String
    let after: String?
    let codeId: String
    let wrap: String
    let expectedRevision: Int
    let opId: String
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(keyId, forKey: .keyId)
        try c.encode(after, forKey: .after) // explicit null: the server requires the field
        try c.encode(codeId, forKey: .codeId); try c.encode(wrap, forKey: .wrap)
        try c.encode(expectedRevision, forKey: .expectedRevision); try c.encode(opId, forKey: .opId)
    }
    private enum CodingKeys: String, CodingKey { case keyId, after, codeId, wrap, expectedRevision, opId }
}
struct StartFreshReply: Decodable, Equatable { let keyId: String; let ordinal: Int; let revision: Int }
struct KeyLinkBody: Encodable, Equatable { let olderKeyId: String; let newerKeyId: String; let link: String }

enum RecoveryServerError: Error, Equatable {
    /// No answer, a timeout, 5xx or 429: nothing is known, so nothing is decided (the locked page never shows).
    case offline
    case signedOut
    /// 403 `proof-needed`: fresh proof first, then the same request with the same operation id.
    case proofNeeded
    /// 409 `conflict` or `code-changed`: the revision moved (another phone made a code) or a Start fresh raced.
    case revisionChanged
    case notWriter
    case keySuperseded
    case unknownKey
    case refused(Int, String)
}

enum MetaPutOutcome: Equatable { case created, exists }

/// K3's server calls. The orchestrator may route `putMeta` and `headMeta` through K2a's `MetaWriter` at merge;
/// the step machines here already follow its rule (PUT, then HEAD, commit only on a match, 412 + match = done).
protocol RecoveryServer {
    func keys(token: String) async throws -> RecoveryServerKeyList
    func recovery(token: String) async throws -> RecoveryServerState
    func putRecovery(token: String, keyID: String, body: RecoveryWrapBody) async throws -> Int
    func startFresh(token: String, body: StartFreshBody) async throws -> StartFreshReply
    func putLink(token: String, body: KeyLinkBody) async throws
    /// GET `/v1/objects/{key}`: the bytes, or nil on 404.
    func getObject(token: String, objectKey: String) async throws -> Data?
    func putMeta(token: String, objectKey: String, body: Data, keyID: String) async throws -> MetaPutOutcome
    /// HEAD: the server's own SHA-256 of the stored bytes, or nil on 404.
    func headMeta(token: String, objectKey: String) async throws -> String?
    /// POST `/v1/me/writer` (fresh proof). Used by restore, Start fresh and explicit writer handoff.
    func claimWriter(token: String) async throws
    func proofNonce(token: String) async throws -> AppleNonce
    func proveWithApple(token: String, identityToken: String, nonce: String, user: String) async throws
}

struct RecapRecoveryServer: RecoveryServer {
    var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    let http: any AccountHTTPTransport
    init(baseURL: URL? = nil, http: any AccountHTTPTransport = AccountURLSession()) {
        self.pinnedBaseURL = baseURL; self.http = http
    }

    private struct ErrorBody: Decodable { let error: String }

    private func send(_ path: String, method: String, token: String, body: Data? = nil,
                      headers: [String: String] = [:], allow: Set<Int> = []) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if body != nil, headers["Content-Type"] == nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let data: Data, response: URLResponse
        do { (data, response) = try await http.data(for: request) } catch { throw RecoveryServerError.offline }
        guard let reply = response as? HTTPURLResponse else { throw RecoveryServerError.offline }
        if (200..<300).contains(reply.statusCode) || allow.contains(reply.statusCode) { return (data, reply) }
        let code = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error ?? ""
        switch (reply.statusCode, code) {
        case (401, _): throw RecoveryServerError.signedOut
        case (403, "proof-needed"): throw RecoveryServerError.proofNeeded
        case (409, "conflict"), (409, "code-changed"): throw RecoveryServerError.revisionChanged
        case (409, "not-writer"): throw RecoveryServerError.notWriter
        case (409, "key-superseded"): throw RecoveryServerError.keySuperseded
        case (409, "unknown-key"): throw RecoveryServerError.unknownKey
        case (429, _), (500..<600, _): throw RecoveryServerError.offline
        default: throw RecoveryServerError.refused(reply.statusCode, code)
        }
    }
    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw RecoveryServerError.refused(200, "body") }
    }
    private func json<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }
    private func objectPath(_ key: String) -> String { "v1/objects/" + key }

    func keys(token: String) async throws -> RecoveryServerKeyList {
        try decode(RecoveryServerKeyList.self, await send("v1/me/keys", method: "GET", token: token).0)
    }
    func recovery(token: String) async throws -> RecoveryServerState {
        try decode(RecoveryServerState.self, await send("v1/me/recovery", method: "GET", token: token).0)
    }
    func putRecovery(token: String, keyID: String, body: RecoveryWrapBody) async throws -> Int {
        struct Reply: Decodable { let revision: Int }
        let data = try await send("v1/me/recovery", method: "PUT", token: token, body: json(body),
                                  headers: ["X-Recap-Key-Id": keyID]).0
        return try decode(Reply.self, data).revision
    }
    func startFresh(token: String, body: StartFreshBody) async throws -> StartFreshReply {
        try decode(StartFreshReply.self, await send("v1/me/keys/fresh", method: "POST", token: token, body: json(body)).0)
    }
    func putLink(token: String, body: KeyLinkBody) async throws {
        _ = try await send("v1/me/keys/links", method: "PUT", token: token, body: json(body))
    }
    func getObject(token: String, objectKey: String) async throws -> Data? {
        let (data, reply) = try await send(objectPath(objectKey), method: "GET", token: token, allow: [404])
        return reply.statusCode == 404 ? nil : data
    }
    func putMeta(token: String, objectKey: String, body: Data, keyID: String) async throws -> MetaPutOutcome {
        let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let (_, reply) = try await send(objectPath(objectKey), method: "PUT", token: token, body: body, headers: [
            "Content-Type": "application/octet-stream", "If-None-Match": "*", "X-Recap-SHA256": sha,
            "X-Recap-Key-Id": keyID, "Content-Length": String(body.count)], allow: [412])
        return reply.statusCode == 412 ? .exists : .created
    }
    func headMeta(token: String, objectKey: String) async throws -> String? {
        let (_, reply) = try await send(objectPath(objectKey), method: "HEAD", token: token, allow: [404])
        return reply.statusCode == 404 ? nil : reply.value(forHTTPHeaderField: "X-Recap-SHA256")
    }
    func claimWriter(token: String) async throws { _ = try await send("v1/me/writer", method: "POST", token: token) }
    func proofNonce(token: String) async throws -> AppleNonce {
        try decode(AppleNonce.self, await send("v1/me/proof/apple/nonce", method: "POST", token: token).0)
    }
    func proveWithApple(token: String, identityToken: String, nonce: String, user: String) async throws {
        struct Body: Encodable { let identityToken: String; let nonce: String; let user: String }
        _ = try await send("v1/me/proof/apple", method: "POST", token: token,
                           body: json(Body(identityToken: identityToken, nonce: nonce, user: user)))
    }
}

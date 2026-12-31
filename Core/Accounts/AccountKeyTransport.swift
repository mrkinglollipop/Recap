import Foundation
import CryptoKit

struct AccountRegistryKey: Codable, Equatable {
    let keyId: String
    let ordinal: UInt8
    let registeredAt: Int64
    let anchored: Bool
    let superseded: Bool
}
struct AccountRegistry: Decodable {
    struct ObjectCount: Decodable { let keyId: String; let count: Int }
    let keys: [AccountRegistryKey]
    let current: String?
    let objects: [ObjectCount]
    var hasNoSetup: Bool { keys.isEmpty && objects.allSatisfy { $0.count == 0 } }
}
struct AccountKeyRegistration: Encodable {
    let keyId: String
    let supersedes: String?
    let held: Bool?
    let ordinal: UInt8?
}
struct AccountKeyAdopted: Decodable { let result: String; let keyId: String; let ordinal: UInt8 }
enum AccountKeyServerError: Error, Equatable { case refused(String), response, metaMismatch }

/// Same HTTP seam/session as sign-in. No separate URLSession or credentials path.
protocol AccountKeyTransport {
    func registry(token: String) async throws -> AccountRegistry
    func register(_ body: AccountKeyRegistration, token: String) async throws -> AccountKeyAdopted
    func getMeta(_ objectKey: String, token: String) async throws -> Data?
    func putMeta(_ data: Data, objectKey: String, keyID: String, token: String) async throws
    func verifyMeta(_ data: Data, objectKey: String, token: String) async throws -> Bool
}
extension RecapAccountTransport: AccountKeyTransport {
    private func keyRequest(_ path: String, method: String, body: Data? = nil, token: String,
                            keyID: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue(keyID == nil ? "application/json" : "application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        }
        if let keyID, let body {
            request.setValue(keyID, forHTTPHeaderField: "X-Recap-Key-Id")
            request.setValue(Self.metaDigest(body), forHTTPHeaderField: "X-Recap-SHA256")
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw AccountKeyServerError.response }
        if response.statusCode == 409 || response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 507 {
            struct Refusal: Decodable { let error: String }
            throw AccountKeyServerError.refused((try? JSONDecoder().decode(Refusal.self, from: data).error) ?? "conflict")
        }
        guard (200..<300).contains(response.statusCode) || (method == "GET" && response.statusCode == 404)
            || (method == "PUT" && response.statusCode == 412) else { throw AccountKeyServerError.response }
        return (data, response)
    }
    static func metaDigest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func registry(token: String) async throws -> AccountRegistry {
        let (data, _) = try await keyRequest("v1/me/keys", method: "GET", token: token)
        let result = try JSONDecoder().decode(AccountRegistry.self, from: data)
        guard result.keys.allSatisfy({ ArchiveIdentity.isValidProfileID($0.keyId) && $0.ordinal > 0 }),
              Set(result.keys.map(\.keyId)).count == result.keys.count,
              result.current == nil || result.keys.contains(where: { $0.keyId == result.current && !$0.superseded }) else { throw AccountKeyServerError.response }
        return result
    }
    func register(_ body: AccountKeyRegistration, token: String) async throws -> AccountKeyAdopted {
        let (data, _) = try await keyRequest("v1/me/keys", method: "POST", body: JSONEncoder().encode(body), token: token)
        let adopted = try JSONDecoder().decode(AccountKeyAdopted.self, from: data)
        guard adopted.result == "adopted", adopted.keyId == body.keyId, adopted.ordinal > 0 else { throw AccountKeyServerError.response }
        return adopted
    }
    func getMeta(_ objectKey: String, token: String) async throws -> Data? {
        let (data, response) = try await keyRequest("v1/objects/" + objectKey, method: "GET", token: token)
        return response.statusCode == 404 ? nil : data
    }
    func putMeta(_ data: Data, objectKey: String, keyID: String, token: String) async throws {
        _ = try await keyRequest("v1/objects/" + objectKey, method: "PUT", body: data, token: token, keyID: keyID)
    }
    func verifyMeta(_ data: Data, objectKey: String, token: String) async throws -> Bool {
        let (_, response) = try await keyRequest("v1/objects/" + objectKey, method: "HEAD", token: token)
        return response.value(forHTTPHeaderField: "X-Recap-SHA256") == Self.metaDigest(data)
            && response.value(forHTTPHeaderField: "Content-Length") == String(data.count)
    }
}

/// Meta never enters the upload queue. A retry uses the same bytes; even a 412 requires a matching HEAD.
struct MetaWriter {
    let transport: any AccountKeyTransport
    func write(_ data: Data, objectKey: String, keyID: String, token: String) async throws {
        try await transport.putMeta(data, objectKey: objectKey, keyID: keyID, token: token)
        guard try await transport.verifyMeta(data, objectKey: objectKey, token: token) else { throw AccountKeyServerError.metaMismatch }
    }
}

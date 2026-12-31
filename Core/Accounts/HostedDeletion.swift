import Foundation
import Security

struct HostedDeletionReceipt: Codable, Equatable {
    let secret: String
    let origin: URL
    let accountID: String
    /// Local time this receipt was first submitted. Never replace a receipt once stored.
    let firstSubmittedAt: Int64

    static let retryWindow: Int64 = 7 * 86_400_000
    func mayRetry(at now: Int64) -> Bool { now >= firstSubmittedAt && now - firstSubmittedAt < Self.retryWindow }
}

struct HostedDeletionReceiptStore {
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.hosted",
         kSecAttrAccount as String: "deletion", kSecAttrSynchronizable as String: false]
    }

    func read() throws -> HostedDeletionReceipt? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = items.copyMatching(request, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = result as? Data else { throw ArchiveKeychainError.invalidData }
        return try JSONDecoder().decode(HostedDeletionReceipt.self, from: data)
    }

    func save(_ record: HostedDeletionReceipt) throws {
        let values: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(record),
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = items.update(query, attributes: values)
        if status == errSecItemNotFound { status = items.add(query.merging(values) { _, new in new }) }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }

    func remove() throws {
        let status = items.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
    }
}

enum HostedDeletionFailure: Error, Equatable {
    case signedOut, proofNeeded, deletionInProgress, notEnrolled, notFound, invalidResponse, unavailable
}

struct HostedDeletionStatus: Decodable, Equatable {
    enum State: String, Decodable { case deleting, deleted }
    let state: State
    let finishedAtMs: Int64?

    private enum CodingKeys: String, CodingKey { case state, finishedAtMs = "finished_at_ms" }
}

/// Scoped hosted erasure only. These routes never touch the ordinary account or this iPhone's library.
struct HostedDeletionClient {
    struct Proof: Encodable { let identityToken: String; let nonce: String; let user: String }
    private struct ReceiptBody: Encodable { let receipt: String }
    private struct APIError: Decodable { let error: String }

    let origin: URL
    let http: any AccountHTTPTransport

    init(origin: URL, http: any AccountHTTPTransport = AccountURLSession(timeout: 20)) {
        self.origin = origin; self.http = http
    }

    /// 32 random bytes as unpadded base64url: 43 characters, the receipt shape the contract requires.
    static func newReceipt() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw HostedDeletionFailure.unavailable }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func proofNonce(token: String) async throws -> AppleNonce {
        let (data, response) = try await call("v1/me/proof/apple/nonce", method: "POST", token: token)
        guard response.statusCode == 200 else { throw try refusal(response: response, data: data) }
        return try JSONDecoder().decode(AppleNonce.self, from: data)
    }

    func prove(token: String, identityToken: String, nonce: String, user: String) async throws {
        let body = try JSONEncoder().encode(Proof(identityToken: identityToken, nonce: nonce, user: user))
        let (data, response) = try await call("v1/me/proof/apple", method: "POST", token: token, body: body)
        guard response.statusCode == 204 || response.statusCode == 200 else { throw try refusal(response: response, data: data) }
    }

    func submit(token: String, receipt: String) async throws -> HostedDeletionStatus {
        let body = try JSONEncoder().encode(ReceiptBody(receipt: receipt))
        let (data, response) = try await call("v1/hosted/deletion", method: "PUT", token: token, body: body)
        if response.statusCode == 202 || response.statusCode == 200 { return try decodeStatus(data) }
        throw try refusal(response: response, data: data)
    }

    /// A 404 is an unknown receipt only when it is this API's own JSON error body.
    func status(receipt: String) async throws -> HostedDeletionStatus? {
        let (data, response) = try await call("v1/hosted/deletion", method: "GET", token: receipt)
        if response.statusCode == 200 { return try decodeStatus(data) }
        if response.statusCode == 404 {
            guard response.mimeType == "application/json",
                  (try? JSONDecoder().decode(APIError.self, from: data))?.error == "not-found" else {
                throw HostedDeletionFailure.invalidResponse
            }
            return nil
        }
        throw try refusal(response: response, data: data)
    }

    private func call(_ path: String, method: String, token: String, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: origin.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, raw) = try await http.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw HostedDeletionFailure.invalidResponse }
        return (data, response)
    }

    private func decodeStatus(_ data: Data) throws -> HostedDeletionStatus {
        guard let status = try? JSONDecoder().decode(HostedDeletionStatus.self, from: data),
              status.state != .deleted || status.finishedAtMs != nil else { throw HostedDeletionFailure.invalidResponse }
        return status
    }

    private func refusal(response: HTTPURLResponse, data: Data) throws -> HostedDeletionFailure {
        let code = (try? JSONDecoder().decode(APIError.self, from: data))?.error
        switch (response.statusCode, code) {
        case (401, "signed-out"): return .signedOut
        case (403, "proof-needed"): return .proofNeeded
        case (409, "deletion-in-progress"): return .deletionInProgress
        case (404, "not-found"): return .notEnrolled
        default: return .unavailable
        }
    }
}

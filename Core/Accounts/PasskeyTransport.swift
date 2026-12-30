import Foundation

/// SV4's WebAuthn JSON. Binary values use unpadded base64url in both directions.
enum PasskeyEncoding {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ text: String) throws -> Data {
        let base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)),
              !data.isEmpty, encode(data) == text else { throw AccountError.response }
        return data
    }
}
struct PasskeyDescriptor: Codable, Equatable { let id: String; let type: String }
struct PasskeyRegistrationOptions: Decodable {
    struct Party: Decodable { let id: String; let name: String }
    struct User: Decodable { let id: String; let name: String; let displayName: String }
    let challenge: String
    let rp: Party
    let user: User
    let excludeCredentials: [PasskeyDescriptor]?
}
struct PasskeyAssertionOptions: Decodable {
    let challenge: String
    let rpId: String
    let allowCredentials: [PasskeyDescriptor]?
}
struct PasskeyCredential: Codable, Equatable {
    struct Response: Codable, Equatable {
        let clientDataJSON: String
        var attestationObject: String? = nil
        var transports: [String]? = nil
        var authenticatorData: String? = nil
        var signature: String? = nil
        var userHandle: String? = nil
    }
    let id: String
    let rawId: String
    let type: String
    let response: Response
}
struct AccountPasskey: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let addedAt: Int64
    let lastUsedAt: Int64?
}
enum PasskeyError: Error, Equatable { case noPasskey, refused, wrongPasskey, lastMethod, tooMany, slowed, invalidName }
protocol PasskeyTransport {
    func passkeySignInOptions() async throws -> PasskeyAssertionOptions
    func signInWithPasskey(_ credential: PasskeyCredential, deviceLabel: String) async throws -> AppleSignInReply
    func passkeys(token: String) async throws -> [AccountPasskey]
    func passkeyRegistrationOptions(token: String) async throws -> PasskeyRegistrationOptions
    func addPasskey(_ credential: PasskeyCredential, name: String, token: String) async throws -> AccountPasskey
    func renamePasskey(id: String, name: String, token: String) async throws -> AccountPasskey
    func removePasskey(id: String, token: String) async throws
    func passkeyProofOptions(token: String) async throws -> PasskeyAssertionOptions
    func proveWithPasskey(_ credential: PasskeyCredential, token: String) async throws
}
private struct PasskeyBody: Encodable { let credential: PasskeyCredential; var name: String? = nil; var deviceLabel: String? = nil }
private struct PasskeyList: Decodable { let passkeys: [AccountPasskey] }
private struct PasskeyName: Encodable { let name: String }
private struct PasskeyFailure: Decodable { let error: String }

extension RecapAccountTransport: PasskeyTransport {
    private func passkeyCall(_ path: String, method: String = "POST", body: Data? = nil, token: String? = nil) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, reply) = try await http.data(for: request)
        guard let reply = reply as? HTTPURLResponse else { throw AccountError.response }
        guard !(200..<300).contains(reply.statusCode) else { return data }
        switch (try? JSONDecoder().decode(PasskeyFailure.self, from: data))?.error {
        case "no-passkey": throw PasskeyError.noPasskey
        case "passkey-refused": throw PasskeyError.refused
        case "wrong-passkey": throw PasskeyError.wrongPasskey
        case "last-method": throw PasskeyError.lastMethod
        case "too-many": throw PasskeyError.tooMany
        case "slowed": throw PasskeyError.slowed
        case "proof-needed": throw AccountCallError.proofNeeded
        case "signed-out" where token != nil: throw AccountCallError.signedOut
        default:
            if reply.statusCode == 404 { throw AccountCallError.notFound }
            throw AccountCallError.unavailable
        }
    }
    private func passkeyPath(_ id: String) throws -> String {
        guard UUID(uuidString: id) != nil else { throw AccountCallError.notFound }
        return "v1/me/passkeys/" + id
    }
    func passkeySignInOptions() async throws -> PasskeyAssertionOptions {
        // Onboarding offers passkeys automatically. An app-only build has no server to ask.
        guard baseURL.host() != AccountConfiguration.placeholderServerHost else { throw AccountCallError.unavailable }
        return try JSONDecoder().decode(PasskeyAssertionOptions.self, from: await passkeyCall("v1/passkeys/sign-in/options"))
    }
    func signInWithPasskey(_ credential: PasskeyCredential, deviceLabel: String) async throws -> AppleSignInReply {
        try JSONDecoder().decode(AppleSignInReply.self, from: await passkeyCall("v1/passkeys/sign-in", body: JSONEncoder().encode(PasskeyBody(credential: credential, deviceLabel: deviceLabel))))
    }
    func passkeys(token: String) async throws -> [AccountPasskey] {
        try JSONDecoder().decode(PasskeyList.self, from: await passkeyCall("v1/me/passkeys", method: "GET", token: token)).passkeys
    }
    func passkeyRegistrationOptions(token: String) async throws -> PasskeyRegistrationOptions {
        try JSONDecoder().decode(PasskeyRegistrationOptions.self, from: await passkeyCall("v1/me/passkeys/options", token: token))
    }
    func addPasskey(_ credential: PasskeyCredential, name: String, token: String) async throws -> AccountPasskey {
        try JSONDecoder().decode(AccountPasskey.self, from: await passkeyCall("v1/me/passkeys", body: JSONEncoder().encode(PasskeyBody(credential: credential, name: name)), token: token))
    }
    func renamePasskey(id: String, name: String, token: String) async throws -> AccountPasskey {
        try JSONDecoder().decode(AccountPasskey.self, from: await passkeyCall(passkeyPath(id), method: "PATCH", body: JSONEncoder().encode(PasskeyName(name: name)), token: token))
    }
    func removePasskey(id: String, token: String) async throws {
        _ = try await passkeyCall(passkeyPath(id), method: "DELETE", token: token)
    }
    func passkeyProofOptions(token: String) async throws -> PasskeyAssertionOptions {
        try JSONDecoder().decode(PasskeyAssertionOptions.self, from: await passkeyCall("v1/me/proof/options", token: token))
    }
    func proveWithPasskey(_ credential: PasskeyCredential, token: String) async throws {
        _ = try await passkeyCall("v1/me/proof", body: JSONEncoder().encode(PasskeyBody(credential: credential)), token: token)
    }
}

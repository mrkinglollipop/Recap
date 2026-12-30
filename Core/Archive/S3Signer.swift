import Foundation
import CryptoKit

/// Header-only SigV4. Paths and query pairs are supplied decoded, and encoded once.
/// S3 object keys are never collapsed, resolved, or Unicode-normalized.
struct S3Signer: CustomReflectable {
    struct Credentials: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let accessKeyID: String
        let secretAccessKey: String
        var description: String { "S3 credentials (redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    enum SigningError: Error { case invalidEndpoint, invalidMethod, invalidHeader, invalidCredentials, invalidScope, invalidPayloadHash }
    let credentials: Credentials
    var region = "auto"
    var service = "s3"
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// `payloadSHA256` allows a staged file's precomputed hash. It must describe the
    /// bytes actually sent. The R2 probe deliberately violates this once.
    func sign(method: String, endpoint: URL, path: String, query: [(String, String)] = [],
              headers: [String: String] = [:], body: Data = Data(), date: Date = Date(),
              payloadSHA256: String? = nil, includeContentSHA256: Bool = true) throws -> URLRequest {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              components.scheme == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, components.path.isEmpty || components.path == "/",
              components.port == nil || components.port == 443 else { throw SigningError.invalidEndpoint }
        guard !method.isEmpty, method.utf8.allSatisfy({ (65...90).contains($0) }) else { throw SigningError.invalidMethod }
        guard Self.isToken(credentials.accessKeyID), !credentials.secretAccessKey.isEmpty,
              credentials.secretAccessKey.utf8.allSatisfy({ (33...126).contains($0) }) else { throw SigningError.invalidCredentials }
        guard Self.isToken(region), Self.isToken(service) else { throw SigningError.invalidScope }
        let hash = payloadSHA256 ?? Self.sha256(body)
        guard hash.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw SigningError.invalidPayloadHash }
        components.port = nil // HTTPS default port is canonicalized in both URL and Host.
        let canonicalPath = Self.encode(path.hasPrefix("/") ? path : "/" + path, preserveSlash: true)
        let encodedQuery: [(String, String)] = query.map { pair in (Self.encode(pair.0), Self.encode(pair.1)) }
        let sortedQuery = encodedQuery.sorted { left, right in
            left.0 == right.0 ? left.1 < right.1 : left.0 < right.0
        }
        let canonicalQuery = sortedQuery.map { pair in pair.0 + "=" + pair.1 }.joined(separator: "&")
        components.percentEncodedPath = canonicalPath
        components.percentEncodedQuery = canonicalQuery.isEmpty ? nil : canonicalQuery
        guard let url = components.url else { throw SigningError.invalidEndpoint }

        var normalized: [String: String] = [:]
        let reserved: Set<String> = ["authorization", "host", "x-amz-date", "x-amz-content-sha256", "connection", "transfer-encoding", "user-agent", "proxy-authorization"]
        for (name, value) in headers {
            let lower = name.lowercased()
            guard Self.isHeaderName(name), !reserved.contains(lower), normalized[lower] == nil,
                  value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw SigningError.invalidHeader }
            if lower == "content-length", value != String(body.count) { throw SigningError.invalidHeader }
            normalized[lower] = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let timestamp = formatter.string(from: date)
        let day = String(timestamp.prefix(8))
        normalized["host"] = host.lowercased()
        normalized["x-amz-date"] = timestamp
        if includeContentSHA256 { normalized["x-amz-content-sha256"] = hash }
        let names = normalized.keys.sorted()
        let signedHeaders = names.joined(separator: ";")
        let canonicalHeaders = names.map { $0 + ":" + normalized[$0]! + "\n" }.joined()
        let canonical = [method, canonicalPath, canonicalQuery, canonicalHeaders, signedHeaders, hash].joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let stringToSign = ["AWS4-HMAC-SHA256", timestamp, scope, Self.sha256(Data(canonical.utf8))].joined(separator: "\n")
        let dateKey = Self.hmac(Data(("AWS4" + credentials.secretAccessKey).utf8), day)
        let regionKey = Self.hmac(dateKey, region)
        let serviceKey = Self.hmac(regionKey, service)
        let signingKey = Self.hmac(serviceKey, "aws4_request")
        let signature = Self.hex(Self.hmac(signingKey, stringToSign))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body.isEmpty ? nil : body
        for name in names { request.setValue(normalized[name], forHTTPHeaderField: name) }
        request.setValue("AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func sha256(_ data: Data) -> String { hex(Data(SHA256.hash(data: data))) }
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    static func encode(_ value: String, preserveSlash: Bool = false) -> String {
        value.utf8.map { byte in
            switch byte {
            case 65...90, 97...122, 48...57, 45, 46, 95, 126: return String(UnicodeScalar(byte))
            case 47 where preserveSlash: return "/"
            default: return String(format: "%%%02X", byte)
            }
        }.joined()
    }
    private static func hmac(_ key: Data, _ value: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: SymmetricKey(data: key)))
    }
    private static func isToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
    private static func isHeaderName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}

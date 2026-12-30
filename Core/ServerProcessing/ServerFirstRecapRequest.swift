import Foundation

/// The existing provider request, framed for encrypted upload to Recap's server.
/// No caller rebuilds its JSON or its photo bytes for the server route.
enum ServerFirstRecapRequest {
    private static let maximumMetadata = 8 * 1024
    private static let maximumEnvelope = 16 * 1024 * 1024

    struct AccountWire {
        let account: String?
        let request: URLRequest
    }

    private struct Alternate: Encodable {
        let account: String
        let headers: [String: String]
    }

    private struct Metadata: Encodable {
        let provider: String
        let endpoint: String
        let account: String?
        let headers: [String: String]
        let alternates: [Alternate]

        enum CodingKeys: String, CodingKey { case provider, endpoint, account, headers, alternates }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(provider, forKey: .provider)
            try container.encode(endpoint, forKey: .endpoint)
            try container.encode(account, forKey: .account)
            try container.encode(headers, forKey: .headers)
            if !alternates.isEmpty { try container.encode(alternates, forKey: .alternates) }
        }
    }

    static func envelope(_ request: URLRequest, provider: ProcessingProvider, account: String?,
                         alternates: [AccountWire] = []) throws -> Data {
        guard request.httpMethod == "POST", let url = request.url,
              let headers = request.allHTTPHeaderFields, let body = request.httpBody, !body.isEmpty else {
            throw ProviderError.invalidRequest
        }
        let isBatch = provider == .anthropic && url.absoluteString == AnthropicBatchWire.base
        guard url == ProcessingWire.endpoint(provider) || (isBatch && account != nil && alternates.isEmpty) else {
            throw ProviderError.invalidRequest
        }
        let alternateHeaders = try alternates.map { alternate -> Alternate in
            guard provider.hasAccounts, account != nil, let id = alternate.account,
                  alternate.request.url == url, alternate.request.httpMethod == request.httpMethod,
                  let headers = alternate.request.allHTTPHeaderFields else { throw ProviderError.invalidRequest }
            return Alternate(account: id, headers: headers)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let metadata = try encoder.encode(Metadata(provider: provider.rawValue, endpoint: url.absoluteString,
                                                         account: account, headers: headers, alternates: alternateHeaders))
        guard metadata.count <= maximumMetadata, body.count <= maximumEnvelope - metadata.count - 4 else {
            throw WireError.invalidLength
        }
        var framed = Data()
        framed.reserveCapacity(4 + metadata.count + body.count)
        framed.appendInteger(UInt32(metadata.count), bigEndian: true)
        framed.append(metadata)
        framed.append(body)
        return framed
    }
}

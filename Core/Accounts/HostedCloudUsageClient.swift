import Foundation

struct HostedCloudUsageClient {
    enum Failure: Error, Equatable { case unavailable, signedOut, notEnrolled }
    private let http: any AccountHTTPTransport

    init(http: any AccountHTTPTransport = AccountURLSession(timeout: 15)) { self.http = http }

    func read(configuration: HostedCloudConfiguration?, membership: HostedCloudMembership?,
              onDeviceOnly: Bool) async throws -> HostedCloudUsage {
        guard let configuration, let membership, membership.active, membership.origin == configuration.origin,
              !onDeviceOnly else { throw Failure.unavailable }
        let (data, status) = try await get(origin: configuration.origin, token: membership.session.token)
        switch status {
        case 200: return try JSONDecoder().decode(HostedCloudUsage.self, from: data)
        case 401: throw Failure.signedOut
        case 404: throw Failure.notEnrolled
        default: throw Failure.unavailable
        }
    }

    /// A 200 reply proves the account is still enrolled, even while hosted processing is off on this iPhone.
    func checkEnrollment(origin: URL, token: String) async throws {
        let (_, status) = try await get(origin: origin, token: token)
        switch status {
        case 200: return
        case 401: throw Failure.signedOut
        case 404: throw Failure.notEnrolled
        default: throw Failure.unavailable
        }
    }

    private func get(origin: URL, token: String) async throws -> (Data, Int) {
        var request = URLRequest(url: origin.appendingPathComponent("v1/hosted/usage"),
                                 cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure.unavailable }
        return (data, status)
    }
}


/// Reads the public feature list the hosted server advertises, so the join screen promises only what it offers.
struct HostedCloudOffersClient {
    private let http: any AccountHTTPTransport

    init(http: any AccountHTTPTransport = AccountURLSession(timeout: 10)) { self.http = http }

    func read(origin: URL) async -> Set<String>? {
        var request = URLRequest(url: origin.appendingPathComponent("v1/hosted/capabilities"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        guard let (data, response) = try? await http.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let payload = try? JSONDecoder().decode(Capabilities.self, from: data),
              payload.stopReason == nil else { return nil }
        return Set(payload.features)
    }

    private struct Capabilities: Decodable {
        let features: [String]
        let stopReason: String?

        private enum CodingKeys: String, CodingKey { case features, stopReason = "stop_reason" }
    }
}

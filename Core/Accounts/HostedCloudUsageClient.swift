import Foundation

struct HostedCloudUsageClient {
    enum Failure: Error, Equatable { case unavailable, signedOut, notEnrolled }
    private let http: any AccountHTTPTransport

    init(http: any AccountHTTPTransport = AccountURLSession(timeout: 15)) { self.http = http }

    func read(configuration: HostedCloudConfiguration?, membership: HostedCloudMembership?,
              onDeviceOnly: Bool) async throws -> HostedCloudUsage {
        guard let configuration, let membership, membership.active, membership.origin == configuration.origin,
              !onDeviceOnly else { throw Failure.unavailable }
        var request = URLRequest(url: configuration.origin.appendingPathComponent("v1/hosted/usage"),
                                 cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("Bearer " + membership.session.token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(HostedCloudUsage.self, from: data)
        case 401: throw Failure.signedOut
        case 404: throw Failure.notEnrolled
        default: throw Failure.unavailable
        }
    }
}

import Foundation
import Network

/// The connection is not shared with any cloud client or with the persistent upload queue.
enum OwnModelHTTP {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    typealias Probe = @Sendable (URL, TimeInterval) async throws -> String
    typealias Sender = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let send: OwnModelClient.Send = { original, endpoint, purpose in
        try await transmit(original, endpoint, purpose)
    }

    static func transmit(_ original: URLRequest, _ endpoint: OwnModelEndpoint, _ purpose: OwnModelClient.Purpose,
                         recheck: OwnModelClient.Recheck? = nil,
                         probe: Probe = OwnModelHTTP.probe, sender: Sender? = nil) async throws -> (Int, Data) {
        var request = original
        if endpoint.isPrivate, let url = original.url {
            let address = try await probe(url, purpose == .check ? min(original.timeoutInterval, 12) : 5)
            if url.scheme == "http" && endpoint.isLocalName {
                // A local-looking DNS name isn't enough. Pin the cleartext request to the
                // address that was checked, so another resolution can't send it elsewhere.
                guard OwnModelEndpoint.literalIsPrivate(address) == true,
                      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw OwnModelError.publicHTTP }
                parts.host = address.contains(":") ? "[\(address)]" : address
                guard let pinned = parts.url else { throw OwnModelError.invalidAddress }
                request.url = pinned
            }
        }
        // The probe can wait for Local Network permission or an answer. Check cancellation and
        // the caller's gate again immediately before the request starts.
        try Task.checkCancellation()
        try recheck?()
        do {
            if let sender {
                let (data, response) = try await sender(request)
                guard let http = response as? HTTPURLResponse else { throw OwnModelError.wrongServer }
                guard !(300..<400).contains(http.statusCode) else { return (http.statusCode, Data()) }
                return (http.statusCode, data)
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForResource = request.timeoutInterval
            configuration.waitsForConnectivity = false
            let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw OwnModelError.wrongServer }
            guard !(300..<400).contains(http.statusCode) else { return (http.statusCode, Data()) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 2 * 1024 * 1024 else { throw OwnModelError.invalidReply }
                data.append(byte)
            }
            return (http.statusCode, data)
        } catch let error as OwnModelError {
            throw error
        } catch {
            try Task.checkCancellation()
            if let code = (error as? URLError)?.code {
                switch code {
                case .cancelled: throw CancellationError()
                case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed,
                     .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                     .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
                    throw OwnModelError.secureConnection
                default: break
                }
            }
            throw OwnModelError.unreachable
        }
    }

    /// Network.framework reports Local Network denial explicitly. URLSession can surface the same
    /// refusal as ordinary "offline". Wait briefly on Check so the system prompt can be answered.
    static func probe(_ url: URL, seconds: TimeInterval) async throws -> String {
        guard let name = url.host(percentEncoded: false),
              let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? (url.scheme == "https" ? 443 : 80))) else {
            throw OwnModelError.invalidAddress
        }
        let host = name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()) : name
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let updates = AsyncStream<ProbeUpdate>.makeStream()
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready:
                if case .hostPort(let remote, _)? = connection?.currentPath?.remoteEndpoint {
                    updates.continuation.yield(.ready("\(remote)"))
                } else {
                    updates.continuation.yield(.ready(host))
                }
            case .waiting:
                updates.continuation.yield(.waiting(connection?.currentPath?.unsatisfiedReason == .localNetworkDenied))
            case .failed:
                updates.continuation.yield(connection?.currentPath?.unsatisfiedReason == .localNetworkDenied ? .denied : .failed)
            default: break
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(seconds))
            updates.continuation.yield(.expired)
        }
        connection.start(queue: DispatchQueue.global(qos: .utility))
        defer {
            timeout.cancel()
            updates.continuation.finish()
            connection.cancel()
        }
        var denied = false
        for await update in updates.stream {
            try Task.checkCancellation()
            switch update {
            case .ready(let address): return address
            case .waiting(let localDenied): denied = localDenied
            case .denied: throw OwnModelError.localNetworkDenied
            case .failed: throw OwnModelError.unreachable
            case .expired: throw denied ? OwnModelError.localNetworkDenied : OwnModelError.unreachable
            }
        }
        throw CancellationError()
    }

    private enum ProbeUpdate: Sendable {
        case ready(String), waiting(Bool), denied, failed, expired
    }
}
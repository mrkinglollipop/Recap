import Foundation

protocol ClaudeAudioDownloading {
    /// Caller owns the returned temporary file, including cleanup.
    func download(_ url: URL, maxBytes: Int64) async throws -> URL
}

/// Download to disk; cancel as soon as actual bytes or returned media type exceed the contract.
struct ClaudeAudioDownload: ClaudeAudioDownloading {
    static let limit: Int64 = 536_870_912
    static let types: Set<String> = ["audio/mpeg","audio/mp4","audio/x-m4a","audio/aac","audio/wav","audio/x-wav","audio/flac","audio/x-flac","audio/ogg","audio/webm","video/mp4"]
    static func accepts(_ response: URLResponse?, bytes: Int64, limit: Int64) -> Bool {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let mime = response.mimeType?.lowercased(), types.contains(mime), bytes <= limit,
              response.expectedContentLength <= limit else { return false }
        return true
    }
    private final class Bounds: NSObject, URLSessionDownloadDelegate {
        let limit: Int64
        private let lock = NSLock()
        private var invalid = false
        private var addresses: [String] = []
        private var redirect = false
        var rejected: Bool { lock.lock(); defer { lock.unlock() }; return invalid }
        var redirected: Bool { lock.lock(); defer { lock.unlock() }; return redirect }
        /// The addresses the download actually connected to.
        var remoteAddresses: [String] { lock.lock(); defer { lock.unlock() }; return addresses }
        init(limit: Int64) { self.limit = limit }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) { }
        // The server's probe accepts no redirect, and a redirect would reach a host nobody checked.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            lock.lock(); redirect = true; lock.unlock(); completionHandler(nil)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let remote = metrics.transactionMetrics.compactMap(\.remoteAddress)
            lock.lock(); addresses += remote; lock.unlock()
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if !ClaudeAudioDownload.accepts(downloadTask.response,bytes:totalBytesWritten,limit:limit) {
                lock.lock(); invalid = true; lock.unlock(); downloadTask.cancel()
            }
        }
    }
    func download(_ url: URL, maxBytes: Int64) async throws -> URL {
        guard url.scheme?.lowercased() == "https", url.host != nil else { throw ClaudeFeedRejection(reason:"Audio needs an HTTPS download link.") }
        // Audit 2 #20: checked here, on the iPhone, when it fetches; not only when the server first saw the link.
        try await ClaudeAudioAddress.check(host: url.host ?? "")
        let limit = min(Self.limit,maxBytes)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration:configuration)
        defer { session.invalidateAndCancel() }
        let bounds = Bounds(limit:limit)
        let temporary: URL, response: URLResponse
        do { (temporary,response) = try await session.download(from:url,delegate:bounds) }
        catch {
            if bounds.rejected { throw ClaudeFeedRejection(reason:"The download wasn’t supported audio within the 512 MiB limit.") }
            throw error
        }
        defer { try? FileManager.default.removeItem(at:temporary) }
        if bounds.redirected { throw ClaudeFeedRejection(reason:"The audio link redirects; send the final download link.") }
        // The name may have changed its answer since the check: refuse what came from a private address.
        // HTTPS also needs a certificate for this name, which a device on the owner's network doesn't have.
        guard bounds.remoteAddresses.allSatisfy({ ClaudeAudioAddress.bytes($0).map(ClaudeAudioAddress.isPublic) ?? false }) else {
            throw ClaudeAudioAddress.rejection
        }
        let bytes = try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, Self.accepts(response,bytes:Int64(bytes),limit:limit) else {
            throw ClaudeFeedRejection(reason:"The download wasn’t supported audio within the 512 MiB limit.")
        }
        let ext = response.mimeType == "video/mp4" ? "mp4" : response.mimeType?.contains("wav") == true ? "wav" : "m4a"
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try FileManager.default.moveItem(at:temporary,to:destination)
        return destination
    }
}

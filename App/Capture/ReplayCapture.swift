#if DEBUG
import Foundation
import OSLog

/// Simulator soak input. It enters immediately after BLE framing, so storage, segmentation,
/// transcription, conversation building, and summary scheduling remain the production path.
enum ReplayCapture {
    private static let logger = Logger(subsystem: "com.recap", category: "replay")
    private final class Counter { var value = 0 }
    static var requestedURL: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-RecapReplayCapture"), args.indices.contains(index + 1) else { return nil }
        let value = args[index + 1]
        if value == "bundled", let bundled = Bundle.main.url(forResource: "SyntheticSoak", withExtension: "opuslog") { return bundled }
        return URL(fileURLWithPath: value)
    }

    static func startupFailed(_ reason: String) {
        logger.error("Replay failed to start: \(reason, privacy: .public)")
    }

    static func start(_ url: URL, persistence: CapturePersistence) {
        Task.detached(priority: .utility) {
            logger.info("Replay started: \(url.lastPathComponent, privacy: .public)")
            let counter = Counter()
            do {
                HeatTelemetry.activity("live_capture", started: true)
                _ = try await replay(url, persistence: persistence) { counter.value = $0 }
            } catch {
                logger.error("Replay failed after \(counter.value, privacy: .public) frames: \(error.localizedDescription, privacy: .public)")
            }
            do { try persistence.closeLive() }
            catch { logger.error("Replay live-file close failed: \(error.localizedDescription, privacy: .public)") }
            HeatTelemetry.activity("live_capture", started: false)
            logger.info("Replay ended: \(counter.value, privacy: .public) frames")
            // Replay can finish before the model's file-close observer is installed, and live
            // Apple transcription is unavailable in Simulator. Always run the normal catch-up
            // path once the final file is closed so the release-gate exercises transcription.
            await MainActor.run { TranscriptsModel.shared.catchUp() }
        }
    }

    /// Shared by the release-gate driver and its end-to-end test. A limit makes the test use a
    /// short prefix of the shipped soak without introducing a second parser or capture path.
    static func replay(_ url: URL, persistence: CapturePersistence, paced: Bool = true,
                       frameLimit: Int? = nil, progress: (Int) -> Void = { _ in }) async throws -> Int {
        let reader = try CaptureFileReader(url: url)
        let replayStart = UInt64(Date().timeIntervalSince1970 * 1_000)
        var sourceStart: UInt64?, previous: UInt64?, count = 0
        while !Task.isCancelled, frameLimit.map({ count < $0 }) ?? true, let frame = try reader.next() {
            let sourceBase = sourceStart ?? frame.arrivalUnixMilliseconds
            sourceStart = sourceBase
            if paced, let previous {
                let delay = frame.arrivalUnixMilliseconds >= previous ? frame.arrivalUnixMilliseconds - previous : 0
                try await Task.sleep(for: .milliseconds(min(delay, 1_000)))
            }
            previous = frame.arrivalUnixMilliseconds
            let elapsed = frame.arrivalUnixMilliseconds - sourceBase
            try persistence.appendLive(CapturedFrame(arrivalUnixMilliseconds: replayStart + elapsed,
                packetID: frame.packetID, lastPacketID: frame.lastPacketID, streamID: frame.streamID,
                source: .live, opus: frame.opus))
            count += 1
            progress(count)
        }
        try Task.checkCancellation()
        return count
    }
}
#endif

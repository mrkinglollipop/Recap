import Foundation

/// A process-wide value that keeps only a success. A failed open is remembered for `retryInterval`, then the next
/// use tries again, so a passing failure (protected data before the first unlock after a restart, a Keychain item
/// that is not readable yet, a busy file) heals without a relaunch (audit P25-1). `allowRetry()` lets a known
/// recovery, such as protected data becoming available, retry at once. Opens are serialized: one value at most.
final class SuccessCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let open: () throws -> Value
    private let now: () -> TimeInterval
    private let retryInterval: TimeInterval
    private var kept: Value?
    private var failure: (error: Error, at: TimeInterval)?

    /// `now` is a monotonic clock (uptime), so a wall-clock change cannot hold a failure longer than `retryInterval`.
    init(retryInterval: TimeInterval = 10, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         open: @escaping () throws -> Value) {
        self.retryInterval = retryInterval; self.now = now; self.open = open
    }

    var result: Result<Value, Error> {
        lock.lock(); defer { lock.unlock() }
        if let kept { return .success(kept) }
        if let failure, now() - failure.at < retryInterval { return .failure(failure.error) }
        do {
            let value = try open()
            kept = value; failure = nil
            return .success(value)
        } catch {
            failure = (error, now())
            return .failure(error)
        }
    }

    /// The next use opens again instead of returning the remembered failure. A kept value is never replaced.
    func allowRetry() {
        lock.lock(); failure = nil; lock.unlock()
    }
}

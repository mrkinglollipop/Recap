import Foundation

/// Core-side edge for heat telemetry. The iOS app installs its MetricKit recorder at launch;
/// Mac logic builds leave it unset, so Core code can mark activity without depending on App/.
enum HeatActivity {
    static var recorder: ((String, Bool) -> Void)?
    static func mark(_ subsystem: String, started: Bool) { recorder?(subsystem, started) }

    /// Called when a step's CPU total goes from nothing to something, so the telemetry window that will carry it is
    /// flushed even when no start/stop mark arrives (`HeatTelemetry`).
    static var costsWaiting: (() -> Void)?

    /// CPU per step: runs `body` and adds the CPU time this thread spent in it to `step`'s running total, which the next
    /// telemetry window reports as one `cost.<step>` entry with `cpu_ms` and `count`. Only for synchronous work: thread
    /// CPU time cannot follow a body across an `await`. A step measured inside another is counted in both (the outer
    /// total includes it). Costs nothing beyond running `body` when no recorder is installed (tests, Mac logic builds).
    @discardableResult
    static func measure<T>(_ step: String, _ body: () throws -> T) rethrows -> T {
        guard recorder != nil else { return try body() }
        let start = threadCPUNanoseconds()
        defer { end(step, start) }
        return try body()
    }

    /// `measure` for a whole synchronous function, without re-indenting it:
    /// `let heatCost = HeatActivity.begin(); defer { HeatActivity.end("step", heatCost) }` as its first line.
    static func begin() -> UInt64? { recorder == nil ? nil : threadCPUNanoseconds() }
    /// Telemetry's own work joins the next existing window without causing another wake or upload.
    static func end(_ step: String, _ started: UInt64?, scheduleFlush: Bool = true) {
        guard let started else { return }
        if costs.add(step, nanoseconds: threadCPUNanoseconds() &- started, scheduleFlush: scheduleFlush) {
            costsWaiting?()
        }
    }

    /// A dispatch count for async work whose CPU time cannot be measured on one thread.
    static func count(_ step: String) {
        guard recorder != nil else { return }
        _ = costs.add(step, nanoseconds: 0, scheduleFlush: false)
    }

    static func hasPendingCount(_ step: String) -> Bool { costs.contains(step) }

    /// The totals gathered since the last call, emptied: `[step: (cpu nanoseconds, calls)]`.
    static func takeCosts() -> [String: (nanoseconds: UInt64, count: Int)] { costs.take() }

    static func threadCPUNanoseconds() -> UInt64 {
        #if canImport(Darwin)
        return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        #else
        var spec = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec)
        return UInt64(spec.tv_sec) * 1_000_000_000 + UInt64(spec.tv_nsec)
        #endif
    }

    private static let costs = CostTotals()

    final class CostTotals: @unchecked Sendable {
        private let lock = NSLock()
        private var totals: [String: (nanoseconds: UInt64, count: Int)] = [:]
        private var flushRequested = false
        /// Reports whether this sample needs to schedule a flush for the current window.
        func add(_ step: String, nanoseconds: UInt64, scheduleFlush: Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            let request = scheduleFlush && !flushRequested
            if request { flushRequested = true }
            let current = totals[step] ?? (0, 0)
            totals[step] = (current.nanoseconds &+ nanoseconds, current.count + 1)
            return request
        }
        func take() -> [String: (nanoseconds: UInt64, count: Int)] {
            lock.lock(); defer { lock.unlock() }
            let taken = totals
            totals = [:]
            flushRequested = false
            return taken
        }
        func contains(_ step: String) -> Bool { lock.withLock { totals[step] != nil } }
    }
}

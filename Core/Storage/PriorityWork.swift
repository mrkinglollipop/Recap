import Foundation

/// JANK1: background work that stays at its own priority. Awaiting `Task.detached(priority: .utility)` from the main
/// actor can raise the task to the screen's priority, competing for CPU during scrolling. A dispatch work item enforces
/// its quality of service, and the caller waits on a continuation without raising it.
enum PriorityWork {
    /// Runs `body` on a global queue at `priority`. The caller's cancellation does not stop it; check afterwards.
    static func run<T: Sendable>(_ priority: TaskPriority, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        let qos = qos(for: priority)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos.qosClass).async(execute: DispatchWorkItem(qos: qos, flags: .enforceQoS) {
                continuation.resume(with: Result { try body() })
            })
        }
    }

    static func qos(for priority: TaskPriority) -> DispatchQoS {
        switch priority {
        case .background: return .background
        case .utility: return .utility
        case .userInitiated, .high: return .userInitiated
        default: return .default
        }
    }
}

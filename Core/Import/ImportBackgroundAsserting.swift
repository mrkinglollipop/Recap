import Foundation

/// The system result describes this execution window, not whether the durable queue is empty.
enum ContinuedTaskOutcome {
    case finished, handedOff, failed
}

@MainActor protocol ImportBackgroundAsserting: AnyObject {
    func start(control: ImportControl, totalMilliseconds: Int64) async -> Bool
    func update(milliseconds: Int64)
    func end(_ outcome: ContinuedTaskOutcome)
}

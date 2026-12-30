import Foundation
#if os(iOS)
import BackgroundTasks
#endif

/// The overnight catch-up task: transcription of the backlog while the phone is locked on the charger.
enum TranscriptionCatchUp {
    static let identifier = RecapIdentity.id("transcription.catchup")
    /// How long after a request the system may start it.
    static let delay: TimeInterval = 15 * 60

    #if os(iOS)
    /// External power on, no network needed (SpeechAnalyzer runs on the device).
    static func request(earliest: Date, needsNetwork: Bool = false) -> BGProcessingTaskRequest {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = needsNetwork
        request.earliestBeginDate = earliest
        return request
    }
    #endif
}

/// Submits the catch-up request. The app uses `BGTaskScheduler`; tests use a fake.
protocol TranscriptionCatchUpScheduling<Request>: AnyObject {
    associatedtype Request
    /// Throws when the system refuses (the simulator always does).
    func submit(_ request: Request) throws
}

/// True while a background catch-up task is running, so the coordinator's file-closed observer
/// may start work with the app backgrounded.
final class TranscriptionBackgroundRun: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    func set(_ value: Bool) { lock.lock(); running = value; lock.unlock() }
}

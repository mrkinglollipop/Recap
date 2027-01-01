import Foundation
import CoreMotion
import Combine
import UIKit

protocol BoundaryMotionManager: AnyObject {
    var available: Bool { get }
    var authorization: CMAuthorizationStatus { get }
    func start(_ handler: @escaping (BoundaryMotionEvent?) -> Void)
    func stop()
    func history(from: Date, through: Date, reply: @escaping ([BoundaryMotionEvent]?, Error?) -> Void)
}

final class AppleBoundaryMotionManager: BoundaryMotionManager {
    /// Creating CMMotionActivityManager or stopping its updates on iOS 27 can raise the motion prompt.
    /// Create it on first use so a person who has not opted in is never asked at launch.
    private lazy var manager = CMMotionActivityManager()
    private var started = false
    var available: Bool { CMMotionActivityManager.isActivityAvailable() }
    var authorization: CMAuthorizationStatus { CMMotionActivityManager.authorizationStatus() }
    func start(_ handler: @escaping (BoundaryMotionEvent?) -> Void) {
        started = true
        manager.startActivityUpdates(to: .main) { handler($0.map(Self.event)) }
    }
    func stop() {
        guard started else { return }
        started = false
        manager.stopActivityUpdates()
    }
    func history(from: Date, through: Date, reply: @escaping ([BoundaryMotionEvent]?, Error?) -> Void) {
        manager.queryActivityStarting(from: from, to: through, to: .main) { reply($0?.map(Self.event), $1) }
    }
    static func event(_ activity: CMMotionActivity) -> BoundaryMotionEvent {
        var flags: BoundaryMotionEvent.Flags = []
        if activity.stationary { flags.insert(.stationary) }
        if activity.walking { flags.insert(.walking) }
        if activity.running { flags.insert(.running) }
        if activity.automotive { flags.insert(.automotive) }
        if activity.cycling { flags.insert(.cycling) }
        if activity.unknown { flags.insert(.unknown) }
        let confidence: BoundaryMotionEvent.Confidence
        switch activity.confidence {
        case .high: confidence = .high
        case .medium: confidence = .medium
        default: confidence = .low
        }
        return BoundaryMotionEvent(start: activity.startDate, flags: flags, confidence: confidence)
    }
}

/// Explicit opt-in follows PlaceAuthorizationFlow: launch/foreground may refresh, never prompt.
/// All entry points and manager replies run on main. No raw accelerometer polling.
final class BoundaryMotionSource: ObservableObject {
    static let shared: BoundaryMotionSource = {
        let url = (try? RecapStorage.shared.get().root)?.appendingPathComponent("context/motion.json")
        let writer = DispatchQueue(label: RecapIdentity.id("motion-evidence"), qos: .utility)
        return BoundaryMotionSource(manager: AppleBoundaryMotionManager(), evidence: BoundaryMotionEvidence(url: url, publish: .shared, writer: writer))
    }()
    @Published private(set) var enabled: Bool
    @Published private(set) var status: CMAuthorizationStatus
    @Published private(set) var failure: String?
    var available: Bool { manager.available }
    let evidence: BoundaryMotionEvidence
    private let manager: BoundaryMotionManager
    private let now: () -> Date
    private let scheduler: CaptureScheduler
    private let flushDelay: TimeInterval
    private var foreground: NSObjectProtocol?
    private var lifecycle: [NSObjectProtocol] = []
    private var flushPending = false
    private var flushGeneration = 0
    private var generation = 0
    private var streaming = false
    private var querying = false
    init(manager: BoundaryMotionManager, evidence: BoundaryMotionEvidence, now: @escaping () -> Date = Date.init,
         scheduler: CaptureScheduler = MainCaptureScheduler(), flushDelay: TimeInterval = 600) {
        self.manager = manager; self.evidence = evidence; self.now = now
        self.scheduler = scheduler; self.flushDelay = flushDelay
        let optedIn = evidence.state.enabledAt != nil
        enabled = optedIn; status = optedIn ? manager.authorization : .notDetermined
        foreground = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.resume() }
        lifecycle = [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in self?.flushNow() }
        }
    }
    deinit {
        if streaming { manager.stop() }
        if let foreground { NotificationCenter.default.removeObserver(foreground) }
        lifecycle.forEach { NotificationCenter.default.removeObserver($0) }
    }
    var notice: String? {
        if let failure { return failure }
        if !available { return "Motion activity is unavailable on this device." }
        if enabled && (status == .denied || status == .restricted) { return "Motion access is off. You can allow it in iPhone Settings." }
        if enabled && status == .notDetermined && evidence.state.asked { return "Motion access has not been allowed. Check iPhone Settings." }
        return nil
    }
    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        do {
            let time = now()
            try evidence.update { $0.enabledAt = value ? time : nil; $0.historyThrough = nil }
            enabled = value; failure = nil
            cancelFlush()
        } catch { failure = "Could not save the motion setting."; return }
        generation += 1; querying = false
        if streaming { manager.stop(); streaming = false }
        status = manager.authorization
        guard value, available else { return }
        if status == .notDetermined && !evidence.state.asked {
            do { try evidence.update { $0.asked = true } }
            catch { failure = "Could not save the motion setting."; return }
            // Core Motion has no separate requestAuthorization API. This explicit query asks once.
            let token = generation, time = now()
            querying = true
            manager.history(from: time, through: time) { [weak self] _, _ in
                guard let self, self.generation == token else { return }
                self.querying = false; self.resume()
            }
        } else { resume() }
    }
    /// Account deletion erases the storage root; nothing may keep sensing or recreate motion.json there.
    func stopForAccountDeletion() {
        generation += 1; querying = false
        if streaming { manager.stop(); streaming = false }
        cancelFlush(); evidence.forget(); enabled = false; failure = nil
    }
    /// Live events stay in memory; at most one timer writes them out. A lost tail is re-queried
    /// from Core Motion history, which resume() starts at historyThrough minus five minutes.
    private func scheduleFlush() {
        guard !flushPending else { return }
        flushPending = true
        let token = flushGeneration
        scheduler.after(flushDelay) { [weak self] in
            guard let self, self.flushGeneration == token else { return }
            self.flushInBackground()
        }
    }
    private func cancelFlush() { flushGeneration += 1; flushPending = false }
    /// The periodic flush encodes and writes off the main thread. Going to the background or quitting
    /// still uses `flushNow()`, which waits for the write.
    private func flushInBackground() {
        cancelFlush()
        evidence.flushInBackground { [weak self] error in
            if error != nil { self?.failure = "Could not save motion activity." }
        }
    }
    private func flushNow() {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("motion_flush", cost) }
        cancelFlush()
        do { try evidence.flush() }
        catch { failure = "Could not save motion activity." }
    }
    func resume() {
        guard enabled else {
            if streaming { manager.stop(); streaming = false }
            return
        }
        status = manager.authorization
        guard available, status == .authorized else {
            if streaming { manager.stop(); streaming = false }
            return
        }
        if !streaming {
            streaming = true
            let token = generation
            manager.start { [weak self] event in
                guard let self, self.generation == token, self.enabled else { return }
                self.status = self.manager.authorization
                guard self.status == .authorized else { self.manager.stop(); self.streaming = false; return }
                guard let event, let start = self.evidence.state.enabledAt else { return }
                if self.evidence.ingestLive(event, from: start, through: self.now()) { self.scheduleFlush() }
            }
        }
        guard !querying, let enabledAt = evidence.state.enabledAt else { return }
        let end = now()
        let start = max(enabledAt, end.addingTimeInterval(-6 * 3600), (evidence.state.historyThrough ?? enabledAt).addingTimeInterval(-300))
        guard start < end else { return }
        querying = true
        let token = generation
        manager.history(from: start, through: end) { [weak self] events, error in
            guard let self, self.generation == token else { return }
            self.querying = false; self.status = self.manager.authorization
            guard self.enabled, self.status == .authorized, error == nil, let events else { return }
            self.evidence.ingestInBackground(events, from: start, through: end, historyThrough: end) { [weak self] error in
                self?.failure = error == nil ? nil : "Could not save motion activity."
            }
        }
    }
}

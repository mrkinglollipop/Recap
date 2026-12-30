import ActivityKit
import Combine
import Foundation
import UIKit

/// What the Lock Screen card is told about capture, read from `CaptureSession`.
struct RecordingCardInput: Equatable {
    var paired: Bool
    var paused: Bool
    var pauseUntil: Date?
    var connected: Bool
    /// Connected, capturing, and no warning that stops recording.
    var recording: Bool
    var battery: Int?
}

/// Turns capture status into the card's content. Pure, so it is tested without ActivityKit.
struct RecordingCardTracker {
    typealias Content = RecordingActivityAttributes.ContentState
    /// A drop out of Listening shorter than this keeps the original "Listening since" when it comes back,
    /// so a reconnect blip does not reset the time.
    static let blip: TimeInterval = 60
    private(set) var content: Content?
    private var listeningSince: Date?
    private var leftListeningAt: Date?

    /// Continues from a card that is already showing (relaunch), so its "since" survives.
    mutating func adopt(_ content: Content) {
        self.content = content
    }

    /// The card's content for this input, or nil when there is no pendant and no card should show.
    @discardableResult
    mutating func update(_ input: RecordingCardInput, now: Date) -> Content? {
        guard input.paired else {
            content = nil; listeningSince = nil; leftListeningAt = nil
            return nil
        }
        let status: Content.Status = input.paused ? .paused
            : !input.connected ? .notConnected
            : input.recording ? .listening : .notRecording
        var since = now
        if let content, content.status == status {
            since = content.since
        } else {
            // Only a connection drop is a blip. A pause is the owner's choice, so Listening restarts after it.
            if status == .paused { listeningSince = nil; leftListeningAt = nil }
            else if let content, content.status == .listening { listeningSince = content.since; leftListeningAt = now }
            if status == .listening, let earlier = listeningSince, let left = leftListeningAt, now.timeIntervalSince(left) < Self.blip {
                since = earlier
            }
        }
        let battery = input.battery.map { min(100, max(0, $0)) }
        let next = Content(status: status, since: since, until: status == .paused ? input.pauseUntil : nil,
                           battery: battery, updated: now)
        content = next
        return next
    }

    /// Whether `next` is worth sending to the card over `shown`. R98 and battery: only a real change is sent, plus a
    /// refresh of a Listening card every 10 minutes so its stale date keeps moving while the app is alive.
    static func needsPush(_ next: Content, over shown: Content?) -> Bool {
        guard let shown else { return true }
        if next.status != shown.status || next.since != shown.since || next.until != shown.until { return true }
        switch (next.battery, shown.battery) {
        case let (new?, old?) where abs(new - old) >= 5: return true
        case (.some, nil), (nil, .some): return true
        default: break
        }
        return next.status == .listening && next.updated.timeIntervalSince(shown.updated) >= refresh
    }
    static let refresh: TimeInterval = 10 * 60

    /// A Listening card that the app stops confirming says "No update since" after this long. A timed pause goes stale
    /// a little after its end, in case the app is not awake to say recording resumed.
    static func staleDate(for content: Content) -> Date? {
        switch content.status {
        case .listening: return content.updated.addingTimeInterval(30 * 60)
        case .paused: return content.until?.addingTimeInterval(2 * 60)
        case .notConnected, .notRecording: return nil
        }
    }

    /// iOS ends a card after about 8 hours. Opening Recap replaces one older than this, so it lasts the longest.
    static let replaceAfter: TimeInterval = 2 * 60 * 60
}

/// Starts, updates and ends the Lock Screen recording card from `CaptureSession`. Main thread only.
/// The card can only be started while Recap is open; after iOS ends it, it comes back the next time Recap opens.
final class RecordingActivityController {
    private typealias Card = Activity<RecordingActivityAttributes>
    private let session: CaptureSession
    private var tracker = RecordingCardTracker()
    private var activity: Card?
    private var shown: RecordingCardTracker.Content?
    private var subscriptions = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private var evaluationScheduled = false
    private var deadlineGeneration = 0

    /// Settings › Pendant › Lock Screen Card. On by default; the Control Center tile is separate.
    static let enabledKey = "lockScreen.card.enabled"
    private var cardEnabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    init(session: CaptureSession) {
        self.session = session
    }

    func start() {
        // Relaunch: continue the card already showing, and never start a second one.
        let existing = Card.activities
        if let first = existing.first {
            activity = first
            tracker.adopt(first.content.state); shown = first.content.state
        }
        for extra in existing.dropFirst() { Task { await extra.end(nil, dismissalPolicy: .immediate) } }
        // Any published change (state, battery, warning, pause) re-checks, at most once a second.
        // The Control Center tile's tap arrives here (SetRecordingIntent runs in the app). Pause takes the length last
        // picked in Recap; a pause is refused while the pendant is not connected (R96), and the tile then flips back.
        RecordingControl.apply = { [weak self] recording in
            guard let self else { return }
            self.session.clearPauseOutcome()
            if recording { self.session.resume(source: .control) } else { self.session.pause(source: .control) }
            self.evaluate()
            RecordingControl.reload()
        }
        session.objectWillChange.sink { [weak self] _ in self?.scheduleEvaluation() }.store(in: &subscriptions)
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in self?.becameActive() })
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                object: nil, queue: .main) { [weak self] _ in self?.scheduleEvaluation() })
        Task { @MainActor [weak self] in
            for await _ in ActivityAuthorizationInfo().activityEnablementUpdates { self?.evaluate() }
        }
        evaluate()
    }

    private func scheduleEvaluation() {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("recording_card_signal", cost, scheduleFlush: false) }
        guard !evaluationScheduled else { return }
        evaluationScheduled = true
        // A change can be the last thing the app does before iOS suspends it (a pause ending at the same second a
        // Battery Saver rest lets the pendant go), so the card update is held open until it has been sent.
        // If iOS takes the time back first, it is handed back at once, as Apple requires (else iOS ends the app and
        // pendant capture with it).
        let window = CardSendWindow()
        window.id = UIApplication.shared.beginBackgroundTask(withName: "recap.lock-screen-card") { window.end() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.evaluationScheduled = false
            HeatTelemetry.observeBurst(.timer) { self?.evaluate() }
            // The update itself is a Task started in evaluate(); give it a moment to be handed to iOS.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { window.end() }
        }
    }

    private func becameActive() {
        // Replace an old card while Recap is open, the only time one can be started.
        if let activity, Date().timeIntervalSince(activity.attributes.started) > RecordingCardTracker.replaceAfter {
            let old = activity
            self.activity = nil; shown = nil
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        evaluate()
    }

    private func input(now: Date) -> RecordingCardInput {
        let milliseconds = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        // No mark write here: this runs about once a second on main, in the background too (watchdog).
        let pause = session.pauseStatus(at: milliseconds, observe: false)
        var until: Date?
        if case .pausedUntil(let deadline) = pause { until = Date(timeIntervalSince1970: Double(deadline) / 1000) }
        // Battery Saver rest: the pendant is recording to its own storage, so the card shows recording, not a lost link.
        let resting = session.restingSince != nil
        let connected = session.connected || resting
        let stops = PendantStatusModel.warning(for: session.warning, connected: connected, paused: false)?.stopsRecording == true
        let recording = (resting || (session.connected && session.state == "Capturing")) && !stops && !session.firmwareUpdateHeld
        return RecordingCardInput(paired: session.device != nil, paused: pause?.isPaused == true, pauseUntil: until,
                                  connected: connected, recording: recording, battery: session.battery.map(Int.init))
    }

    private func evaluate() {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("recording_card", cost) }
        let now = Date()
        let next = tracker.update(input(now: now), now: now)
        RecordingControl.publish(next?.status)
        guard let next, cardEnabled else { end(); return }
        if let until = next.until, until > now { scheduleDeadline(until) }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let activity, activity.activityState != .ended, activity.activityState != .dismissed {
            guard RecordingCardTracker.needsPush(next, over: shown) else { return }
            shown = next
            let content = ActivityContent(state: next, staleDate: RecordingCardTracker.staleDate(for: next))
            HeatActivity.count("recording_card_update")
            Task { await activity.update(content) }
            return
        }
        // Ended by iOS (8 hours) or dismissed: start again, but only while Recap is open.
        activity = nil; shown = nil
        guard UIApplication.shared.applicationState == .active else { return }
        do {
            HeatActivity.count("recording_card_request")
            activity = try Card.request(attributes: RecordingActivityAttributes(started: now),
                                        content: ActivityContent(state: next, staleDate: RecordingCardTracker.staleDate(for: next)),
                                        pushType: nil)
            shown = next
        } catch {
            // Live Activities off or over the system's limit: no card; capture is unaffected.
            activity = nil
        }
    }

    /// Re-checks when a timed pause ends, so the card says Listening without waiting for another change.
    private func scheduleDeadline(_ until: Date) {
        deadlineGeneration += 1
        let token = deadlineGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, until.timeIntervalSinceNow) + 1) { [weak self] in
            guard let self, token == self.deadlineGeneration else { return }
            HeatTelemetry.observeBurst(.timer) { self.evaluate() }
        }
    }

    private func end() {
        activity = nil; shown = nil
        for card in Card.activities {
            HeatActivity.count("recording_card_end")
            Task { await card.end(nil, dismissalPolicy: .immediate) }
        }
    }
}

/// The background time that holds a Lock Screen card change open: ended once, by the timer or by iOS's expiry,
/// whichever comes first. Main thread only, like the controller.
private final class CardSendWindow {
    var id: UIBackgroundTaskIdentifier = .invalid
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

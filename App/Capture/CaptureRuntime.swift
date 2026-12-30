import Foundation
import UIKit
import Combine

/// Process-lifetime owner. The app delegate initializes it even without constructing a scene.
final class CaptureRuntime: ObservableObject {
    static let shared = CaptureRuntime()
    // Set once, on the main thread: at launch, or by a later retry while they are still nil (audit P25-1).
    private(set) var session: CaptureSession?
    private(set) var pairing: PairingStrategy?
    private(set) var startupError: String?
    /// SCH: recording rules acting on the session's pause state. Nil when capture is unavailable.
    private(set) var rules: RecordingRuleController?
    private(set) var boundaryPlaces: BoundaryPlaceSource?
    /// CALB1: phone calls as conversation boundaries.
    private var calls: PhoneCallObserver?
    /// Routines slice 5: filing routines run as recaps are written.
    private var filing: RoutineFilingRunner?
    /// The Lock Screen recording card.
    private var recordingCard: RecordingActivityController?
    private var foregroundObserver: NSObjectProtocol?
    /// While capture is unavailable: retry when protected data becomes available or the app comes to the front.
    private var retryObservers: [NSObjectProtocol] = []
    private var askRecovered = false
    /// Launch work that needs storage (transcription, recaps), run once if capture starts after launch. Main thread.
    var onLateStart: (() -> Void)?
    private init() {
        // Hosted unit tests exercise injected transports without starting a Bluetooth radio.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            startupError = "Unit test host"; return
        }
        start()
        guard session == nil else { return }
        // P25-1: a background launch before the first unlock after a restart (Bluetooth or location relaunch) cannot
        // open storage yet. That must not leave recording off until the app is killed: try again once it can.
        let center = NotificationCenter.default
        retryObservers = [
            center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
                RecapStorage.retryAfterFailure(); self?.retryStart()
            },
            // Coming to the front is the owner's action, not a loop: retry storage at once, not after its interval.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                RecapStorage.retryAfterFailure()
                // The foreground observer added by a start here misses this activation, so catch up on it directly.
                if self?.retryStart() == true { self?.session?.becameActive() }
            }
        ]
    }
    /// Main thread only. Starts capture if it is still unavailable; once it runs, the retry observers go away.
    /// True when this call started it.
    @discardableResult private func retryStart() -> Bool {
        guard session == nil else { return false }
        start(lateStart: true)
        guard session != nil else { return false }
        for observer in retryObservers { NotificationCenter.default.removeObserver(observer) }
        retryObservers = []
        let late = onLateStart; onLateStart = nil
        late?()
        return true
    }
    /// Every throwing step comes before anything starts, so a failed try leaves nothing running and can be repeated.
    /// Main thread only (launch, or `retryStart`).
    private func start(lateStart: Bool = false) {
        do {
            let storage = try RecapStorage.shared.get()
            // Process-lifetime launch recovery belongs here, never to opening a database. Once per run: a later
            // retry must not fail an Ask that started after storage opened.
            if !askRecovered { try AskService.recoverAtLaunch(database: storage.database); askRecovered = true }
            let persistence = try DiskCapturePersistence(storage: storage, queuesRingWrites: true)
            // Fail closed: capture never starts on an unreadable pause table, or it would record through a pause.
            let pauses = try CapturePauseStore(database: storage.database)
            let transport = BluetoothCaptureTransport()
            let session = CaptureSession(transport: transport, persistence: persistence, scheduler: MainCaptureScheduler(), appState: {
                switch UIApplication.shared.applicationState {
                case .active: return "active"
                case .inactive: return "inactive"
                case .background: return "background"
                @unknown default: return "unknown"
                }
            }, pauses: pauses, micWriteQueue: DispatchQueue(label: "recap.mic-sleep-writes", qos: .utility),
               ringDatabaseQueue: DispatchQueue(label: "recap.ring-progress", qos: .userInitiated))
            let pairing: PairingStrategy = Bundle.main.object(forInfoDictionaryKey: "RecapPairing") as? String == "scan"
                ? ScanPairingStrategy(transport: transport) : AccessoryPairingStrategy()
            session.syncReminder = PendantSyncReminder()
            session.onRestChanged = {
                Task { @MainActor in PendantPullBackground.submit() }
            }
            // A rest restored from preferences at launch changes nothing, so its charger pull is submitted here.
            Task { @MainActor in PendantPullBackground.submit() }
            pairing.onSelection = { [weak session] in session?.select($0) }
            pairing.onRemoval = { [weak session] id in if session?.device == id { session?.forget() } }
            pairing.onError = { [weak session] in session?.pairingFailed($0) }
            let boundaryPlaces = BoundaryPlaceSource(database: storage.database,
                                                    writeQueue: DispatchQueue(label: "recap.place-evidence", qos: .utility))
            self.boundaryPlaces = boundaryPlaces
            let placeRules = LocationRulePlaces()
            placeRules.onContext = { [weak boundaryPlaces] id, place, inside, date in
                boundaryPlaces?.savedPlace(id, place: place, inside: inside, at: date)
            }
            boundaryPlaces.restore()
            // MAP1: stops, places and conversation links follow the place evidence.
            Task { @MainActor in PlacesService.shared?.start() }
            let rules = RecordingRuleController(store: .shared, target: session, calendarSource: EventKitRuleCalendar(),
                                                places: placeRules, scheduler: MainCaptureScheduler(), defaults: .standard, log: .shared,
                                                processingIntervals: RuleProcessingIntervals(database: storage.database), notifier: LocalRuleNotifier())
            session.rules = rules
            objectWillChange.send()
            self.session = session; self.pairing = pairing; self.rules = rules; startupError = nil
            let observeForeground: () -> Void = { [weak self, weak session] in
                self?.foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                    object: nil, queue: .main) { [weak session] _ in session?.becameActive() }
            }
            // A retry runs inside an activation (or an unlock) notification: observing from the next turn makes sure
            // this activation is caught up exactly once, by the retry itself, never twice.
            if lateStart { DispatchQueue.main.async { observeForeground() } } else { observeForeground() }
            BoundaryMotionSource.shared.resume()
            rules.start(); HeatTelemetry.activity("live_capture", started: true); session.start(); pairing.start()
            calls = PhoneCallObserver(database: storage.database)
            let filing = RoutineFilingRunner(database: storage.database); filing.start(); self.filing = filing
            let recordingCard = RecordingActivityController(session: session); recordingCard.start(); self.recordingCard = recordingCard
        } catch { startupError = "Capture storage unavailable: \(error.localizedDescription)" }
    }
    func pair() {
        guard let session, let pairing else { return }
        PairingFlow.pair(session: session, pairing: pairing)
    }
    func forget() {
        guard let session, let device = session.device else { return }
        // Cancel reconnect intent immediately; removal errors remain visible and retryable.
        pairing?.forget(device) { [weak session] error in
            if let error { session?.pairingFailed(error) } else { session?.forget() }
        }
    }
}

@objc(RecapCaptureBootstrap)
final class CaptureBootstrap: NSObject {
    /// What a normal launch starts. Tests replace it; production never does.
    static var starter: () -> Void = { _ = CaptureRuntime.shared }
    /// The single production entry point (`RecapAppDelegate` calls it). A DEBUG import-bench launch returns before
    /// `CaptureRuntime.shared`, and so the owner's storage, is touched.
    @objc static func startCapture() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-F5AskScenario") { return }
        if let replay = ReplayCapture.requestedURL {
            // Construct the same process-lifetime owners as a pendant launch before injecting
            // already-framed audio. This starts rules, transcription, conversation draining,
            // extraction, and recap scheduling; only Bluetooth framing is bypassed.
            starter()
            _ = TranscriptsModel.shared
            if let session = CaptureRuntime.shared.session { session.startReplay(replay) }
            else { ReplayCapture.startupFailed(CaptureRuntime.shared.startupError ?? "Capture runtime unavailable") }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("-RecapReplayCapture") {
            ReplayCapture.startupFailed("Replay input was not found")
            return
        }
        #endif
        guard NormalLaunch.allowed else { return }
        starter()
        started = true
    }
    /// True once a normal launch started capture; fixture and bench launches leave it false.
    static private(set) var started = false
}

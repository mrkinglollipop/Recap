import Foundation
import Combine
import UIKit

/// All mutations and transport callbacks run on the main queue. No audio decoding lives here.
final class CaptureSession: ObservableObject {
    /// Optional enrollment listener; normal capture persistence remains unchanged.
    static let enrollmentFrame = Notification.Name("Recap.enrollmentFrame")
    @Published private(set) var state = "Ready to pair"
    @Published private(set) var battery: UInt8?
    /// When `battery` was last received (wall-clock milliseconds), from a read or a notification. Cleared with it.
    @Published private(set) var batteryUpdatedAt: UInt64?
    @Published private(set) var firmware: String?
    @Published private(set) var codec: UInt8?
    @Published private(set) var lastPacket: UInt64?
    /// Tracks every live arrival without invalidating every session observer at BLE packet rate.
    private var lastPacketTime: UInt64?
    private var lastPacketPublicationTime: UInt64?
    @Published private(set) var storageStatus = "Waiting for pendant" {
        // Heat telemetry: one span per offline-audio pull over Bluetooth, so a battery spike during a pull names it.
        didSet {
            let syncing = storageStatus == Self.syncingStoredAudio
            if syncing != pendantSyncMarked { pendantSyncMarked = syncing; HeatActivity.mark("pendant_sync", started: syncing) }
        }
    }
    private static let syncingStoredAudio = "Syncing stored audio"
    private var pendantSyncMarked = false
    @Published private(set) var lastSync: UInt64?
    @Published private(set) var warning: String?
    /// The raw reason for the latest failed pendant storage sync, for Capture diagnostics only. Cleared by a good sync.
    @Published private(set) var lastSyncError: String?
    /// Counted per stored frame but not published per frame: the only reader (Capture diagnostics) redraws every
    /// second, and the metrics save below announces the change at most once a second.
    private(set) var framesToday = 0
    @Published private(set) var gapCount = 0
    @Published private(set) var longestGap: TimeInterval = 0
    /// Changes on every committed pause or resume; views read `pauseStatus(at:)` at their own redraw time.
    @Published private(set) var pauseRevision = 0
    /// The last pause or resume outcome the owner should see ("Pendant not connected", a write error).
    @Published private(set) var pauseOutcome: CapturePauseOutcome?
    private(set) var device: UUID?
    private(set) var connected = false
    private(set) var connectOutstanding = false
    /// Pair already restarted the connection to the remembered pendant and it has not connected since:
    /// the next Pair tap pairs again instead of waiting on the same pendant.
    @Published private(set) var pairRetryPending = false
    @Published private(set) var pendantLightCharacteristicAvailable: Bool?
    @Published private(set) var pendantLight: PendantLight
    @Published private(set) var pendantLightStatus = "Applies when connected"
    private var lightCaptureActive = false
    private var lightTimerGeneration = 0
    private var firmwareUpdating = false
    private var firmwareLightCompletion: ((Bool) -> Void)?
    private var firmwareLightGeneration = 0
    private lazy var lightWriter = PendantSettingWriter(transport: transport, characteristic: OmiGATT.ledDimRatio, initialValue: PendantLight.normalRatio) { [weak self] event in
        guard let self else { return }
        switch event {
        case .applying: self.pendantLightStatus = "Applying pendant light"
        case .checking: self.pendantLightStatus = "Checking pendant light"
        case .confirmed(let value):
            self.pendantLightStatus = value == 0 ? "Off saved · applies on next light change" :
                value == PendantLight.normalRatio ? "Normal brightness saved · applies on next light change" :
                "Dim brightness saved · applies on next light change"
            if value == (self.pendantLight == .off && !self.releasingPendant ? 0 : PendantLight.normalRatio) { self.finishFirmwareLight(true) }
        case .reported: self.pendantLightStatus = "Pendant brightness differs"; self.finishFirmwareLight(false)
        case .invalid: self.pendantLightStatus = "Light read-back invalid"; self.finishFirmwareLight(false)
        case .failed: self.pendantLightStatus = "Light setting could not be confirmed"; self.finishFirmwareLight(false)
        }
    }
    let mic: MicMonitor
    private let transport: CaptureTransport
    private let persistence: CapturePersistence
    /// Only database bookkeeping goes here. Audio and the Bluetooth state machine stay on main.
    private let ringDatabaseQueue: DispatchQueue?
    private let scheduler: CaptureScheduler
    private let preferences: UserDefaults
    private let settings: AccountSettings
    private lazy var buttonDispatcher = PendantButtonDispatcher(scheduler: scheduler)
    private var pendantFeatures: UInt32 = 0
    private var hapticGeneration = 0
    private var hapticQueue: [[UInt8]] = []
    private var hapticPlaying: (bytes: [UInt8], index: Int)?
    private var suppressPauseHaptic = false
    private var lowBatteryHaptics: Set<UInt8> = []
    private func lowBatteryHapticKey(_ identifier: UUID) -> String { "pendant.lowBatteryHaptic.\(identifier.uuidString)" }
    private func restoreLowBatteryHaptics(for identifier: UUID) {
        lowBatteryHaptics = Set((preferences.array(forKey: lowBatteryHapticKey(identifier)) as? [NSNumber] ?? []).map { $0.uint8Value })
    }
    private func saveLowBatteryHaptics() {
        guard let device else { return }
        preferences.set(lowBatteryHaptics.sorted(), forKey: lowBatteryHapticKey(device))
    }
    private func rearmLowBatteryHaptics() {
        guard !lowBatteryHaptics.isEmpty else { return }
        lowBatteryHaptics.removeAll(); saveLowBatteryHaptics()
    }
    var pendantHapticAvailable: Bool { connected && pendantFeatures & (1 << 5) != 0 && available.contains(OmiGATT.haptic) }
    private let appState: () -> String
    /// Nil means pause is unavailable. Main queue only, like everything else here.
    private let pauses: CapturePauseStore?
    // FW1: maintenance holds never write a user pause (which would discard stored audio).
    private(set) var firmwareUpdateHeld = false
    private var firmwareVerificationOnly = false
    private var firmwareLivePaused = false
    /// MUTE1: unmute writes sent on this connection. Recap never mutes the pendant; see `muteEvent`.
    private var muteClearAttempts = 0
    private(set) var firmwareEmptyRevision = 0
    private(set) var firmwareSyncFailureRevision = 0
    var firmwareStorageReady: Bool { storageSubscribed }
    private(set) var firmwareReadRevision = 0
    private(set) var firmwareBatteryRevision = 0
    private(set) var firmwareChargingRevision = 0
    @Published private(set) var charging: Bool?
    @Published private(set) var model: String?
    func refreshFirmwareBattery() {
        guard connected else { return }
        batteryReadSource = "firmware"
        transport.read(OmiGATT.battery); transport.read(OmiGATT.chargingStatus)
    }
    /// The battery level is re-read this often while connected, on top of the pendant's own notifications.
    static let batteryRefreshSeconds: TimeInterval = 60
    /// An unchanged raw battery value is logged at most this often (it is always logged when it changes).
    static let batteryLogQuietMilliseconds: UInt64 = 5 * 60 * 1000
    private var batteryTickGeneration = 0
    /// What asked for the battery read in flight, so its reply is logged as a read rather than a notification.
    private var batteryReadSource: String?
    /// The last battery line written to the capture log, and how many identical values arrived since.
    private var batteryLogged: (raw: Data, at: UInt64, repeats: Int)?
    /// Battery notifications arrive every 5 s and each one wakes the app, so they are on only while something needs
    /// the app awake (see `batteryNotificationsWanted`); otherwise the level is read on demand.
    private var batteryReady = false
    private var batteryRequested: Bool?
    private var batteryRetryAt: UInt64?
    /// When the last battery read was asked for.
    private var batteryReadAt: UInt64?
    /// Without kept audio for this long, battery notifications stop. Longer than the 10-minute conversation close, so
    /// the close and its recap still run in the background as before.
    static let quietNotifyMilliseconds: UInt64 = 15 * 60_000
    /// While nothing is recorded, a background wake re-reads the battery at most this often.
    static let quietBatteryReadMilliseconds: UInt64 = 10 * 60_000
    /// Starts the quiet window when nothing has been heard yet: connect, and the end of a pause.
    private var quietBaseline: UInt64?
    func holdForFirmwareUpdate() {
        firmwareUpdateHeld = true; firmwareVerificationOnly = true; firmwareLivePaused = true
        stopRing(); transport.stopScan(); transport.disconnect(); state = "Updating firmware"
    }
    func reconnectForFirmwareVerification() {
        firmwareUpdateHeld = false; firmwareVerificationOnly = true
        firmware = nil; firmwareRead = false
        if connected { transport.read(OmiGATT.firmware) }
        resume()
    }
    func finishFirmwareUpdate(allowStorage: Bool = true) {
        firmwareUpdateHeld = false; firmwareVerificationOnly = !allowStorage; firmwareLivePaused = false
        resume(); syncNow()
    }
    /// SCH: recording rules, attached by CaptureRuntime. Catches up on every wake and hears manual Pause and Resume.
    weak var rules: RecordingRuleController?
    /// "Your pendant hasn't synced" reminder, attached by CaptureRuntime: moved 12 hours on from every pendant contact.
    var syncReminder: PendantSyncReminder?
    private var powered = false
    private var discoveryPending = false
    private var intent = false
    private var releasingPendant = false
    private var assembler = FrameAssembler()
    private var heldTimestamp: UInt64?
    /// R131: the paused/kept decision for the held frame, made once when its first notification arrived.
    /// It travels with the frame to emission, the quiet flush and the disconnect flush; nothing re-judges it.
    private var heldPaused: Bool?
    /// Bumped to cancel the pending quiet flush (disconnect, storage failure).
    private var quietGeneration = 0
    /// The single pending quiet flush: its cancel generation and when it is due.
    private var quietArmed: (generation: Int, due: UInt64)?
    private var quietTimerToken = 0
    private var quietNotifications = 0
    private var quietDeadline: UInt64 = 0
    /// The latest notification's arrival and pause decision, used when no held stamp survives.
    private var quietFallback: (timestamp: UInt64, paused: Bool) = (0, false)
    private var connectionGeneration = 0
    /// Consecutive automatic ring-sync failures on this connection. The delay saturates at two minutes.
    private var ringRetryFailures = 0
    /// When the current run of failed storage syncs began; nil once a sync succeeds. Survives reconnects, so a
    /// pendant that keeps dropping cannot hide a sync that never completes.
    private var ringFailingSince: UInt64?
    /// Quiet re-checks in a row for replies that only mean "not now" (busy storage, a moved read pointer).
    private var ringQuietRetries = 0
    /// Legacy firmware ACKs every ADVANCE. The app sends INFO right behind it, so that ACK lands while INFO or
    /// READ is outstanding and must not be read as their reply.
    private var advanceAckOwed = false
    /// A failed sync becomes a warning only after it has kept failing this long. Retries are automatic and the
    /// pendant keeps unsynced audio, so a short run of failures needs nothing from the owner.
    static let ringFailureWarningDelay: UInt64 = 30 * 60 * 1000
    /// On firmware 3.0.21 a stalled storage request can keep the SD worker busy (status 9, no INFO reply)
    /// across reconnects until the pendant restarts. After `storageStuckDelay`, ask for a restart rather than
    /// showing "Syncing audio" while requests are refused.
    private var storageBusySince: UInt64?
    static let storageStuckDelay: UInt64 = 5 * 60 * 1000
    static let storageStuck = "Pendant storage stuck · restart the pendant"
    static let storageStuckWarning = "The pendant's storage stopped responding. Hold its button for 3 seconds to turn it off, then turn it on again. Unsynced audio stays on the pendant."
    private var streamID: UInt64 = 0
    /// Live frames get their own stream id so a pause never reads as packet loss; ring frames keep `streamID`.
    private(set) var liveStreamID: UInt64 = 0
    private var droppedLive = false
    private var available: Set<UUID> = []
    private var firmwareRead = false
    private var audioSubscribed = false
    private var primaryFailures = 0
    private var preAudioConnectionEnds = 0
    private var primaryFailed = false
    private var connectFailures = 0
    /// Once a stop counter trips, capture waits this long, clears the counters and tries again. It doubles up to
    /// ten minutes and starts over on live audio or an explicit resume, so automatic recovery never ends.
    private var recoveryDelay: TimeInterval = 0
    private var recoveryGeneration = 0
    private var recoveryScheduled = false
    private var unavailable = false
    /// The radio could not find the remembered pendant at all, so reconnecting cannot help.
    var unreachable: Bool { unavailable }
    private var storageBlocked = false
    private var ringBlocked = false
    private var storageSubscribed = false
    private var liveFrameTimes: [UInt64] = []
    /// LIVE1: one `live_rate` event per minute of live traffic, so the capture log shows whether notifications
    /// arrive steadily (about 50 a second) or in bursts, and how long the pendant went quiet between them.
    private var rateWindow: (start: UInt64, notifications: Int, frames: Int, paused: Int, last: UInt64, maxGap: UInt64)?
    private var disconnectTime: UInt64?
    private var connectedSince: UInt64 = 0
    private enum RingState { case idle, firmware, info, saving, enabling, confirming, requested(UInt64, UInt32), reading }
    private var ringState: RingState = .idle
    /// RING1: noisy/duplicated notifications must not flood the capture log. Reset when a new INFO starts an attempt.
    private var recordedRingStray = false
    private var custodyFirmware: Bool { RingProtocol.supportsCustody(firmware: firmware) }
    private var custodyRecords: [CustodyCaptureRecord] = []
    private var audioUsesCustody = false
    private var custodyEnabled = false
    private var custodyRingID: UInt64?
    /// The ring INFO being read: its time and write sequence. Once a read has persisted up to that sequence, the phone
    /// holds all pendant audio recorded before that INFO (`settleTail`). Times come from INFOs, never from record counts:
    /// a few records can hold audio from minutes ago (recorded while disconnected, or before the microphone slept).
    private var tailInfo: (time: UInt64, write: UInt64)?
    /// The connection whose reads already set the tail. Until then (and after a failed read) a read's records may be
    /// old, so it holds closes.
    private var tailConnection: Int?
    /// When audio was last confirmed lost (ring overflow, or records stock firmware already freed). The lost-audio
    /// warning stays up for an hour after that, then clears when INFO shows an empty ring. In memory only, like the
    /// warning itself, which a new connection clears.
    private var lossWarnedAt: UInt64?
    /// True from an INFO reply until its READ is sent: no READ of ours is outstanding, so a BEGIN can only be an
    /// earlier process's (stock firmware answers INFO before a pending READ).
    private var infoCheckpointPending = false
    private var custodyPollGeneration = 0
    private var custodyPollScheduled = false
    /// Ring polls run this often on screen and while live audio streams.
    static let ringPollSeconds: TimeInterval = 10
    /// Sync-only mode off screen syncs in batches no further apart than this (and a tenth of what the ring holds).
    static let ringBatchSeconds: TimeInterval = 300
    /// The pendant ring's size in records, from its INFO.
    private var ringCapacity: UInt32?
    /// When the scheduled ring poll is due.
    private var custodyPollDue: UInt64?
    /// PAUSE-BLE: the pause the Bluetooth subscriptions were last brought in line with (custody firmware: live audio off
    /// while paused, one final ring read, then no polling until the pause ends).
    private var pauseApplied = false
    /// Stock firmware keeps no ring audio while linked. Remember proof through the end of a pause, including
    /// across a later disconnect that lets the pendant record the first words after resume.
    private var legacyPauseOnLink: Int64?
    private var legacyPausesWithoutTrailingMargin: Set<Int64> = []
    /// The write sequence of the first INFO taken while paused: once a read persists through it, the phone holds
    /// everything recorded before the pause and the ring is not polled again until the pause ends.
    private var pauseDrainTarget: UInt64?
    private var pauseDrained = false
    /// An explicit Sync Now (the owner, or a firmware update emptying the ring) reads through a drained pause until the
    /// ring is empty. The records it reads were recorded in the pause and are dropped (R96); only the poll stays off.
    private var readThroughPause = false
    /// The open pause and the time of the INFO that set `pauseDrainTarget`; `pauseOverflowClaim` once that drain is done.
    private var pauseDrainSince: (pause: Int64, time: UInt64)?
    /// Every record the pendant writes after the drain was recorded in this pause until it ends, so a ring overflow of
    /// the oldest of them loses nothing kept. Checked against the first surviving record (`overflowCheck`).
    private var pauseOverflowClaim: (pause: Int64, time: UInt64)?
    /// A ring overflow whose report waits for the first record of this read. Its dropped count is not saved until then,
    /// so a read that never reaches the record (a failure, a disconnect, a kill) reports it at the next INFO as before.
    private var overflowCheck: (start: UInt64, dropped: UInt64, records: UInt64)?
    /// #443 H1: a pendant-charging rule's pause drops pendant audio only from stretches this app saw the charging state.
    private var chargingSight: ChargingSight
    /// Hunt 2, routines-rules-5: when the app heard the pendant's battery level, for a pendant-battery rule's pause.
    private var batterySight: ChargingSight
    /// The `next` of the CONFIRM in flight.
    private var confirmingNext: UInt64?
    /// Live audio is off because of a pause (custody firmware), for the capture log.
    private var liveOffForPause = false
    /// Battery saver capture (SyncOnlyCapture): on custody firmware live audio stays off and the ring reads keep
    /// every frame. Live audio returns for holds (voice enrollment), mic checks and fallbacks.
    @Published private(set) var batterySaver: Bool
    private var syncOnly = SyncOnlyCapture()
    /// Battery Saver on firmware without custody (3.0.21): the pendant keeps audio only while disconnected, so off screen
    /// Recap lets go of it once its storage is read. iOS 27.3 rejects delayed reconnects. The next pull comes when
    /// Recap opens or the phone charges (`PendantPullBackground`), not from background refresh.
    /// A non-nil value marks an active rest and stores its start in wall-clock milliseconds across relaunches.
    /// The 12-hour sync reminder still guards a full storage ring.
    private(set) var restingSince: UInt64?
    static let restPreference = "capture.batterySaverRestingSince"
    /// Builds 20261542 and #843 kept a due time here and asked iOS for a delayed reconnect; removed at launch.
    static let retiredRestPreferences = ["capture.batterySaverRestUntil", "capture.batterySaverRestDelay"]
    /// The last storage INFO on this connection found nothing unread. On 3.0.21 a connected pendant writes nothing to its
    /// storage, so this stays true until the link ends or a read starts.
    private var ringUpToDate = false
    /// A rest asked for the disconnect that has not arrived yet. A rest ended in between (Recap opened, setting off)
    /// still lets this disconnect go as a rest, not a drop, and reconnects at once.
    private var restDisconnecting: UInt64?
    /// A firmware update is being prepared (battery check, download, saving stored audio): no rest starts before
    /// the updater takes the link, or locking the phone mid-download would drop it. Self-clearing.
    private var restHeldUntil: UInt64 = 0
    private var restHeldForPauseUntil: UInt64 = 0
    /// A rest began or ended: the app reschedules its background refresh and the charger pull.
    var onRestChanged: (() -> Void)?
    /// What the session last asked the pendant for on the audio characteristic after custody was negotiated;
    /// nil before that, when the firmware read and custody enable own the subscription.
    private var liveRequested: Bool?
    private var syncOnlyTickGeneration = 0
    /// A refused subscribe or unsubscribe is asked again no sooner than this; consecutive refusals of live audio
    /// that is needed end in a reconnect, like a setup failure.
    private var liveRetryAt: UInt64?
    private var liveRequestFailures = 0
    /// Live audio setup finished on this connection: subscribed once, or deliberately left off after custody.
    private var liveSettled = false
    private var parser = RingStreamParser()
    private var readStart: UInt64 = 0
    private var expectedRecords: UInt32 = 0
    private var receivedRecords: UInt32 = 0
    /// Frames rejected from the current stored-audio read because their pendant timestamps fall in a capture pause.
    private var pausedRingFrames = 0
    /// Legacy firmware: records below this sequence are already durably on the phone (the cursor is saved only after
    /// their flush) though the pendant has not freed them, because the link dropped before its read pointer moved past
    /// them. A re-read advances past them without storing duplicate frames.
    private var storedThrough: UInt64?
    private var skippedStoredRecords = 0
    /// Release review R1: stored live audio from Battery Saver's mic-awake fallback, so ring records it already holds
    /// are not stored a second time (`LiveCoverage`). This connection only.
    private var liveCoverage = LiveCoverage()
    /// This connection's clock write: the phone's `wallOffset` it was written with, and, once the pendant acknowledged
    /// it, when (`continuousTime`, so sleep counts toward pendant clock drift). Ring stamps compare with live arrival times only while both still hold.
    /// `sentAt` is when the written time was read: a slow acknowledgement means the pendant clock may trail by that much.
    private var pendantClockWrite: (offset: Int64, sentAt: UInt64, confirmedAt: UInt64?)?
    /// The pendant's write sequence in the first INFO after the clock write was acknowledged: records from here on were
    /// stamped by that clock. Earlier records keep whatever clock they had and are never skipped.
    private var firstRecordAfterClock: UInt64?
    /// A stamp is compared with live arrival times only this soon after the clock write (pendant clock drift).
    private static let clockTrustMilliseconds: UInt64 = 2 * 3_600_000
    /// A wall clock this far off the clock written to the pendant (a phone clock step) breaks the comparison.
    private static let clockStepMilliseconds: Int64 = 250
    /// Frames of ring records in the current read skipped because stored live audio already holds them.
    private var liveCoveredFrames = 0
    /// At most two reads' worth (an unconfirmed read and the one that dropped): a cursor further ahead belongs to a ring
    /// the pendant has since cleared, whose sequence numbers name other audio.
    static let maxStoredReplayRecords: UInt64 = 256
    /// Stock firmware frees a record once Bluetooth delivers it, so this phone can lose at most what was in flight: one
    /// READ (128 records) dropped by a relaunch plus the one that broke off.
    /// A larger gap suggests another reader. The counters cannot identify it.
    static let otherReaderRecords: UInt64 = 256
    static let otherReaderMarker = "another device may have read from the pendant"

    static func suggestsOtherReader(_ detail: String) -> Bool {
        // A warning saved by the previous version may still be on screen.
        detail.hasSuffix(otherReaderMarker) || detail.hasSuffix("another device read them from the pendant")
    }

    private static func overflowWarning(_ detail: String, gap: String?) -> String {
        guard let gap, suggestsOtherReader(gap) else { return detail }
        return detail + "; " + otherReaderMarker
    }
    private var nextRecord: UInt64 = 0
    private var retryGeneration = 0
    private var retryWaiting = false
    private static let ringTimeoutMilliseconds: UInt64 = 15_000
    private var timeoutGeneration = 0
    private var ringTimeoutToken = 0
    private var ringTimeoutDeadline: UInt64 = 0
    private var ringTimeoutArmed: (generation: Int, connection: Int, due: UInt64)?
    private var ringReadGeneration = 0
    private var unexpectedStopped = false
    private var unexpectedStopOwed = false
    private var pendingRecords = 0
    private var ringClock: UInt64?
    private var dayKey = ""
    /// `dayKey`'s day in wall-clock milliseconds and the calendar that drew it, so a frame costs no calendar work
    /// until the clock leaves the day or the calendar or time zone changes.
    private var dayRange: Range<UInt64> = 0..<0
    private var dayCalendar: Calendar?
    private var metricsScheduled = false
    /// `framesToday` is display-only (Capture diagnostics), so it reaches UserDefaults at most once a minute, and on
    /// disconnect, background, terminate and a day change: a whole-plist rewrite every second was needless disk writing.
    private static let framesSaveMilliseconds: UInt64 = 60_000
    private var framesSavedAt: UInt64?
    private var framesUnsaved = false
    private var lifecycle: [NSObjectProtocol] = []

    init(transport: CaptureTransport, persistence: CapturePersistence, scheduler: CaptureScheduler,
         preferences: UserDefaults = .standard, settings: AccountSettings = .standard, appState: @escaping () -> String = { "unknown" },
         pauses: CapturePauseStore? = nil, micWriteQueue: DispatchQueue? = nil, ringDatabaseQueue: DispatchQueue? = nil) {
        pendantLight = PendantLight.preferred(preferences)
        let batterySaver = preferences.bool(forKey: SyncOnlyCapture.preference)
        self.batterySaver = batterySaver
        mic = MicMonitor(persistence: persistence, scheduler: scheduler, preferences: preferences, transport: transport, writeQueue: micWriteQueue)
        self.transport = transport; self.persistence = persistence; self.scheduler = scheduler
        self.ringDatabaseQueue = ringDatabaseQueue
        self.preferences = preferences; self.settings = settings; self.appState = appState; self.pauses = pauses
        chargingSight = ChargingSight(preferences: preferences)
        batterySight = ChargingSight(preferences: preferences, pausesKey: ChargingSight.batteryPausesKey, spansKey: ChargingSight.batterySpansKey)
        device = preferences.string(forKey: "capture.device").flatMap(UUID.init(uuidString:))
        if let device {
            restoreLowBatteryHaptics(for: device)
            disconnectTime = preferences.object(forKey: Self.disconnectPreferenceKey(device)).map { _ in
                UInt64(max(0, preferences.double(forKey: Self.disconnectPreferenceKey(device))))
            }
        }
        intent = preferences.bool(forKey: "capture.intent")
        refreshDay()
        transport.onEvent = { [weak self] event in
            // CPU per step (cloud-only audit): all of Recap's own handling of Bluetooth events, pendant_live and pendant_pull included.
            let heatCost = HeatActivity.begin(); defer { HeatActivity.end("ble_event", heatCost) }
            self?.receive(event)
        }
        syncOnly.enabled = batterySaver
        restingSince = batterySaver && preferences.object(forKey: Self.restPreference) != nil
            ? UInt64(max(0, preferences.double(forKey: Self.restPreference))) : nil
        // Launch starts capture before processing. Reconcile a rest saved before the disconnect callback
        // or on an earlier build. The write never replaces an existing rest's deadline.
        if intent, let restingSince { try? persistence.updatePendantTail(.beganRest(at: restingSince)) }
        for key in Self.retiredRestPreferences { preferences.removeObject(forKey: key) }
        lifecycle = [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in self?.leavingForeground() }
        }
    }
    /// A suspended app's store timer does not fire, so synchronize the open live file now: otherwise up to one
    /// sync interval of written audio could sit unsynchronized through the suspension (lost only on power loss).
    /// Only the store is synchronized; a held partial notification stays held, as while streaming.
    private func leavingForeground() {
        saveFramesToday()
        do { try persistence.flushLive() } catch { liveStorageFailure(error) }
        // Caps that tripped on screen left no parked request: off screen nothing would wake Recap (`parkConnect`).
        parkConnect()
        restIfDue()
    }
    deinit {
        persistence.cancelPendingButtonActions()
        lifecycle.forEach { NotificationCenter.default.removeObserver($0) }
    }
    var fps: Int {
        let now = scheduler.now
        return liveFrameTimes.lazy.filter { now >= $0 && now - $0 < 1_000 }.count
    }
    /// Ask changes local capture state only. In particular this does not refresh the pendant light or acknowledge a
    /// button. Like every pause and resume path, it brings the Bluetooth subscriptions in line with the pause
    /// (`applyCapturePolicy`, PAUSE-BLE), on the main queue, where all capture state lives.
    func askCaptureActions(database: RecapDatabase) -> AskCaptureActions {
        AskCaptureActions(database: database, pauses: pauses, canPause: { [weak self] in self?.connected == true }, didChangePause: { [weak self] in
            guard let self else { return }
            self.pauseOutcome = nil; self.pauseRevision += 1
            self.rules?.manualAction(at: self.scheduler.now)
            if Thread.isMainThread { self.applyCapturePolicy() } else { DispatchQueue.main.async { [weak self] in self?.applyCapturePolicy() } }
        }, now: { [weak self] in self?.scheduler.now ?? 0 })
    }
    var pauseAvailable: Bool { pauses != nil }
    var pauseLength: CapturePauseLength { CapturePauseLength.preferred(in: settings) }
    /// Nil when pause is unavailable. A pure function of the time passed in: no capture timer flips it.
    /// `observe: false` reads without raising the high-water mark, so a caller that runs often, in the
    /// background too (the Lock Screen card), never writes the database on the main thread.
    /// `fromView: true` is for reads made while a screen draws: the mark rises in memory at once and is written
    /// without the main thread waiting for the database writer.
    func pauseStatus(at time: UInt64, observe: Bool = true, fromView: Bool = false) -> CapturePauseStatus? {
        guard let pauses else { return nil }
        // R131: a status read that finds the pause in force raises its high-water mark (at the real clock).
        // Not while a rule edge the app slept through is still unreplayed: the mark would cover audio recorded after a
        // Don't Record window ended, and the sync would drop it. The next pendant event or `becameActive` replays it.
        if observe, !(rules?.isDue(scheduler.now) ?? false) { pauses.observe(now: scheduler.now, waitForWriter: !fromView) }
        return pauses.status(at: time)
    }
    /// R93, R96: starts a pause at the tap. Refused while not connected; a no-op while one is open.
    @discardableResult
    func pause(source: CapturePauseSource, length: CapturePauseLength? = nil) -> Bool {
        let length = length ?? pauseLength
        return startPause(source: source, note: "length \(length.rawValue)") { now in length.milliseconds.map { now + $0 } }
    }
    /// PAUSE1: a pause until a wall-clock time (milliseconds), or until resumed when nil. A time already past is refused.
    @discardableResult
    func pause(source: CapturePauseSource, until deadline: UInt64?) -> Bool {
        startPause(source: source, note: "until") { _ in deadline }
    }
    private func startPause(source: CapturePauseSource, note: String, deadline: (UInt64) -> UInt64?) -> Bool {
        guard let pauses else { pauseOutcome = CapturePauseOutcome(text: "Pause unavailable", whilePaused: false); return false }
        let now = scheduler.now
        rules?.check(now)
        guard pauses.openPause(at: now) == nil else { return false }
        // During a Battery Saver rest the pendant is recording to its storage: the pause is kept and connects at once
        // (`applyCapturePolicy`), and audio it stored inside the pause is discarded when it syncs, as for rule pauses.
        guard connected || restingSince != nil else { pauseOutcome = CapturePauseOutcome(text: "Pendant not connected", whilePaused: false); return false }
        let end = deadline(now)
        do {
            // Commit first: if the insert fails the state stays Recording and frames are kept.
            guard let interval = try pauses.pause(until: end, source: source, now: now) else { return false }
            pauseOutcome = nil; pauseRevision += 1; rules?.manualAction(at: now); refreshPendantLight()
            if !suppressPauseHaptic { playHaptic([2], enabledKey: "pendant.haptic.pauseResume") }
            log("capture_paused", "start \(interval.start) end \(interval.deadline.map(String.init) ?? "none") \(note)")
            applyCapturePolicy()
            return true
        } catch {
            pauseOutcome = CapturePauseOutcome(text: "Pause failed · still recording: \(error)", whilePaused: false); log("capture_error", "Pause not saved: \(error)")
            return false
        }
    }
    /// PAUSE1: replaces the open pause's end time (nil: until resumed) on the same persisted row. Allowed connected
    /// or not, like Resume. Writes nothing when no pause is open or the new time is already past.
    @discardableResult
    func changePauseEnd(to deadline: UInt64?) -> Bool {
        guard let pauses else { pauseOutcome = CapturePauseOutcome(text: "Pause unavailable", whilePaused: false); return false }
        let now = scheduler.now
        rules?.check(now)
        do {
            guard let interval = try pauses.changeDeadline(to: deadline, now: now) else { return false }
            pauseOutcome = nil; pauseRevision += 1; rules?.manualAction(at: now); refreshPendantLight()
            log("capture_pause_changed", "start \(interval.start) end \(interval.deadline.map(String.init) ?? "none")")
            applyCapturePolicy()
            return true
        } catch {
            pauseOutcome = CapturePauseOutcome(text: "Change failed · still paused: \(error)", whilePaused: true)
            log("capture_error", "Pause end not saved: \(error)")
            return false
        }
    }
    /// Always allowed, connected or not. Writes nothing when no pause is open.
    @discardableResult
    func resume(source: CapturePauseSource) -> Bool {
        guard let pauses else { pauseOutcome = CapturePauseOutcome(text: "Pause unavailable", whilePaused: false); return false }
        do {
            // Commit first: if the update fails the state stays Paused and frames keep dropping.
            rules?.check(scheduler.now)
            guard let interval = try pauses.resume(now: scheduler.now) else { return false }
            pauseOutcome = nil; pauseRevision += 1; rules?.manualAction(at: scheduler.now); refreshPendantLight()
            if !suppressPauseHaptic { playHaptic([1, 1], enabledKey: "pendant.haptic.pauseResume") }
            log("capture_resumed", "start \(interval.start) resumed \(interval.resumedAt ?? interval.start)")
            applyCapturePolicy()
            return true
        } catch {
            pauseOutcome = CapturePauseOutcome(text: "Resume failed · still paused: \(error)", whilePaused: true); log("capture_error", "Resume not saved: \(error)")
            return false
        }
    }
    private var nextButtonAction = 0
    private var nextButtonFeedback = 0
    private var completedButtonActions: [Int: () -> Void] = [:]

    private func performButtonAction(_ action: PendantButtonAction, at time: UInt64, event: Int32) {
        guard connected else { return }
        let sequence = nextButtonAction
        nextButtonAction += 1
        let connection = connectionGeneration
        let finish: (Result<Bool, Error>) -> Void = { [weak self] result in
            guard let self else { return }
            self.completedButtonActions[sequence] = { [weak self] in
                self?.finishButtonAction(action, at: time, event: event, connection: connection, result: result)
            }
            while let completed = self.completedButtonActions.removeValue(forKey: self.nextButtonFeedback) {
                self.nextButtonFeedback += 1
                completed()
            }
        }
        switch action {
        case .bookmark:
            persistence.enqueuePendantBookmark(at: time) { finish($0.map { true }) }
        case .pauseResume:
            rules?.check(scheduler.now)
            suppressPauseHaptic = true
            let succeeded = pauses?.openPause(at: scheduler.now) != nil ? resume(source: .control) : pause(source: .control)
            suppressPauseHaptic = false
            finish(.success(succeeded))
        case .newConversation:
            persistence.enqueueNewConversation(at: time) { finish($0.map { true }) }
        case .nothing:
            finish(.success(true))
        }
    }

    private func finishButtonAction(_ action: PendantButtonAction, at time: UInt64, event: Int32, connection: Int,
                                    result: Result<Bool, Error>) {
        switch result {
        case .success(let succeeded):
            if succeeded, action == .bookmark { log("bookmark", "Pendant button") }
            log("pendant_button", "event \(event) action \(action.rawValue) at \(time) \(succeeded ? "ok" : "failed")")
            if succeeded, connected, connectionGeneration == connection {
                playHaptic(event == 2 ? [1, 1] : [1], enabledKey: "pendant.haptic.button", defaultOn: true)
            }
        case .failure(let error):
            if error is CancellationError { return }
            if action == .newConversation { warning = "Couldn’t start a new conversation yet" }
            log("capture_error", "Pendant button \(action.rawValue) failed: \(error)")
            log("pendant_button", "event \(event) action \(action.rawValue) at \(time) failed")
        }
    }

    private func recoverButtonActions() {
        persistence.recoverNewConversations { [weak self] error in
            self?.warning = "Couldn’t start a new conversation yet"
            self?.log("capture_error", "Pending conversation boundary failed: \(error)")
        }
    }
    /// The sheet clears an old message when it appears.
    func clearPauseOutcome() { if pauseOutcome != nil { pauseOutcome = nil } }
    func previewHaptic(_ bytes: [UInt8]) { playHaptic(bytes) }
    @discardableResult
    private func playHaptic(_ bytes: [UInt8], enabledKey: String? = nil, defaultOn: Bool = false) -> Bool {
        if let enabledKey {
            let stored = settings.object(forKey: enabledKey)
            guard (stored as? NSNumber)?.boolValue ?? defaultOn else { return false }
        }
        guard pendantHapticAvailable, !bytes.isEmpty else { return false }
        hapticQueue.append(bytes)
        if hapticPlaying == nil { startNextHaptic() }
        return true
    }
    private func startNextHaptic() {
        guard hapticPlaying == nil, pendantHapticAvailable, !hapticQueue.isEmpty else { return }
        let bytes = hapticQueue.removeFirst()
        hapticPlaying = (bytes, 0)
        writeHaptic(bytes, 0, hapticGeneration)
    }
    private func writeHaptic(_ bytes: [UInt8], _ index: Int, _ generation: Int) {
        guard generation == hapticGeneration else { return }
        guard pendantHapticAvailable, index < bytes.count else {
            hapticPlaying = nil
            hapticQueue.removeAll()
            return
        }
        transport.write(Data([bytes[index]]), to: OmiGATT.haptic)
        if index + 1 < bytes.count {
            scheduler.after(0.2) { [weak self] in self?.writeHaptic(bytes, index + 1, generation) }
        } else {
            hapticPlaying = nil
            startNextHaptic()
        }
    }
    /// The live drop: the frame's stamp inside a pause, or the clock stepped back behind an open pause's start.
    private func dropsLive(stampedAt timestamp: UInt64) -> Bool {
        if !intent { return true }
        guard let pauses else { return false }
        return pauses.intervals.contains { $0.dropsLive(at: timestamp) && chargingSightAllows($0, from: timestamp, through: timestamp) }
            || pauses.pausedNow(scheduler.now)
    }
    /// R96 for one ring record, with the same exception for a pause a pendant-charging rule may hold.
    private func ringDrops(stampedAt time: UInt64) -> Bool {
        guard pauses?.intervals.contains(where: {
            $0.dropsRingRecord(stampedAt: time, includeTrailingMargin: !legacyPausesWithoutTrailingMargin.contains($0.id))
                && chargingSightAllows($0, from: time, through: time)
        }) == true else { return false }
        return !stampMayBeStale(time)
    }
    /// Omi 3.0.21 `rtc.c`: a pendant that restarts (a crash, or off longer than its IMU timestamp covers) restores its
    /// clock from the last time sync, so until the next sync it stamps stored audio early by however long that sync was
    /// before the restart. Away from the phone that can be hours, and early stamps can land in a Don't Record window.
    /// At connect, before the sync, the pendant's own clock is read.
    /// If it lags this phone's, a stamp from the restored clock lies between the sync it restored (S) and that reading;
    /// no rule drops a record stamped there. Stamps before S, or after the reading, are proof as before. Audio really
    /// recorded inside that span before the restart can't be told apart from early-stamped audio, so it is kept too.
    private func stampMayBeStale(_ time: UInt64) -> Bool {
        guard let device, let spans = preferences.object(forKey: Self.staleClockPreferenceKey(device)) as? [[Double]] else { return false }
        let stamp = Double(time)
        return spans.contains { $0.count == 2 && $0[0] <= stamp && stamp <= $0[1] }
    }
    private static func staleClockPreferenceKey(_ id: UUID) -> String { "capture.staleClockThrough.\(id)" }
    /// When this phone last set the pendant's clock: the value a restarted pendant restores.
    private static func timeSyncPreferenceKey(_ id: UUID) -> String { "capture.timeSyncAt.\(id)" }
    /// Further behind than this, the pendant's clock was restored at a restart rather than drifting.
    static let staleClockMilliseconds: UInt64 = 120_000
    /// A clock write acknowledged later than this is not trusted for comparing ring stamps with live audio.
    static let clockWriteTrustMilliseconds: UInt64 = 1_000
    /// The time sync before this connection's, read before it is replaced (nil: none known).
    private var priorTimeSync: Double?
    private func writeTimeSync() {
        guard let device else { return }
        let key = Self.timeSyncPreferenceKey(device)
        priorTimeSync = preferences.object(forKey: key) as? Double
        transport.write(OmiValues.timeSync(epochSeconds: UInt32(clamping: scheduler.now / 1000)), to: OmiGATT.timeWrite)
        pendantClockWrite = (wallOffset, scheduler.continuousTime, nil); firstRecordAfterClock = nil
        // Whole seconds, as the pendant keeps it.
        preferences.set(Double(scheduler.now / 1000 * 1000), forKey: key)
    }
    /// Wall time minus a clock that counts through sleep: it moves only when the phone's wall clock is stepped.
    private var wallOffset: Int64 { Int64(clamping: scheduler.now) - Int64(clamping: scheduler.continuousTime) }
    /// Release review R1: true while a ring record stamped by this connection's clock can be compared with live
    /// arrival times: the pendant acknowledged the clock write, not long ago, and the phone's clock has not stepped since.
    private var ringStampsMatchLive: Bool {
        guard let write = pendantClockWrite, let confirmed = write.confirmedAt, firstRecordAfterClock != nil else { return false }
        // Release review #1062 B1: a clock write acknowledged slowly may have set the pendant further behind than
        // `LiveCoverage.trailingMargin` allows for, so its stamps prove nothing and every ring record is kept.
        guard confirmed >= write.sentAt, confirmed - write.sentAt <= Self.clockWriteTrustMilliseconds else { return false }
        return scheduler.continuousTime < confirmed + Self.clockTrustMilliseconds && abs(wallOffset - write.offset) <= Self.clockStepMilliseconds
    }
    /// The pendant's storage is read to its end: every record a stale clock stamped is in, and newer ones come from a
    /// synced clock, so the exception ends (a phone clock correction mistaken for a restart reaches no further).
    private func clearStaleClockSpans() {
        guard let device else { return }
        let key = Self.staleClockPreferenceKey(device)
        guard preferences.object(forKey: key) != nil else { return }
        preferences.removeObject(forKey: key)
    }
    /// The pendant's clock as read at connect, before this connection's time sync.
    private func noteDeviceClock(_ data: Data) {
        // Not four bytes: no reading. Zero: the clock was never set, and 3.0.21 stores nothing then.
        guard let device, let seconds = try? OmiValues.deviceTime(data), seconds > 0 else { return }
        let pendant = UInt64(seconds) * 1000, now = scheduler.now
        guard now > pendant + Self.staleClockMilliseconds else { return }
        // Without a known earlier sync, every stamp up to the reading is in doubt. A second's margin for rounding.
        let from = max(0, (priorTimeSync ?? 0) - 1000), through = Double(pendant)
        guard from < through else { return }
        let key = Self.staleClockPreferenceKey(device)
        // Kept across relaunches (a pull that outlives this connection still reads these records); the last four spans.
        let spans = (preferences.object(forKey: key) as? [[Double]] ?? []) + [[from, through]]
        preferences.set(Array(spans.suffix(4)), forKey: key)
        log("pendant_clock_stale", "Pendant clock \((now - pendant) / 1000) s behind (restarted since its last time sync); "
            + "stored audio stamped \(UInt64(from)) to \(pendant) is kept whatever a rule says")
    }
    /// #443 H1: a pause a pendant-charging rule may hold drops only what was recorded while this app saw the charging
    /// state. Out of reach or not running, the pendant may have left its charger unseen; that audio is kept.
    /// The same holds for a pause a pendant-battery rule takes part in, against the battery sight.
    private func chargingSightAllows(_ pause: CapturePauseInterval, from: UInt64, through: UInt64) -> Bool {
        (!chargingSight.holds(pause.id) || chargingSight.saw(from: from, through: through))
            && (!batterySight.holds(pause.id) || batterySight.saw(from: from, through: through))
    }
    func start() {
        let key = "capture.restorationIdentifier"
        let identifier = preferences.string(forKey: key) ?? "recap.capture.\(UUID().uuidString)"
        preferences.set(identifier, forKey: key)
        transport.start(restorationIdentifier: identifier)
        recoverButtonActions()
    }
    func select(_ identifier: UUID) {
        guard !connected && !connectOutstanding else { return }
        if device != identifier {
            restoreLowBatteryHaptics(for: identifier)
            legacyPausesWithoutTrailingMargin.removeAll()
        }
        device = identifier; intent = true
        disconnectTime = preferences.object(forKey: Self.disconnectPreferenceKey(identifier)).map { _ in
            UInt64(max(0, preferences.double(forKey: Self.disconnectPreferenceKey(identifier))))
        }
        preferences.set(identifier.uuidString, forKey: "capture.device"); preferences.set(true, forKey: "capture.intent")
        resume()
    }
    /// Foreground, Bluetooth power-on and Pair are explicit recovery opportunities.
    func resume() {
        primaryFailures = 0; preAudioConnectionEnds = 0; connectFailures = 0; unavailable = false
        recoveryGeneration += 1; recoveryScheduled = false; recoveryDelay = 0
        if storageBlocked && !(connected && legacyLiveLink && pauseInForce) {
            do { try persistence.prepareLive(); storageBlocked = false }
            catch { fail("Phone storage unavailable · pendant keeps audio: \(error)") }
        }
        parkConnect()
    }
    /// The app came to the foreground: the recovery chance in `resume()`, plus a fresh battery level while connected.
    func becameActive() {
        defer { recoverButtonActions() }
        // Rule boundaries the app slept through land first, at their own times, as in `receive`.
        rules?.check(scheduler.now)
        // R131: then raise the open pause's high-water mark, as `receive` does, so a status read that skipped it stays covered.
        pauses?.observe(now: scheduler.now, waitForWriter: false)
        // Battery Saver: opening Recap always pulls the pendant now and streams while on screen.
        endRest("Recap opened; connecting to pull pendant storage")
        resume(); readBattery("foreground")
        // Back on screen: sync now and return to the on-screen poll cadence (sync-only batches only off screen).
        if custodyEnabled, !(pauseDrained && pauseInForce) {
            custodyPollGeneration += 1; custodyPollScheduled = false; syncNowAutomatically()
        }
        applyCapturePolicy()
    }
    /// Pair on a remembered pendant that is not connected: clear the stop counters and ask the radio again.
    func reconnect() {
        guard device != nil, !connected else { return }
        intent = true; preferences.set(true, forKey: "capture.intent")
        pairRetryPending = true; connectOutstanding = false
        resume()
    }
    func forget() {
        persistence.cancelPendingButtonActions()
        pairRetryPending = false
        restingSince = nil; saveRest()
        intent = false; preferences.set(false, forKey: "capture.intent"); preferences.removeObject(forKey: "capture.device")
        syncReminder?.cancel()
        lightCaptureActive = false
        if connected, pendantLightCharacteristicAvailable == true {
            state = "Restoring pendant light"
            // The pendant keeps this value in flash: hand it back at Normal even when Off is chosen.
            releasingPendant = true
            prepareForFirmwareUpdate { [weak self] restored in
                guard let self else { return }
                if !restored { self.log("capture_error", "Pendant light could not be confirmed before forgetting pendant") }
                self.firmwareUpdating = false; self.finishForget()
            }
        } else { finishForget() }
    }
    private func finishForget() {
        releasingPendant = false
        stopRing()
        // A transient link loss is not evidence that the pendant left its charger, but Forget is an explicit end
        // to this device relationship. Drop its connection-scoped observation without manufacturing an Off Charger
        // edge, so pairing the same still-docked pendant treats its next report as an initial value and pauses again.
        rules?.forgetSignal(.pendantCharging)
        try? persistence.updatePendantTail(.forgotPendant)
        resetConnection()
        transport.stopScan(); transport.disconnect();
        if let device { preferences.removeObject(forKey: lowBatteryHapticKey(device)) }
        device = nil; connectOutstanding = false
        lowBatteryHaptics.removeAll()
        state = "Ready to pair"; battery = nil; batteryUpdatedAt = nil; firmware = nil; codec = nil; storageStatus = "Waiting for pendant"
        // Audio, bookmarks and per-device durable cursors survive Forget/re-pair.
        log("forgotten", "Capture intent removed; stored audio and sync progress retained")
        // Forget clears an open pause but keeps the row: its ring records stay discarded after a re-pair.
        // Forget is the owner's choice, so it completes even when this write fails; the pause then stays open.
        if let pauses, pauses.openPause(at: scheduler.now) != nil {
            do {
                if let interval = try pauses.resume(now: scheduler.now) {
                    pauseRevision += 1; log("capture_resumed", "start \(interval.start) resumed \(interval.resumedAt ?? interval.start) by forget")
                }
            } catch { warning = "Pause could not be ended · still paused: \(error)"; pauseRevision += 1 }
        }
    }
    func pairingFailed(_ error: Error) { if let text = PairingMessage.text(for: error) { fail(text) } }
    func syncNow() {
        ringRetryFailures = 0
        // Through a drained pause too: a firmware update waits for the ring to be empty (`firmwareEmptyRevision`).
        if connected { readThroughPause = true }
        syncNowAutomatically()
    }
    private func syncNowAutomatically() {
        guard !firmwareUpdateHeld, !firmwareVerificationOnly, connected, storageSubscribed, !retryWaiting else { return }
        guard case .idle = ringState else { return }
        // PAUSE-BLE: the final read of the pause is done; the ring is read again when the pause ends or on Sync Now.
        if pauseDrained && pauseInForce && !readThroughPause { storageStatus = "Paused · syncs when recording resumes"; return }
        retryGeneration += 1
        guard firmwareRead else {
            storageStatus = "Waiting for firmware revision"; ringState = .firmware
            armRingTimeout(); transport.read(OmiGATT.firmware); return
        }
        if let firmware {
            guard OmiValues.supportsRing(firmware: firmware) else { storageStatus = "Requires firmware 3.0.20 or later"; return }
        } else if available.contains(OmiGATT.firmware) {
            storageStatus = "Firmware unreadable · ring sync unavailable"; return
        }
        // FakeOmi and other devices without Device Information still expose a valid ring service.
        recordedRingStray = false
        // While the pendant has answered "busy" past `storageStuckDelay`, asking again keeps the restart status up.
        ringState = .info; storageStatus = storageStuckNow ? Self.storageStuck : "Checking pendant storage"
        syncOnly.infoRequested(at: scheduler.now)
        armRingTimeout(); transport.write(RingProtocol.info(), to: OmiGATT.storageControl)
    }
    private func parkConnect() {
        func skip(_ reason: String) { log("connect_skipped", reason, reportFailure: false) }
        guard !firmwareUpdateHeld else { return skip("firmware_update_held") }
        guard intent else { return skip("no_capture_intent") }
        guard powered else { return skip("bluetooth_off") }
        guard let device else { return skip("no_saved_pendant") }
        guard !connected else { return skip("already_connected") }
        guard !connectOutstanding else { return skip("request_already_pending") }
        guard !storageBlocked else { return skip("storage_blocked") }
        guard !unavailable else { return skip("pendant_unavailable") }
        if restingSince != nil {
            // A rest (Bluetooth returning, a relaunch) asks for nothing: the pendant records to its storage until
            // Recap opens or the phone charges (`endRest`).
            state = "Battery Saver · pendant recording to its storage"
            return skip("battery_saver_rest")
        }
        if primaryFailures >= 3 || preAudioConnectionEnds >= 10 || connectFailures >= 5 {
            scheduleRecovery()
            // Off screen iOS suspends Recap, so the recovery timer does not run, and with no pending connection
            // nothing wakes it: the pendant keeps recording into its ring until the owner opens Recap, and a full ring
            // overwrites its oldest audio. Link failures (the edge of range) therefore keep one parked request off
            // screen; CoreBluetooth paces it by the radio, and the pendant's return wakes Recap to sync. Setup failures
            // with the pendant in reach stay stopped: reconnecting cannot fix them.
            guard primaryFailures < 3 else { return skip("setup_failure_cap") }
            guard appState() == "background" else { return skip("link_failure_cap_on_screen") }
        }
        connectOutstanding = true; state = "Waiting for Omi"
        log("connect_request", "Requested connection from iOS", reportFailure: false)
        transport.connect(device)
    }
    /// The stop counters end a burst of failures, not recovery: the app may stay in the background with no resume().
    private func scheduleRecovery() {
        guard !recoveryScheduled else { return }
        recoveryScheduled = true
        recoveryDelay = min(max(recoveryDelay * 2, 30), 600)
        recoveryGeneration += 1; let token = recoveryGeneration
        log("capture_recovery", "Retrying connection in \(Int(recoveryDelay)) seconds")
        scheduler.after(recoveryDelay) { [weak self] in
            guard let self, token == self.recoveryGeneration else { return }
            let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_recovery", cost, scheduleFlush: false) }
            self.recoveryScheduled = false
            self.primaryFailures = 0; self.preAudioConnectionEnds = 0; self.connectFailures = 0
            self.parkConnect()
        }
    }
    func receive(_ event: CaptureTransportEvent) {
        chargingSight.seen(at: scheduler.now); batterySight.seen(at: scheduler.now)
        // Diagnostics only: logged as is, and nothing about the connection changes until the `disconnected` after it.
        if case .signal(let detail) = event { log("link_signal", detail); return }
        // SCH: rule boundaries the app slept through land first, at their own times, before the mark below moves.
        rules?.check(scheduler.now)
        // R131: any wake while a pause is in force raises its high-water mark. In memory; written at most once a second.
        pauses?.observe(now: scheduler.now, waitForWriter: false)
        defer {
            micEvent(event); lightEvent(event); muteEvent(event)
            if case .written(let id) = event, id == OmiGATT.timeWrite, connected, pendantClockWrite?.confirmedAt == nil {
                pendantClockWrite?.confirmedAt = scheduler.continuousTime
            }
            // Any pendant event re-checks the pause and battery saver, except live audio at 50 a second.
            var liveAudio = false
            if case .value(let id, _) = event { liveAudio = id == OmiGATT.audioData }
            if !liveAudio { applyCapturePolicy(); evaluateSyncOnly() }
            // Any contact with the pendant, live audio included (a date compare; the request moves at most every 15 min).
            if connected && intent { syncReminder?.heard(at: Date(timeIntervalSince1970: Double(scheduler.now) / 1000)) }
        }
        switch event {
        case .written, .signal: break
        case .power(let on):
            let becamePowered = on && !powered
            powered = on
            if on {
                deliverOwedUnexpectedStop()
                if becamePowered { resume() }
                if connected, discoveryPending {
                    discoveryPending = false
                    transport.discoverPrimary()
                } else { parkConnect() }
            }
            else {
                if connected { log("disconnected", "Bluetooth unavailable"); rememberDisconnect() }
                resetConnection(); connectOutstanding = false; state = "Bluetooth unavailable"
            }
        case .restored(let id, let isConnected, let isConnecting):
            guard !firmwareUpdateHeld, intent, id == device else { transport.disconnect(); return }
            log("restored", isConnected ? "Connected peripheral restored" : "Pending connection restored")
            if isConnected { didConnect(id) }
            else { connectOutstanding = isConnecting; state = "Waiting for Omi"; parkConnect() }
        case .connected(let id): didConnect(id)
        case .disconnected(let detail, let requested):
            let restStart = restDisconnecting ?? restingSince; restDisconnecting = nil
            if requested, let restStart, intent {
                // Battery Saver rest: not a drop. Nothing is lost (the pendant records to its storage), so no gap,
                // no failure count and no Pendant Connection edge; conversations wait for the next pull to close.
                // A rest already ended before this arrived reconnects at once (`parkConnect` with no rest).
                log("disconnected", restingSince != nil ? "Battery Saver rest" : "Battery Saver rest ended before the link closed; reconnecting")
                // A rest tail lets a conversation that ended before disconnect close while the interrupted one waits
                // for the next pull. Save when the rest was requested, even if the disconnect callback arrives later.
                if pauseStatus(at: scheduler.now)?.isPaused != true { try? persistence.updatePendantTail(.beganRest(at: restStart)) }
                resetConnection(reportLinkLoss: false); connectOutstanding = false
                parkConnect(); return
            }
            if primaryFailed && requested {
                primaryFailures += 1
                if primaryFailures >= 3 { fail("Capture stopped after 3 setup failures: \(detail)") }
            }
            // Count actual pre-subscription link ends even without a preceding
            // GATT error; pending requests and subscribed range drops do not count.
            if connected && !captureReady && !requested {
                preAudioConnectionEnds += 1
                if preAudioConnectionEnds >= 10 { fail("Capture stopped after 10 pre-audio connection drops: \(detail)") }
            }
            log("disconnected", detail); rememberDisconnect()
            if intent && !requested && pauseStatus(at: scheduler.now)?.isPaused != true {
                try? persistence.updatePendantTail(.dropped(at: scheduler.now))
            }
            resetConnection(); connectOutstanding = false; state = intent ? "Waiting for Omi" : "Ready to pair"
            parkConnect() // Exactly one parked request after an actual drop.
        case .failed(let detail):
            restDisconnecting = nil
            log("connect_failed", detail); resetConnection(); connectOutstanding = false
            connectFailures += 1
            state = connectFailures >= 5 ? "Connection stopped after 5 failures" : "Connection failed"
            warning = detail; parkConnect()
        case .unavailable(let detail):
            resetConnection(); connectOutstanding = false; unavailable = true
            state = "Paired pendant unavailable"; fail(detail)
        case .restoredCharacteristics(let chars):
            guard connected else { return }
            // Cached GATT objects make STOP deliverable; normal discovery still
            // owns setup so the audio subscribe request always goes first.
            available.formUnion(chars)
            if chars.contains(OmiGATT.ledDimRatio) { pendantLightCharacteristicAvailable = true }
            deliverOwedUnexpectedStop()
        case .characteristics(let chars, let primary):
            available.formUnion(chars)
            if connected && !primary { pendantLightCharacteristicAvailable = available.contains(OmiGATT.ledDimRatio) }
            deliverOwedUnexpectedStop()
            guard !firmwareUpdateHeld, connected, powered, !primaryFailed else { return }
            if primary {
                guard chars.contains(OmiGATT.audioData) else { primaryFailure("Pendant has no audio characteristic"); return }
                // Read the version before subscribing: custody firmware must first enable
                // connected storage. Until then the unsubscribed pendant records offline.
                if !chars.contains(OmiGATT.firmware) { transport.subscribe(OmiGATT.audioData) }
                // Read before the sync below replaces it: a lagging clock means stored audio has early stamps.
                if chars.contains(OmiGATT.timeRead) { transport.read(OmiGATT.timeRead) }
                if chars.contains(OmiGATT.timeWrite) { writeTimeSync() }
                if chars.contains(OmiGATT.codec) { transport.read(OmiGATT.codec) }
                if chars.contains(OmiGATT.model) { transport.read(OmiGATT.model) }
                if chars.contains(OmiGATT.firmware) { transport.read(OmiGATT.firmware) }
                else { firmwareRead = true }
                transport.discoverOptional()
            } else {
                if chars.contains(OmiGATT.chargingStatus) { transport.read(OmiGATT.chargingStatus); transport.subscribe(OmiGATT.chargingStatus) }
                if chars.contains(OmiGATT.battery) { batteryDiscovered() }
                if chars.contains(OmiGATT.features) { transport.read(OmiGATT.features) }
                if chars.contains(OmiGATT.button) { transport.subscribe(OmiGATT.button) }
                if chars.contains(OmiGATT.storageStatus) { transport.read(OmiGATT.storageStatus); transport.subscribe(OmiGATT.storageStatus) }
                if chars.contains(OmiGATT.storageControl) { transport.subscribe(OmiGATT.storageControl) }
                else { storageStatus = "Pendant storage unavailable" }
            }
        case .subscribed(let id):
            guard connected, !primaryFailed else { return }
            // A confirmation that lands after battery saver already turned live audio off again is stale.
            if id == OmiGATT.audioData && liveRequested != false {
                // A subscription can be re-established without a link disconnect. The pendant may
                // restart its notification counter, so no sequence or partial frame crosses it.
                // There is no final-fragment marker. A subscription callback may arrive between
                // fragments, so never turn the pending prefix into an Opus frame.
                assembler.discardPending(); heldTimestamp = nil; heldPaused = nil
                liveCoverage.breakStretch() // R1: the discarded fragment is audio no stored live frame holds.
                audioSubscribed = true; liveSettled = true; primaryFailures = 0; preAudioConnectionEnds = 0; recoveryDelay = 0; state = "Capturing"
                syncOnly.liveSubscribed(at: scheduler.now); liveRequestFailures = 0
            }
            if id == OmiGATT.storageControl { storageSubscribed = true; syncNowAutomatically() }
        case .value(let id, let data):
            guard connected else { return }
            do {
                // Battery saver: notifications already in flight when live audio was turned off are ignored.
                if id == OmiGATT.audioData { if !firmwareLivePaused && liveRequested != false { try ingestLive(data) } }
                else if id == OmiGATT.codec {
                    guard data.count == 1 else { throw WireError.invalidLength }; codec = data.byte(0)
                    log("codec", String(data.byte(0)))
                    if codec != OmiGATT.cv1Codec { warning = "Unexpected codec \(data.byte(0)); expected 21. Captured bytes are preserved." }
                } else if id == OmiGATT.firmware {
                    if case .firmware = ringState { ringState = .idle; timeoutGeneration += 1 }
                    firmwareReadRevision += 1
                    firmwareRead = true; firmware = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    log("firmware", firmware ?? "Unknown")
                    audioUsesCustody = custodyFirmware
                    if let device, let firmware { preferences.set(firmware, forKey: "capture.firmware.\(device)") }
                    if !custodyFirmware { transport.subscribe(OmiGATT.audioData) }
                    syncNowAutomatically()
                } else if id == OmiGATT.model { model = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                else if id == OmiGATT.chargingStatus {
                    if data.count == 1 && data[0] <= 1 {
                        charging = data[0] == 1; chargingSight.reported(at: scheduler.now)
                        rules?.signal(.pendantCharging, data[0] == 1); firmwareChargingRevision += 1
                    }
                }
                else if id == OmiGATT.battery { batteryValue(data) }
                else if id == OmiGATT.timeRead { noteDeviceClock(data) }
                else if id == OmiGATT.features {
                    pendantFeatures = try OmiValues.deviceTime(data); objectWillChange.send()
                    if let battery { playLowBatteryHapticIfNeeded(battery) }
                }
                else if id == OmiGATT.button {
                    let event = try OmiValues.button(data)
                    buttonDispatcher.receive(event, action: PendantButtonAction.preferred(event: event, settings: settings)) { [weak self] action, time in
                        self?.performButtonAction(action, at: time, event: event)
                    }
                } else if id == OmiGATT.storageStatus {
                    let status = try RingProtocol.Status(data)
                    // Custody firmware: the ring INFO alone decides the backlog hold and the tail. This notification's
                    // count has unknown units and cadence, and setting the row here re-armed it right after an INFO
                    // cleared it. Legacy firmware keeps its notification-driven hold.
                    if !custodyFirmware { try persistence.setPendantBacklog(firstSeen: status.unreadPackets > 0 ? scheduler.now : nil) }
                    if case .idle = ringState { storageStatus = "\(status.unreadPackets) unread records · \(status.freeBytes / 1_000_000) MB free" }
                } else if id == OmiGATT.storageControl { try ingestRing(data) }
            } catch {
                if id == OmiGATT.storageControl { ringFailure(error, unexpected: data.first == 3 || data.first == 5) }
                else { fail("Characteristic \(id) error: \(error)") }
            }
        case .operationError(let id, let detail):
            // A refused read or notification change: ask again for the wanted notification state a minute later.
            // The battery level is optional: a refusal only waits for that retry, and never fails the connection.
            if id == OmiGATT.battery { batteryReadSource = nil; batteryRequested = nil; batteryRetryAt = scheduler.now + 60_000; return }
            // The pendant clock read (stale clock check) is optional too: a refusal only skips the check.
            if id == OmiGATT.micGain || id == OmiGATT.ledDimRatio || id == OmiGATT.captureMute || id == OmiGATT.timeRead { return }
            if id == OmiGATT.firmware { firmwareRead = false; firmware = nil }
            if id == OmiGATT.audioData && (syncOnly.engaged || (liveSettled && liveRequested != nil)) { liveRequestFailed(detail); return }
            if connected && !captureReady { primaryFailure(detail) }
            else if id == OmiGATT.firmware { ringFailure(CaptureOperationError(detail: detail), advancesBackoff: false) }
            else if id == OmiGATT.storageControl { ringFailure(CaptureOperationError(detail: detail)) }
            else { fail(detail) }
        case .error(let detail):
            log("transport_error", detail)
            if connected && !captureReady { primaryFailure(detail) } else { warning = detail }
        }
    }
    func selectPendantLight(_ value: PendantLight) {
        pendantLight = value; preferences.set(value.rawValue, forKey: PendantLight.preference)
        refreshPendantLight(force: true)
    }
    private func refreshPendantLight(force: Bool = false) {
        let mode = pendantLight
        let ratio: UInt8
        switch mode {
        case .normal:
            ratio = PendantLight.normalRatio
        case .off:
            ratio = releasingPendant ? PendantLight.normalRatio : 0
        case .dimWhileRecording:
            let recording = connected && lightCaptureActive && intent && !storageBlocked && !primaryFailed && !firmwareUpdating && !dropsLive(stampedAt: scheduler.now)
            ratio = recording ? PendantLight.dimRatio : PendantLight.normalRatio
        }
        lightWriter.set(ratio, force: force)
    }
    private func lightEvent(_ event: CaptureTransportEvent) {
        guard connected else { return }
        switch event {
        case .characteristics(let chars, let primary):
            // LED3: only the optional pass carries the settings service's fresh objects. Primary results can
            // still list objects from before a Bluetooth power cycle. A fresh pass restarts the writer, so a
            // request sent on old objects that never answered cannot hold every later change.
            if !primary, chars.contains(OmiGATT.ledDimRatio) { lightWriter.reset(); startPendantLight() }
        case .restoredCharacteristics(let chars):
            // Restoration precedes the central's power callback. Like STOP, no light write until Bluetooth is
            // ready: an early write can be dropped with no reply, which left the setting stuck on "Applying".
            if powered, chars.contains(OmiGATT.ledDimRatio) { startPendantLight() }
        case .subscribed(let id) where id == OmiGATT.audioData: lightCaptureActive = true; refreshPendantLight()
        case .value(let id, _) where id == OmiGATT.audioData: refreshPendantLight()
        case .value(let id, _) where id == OmiGATT.firmware: refreshPendantLight(force: true)
        case .written(let id) where id == OmiGATT.ledDimRatio: lightWriter.didWrite()
        case .value(let id, let data) where id == OmiGATT.ledDimRatio: lightWriter.didRead(data) { $0 <= 100 }
        case .operationError(let id, let detail) where id == OmiGATT.ledDimRatio: lightWriter.failed(detail)
        default: break
        }
    }
    private func startPendantLight() {
        refreshPendantLight(); lightWriter.configure()
        lightTimerGeneration += 1; lightTick(lightTimerGeneration)
    }
    // Re-evaluate timed pauses even with no incoming packets. No writes when the target is unchanged.
    private func lightTick(_ token: Int) {
        scheduler.after(1) { [weak self] in
            guard let self, self.connected, token == self.lightTimerGeneration else { return }
            let cost = HeatActivity.begin(); defer { HeatActivity.end("pendant_light_tick", cost, scheduleFlush: false) }
            self.lightWriter.tick(); self.refreshPendantLight(); self.applyCapturePolicy(); self.lightTick(token)
        }
    }
    /// FW1 must call this before releasing capture's connection or starting an upload.
    /// Success requires a fresh Normal (or selected Off) write AND matching read-back.
    func prepareForFirmwareUpdate(completion: @escaping (Bool) -> Void) {
        guard connected, pendantLightCharacteristicAvailable == true, firmwareLightCompletion == nil else {
            completion(false); return
        }
        firmwareUpdating = true; firmwareLightCompletion = completion; firmwareLightGeneration += 1
        let token = firmwareLightGeneration
        refreshPendantLight(force: true)
        scheduler.after(10) { [weak self] in
            guard let self, token == self.firmwareLightGeneration else { return }
            self.finishFirmwareLight(false)
        }
    }
    func firmwareUpdateFinished() { firmwareUpdating = false; refreshPendantLight(force: true) }
    private func finishFirmwareLight(_ success: Bool) {
        guard let completion = firmwareLightCompletion else { return }
        firmwareLightCompletion = nil; firmwareLightGeneration += 1; completion(success)
    }
    private func micEvent(_ event: CaptureTransportEvent) {
        guard connected else { return }
        switch event {
        case .characteristics(let chars, _): mic.configureGain(available: chars.contains(OmiGATT.micGain))
        case .subscribed(let id) where id == OmiGATT.audioData: if liveRequested != false { mic.begin() }
        case .written(let id) where id == OmiGATT.micGain: mic.gainWritten()
        case .value(let id, let data) where id == OmiGATT.micGain: mic.gainRead(data)
        case .value(let id, _) where id == OmiGATT.firmware: mic.applyGain()
        case .operationError(let id, let detail) where id == OmiGATT.micGain: mic.gainFailed(detail)
        default: break
        }
    }
    /// MUTE1: firmware 3.0.24+ keeps a capture mute across reboots and sets it itself when its saved settings can't be
    /// read ("fails closed"). A muted pendant sends nothing and stores nothing, which looks exactly like mic sleep.
    /// Recap never mutes (its pause works on the phone side), so any mute it finds is foreign: clear it, read it back,
    /// and log it. Three tries per connection; after that the warning stays up.
    private func muteEvent(_ event: CaptureTransportEvent) {
        guard connected, !firmwareUpdateHeld else { return }
        switch event {
        case .characteristics(let chars, let primary) where !primary && chars.contains(OmiGATT.captureMute):
            transport.read(OmiGATT.captureMute)
        case .written(let id) where id == OmiGATT.captureMute:
            transport.read(OmiGATT.captureMute)
        case .value(let id, let data) where id == OmiGATT.captureMute:
            guard let muted = try? OmiValues.captureMuted(data) else { log("pendant_mute", "Unreadable mute value \(data.count) bytes"); return }
            if !muted {
                if muteClearAttempts > 0 {
                    log("pendant_mute", "Pendant unmuted; recording resumes")
                    if warning?.hasPrefix("The pendant is muted") == true { warning = nil }
                }
                return
            }
            guard muteClearAttempts < 3 else {
                fail("The pendant is muted and would not unmute. Open the Omi app or restart the pendant.")
                return
            }
            muteClearAttempts += 1
            log("pendant_mute", "Pendant was muted (not by Recap); unmuting, try \(muteClearAttempts)")
            transport.write(Data([0]), to: OmiGATT.captureMute)
        case .operationError(let id, let detail) where id == OmiGATT.captureMute:
            log("pendant_mute", "Mute read or write failed: \(detail)")
            if muteClearAttempts > 0 { fail("The pendant is muted and could not be unmuted: \(detail)") }
        default: break
        }
    }
    private func didConnect(_ id: UUID) {
        guard !firmwareUpdateHeld, intent, id == device else { transport.disconnect(); return }
        if connected { return }
        try? persistence.updatePendantTail(.connected(at: scheduler.now))
        if let restingSince {
            self.restingSince = nil; saveRest()
            log("battery_saver_sync", "Reconnected after a \((scheduler.now - min(restingSince, scheduler.now)) / 60_000) min rest to pull pendant storage")
        }
        connectFailures = 0; pairRetryPending = false
        ringRetryFailures = 0
        connected = true; connectOutstanding = false; state = "Preparing capture"; warning = nil
        restoreRememberedLoss(device: id)
        connectedSince = scheduler.now; quietBaseline = connectedSince
        // Restored subscriptions may deliver before the fresh DIS read. The previous
        // selection keeps those frames on the canonical ring path across process loss.
        audioUsesCustody = RingProtocol.supportsCustody(firmware: preferences.string(forKey: "capture.firmware.\(id)"))
        streamID = UInt64.random(in: 1...UInt64.max); liveStreamID = streamID; droppedLive = false
        lastSync = preferences.object(forKey: "capture.lastSync.\(id)").map { _ in UInt64(max(0, preferences.double(forKey: "capture.lastSync.\(id)"))) }
        if let disconnectTime {
            // A chosen pause is not lost audio: only the part of the drop outside un-widened pauses counts.
            let total = scheduler.now >= disconnectTime ? scheduler.now - disconnectTime : 0
            let paused = pauses?.pausedMilliseconds(from: disconnectTime, to: scheduler.now) ?? 0
            if paused == 0 || paused < total {
                let gap = Double(total - min(total, paused)) / 1000
                markGap(seconds: gap, detail: "Disconnected for \(gap) seconds")
            }
        }
        disconnectTime = nil; preferences.removeObject(forKey: Self.disconnectPreferenceKey(id)); log("connected", id.uuidString)
        // A drop shorter than the grace never reached the rules, so reconnecting is no edge either.
        pendantLinkGeneration += 1; rules?.signal(.pendantConnected, true)
        // Restoration precedes the central's power callback. Accept already-subscribed
        // audio immediately, but defer new GATT operations until Bluetooth is ready.
        if powered { transport.discoverPrimary() } else { discoveryPending = true }
    }
    private static func disconnectPreferenceKey(_ id: UUID) -> String { "capture.disconnectTime.\(id)" }
    /// How long the pendant must stay away before Pendant Connection routines see it as disconnected.
    static let pendantLinkGrace: TimeInterval = 120
    private var pendantLinkGeneration = 0
    private func pendantLinkLost() {
        pendantLinkGeneration += 1
        let generation = pendantLinkGeneration
        scheduler.after(Self.pendantLinkGrace) { [weak self] in
            guard let self, generation == self.pendantLinkGeneration, !self.connected, self.restingSince == nil else { return }
            self.rules?.signal(.pendantConnected, false)
        }
    }
    private func rememberDisconnect() {
        guard disconnectTime == nil, let device else { return }
        disconnectTime = scheduler.now
        preferences.set(Double(scheduler.now), forKey: Self.disconnectPreferenceKey(device))
    }
    private func resetConnection(reportLinkLoss: Bool = true) {
        buttonDispatcher.cancel(); pendantFeatures = 0; hapticGeneration += 1
        hapticQueue.removeAll(); hapticPlaying = nil
        mic.stop()
        lightWriter.reset(); lightCaptureActive = false; lightTimerGeneration += 1
        pendantLightStatus = "Applies when connected"; finishFirmwareLight(false)
        pendantLightCharacteristicAvailable = nil
        flushHeldLive()
        saveFramesToday()
        do { try flushRingProgress() } catch { ringBlocked = true; fail("Ring storage failed: \(error)") }
        discoveryPending = false
        // A streaming tail belongs to this connection. An unresolved rest keeps its own cutoff through reconnects.
        tailInfo = nil; try? persistence.updatePendantTail(.resetLink)
        chargingSight.lost(at: scheduler.now); batterySight.lost(at: scheduler.now)
        if connected && reportLinkLoss { pendantLinkLost() }
        connected = false; connectionGeneration += 1; retryGeneration += 1; quietGeneration += 1; timeoutGeneration += 1
        assembler.discardPending(); heldTimestamp = nil; heldPaused = nil; ringState = .idle; parser = RingStreamParser()
        available.removeAll(); storageSubscribed = false; firmwareRead = false; retryWaiting = false
        custodyEnabled = false; custodyRingID = nil; custodyPollGeneration += 1; custodyPollScheduled = false; custodyRecords.removeAll()
        syncOnly.disengage(); liveRequested = nil; syncOnlyTickGeneration += 1; liveRetryAt = nil; liveRequestFailures = 0
        advanceAckOwed = false; ringQuietRetries = 0; liveCoverage.reset(); pendantClockWrite = nil; firstRecordAfterClock = nil
        audioSubscribed = false; primaryFailed = false; unexpectedStopped = false; unexpectedStopOwed = false; pendingRecords = 0; ringClock = nil
        // A lost Bluetooth link is not evidence that the pendant left its charger. Keep the charging signal (and
        // its rule-owned pause) until a later status report says it is off the charger.
        battery = nil; charging = nil; model = nil; firmware = nil; codec = nil; liveFrameTimes.removeAll(); rateWindow = nil
        batteryUpdatedAt = nil; batteryTickGeneration += 1; batteryReadSource = nil; batteryLogged = nil
        batteryReady = false; batteryRequested = nil; batteryRetryAt = nil; batteryReadAt = nil
        liveSettled = false; liveOffForPause = false; pauseApplied = false; pauseDrainTarget = nil; pauseDrained = false
        legacyPauseOnLink = nil
        restHeldForPauseUntil = 0
        readThroughPause = false; pauseDrainSince = nil; pauseOverflowClaim = nil; overflowCheck = nil
        confirmingNext = nil; ringCapacity = nil; custodyPollDue = nil
        muteClearAttempts = 0; ringUpToDate = false
    }
    /// The battery characteristic was discovered on this connection: read it, set its notifications, start the refresh.
    private func batteryDiscovered() {
        batteryReadSource = "connect"; batteryReadAt = scheduler.now; transport.read(OmiGATT.battery)
        batteryReady = true; batteryRequested = nil; batteryRetryAt = nil; applyBatteryNotifications()
        startBatteryRefresh()
    }
    /// A periodic battery re-read, because a pendant's battery notifications alone left a stale level on screen.
    /// On screen and while recording it reads every minute. In the background while nothing is recorded it reads at
    /// most every `quietBatteryReadMilliseconds`. A main-queue timer never wakes or keeps the app awake: it runs when
    /// something else does.
    private func startBatteryRefresh() {
        batteryTickGeneration += 1; batteryTick(batteryTickGeneration)
    }
    private func batteryTick(_ token: Int) {
        scheduler.after(Self.batteryRefreshSeconds) { [weak self] in
            guard let self, self.connected, token == self.batteryTickGeneration else { return }
            let cost = HeatActivity.begin(); defer { HeatActivity.end("pendant_battery_tick", cost, scheduleFlush: false) }
            if self.appState() != "background" || self.recording { self.readBattery("periodic") }
            else if self.scheduler.now >= (self.batteryReadAt ?? 0) + Self.quietBatteryReadMilliseconds { self.readBattery("periodic") }
            self.applyCapturePolicy()
            self.batteryTick(token)
        }
    }
    /// Kept audio is arriving: live frames within the last minute, or (live audio off) synced audio within one ring
    /// poll and a minute. Never while paused: a paused pendant records nothing the owner keeps.
    private var recording: Bool {
        guard !firmwareLivePaused, !pauseInForce, let last = lastPacketTime else { return false }
        let window = UInt64(Self.batteryRefreshSeconds * 1000) + (liveRequested == false ? UInt64(currentRingPollSeconds * 1000) : 0)
        return scheduler.now <= last + window
    }
    /// One GATT read, skipped during a firmware update or a storage transfer so it never sits between their requests.
    private func readBattery(_ source: String) {
        guard connected, powered, available.contains(OmiGATT.battery), !firmwareUpdateHeld, !firmwareUpdating else { return }
        guard case .idle = ringState else { return }
        batteryReadSource = source; batteryReadAt = scheduler.now; transport.read(OmiGATT.battery)
    }
    /// After a ring read, while the ring is idle: a fresh level when the last one is a minute old.
    private func readBatteryAfterRing() {
        guard batteryReadSource == nil else { return }
        let latest = max(batteryUpdatedAt ?? 0, batteryReadAt ?? 0)
        guard scheduler.now >= latest + UInt64(Self.batteryRefreshSeconds * 1000) else { return }
        readBattery("ring")
    }
    /// A value the pendant sent, from a read or a notification. An invalid value is logged and keeps the last level.
    private func batteryValue(_ data: Data) {
        let source = batteryReadSource.map { "read \($0)" } ?? "notify"
        batteryReadSource = nil
        let raw = data.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
        do {
            let level = try OmiValues.battery(data)
            battery = level; batteryUpdatedAt = scheduler.now; firmwareBatteryRevision += 1
            batterySight.reported(at: scheduler.now)
            rules?.pendantBattery(Int(level))
            if level >= 25 { rearmLowBatteryHaptics() }
            else { playLowBatteryHapticIfNeeded(level) }
            logBattery(data, kind: "battery", detail: "level \(level) raw [\(raw)] source \(source)")
        } catch {
            let kept = battery.map { String($0) } ?? "none"
            logBattery(data, kind: "battery_invalid", detail: "raw [\(raw)] \(data.count) bytes source \(source): \(error); level kept at \(kept)")
        }
    }
    private func playLowBatteryHapticIfNeeded(_ level: UInt8) {
        guard charging != true else { return }
        let threshold: UInt8? = level <= 10 ? 10 : level <= 20 ? 20 : nil
        guard let threshold, !lowBatteryHaptics.contains(threshold) else { return }
        if playHaptic([3], enabledKey: "pendant.haptic.lowBattery") {
            // A first observation below 10% crossed both levels, but represents one state change and one buzz.
            lowBatteryHaptics.insert(threshold)
            if threshold == 10 { lowBatteryHaptics.insert(20) }
            saveLowBatteryHaptics()
        }
    }
    /// Logs every change of raw value, and an unchanged one at most every `batteryLogQuietMilliseconds`, with a count.
    private func logBattery(_ data: Data, kind: String, detail: String) {
        let now = scheduler.now
        if var last = batteryLogged, last.raw == data, now >= last.at, now - last.at < Self.batteryLogQuietMilliseconds {
            last.repeats += 1; batteryLogged = last; return
        }
        let repeats = batteryLogged?.repeats ?? 0
        batteryLogged = (raw: data, at: now, repeats: 0)
        log(kind, repeats > 0 ? "\(detail); \(repeats) unlogged since last line" : detail)
    }
    private func ingestLive(_ data: Data) throws {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("pendant_live", heatCost) } // CPU per step (cloud-only audit)
        let timestamp = scheduler.now, packet = try LiveNotification(data)
        syncOnly.liveFrame(at: timestamp)
        lightCaptureActive = true
        mic.packet()
        noteLiveRate(at: timestamp)
        // Judged by this notification's own arrival time, against the un-widened interval.
        let paused = dropsLive(stampedAt: timestamp)
        let previousTimestamp = heldTimestamp, previousPaused = heldPaused
        let result = assembler.append(packet)
        // R1: anything missing here, or a phone clock step since the pendant's clock was set, ends the live stretch.
        let broken = result.missingNotifications > 0 || result.discardedPartialFrame || result.rejectedFragment
            || pendantClockWrite.map { abs(wallOffset - $0.offset) > Self.clockStepMilliseconds } ?? true
        if broken { liveCoverage.breakStretch() }
        if storesLive && !paused && (result.missingNotifications > 0 || result.discardedPartialFrame) {
            markGap(seconds: Double(max(1, result.missingNotifications)) * 0.020,
                    detail: "Live missing notifications: \(result.missingNotifications); partial discarded: \(result.discardedPartialFrame)")
        }
        if result.discardedPartialFrame { heldTimestamp = nil; heldPaused = nil }
        if packet.fragmentIndex == 0 && !result.rejectedFragment { heldTimestamp = timestamp; heldPaused = paused }
        if !paused {
            noteLastPacket(at: timestamp)
            // Kept audio while battery notifications are off (the mic woke): turn them back on.
            if batteryRequested == false { applyBatteryNotifications() }
        } else if (custodyEnabled && liveRequested == true) || (legacyLiveLink && liveRequested != false) {
            // A paused frame while live audio is still on: the pause has not been applied yet.
            applyCapturePolicy()
        }
        // Record the new held frame's quiet deadline before I/O can throw. Quiet is measured on the uptime clock, so a
        // wall-clock change can neither cut it short nor stretch it.
        let elapsed = scheduler.uptime
        quietNotifications &+= 1; quietDeadline = elapsed + Self.quietMilliseconds; quietFallback = (timestamp, paused)
        // A pending flush that is due or a little late (main-queue timers carry leeway) follows this deadline when it
        // fires. A cancelled or far overdue one is replaced.
        let pending = quietArmed.map {
            $0.generation == quietGeneration && $0.due + Self.quietMilliseconds >= elapsed && $0.due <= elapsed + Self.quietMilliseconds
        } ?? false
        if !pending { armQuietFlush(after: Self.quietMilliseconds) }
        for frame in result.frames { try storeLive(frame, at: previousTimestamp ?? timestamp, paused: previousPaused ?? paused) }
        if broken { liveCoverage.breakStretch() }
    }
    /// The held frame is flushed once no notification has arrived for 100 ms. One timer follows the latest
    /// notification's deadline instead of one timer per notification (50 a second while streaming), so the
    /// flush lands at the same time with about a quarter of the timers.
    private static let quietMilliseconds: UInt64 = 100
    private func armQuietFlush(after milliseconds: UInt64) {
        quietTimerToken &+= 1
        let token = quietTimerToken, generation = quietGeneration, seen = quietNotifications
        quietArmed = (generation, scheduler.uptime + milliseconds)
        scheduler.after(Double(milliseconds) / 1000) { [weak self] in
            guard let self, self.quietTimerToken == token, self.quietGeneration == generation, self.connected else { return }
            let elapsed = self.scheduler.uptime
            // A newer notification moved the deadline: follow it. An unchanged count means at least the armed delay
            // passed with no notification.
            if elapsed < self.quietDeadline && self.quietNotifications != seen {
                self.armQuietFlush(after: min(Self.quietMilliseconds, self.quietDeadline - elapsed)); return
            }
            self.quietArmed = nil
            do {
                if let frame = self.assembler.finishCleanly() {
                    try self.storeLive(frame, at: self.heldTimestamp ?? self.quietFallback.timestamp,
                                       paused: self.heldPaused ?? self.quietFallback.paused)
                }
                self.heldTimestamp = nil; self.heldPaused = nil
            } catch { self.liveStorageFailure(error) }
        }
    }
    /// Publish immediately after quiet, then twice a second during a continuous stream. This keeps
    /// status fresh at one-second sampling boundaries without returning to packet-rate redraws.
    private func noteLastPacket(at timestamp: UInt64) {
        let previousPacketTime = lastPacketTime
        lastPacketTime = timestamp
        let firstAfterQuiet = previousPacketTime.map { timestamp >= $0 + 1_000 } ?? true
        let publicationDue = lastPacketPublicationTime.map { timestamp >= $0 + 500 } ?? true
        guard firstAfterQuiet || publicationDue else { return }
        lastPacketPublicationTime = timestamp
        lastPacket = timestamp
    }
    /// `paused` is the decision made when the frame arrived (R131), never re-judged here.
    private func storeLive(_ frame: AssembledFrame, at timestamp: UInt64, paused: Bool) throws {
        // R93: a paused frame is never written, counted or treated as a gap.
        if paused { droppedLive = true; liveCoverage.breakStretch(); rateWindow?.paused += 1; pauses?.observe(now: scheduler.now, waitForWriter: false); return }
        if !syncOnly.holds.isEmpty {
            NotificationCenter.default.post(name: Self.enrollmentFrame, object: self, userInfo: ["opus": frame.opus])
        }
        // Custody audio is persisted only from the ring. Keep live telemetry and FPS
        // responsive without writing/counting the same audio through a second path.
        // Except after Battery Saver's mic check found the mic awake while the ring stood still: the ring is not
        // recording, so live audio is the only copy for the rest of this connection (hunt 3 REC-2).
        if !storesLive { noteLiveFrame(); return }
        // After a drop, a fresh stream id keeps the reader from calling the pause packet loss
        // and the decoder from concealing across it. Adopted only once the append succeeds.
        let stream = droppedLive ? UInt64.random(in: 1...UInt64.max) : liveStreamID
        if droppedLive { liveCoverage.breakStretch() }
        do {
            try persistence.appendLive(CapturedFrame(arrivalUnixMilliseconds: timestamp, packetID: frame.firstNotificationID,
                lastPacketID: frame.lastNotificationID, streamID: stream, source: .live, opus: frame.opus))
        } catch { liveStorageFailure(error); throw error }
        mic.decode(CapturedFrame(arrivalUnixMilliseconds: timestamp, packetID: frame.firstNotificationID,
                                lastPacketID: frame.lastNotificationID, streamID: stream, source: .live, opus: frame.opus))
        liveStreamID = stream; droppedLive = false
        // Custody stores live frames only during the mic-awake fallback; the ring may hold the same seconds (R1).
        if audioUsesCustody { liveCoverage.stored(at: timestamp) }
        noteLiveFrame()
        countFrame(at: timestamp)
    }
    private func noteLiveFrame() {
        let now = scheduler.now
        rateWindow?.frames += 1
        liveFrameTimes.append(now)
        liveFrameTimes.removeAll { now >= $0 && now - $0 > 1_000 }
    }
    #if DEBUG
    /// NX3 release-gate input enters at the production persistence boundary, after BLE framing.
    func startReplay(_ url: URL) { ReplayCapture.start(url, persistence: persistence) }
    #endif
    private func noteLiveRate(at time: UInt64) {
        guard var window = rateWindow else { rateWindow = (time, 1, 0, 0, time, 0); return }
        window.maxGap = max(window.maxGap, time >= window.last ? time - window.last : 0)
        if time >= window.start + 60_000 {
            let seconds = Double(time - window.start) / 1000
            log("live_rate", "\(window.notifications) notifications, \(window.frames) frames, \(window.paused) paused in "
                + String(format: "%.1f", seconds) + " s; longest wait \(window.maxGap) ms")
            rateWindow = (time, 1, 0, 0, time, 0); return
        }
        window.notifications += 1; window.last = time; rateWindow = window
    }
    private func ingestRing(_ data: Data) throws {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("pendant_pull", heatCost) } // CPU per step (cloud-only audit)
        guard let device else { return }
        switch try RingProtocol.decode(data, custody: custodyFirmware) {
        case .custodyEnabled(let status, let capabilities):
            guard case .enabling = ringState else { recordRingStray(opcode: "custodyEnabled"); return }
            guard status == 0 else { throw ringProtocolError(opcode: "custodyEnabled", check: "custody enable status \(status)") }
            guard capabilities & RingProtocol.custodyCapabilities == RingProtocol.custodyCapabilities else {
                throw ringProtocolError(opcode: "custodyEnabled", check: "custody capabilities \(capabilities)")
            }
            custodyEnabled = true; ringState = .idle; timeoutGeneration += 1
            // Battery saver keeps live audio off from here; otherwise this subscribes as before.
            if syncOnly.enabled { engageSyncOnly() }
            applySyncOnly()
            syncNowAutomatically()
        case .liveMark(let ringID, _, _):
            guard custodyEnabled, ringID == custodyRingID else { return }
            // Marks are hints only; the periodic READ captures complete canonical records.
            scheduleCustodyPoll()
        case .ack(let status):
            if advanceAckOwed, !custodyFirmware {
                // The reply to our own ADVANCE, never to the INFO or READ sent after it.
                advanceAckOwed = false
                if status != 0 { log("ring_advance_ack", "Pendant answered ADVANCE with status \(status)") }
                return
            }
            if status == 9 {
                // Storage busy or still mounting: nothing is wrong, ask again shortly.
                noteStorageBusy()
                guard quietRingRetry("Storage busy (ack 9) in state \(ringStateDetail())") else { return }
                stopRing(sendStop: false)
                scheduleRingRetry(after: 6, blocksManual: true)
                storageStatus = "Storage warming up · retry in 6 seconds"
                warnIfStorageStuck()
            } else if status == 10, case .requested = ringState {
                // The pendant's read pointer moved after its INFO reply (its own checkpoint or our ADVANCE).
                // Nothing was sent or freed for this READ; check INFO again instead of waiting for a timeout.
                guard quietRingRetry("Read start out of range (ack 10) in state \(ringStateDetail())") else { return }
                stopRing(sendStop: false)
                scheduleRingRetry(after: 1, blocksManual: true)
                storageStatus = "Checking pendant storage"
            } else {
                switch ringState {
                case .confirming:
                    guard status == 0 else { throw ringProtocolError(opcode: "ack", check: "confirm status \(status)") }
                    ringState = .idle; timeoutGeneration += 1
                    if pauseInForce, let target = pauseDrainTarget, let next = confirmingNext, next >= target { pauseDrainFinished() }
                    confirmingNext = nil
                    saveLastSync(); readBatteryAfterRing(); syncNowAutomatically()
                case .info, .requested, .enabling:
                    // A refusal of the outstanding command: fail now rather than after a 15 s timeout.
                    guard status != 0 else { recordRingStray(opcode: "ack"); return }
                    throw ringProtocolError(opcode: "ack", check: "pendant refused the request with status \(status)")
                default:
                    recordRingStray(opcode: "ack")
                }
            }
        case .info(let info):
            guard case .info = ringState else { return }
            storageAnswered()
            if custodyFirmware {
                custodyRingID = info.ringID
                if !custodyEnabled {
                    ringState = .enabling; armRingTimeout()
                    transport.write(RingProtocol.enableCustody(), to: OmiGATT.storageControl)
                    return
                }
                syncOnly.ringInfo(writeSequence: info.writeSequence, at: scheduler.now)
                ringCapacity = info.capacity
                // PAUSE-BLE: the first INFO taken while paused bounds the final read of the pause.
                if pauseInForce && pauseDrainTarget == nil {
                    pauseDrainTarget = info.writeSequence
                    pauseDrainSince = pauses?.openPause(at: scheduler.now).map { (pause: $0.id, time: scheduler.now) }
                }
            }
            try prepareRingInfo(info, device: device)
        case .readBegin(let start, let count):
            let requested: UInt64, limit: UInt32
            if case .requested(let asked, let most) = ringState { requested = asked; limit = most }
            else if adoptsOrphanRead(start: start, count: count, device: device) { requested = start; limit = count }
            else { recordRingStray(opcode: "readBegin"); return }
            guard start == requested else { throw ringProtocolError(opcode: "readBegin", check: "read response start mismatch: requested \(requested), got \(start)") }
            guard count > 0 else { throw ringProtocolError(opcode: "readBegin", check: "read response count is zero") }
            guard count <= limit else { throw ringProtocolError(opcode: "readBegin", check: "read response count \(count) exceeds limit \(limit)") }
            guard start <= UInt64.max - UInt64(count) else { throw ringProtocolError(opcode: "readBegin", check: "read response range overflow") }
            if start != nextRecord { ringClock = nil }
            parser = RingStreamParser(); custodyRecords.removeAll(); readStart = start; expectedRecords = count; receivedRecords = 0
            pausedRingFrames = 0; skippedStoredRecords = 0; liveCoveredFrames = 0
            ringReadGeneration += 1
            nextRecord = start; pendingRecords = 0; ringState = .reading; armRingTimeout()
        case .data(let payload):
            guard case .reading = ringState else { unexpectedRingTransfer(opcode: "data"); return }
            extendRingTimeout()
            for record in try parser.append(payload) {
                guard receivedRecords < expectedRecords else { throw ringProtocolError(opcode: "data", check: "record count exceeds expected \(expectedRecords)") }
                // Bit 31 marks uptime seconds, not UTC (custody.h, also written by 3.0.23 on the legacy path);
                // below 1.7e9 is the firmware's own floor. Such a record takes the recovery time.
                let hasUTC = record.epochSeconds & 0x80000000 == 0 && record.epochSeconds >= 1_700_000_000
                let timestamp = hasUTC ? UInt64(record.epochSeconds) * 1000 : scheduler.now
                if !hasUTC { log("ring_time_unknown", "Pendant record has no UTC; using recovery time") }
                // R96: a record stamped inside a pause (including its applicable margin) is discarded whole. It still
                // advances the cursor below, so the pendant frees it and the audio is gone for good.
                // Only a real UTC stamp can prove that. A clock-invalid record carries the recovery
                // time (now), not when it was recorded, so it is always kept.
                let stored = !custodyFirmware && storedThrough.map { nextRecord < $0 } == true
                if stored { skippedStoredRecords += 1 }
                let discard = stored || (hasUTC && ringDrops(stampedAt: timestamp))
                if receivedRecords == 0, let check = overflowCheck, check.start == readStart {
                    try ringOverflowChecked(check, firstSurviving: hasUTC ? timestamp : nil)
                }
                if discard && !stored { pausedRingFrames += record.frames.count }
                if custodyFirmware {
                    guard let ringID = custodyRingID else { throw ringProtocolError(opcode: "data", check: "custody ring ID missing") }
                    var frames: [CapturedFrame] = []
                    // Release review R1: live audio stored during the mic-awake fallback already holds this record.
                    // Only a real UTC stamp from a clock this connection set, not one a restart may have made early.
                    let liveHeld = !discard && hasUTC && ringStampsMatchLive && firstRecordAfterClock.map { nextRecord >= $0 } == true
                        && !stampMayBeStale(timestamp) && liveCoverage.covers(recordStampedAt: timestamp, frames: record.frames.count)
                    if liveHeld { liveCoveredFrames += record.frames.count }
                    if !discard && !liveHeld {
                        for frame in record.frames {
                            let carried = ringClock.map { $0 + 20 }
                            let frameTime = carried.map { $0 <= timestamp + 2_000 ? max(timestamp, $0) : timestamp } ?? timestamp
                            frames.append(CapturedFrame(arrivalUnixMilliseconds: frameTime,
                                packetID: UInt16(truncatingIfNeeded: nextRecord), streamID: ringID, source: .ring, opus: frame))
                            ringClock = frameTime
                        }
                    }
                    custodyRecords.append(CustodyCaptureRecord(sequence: nextRecord, timestamp: timestamp, frames: frames))
                    receivedRecords += 1; nextRecord += 1
                    continue
                }
                for frame in record.frames where !discard {
                    let carried = ringClock.map { $0 + 20 }
                    let frameTime = carried.map { $0 <= timestamp + 2_000 ? max(timestamp, $0) : timestamp } ?? timestamp
                    do {
                        try persistence.appendRing(CapturedFrame(arrivalUnixMilliseconds: frameTime, packetID: UInt16(truncatingIfNeeded: nextRecord),
                                                                streamID: streamID, source: .ring, opus: frame))
                    } catch { ringBlocked = true; throw error }
                    ringClock = frameTime; countFrame(at: frameTime)
                }
                // A kill after append/flush but before the durable cursor save can replay
                // the uncheckpointed batch (at most 32 records). Bounded duplication is
                // acceptable here: deduplicating uncertain writes must never lose audio.
                receivedRecords += 1; nextRecord += 1; pendingRecords += 1
                // At most 32 records (~3.5s nominal) lack an OS-crash durability barrier.
                // An app crash loses no bytes already written. Cursor never leads flushed bytes.
                if pendingRecords == 32 { try flushRingProgress(inBackground: true) }
            }
        case .done(let status, let next):
            guard case .reading = ringState else { recordRingStray(opcode: "done"); return }
            if status == 9 {
                // Storage was busy mid-transfer (for example while live audio is written). Records already saved stay
                // saved; legacy firmware frees only what the phone received, custody frees nothing until CONFIRM.
                noteStorageBusy()
                guard quietRingRetry("Storage busy (done 9) after \(receivedRecords) of \(expectedRecords) records") else { return }
                stopRing(sendStop: false)
                scheduleRingRetry(after: 6, blocksManual: true)
                storageStatus = "Storage warming up · retry in 6 seconds"
                warnIfStorageStuck()
                return
            }
            guard status == 0 else { throw ringProtocolError(opcode: "done", check: "done status \(status)") }
            guard receivedRecords == expectedRecords else {
                throw ringProtocolError(opcode: "done", check: "received \(receivedRecords) records, expected \(expectedRecords)")
            }
            guard next == nextRecord else { throw ringProtocolError(opcode: "done", check: "next \(next) does not match parsed next \(nextRecord)") }
            guard next == readStart + UInt64(expectedRecords) else { throw ringProtocolError(opcode: "done", check: "next does not match read range") }
            try parser.finish()
            if custodyFirmware { try finishRingRead(through: next) }
            else { try flushRingProgress(finishingAt: next, inBackground: true) }
        }
    }
    private func prepareRingInfo(_ info: RingProtocol.Info, device: UUID) throws {
        let receivedAt = scheduler.now, custody = custodyFirmware
        tailInfo = (receivedAt, info.writeSequence)
        if pendantClockWrite?.confirmedAt != nil && firstRecordAfterClock == nil { firstRecordAfterClock = info.writeSequence }
        let unread = info.writeSequence - info.readSequence
        if unread > 0 && (unread > 128 || tailConnection != connectionGeneration) && !(pauseDrained && pauseInForce) {
            try? persistence.setPendantBacklog(firstSeen: receivedAt)
        }
        ringState = .saving; timeoutGeneration += 1; infoCheckpointPending = true
        let token = timeoutGeneration
        try ringDatabase({ persistence in
            let dropped = try persistence.droppedCount(for: device)
            let cursor = custody ? nil : try persistence.cursor(for: device)
            return (dropped, cursor)
        }, current: { $0.timeoutGeneration == token }) { session, progress in
            try session.checkpointRingInfo(info, device: device, receivedAt: receivedAt, saved: progress.1, dropped: progress.0)
        }
    }
    private func checkpointRingInfo(_ info: RingProtocol.Info, device: UUID, receivedAt: UInt64,
                                    saved: UInt64?, dropped: UInt64?) throws {
        let cursor = info.readSequence, custody = custodyFirmware
        let overflow = noteRingDrops(info, previous: dropped)
        var gap: String?
        let state = appState()
        // A lower lifetime drop count means this may be a new ring even if its sequences overlap the old cursor.
        // Prefer replaying a possible duplicate over dropping fresh audio.
        let dropsReset = dropped.map { info.dropped < $0 } ?? false
        storedThrough = nil
        if !dropsReset, let saved, saved > cursor, saved <= info.writeSequence, saved - cursor <= Self.maxStoredReplayRecords {
            storedThrough = saved
        }
        let checkpoint = storedThrough ?? cursor
        var cursorEvent: CaptureEvent?
        if let saved, saved > info.writeSequence {
            cursorEvent = CaptureEvent(unixMilliseconds: receivedAt, kind: "ring_sequence_reset",
                detail: "Ring sequence reset: cursor \(saved), pendant \(info.readSequence)..<\(info.writeSequence)", appState: state)
        } else if let saved, saved < cursor {
            // A lower lifetime count means the baseline reset. As with a missing count,
            // we cannot separate an overwrite from records another reader freed.
            let byOtherDevice = dropped.map { previous in
                guard info.dropped >= previous else { return false }
                let overwritten = info.dropped - previous
                let gap = cursor - saved
                return gap > overwritten && gap - overwritten > Self.otherReaderRecords
            } ?? false
            let detail = "Irrecoverable ring records \(saved)..<\(info.readSequence); "
                + (byOtherDevice ? Self.otherReaderMarker : "stock firmware already freed them")
            gap = detail
            cursorEvent = CaptureEvent(unixMilliseconds: receivedAt, kind: "capture_gap", detail: detail, appState: state)
        }
        // The warning outlives a relaunch between this DB work and its completion, which would otherwise hide it:
        // the next INFO then matches the advanced cursor and finds no loss.
        let overflowNotice = overflow.event.map { Self.overflowWarning($0.detail, gap: gap) }
        if let shown = overflowNotice ?? gap { rememberLoss(shown, device: device) }
        // Loss events and their baselines must reach disk before starting another READ.
        let saveDrops = overflowCheck == nil && dropped != info.dropped
        let token = timeoutGeneration, loss = gap, overflowEvent = overflow.event, sequenceEvent = cursorEvent
        try ringDatabase({ persistence in
            if let overflowEvent { try persistence.record(overflowEvent) }
            if let sequenceEvent { try persistence.record(sequenceEvent) }
            if !custody {
                try persistence.saveRingCheckpoint(cursor: checkpoint, dropped: saveDrops ? info.dropped : nil, for: device)
            } else if saveDrops {
                try persistence.saveDroppedCount(info.dropped, for: device)
            }
        }, current: { $0.timeoutGeneration == token }) { session, _ in
            if let overflowNotice { session.markRingOverflow(overflowNotice, records: overflow.records) }
            if let loss {
                session.markGap(seconds: 0, detail: loss, logEvent: false)
                if session.warning?.hasPrefix("Ring overflow") != true { session.warning = loss }
                session.lossWarnedAt = session.scheduler.now
            }
            session.requestRingRead(info)
        }
    }
    private func requestRingRead(_ info: RingProtocol.Info) {
        infoCheckpointPending = false
        let cursor = info.readSequence
        if cursor == info.writeSequence {
            clearSettledLossWarning()
            ringState = .idle; timeoutGeneration += 1; storageStatus = "Up to date"; firmwareEmptyRevision += 1; settleTail(through: cursor); saveLastSync()
            clearStaleClockSpans()
            readThroughPause = false
            if custodyFirmware && pauseInForce { pauseDrainFinished() }
            ringUpToDate = true
            readBatteryAfterRing(); scheduleCustodyPoll(); restIfDue(); return
        }
        let count = UInt32(min(128, info.writeSequence - cursor))
        do { try persistence.prepareRing(byteCount: Int(count) * 444 * 2); ringBlocked = false }
        catch {
            ringBlocked = true
            ringFailure(error)
            storageStatus = "Phone storage full · pendant keeps audio"
            // Retrying cannot fix this one; only the owner can free space.
            warning = "Offline audio sync failed because iPhone storage is full; free space to sync. Unsynced audio stays on the pendant."
            return
        }
        guard !ringBlocked else { return }
        ringState = .requested(cursor, count); storageStatus = Self.syncingStoredAudio; ringUpToDate = false
        armRingTimeout(); transport.write(RingProtocol.read(start: cursor, count: count), to: OmiGATT.storageControl)
    }
    private func finishRingRead(through next: UInt64) throws {
        if skippedStoredRecords > 0 {
            log("ring_replay_skipped", "Skipped \(skippedStoredRecords) records already saved before the link dropped")
        }
        if pausedRingFrames > 0 {
            let seconds = Double(pausedRingFrames) * 0.02
            log("ring_paused_audio_dropped", "Dropped \(pausedRingFrames) frames (\(seconds) seconds) recorded while paused")
        }
        if custodyFirmware {
            guard let device, let ringID = custodyRingID else { throw ringProtocolError(opcode: "done", check: "custody ring ID missing") }
            if liveCoveredFrames > 0 {
                // The CONFIRM below frees the skipped records on the pendant: the live copy must be durable first.
                // A failed flush fails this read, so nothing is confirmed, and forgets the stretches: the records are
                // read again and kept, since the live copy may not be on disk.
                do { try persistence.flushLive() } catch { liveCoverage.reset(); throw error }
                log("ring_live_duplicate_skipped", "Skipped \(liveCoveredFrames) frames (\(Double(liveCoveredFrames) * 0.02) seconds) "
                    + "already stored from live audio during the battery saver fallback")
            }
            let inserted = try persistence.storeCustodyRecords(custodyRecords, device: device, ringID: ringID)
            countFrames(at: inserted.map(\.arrivalUnixMilliseconds))
            // Battery saver: with no live frames, the newest synced frame is what "Last Audio" and Rec follow.
            if liveRequested == false, let newest = inserted.map(\.arrivalUnixMilliseconds).max() {
                let heard = min(newest, scheduler.now)
                if heard > (lastPacket ?? 0) { lastPacketTime = heard; lastPacket = heard }
            }
            custodyRecords.removeAll(); settleTail(through: next)
            ringState = .confirming; confirmingNext = next; armRingTimeout()
            transport.write(RingProtocol.confirm(ringID: ringID, next: next), to: OmiGATT.storageControl)
            return
        }
        settleTail(through: next)
        transport.write(RingProtocol.advance(to: next), to: OmiGATT.storageControl); advanceAckOwed = true
        // A read of part of a backlog settles nothing (its INFO saw more), so the hold keeps its first start and the
        // cap can expire; the read that persists the rest clears it.
        ringState = .idle; timeoutGeneration += 1; saveLastSync(); storageStatus = "Sync complete"; readBatteryAfterRing(); syncNowAutomatically()
    }
    /// The phone has persisted pendant audio through `next`. If that covers everything the last INFO saw, all audio
    /// recorded before that INFO is on the phone: that time becomes the tail a close waits for, and the hold ends.
    private func settleTail(through next: UInt64) {
        guard let pending = tailInfo, next >= pending.write else { return }
        tailInfo = nil; tailConnection = connectionGeneration
        // Legacy firmware streams live audio over BLE, so its ring is only offline audio and no tail is kept: it
        // would stand still while live audio flows. Custody: all audio comes through the ring, so the tail moves on.
        try? persistence.updatePendantTail(.settled(from: custodyFirmware ? pending.time : nil))
    }
    private func ringStateDetail() -> String {
        switch ringState {
        case .idle: return "idle"
        case .firmware: return "firmware"
        case .info: return "info"
        case .saving: return "saving progress"
        case .enabling: return "enabling"
        case .confirming: return "confirming"
        case .requested(let start, let count): return "requested(start: \(start), count: \(count))"
        case .reading: return "reading"
        }
    }
    private func ringProtocolError(opcode: String, check: String) -> CaptureOperationError {
        CaptureOperationError(detail: "Ring \(opcode) in state \(ringStateDetail()): \(check)")
    }
    /// A READ that an earlier process sent just before it ended (an app update, a crash, iOS reclaiming it) is answered
    /// to this one once Bluetooth restoration hands the link over, possibly after setup has already asked for the
    /// firmware revision or INFO. Stock firmware frees every record it sends, so dropping the batch loses it for good.
    /// The batch is ours when the saved cursor lies inside it: a READ starts at the pendant's read pointer, which is at
    /// or before what the phone saved (a replay after a drop). Records below the cursor are skipped as already stored;
    /// each kept record carries its own time.
    /// A reply whose opening packet reached the old process cannot be framed and is still refused.
    private func adoptsOrphanRead(start: UInt64, count: UInt32, device: UUID) -> Bool {
        switch ringState {
        case .idle, .firmware, .info: break
        case .saving where infoCheckpointPending: break // Never the final commit of a read: that READ was answered.
        default: return false
        }
        guard connected, !custodyFirmware, !audioUsesCustody, !ringBlocked,
              count > 0, count <= 128, start <= UInt64.max - UInt64(count) else { return false }
        let end = start + UInt64(count)
        guard let saved = try? persistence.cursor(for: device), saved >= start, saved <= end else { return false }
        do { try persistence.prepareRing(byteCount: Int(count) * 444 * 2) } catch { return false }
        storedThrough = saved > start ? saved : nil
        infoCheckpointPending = false // The INFO's checkpoint completes stale; the next sync asks INFO again.
        storageStatus = Self.syncingStoredAudio; ringUpToDate = false
        log("ring_read_adopted", "Kept pendant read \(start)..<\(end) (saved through \(saved)) sent before Recap relaunched")
        return true
    }
    private func recordRingStray(opcode: String) {
        guard !recordedRingStray else { return }
        recordedRingStray = true
        log("ring_stray_packet", "Ignored Ring \(opcode) in state \(ringStateDetail())")
    }
    /// The first packet from a transfer we did not request is actively stopped. Notifications
    /// already in flight after that STOP are harmless duplicates and must not rearm its retry.
    private func unexpectedRingTransfer(opcode: String) {
        if case .idle = ringState, unexpectedStopped {
            recordRingStray(opcode: opcode)
            return
        }
        ringFailure(ringProtocolError(opcode: opcode, check: "transfer was not requested"), unexpected: true)
    }
    /// Battery saver capture. Applies at once on a custody connection; other firmware keeps streaming.
    func setBatterySaver(_ on: Bool) {
        guard on != batterySaver else { return }
        batterySaver = on; preferences.set(on, forKey: SyncOnlyCapture.preference)
        syncOnly.enabled = on
        log("battery_saver", on ? "Turned on" : "Turned off")
        // Off: stream again at once. A retry still waiting from a refused request would otherwise never run,
        // because the retry tick only runs while battery saver is engaged.
        if on { if connected && custodyEnabled { engageSyncOnly() } } else { syncOnly.disengage(); liveRetryAt = nil }
        applySyncOnly()
        if on { restIfDue() } else { endRest("Battery Saver turned off; connecting") }
    }
    /// iOS ran the charger pull (`PendantPullBackground`, a processing task that needs external power): the phone is
    /// charging, so a rest ends whatever its age.
    func chargingWake() {
        endRest("Phone charging; connecting to pull pendant storage")
    }
    /// Battery Saver on 3.0.21, off screen, once the pendant's storage is read: let go of the pendant so it records to
    /// its storage instead of streaming, until Recap opens or the phone charges. Never while paused (the
    /// pendant would store paused audio; connected with live audio off it keeps none), for a voice sample, a firmware
    /// update or Forget, or before this connection's first read found the storage empty.
    /// Battery Saver rests only after this long without kept live audio (the mic sleeps after 10 s of quiet).
    static let restQuietMilliseconds: UInt64 = 120_000
    /// The longest a rest waits for quiet.
    static let restWaitLimitMilliseconds: UInt64 = 5 * 60_000
    private var restWaitLogged = false
    /// When a due rest first waited for quiet; nil when not waiting.
    private var restWaitSince: UInt64?
    private func restIfDue() {
        guard batterySaver, restingSince == nil, connected, intent, legacyLiveLink, !custodyFirmware, ringUpToDate,
              case .idle = ringState, appState() == "background", !pauseInForce, syncOnly.holds.isEmpty,
              !firmwareUpdateHeld, !firmwareUpdating, !firmwareVerificationOnly, !releasingPendant,
              scheduler.now >= restHeldForPauseUntil,
              scheduler.now >= restHeldUntil else { restWaitSince = nil; restWaitLogged = false; return }
        // Someone may still be talking. Letting go now would leave the rest of the conversation on the pendant until
        // the next pull. Wait for a quiet stretch; the 1 s light tick (kept awake by the pendant's 5 s battery
        // notification for 15 minutes after kept audio) checks again. Steady sound (a car, a TV) would hold it forever,
        // so the wait ends after 5 minutes whatever is heard.
        let waitingSince = restWaitSince ?? scheduler.now
        // A packet time ahead of now (the phone's clock stepped back) is not recent audio.
        if let heard = lastPacketTime, heard <= scheduler.now, scheduler.now < heard + Self.restQuietMilliseconds,
           scheduler.now < waitingSince + Self.restWaitLimitMilliseconds {
            restWaitSince = waitingSince
            if !restWaitLogged { restWaitLogged = true; log("battery_saver_rest_wait", "Audio heard in the last 2 minutes; staying connected until it is quiet") }
            return
        }
        restWaitSince = nil; restWaitLogged = false
        let start = scheduler.now
        restingSince = start; saveRest(); restDisconnecting = start
        log("battery_saver_rest", "Pendant storage read; the pendant records to its storage until Recap opens or the phone charges")
        transport.disconnect()
    }
    /// Ends a rest (Recap opened, charging, setting off, a pause): connect now. A rest whose
    /// disconnect has not arrived yet reconnects when it does (`restDisconnecting`).
    private func endRest(_ reason: String) {
        guard restingSince != nil else { return }
        restingSince = nil; saveRest(); log("battery_saver_sync", reason)
        if !connected { state = "Waiting for Omi"; parkConnect() }
    }
    private func saveRest() {
        if let restingSince { preferences.set(Double(restingSince), forKey: Self.restPreference) }
        else { preferences.removeObject(forKey: Self.restPreference) }
        onRestChanged?()
    }
    /// The firmware updater is preparing (it calls this at each step before taking the link): no rest for 15 minutes.
    func holdRestForFirmware() { restHeldUntil = scheduler.now + 15 * 60_000 }
    /// When the rest began, for the charger pull; nil when not resting.
    static func restStarted(preferences: UserDefaults = .standard) -> Date? {
        guard let since = preferences.object(forKey: restPreference) as? Double else { return nil }
        return Date(timeIntervalSince1970: since / 1000)
    }
    /// Screens that want `enrollmentFrame` hold live audio while open, even when Battery Saver is off.
    func holdLiveAudio(_ reason: String, active: Bool) {
        syncOnly.hold(reason, active: active); applySyncOnly()
    }
    /// How recent "Last Audio" must be to count as recording. Synced audio arrives in batches about every 10 s.
    var recentAudioWindow: TimeInterval { liveRequested == false ? 25 : 3 }
    var liveAudioStatus: String {
        if liveOffForPause { return "Off while paused" }
        guard syncOnly.engaged else {
            guard batterySaver && connected && firmwareRead && !custodyFirmware else { return "Streaming" }
            return "Streaming · Battery Saver lets go of the pendant off screen once its storage is read"
        }
        if let fallback = syncOnly.fallback { return "Streaming · battery saver off until reconnect: \(fallback.detail)" }
        if syncOnly.probing { return "Streaming briefly to check the mic" }
        if !syncOnly.holds.isEmpty { return "Streaming for a voice sample" }
        return "Off · battery saver, pendant storage sync only"
    }
    private var captureReady: Bool { audioSubscribed || syncOnly.engaged || liveSettled }
    private func engageSyncOnly() {
        syncOnly.engage(at: scheduler.now)
        guard syncOnly.engaged else { return }
        state = "Capturing"; primaryFailures = 0; preAudioConnectionEnds = 0; recoveryDelay = 0
        lightCaptureActive = true; refreshPendantLight()
        log("battery_saver", "Live audio off; recording reaches this iPhone through pendant storage sync")
        syncOnlyTickGeneration += 1; syncOnlyTick(syncOnlyTickGeneration)
    }
    /// Older firmware (no custody, 3.0.21 and earlier) with its version read. Connected but unsubscribed, it drops its
    /// frames instead of storing them (`docs/research/omi-hardware.md`, "Live-stream traps"), and a pause keeps none of them.
    private var legacyLiveLink: Bool { firmwareRead && !audioUsesCustody && !custodyEnabled }
    /// Live frames are written: always without custody, and with custody only after Battery Saver's mic check found the
    /// mic awake while the ring stood still, when live audio is the only copy (hunt 3 REC-2).
    private var storesLive: Bool { !audioUsesCustody || syncOnly.fallback == .ringSilentWhileMicAwake }
    /// Brings the audio subscription in line with the battery saver decision and any pause, once custody is
    /// negotiated. PAUSE-BLE: a pause turns live audio off (its frames would only be dropped, R93); the pendant keeps
    /// recording to its ring, and the ring read after the pause drops the paused records (R96, R131).
    /// PAUSE-BLE2: on older firmware a pause turns live audio off too, so the 50 notifications a second stop waking the
    /// app. The pendant then drops the paused audio itself. Battery saver never applies there (it needs custody).
    private func applySyncOnly() {
        let legacy = legacyLiveLink
        guard connected, custodyEnabled || legacy else { return }
        let paused = pauseInForce
        let want = syncOnly.wantsLive && !paused
        if legacy && want && storageBlocked {
            // Do not take audio away from the ring unless the phone can save it. A failed probe ends the link once;
            // until that disconnect arrives, later events must not subscribe either.
            guard liveOffForPause else { return }
            do {
                try persistence.prepareLive()
                storageBlocked = false
                if warning?.hasPrefix("Live storage failed") == true { warning = nil }
            } catch {
                liveOffForPause = false
                disconnectForLiveStorageFailure(error)
                return
            }
        }
        // The status label follows the pause itself: in battery saver live audio may already be off, and a mic check
        // can start or end during the pause, so the subscription changing is not the signal.
        if paused != liveOffForPause {
            liveOffForPause = paused
            log("pause_live_audio", paused ? (legacy ? "Live audio off while paused; this firmware keeps nothing while paused"
                                                     : "Live audio off while paused; the pendant keeps recording to its storage")
                                           : want ? "Live audio on: the pause ended" : "The pause ended; live audio stays off (battery saver)")
        }
        // Older firmware: the connect already subscribed live audio, so only a pause (or a refused request waiting
        // for its retry) changes it.
        if legacy && liveRequested == nil && liveRetryAt == nil && want { return }
        if liveRequested == nil, let retry = liveRetryAt, scheduler.now < retry { return }
        guard liveRequested != want else { return }
        liveRequested = want; liveRetryAt = nil; syncOnly.liveChanged(on: want, at: scheduler.now)
        if want { transport.subscribe(OmiGATT.audioData); return }
        transport.unsubscribe(OmiGATT.audioData)
        // Older firmware stores live frames: the held frame from before the pause is kept, and the next stream gets a
        // fresh id so the reader never treats the pause as packet loss.
        // So does custody after the mic-awake fallback, when live frames are the only copy (`storesLive`).
        if legacy || (audioUsesCustody && storesLive) { flushHeldLive(); droppedLive = true }
        // Custody stores nothing from live frames, so a pending fragment can go. Silence now says nothing about the mic.
        audioSubscribed = false; mic.suspend(); liveFrameTimes.removeAll(); rateWindow = nil
        assembler.discardPending(); heldTimestamp = nil; heldPaused = nil; liveCoverage.breakStretch()
        if !liveSettled {
            // Connected while paused: custody setup is complete although live audio was never turned on.
            liveSettled = true; state = "Capturing"; primaryFailures = 0; preAudioConnectionEnds = 0; recoveryDelay = 0
        }
    }
    /// A pause is in force now: a frame arriving now would be dropped.
    private var pauseInForce: Bool {
        guard let pauses else { return false }
        let now = scheduler.now
        return pauses.dropsLive(at: now) || pauses.pausedNow(now)
    }
    /// The open pause ends on the clock (a deadline, or a rule edge that resumes recording) rather than by a tap, a
    /// pendant button or a pendant signal. A suspended app cannot see a clock pass: only a pendant notification wakes
    /// it. Whoever started it: a rule boundary also takes over a pause from the app or the pendant and later resumes it
    /// (`RecordingRuleTests.testManualPauseHoldsUntilTheNextBoundaryThenTheRuleTakesOver`). Rule edges that leave the
    /// pause in force (another rule's window, a bookmark) do not count.
    private var pauseEndsOnClock: Bool {
        let now = scheduler.now
        guard let open = pauses?.openPause(at: now) else { return false }
        if open.deadline != nil { return true }
        guard let rules else { return false }
        return rules.nextClockResume(after: RecordingRuleController.date(now)) != nil
    }
    /// PAUSE-BLE: brings the Bluetooth subscriptions in line with the pause and the battery notification policy. Called
    /// on every non-audio pendant event, the light and battery ticks, foreground and every pause change. Cheap: it
    /// talks to the pendant only when something changes.
    private func applyCapturePolicy() {
        // A pause during a rest: connect so the pendant keeps nothing (connected with live audio off, 3.0.21 stores
        // nothing); a rule pause still discards whatever it stored meanwhile when it syncs.
        if pauseInForce && restingSince != nil { endRest("Paused; connecting so the pendant stores nothing") }
        guard connected else { return }
        notePauseTransition()
        applySyncOnly()
        applyBatteryNotifications()
        restIfDue()
    }
    /// A pause began or ended (a tap, a rule, or its deadline passing while the app slept).
    private func notePauseTransition() {
        let paused = pauseInForce
        guard paused != pauseApplied else { return }
        pauseApplied = paused
        pauseDrainTarget = nil; pauseDrained = false; pauseDrainSince = nil
        syncOnly.pauseChanged(at: scheduler.now)
        if paused {
            if legacyLiveLink, let firmware, OmiValues.supportsRing(firmware: firmware),
               let pause = pauses?.openPause(at: scheduler.now), pause.start >= connectedSince {
                legacyPauseOnLink = pause.id
            }
        } else {
            quietBaseline = scheduler.now
            if legacyLiveLink {
                if let pause = legacyPauseOnLink {
                    legacyPausesWithoutTrailingMargin.insert(pause)
                } else if let pause = pauses?.intervals.last, let end = pause.ringEnd, end > pause.start {
                    // Keep streaming through the ring's trailing discard margin, plus one second for its stamps.
                    restHeldForPauseUntil = end + CapturePauseInterval.ringMargin + 1_000
                }
            }
            legacyPauseOnLink = nil
        }
        guard custodyEnabled else { return }
        if !paused {
            // What the pendant recorded since the pause ended is not on the phone yet: hold closes until the read below
            // persists it (`settleTail` clears the hold; a failed read keeps it, the 2-hour cap bounds it). An INFO taken
            // in the pause saw none of that audio, so a read still in flight for it (the pause's final read, or a Sync
            // Now reading through it) must not settle the hold: only an INFO from now on can.
            tailInfo = nil; tailConnection = nil; try? persistence.setPendantBacklog(firstSeen: scheduler.now)
        }
        // Paused: one final read stores everything up to the pause. Ended: read what the pendant recorded meanwhile.
        custodyPollGeneration += 1; custodyPollScheduled = false
        syncNowAutomatically()
    }
    /// The final read of the pause persisted everything recorded before it, and what the pendant records now is dropped
    /// when read (R96). So no close needs to wait for the ring: release the tail and the backlog hold, which no poll
    /// would move until the pause ends (the last INFO may have seen paused records the drain does not read), and which
    /// would otherwise keep the conversation before the pause open (its recap waiting) for hours.
    private func pauseDrainFinished() {
        if !pauseDrained, let since = pauseDrainSince { pauseOverflowClaim = since }
        pauseDrained = true; tailInfo = nil
        try? persistence.updatePendantTail(.settled(from: nil))
    }
    /// A shorter cadence applies now (a mic check began): bring a later batch poll forward, so ring growth during the
    /// check is seen and a mic that woke is not mistaken for a ring that stopped.
    private func pollSoonerIfLater() {
        guard custodyPollScheduled, let due = custodyPollDue, due > scheduler.now + UInt64(currentRingPollSeconds * 1000) else { return }
        custodyPollScheduled = false; scheduleCustodyPoll()
    }
    /// Battery notifications wake the app every 5 s. They are on only while that wake is needed:
    /// - while kept audio arrives, and for `quietNotifyMilliseconds` after it (the conversation close and its recap);
    /// - during a pause until its final ring read is done, through a pause that ends on the clock, and through any pause
    ///   on older firmware, so capture restarts when it ends even if the app would otherwise be suspended;
    /// - never in sync-only mode (Record to Pendant First): nothing streams, the pendant keeps every record, and the
    ///   ring is read on screen, at each batch, and whenever iOS wakes the app.
    private var batteryNotificationsWanted: Bool {
        let paused = pauseInForce
        if paused {
            if audioUsesCustody && !pauseDrained { return true }
            if pauseEndsOnClock { return true }
            // Older firmware drops every frame while live audio is off, so audio after the pause is kept only once the
            // app runs again. A pause that ends off the clock (charging, Bluetooth, CarPlay, Shortcuts) needs this wake
            // too, or capture stays off until Recap is opened. One notification per 5 s, not 50 a second.
            if legacyLiveLink { return true }
        }
        // Sync-only (Record to Pendant First) on custody firmware: live audio is off, so no live frame wakes a suspended
        // app when the mic wakes, and the ring can only be seen growing by polling it. The pendant's 5 s notification is
        // the wake that runs the ring batches, so conversations close and get recaps with the screen off: on while not
        // paused. Paused, the rule below applies as everywhere else (ring reads set `lastPacketTime` here), so a pause
        // right after talking keeps the wake until the conversation before it has closed.
        if !paused && syncOnly.enabled && audioUsesCustody && syncOnly.fallback == nil && syncOnly.holds.isEmpty { return true }
        // A connect or the end of a pause starts the window too, unless paused: a pause records nothing to close.
        let active = max(lastPacketTime ?? 0, paused ? 0 : quietBaseline ?? 0)
        return scheduler.now < active + Self.quietNotifyMilliseconds
    }
    private func applyBatteryNotifications() {
        guard connected, powered, batteryReady, available.contains(OmiGATT.battery), !firmwareUpdateHeld, !firmwareUpdating else { return }
        if let retry = batteryRetryAt, scheduler.now < retry { return }
        let want = batteryNotificationsWanted
        guard batteryRequested != want else { return }
        batteryRequested = want; batteryRetryAt = nil
        if want { transport.subscribe(OmiGATT.battery) } else { transport.unsubscribe(OmiGATT.battery) }
        log("battery_notify", want ? "On" : "Off while nothing streams; the level is read on demand")
    }
    /// The pendant refused the last subscribe or unsubscribe. Forget it so the next check (5 s tick) asks again.
    private func liveRequestFailed(_ detail: String) {
        let wanted = liveRequested
        liveRequested = nil; liveRequestFailures += 1
        log("capture_error", "Live audio \(wanted == false ? "unsubscribe" : "subscribe") failed (\(liveRequestFailures)): \(detail)")
        if wanted == true && liveRequestFailures >= 3 {
            // Live audio is needed (a voice sample or a fallback) and keeps being refused: reconnect.
            liveRequestFailures = 0; primaryFailure("Live audio could not be turned on: \(detail)"); return
        }
        liveRetryAt = scheduler.now + 5_000
    }
    private func evaluateSyncOnly() {
        guard connected, syncOnly.engaged else { return }
        notePauseTransition()
        let now = scheduler.now
        // A batch poll whose timer the app slept through (main-queue timers do not run while suspended) runs on wake.
        if custodyPollScheduled, let due = custodyPollDue, now >= due {
            custodyPollGeneration += 1; custodyPollScheduled = false; syncNowAutomatically()
        }
        let silence = syncOnly.silenceRequired
        switch syncOnly.evaluate(at: now, paused: dropsLive(stampedAt: now)) {
        case .probeStarted?:
            pollSoonerIfLater()
            log("battery_saver_probe", "No new pendant audio for \(silence / 1000) s; live audio on to check the mic")
        case .probeEnded(let heard)?:
            log("battery_saver_probe", heard ? "Mic woke during the check; live audio off again" : "Mic asleep; live audio off again")
        case .ringResumed?:
            // Live frames are still the only copy until the fallback ends: store the held frame and flush, and give
            // a later stream a fresh id.
            flushHeldLive(); droppedLive = true
            syncOnly.endFallback()
            log("battery_saver_fallback", "Pendant storage is growing again; live audio off, recording reaches this iPhone through storage sync")
        case .fellBack(let reason)?:
            log("battery_saver_fallback", "Live audio back on for this connection: \(reason.detail)")
            if reason == .ringSilentWhileMicAwake {
                markGap(seconds: 0, detail: "Battery saver: \(reason.detail); some audio may be missing")
            }
        case nil: break
        }
        applySyncOnly()
    }
    /// Pendant events (battery every 5 s) also evaluate; this covers a quiet link.
    private func syncOnlyTick(_ token: Int) {
        scheduler.after(5) { [weak self] in
            guard let self, self.connected, token == self.syncOnlyTickGeneration, self.syncOnly.engaged else { return }
            self.evaluateSyncOnly(); self.syncOnlyTick(token)
        }
    }
    /// The ring poll interval now. Sync-only mode off screen polls in batches: at most `ringBatchSeconds` apart and
    /// never longer than a tenth of what the pendant ring holds (a record is about 0.1 s of audio), so a batch can
    /// never come near overwriting unread audio. Everything else keeps the 10 s poll.
    private var currentRingPollSeconds: TimeInterval {
        guard syncOnly.engaged, !syncOnly.wantsLive, appState() == "background" else { return Self.ringPollSeconds }
        let ringSeconds = ringCapacity.map { Double($0) * 0.1 } ?? 0
        return max(Self.ringPollSeconds, min(Self.ringBatchSeconds, ringSeconds / 10))
    }
    private func scheduleCustodyPoll() {
        guard custodyEnabled, !custodyPollScheduled, !(pauseDrained && pauseInForce) else { return }
        custodyPollScheduled = true
        custodyPollGeneration += 1
        let generation = custodyPollGeneration, connection = connectionGeneration
        let seconds = currentRingPollSeconds
        syncOnly.pollInterval = UInt64(seconds * 1000); custodyPollDue = scheduler.now + UInt64(seconds * 1000)
        scheduler.after(seconds) { [weak self] in
            guard let self, self.connected, self.connectionGeneration == connection,
                  self.custodyPollGeneration == generation else { return }
            self.custodyPollScheduled = false; self.syncNowAutomatically()
        }
    }
    /// `inBackground` (the checkpoints during DATA and at DONE): the audio flush runs on the progress lane just before
    /// the cursor save, so the main thread does not wait for queued frame writes and the sync.
    /// The flush covers every frame queued before it, so the cursor never leads written audio, and DONE still
    /// advances only after both commit. STOP and a lost connection flush here first, as before.
    private func flushRingProgress(finishingAt next: UInt64? = nil, inBackground: Bool = false) throws {
        if custodyFirmware { return } // Incomplete custody batches stay on the pendant; DONE publishes atomically.
        guard case .reading = ringState, next != nil || pendingRecords > 0, let device else { return }
        let flushLater = inBackground && ringDatabaseQueue != nil, readEpoch = persistence.ringReadEpoch
        if !flushLater {
            do { try persistence.flushRing() }
            catch { ringBlocked = true; throw error }
        }
        let checkpoint = max(nextRecord, storedThrough ?? nextRecord)
        pendingRecords = 0
        if next != nil { ringState = .saving; timeoutGeneration += 1 }
        let token = timeoutGeneration, read = ringReadGeneration
        // The writer lane is FIFO, including across reconnects. Audio was flushed above (or is flushed first on the
        // lane). During DATA we can keep accepting frames, but DONE must wait for the final commit before ADVANCE.
        try ringDatabase({ persistence in
            if flushLater {
                do { try persistence.flushRing(readEpoch: readEpoch) }
                catch { throw RingFlushFailure(underlying: error, duringData: next == nil) }
            }
            try persistence.saveCursor(checkpoint, for: device)
        }, current: { session in
            if next != nil { return session.timeoutGeneration == token }
            if case .reading = session.ringState { return session.ringReadGeneration == read }
            return false
        }) { session, _ in
            if let next { try session.finishRingRead(through: next) }
        }
    }
    /// Completion runs on main and is ignored after STOP, reset, or a newer READ. The write itself
    /// always runs so a reconnect cannot read an older cursor while audio from this read is durable.
    private func ringDatabase<Value>(_ work: @escaping (CapturePersistence) throws -> Value,
                                     current: @escaping (CaptureSession) -> Bool,
                                     then: @escaping (CaptureSession, Value) throws -> Void) throws {
        guard let ringDatabaseQueue else { try then(self, work(persistence)); return }
        let persistence = persistence
        ringDatabaseQueue.async { [weak self] in
            let result = Result { try work(persistence) }
            DispatchQueue.main.async { [weak self] in
                guard let self, current(self) else { return }
                do { try then(self, result.get()) }
                catch let failure as RingFlushFailure {
                    // As if thrown inline from the DATA (or DONE) notification that asked for the flush.
                    self.ringBlocked = true; self.ringFailure(failure.underlying, unexpected: failure.duringData)
                }
                catch { self.ringFailure(error) }
            }
        }
    }
    private func armRingTimeout() {
        timeoutGeneration += 1
        let now = scheduler.uptime
        ringTimeoutDeadline = now + Self.ringTimeoutMilliseconds
        scheduleRingTimeout(after: Self.ringTimeoutMilliseconds, due: ringTimeoutDeadline)
    }
    /// DATA notifications slide the deadline within the active READ generation instead of queueing one timer each.
    private func extendRingTimeout() {
        let elapsed = scheduler.uptime
        let deadline = elapsed + Self.ringTimeoutMilliseconds
        ringTimeoutDeadline = deadline
        let pending = ringTimeoutArmed.map {
            $0.generation == timeoutGeneration && $0.connection == connectionGeneration
                && $0.due + Self.ringTimeoutMilliseconds >= elapsed
                && $0.due <= deadline
        } ?? false
        if !pending { scheduleRingTimeout(after: Self.ringTimeoutMilliseconds, due: deadline) }
    }
    private func scheduleRingTimeout(after milliseconds: UInt64, due: UInt64) {
        ringTimeoutToken &+= 1
        let token = ringTimeoutToken, generation = timeoutGeneration, connection = connectionGeneration
        ringTimeoutArmed = (generation, connection, due)
        scheduler.after(Double(milliseconds) / 1000) { [weak self] in
            guard let self, self.ringTimeoutToken == token else { return }
            self.ringTimeoutArmed = nil
            guard self.connected, self.timeoutGeneration == generation, self.connectionGeneration == connection else { return }
            let elapsed = self.scheduler.uptime
            let deadline = self.ringTimeoutDeadline
            // A callback armed before DATA moved the deadline must yield on a fresh turn before stopping,
            // even when uptime has already passed the new deadline (a queued DATA packet may run next).
            if due < deadline || elapsed < deadline {
                let remaining = elapsed < deadline ? deadline - elapsed : 0
                let nextDue = elapsed < deadline ? deadline : elapsed
                self.scheduleRingTimeout(after: remaining, due: nextDue)
                return
            }
            self.ringFailure(CaptureOperationError(detail: "Pendant storage reply timed out"))
        }
    }
    private func scheduleRingRetry(after seconds: TimeInterval, blocksManual: Bool = false) {
        retryGeneration += 1
        let generation = retryGeneration, connection = connectionGeneration
        retryWaiting = blocksManual
        scheduler.after(seconds) { [weak self] in
            guard let self, self.connected, self.retryGeneration == generation, self.connectionGeneration == connection else { return }
            self.retryWaiting = false; self.syncNowAutomatically()
        }
    }
    private func stopRing(sendStop: Bool = true, unexpected: Bool = false) {
        let active: Bool
        if case .idle = ringState { active = false } else { active = true }
        do { try flushRingProgress() } catch { ringBlocked = true; fail("Ring storage failed: \(error)") }
        if sendStop && (active || (unexpected && !unexpectedStopped)) {
            if unexpected {
                // A deliberate retry is a new active transaction, even if this
                // connection already stopped an earlier idle burst.
                if active { unexpectedStopped = false }
                unexpectedStopOwed = true
                deliverOwedUnexpectedStop()
            } else if powered && available.contains(OmiGATT.storageControl) {
                transport.write(RingProtocol.stop(), to: OmiGATT.storageControl)
                unexpectedStopped = true
            }
        }
        ringState = .idle; parser = RingStreamParser(); custodyRecords.removeAll(); pendingRecords = 0; timeoutGeneration += 1
        infoCheckpointPending = false
    }
    private func deliverOwedUnexpectedStop() {
        guard unexpectedStopOwed, !unexpectedStopped, connected, powered,
              available.contains(OmiGATT.storageControl) else { return }
        transport.write(RingProtocol.stop(), to: OmiGATT.storageControl)
        unexpectedStopOwed = false; unexpectedStopped = true
    }
    private func flushHeldLive() {
        do {
            if let frame = assembler.finishSingleNotification() {
                try storeLive(frame, at: heldTimestamp ?? scheduler.now, paused: heldPaused ?? dropsLive(stampedAt: scheduler.now))
            }
            heldPaused = nil
            try persistence.flushLive()
        } catch { liveCoverage.reset(); storageBlocked = true; fail("Live storage failed: \(error)") }
    }
    private func liveStorageFailure(_ error: Error) {
        liveCoverage.reset() // R1: live frames may not be on disk, so they prove nothing about the ring.
        guard !storageBlocked else { return }
        storageBlocked = true; quietGeneration += 1; refreshPendantLight()
        if legacyLiveLink && pauseInForce {
            fail("Live storage failed: \(error)")
            return
        }
        disconnectForLiveStorageFailure(error)
    }
    private func disconnectForLiveStorageFailure(_ error: Error) {
        fail("Live storage failed · pendant keeps audio while disconnected: \(error)")
        transport.disconnect()
    }
    private func primaryFailure(_ detail: String) {
        guard !primaryFailed else { return }
        primaryFailed = true; refreshPendantLight()
        fail(detail)
        transport.disconnect()
    }
    /// True when a "not now" reply may be retried quietly. Five in a row become an ordinary failure, so a pendant
    /// that is never ready still reaches the backoff and, eventually, the owner.
    private func quietRingRetry(_ detail: String) -> Bool {
        ringQuietRetries += 1
        log("ring_retry", detail)
        guard ringQuietRetries > 5 else { return true }
        ringQuietRetries = 0
        ringFailure(CaptureOperationError(detail: detail + "; still not ready after 5 tries"))
        return false
    }
    private func saveLastSync() {
        ringRetryFailures = 0; ringQuietRetries = 0; ringFailingSince = nil; lastSyncError = nil
        lastSync = scheduler.now
        // A ring retry is self-healing. Do not leave its old failure driving the
        // Home banner after a later INFO/ACK/DONE proves the sync is healthy.
        if warning?.hasPrefix("Offline audio sync failed") == true { warning = nil }
        if let device { preferences.set(Double(scheduler.now), forKey: "capture.lastSync.\(device)") }
    }
    private func ringFailure(_ error: Error, unexpected: Bool = false, advancesBackoff: Bool = true) {
        firmwareSyncFailureRevision += 1
        // An INFO saw audio no read has persisted: hold closes until a read does (the 2-hour cap still bounds it),
        // and treat the next read as a connection's first, so the hold stays through every retry. An INFO that finds
        // the ring empty clears it.
        if tailInfo != nil && !(pauseDrained && pauseInForce) { try? persistence.setPendantBacklog(firstSeen: scheduler.now); tailConnection = nil }
        stopRing(unexpected: unexpected)
        advanceAckOwed = false; ringQuietRetries = 0
        lastSyncError = "\(error)"
        log("capture_error", "\(error)")
        let since = ringFailingSince ?? scheduler.now
        ringFailingSince = since
        // Unsynced audio stays on the pendant and every retry is automatic, so a failure is a status, not a
        // warning, until it has lasted long enough that the pendant's storage could fill.
        let persistent = scheduler.now >= since + Self.ringFailureWarningDelay
        if connected {
            let delays: [TimeInterval] = [30, 60, 120]
            let failure = advancesBackoff ? ringRetryFailures : 0
            let delay = delays[min(failure, delays.count - 1)]
            let retry = Date(timeIntervalSince1970: Double(scheduler.now) / 1000 + delay)
                .formatted(date: .omitted, time: .shortened)
            storageStatus = "Sync retrying at \(retry)"
            if persistent {
                warning = "Offline audio sync failed for over 30 minutes; Recap keeps retrying. Unsynced audio stays on the pendant."
            }
            scheduleRingRetry(after: delay)
            if advancesBackoff { ringRetryFailures = min(ringRetryFailures + 1, delays.count) }
            warnIfStorageStuck()
        } else {
            storageStatus = "Sync stopped · stored progress retained"
            if persistent {
                warning = "Offline audio sync failed for over 30 minutes; keep the pendant near your iPhone. Unsynced audio stays on the pendant."
            }
        }
    }
    /// Busy for `storageStuckDelay` with no INFO reply since.
    private var storageStuckNow: Bool { storageBusySince.map { scheduler.now >= $0 + Self.storageStuckDelay } ?? false }
    /// A busy reply (status 9): starts the stuck-storage clock if it is not running.
    private func noteStorageBusy() { if storageBusySince == nil { storageBusySince = scheduler.now } }
    /// The pendant answered INFO: its storage works again, so a stuck-storage status and warning go.
    private func storageAnswered() {
        storageBusySince = nil
        if warning == Self.storageStuckWarning { warning = nil }
    }
    /// Busy for `storageStuckDelay` with no INFO reply: retries keep running, but only a restart of the pendant clears
    /// it, so say so plainly.
    private func warnIfStorageStuck() {
        guard storageStuckNow, let since = storageBusySince else { return }
        storageStatus = Self.storageStuck
        if warning != Self.storageStuckWarning { warning = Self.storageStuckWarning; log("storage_stuck", "Storage busy since \(since)") }
    }
    private func fail(_ detail: String) { warning = detail; log("capture_error", detail) }
    private func log(_ kind: String, _ detail: String, reportFailure: Bool = true) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("capture_log", cost, scheduleFlush: false) }
        persistence.recordDiagnostic(CaptureEvent(unixMilliseconds: scheduler.now, kind: kind, detail: detail, appState: appState())) { [weak self] error in
            if reportFailure { self?.warning = "Event log could not be saved: \(error)" }
        }
    }
    private func refreshDay() {
        let now = scheduler.now, calendar = Calendar.current
        if dayRange.contains(now), calendar == dayCalendar { return }
        let date = Date(timeIntervalSince1970: Double(now) / 1000)
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        dayCalendar = calendar
        if let interval = calendar.dateInterval(of: .day, for: date) {
            dayRange = Self.wallMilliseconds(interval.start)..<max(Self.wallMilliseconds(interval.start), Self.wallMilliseconds(interval.end))
        } else { dayRange = 0..<0 }
        let key = "\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)"
        guard key != dayKey else { return }
        saveFramesToday() // The count so far belongs to the day that is ending.
        dayKey = key
        objectWillChange.send(); framesToday = preferences.integer(forKey: "capture.frames.\(key)")
        gapCount = preferences.integer(forKey: "capture.gaps.\(key)")
        longestGap = preferences.double(forKey: "capture.longest.\(key)")
    }
    private static func wallMilliseconds(_ date: Date) -> UInt64 { UInt64(max(0, date.timeIntervalSince1970 * 1000)) }
    /// Whether a frame stamped `timestamp` falls on today's date, as of the last `refreshDay()`.
    private func isToday(_ timestamp: UInt64) -> Bool {
        guard dayRange.isEmpty else { return dayRange.contains(timestamp) }
        return Calendar.current.isDate(Date(timeIntervalSince1970: Double(timestamp) / 1000), inSameDayAs: Date(timeIntervalSince1970: Double(scheduler.now) / 1000))
    }
    private func countFrame(at timestamp: UInt64) { countFrames(at: CollectionOfOne(timestamp)) }
    /// One day check and at most one change announcement per batch, however many frames it holds.
    private func countFrames<Times: Sequence>(at timestamps: Times) where Times.Element == UInt64 {
        refreshDay()
        let today = timestamps.reduce(0) { $0 + (isToday($1) ? 1 : 0) }
        guard today > 0 else { return }
        framesToday += today; framesUnsaved = true
        guard !metricsScheduled else { return }; metricsScheduled = true
        scheduler.after(1) { [weak self] in
            guard let self else { return }; self.metricsScheduled = false
            self.objectWillChange.send()
            if self.framesSavedAt.map({ self.scheduler.uptime >= $0 + Self.framesSaveMilliseconds }) ?? true { self.saveFramesToday() }
        }
    }
    private func saveFramesToday() {
        guard framesUnsaved, !dayKey.isEmpty else { return }
        framesUnsaved = false; framesSavedAt = scheduler.uptime
        preferences.set(framesToday, forKey: "capture.frames.\(self.dayKey)")
    }
    /// A record is 440 payload bytes of 20 ms Opus frames (about 5 at the pendant's usual bitrate), so about 0.1 s.
    static func overwrittenSeconds(records: UInt64) -> TimeInterval { Double(records) * 0.1 }
    /// The pendant's counter is lifetime (it survives reboots and only a ring clear resets it). With no saved value for
    /// this device (a fresh install, a reinstall that lost its data, a re-paired pendant) the counter is adopted as the
    /// baseline: drops from before this install were never this install's to report.
    private func noteRingDrops(_ info: RingProtocol.Info, previous: UInt64?) -> (event: CaptureEvent?, records: UInt64) {
        overflowCheck = nil
        if let previous, info.dropped > previous {
            let records = info.dropped - previous
            if custodyFirmware, pauseOverflowClaim != nil, info.readSequence < info.writeSequence {
                // Overwritten after a drained pause: judged by the oldest record that survived.
                overflowCheck = (start: info.readSequence, dropped: info.dropped, records: records)
            } else {
                return (ringOverflowEvent(records), records)
            }
        } else if previous == nil, info.dropped > 0 {
            log("ring_overflow_baseline", "Pendant reports \(info.dropped) records overwritten before this install; not counted as a gap")
        }
        return (nil, 0)
    }
    private func ringOverflowEvent(_ records: UInt64) -> CaptureEvent {
        let seconds = Self.overwrittenSeconds(records: records)
        let detail = "Ring overflow: \(records) records overwritten (about \(Int(seconds.rounded())) s of audio)"
        return CaptureEvent(unixMilliseconds: scheduler.now, kind: "capture_gap", detail: detail, appState: appState())
    }
    private func markRingOverflow(_ detail: String, records: UInt64) {
        markGap(seconds: Self.overwrittenSeconds(records: records), detail: detail, logEvent: false)
        warning = detail; lossWarnedAt = scheduler.now
    }
    /// A ring overflow found after a drained pause. The pendant overwrites its oldest unread records, and everything
    /// unread after the drain was written after the drain's INFO, which the pause covered. When the oldest record
    /// that survived carries a UTC stamp inside the same pause (the R96 interval and margin), every overwritten record
    /// lies between the two, inside that pause, and would have been dropped when read: no gap, no warning. Anything
    /// else (no UTC, a stamp outside the pause, a pause no longer on file) is reported as a loss, as before.
    private func ringOverflowChecked(_ check: (start: UInt64, dropped: UInt64, records: UInt64), firstSurviving stamp: UInt64?) throws {
        guard let device else { return }
        overflowCheck = nil
        let claim = pauseOverflowClaim
        let pause = claim.flatMap { claim in pauses?.intervals.first { $0.id == claim.pause } }
        if let claim, let pause, let stamp, pause.dropsRingRecord(stampedAt: claim.time), pause.dropsRingRecord(stampedAt: stamp),
           pause.placeRetention?.keepsAudio(from: claim.time, through: stamp) != true,
           chargingSightAllows(pause, from: claim.time, through: stamp) {
            log("ring_overflow_paused", "Pendant overwrote \(check.records) records recorded while paused; nothing kept was lost")
        } else {
            let event = ringOverflowEvent(check.records)
            try persistence.record(event)
            let detail = Self.overflowWarning(event.detail, gap: warning)
            rememberLoss(detail, device: device)
            markRingOverflow(detail, records: check.records)
        }
        try persistence.saveDroppedCount(check.dropped, for: device)
    }
    static let overflowWarningSeconds: UInt64 = 3_600
    /// The loss stays in the capture log and the day's gap count; the sheet stops warning once the pendant has been
    /// caught up and the loss is an hour old, so a loss found in this INFO is never cleared by it. A freed-records
    /// warning with no loss recorded in this connection is stale and clears as soon as the ring is empty.
    private func clearSettledLossWarning() {
        guard let current = warning,
              current.hasPrefix("Ring overflow") || current.hasPrefix("Irrecoverable ring records") else { lossWarnedAt = nil; return }
        if let raised = lossWarnedAt {
            guard scheduler.now >= raised + Self.overflowWarningSeconds * 1000 else { return }
        } else if !current.hasPrefix("Irrecoverable ring records") { return }
        warning = nil; lossWarnedAt = nil
        if let device { preferences.removeObject(forKey: Self.lossWarningKey(device)) }
    }
    static func lossWarningKey(_ device: UUID) -> String { "capture.lossWarning.\(device)" }
    private func rememberLoss(_ detail: String, device: UUID) {
        preferences.set(["detail": detail, "at": Double(scheduler.now)], forKey: Self.lossWarningKey(device))
    }
    /// A loss found in the last hour is shown again after a relaunch or reconnect, which start with no warning.
    private func restoreRememberedLoss(device: UUID) {
        guard warning == nil, let saved = preferences.dictionary(forKey: Self.lossWarningKey(device)),
              let detail = saved["detail"] as? String, let at = saved["at"] as? Double, at >= 0 else { return }
        let raised = UInt64(at)
        guard raised <= scheduler.now, scheduler.now < raised + Self.overflowWarningSeconds * 1000 else {
            preferences.removeObject(forKey: Self.lossWarningKey(device)); return
        }
        warning = detail; lossWarnedAt = raised
    }
    private func markGap(seconds: TimeInterval, detail: String, logEvent: Bool = true) {
        refreshDay(); gapCount += 1; longestGap = max(longestGap, seconds)
        preferences.set(gapCount, forKey: "capture.gaps.\(dayKey)"); preferences.set(longestGap, forKey: "capture.longest.\(dayKey)")
        if logEvent { log("capture_gap", detail) }
    }
}

private struct CaptureOperationError: Error, CustomStringConvertible { let detail: String; var description: String { detail } }

// MARK: SCH recording rules
/// Rule pauses are ordinary `capture_pause` rows (source `control`, until resumed), so live drops, ring discards
/// and gap accounting treat them exactly like a manual pause. Unlike a manual pause they are allowed while the
/// pendant is away: ring audio stamped inside the pause is then discarded when it syncs.
extension CaptureSession: RulePauseTarget {
    func rulesOpenPause(at time: UInt64) -> CapturePauseInterval? { pauses?.openPause(at: time) }
    func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool) -> Int64? {
        rulesPause(at: time, length: length, heldByCharging: heldByCharging, feedback: feedback, placeRetention: nil)
    }
    func rulesPause(at time: UInt64, length: CapturePauseLength, heldByCharging: Bool, feedback: Bool,
                    placeRetention: CapturePlaceRetention?) -> Int64? {
        guard let pauses else { return nil }
        do {
            guard let interval = try pauses.pause(length: length, source: .control, now: time, placeRetention: placeRetention) else { return nil }
            if heldByCharging { chargingSight.pauseOpened(interval.id) }
            pauseRevision += 1; log("capture_paused", "start \(interval.start) end \(interval.deadline.map(String.init) ?? "none") by rule")
            if feedback { playHaptic([2], enabledKey: "pendant.haptic.pauseResume") }
            applyCapturePolicy()
            return interval.id
        } catch { log("capture_error", "Rule pause not saved: \(error)"); return nil }
    }
    func rulesUpdatePlaceRetention(_ id: Int64, _ retention: CapturePlaceRetention) {
        do { try pauses?.updatePlaceRetention(id, retention) }
        catch { log("capture_error", "Place pause evidence not saved: \(error)") }
    }
    func rulesPauseHeldByCharging(_ id: Int64) { chargingSight.pauseOpened(id) }
    func rulesPauseHeldByBattery(_ id: Int64) { batterySight.pauseOpened(id) }
    /// RUL-C: a When rule's Bookmark. Written whether or not the pendant is near: the row marks a wall time, and the
    /// conversation that later covers it is bookmarked.
    @discardableResult
    func rulesBookmark(at time: UInt64) -> Bool {
        do { try persistence.bookmark(at: time, label: "Rule"); log("bookmark", "Rule at \(time)"); return true }
        catch { log("capture_error", "Rule bookmark not saved: \(error)"); return false }
    }
    @discardableResult
    func rulesEnd(at time: UInt64, feedback: Bool) -> Bool {
        guard let pauses else { return false }
        do {
            guard let interval = try pauses.resume(now: time) else { return false }
            pauseRevision += 1; log("capture_resumed", "start \(interval.start) resumed \(interval.resumedAt ?? interval.start) by rule")
            if feedback { playHaptic([1, 1], enabledKey: "pendant.haptic.pauseResume") }
            applyCapturePolicy()
            return true
        } catch { log("capture_error", "Rule resume not saved: \(error)"); return false }
    }
}

/// A ring audio flush that failed on the progress lane (`flushRingProgress(inBackground:)`): blocks the ring as an
/// inline flush failure does.
private struct RingFlushFailure: Error { let underlying: Error; let duringData: Bool }

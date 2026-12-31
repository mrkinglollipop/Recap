import Foundation
import Combine
import CryptoKit
import GRDB
#if canImport(UIKit)
import UIKit
#endif

/// One serial, restartable mirror worker. Receipts contain IDs/hashes, never a second text store.
@MainActor final class MirrorUploader: ObservableObject {
    static let shared: MirrorUploader? = {
        guard AccountConfiguration.enabled, case .success(let storage) = RecapStorage.shared else { return nil }
        return MirrorUploader(database: storage.database, audioRoot: storage.root, offScreenReadInterval: MirrorUploader.offScreenReads,
                              onScreenReadInterval: MirrorUploader.onScreenReads, wholeLibraryReadInterval: MirrorUploader.wholeLibraryReads)
    }()
    /// Battery: off screen, a whole-library read runs at most this often. While the pendant records, a change lands every
    /// few seconds (each ring read registers a capture file), and each read covers every recap with its transcript. Health
    /// does not wait for it and needs no such read: it is read and sent on its own (server staleness mark: 15 minutes).
    /// Audio chunks keep going meanwhile, each checked against the database for its own recap.
    static let offScreenReads: TimeInterval = 480
    /// Smoothness: on screen, a whole-library read runs at most this often. Frequent commits during catch-up can
    /// otherwise trigger back-to-back reads that compete with scrolling. On screen the mirror may lag the phone by
    /// this much; the same rules as off screen keep a stale snapshot from uploading recap text, account sets or profiles.
    static let onScreenReads: TimeInterval = 60
    /// BAT3: a change-triggered read rebuilds only the recaps commits touched (`MirrorDirty`), reusing the last read's
    /// documents for the rest. A whole-library read still runs at least this often while reads keep coming. Off screen,
    /// a change that names no recap waits for that read; on screen the read runs at once.
    static let wholeLibraryReads: TimeInterval = 1800
    private struct State: Codable {
        var enabled = false
        var clearing = false
        var paused = false
        var backfill: Set<String> = []
        var receipts: [String: String] = [:]
        /// Conversations acknowledged only with the legacy schema on an older server.
        /// Retained separately so Retry can send their complete connector fields after an upgrade.
        var downgradedReceipts: Set<String>? = nil
        var includeAudio: Bool? = nil // nil migrates MCP3 receipts to the default-on choice.
        var audio: [String: MirrorAudio.Receipt]? = nil
        /// PRF1 slice 5: person and pet documents sent, by person id ("" while a PUT is in flight). nil before profiles.
        var profiles: [String: String]? = nil
        var accountProjection: String? = nil
        /// Switching on back-fills conversations up to this id. Kept until a read applies it, so a relaunch still back-fills.
        var backfillThrough: Int64? = nil
    }
    @Published private(set) var includeAudio = true
    @Published private(set) var enabled = false
    @Published private(set) var clearing = false
    @Published private(set) var paused = false
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var writerClaimRequired = false
    @Published private(set) var changingWriter = false
    @Published private(set) var currentActivity: String?
    @Published private(set) var backfillFraction = 0.0
    @Published private(set) var estimatedSecondsRemaining: TimeInterval?
    /// Seconds per acknowledged unit, kept apart because a 2-minute audio chunk takes far longer than a recap's text.
    private var textPace: TimeInterval?
    private var chunkPace: TimeInterval?
    private var unitStarted: Date?
    private let audioRoot: URL?
    private var audio: [String: MirrorAudio.Recording] = [:]
    /// SRVAUD1: recaps whose audio the Recap server plays from its own recordings; this iPhone makes no copy of them.
    private var serverAudio: Set<String> = []
    private var synchronizedUploads: Set<String> = []
    private let database: RecapDatabase
    private let http: any AccountHTTPTransport
    private var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    private let defaults: UserDefaults
    private let sleep: (TimeInterval) async throws -> Void
    /// Heat and battery for audio export (`MirrorExportPolicy`); injectable so tests never read the device.
    private let exportConditions: @MainActor () -> MirrorExportPolicy.Conditions
    private let clock: () -> Date
    /// When the last chunk export (decode and encode) ended; at fair heat the next one waits after it.
    private var lastExportEnded: Date?
    /// Off screen on battery: when the oldest audio still waiting to export started waiting. Cleared once
    /// nothing is left to export.
    private(set) var exportWaitingSince: Date?
    /// Why the next chunk waits, while audio is ready but may not export yet; nil otherwise.
    private(set) var exportWait: MirrorExportPolicy.Reason?
    /// This pass's export decision for the drain's idle branch, which schedules the next look.
    private var exportDecision: MirrorExportPolicy.Decision?
    /// When the pending `audioWake` fires.
    private var audioWakeDue: Date?
    /// The last time each wait reason was logged, for the log line's rate limit.
    private var exportWaitLogged: [MirrorExportPolicy.Reason: Date] = [:]
    private let conditionObservers = MirrorConditionObservers()
    private var state = State()
    private var session: AccountSession?
    private var documents: [String: Data] = [:]
    private var extendedSemanticRanges: [String: ClosedRange<Int64>] = [:]
    private var processed: Set<String> = []
    private var profileDocuments: [String: Data] = [:]
    private var accountProjection: Data?
    /// The server has no profile routes yet (an older server). Profiles wait; recaps keep uploading.
    private var profilesUnsupported = false
    /// The account endpoint is a connector addition. An older server may not expose it yet.
    private var accountProjectionUnsupported = false
    /// An earlier server accepts connector fields but lacks the explicit semantic opt-in.
    private var semanticOptInUnsupported = false
    /// A server without #626 (migration 028) rejects only `calendar`: drop that one field, keep folders, rules and health.
    private var calendarUnsupported = false
    /// The read time of `documents` and `accountProjection`, sent as `projection_updated_at`.
    private var projectionGeneration: Int64 = 0
    /// Health travels on its own route (`PUT /v1/mirror/health`): read with each refresh, outside `readAll`, and
    /// sent when its counts change or, because its ages change with the clock alone, once per `healthInterval`
    /// (under the server's 15-minute staleness mark).
    private let healthInterval: TimeInterval
    private var health: Data?
    /// The content hash (ages left out) of the health the server last accepted; nil sends the next one.
    private var healthSent: String?
    private var healthSentAt = Date.distantPast
    private var healthUnsupported = false
    private var healthWake: Task<Void, Never>?
    private var healthRefreshTask: Task<Void, Never>?
    private var healthRefreshToken = 0
    private var healthReadTicket = 0
    private var appliedHealthTicket = 0
    /// Observes only that the recaps may have changed, while the mirror is on. Reading them is `refresh`'s job.
    private var observation: Task<Void, Never>?
    /// True once `observation` has delivered its initial value, proving GRDB's observer is live for this session.
    private var observationReady = false
    /// Coalesced writer-registration task for `changeTables`, so no read begins before the writer observes commits.
    private var changeTablesTask: Task<Void, Never>?
    /// Queued observer setup task launched by `observeChanges()`, awaited in tests.
    private var observerSetup: Task<Void, Never>?
    /// Finding 2: a read widened the observed region; block all uploads from that snapshot until a full rebuild runs.
    private var widenedPendingRebuild = false
    /// Battery diagnostic: the watched tables written since the last read, marked on each `mirror_read.change`.
    /// BAT4: owned by the database, which adds it as it opens when the mirror kept a journal last launch.
    private var changeTables: MirrorChangeTables { database.mirrorChanges }
    /// BAT4: the last applied read, saved on disk so a relaunch rebuilds only what changed (nil: in-memory database).
    private let checkpoint: MirrorReadCheckpoint?
    private var checkpointIdentity: MirrorReadCheckpoint.Identity?
    /// BAT4: bind picked up a saved read; its read rebuilds only what changed since (one read).
    private var resumedSavedRead = false
    /// BAT4: bind reads that picked up a saved read instead of reading the whole library, for tests.
    private(set) var resumedReads = 0
    /// At most one read per `changeDelay` for a burst of changes.
    private var changeWake: Task<Void, Never>?
    private let changeDelay: TimeInterval
    /// Off screen, at most one whole-library read per this interval (0: no limit).
    private let offScreenReadInterval: TimeInterval
    /// On screen, at most one whole-library read per this interval (0: no limit, `changeDelay` alone applies).
    private let onScreenReadInterval: TimeInterval
    /// The spacing between whole-library reads for where Recap is now.
    private var readInterval: TimeInterval { exportConditions().onScreen ? onScreenReadInterval : offScreenReadInterval }
    /// When the last whole-library read started.
    private var lastLibraryRead: Date?
    /// When the last whole-library read failed: the work loop waits out the retry backoff instead of re-reading per item.
    private var lastReadFailure: Date?
    /// `changeSignals` when the last read was applied: while it still matches, no commit has been seen since that read.
    private var readAppliedAtSignal: Int?
    /// `changeSignals` when the applied read started. While it still matches, no commit has been seen since that read
    /// began, so the snapshot holds every commit. Account sets and profiles, which no per-item database check guards,
    /// upload off screen only then; a commit during the read waits for the next one (release review #583).
    private var readStartedAtSignal: Int?
    /// Non-consuming `MirrorChangeTables.relevantCommitRevision` captured atomically with dirty state before the read opened; nil if region widened.
    private var readStartedAtRevision: UInt64?
    /// Writer-serialized `MirrorChangeTables.relevantCommitRevision` observed when the applied read finished.
    private var readAppliedAtRevision: UInt64?
    /// Off screen inside the wait, the database disagreed with this snapshot about a recap's audio: no audio is sent
    /// until the next read applies, so the worker neither reads the library for it nor retries it in a loop.
    private(set) var audioHeldForRead = false
    /// The database may have changed since `documents` was read.
    private var stale = true
    /// Hashes of the applied recap documents, using the same digest as the durable upload receipt.
    private var documentDigests: [String: String] = [:]
    private var audioFingerprints: [String: String] = [:]
    /// Reads apply in the order they started, so a slow older read can't overwrite a newer one.
    private var readTicket = 0
    private var appliedTicket = 0
    /// SYN-1: a library read has been applied since `bind`. Until then `documents`, `audio` and `profileDocuments` are
    /// bind's empty placeholders, not the library, so no delete may reconcile against them: every receipt would look
    /// deleted and the whole mirror would be wiped. Deletes wait for a real read; a stale one is fine (a later read
    /// catches what changed since).
    private(set) var libraryLoaded = false
    /// A read in flight may hold changes `stale` no longer shows; the worker waits for a read of its own.
    /// Counts reads asked for and not finished, including ones waiting their turn (`readRunning`).
    private(set) var readsInFlight = 0
    /// JANK1: one library read runs at a time. A bind, screen or worker read that overlaps another waits for its
    /// result, then builds on it, so it usually reads only what changed instead of scanning the entire library.
    private var readRunning = false
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    /// Change notifications received, for tests.
    private(set) var changeSignals = 0
    /// Change observation values checked, including ones judged outside the read's region, for tests.
    private(set) var changeChecks = 0
    /// Whole-library reads started, for tests: an audio chunk is checked with one recap's read instead. BAT3: counts
    /// partial reads too (`partialReads`), which read the library list but rebuild only the recaps that changed.
    private(set) var libraryReads = 0
    /// BAT3: reads that rebuilt only the recaps commits touched, for tests.
    private(set) var partialReads = 0
    /// BAT3: recaps rebuilt by the last applied read, for tests.
    private(set) var lastRebuilt = 0
    /// BAT3: the last applied read's per-recap results; nil until a whole-library read is applied (and after `bind`, switching
    /// off, a failed or discarded read): the next read then reads the whole library.
    private var readCache: MirrorDocument.Cache?
    /// BAT3: what commits since `readCache` was read may have touched, taken from `changeTables` as each read starts.
    private var dirty = MirrorDirty(full: true)
    /// BAT3: when the last whole-library read that was applied started.
    private var lastWholeLibraryRead: Date?
    /// 0: every read reads the whole library (no partial reads).
    private let wholeLibraryInterval: TimeInterval
    /// BAT3: off screen, a change that named no recap waits for the whole-library read this wakes when the interval ends.
    private var wholeLibraryWake: Task<Void, Never>?
    /// Why a whole-library read ran. It goes on the `mirror_read.<reason>` heat mark, so the server can tell which
    /// caller reads the library off screen. Fixed names only, never a recap or its contents.
    enum ReadReason: String {
        /// Sign-in or relaunch.
        case bind
        /// The change observation's wake after a burst of commits.
        case change
        /// The work loop, before it uploads from a stale snapshot.
        case worker
        /// The database disagreed with the snapshot about an exported audio chunk's recap.
        case chunk
        /// The database says a recap about to upload is gone or private.
        case confirm
        /// Claude's feed applied a change.
        case feed
        /// Recap came on screen.
        case screen
        /// Any other explicit request.
        case request
    }
    /// Release review L3: reads that failed in a row. A persistent read error (a corrupt row) backs off instead of
    /// re-reading the whole library every `changeDelay` all day; a successful read resets it.
    private(set) var readFailures = 0
    var observingChanges: Bool { observation != nil }
    var changePending: Bool { changeWake != nil }
    /// Seconds the pending change wake waits before reading (tests check the off-screen wait without sleeping).
    private(set) var changeWakeDelay: TimeInterval?
    private var worker: Task<Void, Never>?
    private var audioWake: Task<Void, Never>?
    private enum Item: Hashable { case clear, delete(String), text(String), audio(String), profile(String), account, health }
    private struct ItemFailure {
        var count: Int
        var message: String
    }
    private var itemFailures: [Item: ItemFailure] = [:]
    private var retryTasks: [Item: Task<Void, Never>] = [:]
    private var generation = 0
    private var workerGeneration = 0
    private var consentGeneration = 0
    func askSearchConsent(for session: AccountSession) -> Int? {
        guard self.session == session, state.enabled, !state.clearing, !writerClaimRequired, !semanticOptInUnsupported else { return nil }
        return consentGeneration
    }
    private var refused = false
    /// The app keeps audio export at background priority so it yields to live transcription.
    /// Timing-bound tests raise it: on a loaded test host, background work can starve for 30 s or more.
    private let exportPriority: TaskPriority
    /// JANK1: the library read runs at utility priority, enforced (`PriorityWork`), so it never takes the screen's cores.
    /// Timing-bound tests raise it like `exportPriority`: with test classes running in parallel on one host, an enforced
    /// utility read can wait past their few-second windows.
    private let readPriority: TaskPriority
    init(database: RecapDatabase, http: any AccountHTTPTransport = AccountURLSession(), readPriority: TaskPriority = .utility,
         baseURL: URL? = nil, defaults: UserDefaults = .standard, audioRoot: URL? = nil,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         exportConditions: @escaping @MainActor () -> MirrorExportPolicy.Conditions = { MirrorUploader.liveExportConditions() },
         clock: @escaping () -> Date = { Date() }, notifications: NotificationCenter = .default,
         exportPriority: TaskPriority = .background, changeDelay: TimeInterval = 5, healthInterval: TimeInterval = 600,
         offScreenReadInterval: TimeInterval = 0, onScreenReadInterval: TimeInterval = 0, wholeLibraryReadInterval: TimeInterval = 0) {
        self.readPriority = readPriority
        self.audioRoot = audioRoot; self.exportPriority = exportPriority; self.changeDelay = changeDelay; self.healthInterval = healthInterval
        self.offScreenReadInterval = offScreenReadInterval; self.onScreenReadInterval = onScreenReadInterval
        self.wholeLibraryInterval = wholeLibraryReadInterval
        self.database = database; self.http = http; self.pinnedBaseURL = baseURL; self.defaults = defaults; self.sleep = sleep
        self.exportConditions = exportConditions; self.clock = clock
        checkpoint = MirrorReadCheckpoint(database: database)
        observeConditions(notifications)
    }
    /// The iPhone's heat, screen, power and recording now. An unknown battery state counts as the charger,
    /// as in `HeavyWorkPacing` (a simulator reports none).
    static func liveExportConditions() -> MirrorExportPolicy.Conditions {
        let info = ProcessInfo.processInfo
        #if canImport(UIKit)
        let device = UIDevice.current
        // Without monitoring the state and level read as unknown.
        device.isBatteryMonitoringEnabled = true
        let charging = device.batteryState != .unplugged, level = device.batteryLevel
        let onScreen = UIApplication.shared.applicationState == .active
        #else
        let charging = true, onScreen = true, level: Float = -1
        #endif
        return .init(thermal: info.thermalState, onScreen: onScreen,
                     power: .init(charging: charging, lowPower: info.isLowPowerModeEnabled, batteryLevel: level),
                     recording: !CaptureStore.openFileURLs.isEmpty)
    }
    /// Audio that waits for heat, power, a recording or the screen resumes as soon as that changes,
    /// without waiting for an unrelated wake. The timed look in `wakeAudioLater` is the fallback.
    private func observeConditions(_ center: NotificationCenter) {
        var names: [Notification.Name] = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange,
                                          CaptureStore.didCloseFile]
        #if canImport(UIKit)
        names += [UIDevice.batteryStateDidChangeNotification, UIApplication.didBecomeActiveNotification]
        #endif
        // Delivered on the posting thread and handed to the main actor without waiting: a capture file
        // closes on the capture store's queue, which the main thread may be waiting on.
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.conditionsChanged() }
            }
            conditionObservers.add(token, center: center)
        }
        #if canImport(UIKit)
        let active = center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.cameOnScreen() }
        }
        conditionObservers.add(active, center: center)
        #endif
    }
    /// Recap came on screen: a read held back off screen runs after the usual short delay instead.
    func cameOnScreen() {
        // A read already running covers it; cancelling would only waste that read.
        guard stale, readsInFlight == 0 else { return }
        // BAT3: a change that named no recap waits off screen for a whole-library read; on screen it gets one now.
        changeWake?.cancel(); changeWake = nil
        scheduleChangeWake()
    }
    /// Seconds until a whole-library read may start, or nil when one may start now (no limit where Recap is now, or the
    /// interval has passed). Off screen `offScreenReadInterval` applies, on screen the shorter `onScreenReadInterval`.
    private func libraryReadWait() -> TimeInterval? {
        let interval = readInterval
        guard interval > 0, let last = lastLibraryRead else { return nil }
        let wait = interval - clock().timeIntervalSince(last)
        return wait > 0 ? wait : nil
    }
    /// Recap came on screen (scene active). A read runs only when something changed and the on-screen spacing allows it;
    /// otherwise the pending change wake covers it. Returning to the app no longer re-reads an unchanged library.
    func refreshOnScreen() async {
        guard session != nil, state.enabled else { await refresh(.screen); return }
        // BAT3 + Finding 2: a widened region or an off-screen change naming no recap waits for a full rebuild on screen.
        if widenedPendingRebuild || (dirty.full && readCache != nil) { stale = true }
        guard stale, readsInFlight == 0 else { return }
        if libraryReadWait() == nil { await refresh(.screen) } else { cameOnScreen() }
    }
    /// The iPhone cooled or warmed, the charger or Low Power Mode changed, a capture file closed or Recap
    /// came on screen. Audio waiting to export gets another look now; nothing happens when none waits.
    func conditionsChanged() {
        guard exportWait != nil, session != nil else { return }
        audioWake?.cancel(); audioWake = nil; audioWakeDue = nil
        kick()
    }
    func bind(_ incoming: AccountSession?) async {
        let next = incoming?.ordinaryAccountSession
        guard session != next else { return }
        consentGeneration += 1
        generation += 1; workerGeneration += 1; observation?.cancel(); worker?.cancel(); audioWake?.cancel(); changeWake?.cancel(); resetFailures()
        observation = nil; observationReady = false; worker = nil; audioWake = nil; changeWake = nil; busy = false; stale = true; readFailures = 0; libraryLoaded = false
        readAppliedAtSignal = nil; readStartedAtSignal = nil; readAppliedAtRevision = nil; readStartedAtRevision = nil; audioHeldForRead = false; widenedPendingRebuild = false
        healthWake?.cancel(); healthWake = nil; cancelHealthRefresh()
        healthReadTicket &+= 1; appliedHealthTicket = healthReadTicket
        health = nil; healthSent = nil; healthSentAt = .distantPast; healthUnsupported = false
        wholeLibraryWake?.cancel(); wholeLibraryWake = nil
        unitStarted = nil; textPace = nil; chunkPace = nil; currentActivity = nil; estimatedSecondsRemaining = nil
        exportWait = nil; exportWaitingSince = nil; exportDecision = nil
        session = next; writerClaimRequired = false; changingWriter = false; audio = [:]; synchronizedUploads = []; documents = [:]; processed = []; profileDocuments = [:]; accountProjection = nil; profilesUnsupported = false; accountProjectionUnsupported = false; refused = false; message = nil
        documentDigests = [:]; audioFingerprints = [:]
        semanticOptInUnsupported = false; calendarUnsupported = false; extendedSemanticRanges = [:]
        forgetReadCache(); resumedSavedRead = false; checkpointIdentity = nil
        state = next.flatMap { defaults.data(forKey: "mirror.\($0.accountID)") }.flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        publish()
        let attempt = generation
        if let next, state.enabled {
            // Start journaling synchronously on the consent-checked path; keep writer registration async.
            changeTables.startJournal()
            // Watching before the first read, so no commit falls between that read and the observer.
            await addChangeTables()
            guard attempt == generation else { return }
            // BAT4: a relaunch picks up the last saved read when the journal followed it; otherwise every recap is read.
            let resumed = await resumeSavedRead(next)
            guard attempt == generation else { return }
            if !resumed { changeTables.reset() }
        } else {
            // Signed out or the mirror is off: no journal, and no saved copy of its documents stays behind.
            changeTables.reset(); changeTables.endJournal(); checkpoint?.discard()
        }
        guard next != nil else { return }
        await refresh(.bind)
        guard attempt == generation else { return }
        observeChanges()
    }
    /// BAT4: the saved read becomes this launch's last read when the journal follows it and nothing else about the
    /// database or the document format changed (`MirrorReadCheckpoint`). Commits since it began come from the journal.
    private func resumeSavedRead(_ next: AccountSession) async -> Bool {
        guard let checkpoint, let base = changeTables.journalBase,
              let identity = try? MirrorReadCheckpoint.identity(database, account: next.accountID) else { return false }
        let attempt = generation
        guard let loaded = await checkpoint.load(checkpoint: base, identity: identity), attempt == generation,
              changeTables.journalBase == base else { return false }
        checkpointIdentity = identity
        readCache = loaded.cache
        changeTables.restoreTaken()
        dirty = MirrorDirty(full: loaded.leftoverFull)
        // The saved read stands in for a whole-library read made now: the journal names every commit since it began, so
        // the periodic whole-library read (`wholeLibraryInterval`) counts from this launch instead of falling due at once.
        lastWholeLibraryRead = clock()
        resumedSavedRead = true; resumedReads += 1
        return true
    }
    /// BAT4: saves an applied read (in the background); once it is on disk the journal follows it.
    private func saveCheckpoint(_ cache: MirrorDocument.Cache, mark: Int) {
        guard let checkpoint, let session, state.enabled else { return }
        if checkpointIdentity?.account != session.accountID {
            checkpointIdentity = try? MirrorReadCheckpoint.identity(database, account: session.accountID)
        }
        guard let identity = checkpointIdentity else { return }
        let tables = changeTables
        checkpoint.save(cache, identity: identity, wholeLibraryRead: lastWholeLibraryRead, leftoverFull: dirty.full) { id in
            tables.covered(by: id, through: mark)
        }
    }
    /// Saves queued so far are on disk (tests).
    func checkpointsSaved() { checkpoint?.drain() }
    /// Queued observer registration has finished (tests).
    func observerSetupSettled() async { await observerSetup?.value }
    #if DEBUG
    /// Test seam: invoked synchronously on `@MainActor` immediately after `takeDirtyFromWriter()` enqueues
    /// `takeDirtyMarkedWithRevision()` onto SQLite's serial writer queue.
    var onEnqueuedTakeDirty: (() -> Void)?
    #endif
    /// Adds the change tables to the database once on the writer's queue (coalesced across concurrent callers).
    /// Journaling is started synchronously on consent-checked paths so queued registration can never recreate it after off/sign-out.
    private func addChangeTables() async {
        if let task = changeTablesTask { await task.value; return }
        guard changeTables.claimAdd() else { return }
        // `add(transactionObserver:)` waits for the writer, so on the main actor a write in progress at launch froze the
        // app for seconds. The writer's own queue adds it without blocking anyone.
        let tables = changeTables, queue = database.queue
        let task = Task<Void, Never> {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.asyncWriteWithoutTransaction { db in
                    db.add(transactionObserver: tables, extent: .observerLifetime)
                    tables.markInstalled()
                    // A read that already ran missed commits after it and before this: only a whole-library read covers them.
                    tables.markUnseen()
                    continuation.resume()
                }
            }
        }
        changeTablesTask = task
        await task.value
    }
    /// Writer-serialized dirty + revision capture: runs on SQLite's serial writer queue so no write transaction
    /// is in progress or can interleave between taking dirty state and reading the non-consuming commit revision.
    private func takeDirtyFromWriter() async -> (dirty: MirrorDirty, mark: Int, revision: UInt64) {
        let tables = changeTables, queue = database.queue
        #if DEBUG
        let onEnqueued = onEnqueuedTakeDirty
        #endif
        return await withCheckedContinuation { continuation in
            queue.asyncWriteWithoutTransaction { _ in
                continuation.resume(returning: tables.takeDirtyMarkedWithRevision())
            }
            #if DEBUG
            onEnqueued?()
            #endif
        }
    }
    /// Writer-serialized read of `MirrorChangeTables.relevantCommitRevision`: waits for any in-flight SQLite
    /// transaction to finish committing or rolling back without consuming `takeRelevant()` or mutating `dirty`.
    private func currentWriterRevision() async -> UInt64 {
        let tables = changeTables, queue = database.queue
        return await withCheckedContinuation { continuation in
            queue.asyncWriteWithoutTransaction { _ in
                continuation.resume(returning: tables.relevantCommitRevision)
            }
        }
    }
    /// Writer-serialized freshness gate before uploading account sets, a carrier recap, or a profile.
    /// Verifies the writer revision on the serial writer queue and again synchronously on `@MainActor`.
    private func confirmSetsFresh(expectedRevision: UInt64) async -> Bool {
        let writerRevision = await currentWriterRevision()
        let liveRevision = changeTables.relevantCommitRevision
        let revisionCurrent = writerRevision == expectedRevision && liveRevision == expectedRevision
        if !revisionCurrent {
            stale = true
            scheduleChangeWake()
        }
        return revisionCurrent &&
            session != nil && state.enabled && !state.clearing &&
            observationReady && !widenedPendingRebuild &&
            readStartedAtRevision == expectedRevision &&
            readStartedAtSignal == changeSignals
    }
    /// Battery: the observation fetches nothing. A change marks `documents` stale, and one read follows a burst.
    private func observeChanges() {
        guard session != nil, state.enabled else {
            observation?.cancel(); changeWake?.cancel(); cancelHealthRefresh()
            observation = nil; changeWake = nil; observationReady = false
            return
        }
        guard observation == nil else { return }
        changeTables.startJournal()
        let attempt = generation, consent = consentGeneration
        observerSetup = Task { [weak self] in
            guard let self, attempt == self.generation, consent == self.consentGeneration,
                  self.session != nil, self.state.enabled else { return }
            await self.addChangeTables()
        }
        let changes = ValueObservation.tracking(regions: [MirrorDocument.changeRegion], fetch: { _ in })
        observation = Task { [weak self, database] in
            do {
                // The first value only starts the observation. It counts as a change: a commit may have
                // landed between the last read and the start.
                var first = true
                for try await _ in changes.values(in: database.queue) {
                    guard !Task.isCancelled else { return }
                    self?.databaseChanged(first: first)
                    first = false
                }
            } catch is CancellationError { } catch { self?.message = "Couldn’t read recaps. Try again." }
        }
    }
    /// BAT2: a commit that touched no table or column the last read selected changes nothing the mirror sends, so it
    /// neither marks the documents stale nor wakes a read (`MirrorChangeTables`).
    private func databaseChanged(first: Bool = false) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("mirror_observer", cost, scheduleFlush: false) }
        changeChecks += 1
        let relevant = changeTables.takeRelevant()
        let healthDirty = changeTables.takeHealthChanged()
        if first { observationReady = true }
        if first || relevant || !changeTables.filtering {
            changeSignals += 1; stale = true
            scheduleChangeWake()
            if first { kick() }
            return
        }
        if healthDirty { scheduleHealthRefresh() }
    }
    private func cancelHealthRefresh() {
        healthRefreshToken &+= 1
        healthRefreshTask?.cancel()
        healthRefreshTask = nil
    }
    /// Refreshes health counts alone after a `job` commit without reading the mirror library or resending recaps.
    private func scheduleHealthRefresh() {
        guard observation != nil, healthRefreshTask == nil, state.enabled, !state.clearing else { return }
        let attempt = generation, consent = consentGeneration
        healthRefreshToken &+= 1
        let token = healthRefreshToken
        let delay = changeDelay
        healthRefreshTask = Task { [weak self] in
            defer {
                if let self, self.healthRefreshToken == token { self.healthRefreshTask = nil }
            }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, attempt == self.generation, consent == self.consentGeneration,
                  !Task.isCancelled, self.session != nil, self.state.enabled, !self.state.clearing else { return }
            // Clear the pending slot once delay elapses so a job commit arriving during the DB read schedules a follow-up.
            if self.healthRefreshToken == token { self.healthRefreshTask = nil }
            self.healthReadTicket &+= 1
            let ticket = self.healthReadTicket
            guard let fresh = try? await Self.read(self.database, at: self.readPriority, { try Self.healthData($0) }) else { return }
            guard attempt == self.generation, consent == self.consentGeneration,
                  !Task.isCancelled, self.session != nil, self.state.enabled, !self.state.clearing else { return }
            guard ticket > self.appliedHealthTicket else { return }
            self.appliedHealthTicket = ticket
            self.health = fresh
            if self.healthSent != self.healthHash(fresh) { self.kick() }
        }
    }
    private func scheduleChangeWake() {
        guard observation != nil, changeWake == nil else { return }
        let attempt = generation
        let delay = max(Self.readRetryDelay(changeDelay: changeDelay, failures: readFailures), libraryReadWait() ?? 0)
        changeWakeDelay = delay
        changeWake = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, attempt == self.generation, !Task.isCancelled else { return }
            if self.stale { await self.refresh(.change) }
            guard attempt == self.generation, !Task.isCancelled else { return }
            self.changeWake = nil
            // Changes during the read get their own read, one delay later.
            if self.stale { self.scheduleChangeWake() }
        }
    }
    /// The wait before the next read: `changeDelay` normally; after failed reads it doubles per failure, up to 5 minutes.
    nonisolated static func readRetryDelay(changeDelay: TimeInterval, failures: Int) -> TimeInterval {
        let cap: TimeInterval = 300
        guard failures > 0 else { return changeDelay }
        return max(changeDelay, min(cap, changeDelay * pow(2, Double(min(failures, 20)))))
    }
    /// BAT3 (Bugbot on #831): a partial read left a change that named no recap waiting. When the interval since the last
    /// whole-library read ends, it reads the whole library even if no other commit comes to wake a read.
    private func scheduleWholeLibraryRead() {
        guard wholeLibraryWake == nil, let last = lastWholeLibraryRead else { return }
        let attempt = generation
        let delay = max(1, wholeLibraryInterval - clock().timeIntervalSince(last) + 1)
        wholeLibraryWake = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, attempt == self.generation, !Task.isCancelled else { return }
            self.wholeLibraryWake = nil
            guard self.dirty.full else { return }
            self.stale = true; self.scheduleChangeWake()
        }
    }
    /// BAT3: the next read reads the whole library and builds every recap afresh.
    private func forgetReadCache() { readCache = nil; dirty = MirrorDirty(full: true) }
    /// BAT3: whether this read may rebuild only the recaps commits touched, given what they touched (`dirty`).
    /// Only the change wake, the worker and coming on screen read partly; sign-in, Claude's feed, an explicit request and
    /// a read because the database disagreed with the snapshot about one recap read the whole library. So does a read
    /// started while another is in flight (each partial read builds on the cache of the read before it), and one after
    /// `wholeLibraryInterval`. A change that names no recap (`dirty.full`) reads the whole library at once on screen; off
    /// screen it waits for that interval, meanwhile those recaps keep their documents from the last read (the exclusions,
    /// account sets and profiles are read in full every time).
    private func readsPartly(_ reason: ReadReason) -> Bool {
        guard !widenedPendingRebuild else { return false }
        // BAT4: bind after a relaunch that picked up a saved read, under the same screen rule as a change.
        if reason == .bind, resumedSavedRead {
            return wholeLibraryInterval > 0 && readCache != nil && (!dirty.full || !exportConditions().onScreen)
        }
        guard wholeLibraryInterval > 0, readCache != nil, [.change, .worker, .screen].contains(reason),
              let last = lastWholeLibraryRead, clock().timeIntervalSince(last) < wholeLibraryInterval else { return false }
        return !dirty.full || !exportConditions().onScreen
    }
    func refresh(_ reason: ReadReason = .request) async {
        // Off: recaps aren't read. Switching on reads them before anything uploads.
        guard session != nil, state.enabled else { kick(); return }
        // JANK1: wait for a read already running; this one then starts from its cache.
        let attempt = generation, consent = consentGeneration
        readsInFlight += 1
        // The turn passes straight to the oldest waiter (first come, first served), so a read asked for later, such as
        // a new sign-in's bind, never runs ahead of one already waiting.
        if readRunning { await withCheckedContinuation { readWaiters.append($0) } } else { readRunning = true }
        defer {
            readsInFlight -= 1
            if readWaiters.isEmpty { readRunning = false } else { readWaiters.removeFirst().resume() }
        }
        guard canStartRead(attempt: attempt, consent: consent) else { return }
        await addChangeTables()
        guard canStartRead(attempt: attempt, consent: consent) else { return }
        readTicket += 1
        let ticket = readTicket
        let startSignal = changeSignals
        // BAT3 + Finding 1: take dirty state and non-consuming commit revision atomically on SQLite's serial
        // writer queue strictly before the read snapshot opens.
        let taken = await takeDirtyFromWriter()
        guard canApplyRead(attempt: attempt, consent: consent, ticket: ticket) else {
            changeTables.restoreTaken()
            return
        }
        dirty.formUnion(taken.dirty)
        let partly = readsPartly(reason)
        if reason == .bind { resumedSavedRead = false }
        let previous = partly ? readCache : nil
        var changed = dirty
        changed.full = !partly
        let startedAt = clock()
        stale = changeSignals != startSignal; libraryReads += 1
        if partly { partialReads += 1 }
        let mark = (partly ? "mirror_part." : "mirror_read.") + reason.rawValue
        HeatActivity.mark(mark, started: true)
        defer { HeatActivity.mark(mark, started: false) }
        if reason == .change {
            for table in changeTables.take() {
                HeatActivity.mark("mirror_change." + table, started: true); HeatActivity.mark("mirror_change." + table, started: false)
            }
        }
        do {
            let store = ProcessingStore(database: database)
            let audioRoot = self.audioRoot
            let onStatement = database.onStatement
            // Health is read beside `readAll`, not inside it (see `healthData`), and outside the recorded region.
            // JANK1: read at utility priority, not the priority of whoever asked (often the main actor). A whole-library
            // read is seconds of CPU; at the caller's priority it competed with scrolling and ran on the hot cores.
            healthReadTicket &+= 1
            let healthTicket = healthReadTicket
            let (read, health) = try await Self.read(database, at: readPriority) { db -> (MirrorDocument.RecordedRead, Data) in
                let heatCost = HeatActivity.begin(); defer { HeatActivity.end("mirror_read", heatCost) } // CPU per step (cloud-only audit)
                let read = try MirrorDocument.readAllRecordingRegion(
                    db, store: store, audioRoot: audioRoot, previous: previous, changed: changed, onStatement: onStatement)
                let health = try Self.healthData(db)
                return (read, health)
            }
            guard canApplyRead(attempt: attempt, consent: consent, ticket: ticket) else {
                changeTables.restoreTaken()
                return
            }
            let appliedRevision = await currentWriterRevision()
            guard canApplyRead(attempt: attempt, consent: consent, ticket: ticket) else {
                changeTables.restoreTaken()
                return
            }
            let meta = ReadMeta(ticket: ticket, mark: taken.mark, partly: partly, startedAt: startedAt,
                                startSignal: startSignal, startRevision: taken.revision, appliedRevision: appliedRevision,
                                healthTicket: healthTicket)
            finishRead(read, health: health, meta: meta)
        } catch {
            changeTables.restoreTaken()
            guard attempt == generation else { return }
            guard !Task.isCancelled else { stale = true; forgetReadCache(); return }
            guard session != nil, state.enabled, consent == consentGeneration else {
                stale = true; forgetReadCache(); kick(); return
            }
            BackgroundRetryDiagnostics.record("mirror_library_read", error, dataErrorsOnly: false)
            message = "Couldn’t read recaps. Try again."
            // Nothing was applied: keep the documents stale and read again later, backing off while it keeps failing.
            // BAT3: the commits this read took are covered by reading the whole library next.
            readFailures += 1; lastReadFailure = clock(); forgetReadCache()
            stale = true; scheduleChangeWake()
        }
    }
    private struct ReadMeta {
        let ticket: Int
        let mark: Int
        let partly: Bool
        let startedAt: Date
        let startSignal: Int
        let startRevision: UInt64
        let appliedRevision: UInt64
        let healthTicket: Int
    }
    private func canStartRead(attempt: Int, consent: Int) -> Bool {
        // A read asked for before a sign-in change belongs to the old session: the new one's bind reads for itself.
        guard attempt == generation else { return false }
        // Nothing was taken yet, so a read given up while it waited leaves its changes (and `stale`) for the next one.
        // A worker that ran while this one still counted as in flight may have deferred its uploads: wake it. kick()
        // only starts the worker task, which runs after this read's defer stops counting it.
        guard !Task.isCancelled else { stale = true; kick(); return false }
        guard session != nil, state.enabled, consent == consentGeneration else {
            if consent != consentGeneration { stale = true }
            kick()
            return false
        }
        return true
    }
    private func canApplyRead(attempt: Int, consent: Int, ticket: Int) -> Bool {
        guard attempt == generation else { return false }
        // A discarded read must not hide the changes it would have seen.
        guard !Task.isCancelled else { stale = true; forgetReadCache(); return false }
        guard session != nil, state.enabled, consent == consentGeneration else {
            stale = true; forgetReadCache(); kick(); return false
        }
        // A newer read was applied first and kicked the worker; kick again in case a pass was still running then
        // and ended waiting for this read.
        guard ticket > appliedTicket else { forgetReadCache(); kick(); return false }
        return true
    }
    /// Applies a validated read on the main actor. Detects region widening before checkpointing so stale
    /// widened-region documents are never checkpointed or transmitted and the next read forces a full rebuild.
    private func finishRead(_ read: MirrorDocument.RecordedRead, health: Data, meta: ReadMeta) {
        appliedTicket = meta.ticket
        let regionWidened = meta.partly
            ? changeTables.widen(read.region, statements: read.statements)
            : changeTables.adopt(read.region, statements: read.statements)
        let revisionChanged = meta.appliedRevision != meta.startRevision
        if regionWidened {
            // A commit during this read to a newly-selected table (e.g. calendar_event) may have been skipped by
            // the prior region: never checkpoint or upload from this snapshot, discard any prior checkpoint so
            // relaunch cannot reuse stale entries off-screen, and force a full rebuild next.
            forgetReadCache()
            checkpoint?.discard()
            widenedPendingRebuild = true
            readStartedAtRevision = nil
            changeSignals += 1
            stale = true
        } else {
            // BAT3: this read covered what `dirty` held when it began; a partial one leaves a change that named no recap
            // waiting for a whole-library read.
            readCache = read.cache
            if !meta.partly { lastWholeLibraryRead = meta.startedAt }
            dirty = MirrorDirty(full: meta.partly && dirty.full)
            if dirty.full { scheduleWholeLibraryRead() }
            widenedPendingRebuild = false
            readStartedAtRevision = meta.startRevision
            if let readCache { saveCheckpoint(readCache, mark: meta.mark) }
        }
        lastRebuilt = read.rebuilt
        readFailures = 0
        readAppliedAtSignal = changeSignals; readStartedAtSignal = meta.startSignal; audioHeldForRead = false
        readAppliedAtRevision = meta.appliedRevision
        // Only a post-observation read starts the off/on-screen wait so bind's follow-up read runs promptly.
        if observationReady { lastLibraryRead = clock() }
        apply(read.snapshot)
        if meta.healthTicket > appliedHealthTicket {
            appliedHealthTicket = meta.healthTicket
            self.health = health
        }
        libraryLoaded = true
        if regionWidened || revisionChanged || changeSignals != meta.startSignal { stale = true; scheduleChangeWake() }
        if let newest = state.backfillThrough {
            state.backfillThrough = nil
            state.backfill = Set(documents.keys.filter { (Int64($0) ?? .max) <= newest }); save()
        }
        publish(); kick()
    }
    /// JANK1: runs `body` in a database read on a thread at `priority` (utility in the app), whatever the caller's priority. A cancelled
    /// caller still waits for the read to end (its result is then dropped), as a sync read cannot be interrupted here.
    nonisolated static func read<T: Sendable>(_ database: RecapDatabase, at priority: TaskPriority = .utility,
                                              _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let queue = database.queue
        return try await PriorityWork.run(priority) { try queue.read(body) }
    }
    private func apply(_ snapshot: MirrorDocument.Snapshot) {
        documentDigests = Self.updateDocumentDigests(snapshot.documents, previous: documents, digests: documentDigests, hash: hash)
        audioFingerprints = snapshot.audioFingerprints
        audio = snapshot.audio; documents = snapshot.documents; processed = snapshot.processed; profileDocuments = snapshot.profiles
        serverAudio = snapshot.serverAudio
        // SRVAUD1: the server plays a recap from its own recording once it holds the descriptor, and the phone then
        // forgets its earlier copy (no DELETE: that would remove and resend the whole recap for nothing). Hunt 3 SYNC-2:
        // that happens only when the server acknowledges a document carrying the descriptor (the text step below), not
        // here: until then (Include Audio off, an older server, or a Forget first) the copy stays tracked, so a Forget
        // that leaves nothing still deletes it.
        extendedSemanticRanges = snapshot.extendedSemanticRanges
        accountProjection = snapshot.accountProjection; projectionGeneration = snapshot.projectionGeneration
        // Keep the receipt for the remote DELETE, but discard an owner's removed bytes now,
        // including when the phone is offline. Never reconcile against bind's empty snapshot.
        var migratedReceipts = false
        for (id, receipt) in state.audio ?? [:] where state.clearing || documents[id] == nil || receipt.fingerprint != audioFingerprints[id] {
            // A format change alone does not invalidate uploaded or staged audio. Only migrate an exact match against
            // the old encoding of this read; a Forget that happened since the receipt still invalidates it.
            if !state.clearing, documents[id] != nil, let fingerprint = audioFingerprints[id],
               let recording = audio[id], receipt.fingerprint == recording.legacyFingerprint {
                var updated = receipt
                updated.fingerprint = fingerprint
                state.audio?[id] = updated
                migratedReceipts = true
            } else {
                discardAudioFiles(receipt)
            }
        }
        if migratedReceipts { save() }
    }
    func setEnabled(_ value: Bool) {
        guard session != nil, state.enabled != value else { return }
        consentGeneration += 1
        state.enabled = value
        // Recaps aren't read while the mirror is off: save the boundary with the switch, and back-fill at the first read.
        if value { state.paused = false; state.backfill = Set(documents.keys); state.backfillThrough = newestConversation(); stale = true; forgetReadCache() }
        else {
            state.clearing = true; state.paused = false; discardAllAudioFiles(); state.backfillThrough = nil
            // BAT4: off, nothing is journaled and no saved copy of the documents stays behind.
            changeTables.endJournal(); checkpoint?.discard(); checkpointIdentity = nil
            readAppliedAtRevision = nil; readStartedAtRevision = nil; widenedPendingRebuild = false
        }
        refused = false; resetFailures(); message = nil
        save(); observeChanges(); kick()
    }
    /// Cheap and synchronous, so the back-fill holds exactly what exists when the switch flips.
    private func newestConversation() -> Int64 {
        (try? database.queue.read { db in try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM conversation") ?? 0 }) ?? .max
    }
    /// Settings checks the current session even when there are no recaps to upload.
    func requestEnable() async {
        guard !changingWriter, let captured = session else { return }
        let attempt = generation
        changingWriter = true; message = nil
        defer { if attempt == generation { changingWriter = false } }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("v1/me"))
            request.setValue("Bearer " + captured.token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await http.data(for: request)
            guard attempt == generation, session == captured else { return }
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw Failure.retry }
            struct Writer: Decodable { let accountId: String; let writer: Bool }
            let status = try JSONDecoder().decode(Writer.self, from: data)
            guard status.accountId == captured.accountID else { throw Failure.retry }
            writerClaimRequired = !status.writer
            if status.writer { setEnabled(true) }
        } catch {
            guard attempt == generation else { return }
            message = "Couldn’t check this iPhone. Connect and try switching on again."
        }
    }
    func claimWriter(using claim: () async -> Bool) async {
        guard !changingWriter, writerClaimRequired, let captured = session else { return }
        let attempt = generation
        changingWriter = true; message = nil
        defer { if attempt == generation { changingWriter = false } }
        let claimed = await claim()
        guard attempt == generation, session == captured else { return }
        guard claimed else { message = "Couldn’t use this iPhone for Claude. Try again."; return }
        writerClaimRequired = false
        setEnabled(true); retry()
    }
    func setIncludeAudio(_ value: Bool) {
        guard session != nil else { return }
        state.includeAudio = value
        // SRVAUD1: a recap the server plays carries the choice in its document, so send those documents again.
        for id in serverAudio where state.receipts[id] != nil { state.receipts[id] = "audio-choice" }
        save(); retry()
    }
    /// R150: stop selecting old recaps; the current request may finish and its receipt is retained.
    func cancelBackfill() { state.paused = true; estimatedSecondsRemaining = nil; save() }
    func resume() { state.paused = false; save(); retry() }
    func retry() {
        // A transport may be suspended indefinitely, including one that ignores cancellation.
        // Retire its generation before starting a replacement so late replies cannot write receipts.
        workerGeneration += 1; worker?.cancel(); audioWake?.cancel(); worker = nil; audioWake = nil; exportWait = nil; busy = false; currentActivity = nil; unitStarted = nil
        healthWake?.cancel(); healthWake = nil; cancelHealthRefresh(); healthUnsupported = false
        synchronizedUploads = []; profilesUnsupported = false; accountProjectionUnsupported = false; refused = false
        semanticOptInUnsupported = false; calendarUnsupported = false
        resetFailures(); message = nil; stale = true; readFailures = 0; kick()
    }
    func stop() {
        generation += 1; workerGeneration += 1
        observation?.cancel(); worker?.cancel(); audioWake?.cancel(); changeWake?.cancel(); healthWake?.cancel(); cancelHealthRefresh(); resetFailures()
        wholeLibraryWake?.cancel(); wholeLibraryWake = nil
        observation = nil; observationReady = false; worker = nil; audioWake = nil; changeWake = nil; healthWake = nil; exportWait = nil
        busy = false; currentActivity = nil; unitStarted = nil; estimatedSecondsRemaining = nil
    }
    nonisolated private static func hexByte(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 + nibble) : (0x57 + nibble)
    }
    /// `readAll` documents hold no clock values, so their bytes are their content.
    nonisolated static func documentDigest(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for byte in digest {
            hex.append(hexByte(byte >> 4))
            hex.append(hexByte(byte & 0x0f))
        }
        return String(decoding: hex, as: UTF8.self)
    }
    private func hash(_ data: Data) -> String { Self.documentDigest(data) }
    /// Health wakes and progress updates reuse these hashes. A new snapshot retains only byte-identical documents.
    static func updateDocumentDigests(_ current: [String: Data], previous: [String: Data], digests: [String: String],
                                      hash: (Data) -> String) -> [String: String] {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("mirror_digests", cost) }
        var updated: [String: String] = [:]
        updated.reserveCapacity(current.count)
        for (id, body) in current {
            if let digest = digests[id], previous[id] == body { updated[id] = digest }
            else { updated[id] = hash(body) }
        }
        return updated
    }
    /// Health's receipt leaves out its ages and `generated_at`, which change with the clock alone;
    /// `healthInterval` refreshes those.
    private func healthHash(_ data: Data) -> String {
        func stable(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] {
                return dictionary.reduce(into: [String: Any]()) { result, pair in
                    if pair.key == "generated_at" || pair.key.hasSuffix("age_s") { return }
                    result[pair.key] = stable(pair.value)
                }
            }
            if let array = value as? [Any] { return array.map(stable) }
            return value
        }
        let content = (try? JSONSerialization.jsonObject(with: data)).flatMap {
            try? JSONSerialization.data(withJSONObject: stable($0), options: [.sortedKeys])
        } ?? data
        return hash(content)
    }
    /// The account sets' receipt. Health is not part of them; it has its own route and receipt (`healthSent`).
    private func accountHash(_ data: Data) -> String {
        hash(data)
    }
    /// A folder link is accepted only after the complete catalog containing it has reached the
    /// server. Keep such conversations dirty while the account upload is retrying so a failed PUT
    /// cannot turn a later successful conversation receipt into a permanently missing link.
    /// The one recap document that carries the complete account-wide sets (`MirrorDocument.readAll`).
    private func carriesAccountSets(_ data: Data) -> Bool {
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return document["account_projection"] as? Bool == true
    }
    private func waitsForAccountProjection(_ data: Data) -> Bool {
        guard !accountProjectionUnsupported, let projection = accountProjection,
              state.accountProjection != accountHash(projection),
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (document["folders"] as? [Any])?.isEmpty == false
    }
    struct BackfillAudioState {
        let recordings: [String: MirrorAudio.Recording]
        let fingerprints: [String: String]
        let receipts: [String: MirrorAudio.Receipt]
    }
    struct BackfillETAState {
        let textPace: TimeInterval?
        let chunkPace: TimeInterval?
    }
    struct BackfillProgress: Equatable {
        var total = 0
        var completed = 0
        var fraction = 0.0
        var estimatedSecondsRemaining: TimeInterval?
    }
    /// Single membership pass over the smaller of `backfill` and `documents` (no temporary
    /// intersection sets or filter arrays). Counts completed recaps separately from acknowledged work units
    /// (text + audio chunks), so a long recording advances before its recap finishes.
    nonisolated static func backfillProgress(
        backfill: Set<String>,
        documents: [String: Data],
        digests: [String: String],
        receipts: [String: String],
        audio: BackfillAudioState?,
        eta: BackfillETAState?
    ) -> BackfillProgress {
        guard !backfill.isEmpty, !documents.isEmpty else { return BackfillProgress() }
        var total = 0, completed = 0, done = 0, units = 0, texts = 0, chunks = 0
        func visit(_ id: String) {
            total += 1
            units += 1
            let textDone = digests[id].map { receipts[id] == $0 } ?? false
            if textDone { done += 1 } else { texts += 1 }
            var audioDone = true
            if let audio, let recording = audio.recordings[id] {
                let chunkCount = recording.chunks.count
                units += chunkCount
                if let receipt = audio.receipts[id], receipt.fingerprint == audio.fingerprints[id] {
                    let sent = min(receipt.next, chunkCount)
                    done += sent
                    chunks += chunkCount - sent
                    audioDone = receipt.complete
                } else {
                    chunks += chunkCount
                    audioDone = false
                }
            }
            if textDone && audioDone { completed += 1 }
        }
        if backfill.count <= documents.count {
            for id in backfill where documents[id] != nil { visit(id) }
        } else {
            for id in documents.keys where backfill.contains(id) { visit(id) }
        }
        let fraction = units == 0 ? 0 : Double(done) / Double(units)
        var remaining: TimeInterval?
        if let eta, done < units,
           texts == 0 || eta.textPace != nil,
           chunks == 0 || eta.chunkPace != nil {
            remaining = Double(texts) * (eta.textPace ?? 0) + Double(chunks) * (eta.chunkPace ?? 0)
        }
        return BackfillProgress(total: total, completed: completed, fraction: fraction, estimatedSecondsRemaining: remaining)
    }
    private func publish() {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("mirror_progress", cost) }
        includeAudio = state.includeAudio ?? true
        enabled = session != nil && state.enabled; clearing = session != nil && state.clearing; paused = state.paused
        let progress = Self.backfillProgress(
            backfill: state.backfill,
            documents: documents,
            digests: documentDigests,
            receipts: state.receipts,
            audio: includeAudio ? .init(recordings: audio, fingerprints: audioFingerprints, receipts: state.audio ?? [:]) : nil,
            eta: enabled && !paused && message == nil ? .init(textPace: textPace, chunkPace: chunkPace) : nil
        )
        total = progress.total
        completed = progress.completed
        backfillFraction = progress.fraction
        estimatedSecondsRemaining = progress.estimatedSecondsRemaining
    }
    /// A recent-weighted pace; one unit stretched by a suspended app is capped so it can't dominate.
    private func acknowledged(chunk: Bool) {
        let now = Date()
        defer { unitStarted = now }
        guard let unitStarted else { return }
        let previous = chunk ? chunkPace : textPace
        let seconds = min(now.timeIntervalSince(unitStarted), (previous ?? .infinity) * 10)
        let pace = previous.map { $0 * 0.7 + seconds * 0.3 } ?? seconds
        if chunk { chunkPace = pace } else { textPace = pace }
    }
    private func activity(_ verb: String, id: String) -> String {
        let title = documents[id].flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["title"] as? String
        return verb + (title.map { " · " + $0 } ?? "")
    }
    private func save() {
        if let session, let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: "mirror.\(session.accountID)") }
        publish()
    }
    private func resetFailures() {
        for task in retryTasks.values { task.cancel() }
        retryTasks = [:]; itemFailures = [:]
    }
    private func resolved(_ item: Item) {
        retryTasks[item]?.cancel(); retryTasks[item] = nil
        itemFailures[item] = nil
        message = itemFailures.values.first?.message
    }
    private func ready(_ item: Item) -> Bool { retryTasks[item] == nil }
    private func backoff(_ item: Item, message: String, attempt: Int) {
        let count = (itemFailures[item]?.count ?? 0) + 1
        itemFailures[item] = ItemFailure(count: count, message: message)
        self.message = message
        let delay = min(300, pow(2, Double(min(count, 9))))
        retryTasks[item] = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, attempt == self.workerGeneration, !Task.isCancelled else { return }
            self.retryTasks[item] = nil; self.kick()
        }
    }
    /// Tests: returns once the worker pass running now (and any that follows it at once) has finished, so a test can
    /// check what a pass did or did not send without sleeping.
    func drained() async {
        while let running = worker { await running.value }
    }
    private func kick() {
        guard session != nil, worker == nil, !refused else { return }
        let attempt = workerGeneration
        worker = Task { [weak self] in await self?.drain(attempt: attempt) }
    }
    /// How often audio waiting for a change looks again when no notification arrives (one sent while
    /// Recap was suspended is never delivered).
    static let exportRecheck: TimeInterval = 60
    /// One timed look at waiting audio: at the decision's time, or `exportRecheck` for a wait on a change.
    /// An earlier look replaces a later one.
    private func wakeAudioLater(_ decision: MirrorExportPolicy.Decision, attempt: Int) {
        let now = clock()
        let delay: TimeInterval
        switch decision {
        case .run: return
        case .waitUntil(let due, _): delay = max(1, due.timeIntervalSince(now))
        case .waitForChange: delay = Self.exportRecheck
        }
        let due = now.addingTimeInterval(delay)
        if audioWake != nil, let pending = audioWakeDue, pending <= due { return }
        audioWake?.cancel(); audioWakeDue = due
        audioWake = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, attempt == self.workerGeneration, !Task.isCancelled else { return }
            self.audioWake = nil; self.audioWakeDue = nil
            self.kick()
        }
    }
    /// Heat and battery (`MirrorExportPolicy`): whether the next chunk may export now. A wait is kept for
    /// the drain's idle branch, which schedules the next look, and logged.
    private func exportMayStart() -> Bool {
        let now = clock(), conditions = exportConditions()
        // The batch clock starts when the battery rule first applies, and is cleared once nothing waits.
        if !conditions.onScreen, !conditions.power.charging, exportWaitingSince == nil { exportWaitingSince = now }
        let decision = MirrorExportPolicy.decide(conditions, lastExportEnded: lastExportEnded,
                                                 oldestWaitingSince: exportWaitingSince, now: now)
        exportDecision = decision
        exportWait = decision.reason
        guard let reason = decision.reason else { return true }
        logExportWait(reason, conditions: conditions, at: now)
        return false
    }
    static let exportWaitKind = "mirror_export_wait"
    /// At most one line per reason in this long; a warm iPhone would otherwise log before every chunk.
    static let exportWaitLogEvery: TimeInterval = 600
    static let exportWaitRetention: TimeInterval = 14 * 86_400
    /// States only, never a conversation or its time.
    private func logExportWait(_ reason: MirrorExportPolicy.Reason, conditions: MirrorExportPolicy.Conditions, at now: Date) {
        if let last = exportWaitLogged[reason], now >= last, now.timeIntervalSince(last) < Self.exportWaitLogEvery { return }
        exportWaitLogged[reason] = now
        let detail = "reason=\(reason.rawValue) thermal=\(OnDeviceTrial.thermal(conditions.thermal)) " +
            "power=\(conditions.power.charging ? "charger" : "battery") low_power=\(conditions.power.lowPower ? 1 : 0)"
        let time = now.timeIntervalSince1970, state = conditions.onScreen ? "active" : "background"
        let kind = Self.exportWaitKind, cutoff = time - Self.exportWaitRetention
        Task { [database] in
            do {
                try await database.queue.write { db in
                    try db.execute(sql: "DELETE FROM connection_event WHERE kind=? AND time<?", arguments: [kind, cutoff])
                    try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,?)",
                                   arguments: [time, kind, detail, state])
                }
            } catch {
                // A diagnostic line only: the export's wait does not depend on it.
            }
        }
    }
    /// The worker sleeps when idle; this wakes it when the next health refresh is due.
    private func wakeForHealthLater(attempt: Int) {
        // Only for a health refresh that waits for nothing but the clock; anything else has its own wake.
        guard healthWake == nil, state.enabled, !state.clearing, !healthUnsupported, !accountProjectionUnsupported,
              healthSent != nil, ready(.health), state.accountProjection != nil else { return }
        let delay = max(0.05, healthInterval - Date().timeIntervalSince(healthSentAt))
        healthWake = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, attempt == self.workerGeneration, !Task.isCancelled else { return }
            self.healthWake = nil
            self.kick()
        }
    }
    /// Counts and ages only (`MirrorHealth`), never conversation ids or absolute times.
    nonisolated static func healthData(_ db: Database) throws -> Data {
        try HeatActivity.measure("mirror_health_read") {
            try JSONSerialization.data(withJSONObject: MirrorHealth.read(db, now: Int64(Date().timeIntervalSince1970 * 1000)),
                                       options: [.sortedKeys])
        }
    }
    private enum Failure: Error { case writer, signIn, rejected, conflict, retry, audioPreparation, unsupported, unsupportedFields, unsupportedSemanticOptIn, unsupportedCalendar, unconfirmed, stalePayload }
    /// Release review L2: the worker picks from the last applied read, and a commit that deletes a recap or makes it private
    /// reaches `documents` only when its read lands. So right before each upload, the database is asked directly. False:
    /// the recap may not upload, and a read that drops it has been applied. Throws when that read could not be applied,
    /// so the item backs off instead of spinning on a stale snapshot.
    private func confirmShareable(_ id: String, optedInDocument: Data? = nil) async throws -> Bool {
        guard let rowID = Int64(id) else { return false }
        let extendedRange = extendedSemanticRanges[id]
        let allowed = try await database.queue.read { db in
            guard try MirrorDocument.shareable(db, conversationID: rowID) else { return false }
            return try optedInDocument == nil || MirrorDocument.semanticSearchAllowed(db, conversationID: rowID, extendedRange: extendedRange)
        }
        if allowed { return true }
        stale = true
        await refresh(.confirm)
        // Switched off or signed out meanwhile: nothing uploads, and the worker's next pass handles the switch.
        guard session != nil, state.enabled, !state.clearing else { return false }
        if let optedInDocument {
            if documents[id] == optedInDocument { throw Failure.unconfirmed }
        } else if documents[id] != nil {
            throw Failure.unconfirmed
        }
        return false
    }
    /// This recap's audio fingerprint as `readAll` would read it now; nil when no document or no audio would be read.
    private func currentAudioFingerprint(_ id: String) async throws -> String? {
        guard let rowID = Int64(id), let audioRoot else { return nil }
        let store = ProcessingStore(database: database)
        return try await database.queue.read { db in
            try MirrorDocument.mirroredAudio(db, conversationID: rowID, store: store, audioRoot: audioRoot)?.fingerprint
        }
    }
    /// `optionalRoute`: a 404 or 405 means the server predates the route (profiles), not a failed upload.
    @discardableResult private func send(path: String, method: String, body: Data? = nil, token: String, headers: [String: String] = [:], optionalRoute: Bool = false, optionalFields: Bool = false) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await http.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw Failure.retry }
        if response.statusCode == 409, (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["error"] == "not-writer" { throw Failure.writer }
        if response.statusCode == 409 { throw Failure.conflict }
        if response.statusCode == 401 { throw Failure.signIn }
        if response.statusCode == 422, optionalFields {
            let error = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if error?["error"] as? String == "invalid", error?["fields"] as? [String] == [MirrorDocument.semanticOptInKey] {
                throw Failure.unsupportedSemanticOptIn
            }
            if error?["error"] as? String == "invalid", error?["fields"] as? [String] == [MirrorDocument.calendarKey] {
                throw Failure.unsupportedCalendar
            }
            throw Failure.unsupportedFields
        }
        if response.statusCode == 413 || response.statusCode == 422 { throw Failure.rejected }
        if optionalRoute, response.statusCode == 404 || response.statusCode == 405 { throw Failure.unsupported }
        guard (200..<300).contains(response.statusCode) else { throw Failure.retry }
        return data
    }
    private enum ConversationSchema { case full, trimmed, legacy }
    /// Re-verifies shareability and (when carrying account sets) writer-serialized + live revision before
    /// sending a conversation retry payload after an unsupported-field rejection.
    private func verifyConversationPayload(_ payload: [String: Any], id: String, body: Data,
                                           expectedRevision: UInt64?, attempt: Int) async throws {
        guard attempt == workerGeneration, !Task.isCancelled else { throw CancellationError() }
        let optedInDocument = payload[MirrorDocument.semanticOptInKey] as? Bool == true ? body : nil
        let confirmed = try await confirmShareable(id, optedInDocument: optedInDocument)
        guard attempt == workerGeneration, !Task.isCancelled else { throw CancellationError() }
        guard confirmed, state.enabled, !state.clearing, documents[id] == body else { throw Failure.stalePayload }
        if payload["account_projection"] as? Bool == true {
            guard let expectedRevision else { stale = true; scheduleChangeWake(); throw Failure.stalePayload }
            let setsFresh = await confirmSetsFresh(expectedRevision: expectedRevision)
            guard attempt == workerGeneration, !Task.isCancelled else { throw CancellationError() }
            guard setsFresh, documents[id] == body,
                  changeTables.relevantCommitRevision == expectedRevision else {
                stale = true; scheduleChangeWake(); throw Failure.stalePayload
            }
        }
    }
    private func sendConversation(_ document: [String: Any], id: String, body: Data, expectedRevision: UInt64?,
                                  token: String, attempt: Int, verifyBeforeSend: Bool = false) async throws -> ConversationSchema {
        let path = "v1/mirror/conversations/\(id)"
        var wire = document
        if semanticOptInUnsupported { wire[MirrorDocument.semanticOptInKey] = nil }
        if calendarUnsupported { wire[MirrorDocument.calendarKey] = nil }
        var trimmed: Bool { semanticOptInUnsupported || calendarUnsupported }
        func transmit(_ payload: [String: Any], optionalFields: Bool = false, verify: Bool = true) async throws {
            if verify {
                try await verifyConversationPayload(payload, id: id, body: body, expectedRevision: expectedRevision, attempt: attempt)
            }
            if payload["account_projection"] as? Bool == true {
                guard let expectedRevision, changeTables.relevantCommitRevision == expectedRevision else {
                    stale = true; scheduleChangeWake(); throw Failure.stalePayload
                }
            }
            try await send(path: path, method: "PUT", body: JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                           token: token, optionalFields: optionalFields)
        }
        do {
            try await transmit(wire, optionalFields: true, verify: verifyBeforeSend)
            return trimmed ? .trimmed : .full
        } catch Failure.unsupportedCalendar where !calendarUnsupported {
            guard attempt == workerGeneration, state.enabled, !state.clearing else { throw CancellationError() }
            calendarUnsupported = true
            return try await sendConversation(document, id: id, body: body, expectedRevision: expectedRevision,
                                              token: token, attempt: attempt, verifyBeforeSend: true)
        } catch Failure.unsupportedSemanticOptIn {
            guard attempt == workerGeneration, state.enabled, !state.clearing else { throw CancellationError() }
            semanticOptInUnsupported = true
            wire[MirrorDocument.semanticOptInKey] = nil
            try await transmit(wire, verify: true)
            return .trimmed
        } catch Failure.unsupportedFields {
            guard attempt == workerGeneration, state.enabled, !state.clearing else { throw CancellationError() }
            // Older deployments can still receive the established conversation schema.
            let additions = ["folders", "place", "account_projection", "projection_updated_at", "folder_catalog", "ask_files", "rules",
                             "rule_intervals", "health", "calendar", MirrorDocument.semanticOptInKey, MirrorDocument.serverAudioKey]
            for key in additions { wire[key] = nil }
            // TGRP1: an older server knows topics by id and name only.
            if let topics = wire["topics"] as? [[String: Any]] { wire["topics"] = topics.map { $0.filter { $0.key != "group_name" } } }
            try await transmit(wire, verify: true)
            if attempt == workerGeneration { accountProjectionUnsupported = true }
            return .legacy
        }
    }
    private func audioFile(_ receipt: MirrorAudio.Receipt, index: Int, accountID: String) -> URL? {
        audioRoot?.appendingPathComponent("mirror-audio/" + hash(Data(accountID.utf8)) + "/" + receipt.uploadID)
            .appendingPathComponent("\(index).m4a")
    }
    private func discardAudioFiles(_ receipt: MirrorAudio.Receipt) {
        if let accountID = session?.accountID, let file = audioFile(receipt, index: 0, accountID: accountID) {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }
    private func discardAllAudioFiles() { for receipt in (state.audio ?? [:]).values { discardAudioFiles(receipt) } }
    private func removeAudio(_ id: String) {
        if let receipt = state.audio?[id] { discardAudioFiles(receipt); synchronizedUploads.remove(receipt.uploadID) }
        state.audio?[id] = nil
    }
    private func clearAudioFiles() { for id in (state.audio ?? [:]).keys { removeAudio(id) } }
    private func accept(_ data: Data, id: String, receipt: MirrorAudio.Receipt, attempt: Int) throws {
        guard attempt == workerGeneration else { throw CancellationError() }
        let progress = try JSONDecoder().decode(MirrorAudio.Progress.self, from: data)
        guard progress.matches(receipt), progress.next_index >= receipt.next else { throw Failure.conflict }
        var updated = receipt; updated.next = progress.next_index; updated.complete = progress.complete
        if state.audio == nil { state.audio = [:] }
        state.audio?[id] = updated; save()
        // The durable acknowledgement precedes removal. A lost response keeps the original bytes.
        for index in 0..<updated.next {
            if let file = audioFile(updated, index: index, accountID: session!.accountID) { try? FileManager.default.removeItem(at: file) }
        }
        synchronizedUploads.insert(receipt.uploadID)
    }
    private func uploadAudio(_ id: String, session: AccountSession, attempt: Int) async throws {
        guard let recording = audio[id], let fingerprint = audioFingerprints[id], let audioRoot else { return }
        if state.audio?[id] == nil {
            let receipt = MirrorAudio.Receipt(fingerprint: fingerprint, uploadID: UUID().uuidString.lowercased(), duration: recording.duration, chunks: recording.chunks)
            if state.audio == nil { state.audio = [:] }
            state.audio?[id] = receipt; save()
        }
        guard var receipt = state.audio?[id] else { return }
        let path = "v1/mirror/conversations/\(id)/audio"
        if !synchronizedUploads.contains(receipt.uploadID) {
            let data = try await send(path: path, method: "GET", token: session.token)
            guard attempt == workerGeneration else { return }
            if let progress = try JSONDecoder().decode(MirrorAudio.Status.self, from: data).audio,
               progress.upload_id == receipt.uploadID {
                guard progress.matches(receipt) else { throw Failure.conflict }
                try accept(try JSONEncoder().encode(progress), id: id, receipt: receipt, attempt: attempt)
            } else {
                // A replacement writer has its own receipt UUID. POST replaces the prior
                // phone's manifest and chunks; its cursor cannot acknowledge our bytes.
                guard state.enabled, includeAudio, !state.clearing else { return }
                receipt.next = 0; receipt.complete = false
                state.audio?[id] = receipt; save()
                do {
                    let response = try await send(path: path, method: "POST", body: receipt.manifestData(), token: session.token)
                    try accept(response, id: id, receipt: receipt, attempt: attempt)
                } catch Failure.conflict {
                    synchronizedUploads.remove(receipt.uploadID)
                    throw Failure.conflict
                }
            }
            return
        }
        guard receipt.next < receipt.chunks.count, let file = audioFile(receipt, index: receipt.next, accountID: session.accountID) else { throw Failure.audioPreparation }
        let range = receipt.chunks[receipt.next]
        // Audio mirroring is optional background work. Keep its CPU-heavy decode/encode off
        // MainActor (which owns this worker) and below live transcription's inherited priority.
        // Also says whether it exported (an earlier export may have left the file), for the warm spacing.
        let export = Task.detached(priority: exportPriority) { () async throws -> (Data, Bool) in
            HeatActivity.mark("mirror_export", started: true)
            defer { HeatActivity.mark("mirror_export", started: false) }
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: file.path) { return (try Data(contentsOf: file), false) }
            return (try MirrorAudio.export(recording, range: range, root: audioRoot, destination: file), true)
        }
        let bytes: Data
        do {
            let (data, exported) = try await withTaskCancellationHandler(operation: { try await export.value }, onCancel: { export.cancel() })
            bytes = data
            if exported { lastExportEnded = clock() }
        } catch is CancellationError {
            // Some media failures surface as CancellationError even though neither
            // worker was cancelled. Treat those as preparation failures so this recap
            // backs off and the drain can continue with other eligible recaps.
            guard Task.isCancelled || attempt != workerGeneration else { throw Failure.audioPreparation }
            throw CancellationError()
        }
        catch { throw Failure.audioPreparation }
        guard !bytes.isEmpty, bytes.count < MirrorAudio.maxBytes else { throw Failure.audioPreparation }
        // Check again after decoding: a Forget, recording deletion, sign-out or switch-off may have won.
        guard try await exportedChunkMaySend(id, receipt: receipt, attempt: attempt) else { return }
        do {
            let response = try await send(path: path + "/chunks/\(receipt.next)", method: "PUT", body: bytes, token: session.token,
                headers: ["Content-Type": "audio/mp4", "X-Upload-ID": receipt.uploadID, "X-Start-Ms": String(range.start), "X-End-Ms": String(range.end)])
            try accept(response, id: id, receipt: receipt, attempt: attempt)
        } catch Failure.conflict {
            // Resolve an uncertain/duplicate PUT using the server cursor, keeping this UUID.
            synchronizedUploads.remove(receipt.uploadID)
            let status = try await send(path: path, method: "GET", token: session.token)
            guard attempt == workerGeneration else { return }
            guard let progress = try JSONDecoder().decode(MirrorAudio.Status.self, from: status).audio,
                  progress.matches(receipt), progress.next_index > receipt.next else { throw Failure.conflict }
            try accept(try JSONEncoder().encode(progress), id: id, receipt: receipt, attempt: attempt)
        }
    }
    /// Whether a chunk exported from `receipt` may still be sent. The database is asked about this recap alone, which
    /// `readAll` would answer the same way (`MirrorDocument.mirroredAudio`), so a chunk costs no read of the whole library.
    /// The library is read again, as before every chunk once did, only when that answer or the applied read disagrees
    /// with the receipt, so the change also reaches the rest of the worker (a removed recap's staged bytes go). Off screen
    /// inside the wait even that read waits: the chunk is not sent and audio holds until the next read.
    private func exportedChunkMaySend(_ id: String, receipt: MirrorAudio.Receipt, attempt: Int) async throws -> Bool {
        guard attempt == workerGeneration, state.enabled, includeAudio, !state.clearing else { return false }
        let current = try await currentAudioFingerprint(id)
        guard attempt == workerGeneration else { return false }
        if current != receipt.fingerprint || audioFingerprints[id] != receipt.fingerprint || documents[id] == nil || state.backfillThrough != nil {
            // Battery: off screen inside the wait the library is not read for one chunk. This chunk is not sent (fail
            // closed), audio holds, and the next read (the change wake's, or on screen at once) settles it.
            if observation != nil, libraryReadWait() != nil { holdAudioForRead(); return false }
            await refresh(.chunk)
        }
        guard attempt == workerGeneration, state.enabled, includeAudio, !state.clearing,
              audioFingerprints[id] == receipt.fingerprint, documents[id] != nil,
              (!state.paused || !state.backfill.contains(id)) else { return false }
        // The database no longer holds this audio but the applied read still does (that read failed): never send the
        // older bytes. Back off rather than spin; the next good read deletes or replaces it.
        guard current == receipt.fingerprint else { throw Failure.unconfirmed }
        return try await confirmShareable(id) && attempt == workerGeneration && state.enabled && includeAudio && !state.clearing
    }
    /// The database is ahead of the snapshot, so the snapshot no longer counts as current (`readAppliedAtSignal`).
    private func holdAudioForRead() {
        audioHeldForRead = true; stale = true; readAppliedAtSignal = nil; readStartedAtSignal = nil; scheduleChangeWake()
    }
    /// Audio ready for its next step. Processing is the durable signal that segmentation has closed:
    /// text may update sooner, but audio must not chase a moving end.
    private func audioReady(_ id: String) -> Bool {
        ready(.audio(id)) && processed.contains(id) &&
            documentDigests[id].map { state.receipts[id] == $0 } == true &&
            (!state.paused || !state.backfill.contains(id)) && state.audio?[id]?.complete != true &&
            (state.audio?[id] == nil || state.audio?[id]?.fingerprint == audioFingerprints[id])
    }
    private func pendingText(setsCurrent: Bool) -> String? {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("mirror_text_scan", cost) }
        return documents.keys.sorted().first { id in
            guard let digest = documentDigests[id], let body = documents[id] else { return false }
            return ready(.text(id)) &&
                (state.receipts[id] != digest ||
                 (state.downgradedReceipts?.contains(id) == true && !accountProjectionUnsupported && !semanticOptInUnsupported && !calendarUnsupported)) &&
                (processed.contains(id) || state.backfill.contains(id) || state.receipts[id] != nil) &&
                (!state.paused || !state.backfill.contains(id) || !(state.receipts[id] ?? "").isEmpty) &&
                // A failed stale-audio deletion must finish before restoring its parent.
                (state.audio?[id] == nil || serverAudio.contains(id) || state.audio?[id]?.fingerprint == audioFingerprints[id]) &&
                !waitsForAccountProjection(body) && (setsCurrent || !carriesAccountSets(body))
        }
    }
    private func drain(attempt: Int) async {
        guard attempt == workerGeneration, !Task.isCancelled else { return }
        busy = true; unitStarted = Date()
        defer { if attempt == workerGeneration { worker = nil; busy = false; currentActivity = nil; unitStarted = nil; publish() } }
        while attempt == workerGeneration, !Task.isCancelled, let session {
            var item: Item = .clear
            exportDecision = nil
            do {
                // Each change already wakes a read; re-read here only when something changed since, or while a
                // read is still in flight (its changes aren't applied yet: a deleted or private recap must not upload).
                // Battery: off screen the worker never reads the whole library itself while the off-screen wait runs
                // (`offScreenReadInterval`), nor while another read is in flight (that read's kick resumes this work).
                // Meanwhile the snapshot is deferred: no recap text, account set or profile uploads from it. Deletions
                // and health still run (health has its own clock and route, so the server's 15-minute staleness mark is
                // never crossed without a library read), and audio chunks go only after the database is asked about
                // that recap alone (`MirrorDocument.mirroredAudio`). A snapshot with no commit seen since it was applied
                // (`readAppliedAtSignal`) counts as current: only commits during its own read marked it stale.
                let liveRevision = changeTables.relevantCommitRevision
                let throttled = state.enabled && !state.clearing && observation != nil && readInterval > 0
                let readInFlight = throttled && readsInFlight > 0
                if libraryLoaded, readStartedAtRevision != liveRevision { stale = true }
                let waitRuns = throttled && stale && libraryReadWait() != nil
                let fresh = libraryLoaded && readAppliedAtSignal == changeSignals && readAppliedAtRevision == liveRevision
                let deferRead = readInFlight || (waitRuns && !fresh)
                // After a failed read, wait out its backoff (the change wake reads again); meanwhile only deletions run.
                let backingOff = readFailures > 0 && lastReadFailure.map {
                    clock().timeIntervalSince($0) < Self.readRetryDelay(changeDelay: changeDelay, failures: readFailures)
                } == true
                if !readInFlight, !waitRuns, (stale && !backingOff) || readsInFlight > 0 { await refresh(.worker) }
                guard attempt == workerGeneration, !Task.isCancelled else { return }
                // Fail closed: after a read that could not be applied, the cached snapshot may hold a source made
                // private since, so nothing is uploaded from it (account sets, recaps that carry them, profiles).
                // Deletions and clearing still run, but only against a read that was applied (`libraryLoaded`, SYN-1);
                // uploads resume with the next good read. A deferred snapshot is treated the same way.
                let snapshotCurrent = readFailures == 0 && !deferRead && !widenedPendingRebuild
                let postReadRevision = changeTables.relevantCommitRevision
                // Account sets, the recap that carries them and profiles have no per-item database check, so they
                // require a live observation and a non-consuming writer revision matching the read start,
                // independent of throttling. Non-carrier text and audio keep per-item database checks right before sending.
                let setsCurrent = snapshotCurrent && libraryLoaded && observationReady &&
                    readStartedAtSignal == changeSignals && readStartedAtRevision == postReadRevision
                if state.clearing {
                    guard ready(.clear) else { return }
                    currentActivity = "Removing Shared Recaps"
                    try await send(path: "v1/mirror", method: "DELETE", token: session.token)
                    guard attempt == workerGeneration else { return }
                    clearAudioFiles(); state.clearing = false; state.receipts = [:]; state.downgradedReceipts = nil; state.audio = [:]; state.profiles = nil
                    healthSent = nil
                    state.accountProjection = nil; synchronizedUploads = []; save()
                    resetFailures()
                } else if state.enabled, libraryLoaded, let id = state.receipts.keys.sorted().first(where: { documents[$0] == nil && ready(.delete($0)) }) {
                    item = .delete(id)
                    // Audit 2: a conversation the owner deleted also stops its family shares on the server, in case
                    // the phone's own share sync never gets to it. One that only left the mirror stays shared.
                    var gone = false
                    if let rowID = Int64(id) {
                        gone = try await database.queue.read { db in
                            try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM conversation WHERE id=?)", arguments: [rowID]) ?? false
                        }
                    }
                    try await send(path: "v1/mirror/conversations/\(id)", method: "DELETE", token: session.token,
                                   headers: gone ? ["X-Recap-Deleted": "1"] : [:])
                    guard attempt == workerGeneration else { return }
                    removeAudio(id); state.receipts[id] = nil; state.downgradedReceipts?.remove(id); save()
                    resolved(.text(id)); resolved(.audio(id))
                } else if state.enabled, setsCurrent, !accountProjectionUnsupported,
                          ready(.account), let body = accountProjection, state.accountProjection != accountHash(body) {
                    guard let expectedRevision = readStartedAtRevision else { stale = true; scheduleChangeWake(); continue }
                    let setsFresh = await confirmSetsFresh(expectedRevision: expectedRevision)
                    guard attempt == workerGeneration, !Task.isCancelled else { return }
                    guard setsFresh, accountProjection == body,
                          changeTables.relevantCommitRevision == expectedRevision else {
                        stale = true; scheduleChangeWake(); continue
                    }
                    item = .account
                    var wire = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                    wire["updated_at"] = Int64(Date().timeIntervalSince1970 * 1000)
                    wire["projection_updated_at"] = projectionGeneration
                    do {
                        try await send(path: "v1/mirror/account", method: "PUT",
                                       body: JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys]), token: session.token,
                                       optionalRoute: true, optionalFields: true)
                    } catch Failure.unsupportedFields {
                        throw Failure.unsupported
                    }
                    guard attempt == workerGeneration else { return }
                    state.accountProjection = accountHash(body); save()
                } else if state.enabled, !accountProjectionUnsupported, !healthUnsupported, ready(.health),
                          state.accountProjection != nil, let current = health,
                          healthSent != healthHash(current) || Date().timeIntervalSince(healthSentAt) >= healthInterval {
                    // After the account sets were accepted once, so the server has the account before its health. A later
                    // change to them need not go first: health carries none of their content, and off screen they may wait
                    // for a read with no commit during it (`setsCurrent`), which must not hold health past 15 minutes.
                    item = .health
                    // Read again so the ages are current when sent.
                    healthReadTicket &+= 1
                    let ticket = healthReadTicket
                    let fresh = try await database.queue.read { try Self.healthData($0) }
                    guard attempt == workerGeneration else { return }
                    let value = try JSONSerialization.jsonObject(with: fresh)
                    let wire: [String: Any] = ["health": value, "updated_at": Int64(Date().timeIntervalSince1970 * 1000)]
                    try await send(path: "v1/mirror/health", method: "PUT",
                                   body: JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys]), token: session.token, optionalRoute: true)
                    guard attempt == workerGeneration else { return }
                    // A newer refresh may have replaced `health` meanwhile; it is compared on the next pass.
                    if ticket > appliedHealthTicket {
                        appliedHealthTicket = ticket
                        health = fresh
                    }
                    healthSent = healthHash(fresh); healthSentAt = Date()
                } else if state.enabled, libraryLoaded, let id = (state.audio ?? [:]).keys.sorted().first(where: { !serverAudio.contains($0) && state.audio?[$0]?.fingerprint != audioFingerprints[$0] && ready(.delete($0)) }) {
                    item = .delete(id)
                    // No audio-only DELETE exists. Delete the stale parent, then restore current text.
                    try await send(path: "v1/mirror/conversations/\(id)", method: "DELETE", token: session.token)
                    guard attempt == workerGeneration else { return }
                    removeAudio(id); state.receipts[id] = "audio-removed"; save()
                    resolved(.audio(id))
                } else if state.enabled, snapshotCurrent, let id = pendingText(setsCurrent: setsCurrent),
                          let body = documents[id], let digest = documentDigests[id] {
                    item = .text(id)
                    currentActivity = activity("Sharing Recap", id: id)
                    guard var wire = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw Failure.rejected }
                    let optedInDocument = wire[MirrorDocument.semanticOptInKey] as? Bool == true ? body : nil
                    // SRVAUD1: the server plays a recap's audio only while the owner shares audio with Claude.
                    if !includeAudio { wire[MirrorDocument.serverAudioKey] = nil }
                    let expectedRevision = readStartedAtRevision
                    let confirmed = try await confirmShareable(id, optedInDocument: optedInDocument)
                    guard attempt == workerGeneration, !Task.isCancelled else { return }
                    // Gone or private: the applied read dropped it, so the next pass deletes any earlier copy instead.
                    guard confirmed, state.enabled, !state.clearing, documents[id] == body else { continue }
                    let carriesProjection = wire["account_projection"] as? Bool == true
                    if carriesProjection {
                        guard let expectedRevision else { stale = true; scheduleChangeWake(); continue }
                        let setsFresh = await confirmSetsFresh(expectedRevision: expectedRevision)
                        guard attempt == workerGeneration, !Task.isCancelled else { return }
                        guard setsFresh, documents[id] == body,
                              changeTables.relevantCommitRevision == expectedRevision else {
                            stale = true; scheduleChangeWake(); continue
                        }
                    }
                    // Persist the intent before sending, so a kill after PUT still permits a later delete.
                    if state.receipts[id] == nil { state.receipts[id] = ""; save() }
                    if carriesProjection, changeTables.relevantCommitRevision != expectedRevision {
                        stale = true; scheduleChangeWake(); continue
                    }
                    // Capture the projection paired with this document. A refresh may replace the
                    // uploader's live snapshot while the request is awaiting its response.
                    let sentProjection = carriesProjection ? accountProjection : nil
                    wire["updated_at"] = Int64(Date().timeIntervalSince1970 * 1000)
                    wire["projection_updated_at"] = carriesProjection ? projectionGeneration : 0
                    let schema: ConversationSchema
                    do {
                        schema = try await sendConversation(wire, id: id, body: body,
                                                            expectedRevision: carriesProjection ? expectedRevision : nil,
                                                            token: session.token, attempt: attempt)
                    } catch Failure.stalePayload {
                        continue
                    }
                    guard attempt == workerGeneration else { return }
                    // Pace first: save() publishes, and the screen should never see the receipt without it.
                    state.receipts[id] = digest
                    // SRVAUD1 (Hunt 3 SYNC-2): the server took the descriptor, so it marks the earlier copy as no longer
                    // the phone's (server_audio.save) and plays its own recording; forget that copy here (see apply).
                    if schema != .legacy, wire[MirrorDocument.serverAudioKey] != nil, state.audio?[id] != nil { removeAudio(id) }
                    if schema == .full {
                        state.downgradedReceipts?.remove(id)
                    } else {
                        if state.downgradedReceipts == nil { state.downgradedReceipts = [] }
                        state.downgradedReceipts?.insert(id)
                    }
                    if schema != .legacy, let projection = sentProjection {
                        // A carrier supersedes any earlier standalone receipt. Without this, a
                        // later return to that old value can incorrectly skip a withdrawal.
                        state.accountProjection = accountHash(projection)
                    }
                    acknowledged(chunk: false); save()
                } else if state.enabled, libraryLoaded, !profilesUnsupported, let id = (state.profiles ?? [:]).keys.sorted().first(where: { profileDocuments[$0] == nil && ready(.profile($0)) }) {
                    // PRF1: a person or pet left with nothing eligible (or deleted) leaves the mirror.
                    item = .profile(id)
                    try await send(path: "v1/mirror/people/\(id)", method: "DELETE", token: session.token, optionalRoute: true)
                    guard attempt == workerGeneration else { return }
                    state.profiles?[id] = nil; save()
                } else if state.enabled, setsCurrent, !profilesUnsupported, let id = profileDocuments.keys.sorted().first(where: { id in
                    ready(.profile(id)) && profileDocuments[id].map { state.profiles?[id] != hash($0) } == true
                }), let body = profileDocuments[id] {
                    guard let expectedRevision = readStartedAtRevision else { stale = true; scheduleChangeWake(); continue }
                    let setsFresh = await confirmSetsFresh(expectedRevision: expectedRevision)
                    guard attempt == workerGeneration, !Task.isCancelled else { return }
                    guard setsFresh, profileDocuments[id] == body,
                          changeTables.relevantCommitRevision == expectedRevision else {
                        stale = true; scheduleChangeWake(); continue
                    }
                    item = .profile(id)
                    currentActivity = "Sharing profiles"
                    // Persist the intent before sending, so a kill after PUT still permits a later delete.
                    if state.profiles?[id] == nil { var sent = state.profiles ?? [:]; sent[id] = ""; state.profiles = sent; save() }
                    guard var wire = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw Failure.rejected }
                    wire["updated_at"] = Int64(Date().timeIntervalSince1970 * 1000)
                    try await send(path: "v1/mirror/people/\(id)", method: "PUT", body: JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys]), token: session.token, optionalRoute: true)
                    guard attempt == workerGeneration else { return }
                    state.profiles?[id] = hash(body); save()
                } else if state.enabled, readFailures == 0, !audioHeldForRead, !widenedPendingRebuild, includeAudio,
                          let id = audio.keys.sorted().first(where: { audioReady($0) }), exportMayStart() {
                    item = .audio(id)
                    if deferRead {
                        // A deferred snapshot: ask the database about this recap alone before any audio request. A
                        // disagreement (deleted, private, forgotten, changed) holds audio until the next read.
                        let current = try await currentAudioFingerprint(id)
                        guard attempt == workerGeneration, !Task.isCancelled else { return }
                        guard current == audioFingerprints[id] else { holdAudioForRead(); continue }
                    }
                    currentActivity = activity("Uploading Audio", id: id)
                    let previousIndex = state.audio?[id]?.next ?? 0
                    try await uploadAudio(id, session: session, attempt: attempt)
                    guard attempt == workerGeneration, !Task.isCancelled else { return }
                    // Status/manifest success alone must not reset repeated chunk failure backoff.
                    if (state.audio?[id]?.next ?? 0) == previousIndex { continue }
                    acknowledged(chunk: true); publish()
                } else {
                    let deferredAudio = state.enabled && includeAudio && audio.keys.contains { audioReady($0) }
                    // Only pacing needs a timer. Failed audio already owns its backoff task;
                    // installing a second sleeper for it can keep replacing the sole worker and
                    // makes stop/retry races surface as CancellationError instead of retry state.
                    if !deferredAudio { exportWait = nil; exportWaitingSince = nil }
                    else if let decision = exportDecision { wakeAudioLater(decision, attempt: attempt) }
                    // A deferred or stale snapshot is read again by the change wake (or at once when Recap comes on screen).
                    if deferRead || stale { scheduleChangeWake() }
                    wakeForHealthLater(attempt: attempt)
                    return
                }
                resolved(item)
            } catch {
                guard attempt == workerGeneration, !Task.isCancelled else { return }
                switch error {
                case Failure.writer:
                    message = "Only the writer iPhone can upload."; writerClaimRequired = true; refused = true; return
                case Failure.signIn:
                    message = "Sign in again to upload recaps."; refused = true; return
                case Failure.unsupported:
                    // Optional additions wait for a server upgrade; ordinary recaps keep syncing.
                    if item == .account { accountProjectionUnsupported = true } else if item == .health { healthUnsupported = true } else { profilesUnsupported = true }
                    resolved(item)
                default:
                    BackgroundRetryDiagnostics.record("mirror_item", error)
                    if case .audio(let id) = item, let receipt = state.audio?[id] { synchronizedUploads.remove(receipt.uploadID) }
                    let explanation: String
                    switch error {
                    case is URLError:
                        explanation = state.clearing ? "Waiting for a connection to remove recaps from Claude. Retrying automatically." : "Waiting for a connection. Retrying automatically."
                    case Failure.audioPreparation:
                        explanation = "Couldn't prepare audio for one recap. Other recaps keep uploading."
                    case Failure.rejected:
                        explanation = "Recap's server couldn't accept one recap. Other recaps keep uploading."
                    case Failure.conflict:
                        explanation = "One recap conflicts with the server copy. Retrying automatically."
                    case Failure.retry, is DecodingError:
                        explanation = "Recap's server couldn't take this right now. Retrying automatically."
                    default:
                        explanation = "Couldn't upload one recap. Retrying automatically."
                    }
                    backoff(item, message: explanation, attempt: attempt)
                }
                // SO-E: no estimate while a failure shows; the failed attempt's time isn't a unit's pace.
                estimatedSecondsRemaining = nil; unitStarted = Date()
                // Skip only this stage during its own backoff; keep draining unrelated recaps.
            }
        }
    }
}

/// Removes the uploader's notification observers when it goes away.
private final class MirrorConditionObservers {
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    func add(_ token: NSObjectProtocol, center: NotificationCenter) { observers.append((center, token)) }
    deinit { for observer in observers { observer.center.removeObserver(observer.token) } }
}

import GRDB
import SwiftUI
import OSLog
import BackgroundTasks

@MainActor
protocol TranscriptCatchUpScheduling {
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void
}
@MainActor
struct TranscriptCatchUpScheduler: TranscriptCatchUpScheduling {
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        let task = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }
}

/// Joins foreground work to a catch-up pass owned by BGProcessingTask. A foreground request must
/// not inspect or remove its durable upgrade request until that pass has released the queue.
@MainActor
final class BackgroundCatchUpGate {
    private(set) var isRunning = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func begin() -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        return true
    }

    func finish() {
        guard isRunning else { return }
        isRunning = false
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    func waitUntilFinished() async {
        guard isRunning else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

@MainActor
final class TranscriptsModel: ObservableObject {
    static let shared = TranscriptsModel()
    nonisolated static let didDrain = Notification.Name("RecapConversationsDrained")
    lazy var importsModel = ImportsModel(transcripts: self)
    @Published var transcriptionProgress: [SegmentTranscriptionProgress] = []
    @Published var overallTranscription: TranscriptionProgress?
    /// `overallTranscription` without the audio the Recap server owns: what a phone pass will transcribe (FAST1).
    private(set) var phoneTranscription: TranscriptionProgress?
    private let progressReader = TranscriptionProgressReader()
    private var progressScope: Set<Int64> = []
    private var overallEstimate = TranscriptionTimeEstimate()
    private var continued: ContinuedTranscription
    @Published private(set) var continuationAvailable = false
    private var continuedExpired = false
    var transcriptionIsRunning: Bool { busy || backgroundRun.isRunning || backgroundCatchUpRunning }
    @Published private(set) var transcriptionWaitReason: String?
    @Published private(set) var transcriptionSegmentID: Int64?
    @Published private var transcriptionCurrentTime: Int64?
    @Published private var backgroundCatchUpRunning = false
    private let backgroundCatchUpGate = BackgroundCatchUpGate()
    private var activityObserver: NSObjectProtocol?
    private var transcriberSettingsObserver: NSObjectProtocol?
    private var transcriptionRouteSignature: TranscriptionRouteSignature?
    var transcriptionAudioTime: String? {
        guard let item = transcriptionProgress.first(where: { $0.segmentID == transcriptionSegmentID })
                ?? transcriptionProgress.filter(\.pending).min(by: { $0.start < $1.start }) else { return nil }
        guard item.timeKnown else { return "Recording time unknown" }
        let anchor = transcriptionCurrentTime ?? item.start
        let conversation = conversations.first { card in
            card.lines.contains { $0.segmentID == item.segmentID }
                && card.startMilliseconds <= anchor && card.endMilliseconds > anchor
        }
        let time = conversation?.timeLabel ?? Date(timeIntervalSince1970: Double(anchor) / 1000).formatted(date: .abbreviated, time: .shortened)
        return "Audio from \(time)"
    }
    @Published var chunks: [TranscriptChunk] = []
    @Published var conversations: [RecapConversation] = []
    @Published private(set) var allConversations: [RecapConversation] = []
    /// True once Home's snapshot has loaded at least once, even when it holds no recaps.
    private(set) var recapsLoaded = false
    /// PT0's Show background audio control sets this and reloads the retained snapshot.
    @Published var bookmarkedOnly = false { didSet { reloadRecaps() } }
    @Published var showNotConversations = false { didSet { reloadRecaps() } }
    /// PT1b: how many conversations Not a conversation hides, for the Show hidden control.
    @Published var hiddenCount = 0
    @Published var updatedAt: Date?
    @Published var recapWarning: String?
    @Published var status = ""
    @Published var busy = false { didSet { if busy != oldValue { busyChanged() } } }
    @Published var playing: Int64?
    private(set) var importPlacement: OutsideAudioPlacement?
    private var segmentObserver: NSObjectProtocol?
    var importConverting = false { didSet { updateIdleTimer() } }
    private var unsealedImports = false
    /// The screen stays on for imports, and while a foreground pass runs with a backlog left.
    private func updateIdleTimer() {
        guard !stoppingForDeletion else { return }
        setIdleTimerDisabled(isActive() && (importConverting || unsealedImports || (busy && backlogRemains)))
    }
    /// Tests inject this: the hosted app's own model also drives `UIApplication.isIdleTimerDisabled`, so a test that
    /// reads the global can see that model's writes instead of its own.
    private var setIdleTimerDisabled: (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    private var backlogRemains = false
    private var deletion: Task<Void, Never>?
    private var stoppingForDeletion: Bool { deletion != nil }
    private var overnightPass: Task<Bool, Never>?
    private var idleRequested = false
    private var backlogRequested = false
    private(set) var backlogCheck: Task<Void, Never>?
    private var readPendingAudio: @MainActor (TranscriptRepository) async throws -> Bool = { repository in
        try await Task.detached(priority: .utility) { try repository.hasPendingAudio() }.value
    }
    private func busyChanged() {
        idleRequested = busy && !stoppingForDeletion && repository != nil
        guard idleRequested else { backlogRemains = false; updateIdleTimer(); return }
        checkBacklog()
    }
    private let backgroundRun: TranscriptionBackgroundRun
    private var catchUpScheduler: any TranscriptionCatchUpScheduling<BGProcessingTaskRequest>
    private var repository: TranscriptRepository?
    private var upgrades: TranscriptionUpgradeQueue?
    private var coordinator: TranscriptionCoordinator?
    let playback = TranscriptPlayback()
    private var job: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var audioCloseObserver: NSObjectProtocol?
    private var storage: RecapStorage?
    private var pendingCatchUp = false
    private var cancelTimer: (() -> Void)?
    private var builder: ConversationBuilder?
    private var conversationEditor: ConversationOperations?
    /// Live extraction (P6); model tests can inject a runtime over scratch storage.
    private var processing: ProcessingRuntime?
    private var drainObserver: NSObjectProtocol?
    private var serverVoicesObserver: NSObjectProtocol?
    private(set) var isDraining = false
    private var drainAgain = false
    private(set) var lastDrainError: Error?
    private var reloadJob: Task<Void, Never>?
    private var displayReads: [UUID: Task<Void, Never>] = [:]
    private var reloadGeneration = 0
    private var recapJob: Task<Void, Never>?
    private var recapGeneration = 0
    private var recapsEnabled = false
    private var isActive: () -> Bool = { UIApplication.shared.applicationState == .active }
    private var scheduler: any TranscriptCatchUpScheduling = TranscriptCatchUpScheduler()
    /// BKG1: background time for passes and drains. Production uses the system's; nil (tests that
    /// do not inject one) keeps the old rule that nothing runs off screen without a system task.
    private var backgroundTime: BackgroundTime.System?
    /// The pass's and the drain's database reads run at utility priority so they yield to live capture and
    /// transcription. Timing-bound tests raise it: on a loaded Xcode Cloud clone, utility work can run seconds late
    /// (an off-screen pass that normally takes 0.3 seconds once took over 10 seconds).
    private var passWorkPriority: TaskPriority = .utility
    /// The background time the running pass holds, from its start until it ends or iOS reclaims it.
    private var passHold: BackgroundTime.Hold?
    /// Battery: whether a pass may start off screen (BackgroundPowerPolicy). Production reads the
    /// phone; nil (tests that do not inject it) starts every off-screen pass, as before.
    private var power: BackgroundPower?
    /// When the oldest audio waiting for an off-screen pass started waiting. Cleared once a pass
    /// leaves nothing waiting.
    private(set) var oldestWaitingSince: Date?
    /// The one deferred look at a batch's due time; a newer look replaces it.
    private var cancelPowerWait: (() -> Void)?
    private var powerObservers: [NSObjectProtocol] = []
    private var drainJob: Task<Void, Never>?
    /// Stage 0 shadow pass launcher (`startShadowPass`). Set in the app; nil in the test host unless a test sets it.
    var launchShadowPass: ((BoundaryObservation.Mode) -> Void)?
    /// The app's shadow runner, kept so account deletion can stop the pass in flight.
    private var shadowRunner: BoundaryShadowRunner?
    /// Test seam for drain hand-offs and the final read barrier during shutdown.
    var drainTrace: ((String) -> Void)?
    private var readChunks: ((Date, String) throws -> [TranscriptChunk])?
    var day = Date()
    var query = ""
    init() {
        continued = ContinuedTranscription()
        backgroundRun = TranscriptionBackgroundRun(); catchUpScheduler = BackgroundTranscriptionScheduler()
        backgroundTime = .live; power = .live
        #if DEBUG
        // The native support-export UI fixture uses an empty scratch database and starts no services.
        if ProcessInfo.processInfo.arguments.contains("-RecapSupportExportFixture") { return }
        #endif
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        do {
            let storage = try RecapStorage.shared.get()
            let repository = try TranscriptRepository(storage: storage, holdCoverageUntilFirstListing: true)
            let backgroundRun = backgroundRun
            // CTX1: the chosen engine writes the first transcript (Cloud in Cloud mode), 30 s at a time;
            // Apple runs only when the chosen engine cannot.
            let transcriber = TranscriberRuntime.make(repository: repository, background: backgroundRun)
            upgrades = transcriber.queue
            configure(storage: storage, repository: repository,
                coordinator: TranscriptionCoordinator(repository: repository, maxChunkSeconds: 30, storage: storage,
                                                      speakers: SpeakerDiarizationPass(repository: repository, appState: Self.applicationState), draft: transcriber.draft, mayRun: {
                    if backgroundRun.isRunning { return true }
                    return await MainActor.run { UIApplication.shared.applicationState == .active }
                }) { SpeechAnalyzerEngine() })
            // Start the process's runtime on every launch, shared with background refresh.
            // It is nil only when storage cannot open; missing keys pause sends in the transport.
            if let processing = ProcessingRuntime.shared() {
                self.processing = processing
                processing.launch()
            }
            // Retry failed transcription right away when the app opens or the network returns,
            // then resume backoff (TranscriptionRetry).
            TranscriptionRetry.wake()
            TranscriberWiFi.shared.onReconnect = { [weak self] in
                TranscriptionRetry.wake()
                Task { @MainActor in TranscriberRuntime.resetCloudFailure(); self?.catchUp() }
            }
            foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                TranscriptionRetry.wake()
                Task { @MainActor in self?.enteredForeground() }
            }
            let database = storage.database, root = storage.root
            recapWait = { RecapWait.current(database: database, root: root) }
            // A saved key or the On-Device Only switch changes what can write a waiting recap.
            recapWaitObserver = NotificationCenter.default.addObserver(forName: ProviderSettings.didChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if self?.recapsEnabled == true { self?.reloadRecaps() } }
            }
            hostedMembershipObserver = NotificationCenter.default.addObserver(forName: .hostedMembershipChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if self?.recapsEnabled == true { self?.reloadRecaps() } }
            }
            backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.enteredBackground() }
            }
            // Battery: the charger or Low Power Mode changing may let waiting audio start.
            let powerChanges: [Notification.Name] = [UIDevice.batteryStateDidChangeNotification, .NSProcessInfoPowerStateDidChange]
            for name in powerChanges {
                powerObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.powerChanged() }
                })
            }
            Task { [weak self] in self?.catchUp() }
        } catch { status = error.localizedDescription }
    }
    init(storage: RecapStorage, repository: TranscriptRepository, coordinator: TranscriptionCoordinator,
         isActive: @escaping () -> Bool, scheduler: any TranscriptCatchUpScheduling,
         readChunks: ((Date, String) throws -> [TranscriptChunk])? = nil,
         catchUpScheduler: any TranscriptionCatchUpScheduling<BGProcessingTaskRequest> = BackgroundTranscriptionScheduler(),
         backgroundRun: TranscriptionBackgroundRun = TranscriptionBackgroundRun(),
         continued: ContinuedTranscription? = nil, backgroundTime: BackgroundTime.System? = nil,
         power: BackgroundPower? = nil, upgrades: TranscriptionUpgradeQueue? = nil, offScreenRecapsInterval: TimeInterval = 0,
         passWorkPriority: TaskPriority = .utility,
         readPendingAudio: (@MainActor (TranscriptRepository) async throws -> Bool)? = nil,
         idleTimer: ((Bool) -> Void)? = nil, processing: ProcessingRuntime? = nil) {
        if let idleTimer { self.setIdleTimerDisabled = idleTimer }
        if let readPendingAudio { self.readPendingAudio = readPendingAudio }
        self.processing = processing
        self.continued = continued ?? ContinuedTranscription()
        self.passWorkPriority = passWorkPriority
        self.offScreenRecapsInterval = offScreenRecapsInterval
        self.upgrades = upgrades
        self.isActive = isActive; self.scheduler = scheduler; self.backgroundTime = backgroundTime; self.power = power
        self.catchUpScheduler = catchUpScheduler; self.backgroundRun = backgroundRun
        configure(storage: storage, repository: repository, coordinator: coordinator)
        if let readChunks { self.readChunks = readChunks }
    }
    private func configure(storage: RecapStorage, repository: TranscriptRepository, coordinator: TranscriptionCoordinator) {
        self.storage = storage; self.repository = repository; self.coordinator = coordinator
        activityObserver = NotificationCenter.default.addObserver(forName: TranscriptionActivity.changed, object: nil, queue: .main) { [weak self] notification in
            guard let root = notification.object as? URL, root == repository.root else { return }
            let segment = notification.userInfo?["segmentID"] as? Int64
            let reason = notification.userInfo?["reason"] as? String
            let at = notification.userInfo?["at"] as? Int64
            Task { @MainActor [weak self] in
                guard let self else { return }
                if reason == nil { self.continued.noteActivity() } // a wait is not progress
                guard self.transcriptionIsRunning else { return }
                self.transcriptionSegmentID = segment; self.transcriptionCurrentTime = at; self.transcriptionWaitReason = reason
            }
        }
        importPlacement = OutsideAudioPlacement(repository: repository)
        segmentObserver = NotificationCenter.default.addObserver(forName: TranscriptionCoordinator.didCommitSegment, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.committed() }
        }
        let prefix = storage.root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        // Delivered on the posting thread and handed to the main actor without waiting: the capture store's idle close
        // posts this on its own queue, which the main thread may be waiting on (`CaptureStore.append`, `flush`).
        audioCloseObserver = NotificationCenter.default.addObserver(forName: CaptureStore.didCloseFile, object: nil, queue: nil) { [weak self] notification in
            guard let url = notification.object as? URL,
                  url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(prefix) else { return }
            Task { @MainActor in self?.catchUp() }
        }
        let signals = ConversationAudioSignals(root: storage.root, marks: BoundaryMarks(root: storage.root))
        let processingStore = ProcessingStore(database: storage.database)
        conversationEditor = ConversationOperations(store: processingStore)
        builder = ConversationBuilder(store: processingStore, coverage: { try repository.coverage(in: $0) },
                                      audioSignals: { try signals.read($0, chunks: $1) },
                                      markAutomaticTemplateEligible: true)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            // Conversation ending, stage 0. The settings are read once here, at launch, never on a drain.
            let settings = ConversationEndingSettings.shared
            _ = settings.mode; _ = settings.clips
            let runner = BoundaryShadowRunner(), memory = BoundaryShadow.Memory()
            let database = repository.database, root = repository.root
            shadowRunner = runner
            launchShadowPass = { mode in
                let clips = settings.clips == .foreground
                runner.launch { BoundaryShadow.runQuietly(database: database, root: root, mode: mode, clips: clips, memory: memory) }
            }
            // The 14-day retention holds whatever the switch says: one prune at launch (never on a drain, so
            // off still does nothing during one).
            runner.prune { _ = try? BoundaryShadow.prune(database: database, now: Int64((Date().timeIntervalSince1970 * 1000).rounded())) }
        }
        // Transcription announces a finished run (including a swap) by notification; no callback.
        drainObserver = NotificationCenter.default.addObserver(forName: TranscriptionCoordinator.didFinishRun, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.drain() }
        }
        // Cloud stage 1: server text applied with its voices left to the phone. A pass closes the conversation and
        // labels it (SPK5's after-close step); with recording stopped, no other pass would come.
        serverVoicesObserver = NotificationCenter.default.addObserver(forName: ServerProcessingEngine.voicesForPhone, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.catchUp() }
        }
        transcriptionRouteSignature = TranscriptionRouteSignature.current
        transcriberSettingsObserver = NotificationCenter.default.addObserver(forName: TranscriberSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            // In particular, Cloud -> On iPhone must not wait for the old retry timer.
            Task { @MainActor in
                let next = TranscriptionRouteSignature.current
                guard next != self?.transcriptionRouteSignature else { return }
                self?.transcriptionRouteSignature = next
                // A Cloud request may already have been paid for. Let its current batch commit;
                // catchUp marks a follow-up pass pending and applies the new route afterward.
                self?.catchUp()
            }
        }
        playback.repository = repository
        readChunks = { try repository.chunks(day: $0, query: $1) }
    }
    deinit {
        let assertion = continued
        Task { @MainActor in assertion.end(.handedOff) }; backgroundRun.set(false)
        job?.cancel(); reloadJob?.cancel(); recapJob?.cancel(); cancelTimer?(); cancelPowerWait?()
        backlogCheck?.cancel()
        for observer in powerObservers { NotificationCenter.default.removeObserver(observer) }
        if let activityObserver { NotificationCenter.default.removeObserver(activityObserver) }
        if let audioCloseObserver { NotificationCenter.default.removeObserver(audioCloseObserver) }
        if let segmentObserver { NotificationCenter.default.removeObserver(segmentObserver) }
        if let drainObserver { NotificationCenter.default.removeObserver(drainObserver) }
        if let serverVoicesObserver { NotificationCenter.default.removeObserver(serverVoicesObserver) }
        if let transcriberSettingsObserver { NotificationCenter.default.removeObserver(transcriberSettingsObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let recapWaitObserver { NotificationCenter.default.removeObserver(recapWaitObserver) }
        if let hostedMembershipObserver { NotificationCenter.default.removeObserver(hostedMembershipObserver) }
        recapWaitRecheck?.cancel()
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }
    /// A replaced display request can still be inside its detached database
    /// read. Keep it until it returns, even when a newer request owns the UI.
    private func displayRead(_ read: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.displayReads[id] = nil }
            guard !Task.isCancelled else { return }
            await read()
        }
        displayReads[id] = task
        return task
    }
    func reload() {
        guard !stoppingForDeletion, let readChunks else { return }
        reloadGeneration += 1
        let generation = reloadGeneration, selectedDay = day, selectedQuery = query
        reloadJob?.cancel()
        // The database read cannot run on Bluetooth's main callback queue.
        reloadJob = displayRead { [weak self] in
            do {
                let result = try await Task.detached(priority: .userInitiated) { try readChunks(selectedDay, selectedQuery) }.value
                guard let self, !Task.isCancelled, generation == self.reloadGeneration else { return }
                self.chunks = result
                if self.recapsEnabled { self.reloadRecaps(fromCommit: true) }
            } catch {
                guard let self, !Task.isCancelled, generation == self.reloadGeneration else { return }
                self.status = error.localizedDescription
            }
        }
    }
    /// The same Home snapshot and repository, including on a foreground intent's cold launch.
    func recapsForOpening() async throws -> [RecapConversation] {
        guard let repository else { return [] }
        return try await Task.detached(priority: .userInitiated) { try ConversationGrouping.foldOngoing(repository.recapSnapshot().conversations) }.value
    }
    /// Battery: off screen nobody sees Home, yet commits arrive every few seconds while the pendant records (each ring
    /// read registers a capture file). So off screen the whole-library snapshot runs at most once per this interval, and
    /// at once when Recap comes on screen. Zero: no limit (tests).
    private var offScreenRecapsInterval: TimeInterval = 600
    private var lastRecapsReload: Date?
    /// Why a first recap cannot be written now. The app sets it; test models keep reading as being written.
    var recapWait: @Sendable () -> RecapWait = { RecapWait() }
    private var recapWaitRecheck: Task<Void, Never>?
    private var recapWaitObserver: NSObjectProtocol?
    private var hostedMembershipObserver: NSObjectProtocol?
    private var deferredRecapsReload: Task<Void, Never>?
    /// `fromCommit`: the reload follows a database commit and may wait off screen. An explicit edit, delete or filter
    /// change reloads at once, so what hangs off the list (family shares) follows it without the off-screen wait.
    func reloadRecaps(fromCommit: Bool = false) {
        guard !stoppingForDeletion else { return }
        recapsEnabled = true
        guard let repository else { return }
        if fromCommit, offScreenRecapsInterval > 0, !isActive(), let last = lastRecapsReload {
            let wait = offScreenRecapsInterval - Date().timeIntervalSince(last)
            if wait > 0 {
                guard deferredRecapsReload == nil else { return }
                deferredRecapsReload = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.deferredRecapsReload = nil
                    self.reloadRecaps()
                }
                return
            }
        }
        deferredRecapsReload?.cancel(); deferredRecapsReload = nil
        lastRecapsReload = Date()
        recapGeneration += 1; let request = recapGeneration
        recapJob?.cancel()
        // Smoothness: during catch-up a commit lands every few seconds, and most change nothing Home shows. The cards
        // are built and compared off the main actor, and Home is only told when they changed, so an unchanged reload
        // never re-renders the whole list mid-scroll.
        let previousAll = allConversations, previousVisible = conversations, loaded = recapsLoaded
        let showNot = showNotConversations, bookmarked = bookmarkedOnly, wait = recapWait
        recapJob = displayRead { [weak self] in
            do {
                let (result, cards, visible, allSame, visibleSame) = try await Task.detached(priority: .userInitiated) {
                    HeatActivity.mark("home_reload", started: true)
                    defer { HeatActivity.mark("home_reload", started: false) }
                    let heatCost = HeatActivity.begin(); defer { HeatActivity.end("home_reload", heatCost) } // CPU per step (cloud-only audit)
                    let result = try repository.recapSnapshot()
                    // TDY1: one card per ongoing talk, everywhere the library is listed or opened.
                    var cards = ConversationGrouping.foldOngoing(result.conversations)
                    if cards.contains(where: \.needsFirstRecap) {
                        let waiting = wait(), now = Int64(Date().timeIntervalSince1970 * 1000)
                        for index in cards.indices {
                            cards[index].wait(for: waiting.reason(startMilliseconds: cards[index].startMilliseconds,
                                                                 endMilliseconds: cards[index].endMilliseconds, now: now))
                        }
                    }
                    let visible = ConversationGrouping.visible(cards, showNotConversations: showNot, bookmarkedOnly: bookmarked)
                    return (result, cards, visible, loaded && cards == previousAll, loaded && visible == previousVisible)
                }.value
                guard let self, !Task.isCancelled, self.recapGeneration == request else { return }
                self.unsealedImports = result.conversations.contains { $0.importID != nil && !$0.allSealed }
                    || self.transcriptionProgress.contains { $0.importID != nil && !$0.sealed }; self.updateIdleTimer()
                let hidden = result.conversations.filter(\.isAmbient).count
                if hidden != self.hiddenCount { self.hiddenCount = hidden }
                if !allSame { self.allConversations = cards }
                self.recapsLoaded = true
                self.recheckRecapWait(cards.contains { $0.recapWait == RecapWait.gettingReady })
                if !visibleSame { self.conversations = visible; self.updatedAt = .now }
                if result.warning != self.recapWarning { self.recapWarning = result.warning }
            } catch {
                guard let self, !Task.isCancelled, self.recapGeneration == request else { return }
                self.recapWarning = "Conversations could not be updated: \(error.localizedDescription)"
            }
        }
    }
    /// Apple's model gives no notice when it becomes ready, so look again while the app is open.
    private func recheckRecapWait(_ gettingReady: Bool) {
        recapWaitRecheck?.cancel(); recapWaitRecheck = nil
        guard gettingReady, isActive() else { return }
        recapWaitRecheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            await ProviderSettings.offerNewcomerDefault()
            guard let self, !Task.isCancelled else { return }
            self.processing?.kick()
            self.reloadRecaps()
        }
    }
    // CS1/PT0: all controls share these operations and wake the existing queue after commit.
    @discardableResult func separate(_ conversation: Int64, at line: Int) async throws -> ConversationOperations.UndoToken {
        try await editConversation { try $0.separate(conversation, at: line) }
    }
    @discardableResult func combine(_ a: Int64, _ b: Int64) async throws -> ConversationOperations.UndoToken {
        try await editConversation { try $0.combine(a, b) }
    }
    /// PT1b: the owner's Combine with… and drag join any two conversations.
    @discardableResult func combineAny(_ a: Int64, _ b: Int64) async throws -> ConversationOperations.UndoToken {
        try await editConversation { try $0.combineAny(a, b) }
    }
    @discardableResult func separate(_ conversation: Int64, atTime point: Int64) async throws -> ConversationOperations.UndoToken {
        try await editConversation { try $0.separate(conversation, atTime: point) }
    }
    func joins(start: Int64, end: Int64) async throws -> [ConversationOperations.Join] {
        guard let conversationEditor else { return [] }
        return try await Task.detached(priority: .userInitiated) { try conversationEditor.joins(start: start, end: end) }.value
    }
    @discardableResult func markNotConversation(_ conversation: Int64, _ value: Bool = true, reason: ConversationLearning.Reason = .other) async throws -> ConversationOperations.UndoToken {
        try await editConversation { try $0.markNotConversation(conversation, value, reason: reason) }
    }
    func setBookmark(_ conversation: Int64, _ value: Bool) async throws {
        guard let repository else { throw ConversationOperations.OperationError.missingConversation }
        try await Task.detached(priority: .userInitiated) {
            try ConversationBookmarks.set(value, conversation: conversation, database: repository.database)
        }.value
        reloadRecaps()
        NotificationCenter.default.post(name: Self.didDrain, object: nil)
    }
    /// IMP1: the owner's importance mark; returns the mark it replaced, for Undo.
    func setImportance(_ conversation: Int64, _ value: String?) async throws -> String? {
        guard let repository else { throw ConversationOperations.OperationError.missingConversation }
        let previous = try await Task.detached(priority: .userInitiated) {
            try ConversationImportance.set(value, conversation: conversation, database: repository.database)
        }.value
        reloadRecaps()
        NotificationCenter.default.post(name: Self.didDrain, object: nil)
        return previous
    }
    func undo(_ token: ConversationOperations.UndoToken) async throws {
        _ = try await editConversation { try $0.undo(token); return token }
    }
    /// SEP3: Separate at several cuts in one row at once, and the Undo that reverses them together.
    @discardableResult func separate(_ conversation: Int64, atTimes points: [Int64]) async throws -> [ConversationOperations.UndoToken] {
        try await editConversations { try $0.separate(conversation, atTimes: points) }
    }
    func undo(_ tokens: [ConversationOperations.UndoToken]) async throws {
        _ = try await editConversations { try $0.undo(tokens); return tokens }
    }
    private func editConversation(_ edit: @escaping (ConversationOperations) throws -> ConversationOperations.UndoToken) async throws -> ConversationOperations.UndoToken {
        try await editConversations(edit)
    }
    private func editConversations<Value: Sendable>(_ edit: @escaping (ConversationOperations) throws -> Value) async throws -> Value {
        guard let conversationEditor else { throw ConversationOperations.OperationError.missingConversation }
        let token = try await Task.detached(priority: .userInitiated) { try edit(conversationEditor) }.value
        reloadRecaps()
        NotificationCenter.default.post(name: Self.didDrain, object: nil)
        processing?.kick()
        return token
    }
    /// Leave no decoder or capture catch-up writing into the folder being removed.
    func stopForAccountDeletion() async {
        // Every caller joins one teardown. Install the fence before the
        // first suspension and release the shared idle timer exactly once.
        if let deletion { await deletion.value; return }
        processing?.closeAdmissionForAccountDeletion()
        let shutdown = Task { await finishAccountShutdown() }
        deletion = shutdown
        setIdleTimerDisabled(false)
        backlogRequested = false; idleRequested = false; backlogCheck?.cancel()
        progressDirty = false; drainAgain = false
        isActive = { false }; pendingCatchUp = false
        cancelTimer?(); cancelTimer = nil; cancelPowerWait?(); cancelPowerWait = nil
        continued.end(.handedOff); backgroundRun.set(false)
        job?.cancel(); overnightPass?.cancel()
        for read in displayReads.values { read.cancel() }
        deferredRecapsReload?.cancel(); deferredRecapsReload = nil
        recapWaitRecheck?.cancel(); recapWaitRecheck = nil
        await shutdown.value
    }
    private func finishAccountShutdown() async {
        await job?.value; passHold?.release(); passHold = nil
        launchShadowPass = nil
        await shadowRunner?.stop()
        await coordinator?.stopForAccountDeletion()
        await backgroundCatchUpGate.waitUntilFinished()
        await progressRefresh?.value
        await drainJob?.value
        await processing?.stopForAccountDeletion()
        drainTrace?("joining reads")
        for read in Array(displayReads.values) { await read.value }
        await backlogCheck?.value
        drainTrace?("reads finished")
        repository = nil; coordinator = nil; builder = nil; storage = nil; readChunks = nil
        chunks = []; conversations = []; allConversations = []; stopPlayback()
    }
    func enteredForeground() {
        guard !stoppingForDeletion else { return }
        continuedExpired = false
        // On screen every pass starts at once; a batch waiting off screen goes with it.
        cancelPowerWait?(); cancelPowerWait = nil
        // A Home snapshot held back off screen runs now.
        if deferredRecapsReload != nil || allConversations.contains(where: { $0.recapWait != nil }) { reloadRecaps() }
        // So does a progress read that commits skipped off screen (TX-1).
        // The mark clears only when a read succeeds, so a failed one is retried at the next foreground.
        if progressStaleOffScreen { Task { await refreshTranscriptionProgress() } }
        catchUp()
    }
    func enteredBackground() {
        recapWaitRecheck?.cancel(); recapWaitRecheck = nil
        guard !stoppingForDeletion else { return }
        cancelTimer?(); cancelTimer = nil; pendingCatchUp = false
        // A row kept between passes has no pass left to run once Recap leaves the screen.
        if !busy { continued.end(.handedOff) }
        // BKG1: a pass holding background time finishes, or stops when iOS reclaims the time.
        if !continued.isRunning && passHold?.isHeld != true { expireTranscription() }
        stopPlayback(); setIdleTimerDisabled(false)
        requestBackgroundCatchUpIfBacklog()
    }
    /// BKG1: claims background time for a pass. Off screen it must leave enough time to commit a
    /// batch; on screen it is the margin that lets the pass finish if Recap is closed mid-pass.
    private func takePassTime() -> Bool {
        if passHold?.isHeld == true { return true }
        passHold = nil
        guard let backgroundTime else { return false }
        let expired: @MainActor () -> Void = { [weak self] in self?.passTimeExpired() }
        passHold = isActive()
            ? BackgroundTime.hold("Recap transcription", system: backgroundTime, expired: expired)
            : BackgroundTime.holdToStart("Recap transcription", system: backgroundTime, expired: expired)
        return passHold != nil
    }
    /// Battery: off screen, closed audio may wait for a batch or the charger before a pass starts
    /// (BackgroundPowerPolicy). A batch wait leaves one deferred look at its due time, replacing any
    /// earlier one; it fires only while Recap is awake, and the next file close looks again anyway.
    private func powerAllowsOffScreenPass() -> Bool {
        guard let power else { return true }
        let now = power.now()
        let since = oldestWaitingSince ?? now
        oldestWaitingSince = since
        cancelPowerWait?(); cancelPowerWait = nil
        let decision = BackgroundPowerPolicy.decide(power.conditions(), oldestWaitingSince: since, now: now)
        if decision == .runNow { return true }
        if case .waitUntil(let due) = decision {
            cancelPowerWait = scheduler.after(due.timeIntervalSince(now)) { [weak self] in
                self?.cancelPowerWait = nil; self?.catchUp()
            }
        }
        // If Recap is suspended before then, the overnight task takes it on the charger. Submit directly:
        // files that close off screen may not be registered yet, so a backlog read can miss them.
        submitBackgroundCatchUp()
        return false
    }
    /// Battery: the charger was connected or Low Power Mode changed. Off screen, audio that was
    /// waiting gets another look; a running pass takes it anyway.
    func powerChanged() {
        guard !stoppingForDeletion else { return }
        guard !isActive(), !busy, oldestWaitingSince != nil else { return }
        catchUp()
    }
    /// iOS is about to suspend Recap: stop the pass (its batches are saved) and wait for the next wake.
    private func passTimeExpired() {
        passHold = nil
        if !isActive() && !continued.isRunning { expireTranscription() }
    }
    private func expireTranscription() {
        guard !stoppingForDeletion else { return }
        continuationAvailable = false; backgroundRun.set(false)
        pendingCatchUp = isActive(); job?.cancel()
        Task { [weak self] in
            guard let self, !self.stoppingForDeletion else { return }
            await self.coordinator?.cancelFileCloseRun()
        }
        requestBackgroundCatchUpIfBacklog()
    }
    /// CTX1: every draft batch and every upgrade checkpoint posts a commit; with Cloud they arrive
    /// every second or two. Home reloads at most once a second for them, never once per post.
    private var commitRefreshScheduled = false
    static var commitRefreshDelay: Duration = .milliseconds(1000)
    private(set) var commitRefreshes = 0
    /// TX-1: the progress read scans every segment's audio file and runs the upgrade queue's write. Off screen nobody
    /// sees it, so a commit skips it (as #514 did for Home) unless the continued-processing row shows it; the read
    /// then runs once when Recap comes on screen. A pass still reads progress when it starts and ends.
    private var progressStaleOffScreen = false
    /// Counts off-screen skips, so a read that began before a newer skip doesn't clear that skip's mark.
    private var progressStaleMarks = 0
    private func committed() {
        guard !stoppingForDeletion else { return }
        guard !commitRefreshScheduled else { return }
        commitRefreshScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.commitRefreshDelay)
            guard let self else { return }
            self.commitRefreshScheduled = false; self.commitRefreshes += 1
            self.reloadRecaps(fromCommit: true)
            if self.isActive() || self.continued.isRunning { await self.refreshTranscriptionProgress() }
            else { self.progressStaleOffScreen = true; self.progressStaleMarks += 1 }
        }
    }
    /// On screen the close check (a drain) runs every 30 s: between passes the retry timer starts the next pass, which
    /// drains first. A pass itself can run for many minutes (a catch-up after hours off screen, diarization, a backlog
    /// of upgrades), and before this nothing drained until it ended: conversations whose quiet and upgrades were done
    /// stayed "In progress", and recaps written meanwhile did not reach Home, until the pass ended or Recap was
    /// relaunched. So while a pass runs on screen, the same 30 s drain and Home reload keep going.
    static var passDrainInterval: Duration = .seconds(30)
    /// Drains the ticker started while a pass ran (tests read it).
    private(set) var passDrains = 0
    private func passDrainTicker() -> Task<Void, Never> {
        let interval = Self.passDrainInterval
        return Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                // Off screen the pass's own end drains, as before; nothing extra runs in the background.
                guard self.busy, self.isActive() else { continue }
                self.passDrains += 1
                self.drain()
                if self.recapsEnabled { self.reloadRecaps() }
            }
        }
    }
    private var progressRefresh: Task<Void, Never>?
    private var progressDirty = false
    /// One read at a time. A request during a read joins it and gets one more read after it.
    func refreshTranscriptionProgress() async {
        guard !stoppingForDeletion else { return }
        if let running = progressRefresh { progressDirty = true; await running.value; return }
        let task = Task { @MainActor [weak self] in
            repeat {
                self?.progressDirty = false
                await self?.readTranscriptionProgress()
            } while self?.progressDirty == true
        }
        progressRefresh = task
        await task.value
        progressRefresh = nil
    }
    /// Segments the Recap server owns now (uploading, queued, running or done there); empty in This iPhone only.
    nonisolated private static func serverOwnedSegments(_ repository: TranscriptRepository) -> Set<Int64> {
        (try? repository.database.queue.read { db in
            try Set(Int64.fetchAll(db, sql: "SELECT segment_id FROM server_processing sp WHERE sp.state IN (\(ServerProcessingSchema.serverOwnedStates))"))
        }) ?? []
    }
    /// Progress reads started (tests read it).
    private(set) var progressReads = 0
    private func readTranscriptionProgress() async {
        guard let repository else { return }
        progressReads += 1
        let marks = progressStaleMarks
        let work: [Int64: TranscriptionUpgradeQueue.PendingPass]
        do { work = try await upgrades?.pendingWork() ?? [:] }
        catch { return }
        guard var values = try? await progressReader.read(repository: repository, work: work) else { return }
        if marks == progressStaleMarks { progressStaleOffScreen = false }
        unsealedImports = values.contains { $0.importID != nil && !$0.sealed }; updateIdleTimer()
        progressScope.formUnion(values.filter(\.pending).map(\.segmentID))
        let scope = values.filter { progressScope.contains($0.segmentID) }
        var overall = scope.contains(where: \.pending) ? TranscriptionProgress.combined(scope.map(\.progress)) : nil
        if var value = overall {
            value.remainingSeconds = overallEstimate.observe(value, at: .now)
            overall = value
        }
        // FAST1: the system's "Transcribing audio" row counts only audio this iPhone transcribes.
        // Counting server-owned audio starts and immediately pauses rows even when the phone has no work.
        let serverOwned = await Task.detached(priority: .utility) { Self.serverOwnedSegments(repository) }.value
        let phone = scope.filter { !serverOwned.contains($0.segmentID) }
        phoneTranscription = phone.contains(where: \.pending) ? TranscriptionProgress.combined(phone.map(\.progress)) : nil
        if let value = phoneTranscription { continued.update(value) }
        // One change at most per read, and none when nothing moved: Home observes this model as a whole.
        if overall != overallTranscription { overallTranscription = overall }
        if let rate = overallEstimate.rate { for index in values.indices { values[index].queueRate = rate } }
        if values != transcriptionProgress { transcriptionProgress = values }
    }
    /// Asks the system for an overnight pass on the charger when audio is waiting.
    private func requestBackgroundCatchUpIfBacklog() {
        guard !stoppingForDeletion else { return }
        backlogRequested = true
        checkBacklog()
    }
    /// The idle timer and overnight scheduler can share a pending-audio read.
    /// Requests before the read coalesce. A request during it gets a fresh
    /// read, and its predecessor cannot schedule or change the new pass.
    private func checkBacklog() {
        guard backlogCheck == nil, let repository else { return }
        backlogCheck = Task { [weak self] in
            defer { self?.backlogCheck = nil }
            // Retain a positive result across a failed read of that source.
            // A fresh negative supersedes it, even if the other source fails.
            var confirmedAudio = false, confirmedUpgrade = false
            while let self, !Task.isCancelled, self.idleRequested || self.backlogRequested {
                let idle = self.idleRequested, overnight = self.backlogRequested
                self.idleRequested = false; self.backlogRequested = false
                do {
                    let remains = try await self.readPendingAudio(repository)
                    guard !Task.isCancelled else { return }
                    if idle && self.busy && !self.idleRequested {
                        self.backlogRemains = remains; self.updateIdleTimer()
                    }
                    if overnight {
                        confirmedAudio = remains
                        if !remains && !self.backlogRequested {
                            do { confirmedUpgrade = try await self.upgrades?.hasPendingWork() ?? false }
                            catch {
                                if !Task.isCancelled && !self.backlogRequested { self.status = error.localizedDescription }
                            }
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    let currentIdle = idle && self.busy && !self.idleRequested
                    if currentIdle { self.backlogRemains = false; self.updateIdleTimer() }
                    if currentIdle || (overnight && !self.backlogRequested) { self.status = error.localizedDescription }
                }
                if overnight && !Task.isCancelled && !self.backlogRequested && (confirmedAudio || confirmedUpgrade) {
                    self.submitBackgroundCatchUp()
                    confirmedAudio = false; confirmedUpgrade = false
                }
            }
        }
    }
    /// A refusal (always, in the simulator) is logged; the next foreground still catches up.
    func submitBackgroundCatchUp() {
        guard !stoppingForDeletion else { return }
        let request = TranscriptionCatchUp.request(earliest: Date().addingTimeInterval(TranscriptionCatchUp.delay), needsNetwork: upgrades != nil && TranscriberSettings.shared.choice == .cloud && TranscriberSettings.shared.cloudAllowed)
        do { try catchUpScheduler.submit(request) }
        catch {
            Logger(subsystem: RecapIdentity.logSubsystem, category: "Transcription")
                .info("catch-up request not accepted: \((error as NSError).code, privacy: .public)")
        }
    }
    /// True once the model has a database and coordinator; a background launch that could not open them has not.
    var canTranscribe: Bool { !stoppingForDeletion && coordinator != nil && repository != nil }
    /// The BGProcessingTask body: one catch-up pass whether or not the app is active, then a drain that labels what it closed.
    /// Returns true when audio is still waiting. Cancelling the calling task stops the pass cleanly:
    /// the coordinator has saved progress per batch and throws `CancellationError`.
    func runBackgroundCatchUp() async -> Bool {
        guard !stoppingForDeletion else { return false }
        guard let coordinator, let repository else { return true }
        guard backgroundCatchUpGate.begin() else { return true }
        backgroundCatchUpRunning = true
        let pass = Task { await performOvernightPass(coordinator, repository) }
        overnightPass = pass
        defer {
            overnightPass = nil
            backgroundCatchUpRunning = false
            backgroundCatchUpGate.finish()
            if !stoppingForDeletion && isActive() { catchUp() }
        }
        let remaining = await withTaskCancellationHandler {
            await pass.value
        } onCancel: { pass.cancel() }
        return !stoppingForDeletion && remaining
    }
    private func performOvernightPass(_ coordinator: TranscriptionCoordinator, _ repository: TranscriptRepository) async -> Bool {
        guard !stoppingForDeletion else { return false }
        // An overnight launch can overlap a foreground assertion ending. Cancel and join it first.
        pendingCatchUp = false
        job?.cancel(); await job?.value
        guard !stoppingForDeletion else { return false }
        await coordinator.cancelFileCloseRun()
        guard !stoppingForDeletion else { return false }
        if Task.isCancelled { return true }
        backgroundRun.set(true)
        defer {
            backgroundRun.set(false)
            if !stoppingForDeletion { Task { await refreshTranscriptionProgress() } }
        }
        do { try await coordinator.catchUp() }
        catch is CancellationError {}
        catch {
            Logger(subsystem: RecapIdentity.logSubsystem, category: "Transcription")
                .info("background catch-up failed: \((error as NSError).code, privacy: .public)")
        }
        guard !stoppingForDeletion else { return false }
        if !Task.isCancelled { try? await upgrades?.catchUp() }
        guard !stoppingForDeletion else { return false }
        // Release review M1 (#443): this pass closes conversations in its drain too, after it diarized, so label them
        // here as the foreground job does. Before, a plain drain left their held recaps for the hour limit, unlabelled.
        // An expired task (cancelled) only drains: the drain holds its own background time, and held recaps wait.
        if Task.isCancelled { drain() } else { await labelAfterClose(coordinator) }
        guard !stoppingForDeletion else { return false }
        let remainingUpgrades = (try? await upgrades?.hasPendingWork()) ?? false
        guard !stoppingForDeletion else { return false }
        let remainingAudio: Bool
        do { remainingAudio = try await Task.detached(priority: passWorkPriority) { try repository.hasPendingAudio() }.value }
        catch {
            BackgroundRetryDiagnostics.record("transcription_pending_audio", error, dataErrorsOnly: false)
            remainingAudio = true
        }
        return remainingUpgrades || remainingAudio
    }
    /// SPK5: after a pass (foreground, continued or the overnight task), close the conversations it finished and label
    /// them in the pass's own time (`SpeakerHold.labelAfterClose`). The diarization pass waits for the heavy-model lease
    /// and stops at its next batch when the task is cancelled (an expiry); a pass that expires before it starts is
    /// skipped, and what it labelled is committed batch by batch, so a held recap is let go only once its labels are done.
    private func labelAfterClose(_ coordinator: TranscriptionCoordinator) async {
        guard let database = repository?.database else { await drainAndWait(); return }
        await SpeakerHold.labelAfterClose(database: database, now: { Int64(Date().timeIntervalSince1970 * 1000) },
            drain: { [weak self] in await self?.drainAndWait() },
            diarize: { try Task.checkCancellation(); return try await coordinator.diarizeClosed() },
            send: { [weak self] in self?.processing?.kick() })
    }
    /// Drains transcription's outbox into conversations (flow 1). Runs at launch, after every
    /// transcription run and swap, on the 30 s catch-up timer, and every 30 s while a pass runs on screen
    /// (`passDrainTicker`). One drain at a time; a request
    /// that arrives during a drain runs one more after it.
    func drain() {
        guard !stoppingForDeletion, let builder else { return }
        guard !isDraining else { drainAgain = true; return }
        isDraining = true
        let replayRepository = repository, priority = passWorkPriority
        // BKG1: a drain is a few database writes; it holds background time so closing Recap
        // mid-drain never leaves the conversations it closed without their recap jobs sent.
        let hold = backgroundTime.flatMap { BackgroundTime.hold("Recap conversations", system: $0) }
        drainJob = Task { [weak self] in
            defer { hold?.release() }
            var again = true
            while again {
                do {
                    // JANK1: at the pass priority (utility in the app) even though this task, started on the main
                    // actor, waits for it: awaiting a detached task raised it to the screen's priority.
                    try await PriorityWork.run(priority) {
                        // CALB1: the calendar copy first, so the drain reads it from the database.
                        if let repository = replayRepository { try? CalendarSync.shared.refresh(database: repository.database, builder: builder) }
                        try builder.drain()
                        if AccountConfiguration.enabled, let repository = replayRepository {
                            try ArchiveRestore.replay(database: repository.database, root: repository.root)
                        }
                    }
                    self?.lastDrainError = nil
                } catch { self?.lastDrainError = error }
                again = self?.drainAgain ?? false
                self?.drainAgain = false
            }
            self?.drainTrace?("drained")
            self?.isDraining = false; self?.drainJob = nil
            // The model as sender, so a test can wait for this model's drain and no other (observers take any).
            NotificationCenter.default.post(name: Self.didDrain, object: self)
            self?.drainTrace?("didDrain")
            // Jobs the drain queued are sent from here, the same way the drain itself is scheduled.
            self?.processing?.kick()
            self?.drainTrace?("kick")
            self?.startShadowPass()
        }
    }
    /// Conversation ending, stage 0: after the drain has handed off (didDrain, recap sends), start the shadow
    /// pass on its own utility task that nothing awaits. Only on screen, and with the setting off nothing at
    /// all happens (the setting is held in memory, so not even a read).
    private func startShadowPass() {
        let mode = ConversationEndingSettings.shared.mode
        guard mode.observes, isActive(), let launchShadowPass else { return }
        drainTrace?("shadow")
        launchShadowPass(mode)
    }
    /// BKG1: the background refresh closes conversations that went quiet while Recap was
    /// suspended, so their recap jobs exist before the refresh sends queued work.
    func drainForBackgroundRefresh() async { await drainAndWait() }
    /// One drain, awaited (a drain already running is joined, and the one after it too).
    func drainAndWait() async {
        drain()
        while let running = drainJob { await running.value }
    }
    /// SPK5: the app state a diarization failure line records.
    nonisolated static func applicationState() async -> String {
        await MainActor.run {
            switch UIApplication.shared.applicationState {
            case .active: return "active"
            case .inactive: return "inactive"
            case .background: return "background"
            @unknown default: return "unknown"
            }
        }
    }
    /// The status line while a pass runs, named for the engine that is really writing the words.
    static func runningStatus(route: TranscriberRoute?) -> String {
        switch route?.engine {
        case .cloud: return "Transcribing in the cloud…"
        case .parakeet, .apple: return "Transcribing on this iPhone…"
        case nil: return "Transcribing new audio…"
        }
    }
    /// TSK1: a pass that fails without making progress waits longer each time (never stops):
    /// 30 s, 1, 2, 5, then every 15 min. The app opening or new audio still retries at once.
    static func retryDelay(failedPasses: Int) -> TimeInterval {
        [30, 60, 120, 300, 900][min(max(0, failedPasses - 1), 4)]
    }
    static func retryLabel(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds)) sec" : "\(Int(seconds / 60)) min"
    }
    /// Plain words for a pass failure, with what to do about it.
    static func failureMessage(_ error: Error) -> String {
        if let error = error as? ProviderError, error == .authentication { return "Cloud transcription needs a working OpenRouter key. Check it in Settings." }
        if case let CloudTranscriptionError.http(status, _) = error {
            let kind = CloudFailureKind.classify(status: status)
            if kind == .keyRejected { return "OpenRouter rejected the key (HTTP \(status)). Check it in Settings." }
            if kind == .other { return "Cloud transcription failed (HTTP \(status))." }
            return "\(kind.words) (HTTP \(status))."
        }
        if let error = error as? URLError, [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost].contains(error.code) {
            return "No connection to the transcription service."
        }
        let ns = error as NSError
        if (ns.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(ns.code))
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT)) {
            return "Some audio is missing from this iPhone, so it can't be transcribed."
        }
        return error.localizedDescription
    }
    private var failedPasses = 0
}

// MARK: - Foreground transcription and transcript actions
extension TranscriptsModel {
    /// On the charger, off screen, after a pass that left audio waiting: one more look in about 5 minutes
    /// (BackgroundPowerPolicy.chargingLook); a failing pass keeps its longer backoff. Low Power Mode turned
    /// on since then cancels the look.
    private func lookAgainOnCharger(retryAfter: TimeInterval) {
        guard let conditions = power?.conditions(),
              let wait = BackgroundPowerPolicy.chargingLook(conditions, cool: backgroundTime?.cool() == true) else { return }
        cancelPowerWait?()
        cancelPowerWait = scheduler.after(max(wait, retryAfter)) { [weak self] in
            self?.cancelPowerWait = nil
            guard self?.power?.conditions().lowPower != true else { return }
            self?.catchUp()
        }
    }
    func catchUp() {
        guard !stoppingForDeletion, let coordinator else { return }
        // Battery first, so no background time is claimed for a pass that waits. A deferred pass
        // also skips its drain and recap sends: nothing new reached them.
        guard isActive() || powerAllowsOffScreenPass() else { return }
        // BKG1: off screen a pass starts only with background time iOS granted (the pendant
        // keeping Recap awake, a file closing, a reconnect). On screen the hold is a margin.
        let mayStart = takePassTime()
        guard isActive() || mayStart else { return }
        cancelTimer?(); cancelTimer = nil
        guard !busy, !backgroundCatchUpRunning else {
            pendingCatchUp = true
            // The overnight task owns this pass; a claim no running pass holds goes straight back.
            if job == nil { passHold?.release(); passHold = nil }
            return
        }
        pendingCatchUp = false; transcriptionWaitReason = nil; transcriptionSegmentID = nil; transcriptionCurrentTime = nil
        busy = true; status = Self.runningStatus(route: TranscriberSettings.shared.activeRoute)
        drain() // launch and every timer tick: close conversations without waiting for audio
        progressScope = []; overallEstimate = TranscriptionTimeEstimate()
        startTranscriptionPass(coordinator)
    }

    private func startTranscriptionPass(_ coordinator: TranscriptionCoordinator) {
        job = Task {
            let ticker = passDrainTicker()
            var outcome: ContinuedTaskOutcome = .handedOff
            var keepActivity = false
            var firstPassLeft = true // unknown counts as left
            var retryAfter = Self.retryDelay(failedPasses: 0)
            defer {
                // TSK1: one Live Activity covers the whole catch-up. A pass that hands straight
                // to the next one (new audio arrived, or a retry after real progress) keeps it.
                ticker.cancel()
                let cancelled = Task.isCancelled
                if cancelled || !isActive() || !(pendingCatchUp || keepActivity) {
                    continued.end(cancelled ? .handedOff : outcome)
                }
                continuationAvailable = false; backgroundRun.set(false)
                busy = false; job = nil; reload(); drain()
                if isActive() {
                    if pendingCatchUp { pendingCatchUp = false; catchUp() }
                    else {
                        cancelTimer = scheduler.after(retryAfter) { [weak self] in self?.catchUp() }
                    }
                } else if pendingCatchUp, !cancelled, passHold?.isHeld == true {
                    // Audio closed during this pass: take it now, in the same background time.
                    pendingCatchUp = false; catchUp()
                } else if !cancelled, overallTranscription != nil, firstPassLeft {
                    // Only first-pass audio (the file still recording counts) makes a look worthwhile: off screen
                    // an upgrade has no background time of its own (its `mayRun`), so a look would only claim time
                    // and re-arm itself.
                    lookAgainOnCharger(retryAfter: retryAfter) // on the charger only
                }
                // Otherwise no retry timer off screen: the next file close, reconnect or launch starts the next pass.
                if job == nil { passHold?.release(); passHold = nil }
            }
            var completedAtStart: Double?
            do {
                // Register and count the queue before the engine starts; submission happens while active.
                let preparation = try await coordinator.prepareForProgress()
                await refreshTranscriptionProgress()
                completedAtStart = overallTranscription?.completed
                try Task.checkCancellation()
                if let value = phoneTranscription, isActive(), !continuedExpired {
                    continuationAvailable = await continued.start(value: value, expire: { [weak self] in
                        self?.continuedExpired = true; self?.expireTranscription()
                    }, launched: { [weak self] in
                        self?.backgroundRun.set(true); self?.continuationAvailable = true
                    })
                }
                try Task.checkCancellation()
                if !isActive(), !continued.isRunning, passHold?.isHeld != true { throw CancellationError() }
                try await coordinator.catchUp(preparation: preparation)
                status = "Caught up"
            } catch is CancellationError { status = isActive() ? "Transcription interrupted; retrying." : "Paused. Open the app to resume." }
            catch { status = Self.failureMessage(error) }
            if !Task.isCancelled {
                do { try await upgrades?.catchUp() }
                catch is CancellationError { status = isActive() ? "Transcription interrupted; retrying." : "Paused. Open the app to resume." }
                catch { status = Self.failureMessage(error) }
            }
            // SPK5: diarizing before these conversations close skips their audio. Off screen there may be no next pass,
            // so close and label them now rather than letting held recaps time out and go out unlabelled.
            if !Task.isCancelled { await labelAfterClose(coordinator) }
            await refreshTranscriptionProgress()
            if let repository {
                firstPassLeft = (try? await Task.detached(priority: passWorkPriority) { try repository.hasPendingAudio() }.value) ?? true
            }
            let failed = status != "Caught up" && !Task.isCancelled
            let progressed = (overallTranscription?.completed ?? 0) > (completedAtStart ?? 0)
            if failed && !progressed { failedPasses += 1 } else { failedPasses = 0 }
            retryAfter = Self.retryDelay(failedPasses: failed ? failedPasses : 0)
            if overallTranscription != nil {
                let upgradeReason = await upgrades?.waitingReason
                let presence = ServerProcessingSettings.liveRead().presence
                let cloudNotice: String? = {
                    guard TranscriberSettings.shared.choice == .cloud,
                          let kind = TranscriberRuntime.activeCloudFailure else { return nil }
                    return HomeTranscription.cloudFailureNotice(kind, allowsPhoneFallback: TranscriberSettings.shared.cloudPhoneFallback,
                                                                serverWaits: TranscriberRoute.serverWaits(presence))
                }()
                // Cloud stage 1 (PR 406): audio the server holds is not this iPhone's to finish.
                // In Server only, show that it waits for the server.
                let serverNotice = ServerProcessingWording.homeNotice(presence)
                transcriptionWaitReason = upgradeReason ?? cloudNotice ?? serverNotice ?? (status == "Caught up"
                    ? HomeTranscription.recordingWait + " Checking again in 30 sec."
                    : "\(status) Retrying in \(Self.retryLabel(retryAfter)).")
            } else { transcriptionWaitReason = nil }
            // The row is finished when no closed audio is left. The file still recording stays
            // pending until it closes, so `overallTranscription` is rarely nil while the pendant
            // streams. A successful pass can still skip closed audio (a pending forget rewrite),
            // and audio that closed during it (`pendingCatchUp`) is still waiting: both hand off.
            let caughtUp = status == "Caught up" && !Task.isCancelled
            var closedAudioLeft = true
            if caughtUp { closedAudioLeft = await closedAudioRemains() }
            outcome = caughtUp && !closedAudioLeft && !pendingCatchUp ? .finished : .handedOff
            // Everything this pass could reach is done, so the batch window starts again with the next close.
            if caughtUp { oldestWaitingSince = nil }
            // Work is left and this pass moved it forward: the next pass continues the same row.
            keepActivity = failed && progressed && overallTranscription != nil
            // The recording file still counts as backlog for the overnight request.
            if !(caughtUp && overallTranscription == nil) { requestBackgroundCatchUpIfBacklog() }
        }
    }
    /// Closed audio a pass would still do: a first pass on any file but the one recording, or a
    /// runnable upgrade of a sealed (closed) segment. Unknown counts as left.
    private func closedAudioRemains() async -> Bool {
        if transcriptionProgress.contains(where: { $0.pending && $0.sealed }) { return true }
        guard let repository else { return true }
        do { return try await Task.detached(priority: passWorkPriority) { try repository.hasPendingClosedAudio() }.value }
        catch { return true }
    }
    /// SP2's Improve sheet can call this without creating another transcription path.
    func reTranscribeOldConversations(segmentIDs: Set<Int64>? = nil, oneShot: Bool = false) async throws {
        guard let upgrades else { throw TranscriptionError.unavailable }
        try await upgrades.enqueueOldConversations(segmentIDs: segmentIDs, oneShot: oneShot)
        // The user's Re-transcribe action uses the same progress, continuation and expiry owner.
        catchUp()
        // `catchUp()` only marks work pending while BGProcessingTask owns the coordinator. Join that
        // pass before deciding whether this explicit, one-shot request failed and may be removed.
        await backgroundCatchUpGate.waitUntilFinished()
        while let running = job { await running.value }
        reload(); drain()
    }
    /// The transcript's paid, owner-initiated counterpart to Improve with Claude.
    /// Automatic catch-up never calls this path.
    func improveOnDeviceTranscript(chunkIDs: [Int64]) async throws {
        let settings = TranscriberSettings.shared
        guard settings.choice == .cloud, !ProviderSettings.shared.onDeviceOnly, let repository else {
            throw TranscriptionError.unavailable
        }
        let ids = try await Task.detached(priority: .utility) {
            try TranscriptRepository.onDeviceSegmentIDs(chunkIDs: chunkIDs, database: repository.database)
        }.value
        guard !ids.isEmpty else { return }
        try await reTranscribeOldConversations(segmentIDs: ids, oneShot: true)
        guard let upgradeQueue = upgrades else { throw ProviderError.transport }
        let failed = try await upgradeQueue.finishOneShot(segmentIDs: ids)
        if failed { throw ProviderError.transport }
    }
    func prepareImports() async throws {
        guard let coordinator else { throw OutsideImportError.unavailable }
        try await coordinator.recoverImports()
    }
    func deleteImport(id: Int64) async throws {
        await playback.stopAndWait(); playing = nil
        guard let coordinator, let repository else { throw OutsideImportError.unavailable }
        try await coordinator.deleteImport(id: id, prepareRows: { db in
            try ClaudeFeedApplier.removeImportRecapRows(db, repository: repository, importID: id)
        })
        reload(); reloadRecaps()
    }
    func deleteClaudeImport(id: Int64, prepareRows: @escaping (Database) throws -> Void) async throws {
        await playback.stopAndWait(); playing = nil
        guard let coordinator else { throw OutsideImportError.unavailable }
        try await coordinator.deleteImport(id:id,prepareRows:prepareRows)
        reload(); reloadRecaps()
    }
    /// DL1: use the existing transcript/processing deletion path, then refresh Home normally.
    func deleteRecap(_ conversation: RecapConversation, ranges: [ForgetRange]? = nil, prepareRows: ((Database) throws -> Void)? = nil) async throws {
        if let id = conversation.importID {
            guard ranges == nil else { throw ForgetError.importLane(id) }
            if let prepareRows, let repository {
                try await deleteClaudeImport(id:id,prepareRows:{ db in
                    try ClaudeFeedApplier.removeImportRecapRows(db,repository:repository,importID:id)
                    try prepareRows(db)
                })
            } else { try await deleteImport(id:id) }
            return
        }
        let engine = try makeRecapForgetEngine()
        if let prepareRows { engine.transactionCompletion = prepareRows }
        try await Task.detached(priority: .userInitiated) {
            // TDY1: a folded ongoing card forgets its own parts, never a hidden recording between them.
            let spans = conversation.ongoingParts.isEmpty ? [(conversation.startMilliseconds, conversation.endMilliseconds)]
                : conversation.ongoingParts.map { ($0.start, $0.end) }
            let chosen = try ranges ?? spans.flatMap { try engine.ranges(start: $0.0, end: max($0.0 + 1, $0.1)) }
            _ = try await engine.forget(ranges: chosen)
        }.value
        playing = nil
        reload(); reloadRecaps(); drain()
    }
    func deleteClaudePendant(id: Int64, prepare: @escaping ClaudeConnectorDelete.Prepare) async throws {
        guard let repository else { throw OutsideImportError.unavailable }
        let engine = try makeRecapForgetEngine()
        try await Task.detached(priority: .userInitiated) {
            try await ClaudeConnectorDelete.perform(id: id, repository: repository, engine: engine, prepare: prepare)
        }.value
        playing = nil
        reload(); reloadRecaps(); drain()
    }

    private func makeRecapForgetEngine() throws -> ProcessingForget {
        guard let storage, let repository, let builder else { throw OutsideImportError.unavailable }
        let transport = processing?.transport
        return ProcessingForget(database: storage.database, repository: repository, builder: builder,
                                      store: ProcessingStore(database: storage.database),
                                      settings: { ConversationBuilder.JobSettings.current() },
                                      stopPlayback: { _ in await PlaybackGate.shared.stopAll() },
                                      cancelTransfers: { await transport?.cancelPurged() }, root: storage.root)
    }
    func stopPlayback() { playback.stop(); playing = nil }
    func play(_ chunk: TranscriptChunk) async {
        do { try await playback.play(chunk); playing = chunk.id }
        catch { status = error.localizedDescription; playing = nil }
    }
    #if DEBUG
    func importSample() {
        guard !busy, let storage, let repository else { return }
        do { try SampleAudioImporter.importSample(storage: storage, repository: repository); catchUp(); reload() }
        catch { status = error.localizedDescription }
    }
    #endif
}

/// TSK1: durations read as minutes or hours ("55 min", "1 hr 5 min"), never thousands of seconds.
enum TranscriptDuration {
    static func label(seconds: Double) -> String {
        let total = max(0, seconds.isFinite ? seconds : 0)
        if total < 60 { return "\(max(1, Int(total.rounded(.up)))) sec" }
        let minutes = Int((total / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }
    static func catchingUp(_ progress: TranscriptionProgress?) -> String {
        guard let progress else { return "Catching up…" }
        return "Catching up… " + progress.percent
    }
}

struct TranscriptsView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @StateObject private var model: TranscriptsModel
    init(model: TranscriptsModel = .shared) {
        _model = StateObject(wrappedValue: model)
    }
    @State private var day = Date()
    @State private var query = ""
    @State private var playbackBusy = false
    @State private var exporting = false
    @State private var supportExport: SupportDataExport?
    @State private var exportError: String?
    @State private var sharedExport: SupportDataExport?
    var body: some View {
        List { RecapRows {
            DatePicker("Day", selection: $day, displayedComponents: .date)
            if model.busy {
                // TSK1: a running catch-up reads as running, not as a greyed-out button.
                HStack(spacing: 10) {
                    ProgressView()
                    Text(TranscriptDuration.catchingUp(model.overallTranscription)).foregroundStyle(.primary)
                }
                .accessibilityElement(children: .combine)
            } else {
                Button("Catch Up Now") { model.catchUp() }
            }
            #if DEBUG
            Button("Import Sample Audio") { model.importSample() }.disabled(model.busy)
            #endif
            if model.playing != nil { Button("Stop Audio") { model.stopPlayback() } }
            if !model.status.isEmpty {
                HStack { if model.busy { ProgressView() }; Text(model.status).font(.footnote) }
            }
            if model.chunks.isEmpty {
                ContentUnavailableView(query.isEmpty ? "No transcripts for this day" : "No matches for this day",
                    systemImage: "text.bubble", description: Text(query.isEmpty ? "Record audio with your pendant, then tap Catch Up Now." : "Try another word or choose another day."))
            }
            ForEach(TranscriptConversation.group(model.chunks)) { conversation in
                Section {
                    ForEach(conversation.chunks) { chunk in
                        Button {
                            playbackBusy = true
                            Task { await model.play(chunk); playbackBusy = false }
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(Date(timeIntervalSince1970: chunk.start), style: .time)
                                    .font(.caption).foregroundStyle(.recapQuiet)
                                Text(chunk.text).font(.body).foregroundStyle(.primary)
                                Label("Play Audio", systemImage: "play.fill").font(.caption).foregroundStyle(Color.accentColor)
                            }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain).disabled(playbackBusy)
                        .accessibilityHint("Plays the captured audio for this text")
                    }
                } header: {
                    HStack {
                        Text(Date(timeIntervalSince1970: conversation.start), style: .time)
                        Text("· " + TranscriptDuration.label(seconds: conversation.end - conversation.start))
                    }
                }
            }
            Section {
                Button {
                    exporting = true
                } label: {
                    Label("Export Data for Support", systemImage: "square.and.arrow.up")
                }
                .disabled(exporting)
                if exporting {
                    HStack { ProgressView(); Text("Preparing support data…") }
                }
            } footer: {
                Text("A copy of your conversations, transcripts and settings, without audio. Share it only with people you trust.")
                    .foregroundStyle(.recapQuiet)
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .navigationTitle("Transcripts")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search this day’s transcript")
        .onChange(of: day) { _, value in model.day = value; model.reload() }
        .onChange(of: query) { _, value in model.query = value; model.reload() }
        .task { model.reload(); if !askHandoff { model.catchUp() } }
        .task(id: exporting) {
            guard exporting else { return }
            do {
                let copy = try await Task.detached(priority: .userInitiated) {
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-RecapSupportExportFixture") {
                        return try SupportDataExport.create(database: RecapDatabase(path: ":memory:"))
                    }
                    #endif
                    return try SupportDataExport.create(database: RecapStorage.shared.get().database)
                }.value
                if Task.isCancelled { copy.remove() }
                else { sharedExport = copy; supportExport = copy }
            } catch {
                if !Task.isCancelled { exportError = error.localizedDescription }
            }
            exporting = false
        }
        .sheet(item: $supportExport, onDismiss: {
            sharedExport?.remove(); sharedExport = nil
        }) { copy in
            SupportDataShareSheet(url: copy.url)
        }
        .alert("Could not export support data", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) { Button("OK", role: .cancel) { exportError = nil } }
            message: { Text(exportError ?? "") }
    }
}

struct SupportDataShareSheet: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in dismiss() }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

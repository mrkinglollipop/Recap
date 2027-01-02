#if os(iOS)
import Foundation
import UIKit
import BackgroundTasks
import OSLog
import GRDB

/// Owns the live extraction transport (P6). It runs at launch and after every outbox drain,
/// which itself runs at launch, after each transcription run or swap, and on the 30 s timer;
/// transcription never calls into processing (R2). Settings changes reach it by notification,
/// and the transport reconciles with the persisted settings, read fresh, before every selection
/// and apply, so neither a kill nor a late task can leave an outdated choice in force. Every setting is read from the injected
/// `defaults`, the same store `ProviderSettings` writes.
///
/// P8: the app reaches one runtime per process through `shared()`, from the transcripts model
/// and from the background refresh alike: a second transport in the process would run
/// `recover()` and close the first one's open attempts as `unknown`. Given a `refresher`, the
/// runtime also builds rollups (`RollupScheduler`) and requests the due-time refresh; given an
/// `activation` centre, it runs a pass whenever the scene becomes active, so a due time missed
/// while the app was closed runs at the next foreground.
@MainActor
final class ProcessingRuntime {
    let topicSummaries: TopicSummaryService
    let relatedLinks: RelatedLinksService
    /// PRF1: learns profile details after each recap commits, independently of the recap.
    let profileLearning: ProfileLearningService
    let templateResults: TemplateResultService
    let queue: ProcessingQueue
    let pauses: ProcessingPauseStore
    let transport: ProcessingTransport
    /// P9: the batch worker the transport runs after each pick loop.
    let batch: BatchWorker
    /// When rollups are built; nil unless the runtime was given a refresher.
    let scheduler: RollupScheduler?
    /// Starts a task. Tests inject a scheduler that holds tasks back to run them late and out of order.
    typealias Schedule = (@escaping @Sendable () async -> Void) -> Void
    private let schedule: Schedule
    private let enqueue: Schedule
    private let work: ProcessingWork
    private var observer: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var ownModelObserver: NSObjectProtocol?
    private var recapCancellations: AnyDatabaseCancellable?
    private let center: NotificationCenter?
    /// P7, flow 7: the on-device fallback. Its pass runs after each transport pass from `kick()`
    /// (the drain's 30 s kick while active covers the 10-minute wait; one pass at a time, so
    /// kicks never stack), and after the switch goes on. Leaving the foreground cancels it.
    let runner: LocalExtractorRunner
    /// P7: the network path (`NWPathMonitor` in production), started in `launch()`, never in `init`.
    let paths: NetworkPathWatching
    private var pathSatisfied: Bool?
    private var backgroundObserver: NSObjectProtocol?
    private let lifecycle: NotificationCenter
    private let onDeviceOnly: @Sendable () -> Bool

    private var deleted: Bool { work.admission.isClosed }
    private var balanceRefresh: @MainActor () -> Void = {}
    /// The background refresh's own OpenRouter balance read, awaited inside its task. Tests inject one.
    var backgroundBalance: @MainActor () async -> Void = {}
    /// Whether the app is in the foreground; a background expiration stops only a pass the app is not using.
    private let isActive: @Sendable () async -> Bool
    /// Requests the next refresh when storage cannot open, so the chain never ends (BLZ7). Tests inject a fake.
    static var fallbackRefresher: ProcessingRefreshScheduling = BackgroundProcessingRefresh()
    private var loggedLaunchCount = false
    /// BKG1: background time for each kicked pass. Production sets the system's; nil holds nothing.
    var backgroundTime: BackgroundTime.System?
    private var kickHolds: [ObjectIdentifier: BackgroundTime.Hold] = [:]
    private static var instance: ProcessingRuntime?

    /// The one runtime of this process, created on first use over the app's one database.
    /// Nil only when storage cannot open.
    static func shared(defaults: AccountSettings = .standard) -> ProcessingRuntime? {
        if let instance { return instance }
        let storage: RecapStorage
        do { storage = try RecapStorage.shared.get() }
        catch {
            BackgroundRetryDiagnostics.record("processing_store_open", error, dataErrorsOnly: false)
            return nil
        }
        let runtime = make(database: storage.database, defaults: defaults)
        runtime.queue.onDayDue = { day in
            Task { @MainActor in await EveningRecap.shared.post(day: day) }
        }
        runtime.balanceRefresh = { Task { @MainActor in await OpenRouterBalance.shared.refresh() } }
        runtime.backgroundBalance = { await OpenRouterBalance.shared.refresh() }
        runtime.scheduler?.additionalRefresh = {
            OpenRouterBalance.nextBackgroundRefresh(now: Date()).map { Int64($0.timeIntervalSince1970 * 1000) }
        }
        instance = runtime
        return runtime
    }

    /// How long the app can still run. On screen, unlimited; off screen, what iOS has left of this wake.
    nonisolated static func liveSendWindow() async -> TimeInterval {
        await MainActor.run {
            UIApplication.shared.applicationState == .active ? .infinity : UIApplication.shared.backgroundTimeRemaining
        }
    }

    /// Builds a runtime over injected storage and settings without the process-wide singleton.
    static func make(database: RecapDatabase, defaults: AccountSettings) -> ProcessingRuntime {
        // Set the First Recap default for new installs here rather than in `init` so tests that build
        // a runtime over an empty database still use a single model.
        AIPreferences.settleFirstRecap(defaults: defaults, database: database)
        AIPreferences.settleEfforts(defaults: defaults)
        AIPreferences.settleStaleFable(defaults: defaults)
        let runtime = ProcessingRuntime(database: database, defaults: defaults,
                                        rollups: BackgroundProcessingRefresh(), activation: .default, installServerRecaps: true,
                                        sendWindow: { await ProcessingRuntime.liveSendWindow() })
        runtime.backgroundTime = .live
        return runtime
    }

    /// The `BGAppRefreshTask` handler's body: one pass awaited inside the task the system cancels
    /// at expiration, so cancellation reaches `run()` (a detached task would not be cancelled).
    /// Resolves the main-actor singleton before entering the injectable handler. Keeping this
    /// call in an async main-actor method avoids the default-argument isolation error on Mac.
    static func backgroundRefresh() async {
        await backgroundRefresh(runtime: shared(), fallback: fallbackRefresher)
    }

    static func serverRecapPushWake() async {
        guard (try? AccountConfiguration.ordinarySession()) != nil, let runtime = shared() else { return }
        await runtime.handleServerRecapPush()
    }

    func handleServerRecapPush() async {
        guard !deleted else { return }
        // Even deciding whether to act touches the account's database.
        await work.run { await self.runServerRecapPush() }
    }

    private func runServerRecapPush() async {
        guard !deleted, !Task.isCancelled,
              let needed = try? await queue.store.database.queue.read({ db in
                  try ServerFirstRecapPolicy.pilotAdmission(db) == .on || Bool.fetchOne(db, sql: """
                      SELECT EXISTS(SELECT 1 FROM server_first_recap_handoff)
                          OR EXISTS(SELECT 1 FROM server_first_recap_cancellation)
                          OR EXISTS(SELECT 1 FROM server_first_recap_batch)
                          OR EXISTS(SELECT 1 FROM batch_submission WHERE server_created=1 AND state IN ('open','cancelling'))
                      """) == true
              }), needed, !deleted, !Task.isCancelled else { return }
        // A photo upload can take longer than the background push allowance.
        // Do not cap foreground work. On expiry, cancel and join both calls.
        let foreground = await isActive()
        guard !deleted, !Task.isCancelled else { return }
        let reconcile: @Sendable () async -> Void = { [transport, batch] in
            guard !Task.isCancelled else { return }
            await transport.reconcileServerFirstRecaps()
            guard !Task.isCancelled else { return }
            await batch.serverCreateWake()
        }
        if foreground {
            await reconcile()
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await reconcile() }
            group.addTask { _ = try? await Task.sleep(for: .seconds(20)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Runs a processing pass whenever the app database can open.
    static func backgroundRefresh(runtime: ProcessingRuntime?,
                                  fallback: ProcessingRefreshScheduling) async {
        guard let runtime else {
            fallback.submit(earliest: Date().addingTimeInterval(Double(ProcessingRefresh.resumeDelay) / 1000))
            return
        }
        defer { if !runtime.deleted { runtime.scheduler?.refresh() } }
        guard !Task.isCancelled else { return }
        await runtime.refreshPass()
    }
    /// One background pass: the balance, every open batch read (R70), the transport, then the
    /// topic summaries. BLZ7: at expiration nothing new starts, the call in flight is cancelled and
    /// its job saved as `queued`, and the transport requests the next refresh on its way out.
    /// If this pass joins one the app started (`run()` returns at once while a pass runs), it waits
    /// for that pass. Expiration stops it unless the app is in the foreground and still using it.
    func refreshPass() async {
        guard !deleted else { return }
        await withTaskCancellationHandler {
            await work.run { await self.refreshSteps() }
        } onCancel: { [transport, isActive] in
            Task { if !(await isActive()) { await transport.expire() } }
        }
    }
    private func refreshSteps() async {
        guard !Task.isCancelled, !deleted else { return }
        await backgroundBalance()
        await Self.runRefreshSteps(
            poll: { await self.batch.requestPoll() },
            transport: { try? await self.transport.run() },
            summaries: {})
        await transport.idle()
        guard !Task.isCancelled, !deleted else { return }
        await topicSummaries.refreshPending()
        guard !Task.isCancelled, !deleted else { return }
        await relatedLinks.refreshPending()
        guard !Task.isCancelled, !deleted else { return }
        await profileLearning.refreshPending()
    }
    static func runRefreshSteps(poll: () async -> Void, transport: () async -> Void,
                                summaries: () async -> Void) async {
        guard !Task.isCancelled else { return }
        await poll()
        guard !Task.isCancelled else { return }
        await transport()
        guard !Task.isCancelled else { return }
        HeatTelemetry.activity("summary", started: true)
        defer { HeatTelemetry.activity("summary", started: false) }
        await summaries()
    }

    init(database: RecapDatabase, defaults: AccountSettings = .standard, http: ProcessingHTTP = URLSessionProcessingHTTP(),
         batchHTTP: BatchHTTP = URLSessionBatchHTTP(),
         keys: ProviderKeyStoring = KeyStore(), uploads: URL = ProcessingQueue.defaultUploads,
         schedule: @escaping Schedule = { work in Task.detached(priority: .utility) { await work() } },
         rollups refresher: ProcessingRefreshScheduling? = nil, activation center: NotificationCenter? = nil,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         extractors: [any LocalExtractor] = [LocalModelExtractor(model: AppleFMEngine())],
         isActive: @escaping @Sendable () async -> Bool = { await MainActor.run { UIApplication.shared.applicationState == .active } },
         paths: NetworkPathWatching = NWPathNetworkWatcher(), lifecycle: NotificationCenter = .default,
         jobSettings: (@Sendable () -> ConversationBuilder.JobSettings)? = nil, installServerRecaps: Bool = false,
         sendWindow: (@Sendable () async -> TimeInterval)? = nil) {
        SpendThreshold.settle(defaults: defaults, database: database)  // SO-F: No Limit for new installs only.
        topicSummaries = TopicSummaryService(database: database, defaults: defaults,
            client: HostedSummaryRouter.wrap(CloudTopicSummaryClient(keys: keys, http: TopicSummaryProcessingHTTP(http: http), defaults: defaults),
                                             database: database, defaults: defaults, now: now, personalCanStart: isActive), now: now)
        // Related links follow their own model (AI › Other Uses), not the recap model.
        // `RelatedLinksService.refresh` checks its own vendor, the On-device only switch and the key.
        relatedLinks = RelatedLinksService(database: database, defaults: defaults, keys: keys,
            http: TopicSummaryProcessingHTTP(http: http), now: now)
        // PRF1: learning runs on the model chosen in AI › Model, never with On-device only.
        // `ProfileLearningService.released` turns it off. Owner-entered details work regardless.
        // The job settings follow AI › Model, so in the app this is always Claude or ChatGPT; a test that injects
        // another wire (OpenRouter, xAI) keeps learning off.
        let learnProfiles: @Sendable () -> Bool = {
            ProfileLearningService.released && (ProcessingProvider(rawValue: (jobSettings?() ?? .current(defaults: defaults)).provider)?.hasAccounts ?? false)
        }
        profileLearning = ProfileLearningService(database: database, defaults: defaults,
            client: HostedSummaryRouter.wrap(CloudTopicSummaryClient(keys: keys, http: TopicSummaryProcessingHTTP(http: http), defaults: defaults),
                                             database: database, defaults: defaults, now: now, personalCanStart: isActive), now: now, isEnabled: learnProfiles)
        templateResults = TemplateResultService(database: database, defaults: defaults,
            client: HostedSummaryRouter.wrap(CloudTopicSummaryClient(keys: keys, http: TopicSummaryProcessingHTTP(http: http), defaults: defaults),
                                             database: database, defaults: defaults, now: now, personalCanStart: isActive), now: now)
        TemplateResultServices.register(templateResults, for: database)
        let queue = ProcessingQueue(store: ProcessingStore(database: database, now: now), uploads: uploads, now: now, authorizeServerRecap: { db, entry in
            try ServerFirstRecapPolicy.allowsReceipt(entry, keys: keys)
        }, snapshot: { provider, model in
            provider == .openrouter ? ProviderModel.storedSnapshot(model: model, defaults: defaults) : nil
        })
        let pauses = ProcessingPauseStore(defaults: defaults)
        let work = ProcessingWork()
        self.work = work
        self.enqueue = schedule
        // Include callbacks captured here by receipts and observations, even
        // if the scheduler starts them after the account was closed.
        let schedule: Schedule = { [submit = schedule] operation in
            submit { await work.run(operation) }
        }
        self.queue = queue; self.pauses = pauses; self.schedule = schedule; self.center = center
        // Claude in the app (R175); tests of the OpenRouter and xAI wires inject their own choice.
        let settings: @Sendable () -> ConversationBuilder.JobSettings = jobSettings ?? { ConversationBuilder.JobSettings.current(defaults: defaults) }
        let scheduler = refresher.map { RollupScheduler(queue: queue, settings: settings, now: now, refresher: $0) }
        self.scheduler = scheduler
        let onDeviceOnly: @Sendable () -> Bool = { defaults.bool(forKey: "processing.onDeviceOnly") }
        // P9: the batch route (unverified until `BatchLiveCheck`, decision 1) and the spend hold.
        let route = BatchRouteState(defaults: defaults, appVersion: BatchRouteState.currentAppVersion)
        // GPT1: OpenAI jobs go live because there is no batch route here. Each job follows its own provider,
        // so a first recap on Claude can still batch when Improve With is on ChatGPT.
        queue.batchRouteLive = { (provider: ProcessingProvider) -> Bool in !route.isUsable(for: provider) }
        queue.holdReplacements = { [unowned queue] db, reserved in
            try SpendLedger.over(db, now: now(), timeZone: queue.store.timeZone, threshold: SpendThreshold(defaults: defaults).microUSD, reserved: reserved)
        }
        let batch = BatchWorker(queue: queue, http: batchHTTP, keys: keys, pauses: pauses, isOnDeviceOnly: onDeviceOnly,
                                settings: settings, route: route, tmp: uploads.deletingLastPathComponent(), now: now,
                                serverBatches: installServerRecaps ? ServerFirstRecapBatch(queue: queue, keys: keys, pilot: .shared) : nil,
                                admission: work.admission)
        self.batch = batch
        let serverRecaps = installServerRecaps ? ServerFirstRecapRuntime(queue: queue, pauses: pauses, keys: keys,
            delivery: ServerFirstRecapDelivery(queue: queue, pauses: pauses, defaults: defaults), defaults: defaults, pilot: .shared) : nil
        let hostedMembership = HostedCloudMembershipStore()
        let hostedRecaps: HostedRecapRuntime? = HostedCloudConfiguration().flatMap { configuration in
            guard let root = database.storageRoot?.appendingPathComponent("hosted-jobs", isDirectory: true) else { return nil }
            let ownership = HostedOwnership(queue: queue, configuration: configuration, membershipStore: hostedMembership,
                                            onDeviceOnly: onDeviceOnly, now: now)
            queue.isHostedOwned = { ownership.owns($0, $1) }
            return HostedRecapRuntime(queue: queue, configuration: configuration, membershipStore: hostedMembership,
                                      jobStore: HostedJobStore(root: root), now: now, onDeviceOnly: onDeviceOnly)
        }
        transport = ProcessingTransport(queue: queue, http: http, keys: keys, pauses: pauses,
                                        isOnDeviceOnly: onDeviceOnly,
                                        settings: settings, scheduler: scheduler, now: now, batch: batch, defaults: defaults,
                                        isActive: isActive, serverRecaps: serverRecaps, sendWindow: sendWindow,
                                        hostedRecaps: hostedRecaps)
        let runner = LocalExtractorRunner(store: queue.store, extractors: extractors, pauses: pauses, isActive: isActive,
                                          isOnDeviceOnly: onDeviceOnly, now: now,
                                          applyHook: { [profileLearning, schedule] id in
                                              schedule { await profileLearning.recapCommitted(conversationID: id) }
                                          })
        self.runner = runner; self.paths = paths; self.lifecycle = lifecycle; self.onDeviceOnly = onDeviceOnly
        // PRF1: a committed recap queues the profile job on its own task, so it never delays or fails the recap's apply.
        // TPL4: the default template formats the one recap rather than creating a separate write-up
        // (`RecapTemplates.migrateDefaultIsTheFormat`).
        queue.applyHook = { [database, profileLearning, schedule] generation, committed in
            guard committed else { return }
            let id = try database.queue.read { db in
                try Int64.fetchOne(db, sql: "SELECT CAST(target AS INTEGER) FROM job WHERE generation=? AND kind='extract' LIMIT 1", arguments: [generation])
            }
            if let id {
                schedule { await profileLearning.recapCommitted(conversationID: id) }
            }
        }
        self.isActive = isActive
        observer = NotificationCenter.default.addObserver(forName: ProviderSettings.didChange, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo as? [String: String] ?? [:]
            Task { @MainActor in self?.settingsChanged(info) }
        }
        ownModelObserver = NotificationCenter.default.addObserver(forName: OwnModelSelection.changed, object: defaults, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.deleted else { return }
                self.schedule { [transport = self.transport] in await transport.ownModelSelectionChanged() }
            }
        }
        activeObserver = center?.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // Opening the app should show current Today content, so rewrite a changed day now.
            Task { @MainActor in
                guard let self, !self.deleted else { return }
                self.scheduler?.noteOwnerOpened()
                self.kick(retryOwnModel: true)
            }
        }
        // P7: leaving the foreground stops the fallback; the conversation in flight applies nothing.
        backgroundObserver = lifecycle.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { await runner.cancelPass() }
        }
        if installServerRecaps {
            let transport = self.transport
            recapCancellations = ValueObservation.tracking { db in
                try ServerFirstRecapHandoff.invalidated(db) + ServerFirstRecapBatch.invalidated(db)
            }.removeDuplicates().start(in: database.queue, onError: { error in
                Logger(subsystem: RecapIdentity.logSubsystem, category: "Processing")
                    .error("Server recap cancellation observation failed: \(String(describing: error), privacy: .private)")
            }, onChange: { ids in
                if !ids.isEmpty {
                    schedule {
                        await transport.reconcileServerFirstRecaps()
                        await batch.serverCreateWake()
                    }
                }
            })
        }
    }
    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let ownModelObserver { NotificationCenter.default.removeObserver(ownModelObserver) }
        if let activeObserver { center?.removeObserver(activeObserver) }
        if let backgroundObserver { lifecycle.removeObserver(backgroundObserver) }
        paths.cancel()
    }

    /// Fence new work before the model waits for transcription to stop.
    func closeAdmissionForAccountDeletion() {
        work.admission.close()
    }

    func stopForAccountDeletion() async {
        closeAdmissionForAccountDeletion()
        paths.cancel()
        recapCancellations?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let activeObserver { center?.removeObserver(activeObserver) }
        if let backgroundObserver { lifecycle.removeObserver(backgroundObserver) }
        let pending = await work.close()
        await transport.stopForAccountDeletion { [runner] in
            await runner.stopForAccountDeletion()
        }
        for task in pending { await task.value }
        // Some enqueued callbacks may never start. A late callback can
        // release its own hold again safely without ending another one.
        let holds = kickHolds.values
        kickHolds.removeAll()
        for hold in holds { hold.release() }
        BackgroundProcessingRefresh().cancel()
    }
    func launch() {
        guard !deleted else { return }
        var runStartupMaintenance = false
        if !loggedLaunchCount {
            loggedLaunchCount = true
            runStartupMaintenance = true
            if let count = try? queue.store.queuedJobCount() {
                Logger(subsystem: RecapIdentity.logSubsystem, category: "Processing")
                    .info("\(count, privacy: .public)")
            }
        }
        // Startup data maintenance shares the utility task with transport recovery so constructing
        // a SpeakerStore on the main actor never performs the one-time full voice re-match.
        schedule { [database = queue.store.database, transport, runStartupMaintenance] in
            if runStartupMaintenance { SpeakerStore(database: database).restoreAutomaticallyReclassifiedGrokOnce() }
            try? await transport.launch()
        }
        // P7: the path monitor starts here, never in `init`.
        paths.start { [weak self] satisfied in Task { @MainActor in self?.pathChanged(satisfied) } }
    }
    /// P7 fix 2: the sweep runs before the transport pass, and again (with a send) after a
    /// fallback pass that applied with the switch off, so provisional output always gets its
    /// cloud redo. Both sweeps are no-ops while the switch is on or without settings.
    ///
    /// BKG1: each pass holds background time, so a recap call that starts as a conversation closes
    /// (often with Recap off screen, after a background transcription pass) is not frozen halfway.
    /// When iOS reclaims the time, the same rule as the background refresh applies (BLZ7): off
    /// screen, the call in flight is cancelled and its job saved as queued for the next pass.
    func kick() { kick(retryOwnModel: false) }

    private func kick(retryOwnModel: Bool) {
        guard !deleted else { return }
        balanceRefresh()
        let pass = KickedPass()
        let hold = backgroundTime.flatMap { system in
            BackgroundTime.hold("Recap recaps", system: system, expired: { [transport, isActive] in
                // Off screen the whole pass stops: no new send or summary starts after the time
                // is handed back, and the call in flight returns to `queued` (BLZ7).
                Task {
                    guard !(await isActive()) else { return }
                    await MainActor.run { pass.cancel() }
                    await transport.expire()
                }
            })
        }
        if let hold { kickHolds[ObjectIdentifier(hold)] = hold }
        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            guard let hold else { return }
            self?.kickHolds[ObjectIdentifier(hold)] = nil
            hold.release()
        }
        enqueue { [work, transport, runner, onDeviceOnly, topicSummaries, relatedLinks, profileLearning] in
            let operation: @Sendable () async -> Void = {
                if retryOwnModel { await transport.ownModelForegrounded() }
                await transport.sweepThenRun()
                guard !Task.isCancelled else { return }
                await topicSummaries.refreshPending()
                guard !Task.isCancelled else { return }
                await relatedLinks.refreshPending()
                guard !Task.isCancelled else { return }
                await profileLearning.refreshPending()
                guard !Task.isCancelled else { return }
                if await runner.pass() > 0, !onDeviceOnly(), !Task.isCancelled { await transport.sweepThenRun() }
                // A pass another kick started is joined, so the time covers the call actually in flight.
                if hold != nil { await transport.idle() }
            }
            let task = Task { await work.run(operation) }
            await MainActor.run { pass.start(task) }
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            await finish()
        }
    }

    /// P7: the first satisfied report counts; a later one only after an unsatisfied one. The
    /// transport sweeps (never while the switch is on, decision 12), then sends. Fix 1: with the
    /// switch off, a running fallback pass is cancelled and awaited first, so no device result
    /// lands after the sweep looked (it would leave a failed cloud job without a redo).
    func pathChanged(_ satisfied: Bool) {
        guard !deleted else { return }
        defer { pathSatisfied = satisfied }
        guard satisfied, pathSatisfied != true else { return }
        schedule { [transport, runner, onDeviceOnly] in
            if !onDeviceOnly() { await runner.stopPass() }
            await transport.networkSatisfied()
        }
    }

    private func settingsChanged(_ info: [String: String]) {
        guard !deleted else { return }
        let provider = info["provider"].flatMap(ProcessingProvider.init(rawValue:))
        switch info["change"] {
        case "onDeviceOnly":
            // P7: on, the transport cancels its tasks, then the fallback runs; off, a running
            // fallback pass is cancelled and awaited (fix 1), then the transport sweeps and sends.
            schedule { [transport, runner, onDeviceOnly] in
                if !onDeviceOnly() { await runner.stopPass() }
                await transport.onDeviceOnlyChanged()
                if onDeviceOnly() { await runner.pass() }
            }
            return
        case "key":
            if let provider { pauses.clearProvider(provider) }
        case "model":
            if let provider, let model = info["model"] { pauses.clearModel(provider, model: model) }
        default: break
        }
        // No settings value is captured here: a task that runs late would replace generations
        // with an outdated choice. The transport reads the persisted settings fresh before every
        // selection and apply, and replaces unfinished generations whole there (R53).
        schedule { [transport] in try? await transport.run() }
    }
}

/// BKG1: one kicked pass, so background-time expiry can cancel it as a whole. A cancel that
/// arrives before the pass starts cancels it as it starts.
@MainActor private final class KickedPass {
    private var task: Task<Void, Never>?
    private var cancelled = false
    func start(_ work: Task<Void, Never>) { task = work; if cancelled { work.cancel() } }
    func cancel() { cancelled = true; task?.cancel() }
}

/// The real due-time refresh (R7). `submit` is unavailable in the simulator
/// (`BGTaskScheduler.Error.unavailable`); the error is tolerated and logged, never thrown, and
/// the next foreground still runs the pass.
final class BackgroundProcessingRefresh: ProcessingRefreshScheduling {
    func submit(earliest: Date) {
        let request = BGAppRefreshTaskRequest(identifier: ProcessingRefresh.identifier)
        request.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(request)
            HeatTelemetry.submission("processing_refresh_request", accepted: true)
        }
        catch {
            HeatTelemetry.submission("processing_refresh_request", accepted: false)
            Logger(subsystem: RecapIdentity.logSubsystem, category: "Processing")
                .info("refresh request not accepted: \((error as NSError).code, privacy: .public)")
        }
    }
    func cancel() { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: ProcessingRefresh.identifier) }
}

#endif

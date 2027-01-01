import Foundation

/// The two HTTP calls processing makes: an upload of a stored body from its file, and the
/// OpenRouter endpoint probe (R78). Tests inject a fake; production uses `URLSessionProcessingHTTP`.
protocol ProcessingHTTP: Sendable {
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse)
    func get(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Foreground transport. The design's background session
/// (`<bundle id>.processing`) cannot be exercised in tests, so P6 ships this and
/// records the gap (P6-REPORT): a task dies with the process, and launch recovery covers it.
/// Built through `ProviderHTTPSession.make`, which refuses every redirect, from a configuration
/// only: no cache, no cookies, no logging and no automatic retries.
final class URLSessionProcessingHTTP: ProcessingHTTP, @unchecked Sendable {
    private let session: URLSession
    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 900
        configuration.timeoutIntervalForResource = 3600
        session = ProviderHTTPSession.make(configuration: configuration)
    }
    deinit { session.invalidateAndCancel() }
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.upload(for: request, fromFile: file)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        return (data, http)
    }
    func get(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        return (data, http)
    }
}

/// The send-time request around a stored body: the same endpoint, method and headers the adapter
/// builds, with the key only in Authorization. The body itself goes from the upload file.
enum ProcessingWire {
    static func endpoint(_ provider: ProcessingProvider) -> URL {
        switch provider {
        case .anthropic: return URL(string: "https://api.anthropic.com/v1/messages")!
        case .openai: return OpenAIAPI.endpoint
        case .google: return GeminiAPI.endpoint
        case .xai: return URL(string: "https://api.x.ai/v1/responses")!
        case .openrouter: return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        case .ownModel: return URL(string: "about:blank")! // This route has no cloud endpoint.
        }
    }
    static func request(provider: ProcessingProvider, key: String) throws -> URLRequest {
        guard provider != .ownModel, let normalized = try? ProviderKeyValidation.normalized(key), normalized == key else { throw ProviderError.authentication }
        var request = URLRequest(url: endpoint(provider), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if provider == .anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(ClaudeAPI.version, forHTTPHeaderField: "anthropic-version")
            request.setValue(ClaudeAPI.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        } else { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }
}

/// Points at which a test may stop the transport as if the app were killed.
enum ProcessingStep: Equatable {
    case prepared(Int64), fileWritten(Int64), responded(Int64), received(Int64)
    /// Inside the apply transaction (a kill rolls it back), then after its commit and before the file cleanup.
    case applying(String), applied(String)
}

/// Account deletion closes admission synchronously, before hopping to the
/// actors that cancel and join work. A timer and a standalone batch must
/// observe the same boundary even if either actor is busy.
final class ProcessingAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool { lock.withLock { closed } }
    func close() { lock.withLock { closed = true } }
}

/// Work that can also arrive independently of a processing pass, such as a
/// server push. Close admission before cancelling. Even a cancelled caller
/// must join all the work that was already admitted before storage can close.
actor ProcessingWork {
    nonisolated let admission: ProcessingAdmission
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(admission: ProcessingAdmission = ProcessingAdmission()) {
        self.admission = admission
    }

    func run(_ operation: @escaping @Sendable () async -> Void) async {
        guard !admission.isClosed, !Task.isCancelled else { return }
        let id = UUID()
        let task = Task { [admission] in
            guard !admission.isClosed, !Task.isCancelled else { return }
            await operation()
        }
        tasks[id] = task
        defer { tasks[id] = nil }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func close() -> [Task<Void, Never>] {
        admission.close()
        let current = Array(tasks.values)
        for task in current { task.cancel() }
        return current
    }
}

/// Flow 5's live transport. One actor serializes the "On-device only" switch with starting a
/// send (flow 11): the switch is read inside the transaction that marks a job `sending` and
/// again just before the task starts, with no suspension in between, and turning it on cancels
/// every task in flight. At most 4 live calls run at once; OpenRouter's batch-route jobs 2.
actor ProcessingTransport {
    private let defaults: AccountSettings
    /// The Claude or OpenAI account list a job of `provider` walks (R175, GPT1).
    private func accounts(_ provider: ProcessingProvider) -> ClaudeAccounts { ClaudeAccounts(defaults: defaults, keys: keys, vendor: provider) }
    private let queue: ProcessingQueue
    private let http: ProcessingHTTP
    private let keys: ProviderKeyStoring
    private let pauses: ProcessingPausing
    private let isOnDeviceOnly: @Sendable () -> Bool
    /// Whether Recap is on screen; nil (tests) means it is. A call cut off screen is `interrupted`, not counted.
    private let isActive: (@Sendable () async -> Bool)?
    /// Seconds the app can still run: very large on screen, iOS's remaining background time off it. Nil (tests)
    /// never holds a send back.
    private let sendWindow: (@Sendable () async -> TimeInterval)?
    /// A live recap call can outlast a background wake. When less than this much time remains, leave
    /// it queued and unattempted for the screen or a longer wake.
    static let liveRecapWindow: TimeInterval = 120
    private let maxLive: Int
    /// The persisted provider and model choice; nil leaves generations as they are (tests).
    private let settings: (@Sendable () -> ConversationBuilder.JobSettings)?
    /// When rollups are built (P8); nil leaves them out (P6's tests), so no day job is queued.
    private let scheduler: RollupScheduler?
    private var recovered = false
    private var hook: (ProcessingStep) throws -> Void = { _ in }
    nonisolated let admission: ProcessingAdmission
    private var deleted: Bool { admission.isClosed }
    private var inFlight: [Int64: Task<(Data, HTTPURLResponse), Error>] = [:]
    /// From prepare through the receipt, including photo loading before an upload starts.
    private var preparedLiveSends = 0
    /// P7 fix 1: routing probes in flight, cancelled by the switch like uploads (flow 11).
    private var probing: [Int64: Task<(Data, HTTPURLResponse), Error>] = [:]
    private var activePass: Task<Void, Error>?
    private var running: Bool { activePass != nil }
    private let pushes: ProcessingWork
    private var again = false
    private var wakeTask: Task<Void, Never>?
    /// Set by `expire()` while a pass runs: that pass picks nothing more. Cleared when it ends.
    private var stopRequested = false
    /// Callers of `idle()` waiting for the running pass to end.
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The pass is to stop: its own task was cancelled (a background refresh at its expiration)
    /// or a background refresh it joined expired.
    private var stopping: Bool { deleted || Task.isCancelled || stopRequested }
    /// P7: the redo sweep's clock (the queue's own clock is private).
    private let now: () -> Int64
    private let sleep: @Sendable (UInt64) async -> Void
    /// P7 fix 3, R134: the redo sweep's revive count for this process, shared by every trigger.
    private let reviveBudget = RedoReviveBudget()
    /// P9: the xAI batch route; nil leaves it out (P6 to P8's tests).
    private let batch: BatchWorker?
    private let serverRecaps: ServerFirstRecapRuntime?
    private let hostedRecaps: HostedRecapRuntime?
    private let ownModel: OwnModelSelection
    private let ownModelClient: OwnModelClient
    private var ownModelCalls: [Int64: Task<Void, Error>] = [:]

    init(queue: ProcessingQueue, http: ProcessingHTTP, keys: ProviderKeyStoring, pauses: ProcessingPausing,
         isOnDeviceOnly: @escaping @Sendable () -> Bool, maxLive: Int = 4,
         settings: (@Sendable () -> ConversationBuilder.JobSettings)? = nil, scheduler: RollupScheduler? = nil,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }, batch: BatchWorker? = nil,
         sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
         defaults: AccountSettings = .standard, isActive: (@Sendable () async -> Bool)? = nil,
         serverRecaps: ServerFirstRecapRuntime? = nil, sendWindow: (@Sendable () async -> TimeInterval)? = nil,
         hostedRecaps: HostedRecapRuntime? = nil, ownModel: OwnModelSelection? = nil,
         ownModelClient: OwnModelClient = OwnModelClient()) {
        self.isActive = isActive
        self.sendWindow = sendWindow
        self.defaults = defaults
        self.queue = queue; self.http = http; self.keys = keys; self.pauses = pauses
        self.isOnDeviceOnly = isOnDeviceOnly; self.maxLive = maxLive; self.settings = settings
        self.scheduler = scheduler
        self.now = now
        self.sleep = sleep
        self.batch = batch
        let admission = batch?.admission ?? ProcessingAdmission()
        self.admission = admission
        self.pushes = ProcessingWork(admission: admission)
        self.serverRecaps = serverRecaps
        self.hostedRecaps = hostedRecaps
        self.ownModel = ownModel ?? OwnModelSelection(defaults: defaults)
        self.ownModelClient = ownModelClient
    }

    func setHook(_ hook: @escaping (ProcessingStep) throws -> Void) {
        self.hook = hook
        queue.applyHook = { generation, committed in try hook(committed ? .applied(generation) : .applying(generation)) }
    }

    /// Launch (flow 5 "On launch"). Recovery is part of every pass's start (below), so a launch
    /// and a drain kick that race reach it in either order with the same result.
    func launch() async throws {
        try await run()
    }

    /// Applies what is received and sends what is due until nothing more is due now. A call
    /// while a pass runs makes that pass go round once more. The first pass of this transport
    /// (one per process) recovers first, awaited before anything is applied or sent and before
    /// any task of this process exists, so recovery never closes a live upload of its own.
    ///
    /// P8: the rollup scheduler runs after each apply and before each pick, inside the loop that
    /// runs only while "On-device only" is off. A cancelled task (a background refresh at its
    /// expiration) leaves the loop before the scheduler and before any further pick, and
    /// `process` checks again before each prepare, so jobs not yet sent stay `queued` with no
    /// attempt.
    ///
    /// BLZ7: cancelling a task also cancels its in-flight live call. This transport's session is
    /// foreground-only, so the call would die with the suspended process anyway. A handler still
    /// waiting on it past its expiration gets the app terminated. The job goes back to `queued`
    /// with its attempt `unknown` and a counted attempt, and is sent again at the next pass.
    /// A call while a pass runs still returns at once (`again`); a background handler that
    /// joined a foreground pass waits for it with `idle()` and stops it with `expire()`.
    /// Every exit, a thrown error included, requests the next refresh (R7), so the chain of
    /// background refreshes never ends while work is due.
    func stopForAccountDeletion(afterClosing: @Sendable () async -> Void = {}) async {
        admission.close()
        wakeTask?.cancel()
        wakeTask = nil
        // An HTTP handle can finish before its receipt, photos or server
        // handoff. Join the whole pass, including one started by a deadline.
        let pass = activePass
        pass?.cancel()
        for task in inFlight.values { task.cancel() }
        for task in ownModelCalls.values { task.cancel() }
        for task in probing.values { task.cancel() }
        let pending = await pushes.close()
        await batch?.beginAccountDeletion()
        // A local extractor may ignore cancellation for a while. Admit no
        // deadline, batch or push work while the runtime waits for it.
        await afterClosing()
        await batch?.stopForAccountDeletion()
        _ = await pass?.result
        for push in pending { await push.value }
    }

    func run() async throws {
        guard !deleted else { return }
        guard !running else { again = true; return }
        wakeTask?.cancel()
        wakeTask = nil
        let pass = Task { try await runPass() }
        activePass = pass
        do {
            try await withTaskCancellationHandler { try await pass.value } onCancel: { pass.cancel() }
        } catch {
            BackgroundRetryDiagnostics.record("processing_pass", error)
            throw error
        }
    }

    private func runPass() async throws {
        var finished = false
        defer {
            // R7: one refresh request at the earliest future due time, or none, on every exit.
            // A pass that stopped early or threw leaves work behind, so the next refresh comes soon.
            if !deleted, !isOnDeviceOnly() { scheduler?.refresh(stopped: stopping || !finished) }
            activePass = nil; stopRequested = false
            let waiters = idleWaiters.values; idleWaiters = [:]
            for waiter in waiters { waiter.resume() }
            armWake()
        }
        guard !deleted else { return }
        if !recovered {
            if hostedRecaps == nil { try queue.releaseUnconfiguredHosted() }
            try queue.recover(settings: settings)
            recovered = true
        }
        if !stopping { await serverRecaps?.reconcile(settings: settings) }
        if !stopping, let hostedRecaps, !deleted { await hostedRecaps.reconcile() }
        guard !deleted else { return }
        var sends: [Int64: Int] = [:]
        repeat {
            again = false
            try applyCurrent()
            while !deleted && !isOnDeviceOnly() {
                if stopping { break }
                // The persisted choice, read inside the replacing transaction, wins before every
                // selection (R53): nothing queued under an older choice is picked.
                if let settings { try queue.replaceGenerations(settings: settings) }
                try scheduler?.pass()
                let picked = try await pick(excluding: sends)
                if picked.isEmpty { break }
                for job in picked { sends[job.id, default: 0] += 1 }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for job in picked { group.addTask { try await self.process(job) } }
                    try await group.waitForAll()
                }
                guard !deleted else { return }
                try applyCurrent()
            }
            // P9: the batch worker's pass, with the switch on too (its launch sweep is local and it
            // makes no request then). Something received or sent back live goes round once more.
            if !deleted, !stopping, let batch, try await batch.pass() { again = true }
        } while !deleted && again && !isOnDeviceOnly() && !stopping
        finished = true
    }

    /// A held job is absent from `due()`, so an idle foreground app otherwise has no event that
    /// calls `run()` at its deadline. Re-arm after every pass because preparation can extend the
    /// deadline when transcription made newer durable progress.
    private func armWake() {
        guard !deleted else { return }
        let stamp = now()
        let next: Int64?
        do { next = try queue.nextAttempt(after: stamp, includePhone: !isOnDeviceOnly()) }
        catch {
            BackgroundRetryDiagnostics.record("phone_attempt_wake", error, dataErrorsOnly: false)
            next = nil
        }
        var poll: Int64?
        if serverRecaps != nil {
            do { poll = try queue.nextServerRecapPoll(after: stamp) }
            catch { BackgroundRetryDiagnostics.record("server_recap_poll", error, dataErrorsOnly: false) }
        }
        guard let deadline = [next, poll].compactMap({ $0 }).min() else { return }
        let delay = UInt64(max(0, deadline - stamp)) * 1_000_000
        // BLZ7 can finish a pass from an already-cancelled background-refresh task. A child
        // task created in that context can start cancelled and discard this deadline. The wake
        // is transport-owned (and explicitly cancelled above), so detach it from the caller.
        wakeTask = Task.detached { [weak self, sleep] in
            await sleep(delay)
            guard !Task.isCancelled else { return }
            await self?.wake()
        }
    }

    private func wake() async {
        guard !deleted, !Task.isCancelled else { return }
        wakeTask = nil
        try? await run()
    }

    func reconcileServerFirstRecaps() async {
        guard !deleted, let serverRecaps else { return }
        await pushes.run { [settings] in await serverRecaps.reconcile(settings: settings) }
    }

    /// BLZ7: a background refresh's expiration reached a pass it did not start (it joined a
    /// pass already running). That pass picks nothing more, and its live calls and probes in
    /// flight are cancelled: each job returns to `queued` with its attempt `unknown`, counted
    /// because the provider may already have received it.
    /// Nothing happens when no pass runs. Batch work is left alone; its own recovery covers a
    /// suspension (R73).
    func expire() {
        guard running else { return }
        stopRequested = true
        for task in inFlight.values { task.cancel() }
        for task in ownModelCalls.values { task.cancel() }
        for task in probing.values { task.cancel() }
    }

    /// Returns once no pass is running, or at once when the caller's task is cancelled, so a
    /// background handler covers a pass it joined without outliving its expiration.
    func idle() async {
        guard running else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !running { waiter.resume() } else { idleWaiters[id] = waiter }
            }
        } onCancel: {
            Task { await self.resumeIdle(id) }
        }
    }
    private func resumeIdle(_ id: UUID) { idleWaiters.removeValue(forKey: id)?.resume() }

    /// Reconciles with the persisted settings, then applies. Both read the settings inside their
    /// own transactions, each generation's apply included (L7): a choice persisted between two
    /// apply transactions is the one the second one acts on.
    private func applyCurrent() throws {
        if let settings { try queue.replaceGenerations(settings: settings) }
        try queue.applyReady(settings: settings)
        try queue.cleanupUploads()
    }

    /// The switch went on: every task in flight is cancelled and its job returns to `queued`
    /// with its attempt `unknown` without consuming its retry allowance (flow 11). Off: the redo
    /// sweep (P7, when `settings` is set), then a pass starts.
    func onDeviceOnlyChanged() async {
        guard !deleted else { return }
        if isOnDeviceOnly() {
            let hadLiveCalls = preparedLiveSends > 0 || !ownModelCalls.isEmpty
            for task in inFlight.values { task.cancel() }
            for task in ownModelCalls.values { task.cancel() }
            for task in probing.values { task.cancel() }
            await batch?.cancelInFlight()
            await batch?.serverCreateWake()
            // The caller starts the device pass next. Let cancelled live sends record their
            // receipts first so a cancelled Update no longer looks like a running cloud rewrite.
            if hadLiveCalls { await idle() }
        } else {
            try? redoSweep()
            try? await run()
        }
    }

    /// P10 (R31): Forget's after-commit action. Cancels the uploads of jobs marked `purge_files`;
    /// each one's `receive(.cancelled)` then stops it (superseded, attempt `unknown`, cost kept).
    /// It does not wait for them: a mark whose job is still `sending` is cleared by a later purge.
    func cancelPurged() async {
        guard !deleted else { return }
        await batch?.cancelPurged()
        await batch?.serverCreateWake()
        cancelMarked()
    }
    /// P9: `cancelPurged`'s P10 body, synchronous so GRDB's synchronous read is the one called.
    private func cancelMarked() {
        guard !deleted, (!inFlight.isEmpty || !ownModelCalls.isEmpty),
              let marked = try? queue.store.database.queue.read({ try Int64.fetchAll($0, sql: "SELECT id FROM job WHERE purge_files=1") }) else { return }
        for id in marked { inFlight[id]?.cancel(); ownModelCalls[id]?.cancel() }
    }

    /// P7: the network path became satisfied. The redo sweep (only with the switch off and
    /// `settings` set, decision 12), then a pass.
    func networkSatisfied() async {
        if ownModel.id != nil, !isOnDeviceOnly(), !deleted { try? queue.wakeOwnModel() }
        await sweepThenRun()
    }

    /// P7 fix 2: the redo sweep (only with the switch off and `settings` set), then a pass. The
    /// runtime's `kick()` runs it before every fallback pass and again after one that applied,
    /// so a device run that lands after the last network edge, or a cloud job that fails after
    /// one landed, is never left without a redo. Revives stay paced by the backoff and the
    /// 5-attempt rule: the sweep only revives a job that is `failed`, never one still pending.
    func sweepThenRun() async {
        guard !deleted else { return }
        try? redoSweep()
        try? await run()
    }

    /// P7, flow 7: `fallback_redo` for every device-run conversation with no pending job.
    private func redoSweep() throws {
        guard let settings, !isOnDeviceOnly() else { return }
        try LocalExtractorRunner.redoSweep(database: queue.store.database, settings: settings(), now: now(), budget: reviveBudget)
    }

    private func pick(excluding sends: [Int64: Int]) async throws -> [ProcessingQueue.Job] {
        var batchRoute = 0
        var pickedOwnModel = false
        let mayPickOwnModel = ownModel.id != nil ? (await isActive?() ?? true) : false
        var picked: [ProcessingQueue.Job] = []
        // Every provider, not only those with a due job: Improve-only and batch-only work must not stay paused.
        for provider in ProcessingProvider.allCases { liftMissingKeyPause(provider) }
        for job in try queue.due(includeBatch: hostedRecaps != nil) where inFlight[job.id] == nil && (sends[job.id] ?? 0) < 3 {
            guard picked.count + inFlight.count < maxLive, let provider = ProcessingProvider(rawValue: job.provider) else { continue }
            if provider == .ownModel {
                guard mayPickOwnModel, !pickedOwnModel, ownModelCalls.isEmpty else { continue }
                pickedOwnModel = true
                picked.append(job)
                continue
            }
            // Hosted eligibility comes before the personal batch/live split and before personal provider pauses.
            let hosted = if let hostedRecaps { await hostedRecaps.owns(job) } else { false }
            if !hosted, job.route == "batch", !queue.batchRouteLive(provider) { continue }
            if !hosted, pauses.pause(provider: provider, model: job.model) != nil { continue }
            if job.route == "batch" {
                guard batchRoute < 2 else { continue }
                batchRoute += 1
            }
            picked.append(job)
        }
        return picked
    }

    /// A missing-key pause lifts automatically once a key is saved on this iPhone through iCloud Keychain
    /// or by the owner. A refused-key pause stays until the key changes, except for legacy pauses: with no
    /// key it becomes a missing-key pause; with a key it lifts once (a still-refused key pauses again).
    /// Reads only whether a key exists, never its value.
    private func liftMissingKeyPause(_ provider: ProcessingProvider) {
        guard pauses.pause(provider: provider, model: "") == .authentication else { return }
        let present: Bool?
        do {
            present = try provider.hasAccounts
                ? keys.containsAccountKey(account: accounts(provider).active, vendor: provider) : keys.contains(provider)
        } catch { present = nil }  // Keychain locked: decide on a later pass.
        guard let present else { return }
        if !present { pauses.markMissingKey(provider); return }
        if pauses.pausedForMissingKey(provider) { pauses.clearProvider(provider); return }
        _ = pauses.liftLegacyAuthenticationOnce(provider)
    }

    private func process(_ job: ProcessingQueue.Job) async throws {
        // P7, flow 11: the switch is read first, before the key is read or any request is built
        // (the probe's included), with no suspension until the request exists. A switch turned
        // on between `pick` and here leaves the job untouched: no key read, no `URLRequest`.
        guard !deleted, !isOnDeviceOnly() else { return }
        if job.provider == ProcessingProvider.ownModel.rawValue {
            try await processOwnModel(job)
            return
        }
        if let hostedRecaps, await hostedRecaps.owns(job) {
            guard !stopping else { return }
            _ = await hostedRecaps.submit(job, settings: settings)
            return
        }
        if let serverRecaps, try serverRecaps.owns(job) {
            guard !stopping else { return }
            let sentOrReserved = try? await serverRecaps.submit(job, settings: settings)
            if deleted || sentOrReserved != false { return }
        }
        if try queue.isKeptPrivate(job) { _ = try queue.prepare(jobID: job.id, gate: { true }); return }
        guard let provider = ProcessingProvider(rawValue: job.provider) else { return }
        if ProcessingQueue.routing(job.error).probe { try await probe(job, provider: provider); return }
        // Do not start a phone-written first recap in a background wake too short to finish it.
        // Nothing is prepared, so no attempt is opened and nothing can be paid; a pass on screen or a longer
        // wake sends it. Improve, Ask, batch and every other job are not held.
        if let sendWindow, try queue.isLiveFirstRecap(job), await sendWindow() < Self.liveRecapWindow { return }
        guard !deleted, !isOnDeviceOnly() else { return }
        // The key is read into a local here and goes only into the Authorization header. A
        // missing key pauses the provider like a 401, before any attempt or byte (flow 6).
        let key: String
        do {
            let saved = try provider.hasAccounts ? keys.readAccountKey(account: accounts(provider).active, vendor: provider) : keys.read(for: provider)
            guard let stored = saved, !stored.isEmpty else { pauses.pauseProviderForMissingKey(provider); return }
            key = stored
        } catch { return }
        guard let request = try? ProcessingWire.request(provider: provider, key: key) else { pauses.pauseProvider(provider, .authentication); return }
        // Expiration (P8): nothing more is prepared once the task is cancelled; the job stays `queued`.
        if stopping { return }
        // Read inside the transaction that marks the job `sending`: the switch, and the persisted
        // settings, so a job made under an outdated choice is never prepared.
        let settings = self.settings
        guard let prepared = try queue.prepare(jobID: job.id, gate: {
            !isOnDeviceOnly() && (job.reason == "ask" || (settings.map { ProcessingQueue.matches(job, $0()) } ?? true))
        }) else { return }
        preparedLiveSends += 1
        defer { preparedLiveSends -= 1 }
        try hook(.prepared(job.id))
        let file: URL
        do { file = try queue.writeUpload(prepared) }
        catch {
            // Nothing left the phone: close the attempt and requeue now, not at the next launch.
            _ = try queue.receive(prepared, .notSent, pauses: pauses)
            return
        }
        try hook(.fileWritten(job.id))
        // CTXI2: a body that names photos gets their JPEGs now, in memory only: the stored body and the upload
        // file keep identifiers. Read before the checks below, so nothing suspends between them and the send.
        let photos = !PhotoAttachments.identifiers(in: prepared.body).isEmpty
        let body: Data
        if photos {
            body = try await queue.providerBody(for: prepared)
        } else {
            body = prepared.body
        }
        guard !(photos && stopping), !isOnDeviceOnly(), try !queue.isKeptPrivate(job), try queue.calendarPermits(prepared.body) else {
            _ = try queue.receive(prepared, .cancelledBeforeSend, pauses: pauses)
            return
        }
        // P10: a forget that committed after `prepare` set `desired = 0`; start no upload at all.
        // No suspension from here to `inFlight`, so `cancelPurged` covers every later commit.
        guard !deleted, try queue.job(id: job.id)?.desired == true else {
            _ = try queue.receive(prepared, .cancelledBeforeSend, pauses: pauses)
            return
        }
        let http = self.http
        let keys = self.keys, accounts = self.accounts(provider)
        let task = Task { [admission] in
            guard !admission.isClosed else { throw CancellationError() }
            if provider.hasAccounts {
                return try await accounts.send(body: body, keys: keys) { wire in
                    try Task.checkCancellation()
                    guard !admission.isClosed, try !self.queue.isKeptPrivate(job) else { throw CancellationError() }
                    return try await http.get(wire)
                }
            }
            if photos {
                // The photos' bytes go from memory, never from a file.
                var wire = request; wire.httpBody = body
                return try await http.get(wire)
            }
            return try await http.upload(request, fromFile: file)
        }
        inFlight[job.id] = task
        let outcome: ProcessingQueue.Outcome
        do {
            // BLZ7: the background task's expiration cancels the call in flight (see `run()`).
            let (data, response) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            let headers = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
            outcome = .response(status: response.statusCode, data: data, headers: headers)
        } catch {
            let classified = Self.classify(error, cancelled: task.isCancelled)
            if classified == .cancelled && isOnDeviceOnly() { outcome = .cancelledByPrivacySwitch }
            else if classified == .cancelled || classified == .lost, let isActive, !(await isActive()) { outcome = .interrupted }
            else { outcome = classified }
        }
        inFlight[job.id] = nil
        try hook(.responded(job.id))
        let receipt = try queue.receive(prepared, outcome, pauses: pauses)
        try hook(.received(job.id))
        if !deleted, receipt == .probe, let probing = try queue.job(id: job.id) { try await probe(probing, provider: provider) }
    }

    private func processOwnModel(_ job: ProcessingQueue.Job) async throws {
        // A phone-sized background wake isn't long enough for an on-demand local model.
        // Do not even probe the address unless the app can finish or the user opens it.
        if let isActive, !(await isActive()) { return }
        guard !stopping, !isOnDeviceOnly(), ownModel.id.map(OwnModelSelection.modelID) == job.model else { return }
        if try queue.isKeptPrivate(job) {
            _ = try queue.prepare(jobID: job.id, gate: { true })
            return
        }
        guard let profile = try? ownModel.profile(), OwnModelSelection.modelID(profile.id) == job.model else {
            try queue.failUnconfiguredOwnModel(job)
            return
        }
        let queue = self.queue, ownModel = self.ownModel, client = self.ownModelClient, isOnDeviceOnly = self.isOnDeviceOnly
        let task = Task { [admission] in
            let client = client.gated {
                guard !admission.isClosed, !isOnDeviceOnly(), ownModel.id == profile.id,
                      try !queue.isKeptPrivate(job) else { return false }
                return try queue.job(id: job.id)?.desired == true
            }
            guard !Task.isCancelled, !admission.isClosed, !isOnDeviceOnly(), ownModel.id == profile.id else { return }
            let model: OwnModelDescription
            do {
                model = try await client.metadata(profile.model, endpoint: profile.endpoint, key: profile.key, allowWarmup: true)
            } catch OwnModelError.unreachable {
                try queue.deferOwnModel(job)
                return
            } catch let error as OwnModelError {
                switch error {
                case .localNetworkDenied, .secureConnection, .publicHTTP:
                    try queue.failUnconfiguredOwnModel(job, code: OwnModelRecapRetry.connection)
                default: try queue.failUnconfiguredOwnModel(job)
                }
                return
            }
            guard !Task.isCancelled, !admission.isClosed, !isOnDeviceOnly(), ownModel.id == profile.id else { return }
            guard let prepared = try queue.prepare(jobID: job.id, ownContext: model.context, gate: {
                !isOnDeviceOnly() && !admission.isClosed && ownModel.id == profile.id
            }) else { return }
            guard !Task.isCancelled, !admission.isClosed, !isOnDeviceOnly(), ownModel.id == profile.id,
                  try !queue.isKeptPrivate(job), try queue.calendarPermits(prepared.body),
                  try queue.job(id: job.id)?.desired == true else {
                _ = try queue.receiveOwnModel(prepared, .failure(.unreachable), cancelled: true)
                return
            }
            let result: Result<Data, OwnModelError>
            do {
                let wire = try JSONDecoder().decode(OwnModelRecapWire.self, from: prepared.body)
                let active = OwnModelProfile(id: profile.id, endpoint: profile.endpoint, model: model, key: profile.key)
                result = .success(try await wire.result(prepared.kind, client: client, profile: active, cap: prepared.outputCap))
            } catch let error as OwnModelError {
                result = .failure(error)
            } catch {
                result = .failure(.invalidReply)
            }
            _ = try queue.receiveOwnModel(prepared, result, cancelled: Task.isCancelled || isOnDeviceOnly() || ownModel.id != profile.id)
        }
        ownModelCalls[job.id] = task
        defer { ownModelCalls[job.id] = nil }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch is CancellationError {
            return
        }
    }

    func ownModelSelectionChanged() async {
        for task in ownModelCalls.values { task.cancel() }
        if !isOnDeviceOnly() { try? await run() }
    }

    func ownModelForegrounded() async {
        guard ownModel.id != nil, !isOnDeviceOnly(), !deleted else { return }
        try? queue.wakeOwnModel()
        try? await run()
    }

    /// After two routing-miss retries (R78): read the model's endpoint list, never resend. A
    /// pause is saved before the job is settled; any other result re-probes later.
    private func probe(_ job: ProcessingQueue.Job, provider: ProcessingProvider) async throws {
        guard provider == .openrouter, !isOnDeviceOnly() else { return }
        guard let key = (try? keys.read(for: provider)) ?? nil, let request = try? OpenRouterRoutingPolicy.endpointRequest(model: job.model, key: key) else {
            try queue.probeSettled(jobID: job.id, paused: false)
            return
        }
        var status: Int?, data = Data()
        // P7 fix 1: registered so the switch cancels it. A probe cancelled by the switch settles
        // nothing and is not re-sent: the job stays `queued` as it was and probes again later.
        let http = self.http
        let task = Task { [admission] in
            guard !admission.isClosed else { throw CancellationError() }
            return try await http.get(request)
        }
        probing[job.id] = task
        do { let (body, response) = try await task.value; status = response.statusCode; data = body }
        catch { status = nil }
        probing[job.id] = nil
        if task.isCancelled { return }
        switch OpenRouterRoutingPolicy.pauseReason(status: status, data: data) {
        case .pause(let reason):
            pauses.pauseModel(provider, model: job.model, reason)
            try queue.probeSettled(jobID: job.id, paused: true)
        case .reprobeLater:
            try queue.probeSettled(jobID: job.id, paused: false)
        }
    }

    static func classify(_ error: Error, cancelled: Bool) -> ProcessingQueue.Outcome {
        if cancelled || error is CancellationError { return .cancelled }
        guard let url = error as? URLError else { return .lost }
        switch url.code {
        case .cancelled: return .cancelled
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff,
             .dataNotAllowed, .callIsActive: return .offline
        default: return .lost
        }
    }
}

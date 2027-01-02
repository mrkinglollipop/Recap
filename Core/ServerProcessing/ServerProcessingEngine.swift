import Foundation
import GRDB
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// "Can't be reached" for one account (contract 2.2), kept on this iPhone.
/// - `unreachableSince`: the first failed processing request after a success; any answer clears it.
/// - `uploadUnavailableSince`: the first failed upload request (begin, chunk or complete); only a stored chunk clears it,
///   so a server that answers polls but refuses uploads (507) still sends audio back to the phone after 15 minutes.
final class ServerReachability {
    enum Kind { case request, uploadRequest, chunk, untracked }
    static let takeBackAfter: Int64 = 15 * 60_000
    private let defaults: UserDefaults
    private let account: String
    init(defaults: UserDefaults, account: String) { self.defaults = defaults; self.account = account }
    private var requestKey: String { "serverProcessing.unreachableSince." + account }
    private var uploadKey: String { "serverProcessing.uploadUnavailableSince." + account }
    var unreachableSince: Int64? { (defaults.object(forKey: requestKey) as? NSNumber)?.int64Value }
    var uploadUnavailableSince: Int64? { (defaults.object(forKey: uploadKey) as? NSNumber)?.int64Value }
    func requestsDown(now: Int64) -> Bool { unreachableSince.map { now - $0 >= Self.takeBackAfter } ?? false }
    func uploadsDown(now: Int64) -> Bool { uploadUnavailableSince.map { now - $0 >= Self.takeBackAfter } ?? false }

    func observe<T>(_ kind: Kind, now: () -> Int64, _ body: () async throws -> T) async throws -> T {
        do {
            let value = try await body()
            if kind != .untracked { defaults.removeObject(forKey: requestKey) }
            if kind == .chunk { defaults.removeObject(forKey: uploadKey) }
            return value
        } catch ServerProcessingError.unreachable {
            if kind != .untracked, unreachableSince == nil { defaults.set(NSNumber(value: now()), forKey: requestKey) }
            if kind == .uploadRequest || kind == .chunk, uploadUnavailableSince == nil { defaults.set(NSNumber(value: now()), forKey: uploadKey) }
            throw ServerProcessingError.unreachable
        } catch let error as ServerProcessingError {
            // An answer (any other 4xx, or a body this app cannot read) is not unreachability.
            if kind != .untracked { defaults.removeObject(forKey: requestKey) }
            throw error
        }
    }
}

/// The phone's "Recap server" engine (cloud stage 1, track 1.6): claims new segments for the server, uploads them,
/// follows their jobs, applies results and takes segments back by the rules of contract 2.2. In This iPhone only it
/// makes no server call unless something of this library is already on the server (a release or a forget is owed).
final class ServerProcessingEngine: @unchecked Sendable {
    /// What the transcription coordinator lends the engine (`TranscriptionCoordinator` wiring).
    struct Hooks {
        /// Claims new segments while no phone pass is drafting; false when a pass is running (it claims at its start).
        var claim: @Sendable () async -> Bool
        /// Segments came back to the phone: start a phone pass (gated like a file close).
        var returned: @Sendable () async -> Void
    }
    static let interval: TimeInterval = 60
    static let leaseGrace: Int64 = 60_000
    static let requeueEvery: Int64 = 60 * 60_000
    /// Posted when an applied server result leaves the segment's voices to the phone (not Server only): the app runs
    /// its pass and the after-close labelling (`SpeakerHold.labelAfterClose`), which a result arriving after the last
    /// phone pass would otherwise never get.
    static let voicesForPhone = Notification.Name("ServerProcessingEngine.voicesForPhone")
    let repository: TranscriptRepository
    var database: RecapDatabase { repository.database }
    let uploader: ServerSegmentUploader
    let ingest: ServerResultIngest
    let outbox: ServerForgetOutbox
    private let poller: ServerJobPoller
    private let defaults: UserDefaults
    private let session: () -> AccountSession?
    private let makeAPI: (AccountSession) -> ServerProcessingAPI
    private let hostedMembership: () -> HostedCloudMembership?
    private let makeHostedAPI: (HostedCloudMembership) -> ServerProcessingAPI
    private let clock: () -> Int64
    private let sleep: (TimeInterval) async throws -> Void
    /// False in tests: rounds run only when the test calls `tick()`.
    private let autoRun: Bool
    /// The priority of a round started by `kick` or `settle`: utility in the app. Tests that time a woken round on a
    /// loaded Xcode Cloud clone pass `.userInitiated` (pass 20261217: a phone-pass test whose rounds take under a second ran 21 s against a 5 s wait).
    private let roundPriority: TaskPriority
    /// Track 1.5's voiceprint sync, updated at the start of every round with the setting and the stored server epoch
    /// (`ServerVoiceprintLink.updater`). nil in tests and until the app's engine sets it.
    private let voiceprints: (@MainActor (ServerProcessingMode, String?) -> Void)?
    private let voiceprintsOnServer: () -> Bool

    private let lock = NSLock()
    private var ticking = false
    private var again = false
    private var stopped = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var timer: Task<Void, Never>?
    private var hooks: Hooks?
    /// The coordinator refused a round's claim because a phone pass was running (`phonePassEnded`).
    private var claimRefused = false
    private var api: (token: String, api: ServerProcessingAPI)?
    private var capabilitiesAt: Int64?
    /// The mode last mirrored to the server (`mirrorMode`), with the token it went with.
    private var mirrored: (token: String, mode: ServerProcessingMode)?
    private var appOpened = true
    /// Once per app open, the engine's local bookkeeping is tidied (`tidy`); no server call.
    private var tidyDue = true
    /// One forget send at a time (`inForgetTurn`): whether one runs, and the sends waiting their turn, in order.
    private var forgetSending = false
    private var forgetTurns: [CheckedContinuation<Void, Never>] = []
    /// `forgetQueued` started a send that has not read the outbox yet: a removal queued before that read rides with it.
    private var forgetStarted = false
    private var observers: [NSObjectProtocol] = []
    /// The engine's own serial queue for a closed capture file (`observeApp`), off the posting thread.
    private let fileCloseWork = DispatchQueue(label: "recap.server-processing.file-close", qos: .utility)

    init(repository: TranscriptRepository, defaults: UserDefaults = .standard,
         session: @escaping () -> AccountSession? = { try? AccountSessionStore().read() },
         makeAPI: @escaping (AccountSession) -> ServerProcessingAPI = { ServerProcessingClient(token: $0.token) },
         clock: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }, autoRun: Bool = true,
         voiceprints: (@MainActor (ServerProcessingMode, String?) -> Void)? = nil,
         voiceprintsOnServer: (() -> Bool)? = nil, roundPriority: TaskPriority = .utility,
         hostedMembership: @escaping () -> HostedCloudMembership? = { nil },
         makeHostedAPI: @escaping (HostedCloudMembership) -> ServerProcessingAPI = {
             ServerProcessingClient(baseURL: $0.origin, token: $0.session.token, hosted: true)
         }) {
        self.repository = repository; self.defaults = defaults; self.session = session; self.makeAPI = makeAPI
        self.hostedMembership = hostedMembership; self.makeHostedAPI = makeHostedAPI
        self.clock = clock; self.sleep = sleep; self.autoRun = autoRun; self.voiceprints = voiceprints
        self.roundPriority = roundPriority
        self.voiceprintsOnServer = voiceprintsOnServer ?? {
            guard let account = session() else { return false }
            return VoiceprintSync.hasServerCopy(defaults: defaults, account: account.accountID)
        }
        uploader = ServerSegmentUploader(repository: repository)
        ingest = ServerResultIngest(repository: repository)
        outbox = ServerForgetOutbox(database: repository.database)
        poller = ServerJobPoller(database: repository.database, defaults: defaults)
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) }; timer?.cancel() }

    // MARK: The app's engine

    private static let registry = NSLock()
    private static weak var shared: ServerProcessingEngine?
    static var current: ServerProcessingEngine? { registry.lock(); defer { registry.unlock() }; return shared }
    /// Tests only: makes a test's engine the app's engine, so the code that wakes `current` wakes it; nil clears it.
    static func setCurrentForTesting(_ engine: ServerProcessingEngine?) { registry.lock(); shared = engine; registry.unlock() }

    /// The app's engine for the coordinator's repository; nil in tests and in a build without the Recap server.
    static func live(repository: TranscriptRepository) -> ServerProcessingEngine? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, AccountConfiguration.enabled else { return nil }
        let session: () -> AccountSession? = { try? AccountConfiguration.savedSession() }
        let engine = ServerProcessingEngine(repository: repository, session: session,
                                            voiceprints: ServerVoiceprintLink.updater(database: repository.database, session: session),
                                            hostedMembership: {
            guard let configuration = HostedCloudConfiguration(),
                  let member = try? HostedCloudMembershipStore().read(), member.origin == configuration.origin else { return nil }
            return member
        })
        // Chunks go as background upload tasks, so iOS keeps sending them while Recap is suspended.
        engine.uploader.chunks = ServerBackgroundChunks.live(root: repository.root, database: repository.database, account: session,
                                                             mode: { [weak engine] in (try? engine?.configuredMode()) ?? .iphone },
                                                             onAnswer: { [weak engine] in engine?.kick() })
        registry.lock(); shared = engine; registry.unlock()
        engine.observeApp()
        return engine
    }

    /// The silent-push wake (contract decision 9): one processing round, bounded so the wake's time is not overrun.
    static func wake(timeout: TimeInterval = 20) async {
        guard let engine = current else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await engine.settle() }
            group.addTask { _ = try? await Task.sleep(for: .seconds(timeout)) }
            await group.next()
            group.cancelAll()
        }
    }

    func observeApp() {
        let root = repository.root.path + "/"
        observers.append(NotificationCenter.default.addObserver(forName: CaptureStore.didCloseFile, object: nil, queue: nil) { [weak self] note in
            guard let self, let url = note.object as? URL else { return }
            // The post comes from the capture store (its queue, or the main thread inside `append` during a rotation):
            // recording never waits on the keychain, database reads and registration write below.
            self.fileCloseWork.async { [weak self] in
                guard let self else { return }
                let path = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard path.hasPrefix(root), !path.hasPrefix(root + "audio/external/") else { return }
                // A closed file goes up without waiting for a phone pass (which may not run off screen). Registration
                // is the same idempotent step every pass takes; in This iPhone only nothing changes.
                if self.hostedMembership()?.active == true || (try? self.configuredMode()) ?? .iphone != .iphone {
                    try? self.repository.register(url: url)
                }
                self.kick()
            }
        })
        #if canImport(UIKit)
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.appBecameActive()
        })
        #endif
        observers.append(NotificationCenter.default.addObserver(forName: ProcessingForget.didCommit, object: nil, queue: nil) { [weak self] _ in
            self?.forgetQueued()
        })
        kick()
    }

    /// The app came to the front: the next round may ask for jobs waiting on a retry (Server only).
    func appBecameActive() {
        lock.withLock { appOpened = true; tidyDue = true }
        kick()
    }
    func connect(_ hooks: Hooks) { lock.lock(); self.hooks = hooks; lock.unlock() }
    func stop() {
        lock.lock(); stopped = true; let timer = timer; self.timer = nil; lock.unlock()
        timer?.cancel()
    }

    // MARK: Claiming (called by the coordinator, synchronously, while it is not drafting)

    /// The owner's stored choice (nil: never chose).
    func ownerChoice() throws -> ServerProcessingMode? {
        ServerProcessingMode.choice(try database.queue.read { try AccountSettings.object($0, forKey: ServerProcessingMode.settingKey) as? String })
    }
    /// Privacy › On-Device Only: with it on, an owner who never chose stays on This iPhone only (`ServerProcessingMode.resolved`).
    func onDeviceOnly() throws -> Bool { try database.queue.read { try ServerProcessingMode.onDeviceOnly($0) } }

    func claimBeforePhonePass() throws {
        if hostedMembership()?.active == true {
            // A database error does not give the paid draft route permission to take hosted work.
            try claimNow()
        } else {
            try? claimNow()
        }
    }
    /// The mode in force: This iPhone only with On-Device Only on, else the owner's choice, else the default for this
    /// account's server (`ServerProcessingMode.resolved`).
    func configuredMode() throws -> ServerProcessingMode {
        let (stored, onDeviceOnly) = try database.queue.read { db -> (String?, Bool) in
            let stored = try AccountSettings.object(db, forKey: ServerProcessingMode.settingKey) as? String
            let onDeviceOnly = try ServerProcessingMode.onDeviceOnly(db)
            return (stored, onDeviceOnly)
        }
        return Self.resolveMode(stored, onDeviceOnly: onDeviceOnly, account: session(), defaults: defaults)
    }

    /// The mode in force, read inside a database transaction with the app's session: the phone passes' conditions
    /// (`ServerProcessingSchema.diarizationCondition`, `SpeakerHold`) follow the default as the engine does.
    static func modeInForce(_ db: Database, defaults: UserDefaults = .standard,
                            session: () -> AccountSession? = { try? AccountConfiguration.savedSession() }) throws -> ServerProcessingMode {
        let stored = try AccountSettings.object(db, forKey: ServerProcessingMode.settingKey) as? String
        return resolveMode(stored, onDeviceOnly: try ServerProcessingMode.onDeviceOnly(db), account: session(), defaults: defaults)
    }

    private static func resolveMode(_ stored: String?, onDeviceOnly: Bool, account: AccountSession?,
                                    defaults: UserDefaults) -> ServerProcessingMode {
        // Hosted recap enrollment does not opt anyone into the legacy recording upload pipeline.
        guard account?.issuingOrigin == nil else { return .iphone }
        let ready = account.map { serverReady(defaults: defaults, account: $0.accountID) } ?? false
        return ServerProcessingMode.resolved(stored, serverReady: ready, onDeviceOnly: onDeviceOnly)
    }

    /// This iPhone's last answer from the account's server: it processes for this app (contract 9). Kept per device.
    static func availableKey(_ account: String) -> String { "serverProcessing.available." + account }
    /// Set once, per device and account, the first time the server said it processes for this app while its worker was
    /// not `down` (contract 2.5 status). Kept per device, outside the account database, so a Restore asks again.
    static func readyKey(_ account: String) -> String { "serverProcessing.ready." + account }
    /// Whether Server only is the default for an owner who has not chosen (`ServerProcessingMode.resolved`).
    /// `capabilities.processing` alone is not enough: the server can have a key without a running worker. Once the server
    /// reports availability, the default stays Server only; if the server is later down, busy or not processing, recordings
    /// wait for it.
    static func serverReady(defaults: UserDefaults = .standard, account: String) -> Bool {
        defaults.bool(forKey: Self.readyKey(account))
    }
    /// Server only keeps work it can never hand to the phone here: a recording the server finished without a usable
    /// result (a failed job, a second rejected result) or one this iPhone cannot upload. It stays server-owned, so no
    /// phone pass touches it, until the owner picks another mode (`fallbackTakeBack`, `takeBack`).
    static let heldPrefix = "held:"
    /// Never NULL (a NULL `last_error` would make `NOT (…)` NULL and drop the row from a query that negates it).
    static let heldCondition = "sp.state='queued' AND COALESCE(sp.last_error,'') LIKE 'held:%'"
    /// What Settings and Home show about the Recap server for this account (contract 7.3, PR 406).
    static func presence(database: RecapDatabase, account: String?, defaults: UserDefaults = .standard,
                         now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) -> ServerProcessingPresence {
        let read = try? database.queue.read { db -> (String?, Int, Int, Bool) in
            let stored = try AccountSettings.object(db, forKey: ServerProcessingMode.settingKey) as? String
            let open = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM server_processing sp WHERE sp.hosted_origin IS NULL AND sp.state IN (\(ServerProcessingSchema.serverOwnedStates))") ?? 0
            let held = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM server_processing sp WHERE sp.hosted_origin IS NULL AND (\(heldCondition))") ?? 0
            let onDeviceOnly = try ServerProcessingMode.onDeviceOnly(db)
            return (stored, open, held, onDeviceOnly)
        }
        let stored = read?.0, open = (read?.1 ?? 0) - (read?.2 ?? 0), held = read?.2 ?? 0
        let choice = ServerProcessingMode.choice(stored)
        guard let account else {
            return ServerProcessingPresence(choice: choice, mode: .iphone, available: nil, state: .iphone, waiting: 0, held: 0)
        }
        let ready = serverReady(defaults: defaults, account: account)
        // An unreadable database counts On-Device Only as on, like `AccountSettings.bool`: never a cloud send by accident.
        let mode = ServerProcessingMode.resolved(stored, serverReady: ready, onDeviceOnly: read?.3 ?? true)
        let available = defaults.object(forKey: Self.availableKey(account)) == nil ? nil : defaults.bool(forKey: Self.availableKey(account))
        let reach = ServerReachability(defaults: defaults, account: account)
        let unreachable = reach.unreachableSince != nil || reach.uploadUnavailableSince != nil
        let state: ServerProcessingPresence.State
        switch mode {
        case .iphone: state = .iphone
        case .serverOnly where !ready && available != true: state = .unavailable
        case .serverOnly: state = unreachable || available == false ? .waiting : .server
        case .serverFallback where available == false: state = .unavailable
        case .serverFallback: state = reach.requestsDown(now: now) || reach.uploadsDown(now: now) ? .fallingBack : .server
        }
        return ServerProcessingPresence(choice: choice, mode: mode, available: available, state: state, waiting: max(0, open), held: held)
    }
    /// Server only never hands work to this iPhone once the server has been ready here: neither for a server that cannot
    /// be reached, nor for one that answers it does not process now (contract 9's This iPhone only applies before that).
    private func waitsForServer(_ mode: ServerProcessingMode, account: AccountSession) -> Bool {
        mode == .serverOnly && Self.serverReady(defaults: defaults, account: account.accountID)
    }

    /// New segments become server-owned only in a server mode, with a session, on a server whose last answer said it
    /// does processing for this iPhone, and (fallback) not while the server has been unreachable for 15 minutes:
    /// segments that close then go straight to the phone.
    ///
    /// Uploads down while the server still answers: only a stored chunk ends that outage, and with every upload back on
    /// the phone none would ever be tried again. So once per backoff step (30 s doubling to 5 minutes) one claim is a
    /// probe: its segments wait for the server, the next round tries them, and its first failed request (the small
    /// begin) ends that round's uploads, after which they go straight back to the phone (`fallbackTakeBack`).
    ///
    /// Server only, once the server has been ready here, claims whatever the server last answered: its segments wait.
    func claimNow() throws {
        if let membership = hostedMembership(), membership.active {
            try database.queue.write { try HostedAudioStorage.claim($0, membership: membership, now: clock()) }
            return
        }
        let mode = try configuredMode()
        guard mode.usesServer, let account = session(),
              defaults.bool(forKey: Self.availableKey(account.accountID)) || waitsForServer(mode, account: account) else { return }
        let now = clock(), reach = ServerReachability(defaults: defaults, account: account.accountID)
        let fallback = mode == .serverFallback
        let requestsDown = fallback && reach.requestsDown(now: now), uploadsDown = fallback && reach.uploadsDown(now: now)
        if !uploadsDown { forgetUploadProbes(account.accountID) }
        let waiting = !requestsDown && (!uploadsDown || takeUploadProbe(account.accountID, now: now))
        try database.queue.write { try ServerSegmentUploader.claim($0, waiting: waiting, now: now) }
    }
    private func probeAtKey(_ account: String) -> String { "serverProcessing.uploadProbeAt." + account }
    private func probeCountKey(_ account: String) -> String { "serverProcessing.uploadProbes." + account }
    /// True (and recorded) when the next upload probe is due.
    private func takeUploadProbe(_ account: String, now: Int64) -> Bool {
        let count = defaults.integer(forKey: probeCountKey(account))
        if let at = (defaults.object(forKey: probeAtKey(account)) as? NSNumber)?.int64Value, now - at < Self.backoff(count) { return false }
        defaults.set(NSNumber(value: now), forKey: probeAtKey(account)); defaults.set(count + 1, forKey: probeCountKey(account))
        return true
    }
    private func forgetUploadProbes(_ account: String) {
        defaults.removeObject(forKey: probeAtKey(account)); defaults.removeObject(forKey: probeCountKey(account))
    }

    // MARK: Running

    /// Starts a round now, or right after the one running.
    func kick() {
        lock.lock()
        guard !stopped, autoRun else { lock.unlock(); return }
        if ticking { again = true; lock.unlock(); return }
        ticking = true; again = false
        lock.unlock()
        Task.detached(priority: roundPriority) { [self] in await self.loop() }
    }
    /// An owner's removal queued a forget (a recording, a voice, a person, a Forget). The outbox goes now, on its own
    /// task at the owner's priority, without waiting for a round already running: that round's uploads, polls and
    /// take-backs, and the phone pass it hands work to, can take minutes while recording (and in Xcode Cloud passes
    /// 20261200 and 20261201 a woken utility round had not sent the forget after 5 s). Only the send runs at
    /// user-initiated priority; the round this also starts (for retries: a send that fails is tried again by the rounds,
    /// `unsent`) stays at utility, so work it hands back to the phone is not transcribed at the owner's priority. Sends
    /// never overlap (`inForgetTurn`); several removals before the send reads the outbox share it.
    func forgetQueued() {
        let start = lock.withLock { () -> Bool in
            guard !stopped, autoRun, !forgetStarted else { return false }
            forgetStarted = true
            return true
        }
        if start { Task.detached(priority: .userInitiated) { [self] in await self.sendQueuedForgets() } }
        kick()
    }
    /// `forgetQueued`'s send: the outbox, when it is owed to the server now (the round's rule, contract 6.2 step 2).
    private func sendQueuedForgets() async {
        await inForgetTurn {
            // From here a new removal starts another send: this one may already have read the outbox.
            self.lock.withLock { self.forgetStarted = false }
            guard let account = self.session(), account.issuingOrigin == nil, let mode = try? self.configuredMode(),
                  (try? self.outbox.hasUnconfirmed()) == true,
                  mode.usesServer || (try? self.hasServerCopy()) == true || self.voiceprintsOnServer() else { return }
            let reach = ServerReachability(defaults: self.defaults, account: account.accountID)
            _ = try? await self.outbox.send(api: self.client(for: account), reachability: reach, now: self.clock)
        }
    }
    /// Runs `body` when no other forget send runs, in the order asked, each on its caller's task at its caller's priority:
    /// the round's send and `forgetQueued`'s never overlap on the outbox's rows, and a round waits for a send already
    /// running before its own, so its uploads still follow every forget queued before them.
    private func inForgetTurn(_ body: () async -> Void) async {
        await withCheckedContinuation { (turn: CheckedContinuation<Void, Never>) in
            lock.lock()
            if forgetSending { forgetTurns.append(turn); lock.unlock(); return }
            forgetSending = true
            lock.unlock()
            turn.resume()
        }
        await body()
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if forgetTurns.isEmpty { forgetSending = false; return nil }
            return forgetTurns.removeFirst()
        }
        next?.resume()
    }
    /// The end of a phone transcription pass. A phone-owned segment (no job) it sealed now owes its keep-only copy
    /// (`promoteKeepOnly`), and once recording stops nothing else would start a round for it, so one starts now. Only
    /// in a server mode, and only when such a segment is waiting.
    func phonePassEnded() {
        guard hostedMembership()?.active == true || (try? configuredMode().usesServer) == true else { return }
        // A file that closed while this pass ran was not claimed (the pass held the claim): claim and upload it now,
        // without waiting for the next file close or for the pass's own gate (`mayRun`).
        if lock.withLock({ () -> Bool in let refused = claimRefused; claimRefused = false; return refused }) { kick(); return }
        guard hostedMembership()?.active != true else { return }
        let due = (try? database.queue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM server_processing sp JOIN transcription_progress p ON p.segment_id=sp.segment_id
                               WHERE sp.hosted_origin IS NULL AND sp.state='phone' AND sp.job_id IS NULL AND p.sealed=1)
                """) ?? false
        }) ?? false
        if due { kick() }
    }
    /// Runs a round (or joins the one running) and returns when no round is running. The round always runs detached and
    /// the caller only waits for it, so a cancelled caller (the silent-push wake's time limit) returns at once and the
    /// round finishes on its own.
    func settle() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                guard !Task.isCancelled, ticking || !stopped else { lock.unlock(); continuation.resume(); return }
                waiters[id] = continuation
                let start = !ticking
                if start { ticking = true; again = false }
                lock.unlock()
                if start { Task.detached(priority: roundPriority) { [self] in await self.loop() } }
            }
        } onCancel: {
            let waiter = self.lock.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }
    private func loop() async {
        var busy = false
        while true {
            busy = await tick()
            let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>]? in
                if again && !stopped { again = false; return nil }
                ticking = false
                let resumed = Array(waiters.values); waiters = [:]
                return resumed
            }
            guard let resumed else { continue }
            for waiter in resumed { waiter.resume() }
            break
        }
        schedule(busy)
    }
    /// While anything waits on the server, one round a minute (contract 2.2: at least one request a minute).
    private func schedule(_ busy: Bool) {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel(); timer = nil
        guard busy, !stopped else { return }
        let sleep = sleep
        timer = Task { [weak self] in
            do { try await sleep(Self.interval) } catch { return }
            self?.kick()
        }
    }

    private struct OpenRow { let segment: Int64; let state: ServerProcessingState; let job: String?; let lease: Int64?; let error: String? }
    private func rows(_ sql: String, _ arguments: StatementArguments = [],
                      hosted: HostedAudioStorage.Destination? = nil) throws -> [OpenRow] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT sp.segment_id,sp.state,sp.job_id,sp.lease_expires_at,sp.last_error FROM server_processing sp JOIN segment s ON s.id=sp.segment_id WHERE sp.hosted_origin IS ? AND sp.hosted_account IS ? AND (\(sql)) ORDER BY s.start_time,s.id",
                             arguments: [hosted?.origin, hosted?.account] + arguments)
                .compactMap { row in
                    ServerProcessingState(rawValue: row["state"]).map {
                        OpenRow(segment: row["segment_id"], state: $0, job: row["job_id"], lease: row["lease_expires_at"], error: row["last_error"])
                    }
                }
        }
    }
    // Synchronous on purpose: from an async context GRDB's async overloads would be chosen.
    private func hasServerCopy() throws -> Bool {
        try database.queue.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM server_processing WHERE hosted_origin IS NULL AND (upload_id IS NOT NULL OR job_id IS NOT NULL))") ?? false }
    }
    private func enqueueExistingServerCopyForgets() throws {
        _ = try database.queue.write { try ServerForgetOutbox.enqueueUnownedKeepOnlyRecordings($0, requireServerCopy: true) }
    }
    private func storedUploadID(_ segment: Int64) throws -> String {
        try database.queue.read { try String.fetchOne($0, sql: "SELECT upload_id FROM server_processing WHERE segment_id=?", arguments: [segment]) }
            ?? UUID().uuidString.lowercased()
    }
    private func serverEpoch() throws -> String? {
        try database.queue.read { try String.fetchOne($0, sql: "SELECT server_epoch FROM profile WHERE id=1") }
    }
    private func cellularAllowed() throws -> Bool {
        try database.queue.read { try Bool.fetchOne($0, sql: "SELECT upload_on_cellular FROM profile WHERE id=1") } ?? true
    }
    /// A phone recording sealed now owes a keep-only copy. If an earlier Forget touched it while it was
    /// still unsealed and nothing wanted remains, catch up its whole-recording tombstone before upload.
    private func promoteKeepOnly() throws -> [(segment: Int64, forgetID: String, inserted: Bool)] {
        try database.queue.write { db in
            try db.execute(sql: """
                UPDATE server_processing SET state='keep_only',upload_id=NULL,sha256=NULL,updated_at=? WHERE hosted_origin IS NULL AND state='phone' AND job_id IS NULL
                  AND EXISTS(SELECT 1 FROM transcription_progress p WHERE p.segment_id=server_processing.segment_id AND p.sealed=1)
                """, arguments: [clock()])
            return try ServerForgetOutbox.enqueueUnownedKeepOnlyRecordings(db)
        }
    }
    private func set(_ segment: Int64, _ assignments: String, _ arguments: StatementArguments = []) throws {
        try database.queue.write { db in
            try db.execute(sql: "UPDATE server_processing SET \(assignments),updated_at=? WHERE segment_id=?", arguments: arguments + [clock(), segment])
        }
    }

    /// One round. True while the engine has more to do on a later round.
    @discardableResult
    func tick() async -> Bool {
        // Chunks with iOS that may no longer go (a take-back, This iPhone only, a forget, a new sign-in) stop first.
        await uploader.chunks.reconcile()
        do { return try await round() }
        catch {
            BackgroundRetryDiagnostics.record("server_transcription_round", error)
            return true
        }
    }

    private func round() async throws -> Bool {
        HeatActivity.mark("server_round", started: true) // Wall time of one upload/poll round (cloud-only audit).
        defer { HeatActivity.mark("server_round", started: false) }
        tidy()
        let hostedBusy = try await hostedRound()
        guard session()?.issuingOrigin == nil, hostedMembership()?.active != true else { return hostedBusy }
        // An owner who never chose: the default follows whether this account's server has been ready here
        // (`serverReady`), so until it has, ask it first. Until it says yes, nothing changes: This iPhone only.
        // With On-Device Only on the default stays This iPhone only whatever the server says, so it is not asked.
        if try ownerChoice() == nil, try !onDeviceOnly(), let account = session(),
           !Self.serverReady(defaults: defaults, account: account.accountID) {
            let reach = ServerReachability(defaults: defaults, account: account.accountID)
            _ = try? await serverProcesses(client(for: account), account: account, reach: reach, askWorker: true)
        }
        let mode = try configuredMode()
        // Outside Server only the phone's own pass labels the voices the server's result left waiting (no network).
        if mode != .serverOnly { try handWaitingVoicesToPhone() }
        // Voiceprints follow the setting: watched and sent in a server mode, left alone in This iPhone only.
        if let voiceprints {
            let epoch = try serverEpoch()
            await voiceprints(mode, epoch)
        }
        let open = try rows("sp.state IN (\(ServerProcessingSchema.serverOwnedStates))")
        let owed = try rows("sp.state='phone' AND sp.job_id IS NOT NULL")
        let serverCopy = try hasServerCopy()
        // The keep-only path runs this check in server modes. This iPhone only
        // still owes deletes for known server copies, but never queues an upload.
        if !mode.usesServer, serverCopy {
            try enqueueExistingServerCopyForgets()
        }
        let onServer = serverCopy || voiceprintsOnServer()
        let forgets = try outbox.hasUnconfirmed() && (mode.usesServer || onServer)
        // This iPhone only, nothing on the server: no call at all (contract 7.2).
        if !mode.usesServer, open.isEmpty, owed.isEmpty, !forgets { return hostedBusy }
        guard let account = session() else {
            // No account: what the server owned comes back now; a release is sent once an account is back.
            if !open.isEmpty { try takeBackLocally(open, reason: "unreachable"); await hooksReturned() }
            return hostedBusy
        }
        let api = client(for: account), reach = ServerReachability(defaults: defaults, account: account.accountID)
        // Forgets first (contract 6): a removal the owner made never waits behind this round's other calls, an upload
        // above all. One batch a round, after any `forgetQueued` send already running; what is left goes next round,
        // which `unsent` keeps coming. The server applies a forget to a copy that arrives after it (its tombstones).
        if forgets { await inForgetTurn { _ = try? await self.outbox.send(api: api, reachability: reach, now: self.clock) } }
        // The server learns the mode before any upload: Server only's failures wait there (`retry_wait`) only if it knows.
        await mirrorMode(mode, api: api, token: account.token, reach: reach)
        var effective = mode
        if mode.usesServer {
            let processes = try await serverProcesses(api, account: account, reach: reach, askWorker: !Self.serverReady(defaults: defaults, account: account.accountID))
            if !processes && !waitsForServer(mode, account: account) { effective = .iphone }
        }
        var returned = false, voicesLeft = false
        // Each step stands alone: a server that cannot be reached for one still lets the take-back rules run.
        if effective.usesServer {
            if let hooks = currentHooks() {
                let claimed = await hooks.claim()
                if !claimed { lock.withLock { claimRefused = true } }
            }
            if await step({ try await self.uploadWaiting(api, mode: effective, reach: reach) }) { returned = true }
            _ = await step {
                try await self.poller.poll(api: api, account: account.accountID, mode: effective,
                                           reachability: reach, now: self.clock, onReturned: { await self.hooksReturned() })
                return false
            }
            if await step({ try await self.applyDone(api, mode: effective, reach: reach) }) { returned = true }
            if effective == .serverFallback, await step({ try await self.fallbackTakeBack(api, reach: reach) }) { returned = true }
            if effective == .serverOnly {
                await requeueWaiting(api, reach: reach)
                voicesLeft = await step({ try await self.applyWaitingVoices(api, reach: reach) })
            }
            if await step({ try await self.applyDone(api, mode: effective, reach: reach) }) { returned = true }
            _ = await step({ try await self.uploadKeepOnly(api, reach: reach); return false })
            // AUDKEEP1: at most every 6 hours, recordings past 30 days that the server holds byte for byte leave this
            // iPhone, and bookmarked ones that left come back (`AudioKeeping`). No upload; a few small requests.
            _ = await step({
                await AudioKeeping.pass(repository: self.repository, api: api, defaults: self.defaults, now: self.clock())
                return false
            })
            // Footnote voices: people named in Footnote join People; the phone's links go back (`FootnotePeople`).
            _ = await step({
                let added = try await FootnotePeople.pass(database: self.database, api: api, defaults: self.defaults,
                                                          account: account.accountID, now: self.clock())
                if !added.isEmpty {
                    await MainActor.run { NotificationCenter.default.post(name: FootnotePeople.addedNotification, object: nil, userInfo: ["added": added]) }
                }
                return false
            })
        } else if !open.isEmpty {
            // Switched to This iPhone only (or the server cannot process): take everything back (contract 7.4).
            if await step({ try await self.takeBack(open, api: api, reason: "mode-change", reach: reach) }) { returned = true }
            if await step({ try await self.applyDone(api, mode: .iphone, reach: reach) }) { returned = true }
        }
        _ = await step({ try await self.sendOwedReleases(api, reach: reach); return false })
        if returned { await hooksReturned() }
        // A held recording (Server only) needs no round until the owner picks another mode, which wakes the engine.
        let still = try rows("(sp.state IN (\(ServerProcessingSchema.serverOwnedStates),'keep_only') AND NOT (\(Self.heldCondition))) OR (sp.state='phone' AND sp.job_id IS NOT NULL)")
        let unsent = try outbox.hasUnconfirmed() && (effective.usesServer || onServer)
        return hostedBusy || !still.isEmpty || unsent || voicesLeft
    }

    // MARK: - Invite-only first-party audio

    static let hostedAudioChanged = Notification.Name("ServerProcessingEngine.hostedAudioChanged")
    struct HostedAudioWait: Equatable {
        let reason: String
        let resetAt: Int64?
    }

    func hostedAudioWait() throws -> HostedAudioWait? {
        guard let member = hostedMembership(), member.active else { return nil }
        let scope = HostedAudioStorage.Destination(member)
        return try database.queue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT last_error,hosted_pause_reset FROM server_processing
                WHERE hosted_origin=? AND hosted_account=? AND state IN ('waiting','uploading','queued','running')
                  AND (last_error LIKE 'hosted-pause:%' OR last_error='hosted-audio-too-long')
                ORDER BY last_error='hosted-audio-too-long' DESC,updated_at DESC LIMIT 1
                """, arguments: [scope.origin, scope.account]).map {
                HostedAudioWait(reason: $0["last_error"], resetAt: $0["hosted_pause_reset"])
            }
        }
    }

    private struct HostedUploadStopped: Error {}
    private static let hostedWork = "sp.state IN (\(ServerProcessingSchema.serverOwnedStates)) AND sp.last_error IS NOT 'hosted-audio-too-long'"
    private static let hostedRelease = "sp.state='phone' AND sp.job_id IS NOT NULL"

    private func hostedRound() async throws -> Bool {
        let before = try hostedAudioWait()
        defer {
            if (try? hostedAudioWait()) != before {
                Task { @MainActor in NotificationCenter.default.post(name: Self.hostedAudioChanged, object: nil) }
            }
        }
        let member = hostedMembership()
        let scope = member.map(HostedAudioStorage.Destination.init)
        let active = member?.active == true
        // Keychain loss, leaving or privacy wins over any outstanding server result. Retain the
        // upload receipt and deletion destination, but give the local copy back without a network wait.
        let returned = try await database.queue.write { db -> Bool in
            let allowed = try active && !ServerProcessingMode.onDeviceOnly(db)
            try db.execute(sql: """
                UPDATE server_processing SET state='phone',last_error='hosted-returned',hosted_pause_reset=NULL,updated_at=?,
                    job_id=CASE WHEN last_error LIKE 'hosted-pause:%' OR last_error='hosted-audio-too-long' THEN NULL ELSE job_id END
                WHERE hosted_origin IS NOT NULL AND state IN (\(ServerProcessingSchema.serverOwnedStates))
                  AND (?=0 OR hosted_origin IS NOT ? OR hosted_account IS NOT ?)
                """, arguments: [self.clock(), allowed, scope?.origin, scope?.account])
            return db.changesCount > 0
        }
        if returned { await hooksReturned() }
        guard let member, let scope else { return false }
        let owes = try await database.queue.read { try HostedAudioStorage.owesForget($0, target: scope) }
        if active, try !onDeviceOnly(), let hooks = currentHooks(), !(await hooks.claim()) {
            lock.withLock { claimRefused = true }
        }
        let inFlight = try !rows(Self.hostedWork, hosted: scope).isEmpty
        let owesRelease = try !rows(Self.hostedRelease, hosted: scope).isEmpty
        guard inFlight || owes || owesRelease else { return false }
        let api = makeHostedAPI(member)
        let featureReach = ServerReachability(defaults: defaults, account: "hosted-capabilities:" + scope.key)
        let uploadReach = ServerReachability(defaults: defaults, account: "hosted-upload:" + scope.key)
        let jobsReach = ServerReachability(defaults: defaults, account: "hosted-jobs:" + scope.key)
        let resultReach = ServerReachability(defaults: defaults, account: "hosted-result:" + scope.key)
        // Confirm marked traffic is supported even when no uploads are owed. Older servers can
        // ignore the header and route to an ordinary account instead.
        let canUseScope: Bool
        do {
            canUseScope = try await featureReach.observe(.request, now: clock) {
                try await api.capabilities().hostedAudioScope == true
            }
        } catch let error as ServerProcessingError where error.meansUnavailable || error.status == 401 || error.status == 404 {
            canUseScope = false
        } catch {
            try await hostedUsePhoneWhenUnreachable(scope: scope, feature: featureReach, upload: uploadReach,
                                                   jobs: jobsReach, result: resultReach)
            if try !rows(Self.hostedWork, hosted: scope).isEmpty { return true }
            return owes || owesRelease
        }
        guard canUseScope else {
            let open = try rows(Self.hostedWork, hosted: scope)
                .filter { !Self.isHostedLimit($0.error) }
            if !open.isEmpty { try takeBackLocally(open, reason: "hosted-scope-unavailable"); await hooksReturned() }
            // A server upgrade or temporary account refusal can hide the scope. Known
            // allowance pauses still wait on that job and must be polled when it returns.
            return try owes || owesRelease || !rows(Self.hostedWork, hosted: scope).isEmpty
        }
        var canUpload = true
        var forgetUnavailable = false
        if owes {
            // Forget always runs before new audio, including after leave or with On-Device Only.
            let reach = ServerReachability(defaults: defaults, account: "hosted-forget:" + scope.key)
            do {
                try await reach.observe(.request, now: clock) {
                    try await HostedAudioStorage.sendForgets(database, target: scope, api: api)
                }
            } catch let error as ServerProcessingError where error.meansUnavailable || error.status == 401 {
                canUpload = false
                forgetUnavailable = true
            } catch {
                canUpload = false
                forgetUnavailable = reach.requestsDown(now: clock())
            }
        }
        if owesRelease { try await settleHostedTakeBacks(api, scope: scope) }
        guard active, try !onDeviceOnly() else {
            if try !rows(Self.hostedRelease, hosted: scope).isEmpty { return true }
            return try await database.queue.read { try HostedAudioStorage.owesForget($0, target: scope) }
        }
        try await hostedUsePhoneWhenUnreachable(scope: scope, feature: featureReach, upload: uploadReach,
                                               jobs: jobsReach, result: resultReach)
        let waiting = try rows("sp.state IN ('waiting','uploading')", hosted: scope)
        if forgetUnavailable && !waiting.isEmpty {
            try takeBackLocally(waiting, reason: "hosted-forget-unavailable")
            await hooksReturned()
        }
        var returnedToPhone = false
        uploadLoop: for row in canUpload ? waiting : [] {
            guard try due(row.segment) else { continue }
            if try await !database.queue.read({ try HostedAudioStorage.permits($0, segment: row.segment, joinedAt: member.joinedAt) }) {
                try takeBackLocally([row], reason: "hosted-private")
                returnedToPhone = true
                continue
            }
            let uploadID = try storedUploadID(row.segment)
            switch prepare(row.segment, process: true, uploadID: uploadID) {
            case .wait: continue
            case .notUploadable(let reason) where reason == "too-long" || reason == "too-large":
                try set(row.segment, "state='queued',last_error='hosted-audio-too-long'")
            case .notUploadable:
                try takeBackLocally([row], reason: "hosted-no-audio")
                returnedToPhone = true
            case .ready(let prepared):
                do {
                    try hostedAuthorize(prepared, membership: member)
                    try await database.queue.write { db in
                        guard try HostedAudioStorage.permits(db, segment: row.segment, joinedAt: member.joinedAt,
                                                            fileEnd: prepared.manifest.endMs) else { throw HostedUploadStopped() }
                        try HostedAudioStorage.rememberUpload(db, target: scope, uid: prepared.uid)
                        try db.execute(sql: """
                            UPDATE server_processing SET state='uploading',upload_id=?,sha256=?,updated_at=?
                            WHERE segment_id=? AND state IN ('waiting','uploading')
                            """, arguments: [uploadID, prepared.manifest.sha256, self.clock(), row.segment])
                    }
                    // Hosted uploads use foreground chunks so this per-request privacy check cannot
                    // be bypassed by a chunk enqueued with the operating system before a privacy edit.
                    let result = try await uploader.upload(prepared, api: api, reachability: uploadReach, now: clock,
                                                           cellular: true, track: true, transport: ServerForegroundChunks(), hosted: true) {
                        try self.hostedAuthorize(prepared, membership: member)
                    }
                    switch result {
                    case .job(let id, let state, let lease, let error, let pause):
                        let mapped = state == "running" || state == "done" ? state : "queued"
                        let reason = error == "audio-too-long" ? "hosted-audio-too-long" : pause.map { "hosted-pause:" + $0.error }
                        try set(row.segment, "state=?,job_id=?,lease_expires_at=?,upload_failures=0,last_error=?,hosted_pause_reset=?",
                                [mapped, id, lease, reason, pause?.resetAtMs])
                    case .kept, .noJob:
                        try takeBackLocally([row], reason: "hosted-no-job")
                        returnedToPhone = true
                    }
                } catch is HostedUploadStopped {
                    try takeBackLocally([row], reason: "hosted-privacy-changed")
                    returnedToPhone = true
                } catch ServerProcessingError.unreachable {
                    try set(row.segment, "upload_failures=upload_failures+1,last_error='unreachable'")
                    break uploadLoop
                } catch let error as ServerProcessingError {
                    if error.meansUnavailable || error.status == 401 {
                        try takeBackLocally([row], reason: "hosted-unavailable")
                        returnedToPhone = true
                    } else if error.status == 409 && error.code == "conflict" {
                        // Only a definitive server conflict retires this ID. A lost reply still retries
                        // the same ID. The next attempt rechecks membership and recording privacy.
                        try set(row.segment, """
                            upload_id=NULL,sha256=NULL,upload_failures=1,hosted_upload_conflicts=hosted_upload_conflicts+1,
                            state=CASE WHEN hosted_upload_conflicts>=2 THEN 'phone' ELSE 'waiting' END,
                            last_error='hosted-upload-conflict'
                            """)
                        if try storedState(row.segment) == .phone { returnedToPhone = true }
                    } else if error.code == "segment-deleted" {
                        try set(row.segment, "state='phone',job_id=NULL,last_error='hosted-deleted'")
                        returnedToPhone = true
                    } else {
                        try set(row.segment, "upload_failures=upload_failures+1")
                    }
                }
            }
        }
        let open = try rows(Self.hostedWork + " AND sp.job_id IS NOT NULL", hosted: scope)
        if !open.isEmpty {
            do {
                try await self.poller.poll(api: api, account: ServerJobPoller.hostedCursorAccount(scope), mode: .serverFallback,
                                           reachability: jobsReach, now: self.clock, hosted: scope,
                                           onReturned: { await self.hooksReturned() })
                if let offset = api.serverOffsetMilliseconds {
                    let serverNow = clock() + offset
                    let expired = try rows("sp.state IN ('queued','running')", hosted: scope).filter { row in
                        !Self.isHostedLimit(row.error) && (row.lease.map { serverNow > $0 + Self.leaseGrace } ?? false)
                    }
                    returnedToPhone = try await takeBack(expired, api: api, reason: "lease-expired", reach: jobsReach)
                        || returnedToPhone
                }
            } catch let error as ServerProcessingError where error.meansUnavailable || error.status == 401 {
                let reclaim = open.filter { !Self.isHostedLimit($0.error) }
                try takeBackLocally(reclaim, reason: "hosted-unavailable")
                returnedToPhone = returnedToPhone || !reclaim.isEmpty
            } catch {
                // Reachability tracks genuine outages; transient feed errors keep the current owner.
            }
            if hostedMembership()?.active == true, try !onDeviceOnly() {
                returnedToPhone = try await applyDone(api, mode: .serverFallback, reach: resultReach, hosted: scope) || returnedToPhone
            }
        }
        if returnedToPhone { await hooksReturned() }
        try await hostedUsePhoneWhenUnreachable(scope: scope, feature: featureReach, upload: uploadReach,
                                               jobs: jobsReach, result: resultReach)
        if try !rows(Self.hostedWork, hosted: scope).isEmpty { return true }
        if try !rows(Self.hostedRelease, hosted: scope).isEmpty { return true }
        return try await database.queue.read { try HostedAudioStorage.owesForget($0, target: scope) }
    }

    private func settleHostedTakeBacks(_ api: ServerProcessingAPI, scope: HostedAudioStorage.Destination) async throws {
        for row in try rows(Self.hostedRelease, hosted: scope) {
            guard let job = row.job else { continue }
            do {
                switch try await api.release(jobID: job, reason: "unreachable") {
                case .released, .gone: break
                case .leased: continue
                case .done:
                    // The phone already owns this segment. Acknowledge the late completion
                    // without fetching or applying its words; the server still keeps the audio.
                    do { try await api.ack(jobID: job, .init(outcome: "dropped-phone-first", code: nil, naming: nil)) }
                    catch ServerProcessingError.answer(status: 404, code: _) { }
                }
            } catch { return }  // Retain the job ID until release or acknowledgement succeeds.
            try set(row.segment, "state='released',job_id=NULL")
        }
    }

    private func hostedAuthorize(_ prepared: ServerSegmentUploader.Prepared, membership: HostedCloudMembership) throws {
        guard let current = hostedMembership(), current == membership, current.active,
              prepared.manifest.startMs > current.joinedAt, prepared.manifest.private.isEmpty else { throw HostedUploadStopped() }
        let scope = HostedAudioStorage.Destination(current)
        let allowed = try database.queue.read { db in
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM server_processing sp JOIN segment s ON s.id=sp.segment_id
                  WHERE sp.segment_id=? AND s.uid=? AND sp.hosted_origin=? AND sp.hosted_account=?
                    AND sp.state IN ('waiting','uploading'))
                """, arguments: [prepared.segmentID, prepared.uid, scope.origin, scope.account]) == true else { return false }
            return try HostedAudioStorage.permits(db, segment: prepared.segmentID, joinedAt: current.joinedAt,
                                                 fileEnd: prepared.manifest.endMs)
        }
        guard allowed else { throw HostedUploadStopped() }
    }

    private static func isHostedLimit(_ reason: String?) -> Bool {
        reason == "hosted-audio-too-long" || reason?.hasPrefix("hosted-pause:") == true
    }

    private func hostedUsePhoneWhenUnreachable(scope: HostedAudioStorage.Destination, feature: ServerReachability,
                                               upload: ServerReachability, jobs: ServerReachability, result: ServerReachability) async throws {
        let stamp = clock()
        let allDown = feature.requestsDown(now: stamp) || jobs.requestsDown(now: stamp)
        let uploadsDown = upload.uploadsDown(now: stamp), resultsDown = result.requestsDown(now: stamp)
        guard allDown || uploadsDown || resultsDown else { return }
        let take = try rows(Self.hostedWork, hosted: scope).filter { row in
            !Self.isHostedLimit(row.error) &&
                (allDown || uploadsDown && [.waiting, .uploading].contains(row.state) || resultsDown && row.state == .done)
        }
        if !take.isEmpty { try takeBackLocally(take, reason: "hosted-unreachable"); await hooksReturned() }
    }

    /// One step of a round; a failure (the server unreachable, a refusal) ends only that step.
    private func step(_ body: () async throws -> Bool) async -> Bool {
        do { return try await body() } catch { return false }
    }
    private func currentHooks() -> Hooks? { lock.lock(); defer { lock.unlock() }; return hooks }
    private func hooksReturned() async { if let hooks = currentHooks() { await hooks.returned() } }
    private func client(for account: AccountSession) -> ServerProcessingAPI {
        lock.lock(); defer { lock.unlock() }
        if let api, api.token == account.token { return api.api }
        let made = makeAPI(account)
        api = (account.token, made)
        return made
    }

    /// Contract 9: a 404 on `capabilities`, `processing: false`, an app below `min_client_api` or this iPhone not the
    /// writer means This iPhone only. Checked at most every 6 hours; an unreachable server keeps the last answer.
    /// `askWorker` (until the server has been ready on this iPhone, in any mode but This iPhone only): the same check
    /// also asks whether the worker runs, which makes the server ready for good (`serverReady`).
    private func serverProcesses(_ api: ServerProcessingAPI, account: AccountSession, reach: ServerReachability,
                                 askWorker: Bool) async throws -> Bool {
        let key = Self.availableKey(account.accountID), now = clock()
        let checked = lock.withLock { capabilitiesAt }
        if let checked, now - checked < 6 * 60 * 60_000, defaults.object(forKey: key) != nil { return defaults.bool(forKey: key) }
        do {
            let capabilities = try await reach.observe(.request, now: clock) { try await api.capabilities() }
            let ok = capabilities.processing && (capabilities.minClientApi ?? 1) <= Int(ServerProcessingClient.apiVersion) ?? 1
                && (capabilities.resultFormats ?? [1]).contains { ServerResultIngest.knownFormats.contains($0) }
            defaults.set(ok, forKey: key)
            // A worker answer that did not arrive is asked again next round rather than in 6 hours.
            if ok, askWorker {
                let answered = await askWorkerState(api, account: account.accountID, reach: reach)
                if !answered { return ok }
            }
        } catch let error as ServerProcessingError {
            switch error {
            // Unknown and unreachable: keep the chosen mode (Server only must not hand everything back for it), while
            // new segments are claimed only once a server has said it processes (`claimNow`).
            case .unreachable: return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
            case .answer(let status, _) where status == 404 || error.meansUnavailable: defaults.set(false, forKey: key)
            default: return defaults.bool(forKey: key)
            }
        }
        lock.withLock { capabilitiesAt = now }
        return defaults.bool(forKey: key)
    }
    /// `GET /v1/processing/status` (contract 2.5), asked right after capabilities said the server processes: a worker
    /// that is anything but `down` makes the server ready for the default (`serverReady`, set once, never cleared here).
    /// True when the server answered; false when it could not be reached, so the next round asks again.
    private func askWorkerState(_ api: ServerProcessingAPI, account: String, reach: ServerReachability) async -> Bool {
        do {
            let status = try await reach.observe(.request, now: clock) { try await api.status() }
            guard let worker = status.worker, worker != "down" else { return false }
            defaults.set(true, forKey: Self.readyKey(account))
            return true
        } catch let error as ServerProcessingError {
            return error != .unreachable
        } catch { return false }
    }
    /// Contract 7.1: the server keeps the account's mode (on `iphone` it releases every open job, and in Server only a
    /// job that keeps failing waits in `retry_wait` instead of failing). Sent once per engine and token, and again when
    /// the mode changes; an unreachable server is asked again next round. An answer that refuses it (an older server
    /// without the route) is not asked again until the mode changes.
    private func mirrorMode(_ mode: ServerProcessingMode, api: ServerProcessingAPI, token: String, reach: ServerReachability) async {
        if lock.withLock({ mirrored.map { $0.token == token && $0.mode == mode } ?? false }) { return }
        do { try await reach.observe(.request, now: clock) { try await api.settings(mode: mode.rawValue) } }
        catch ServerProcessingError.unreachable { return }
        catch is ServerProcessingError { }
        catch { return }
        lock.withLock { mirrored = (token, mode) }
    }
    private func markUnavailable(_ account: String) {
        defaults.set(false, forKey: Self.availableKey(account))
        lock.lock(); capabilitiesAt = clock(); lock.unlock()
    }

    // MARK: Uploads

    private static func backoff(_ failures: Int) -> Int64 { failures <= 0 ? 0 : min(30_000 << min(failures - 1, 4), 300_000) }
    private func due(_ segment: Int64) throws -> Bool {
        try database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT upload_failures,updated_at FROM server_processing WHERE segment_id=?", arguments: [segment]) else { return false }
            return clock() >= (row["updated_at"] as Int64) + Self.backoff(row["upload_failures"])
        }
    }

    /// Process uploads, oldest first; the first unreachable answer ends the round's uploads.
    private func uploadWaiting(_ api: ServerProcessingAPI, mode: ServerProcessingMode, reach: ServerReachability) async throws -> Bool {
        var returned = false
        for row in try rows("sp.state IN ('waiting','uploading')") {
            // On-Device Only (or This iPhone only) chosen mid-round: no further upload; the next round takes them back.
            guard try configuredMode().usesServer else { return returned }
            let uploadID = try storedUploadID(row.segment)
            // A chunk with iOS waits for its answer, which wakes the engine; an answered one goes on now (`ServerBackgroundChunks`).
            guard try due(row.segment) || uploader.chunks.hasAnswer(uploadID: uploadID), uploader.chunks.mayStart(uploadID: uploadID) else { continue }
            switch prepare(row.segment, process: true, uploadID: uploadID) {
            case .wait: continue
            case .notUploadable(let reason):
                // The audio stays on the phone, which processes it as today; in Server only it is held for the owner.
                if mode == .serverOnly { try hold(row.segment, reason); continue }
                try set(row.segment, "state='phone',job_id=NULL,last_error=?", [reason]); returned = true; continue
            case .ready(let prepared):
                try set(row.segment, "state='uploading',upload_id=?,sha256=?,mode_at_close=COALESCE(mode_at_close,?),closed_at=COALESCE(closed_at,?)",
                        [uploadID, prepared.manifest.sha256, mode.rawValue, clock()])
                do {
                    let outcome = try await uploader.upload(prepared, api: api, reachability: reach, now: clock, cellular: true, track: true)
                    switch outcome {
                    case .job(let id, let state, let lease, _, _):
                        let mapped = state == "running" || state == "done" ? state : "queued"
                        let marker: String? = state == "retry_wait" ? "retry_wait" : nil
                        try set(row.segment, "state=?,job_id=?,lease_expires_at=?,upload_failures=0,last_error=?", [mapped, id, lease, marker])
                    case .kept, .noJob:
                        if mode == .serverFallback { try set(row.segment, "state='released',last_error='no-job'"); returned = true }
                        else { try set(row.segment, "upload_failures=upload_failures+1,last_error='no-job'") }
                    }
                } catch is ServerChunkInFlight {
                    continue
                } catch ServerProcessingError.unreachable {
                    try set(row.segment, "upload_failures=upload_failures+1,last_error='unreachable'")
                    return returned
                } catch let error as ServerProcessingError {
                    returned = try uploadAnswered(error, segment: row.segment, mode: mode) || returned
                    if error.meansUnavailable { if let account = session() { markUnavailable(account.accountID) }; return returned }
                }
            }
        }
        return returned
    }
    /// A file this iPhone cannot read for upload is the phone's to process, as today.
    private func prepare(_ segment: Int64, process: Bool, uploadID: String) -> ServerSegmentUploader.Preparation {
        do { return try uploader.prepare(segmentID: segment, process: process, uploadID: uploadID) } catch { return .notUploadable("unreadable") }
    }
    /// A process upload the server answered without taking it.
    private func uploadAnswered(_ error: ServerProcessingError, segment: Int64, mode: ServerProcessingMode) throws -> Bool {
        if error.status == 409, error.code == "segment-deleted" {
            // Deleted whole on the server (contract 1.4 rule 4): never retried.
            try set(segment, "state='deleted',job_id=NULL,last_error='segment-deleted'"); return true
        }
        if error == .malformed || error.status == 422 || error.status == 409 && error.code == "conflict" {
            // A changed manifest, a sha mismatch or an answer that did not parse: a fresh upload id next time.
            try set(segment, "upload_id=NULL,upload_failures=upload_failures+1,last_error=?", [error.code ?? "invalid"])
            return false
        }
        // Server only never hands a recording to this iPhone: a refusal, even "not the writer" or "upgrade required",
        // leaves it waiting for the server, and Settings says the server is not available.
        if mode == .serverFallback || error.meansUnavailable && mode != .serverOnly {
            try set(segment, "state='phone',job_id=NULL,last_error=?", [error.code ?? "refused"]); return true
        }
        try set(segment, "upload_failures=upload_failures+1,last_error=?", [error.code ?? "refused"])
        return false
    }
    /// Server only: keeps a recording the server will not finish on this iPhone, untouched by the phone passes (it stays
    /// `queued`, a server-owned state), until the owner picks another mode. The job id stays, so that switch releases it.
    private func hold(_ segment: Int64, _ reason: String) throws {
        try set(segment, "state='queued',lease_expires_at=NULL,last_error=?", [Self.heldPrefix + reason])
    }

    /// Phone-processed segments go up for retention only (contract 1.3, `process: false`), last, following the
    /// account's cellular choice. They never count toward "can't be reached".
    private func uploadKeepOnly(_ api: ServerProcessingAPI, reach: ServerReachability) async throws {
        let caughtUp = try promoteKeepOnly()
        var fenced = Set<Int64>()
        if !caughtUp.isEmpty {
            let inserted = Set(caughtUp.filter { $0.inserted }.map { $0.forgetID })
            if !inserted.isEmpty {
                await inForgetTurn {
                    _ = try? await self.outbox.send(api: api, reachability: reach, now: self.clock, ids: inserted)
                }
            }
            // Fence the upload behind a confirmed tombstone: a pending or unreachable forget keeps this
            // recording in `keep_only` for a later round, while unrelated keep-only copies may go now.
            let ids = Set(caughtUp.map { $0.forgetID })
            let pending = (try? outbox.unconfirmedIDs(ids)) ?? ids
            fenced = Set(caughtUp.filter { pending.contains($0.forgetID) }.map { $0.segment })
        }
        let cellular = try cellularAllowed()
        for row in try rows("sp.state='keep_only'") {
            guard !fenced.contains(row.segment) else { continue }
            guard try configuredMode().usesServer else { return }  // as in `uploadWaiting`
            let uploadID = try storedUploadID(row.segment)
            guard try due(row.segment) || uploader.chunks.hasAnswer(uploadID: uploadID), uploader.chunks.mayStart(uploadID: uploadID) else { continue }
            switch prepare(row.segment, process: false, uploadID: uploadID) {
            case .wait: continue
            case .notUploadable(let reason): try set(row.segment, "state='failed',last_error=?", [reason])
            case .ready(let prepared):
                try set(row.segment, "upload_id=?,sha256=?", [uploadID, prepared.manifest.sha256])
                do {
                    _ = try await uploader.upload(prepared, api: api, reachability: reach, now: clock, cellular: cellular, track: false)
                    try set(row.segment, "state='kept',upload_failures=0,last_error=NULL")
                } catch is ServerChunkInFlight {
                    continue
                } catch ServerProcessingError.unreachable {
                    try set(row.segment, "upload_failures=upload_failures+1,last_error='unreachable'")
                    return
                } catch let error as ServerProcessingError {
                    if error.code == "segment-deleted" { try set(row.segment, "state='deleted',last_error='segment-deleted'") }
                    else if error.meansUnavailable { return }
                    else { try set(row.segment, "upload_id=NULL,upload_failures=upload_failures+1,last_error=?", [error.code ?? "refused"]) }
                }
            }
        }
    }

    // MARK: Results

    /// Fetches and applies every `done` result. True when a segment came back to the phone.
    private func applyDone(_ api: ServerProcessingAPI, mode: ServerProcessingMode, reach: ServerReachability,
                           hosted: HostedAudioStorage.Destination? = nil) async throws -> Bool {
        var returned = false
        for row in try rows("sp.state='done' AND sp.job_id IS NOT NULL", hosted: hosted) {
            guard let job = row.job else { continue }
            let body: Data
            do { body = try await reach.observe(.request, now: clock) { try await api.result(jobID: job) } }
            catch ServerProcessingError.unreachable { return returned }
            catch is ServerProcessingError { continue }  // 404 until done, or a refusal: try again next round
            // A row that cannot be applied now (its local file unreadable, say) waits for the next round; it never holds
            // up the results behind it, which this oldest-first loop would otherwise never reach.
            let outcome: ServerResultIngest.Outcome
            do { outcome = try ingest.apply(segmentID: row.segment, body: body) } catch {
                Logger(subsystem: RecapIdentity.logSubsystem, category: "ServerProcessing").error("apply_failed \(String(describing: type(of: error)), privacy: .public)")
                continue
            }
            switch outcome {
            case .notReady: continue
            case .applied:
                NotificationCenter.default.post(name: TranscriptionCoordinator.didCommitSegment, object: nil)
                NotificationCenter.default.post(name: TranscriptionCoordinator.didFinishRun, object: nil)
                if mode != .serverOnly, try storedState(row.segment) == .voicesWaiting {
                    NotificationCenter.default.post(name: Self.voicesForPhone, object: nil)
                }
            case .droppedPhoneFirst: returned = true
            case .rejected:
                // Contract 3.4 and 7.3: in Server only a first rejection is uploaded once more (a forget may have
                // changed the file). The server refuses that replacement job while this result is unacknowledged, so
                // the acknowledgement goes first; unreachable, the row stays `done` and the next round fetches, rejects
                // and acknowledges it again. Refused, or a second rejection: the phone takes it like an audio failure.
                if mode == .serverOnly, try rejections(row.segment) == 0 {
                    do {
                        try await reach.observe(.request, now: clock) { try await api.ack(jobID: job, outcome.ack) }
                        try set(row.segment, "state='waiting',upload_id=NULL,sha256=NULL,job_id=NULL,lease_expires_at=NULL,upload_failures=0,last_error='rejected',rejections=rejections+1")
                        continue
                    } catch ServerProcessingError.unreachable { return returned }
                    catch is ServerProcessingError { }
                }
                if mode == .serverOnly {
                    // Server only never processes on this iPhone: the recording is held for the owner (`hold`).
                    try set(row.segment, "rejections=rejections+1")
                    try hold(row.segment, "rejected")
                } else {
                    try set(row.segment, "state='released',last_error='rejected',rejections=rejections+1")
                    returned = true
                }
            }
            _ = try? await reach.observe(.request, now: clock) { try await api.ack(jobID: job, outcome.ack) }
        }
        return returned
    }
    /// Server only: a recording whose voices waited because its result's fingerprint model was not on this build's list
    /// gets them once a build accepts that model (`ServerResultIngest.applyVoices`), from the result the server keeps.
    /// Only rows that recorded an accepted model (or none, from before the record) are fetched, so a model still not
    /// accepted costs no request; a result the server no longer has is marked and not asked for again. True while a row
    /// is left for a later round (the server could not be reached or refused for now), so the engine keeps its timer.
    private func applyWaitingVoices(_ api: ServerProcessingAPI, reach: ServerReachability) async throws -> Bool {
        let accepted = ingest.compatibleEmbeddingModels.map(ServerResultIngest.waitingMarker).sorted()
        guard !accepted.isEmpty else { return false }
        let waiting = try rows("sp.state='voices_waiting' AND sp.job_id IS NOT NULL AND (sp.last_error IS NULL OR sp.last_error IN (\(databaseQuestionMarks(count: accepted.count))))",
                               StatementArguments(accepted))
        var left = false
        for row in waiting {
            guard let job = row.job else { continue }
            let body: Data
            do { body = try await reach.observe(.request, now: clock) { try await api.result(jobID: job) } }
            catch ServerProcessingError.unreachable { return true }
            catch ServerProcessingError.answer(status: 404, code: _) { try set(row.segment, "last_error=?", [ServerResultIngest.unusableMarker]); continue }
            catch is ServerProcessingError { left = true; continue }
            guard case .applied(let naming) = try ingest.applyVoices(segmentID: row.segment, body: body) else { continue }
            NotificationCenter.default.post(name: TranscriptionCoordinator.didFinishRun, object: nil)
            _ = try? await reach.observe(.request, now: clock) { try await api.ack(jobID: job, .init(outcome: "applied", code: nil, naming: naming)) }
        }
        return left
    }
    /// Contract 3.5 step 5 and 7.4: outside Server only, local diarization is eligible for a segment the server's result
    /// left `voices_waiting`, so the row becomes `applied` and the app is asked to run the phone's pass. Without this a
    /// recording that waited under Server only stays unnamed once the owner picks another mode (the pass would take it,
    /// but nothing starts one), and a switch back to Server only would stop the pass halfway.
    private func handWaitingVoicesToPhone() throws {
        let handed = try database.queue.write { db -> Int in
            try db.execute(sql: "UPDATE server_processing SET state='applied',last_error=NULL,updated_at=? WHERE state='voices_waiting'", arguments: [clock()])
            return db.changesCount
        }
        if handed > 0 { NotificationCenter.default.post(name: Self.voicesForPhone, object: nil) }
    }
    private func rejections(_ segment: Int64) throws -> Int {
        try database.queue.read { try Int.fetchOne($0, sql: "SELECT rejections FROM server_processing WHERE segment_id=?", arguments: [segment]) } ?? 0
    }
    private func storedState(_ segment: Int64) throws -> ServerProcessingState? {
        try database.queue.read { try String.fetchOne($0, sql: "SELECT state FROM server_processing WHERE segment_id=?", arguments: [segment]) }
            .flatMap(ServerProcessingState.init(rawValue:))
    }

    // MARK: Taking back (contract 2.2)

    private func takeBackLocally(_ open: [OpenRow], reason: String) throws {
        for row in open {
            // A job on the server is owed a release (`job_id` kept); without one, the phone simply owns the segment.
            try set(row.segment, "state='phone',job_id=CASE WHEN state IN ('queued','running','done') THEN job_id END,last_error=?", ["release:" + reason])
        }
    }
    /// Releases each job (409 `done`: the result is applied instead; 409 `leased`: wait for the new lease). If the
    /// server cannot be reached the phone processes anyway and owes the release.
    private func takeBack(_ open: [OpenRow], api: ServerProcessingAPI, reason: String, reach: ServerReachability) async throws -> Bool {
        var returned = false
        for row in open {
            guard let job = row.job, [.queued, .running, .done].contains(row.state) else {
                try set(row.segment, "state='phone',job_id=NULL,last_error=?", ["release:" + reason]); returned = true; continue
            }
            if row.state == .done, reason == "mode-change" { continue }  // first finished wins: applied, not released
            do {
                switch try await reach.observe(.request, now: clock, { try await api.release(jobID: job, reason: reason) }) {
                case .released, .gone: try set(row.segment, "state='released',last_error=?", ["release:" + reason]); returned = true
                case .done: try set(row.segment, "state='done'")
                case .leased(let lease): try set(row.segment, "lease_expires_at=COALESCE(?,lease_expires_at)", [lease])
                }
            } catch ServerProcessingError.unreachable {
                try set(row.segment, "state='phone',last_error=?", ["release:" + reason]); returned = true
            } catch is ServerProcessingError {
                try set(row.segment, "state='released',last_error=?", ["release:" + reason]); returned = true
            }
        }
        return returned
    }
    /// Server with this iPhone as fallback: the first of 15 minutes unreachable (requests, or uploads for segments not
    /// yet uploaded), a job left waiting for a retry, or a lease past its end plus a minute.
    private func fallbackTakeBack(_ api: ServerProcessingAPI, reach: ServerReachability) async throws -> Bool {
        let now = clock()
        var returned = false
        if reach.requestsDown(now: now) {
            // Every segment the server owns, `done` included: a result the phone cannot fetch is no better than none.
            let open = try rows("sp.state IN (\(ServerProcessingSchema.serverOwnedStates))")
            if !open.isEmpty { try takeBackLocally(open, reason: "unreachable"); returned = true }
            return returned
        }
        if reach.uploadsDown(now: now) {
            let notUp = try rows("sp.state IN ('waiting','uploading')")
            if !notUp.isEmpty { try takeBackLocally(notUp, reason: "unreachable"); returned = true }
        }
        let serverNow = api.serverOffsetMilliseconds.map { now + $0 }
        // A recording Server only held (`hold`) is this iPhone's to process now, like a job waiting for a retry.
        let stale = try rows("sp.state IN ('queued','running')").filter { row in
            row.error == "retry_wait" || row.error?.hasPrefix(Self.heldPrefix) == true
                || (serverNow.flatMap { at in row.lease.map { at > $0 + Self.leaseGrace } } ?? false)
        }
        for row in stale {
            let failed = row.error == "retry_wait" || row.error?.hasPrefix(Self.heldPrefix) == true
            returned = try await takeBack([row], api: api, reason: failed ? "failed" : "lease-expired", reach: reach) || returned
        }
        return returned
    }
    /// Once per app open, before the round's first check, local only: the requeue times of segments no longer waiting
    /// for a retry here go (`requeueKey`; a segment taken back, finished or deleted, another account or library), and so
    /// do the confirmed range forgets (`ServerForgetOutbox.pruneConfirmedRanges`).
    private func tidy() {
        guard lock.withLock({ () -> Bool in let due = tidyDue; tidyDue = false; return due }) else { return }
        try? outbox.pruneConfirmedRanges()
        let stored = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(Self.requeuePrefix) }
        guard !stored.isEmpty, let waiting = try? rows("sp.state='queued' AND sp.last_error='retry_wait'") else { return }
        let account = session()?.accountID ?? ""
        let library = (try? database.queue.read { try ServerProcessingSchema.libraryID($0) }) ?? ""
        let kept = Set(waiting.map { Self.requeueKey(account, library, $0.segment) })
        for key in stored where !kept.contains(key) { defaults.removeObject(forKey: key) }
    }
    private static let requeuePrefix = "serverProcessing.lastRequeue."
    private static func requeueKey(_ account: String, _ library: String, _ segment: Int64) -> String {
        requeuePrefix + "\(account).\(library).\(segment)"
    }
    /// Server only: at app open, at most once an hour per segment, ask the server to run a job waiting for a retry.
    private func requeueWaiting(_ api: ServerProcessingAPI, reach: ServerReachability) async {
        let opened = lock.withLock { () -> Bool in let opened = appOpened; appOpened = false; return opened }
        guard opened, let waiting = try? rows("sp.state='queued' AND sp.last_error='retry_wait'") else { return }
        let now = clock()
        let account = session()?.accountID ?? ""
        let library = (try? await database.queue.read { try ServerProcessingSchema.libraryID($0) }) ?? ""
        for row in waiting {
            guard let job = row.job else { continue }
            let key = Self.requeueKey(account, library, row.segment)
            let last = (defaults.object(forKey: key) as? NSNumber)?.int64Value
            let due = last.map { now - $0 >= Self.requeueEvery } ?? true
            guard due else { continue }
            defaults.set(NSNumber(value: now), forKey: key)
            _ = try? await reach.observe(.request, now: clock) { try await api.requeue(jobID: job) }
        }
    }
    private func sendOwedReleases(_ api: ServerProcessingAPI, reach: ServerReachability) async throws {
        for row in try rows("sp.state='phone' AND sp.job_id IS NOT NULL") {
            guard let job = row.job else { continue }
            let reason = row.error.flatMap { $0.hasPrefix("release:") ? String($0.dropFirst(8)) : nil } ?? "unreachable"
            do { _ = try await reach.observe(.request, now: clock) { try await api.release(jobID: job, reason: reason) } }
            catch ServerProcessingError.unreachable { return }
            catch is ServerProcessingError { }
            try set(row.segment, "state='released'")
        }
    }
}

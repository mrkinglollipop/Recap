import Foundation
import GRDB
import os

/// Points at which a test may stop the batch worker as if the app were killed (as `ProcessingStep`).
enum BatchStep: Equatable {
    /// After the submission's transaction commits (rows `batched`, attempts open).
    case submitted(Int64)
    /// After the local file is written, before the upload.
    case fileWritten(Int64)
    /// After the upload's response, before the file id is saved.
    case uploaded(Int64)
    case fileIDSaved(Int64)
    /// After the create call's response, before the batch id is saved.
    case created(Int64)
    case opened(Int64)
    /// After one result line's transaction commits.
    case stored(Int64, String)
    /// After a cancel is acknowledged and saved.
    case cancelled(Int64)
    /// After a remote file delete is acknowledged and saved.
    case deleted(Int64)
}

/// Decision 1 and R71: whether the batch route is used. `unverified` (the default) and `off` send
/// batch-route jobs live; `verified` is set only by the route check. A refused batch file pauses
/// the route for this app version (`pausedVersion`); a new version clears the pause by itself.
/// SO-F: on Claude the route has its own verification and is off until the owner turns Cheaper
/// Route on (R175 decision 4); xAI keeps its stored state and its on-unless-turned-off switch.
/// The provider is read when asked, so one value follows a provider change.
struct BatchRouteState: @unchecked Sendable {
    enum State: String, Equatable { case unverified, verified, off }
    static let routeKey = "processing.batch.route"
    static let claudeRouteKey = "processing.batch.route.anthropic"
    static let claudeOnKey = "processing.batch.anthropic.on"
    static let pausedKey = "processing.batch.pausedVersion"

    let defaults: AccountSettings
    let appVersion: String

    static var currentAppVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "0") (\(info?["CFBundleVersion"] as? String ?? "0"))"
    }

    /// The route is Claude's when Claude is the provider.
    var claude: Bool { defaults.string(forKey: "processing.provider") == ProcessingProvider.anthropic.rawValue }
    var state: State { routeState(claude: claude) }
    var paused: Bool { defaults.string(forKey: Self.pausedKey) == appVersion }
    var ownerOff: Bool { isOwnerOff(claude: claude) }
    func setOwnerEnabled(_ enabled: Bool) {
        if claude { defaults.set(enabled, forKey: Self.claudeOnKey) } else { defaults.set(!enabled, forKey: "processing.batch.ownerOff") }
    }
    var usable: Bool { isUsable(claude: claude) }
    /// First recap: the route of the provider a job is queued on, whatever Improve With is.
    /// A first recap on Claude follows Claude's verification and Half-Price Catch-Up switch while Improve
    /// With is ChatGPT (whose provider setting would otherwise pick xAI's keys). OpenAI has no batch route.
    func isUsable(for provider: ProcessingProvider) -> Bool {
        provider != .openai && provider != .google && provider != .ownModel && isUsable(claude: provider == .anthropic)
    }
    private func routeState(claude: Bool) -> State {
        defaults.string(forKey: claude ? Self.claudeRouteKey : Self.routeKey).flatMap(State.init(rawValue:)) ?? .unverified
    }
    private func isOwnerOff(claude: Bool) -> Bool {
        claude ? !defaults.bool(forKey: Self.claudeOnKey) : defaults.bool(forKey: "processing.batch.ownerOff")
    }
    private func isUsable(claude: Bool) -> Bool { routeState(claude: claude) == .verified && !paused && !isOwnerOff(claude: claude) }
    func set(_ state: State) { defaults.set(state.rawValue, forKey: claude ? Self.claudeRouteKey : Self.routeKey) }
    func pause() { defaults.set(appVersion, forKey: Self.pausedKey) }
    func clearPause() { defaults.removeObject(forKey: Self.pausedKey) }
}

/// What `RollupScheduler.refresh()` adds to its `earliestBeginDate` (decision 8): each open
/// submission's cancel deadline still ahead, and one hour from now while anything of the
/// worker's is unfinished (a submission not collected, a remote delete or purge pending).
enum BatchDeadlines {
    static let fallback: Int64 = 3_600_000

    static func next(_ db: Database, now stamp: Int64) throws -> Int64? {
        var times: [Int64] = []
        for row in try Row.fetchAll(db, sql: "SELECT created_at,expires_at FROM batch_submission WHERE state='open'") {
            let deadline = BatchExpiry.deadline(expiresAt: row["expires_at"], createdAt: row["created_at"])
            if deadline > stamp { times.append(deadline) }
        }
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM batch_submission s WHERE
              (state IN ('creating','open','cancelling') OR purge_remote=1
                OR (input_file_id IS NOT NULL AND file_deleted_at IS NULL))
              AND (state!='creating' OR NOT EXISTS(SELECT 1 FROM server_first_recap_batch b WHERE b.submission_id=s.id)))
              OR EXISTS(SELECT 1 FROM batch_duplicate WHERE settled_at IS NULL)
              OR EXISTS(SELECT 1 FROM batch_submission WHERE \(BatchWorker.unreconciled))
            """) ?? false { times.append(stamp + fallback) }
        return times.min()
    }
}

/// Flow 5's batch route (P9). One actor runs one pass at a time: the launch sweep of `tmp/batch`
/// (once, with the switch on too), the spend hold sweep, then, with "On-device only" off and xAI
/// not paused: pending remote deletes (R75), purges (R76), submissions left `creating` (R73),
/// polls (every 10 minutes or on `requestPoll`), deadlines (R70), and a new submission when the
/// route is usable. Every request reads the switch right before its task starts, with no
/// suspension in between, and the switch cancels every task in flight (flow 11). The key is read
/// into a local per request and goes only into `Authorization`. Logs carry codes only.
actor BatchWorker {
    static let pollInterval: Int64 = 600_000
    /// R73, the two-lists rule: a name missed by two batch lists this far apart, both after the
    /// last create request, was never created.
    static let missWindow: Int64 = 300_000
    /// R149: an unmatched create keeps a free-list reconciliation obligation for seven days.
    static let reconcileWindow: Int64 = 7 * 24 * 3_600_000
    /// R73: create requests one name may send (each one is ambiguous until its id is saved), the
    /// same cap as a job's attempts. Past it the submission is abandoned and its jobs go live.
    static let maxCreates = ProcessingQueue.maxAttempts
    /// P9 fix 3 (Codex P1): a submission past `creating` some of whose create requests are not yet
    /// matched to a batch (the kept one or a duplicate), with its reconcile not ended. A create
    /// whose response was lost may have made a batch that a lagging list has not shown yet, even
    /// after two misses allowed a retry that succeeded; the name keeps being listed (`reconcile`).
    static let unreconciled = """
        state!='creating' AND reconciled_at IS NULL
          AND COALESCE(creates,0) > (batch_id IS NOT NULL) + (SELECT COUNT(*) FROM batch_duplicate d WHERE d.submission_id=batch_submission.id)
        """

    private struct Halt: Error {}
    private struct CallFailed: Error {}
    private struct Refused: Error { let status: Int }
    private struct ServerOwnsCreate: Error {}
    private struct ServerDeclined: Error {}

    struct Submission {
        let id: Int64, name: String, state: String, batchID: String?, createdAt: Int64, expiresAt: Int64?
        let fileID: String?, fileDeletedAt: Int64?, purge: Bool, error: String?, missedAt: Int64?, creates: Int
        let lastCreateAt: Int64?
        let serverCreated: Bool
        init(_ row: Row) {
            id = row["id"]; name = row["name"]; state = row["state"]; batchID = row["batch_id"]; createdAt = row["created_at"]
            expiresAt = row["expires_at"]; fileID = row["input_file_id"]; fileDeletedAt = row["file_deleted_at"]
            purge = row["purge_remote"]; error = row["error"]; missedAt = row["missed_at"]; creates = row["creates"] ?? 0
            lastCreateAt = row["last_create_at"]
            serverCreated = row["server_created"] ?? false
        }
        /// After this the batch is not read again: the earlier of expiry and created + 72 h.
        var end: Int64 { min(expiresAt ?? createdAt + BatchExpiry.defaultLife, createdAt + BatchExpiry.cap) }
        var deadline: Int64 { BatchExpiry.deadline(expiresAt: expiresAt, createdAt: createdAt) }
    }

    private let queue: ProcessingQueue
    private let http: BatchHTTP
    private let keys: ProviderKeyStoring
    private let pauses: ProcessingPausing
    private let isOnDeviceOnly: @Sendable () -> Bool
    private let settings: (@Sendable () -> ConversationBuilder.JobSettings)?
    let route: BatchRouteState
    private let tmp: URL
    private let now: () -> Int64
    private let write: (Data, URL) throws -> Void
    private let makeName: () -> String
    private let serverBatches: ServerFirstRecapBatch?
    private var hook: (BatchStep) throws -> Void = { _ in }
    private let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Batch")

    nonisolated let admission: ProcessingAdmission
    private var deleted: Bool { admission.isClosed }
    private var inFlight: [Int: Task<(Data, HTTPURLResponse), Error>] = [:]
    private var nextTask = 0
    /// The upload or create in flight and the jobs its file holds, for `cancelPurged`.
    private var registered: (task: Int, jobs: Set<Int64>)?
    private enum Work { case pass, serverWake, cancel(Int64) }
    private var active: Task<Bool, Error>?
    private var swept = false
    private var pollRequested = false
    private var lastPoll: Int64?
    private var changed = false
    // pass() is serialized; select from the member jobs before each submission/duplicate step.
    private var wire = BatchWire(provider: .xai)
    private var inlineReads: [String: Data] = [:]
    private var cancelRequested = Set<Int64>()

    /// SO-F: a Claude batch is read with the key of the account that created it (in its name).
    private var claudeAccount = "1"

    private func selectWire(_ submission: Int64) throws {
        let (provider, name) = try readDB { db in
            (try String.fetchOne(db, sql: "SELECT j.provider FROM batch_member bm JOIN job j ON j.id=bm.job_id WHERE bm.submission_id=? ORDER BY bm.job_id LIMIT 1", arguments: [submission]),
             try String.fetchOne(db, sql: "SELECT name FROM batch_submission WHERE id=?", arguments: [submission]))
        }
        wire = BatchWire(provider: provider.flatMap(ProcessingProvider.init(rawValue:)) ?? .xai)
        if wire.claude, let account = name.flatMap(AnthropicBatchWire.account(fromName:)) { claudeAccount = account }
    }


    init(queue: ProcessingQueue, http: BatchHTTP, keys: ProviderKeyStoring, pauses: ProcessingPausing,
         isOnDeviceOnly: @escaping @Sendable () -> Bool, settings: (@Sendable () -> ConversationBuilder.JobSettings)? = nil,
         route: BatchRouteState, tmp: URL,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         write: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) },
         makeName: @escaping () -> String = { "recap-" + UUID().uuidString.lowercased() },
         serverBatches: ServerFirstRecapBatch? = nil, admission: ProcessingAdmission = ProcessingAdmission()) {
        self.admission = admission
        self.queue = queue; self.http = http; self.keys = keys; self.pauses = pauses; self.isOnDeviceOnly = isOnDeviceOnly
        self.settings = settings; self.route = route; self.tmp = tmp; self.now = now; self.write = write; self.makeName = makeName
        self.serverBatches = serverBatches
    }

    func setHook(_ hook: @escaping (BatchStep) throws -> Void) { self.hook = hook }
    var batchFolder: URL { tmp.appendingPathComponent("batch", isDirectory: true) }

    /// The next pass reads every open submission (a background refresh, R70).
    func requestPoll() { pollRequested = true }

    /// The switch went on: every request in flight is cancelled (flow 11).
    func cancelInFlight() {
        for task in inFlight.values { task.cancel() }
    }

    /// Forget's after-commit action (R31, R76): an upload or a create whose file holds a member
    /// forgotten since is cancelled (Muse 3). A cancelled upload is found by name and deleted at the
    /// next pass (R75); a create that landed anyway is found by name, and its open transaction
    /// sees the forget, so it is cancelled and its file deleted instead of opening.
    func cancelPurged() {
        guard !deleted, let registered, let task = inFlight[registered.task],
              (try? queue.store.database.queue.read({ try ProcessingQueue.batchForgotten($0, jobs: registered.jobs) })) == true else { return }
        task.cancel()
    }

    /// Fence new batches before another part of account shutdown can suspend.
    func beginAccountDeletion() {
        admission.close()
        active?.cancel()
        cancelInFlight()
    }

    func stopForAccountDeletion() async {
        beginAccountDeletion()
        _ = await active?.result
    }

    // A push or a cancellation from Settings can own this worker even when
    // no transport pass is running. Join its entire lifetime, including the
    // local receipts written after the last network request completes.
    private func perform(_ work: Work) async throws -> Bool {
        guard !deleted else { return false }
        if active != nil {
            if case .cancel(let id) = work { cancelRequested.insert(id); pollRequested = true }
            return false
        }
        let task = Task {
            defer { active = nil }
            guard !deleted else { return false }
            switch work {
            case .pass: return try await runPass()
            case .serverWake: await runServerWake()
            case .cancel(let id): try await runCancel(id)
            }
            return false
        }
        active = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// One pass. True when something was received or a job went back to the live route, so the
    /// transport applies and picks again. A pass while one runs returns at once.
    @discardableResult
    func pass() async throws -> Bool {
        try await perform(.pass)
    }

    private func runPass() async throws -> Bool {
        changed = false
        inlineReads = [:]
        if !swept { sweepLocal(); swept = true }
        let stamp = now()
        let queue = self.queue
        let released = try writeDB { db in try SpendHolds.sweep(db, over: try queue.holdReplacements(db, SpendHolds.inFlight(db)), now: stamp).released }
        if released > 0 { changed = true }
        await reconcileServerCreates()
        guard !isOnDeviceOnly(), !Task.isCancelled else { return changed }
        do { try await network() } catch is Halt {}
        return changed
    }

    /// A silent server wake settles existing reservations without starting new batch work.
    func serverCreateWake() async {
        _ = try? await perform(.serverWake)
    }

    private func runServerWake() async {
        await reconcileServerCreates()
        guard !isOnDeviceOnly(), !Task.isCancelled,
              let open = try? readDB({ db in
                  try Row.fetchAll(db, sql: """
                      SELECT * FROM batch_submission WHERE server_created=1 AND state IN ('open','cancelling') ORDER BY id
                      """).map(Submission.init)
              }) else { return }
        inlineReads = [:]
        for submission in open where !Task.isCancelled {
            do {
                try selectWire(submission.id)
                if submission.purge { try await purge(submission) }
                else { try await poll(submission) }
            } catch { note("server_batch_waiting") }
        }
        _ = try? queue.applyReady(settings: settings)
    }

    private func reconcileServerCreates() async {
        guard let serverBatches else { return }
        let pending: [(entry: ServerFirstRecapBatch.Entry, saved: Bool)]
        do { pending = try serverBatches.entries() }
        catch {
            BackgroundRetryDiagnostics.record("server_batch_handoffs", error)
            return
        }
        for (entry, saved) in pending where !Task.isCancelled && !deleted {
            do {
                if saved { try await serverBatches.acknowledge(entry); continue }
                try selectWire(entry.submission)
                try await advanceServerCreate(entry)
            } catch ServerProcessingError.answer(let status, let code) where status == 409 && code == "not-writer" {
                try? finishServerCreate(entry, unpaid: false, retry: false, saveReceipt: false, retainHandoff: true, reason: .writerUnconfirmed)
            } catch {
                note("server_batch_waiting")
            }
        }
    }

    private func advanceServerCreate(_ entry: ServerFirstRecapBatch.Entry, request: URLRequest? = nil) async throws {
        guard let serverBatches, let submission = try load(entry.submission), submission.state == "creating" else { return }
        let state = try await serverBatches.advance(entry, now: now()) {
            if let request { return request }
            guard let account = entry.credential.account, let key = try keys.readClaude(account: account) else { return nil }
            // The same text-only copies the first create offered: a resume never reads or sends a photo.
            let lines = try readDB { try queue.batchFileLines($0, submission: submission.id) }
            return try AnthropicBatchWire.create(key: key, lines: lines.map { ProcessingQueue.serverBody($0.line) })
        }
        guard !deleted else { return }
        try Task.checkCancellation()
        switch state {
        case .waiting:
            break
        case .reply(let reply, let refused, let mayPublish):
            if (200..<300).contains(reply.status), let batch = AnthropicBatchWire.batch(reply.body) {
                try await open(submission, batch, duplicates: [], serverEntry: entry, cleanupOnly: !mayPublish)
                if try load(submission.id)?.batchID == batch.batchID { try await serverBatches.acknowledge(entry) }
            } else if refused {
                if [401, 402, 403].contains(reply.status) {
                    pauses.pauseProvider(.anthropic, reply.status == 402 ? .credits : .authentication)
                } else {
                    route.pause()
                }
                try finishServerCreate(entry, unpaid: true, retry: true, saveReceipt: true)
                try await serverBatches.acknowledge(entry)
            } else {
                // The provider may have taken the create. Preserve the receipt without acknowledging a missing ID.
                try finishServerCreate(entry, unpaid: false, retry: false, saveReceipt: false, retainHandoff: true)
            }
        case .unsent(let invalidated):
            let choosePhone = try readDB { db in
                try !ServerFirstRecapPolicy.dispatchEnabled(db) ||
                    ServerFirstRecapPolicy.allowsPhoneFallback(db, state: .cancelled(beforeSend: true))
            }
            try finishServerCreate(entry, unpaid: true, retry: invalidated || choosePhone, saveReceipt: false, choosePhone: choosePhone)
        case .writerChanged:
            try finishServerCreate(entry, unpaid: true, retry: false, saveReceipt: false, reason: .writerChanged)
        case .unconfirmed:
            try finishServerCreate(entry, unpaid: false, retry: false, saveReceipt: false, retainHandoff: true)
        }
    }

    private func finishServerCreate(_ entry: ServerFirstRecapBatch.Entry, unpaid: Bool, retry: Bool, saveReceipt: Bool,
                                    choosePhone: Bool = false, retainHandoff: Bool = false,
                                    reason: ServerFirstRecapHandoff.Failure? = nil) throws {
        let stamp = now()
        try writeDB { db in
            if choosePhone {
                let generations = try String.fetchAll(db, sql: """
                    SELECT DISTINCT j.generation FROM batch_member bm JOIN job j ON j.id=bm.job_id
                    WHERE bm.submission_id=? AND j.desired=1
                    """, arguments: [entry.submission])
                for generation in generations { try ServerFirstRecapPolicy.recordPhoneOwnership(db, generation: generation) }
            }
            let failure = reason ?? (unpaid && stamp >= entry.expiry ? .expired : .unconfirmed)
            try queue.settleServerBatchCreation(db, submission: entry.submission, unpaid: unpaid, retry: retry, failure: failure, now: stamp)
            if saveReceipt { try ServerFirstRecapBatch.markSaved(db, entry) }
            else if !retainHandoff { try ServerFirstRecapBatch.remove(db, entry) }
        }
        changed = true
    }

    // MARK: - The network steps

    private func network() async throws {
        let stamp = now()
        let poll = pollRequested || lastPoll.map { stamp - $0 >= Self.pollInterval } ?? true
        if poll { pollRequested = false; lastPoll = stamp }
        // Fix 3 (Codex P1): names with a create not yet matched to a batch are listed again; any batch
        // found is registered as a duplicate, which the next step cancels and collects for cost.
        if poll { try await step { try await self.reconcile() } }
        // R73: duplicates found under one name are cancelled and collected for cost until settled, across relaunches.
        try await step { try await self.collectDuplicates(poll: poll) }
        for submission in try submissions() {
            guard !Task.isCancelled else { throw Halt() }
            try selectWire(submission.id)
            try await step {
                if submission.purge { try await self.purge(submission) }
                guard let current = try self.load(submission.id) else { return }
                let ownerCancelled = try self.readDB { db in
                    try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM batch_member bm JOIN job j ON j.id=bm.job_id
                          JOIN improve_member m ON m.generation=j.generation JOIN improve_run r ON r.id=m.run_id
                        WHERE bm.submission_id=? AND r.cancelled_at IS NOT NULL)
                        """, arguments: [current.id]) ?? false
                }
                if self.cancelRequested.remove(current.id) != nil || ownerCancelled, let id = current.batchID, current.state == "open" {
                    try await self.cancelBatch(current, id, code: "cancelled")
                }
                switch current.state {
                case "creating": try await self.recoverCreating(current, poll: poll)
                case "open", "cancelling":
                    let due = self.now() >= current.deadline || self.now() >= current.end
                    if poll || submission.purge || current.purge || due { try await self.poll(current) }
                default: break
                }
                if let after = try self.load(submission.id), ["collected", "cancelled_by_xai"].contains(after.state),
                   after.fileID != nil, after.fileDeletedAt == nil { try await self.deleteRemote(after) }
            }
        }
        // First recap: which provider's route is usable is decided per provider in `newSubmission`.
        guard !Task.isCancelled,
              try readDB({ try Bool.fetchOne($0, sql: """
                  SELECT NOT EXISTS(SELECT 1 FROM batch_submission s WHERE state='creating'
                    AND NOT EXISTS(SELECT 1 FROM server_first_recap_batch b WHERE b.submission_id=s.id))
                  """) == true })
        else { return }
        try await step { try await self.newSubmission() }
    }

    /// One step: a transient failure (transport, 429, 5xx) or a refusal it does not handle ends
    /// only this step; the switch, a pause, a cancelled task or a kill ends the pass.
    private func step(_ body: () async throws -> Void) async throws {
        do { try await body() }
        catch is CallFailed { note("batch_call_failed") }
        catch let refused as Refused { note("batch_refused_\(refused.status)") }
    }

    /// GRDB's synchronous calls, so an async caller never picks the async overloads.
    private func writeDB<T>(_ body: (Database) throws -> T) throws -> T { try queue.store.database.queue.write(body) }
    private func readDB<T>(_ body: (Database) throws -> T) throws -> T { try queue.store.database.queue.read(body) }

    private func note(_ code: String) { log.info("\(code, privacy: .public)") }

    private func submissions() throws -> [Submission] {
        try readDB {
            try Row.fetchAll($0, sql: """
                SELECT * FROM batch_submission s WHERE
                  (state IN ('creating','open','cancelling') OR purge_remote=1 OR (input_file_id IS NOT NULL AND file_deleted_at IS NULL))
                  AND (state!='creating' OR NOT EXISTS(SELECT 1 FROM server_first_recap_batch b WHERE b.submission_id=s.id))
                ORDER BY id
                """).map(Submission.init)
        }
    }
    private func load(_ id: Int64) throws -> Submission? {
        try readDB { try Row.fetchOne($0, sql: "SELECT * FROM batch_submission WHERE id=?", arguments: [id]).map(Submission.init) }
    }

    /// The gate every request passes: the switch, the key into a local, the request, the switch
    /// again, then the task, registered with no suspension in between. 401 and 403 pause xAI
    /// (flow 6), 402 pauses it for credits; 429 and 5xx are transient; another 4xx is a refusal.
    /// CTXI2: each line with its photos' JPEGs in place of their markers (`PhotoAttachments.expand`).
    /// A photo left out (gone, unreadable, or a photo switch turned off since the line was built) is
    /// dropped from its job's stored body too, so the recap records only the photos Claude saw.
    private func expandPhotos(_ lines: [(jobID: Int64, line: Data)]) async throws -> [Data] {
        let library = queue.photosPermitted() ? PhotoContext.shared.library : nil
        var expanded: [Data] = []
        for line in lines {
            // A photo the owner hid from the recap since the line was built is left out too.
            let hidden = try queue.hiddenPhotos(in: line.line, job: line.jobID)
            let result = await PhotoAttachments.expandReporting(PhotoAttachments.removing(hidden, from: line.line), library: library)
            expanded.append(result.body)
            try queue.dropPhotos(hidden + result.missing, job: line.jobID)
        }
        return expanded
    }

    /// `serverOnly`: offer the request to Recap's server and never send it from this phone (ServerDeclined).
    private func call(_ make: (String) throws -> URLRequest, upload file: URL? = nil, jobs: Set<Int64>? = nil,
                      serverSubmission: Int64? = nil, serverOnly: Bool = false) async throws -> Data {
        guard !isOnDeviceOnly(), !Task.isCancelled else { throw Halt() }
        if let jobs {
            for id in jobs {
                if let job = try queue.job(id: id) {
                    if try queue.isKeptPrivate(job) { throw Halt() }
                    if let body = job.requestBody, try !queue.calendarPermits(body) { throw Halt() }
                }
            }
        }
        // A wake that reaches here without a transport pass (push, cancel) lifts a missing-key pause too, once a key is here.
        if pauses.pausedForMissingKey(wire.provider),
           (try? wire.claude ? keys.containsClaude(account: claudeAccount) : keys.contains(wire.provider)) == true {
            pauses.clearProvider(wire.provider)
        }
        guard pauses.pause(provider: wire.provider, model: "") == nil else { throw Halt() }
        let request: URLRequest
        do {
            let stored = try wire.claude ? keys.readClaude(account: claudeAccount) : keys.read(for: wire.provider)
            // A missing-key pause lifts by itself once a key arrives (`ProcessingTransport.liftMissingKeyPause`).
            guard let key = stored, !key.isEmpty else { pauses.pauseProviderForMissingKey(wire.provider); throw Halt() }
            request = try make(key)
        } catch is Halt { throw Halt() }
        catch ProviderError.authentication { pauses.pauseProvider(wire.provider, .authentication); throw Halt() }
        catch { throw CallFailed() }
        guard !deleted, !isOnDeviceOnly() else { throw Halt() }
        if let serverBatches, let serverSubmission, let jobs,
           let entry = try serverBatches.reserve(submission: serverSubmission, account: claudeAccount, request: request, jobIDs: jobs, now: now()) {
            do { try await advanceServerCreate(entry, request: request) }
            catch { note("server_batch_waiting") }
            throw ServerOwnsCreate()
        }
        if serverOnly { throw ServerDeclined() }
        let http = self.http
        let task: Task<(Data, HTTPURLResponse), Error> = Task { [admission] in
            guard !admission.isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            if let file { return try await http.upload(request, fromFile: file) }
            return try await http.send(request)
        }
        let id = nextTask
        nextTask += 1
        inFlight[id] = task
        if let jobs { registered = (id, jobs) }
        defer { inFlight[id] = nil; if registered?.task == id { registered = nil } }
        let data: Data, response: HTTPURLResponse
        do {
            // The separately registered handle must also follow the caller's
            // cancellation when a silent push expires.
            (data, response) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        } catch {
            if deleted || Task.isCancelled || isOnDeviceOnly() { throw Halt() }
            throw CallFailed()
        }
        guard !deleted else { throw Halt() }
        switch response.statusCode {
        case 200..<300: return data
        case 401, 403: pauses.pauseProvider(wire.provider, .authentication); throw Halt()
        case 402: pauses.pauseProvider(wire.provider, .credits); throw Halt()
        case 408, 409, 425, 429, 500...: throw CallFailed()
        default: throw Refused(status: response.statusCode)
        }
    }

    // MARK: - A new submission (batch steps 1 to 3)

    private func newSubmission() async throws {
        // First recap: a submission is one provider's, picked by the work waiting and that
        // provider's own route (`BatchRouteState.isUsable(for:)`), Improve With's first. With Improve With
        // on ChatGPT, a first recap on Claude still goes in Claude's batches, under Claude's switch.
        // GPT1: no OpenAI batch wire; its catch-up work goes live (`ProcessingQueue.due`).
        let preferred: ProcessingProvider = settings.flatMap { ProcessingProvider(rawValue: $0().provider) } ?? .xai
        let raws: [String] = try readDB { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT provider FROM job WHERE kind='extract' AND route='batch' AND state='queued' AND desired=1 ORDER BY provider")
        }
        let waiting: [ProcessingProvider] = raws.compactMap { (raw: String) -> ProcessingProvider? in ProcessingProvider(rawValue: raw) }
        let route: BatchRouteState = self.route
        var candidates: [ProcessingProvider] = [preferred]
        for other: ProcessingProvider in waiting where other != preferred { candidates.append(other) }
        let ready: ProcessingProvider? = candidates.first { (candidate: ProcessingProvider) -> Bool in
            waiting.contains(candidate) && route.isUsable(for: candidate)
        }
        guard let provider = ready ?? (route.isUsable(for: preferred) ? preferred : nil) else { return }
        wire = BatchWire(provider: provider)
        let stamp = now()
        var name = makeName()
        if wire.claude {
            // SO-F: catch-up work on Claude's batches, under the account in use now.
            claudeAccount = ClaudeBatchAccounts.current(defaults: route.defaults, keys: keys)
            name = AnthropicBatchWire.name(name, account: claudeAccount)
        }
        guard XAIBatchWire.safeID(name) else { return }
        let settings = self.settings
        let separateFirstRecaps = wire.claude && serverBatches?.available(account: claudeAccount) == true
        let id: Int64? = try writeDB { db in
            // A name already used (never expected from a UUID) makes no submission this pass.
            try db.execute(sql: "INSERT OR IGNORE INTO batch_submission(name,state,created_at) VALUES(?,'creating',?)", arguments: [name, stamp])
            guard db.changesCount == 1 else { return nil }
            let id = db.lastInsertedRowID
            if separateFirstRecaps, try ServerFirstRecapPolicy.dispatchEnabled(db),
               try !self.queue.prepareBatch(db, submission: id, provider: self.wire.provider, settings: settings.map { s in { s() } },
                                            now: stamp, firstRecapsOnly: true).isEmpty { return id }
            if try self.queue.prepareBatch(db, submission: id, provider: self.wire.provider, settings: settings.map { s in { s() } }, now: stamp).isEmpty {
                // Nothing went in: the row goes, the guards' own effects (holds, live routing) stay.
                try db.execute(sql: "DELETE FROM batch_submission WHERE id=?", arguments: [id])
                return nil
            }
            return id
        }
        guard let id else { return }
        note("batch_submitted")
        try hook(.submitted(id))
        if let submission = try load(id) { try await upload(submission) }
    }

    /// Batch step 2: the file from the database as it is now, written under `tmp/batch` (R133),
    /// checked for a forget, uploaded, then removed. The file id is saved, then the create follows.
    private func upload(_ submission: Submission) async throws {
        if wire.inline { try await create(submission); return }
        var lines: [(jobID: Int64, line: Data)] = []
        var file: URL?
        var boundary = ""
        for _ in 0..<3 {
            let stamp = now()
            lines = try writeDB { db in
                try self.queue.dropUnsent(db, submission: submission.id, .excluded, now: stamp)
                return try self.queue.batchFileLines(db, submission: submission.id)
            }
            if lines.isEmpty { try finish(submission, state: "collected", error: "abandoned", live: false); return }
            boundary = "recap-" + UUID().uuidString.lowercased()
            let url = batchFolder.appendingPathComponent("\(submission.name).jsonl")
            // CTXI2: xAI takes a file, so a line's photos are expanded into it (switches rechecked, left-out
            // photos dropped from the job) and the file is removed once uploaded, like every batch file.
            var bodies = lines.map(\.line)
            if bodies.contains(where: { !PhotoAttachments.identifiers(in: $0).isEmpty }) { bodies = try await expandPhotos(lines) }
            do {
                try prepareFolder()
                try write(XAIBatchWire.multipart(boundary: boundary, filename: "\(submission.name).jsonl",
                                                 jsonl: bodies.reduce(into: Data()) { $0.append($1) }), url)
            } catch {
                // Storage full or an unsafe folder: nothing left the phone. The members are counted
                // and back off (Muse 7), so a full disk is not written to again on every pass.
                removeLocal(url)
                note("batch_write_failed")
                try writeDB { db in
                    try self.queue.dropUnsent(db, submission: submission.id, .writeFailed, now: self.now())
                    try db.execute(sql: "UPDATE batch_submission SET state='collected', error='abandoned' WHERE id=?", arguments: [submission.id])
                }
                changed = true
                return
            }
            try hook(.fileWritten(submission.id))
            // Decision 12: a forget committed while the file was written; write it again without.
            if try readDB({ try ProcessingQueue.batchForgotten($0, jobs: Set(lines.map(\.jobID))) }) {
                removeLocal(url)
                continue
            }
            file = url
            break
        }
        guard let file else { return }
        defer { removeLocal(file) }
        let data: Data
        do {
            data = try await call({ try XAIBatchWire.upload(key: $0, boundary: boundary) }, upload: file, jobs: Set(lines.map(\.jobID)))
        } catch is Refused {
            // The provider refused the file: the route pauses for this version (R71).
            note("batch_upload_refused")
            route.pause()
            try finish(submission, state: "collected", error: "create_refused", live: true)
            return
        }
        try hook(.uploaded(submission.id))
        guard let fileID = XAIBatchWire.fileID(data) else { throw CallFailed() }
        try writeDB { db in
            try db.execute(sql: "UPDATE batch_submission SET input_file_id=?, file_deleted_at=NULL, missed_at=NULL WHERE id=? AND state='creating'",
                           arguments: [fileID, submission.id])
        }
        try hook(.fileIDSaved(submission.id))
        removeLocal(file)
        if let saved = try load(submission.id), saved.state == "creating", saved.fileID == fileID { try await create(saved) }
    }

    /// Batch step 3, for a submission known not to have a batch: members forgotten since the
    /// upload take the file down and a new one up first (decision 12); then the create, by name.
    /// Every create request restarts R73's window first, in its own transaction (Codex 1, Muse 1):
    /// its fate is unknown until a batch id is saved, so only two misses after it allow another,
    /// and a name sends at most `maxCreates`. The request is registered with its members' jobs,
    /// so Forget's after-commit action cancels it (Muse 3).
    private func create(_ submission: Submission) async throws {
        guard wire.inline || submission.fileID != nil else { return }
        let (forgotten, members): (Bool, Set<Int64>) = try readDB { db in
            let jobs = Set(try Int64.fetchAll(db, sql: "SELECT job_id FROM batch_member WHERE submission_id=? AND result_at IS NULL", arguments: [submission.id]))
            return (try ProcessingQueue.batchForgotten(db, jobs: jobs), jobs)
        }
        if !wire.inline && (forgotten || submission.fileDeletedAt != nil) {
            // The remote file goes first (acknowledged, R75); only then are the forgotten members
            // dropped, so a failed delete leaves them to stop the next create too.
            if submission.fileDeletedAt == nil { try await deleteRemote(submission) }
            try writeDB { db in
                try self.queue.dropUnsent(db, submission: submission.id, .forgotten, now: self.now())
                // No batch was made from the deleted file, so R76's purge has nothing more to do.
                try db.execute(sql: "UPDATE batch_submission SET input_file_id=NULL, file_deleted_at=NULL, missed_at=NULL, purge_remote=0 WHERE id=?", arguments: [submission.id])
            }
            note("batch_forgotten_reupload")
            if let fresh = try load(submission.id) { try await upload(fresh) }
            return
        }
        guard !members.isEmpty else { try finish(submission, state: "collected", error: "abandoned", live: false); return }
        guard submission.creates < Self.maxCreates else {
            note("batch_create_cap")
            try finish(submission, state: "collected", error: "abandoned", live: true)
            return
        }
        let sent = now()
        try writeDB { db in
            try db.execute(sql: "UPDATE batch_submission SET missed_at=NULL, creates=COALESCE(creates,0)+1, last_create_at=? WHERE id=? AND state='creating'",
                           arguments: [sent, submission.id])
        }
        let data: Data
        do {
            if wire.inline {
                var lines = try writeDB { db in
                    try self.queue.dropUnsent(db, submission: submission.id, .excluded, now: self.now())
                    return try self.queue.batchFileLines(db, submission: submission.id)
                }
                guard !lines.isEmpty else { try finish(submission, state: "collected", error: "abandoned", live: false); return }
                // No photo goes to the server. A first create is offered to the server as the members' text-only copies
                // before any photo is read; the stored bodies keep their photos. If the server declines, the phone sends
                // the create itself, photos included.
                if wire.claude, submission.creates == 0, serverBatches?.mayTakeCreates() == true {
                    let text = lines.map { ProcessingQueue.serverBody($0.line) }
                    do {
                        _ = try await call({ try AnthropicBatchWire.create(key: $0, lines: text) }, jobs: Set(lines.map(\.jobID)),
                                           serverSubmission: submission.id, serverOnly: true)
                    } catch is ServerDeclined {}
                }
                // CTXI2: a line that names photos gets their JPEGs now, in memory only (the stored body and the
                // batch line keep identifiers). Lines without photos are sent as they are, with no wait.
                var bodies = lines.map(\.line)
                if bodies.contains(where: { !PhotoAttachments.identifiers(in: $0).isEmpty }) {
                    bodies = try await expandPhotos(lines)
                    // A forget committed while the photos were read: collect the lines again without it.
                    if try readDB({ try ProcessingQueue.batchForgotten($0, jobs: Set(lines.map(\.jobID))) }) {
                        lines = try writeDB { db in
                            try self.queue.dropUnsent(db, submission: submission.id, .excluded, now: self.now())
                            return try self.queue.batchFileLines(db, submission: submission.id)
                        }
                        guard !lines.isEmpty else { try finish(submission, state: "collected", error: "abandoned", live: false); return }
                        bodies = try await expandPhotos(lines)
                    }
                }
                let sendLines = bodies, sendJobs = Set(lines.map(\.jobID))
                let model = try readDB { try String.fetchOne($0, sql: "SELECT j.model FROM batch_member bm JOIN job j ON j.id=bm.job_id WHERE bm.submission_id=? LIMIT 1", arguments: [submission.id]) } ?? wire.provider.defaultModel
                if wire.claude {
                    data = try await call({ try AnthropicBatchWire.create(key: $0, lines: sendLines) }, jobs: sendJobs)
                } else {
                    data = try await call({ try OpenRouterBatchWire.create(key: $0, name: submission.name, model: model, lines: sendLines) }, jobs: sendJobs)
                }
            } else {
                data = try await call({ try XAIBatchWire.createBatch(key: $0, name: submission.name, fileID: submission.fileID!) }, jobs: members)
            }
        } catch is ServerOwnsCreate {
            return
        } catch is Refused {
            note("batch_create_refused")
            route.pause()
            // A refused create made no batch, so it leaves nothing for the reconcile to find; an
            // earlier create whose response was lost still does (fix 3).
            try writeDB { db in
                try db.execute(sql: "UPDATE batch_submission SET creates=creates-1 WHERE id=? AND creates>0", arguments: [submission.id])
            }
            try finish(submission, state: "collected", error: "create_refused", live: true)
            return
        }
        try hook(.created(submission.id))
        // A response with no usable batch id leaves the name to the recovery (R73).
        guard let batch = wire.batch(data) else { throw CallFailed() }
        try await open(submission, batch, duplicates: [])
    }

    /// Saves the batch id, its expiry and `open`, with any duplicates to cancel, in one
    /// transaction that re-reads the forget (Muse 3): when a member was forgotten since the
    /// create was sent, or a purge is marked, the batch is opened only to be purged at once
    /// (cancelled, its file deleted, the others settled on their own route), never polled for use.
    private func open(_ submission: Submission, _ batch: XAIBatchWire.Batch, duplicates: [String],
                      serverEntry: ServerFirstRecapBatch.Entry? = nil, cleanupOnly: Bool = false) async throws {
        let expires = BatchExpiry.expiresAt(batch.expiry, createdAt: submission.createdAt)
        let stamp = now()
        let purge: Bool = try writeDB { db in
            let stillAdmitted = try serverEntry.map { try self.serverBatches?.admitted(db, $0, forUpload: false) == true } ?? true
            let jobs = Set(try Int64.fetchAll(db, sql: "SELECT job_id FROM batch_member WHERE submission_id=? AND result_at IS NULL", arguments: [submission.id]))
            let marked = try Bool.fetchOne(db, sql: "SELECT purge_remote=1 FROM batch_submission WHERE id=?", arguments: [submission.id]) ?? false
            let forgotten = try cleanupOnly || !stillAdmitted || marked || ProcessingQueue.batchForgotten(db, jobs: jobs)
            try db.execute(sql: """
                UPDATE batch_submission SET state='open', batch_id=?, expires_at=?, xai_expires_at=?, missed_at=NULL, server_created=?, server_context=?,
                  purge_remote=CASE WHEN ? THEN 1 ELSE purge_remote END, error=CASE WHEN ? THEN 'purge' ELSE error END
                WHERE id=? AND state='creating'
                """, arguments: [batch.batchID, expires, batch.expiry.flatMap(BatchExpiry.instant), serverEntry != nil,
                                 try serverEntry.map { try JSONEncoder().encode($0) }, forgotten, forgotten, submission.id])
            guard db.changesCount == 1 else { return false }
            if let serverEntry { try ServerFirstRecapBatch.markSaved(db, serverEntry) }
            for duplicate in Set(duplicates).subtracting([batch.batchID]).sorted() {
                try db.execute(sql: "INSERT OR IGNORE INTO batch_duplicate(batch_id,submission_id,found_at) VALUES(?,?,?)",
                               arguments: [duplicate, submission.id, stamp])
            }
            return forgotten
        }
        note("batch_opened")
        try hook(.opened(submission.id))
        guard purge, let current = try load(submission.id) else { return }
        note("batch_forgotten_at_open")
        try await self.purge(current)
        if let after = try load(submission.id), ["open", "cancelling"].contains(after.state) { try await poll(after) }
    }

    // MARK: - Recovery (R73, R75)

    /// A submission left `creating` by an earlier pass or process. With no file id, the upload's
    /// fate is unknown: every file named `<name>.jsonl` is deleted, then the file goes up again.
    /// With a file id and no batch id, the create's fate is unknown: the batch list is read whole
    /// and matched by exact name; one match opens, two keep the earliest (by create time, then id)
    /// and cancel the rest; a miss is confirmed only by a second list 5 minutes after the first.
    /// Audit 2 #17: Claude and OpenRouter name a batch only once it has ended, so on them a lost
    /// create is never retried inside the 24-hour processing window, and a list that still shows
    /// a running batch that may be this one is not a miss. Inside the window the list can only find
    /// the batch early, so it is read on the poll cadence, not on every transport pass.
    private func recoverCreating(_ submission: Submission, poll: Bool) async throws {
        if wire.inline, submission.creates == 0 { try await create(submission); return }
        guard wire.inline || submission.fileID != nil else {
            let filename = "\(submission.name).jsonl"
            var token: String?
            var found: [String] = []
            repeat {
                let data = try await call { try XAIBatchWire.listFiles(key: $0, token: token) }
                guard let page = XAIBatchWire.fileList(data) else { throw CallFailed() }
                found += page.files.filter { $0.filename == filename }.map(\.id)
                token = page.next
            } while token != nil
            for id in found {
                do { _ = try await call { try XAIBatchWire.deleteFile(key: $0, id: id) } }
                catch let refused as Refused where refused.status == 404 {}
            }
            try await upload(submission)
            return
        }
        let before = now()
        let waiting = wire.inline && submission.lastCreateAt.map { before < $0 + BatchExpiry.defaultLife + Self.missWindow } == true
        if waiting && !poll { return }
        let listed = try await listedBatches(since: submission.createdAt - BatchExpiry.defaultLife)
        let matches = listed.batches.filter { $0.name == submission.name }
        let stamp = now()
        if matches.isEmpty {
            // Claude's and OpenRouter's lists have no name or custom ids until results are
            // available. Two list misses while it is processing prove nothing. Wait out the
            // 24-hour processing window before retrying an ambiguous create, including after relaunch.
            if waiting { return }
            // A batch still running, not known to be another submission's, may be this one: its
            // name shows once it ends. Not a miss, and the two-list window starts again.
            if listed.running {
                try writeDB { db in
                    try db.execute(sql: "UPDATE batch_submission SET missed_at=NULL WHERE id=?", arguments: [submission.id])
                }
                return
            }
            if let missed = submission.missedAt, stamp - missed >= Self.missWindow {
                note("batch_not_created")
                try await create(submission)
            } else if submission.missedAt == nil {
                try writeDB { db in
                    try db.execute(sql: "UPDATE batch_submission SET missed_at=? WHERE id=? AND missed_at IS NULL", arguments: [stamp, submission.id])
                }
            }
            return
        }
        // Muse New 3: pages may overlap while creates land, so one batch can be listed twice. One
        // entry per batch id, or the kept batch would be registered as its own duplicate and cancelled.
        var seen = Set<String>()
        let unique = matches.filter { seen.insert($0.batchID).inserted }
        let sorted = unique.sorted { ($0.createTime ?? .max, $0.batchID) < ($1.createTime ?? .max, $1.batchID) }
        // The duplicates are saved with the open (Codex 2, Muse 2), then cancelled until acknowledged.
        try await open(submission, sorted[0], duplicates: sorted.dropFirst().map(\.batchID))
        if sorted.count > 1 {
            note("batch_duplicate")
            try await collectDuplicates(poll: false)
        }
    }

    /// R73 after the name is settled (P9 fix 3, Codex P1). Each create request may have made a
    /// batch; two list misses only allow another create, they do not prove the earlier one made
    /// nothing. So while a submission has sent more creates than batches it knows (`unreconciled`),
    /// in any state past `creating` (collected included, across relaunches), every poll reads the
    /// whole batch list. Each batch under its name that is neither the kept one nor a known
    /// duplicate is registered as a duplicate in one transaction; `collectDuplicates` then cancels
    /// it and collects its lines for cost only (fix 2's rules).
    /// R149: the reconcile ends when every create is matched, or after a full list that started
    /// seven days after the last create and registered no new batch for this submission. An
    /// observed expiry window cannot bound a hidden batch's lifetime. This bound ends listing
    /// only; it never settles or replays a known paid batch.
    private func reconcile() async throws {
        let owed = try readDB { try Row.fetchAll($0, sql: "SELECT * FROM batch_submission WHERE \(Self.unreconciled) ORDER BY id").map(Submission.init) }
        guard !owed.isEmpty else { return }
        // One list per provider, and per Claude account (each account sees only its own batches).
        var groups: [String: [Submission]] = [:], order: [String] = []
        for submission in owed {
            try selectWire(submission.id)
            let group = wire.provider.rawValue + (wire.claude ? "|" + claudeAccount : "")
            if groups[group] == nil { order.append(group) }
            groups[group, default: []].append(submission)
        }
        for group in order {
            guard let members = groups[group], let first = members.first else { continue }
            try selectWire(first.id)
            try await reconcile(members)
        }
    }

    private func reconcile(_ owed: [Submission]) async throws {
        let started = now()
        let listed = try await listedBatches(since: owed.map(\.createdAt).min().map { $0 - BatchExpiry.defaultLife }).batches
        let stamp = now()
        let found: Int = try writeDB { db in
            var found = 0
            for submission in owed {
                var registered = 0
                var known = Set(try String.fetchAll(db, sql: "SELECT batch_id FROM batch_duplicate WHERE submission_id=?", arguments: [submission.id]))
                if let kept = submission.batchID { known.insert(kept) }
                for batch in listed where batch.name == submission.name && known.insert(batch.batchID).inserted {
                    try db.execute(sql: "INSERT OR IGNORE INTO batch_duplicate(batch_id,submission_id,found_at) VALUES(?,?,?)",
                                   arguments: [batch.batchID, submission.id, stamp])
                    registered += db.changesCount
                }
                found += registered
                if let last = submission.lastCreateAt {
                    try db.execute(sql: "UPDATE batch_submission SET reconcile_until=? WHERE id=?",
                                   arguments: [last + Self.reconcileWindow, submission.id])
                }
                if registered == 0 {
                    try db.execute(sql: """
                        UPDATE batch_submission SET reconciled_at=? WHERE id=? AND reconciled_at IS NULL AND reconcile_until IS NOT NULL AND reconcile_until<=?
                        """, arguments: [stamp, submission.id, started])
                }
            }
            return found
        }
        if found > 0 { note("batch_duplicate_reconciled") }
    }

    /// The provider's whole batch list, with each batch's name where the list can tell it.
    /// Audit 2 #17: on Claude and OpenRouter, a batch created before `since` cannot be one the
    /// caller asks about and is skipped unread. Claude keeps results for 29 days while the batch
    /// stays listed, so reading an old one's results failed the whole list on every pass and left
    /// a lost create stuck in `creating`. `running` is true when a batch that has not ended (so has
    /// no name yet) is listed and is not one this app already knows.
    private func listedBatches(since: Int64? = nil) async throws -> (batches: [XAIBatchWire.Batch], running: Bool) {
        var token: String?
        var batches: [XAIBatchWire.Batch] = []
        var running = false
        let known: Set<String> = try wire.inline ? Set(readDB { try String.fetchAll($0, sql: """
            SELECT batch_id FROM batch_submission WHERE batch_id IS NOT NULL UNION SELECT batch_id FROM batch_duplicate
            """) }) : []
        func old(_ created: Int64?) -> Bool { since.map { cutoff in created.map { $0 < cutoff } ?? false } ?? false }
        repeat {
            let data = try await call { try wire.list(key: $0, token: token) }
            if wire.claude {
                // No name in a list: an ended batch's custom ids name the submission that made it.
                guard let page = AnthropicBatchWire.listPage(data) else { throw CallFailed() }
                for item in page.batches {
                    guard let batch = AnthropicBatchWire.batch(item), !old(batch.createTime) else { continue }
                    guard AnthropicBatchWire.ended(item) else {
                        if !known.contains(batch.batchID) { running = true }
                        continue
                    }
                    let results = try await call { try AnthropicBatchWire.results(key: $0, id: batch.batchID) }
                    guard let lines = AnthropicBatchWire.page(results)?.lines, let first = lines.first else { continue }
                    let name = try readDB { try String.fetchOne($0, sql: """
                        SELECT s.name FROM batch_member bm JOIN batch_submission s ON s.id=bm.submission_id WHERE bm.custom_id=? ORDER BY s.id DESC LIMIT 1
                        """, arguments: [first.customID]) }
                    batches.append(.init(batchID: batch.batchID, name: name, createTime: batch.createTime, expiry: batch.expiry,
                                         numRequests: batch.numRequests, numPending: batch.numPending, cancelledByXAI: false))
                }
                token = page.next
            } else if wire.inline {
                guard let root = XAIBatchWire.json(data), let list = root["data"]?.array else { throw CallFailed() }
                for item in list {
                    guard let id = item["id"]?.string, !old(item["created_at"].flatMap(BatchExpiry.instant)) else { continue }
                    guard OpenRouterBatchWire.terminal.contains(item["status"]?.string ?? "") else {
                        if !known.contains(id) { running = true }
                        continue
                    }
                    let read = try await call { try wire.get(key: $0, id: id) }
                    if let batch = wire.batch(read) { batches.append(batch) }
                }
                if root["has_more"] == .bool(true) {
                    guard let next = root["last_id"]?.string, next != token else { throw CallFailed() }
                    token = next
                } else { token = nil }
            } else {
                guard let page = XAIBatchWire.batchList(data) else { throw CallFailed() }
                batches += page.batches; token = page.next
            }
        } while token != nil
        return (batches, running)
    }

    /// R73 and R74 for duplicates (P9 fix 2; Codex 4, Muse New 2). Every duplicate not yet settled:
    /// - its cancel is sent until xAI accepts it. A 2xx means "requested" (`cancelled_at`), not done;
    ///   any refusal, a 404 included (fix 3: the batch was listed, so a 404 may be lag), is tried
    ///   again at the next pass, like a transient failure;
    /// - it is read on the poll cadence, and right after its cancel is accepted: a GET, then every
    ///   result page, each line's charge recorded once in `batch_duplicate_line` (the ledger and the
    ///   unknown-cost count include it). Its output is never applied;
    /// - it is settled only when that GET showed nothing pending (cancelled, or `num_requests > 0`,
    ///   R74), xAI cancelled it, or its reported expiry passed (R149), with every page read; or on a confirmed 404 on the batch, after
    ///   its result pages were tried (`goneConfirmed`, fix 3). A failed GET or page is tried again;
    ///   nothing is assumed.
    private func collectDuplicates(poll: Bool) async throws {
        let pending = try readDB {
            try Row.fetchAll($0, sql: "SELECT batch_id,submission_id,found_at,cancelled_at FROM batch_duplicate WHERE settled_at IS NULL ORDER BY found_at,batch_id")
        }
        for row in pending {
            let id: String = row["batch_id"]
            try selectWire(row["submission_id"])
            var requested = false
            if (row["cancelled_at"] as Int64?) == nil {
                do {
                    if wire.cancels { _ = try await call { try wire.cancel(key: $0, id: id) } }
                    try writeDB { db in
                        try db.execute(sql: "UPDATE batch_duplicate SET cancelled_at=? WHERE batch_id=? AND cancelled_at IS NULL", arguments: [self.now(), id])
                    }
                    note("batch_duplicate_cancel_requested")
                    requested = true
                } catch let refused as Refused { note("batch_duplicate_refused_\(refused.status)") }
                catch is CallFailed { note("batch_duplicate_cancel_failed") }
            }
            guard poll || requested else { continue }
            try await collectDuplicate(id, submission: row["submission_id"], found: row["found_at"])
        }
    }

    private func collectDuplicate(_ id: String, submission: Int64, found: Int64) async throws {
        let status = try await self.status(id)
        let stamp = now()
        let requested = try readDB { try Bool.fetchOne($0, sql: "SELECT cancelled_at IS NOT NULL FROM batch_duplicate WHERE batch_id=?", arguments: [id]) } ?? false
        let batch: XAIBatchWire.Batch
        switch status {
        case .gone:
            // Fix 3 (Muse New B): the result pages first, so lines it finished are charged; then it
            // is settled only when the 404 is confirmed.
            let confirmed = try goneConfirmed("batch_duplicate", "batch_id", id, at: stamp)
            do { try await readDuplicateResults(id, submission: submission, found: found) }
            catch is CallFailed { note("batch_duplicate_results_failed"); return }
            catch is Refused { note("batch_duplicate_results_refused") }
            if confirmed { try settleDuplicate(id) } else { note("batch_duplicate_gone_unconfirmed") }
            return
        case .unavailable: note("batch_duplicate_status_unavailable"); return
        case .batch(let read):
            batch = read
            try noteRead("batch_duplicate", "batch_id", id, read,
                         done: read.cancelledByXAI || (read.numPending == 0 && (requested || (read.numRequests ?? 0) > 0)), at: stamp)
        }
        do { try await readDuplicateResults(id, submission: submission, found: found) }
        catch is CallFailed { note("batch_duplicate_results_failed"); return }
        catch is Refused { note("batch_duplicate_results_refused"); return }
        let expired = batch.expiry.flatMap(BatchExpiry.instant).map { stamp >= $0 } ?? false
        if batch.cancelledByXAI || expired || (batch.numPending == 0 && (requested || (batch.numRequests ?? 0) > 0)) {
            try await deleteFinishedInline(id)
            try settleDuplicate(id)
        }
    }

    /// Every result page of a duplicate, each line's charge recorded once; its output never applied.
    private func readDuplicateResults(_ id: String, submission: Int64, found: Int64) async throws {
        var token: String?
        repeat {
            let data = try await resultData(id, token: token)
            guard let page = wire.page(data) else { throw CallFailed() }
            for (customID, line) in page.lines {
                try writeDB { db in try Self.recordDuplicateLine(db, batch: id, submission: submission, customID: customID, line: line, at: found, provider: self.wire.provider) }
            }
            token = page.next
        } while token != nil
    }

    /// One duplicate line's usage and charge, priced as the member it repeats (the same custom id
    /// in the kept submission), recorded once per batch and line. A line that cannot be priced is
    /// recorded with its cost unknown, so it counts as such.
    static func recordDuplicateLine(_ db: Database, batch: String, submission: Int64, customID: String, line: ProviderJSON, at started: Int64, provider: ProcessingProvider = .xai) throws {
        var usage = ProviderUsage(), cost = ProviderCost.unknown
        if let member = try Row.fetchOne(db, sql: """
            SELECT j.model,j.kind FROM batch_member bm JOIN job j ON j.id=bm.job_id WHERE bm.submission_id=? AND bm.custom_id=?
            """, arguments: [submission, customID]),
           case .body(let result, _) = BatchWire(provider: provider).parse(line, model: member["model"], kind: ProcessingRequestKind(rawValue: member["kind"]) ?? .extract) {
            switch result {
            case .success(let r): usage = r.usage; cost = r.cost
            case .failure(let f): usage = f.usage; cost = f.cost
            }
        }
        try db.execute(sql: """
            INSERT OR IGNORE INTO batch_duplicate_line(batch_id,custom_id,started_at,input_tokens,cached_tokens,output_tokens,reasoning_tokens,cost_microusd,cost_source)
            VALUES(?,?,?,?,?,?,?,?,?)
            """, arguments: [batch, customID, started, usage.inputTokens, usage.cachedTokens, usage.outputTokens, usage.reasoningTokens, cost.microUSD, cost.source.rawValue])
    }

    private func settleDuplicate(_ id: String) throws {
        try writeDB { db in try db.execute(sql: "UPDATE batch_duplicate SET settled_at=? WHERE batch_id=? AND settled_at IS NULL", arguments: [self.now(), id]) }
        note("batch_duplicate_settled")
    }

    /// R75: the remote file is deleted until the delete is acknowledged (404 counts: it is gone).
    private func deleteRemote(_ submission: Submission) async throws {
        guard let fileID = submission.fileID, submission.fileDeletedAt == nil else { return }
        do { _ = try await call { try XAIBatchWire.deleteFile(key: $0, id: fileID) } }
        catch let refused as Refused where refused.status == 404 {}
        try writeDB { db in
            try db.execute(sql: "UPDATE batch_submission SET file_deleted_at=? WHERE id=? AND input_file_id=?", arguments: [self.now(), submission.id, fileID])
        }
        note("batch_file_deleted")
        try hook(.deleted(submission.id))
    }

    /// R76: a forgotten member's submission is cancelled (when open) and its file deleted now;
    /// its other members keep their own route (`purge` in `error`, settled without going live).
    /// The mark clears once nothing remote is left to do.
    /// Neither the cancel nor the delete waits for the other (Claude C8): a cancel that fails
    /// transiently or is refused (fix 3) is tried again at the next pass (the mark stays while the batch is `open`), and
    /// the forgotten file is deleted and the batch polled meanwhile.
    private func purge(_ submission: Submission) async throws {
        if ["open", "cancelling"].contains(submission.state), let batchID = submission.batchID {
            try writeDB { db in
                try db.execute(sql: "UPDATE batch_submission SET error='purge' WHERE id=? AND state IN ('open','cancelling')", arguments: [submission.id])
            }
            if submission.state == "open" {
                // Fix 3 (Codex P2, Muse New C): only a 2xx is an acknowledgement. Any refusal, like a
                // transient failure, leaves the batch `open` with its mark, so the cancel is sent again.
                var acknowledged = true
                do { if wire.cancels { _ = try await call { try wire.cancel(key: $0, id: batchID) } } }
                catch let refused as Refused { acknowledged = false; note("batch_purge_cancel_refused_\(refused.status)") }
                catch is CallFailed { acknowledged = false; note("batch_purge_cancel_failed") }
                if acknowledged {
                    try writeDB { db in
                        try db.execute(sql: "UPDATE batch_submission SET state='cancelling' WHERE id=? AND state='open'", arguments: [submission.id])
                    }
                    note("batch_purge_cancelled")
                    try hook(.cancelled(submission.id))
                }
            }
        }
        if let current = try load(submission.id) {
            do { try await deleteRemote(current) } catch is CallFailed { note("batch_purge_delete_failed") }
        }
        try writeDB { db in
            try db.execute(sql: """
                UPDATE batch_submission SET purge_remote=0 WHERE id=? AND (input_file_id IS NULL OR file_deleted_at IS NOT NULL)
                  AND (state IN ('cancelling','collected','cancelled_by_xai') OR (state='creating' AND input_file_id IS NULL))
                """, arguments: [submission.id])
        }
    }

    // MARK: - Polling (batch steps 4 to 7)

    /// What one batch GET established (P9 fix 2, Codex 3). A 404 is `gone`, which fix 3 settles on
    /// only once confirmed (`goneConfirmed`); a transient failure, another refusal or a body that
    /// does not parse proves nothing, so it is retried.
    private enum Status { case batch(XAIBatchWire.Batch), gone, unavailable }

    private func status(_ batchID: String) async throws -> Status {
        do {
            let data = try await call { try wire.get(key: $0, id: batchID) }
            if wire.inline { inlineReads[batchID] = data }
            guard let batch = wire.batch(data) else {
                BackgroundRetryDiagnostics.recordMalformedResponse("provider_batch_status")
                return .unavailable
            }
            return .batch(batch)
        } catch let refused as Refused where refused.status == 404 || (wire.inline && refused.status == 410) { return .gone }
        catch is Refused { return .unavailable }
        catch is CallFailed { return .unavailable }
    }

    /// P9 fix 3 (Muse New B): a good read of a submission's or a duplicate's batch clears an
    /// unconfirmed 404 and keeps what xAI reported: its expiry, and when it first showed the batch
    /// finished (`done`). `table` and `key` are this file's constants, never input.
    private func noteRead(_ table: String, _ key: String, _ id: any DatabaseValueConvertible, _ batch: XAIBatchWire.Batch, done: Bool, at stamp: Int64) throws {
        let expiry = batch.expiry.flatMap(BatchExpiry.instant)
        try writeDB { db in
            try db.execute(sql: """
                UPDATE \(table) SET gone_at=NULL, xai_expires_at=COALESCE(?,xai_expires_at),
                  xai_done_at=CASE WHEN ? THEN COALESCE(xai_done_at,?) ELSE xai_done_at END WHERE \(key)=?
                """, arguments: [expiry, done, stamp, id])
        }
    }

    /// P9 fix 3 (Muse New B): whether a 404 on a batch known to exist (a create response or a list
    /// showed it) is confirmed absence. Yes when xAI already showed it finished, when the expiry xAI
    /// reported has passed, or when the first 404 since the last good read was at least R73's
    /// `missWindow` ago. Otherwise the first 404 is noted and nothing settles: a read that lags a
    /// create, or a moment's inconsistency, never sends paid members live.
    private func goneConfirmed(_ table: String, _ key: String, _ id: any DatabaseValueConvertible, at stamp: Int64) throws -> Bool {
        try writeDB { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT gone_at,xai_expires_at,xai_done_at FROM \(table) WHERE \(key)=?", arguments: [id]) else { return false }
            if (row["xai_done_at"] as Int64?) != nil { return true }
            if let expiry = row["xai_expires_at"] as Int64?, stamp >= expiry { return true }
            if let first = row["gone_at"] as Int64? { return stamp - first >= Self.missWindow }
            try db.execute(sql: "UPDATE \(table) SET gone_at=? WHERE \(key)=?", arguments: [stamp, id])
            return false
        }
    }

    /// One read of the batch. Its expiry is saved and used from here on (R70, Codex 3 of round 1).
    /// Open at its deadline or its end, it is cancelled first, whatever the GET or the results
    /// read says (fix 2, Codex 2): a failed read never keeps a paid batch running. Then every
    /// result line ready so far is read (Codex 5 of round 1); a failed read ends the poll and is
    /// tried again, never swallowed (Codex 4 of round 1, fix 2 Codex 3). The batch settles, and
    /// members with no line go live, only on what xAI itself shows (R74, fix 2 Codex 3):
    /// - nothing pending (`num_requests > 0`, or a cancelled batch) with every page read;
    /// - xAI cancelled it (the route pauses, R71), every page read;
    /// - the expiry xAI reports in this very response has passed, every page read;
    /// - a confirmed 404 on the batch (fix 3), after its result pages were tried, so lines it
    ///   finished are applied or charged first.
    /// A local timer alone (the end, a grace) never sends anything live: a failed GET is not
    /// "gone", and a batch still pending before its reported expiry may still finish and bill.
    private func poll(_ given: Submission) async throws {
        guard let batchID = given.batchID else { return }
        var submission = given
        let status = try await self.status(batchID)
        let stamp = now()
        var reportedExpiry: Int64?
        var gone = false
        switch status {
        case .batch(let batch):
            if let expiry = batch.expiry.flatMap(BatchExpiry.instant) {
                reportedExpiry = expiry
                if expiry != submission.expiresAt {
                    try writeDB { db in try db.execute(sql: "UPDATE batch_submission SET expires_at=? WHERE id=?", arguments: [expiry, submission.id]) }
                    if let fresh = try load(submission.id) { submission = fresh }
                }
            }
            try noteRead("batch_submission", "id", submission.id, batch,
                         done: batch.cancelledByXAI || (batch.numPending == 0 && (submission.state == "cancelling" || (batch.numRequests ?? 0) > 0)), at: stamp)
        case .gone:
            gone = try goneConfirmed("batch_submission", "id", submission.id, at: stamp)
        case .unavailable:
            break
        }
        if submission.state == "open", stamp >= submission.deadline || stamp >= submission.end {
            var finished = false
            switch status {
            case .batch(let batch): finished = batch.cancelledByXAI || (batch.numPending == 0 && (batch.numRequests ?? 0) > 0)
            case .gone: finished = gone
            case .unavailable: break
            }
            if !finished {
                // A transient failure or a refusal leaves the batch `open`; the next pass cancels again.
                do { try await cancelBatch(submission, batchID, code: stamp >= submission.end ? "abandoned" : "deadline") }
                catch is CallFailed { note("batch_cancel_failed") }
                if let fresh = try load(submission.id) { submission = fresh }
            }
        }
        let batch: XAIBatchWire.Batch
        switch status {
        case .unavailable:
            note("batch_status_unavailable")
            return
        case .gone:
            // Fix 3 (Muse New B): the result pages first, so lines finished before the 404 are
            // applied or charged; a transient page failure waits, a refused one is past reading.
            do { try await readResults(submission, batchID) }
            catch is CallFailed { note("batch_results_failed"); return }
            catch is Refused { note("batch_results_refused") }
            guard gone else { note("batch_gone_unconfirmed"); return }
            note("batch_gone")
            try finish(submission, state: "collected", error: submission.error == "purge" ? nil : "gone", live: submission.error != "purge")
            return
        case .batch(let read): batch = read
        }
        do { try await readResults(submission, batchID) }
        catch is CallFailed { note("batch_results_failed"); return }
        catch is Refused { note("batch_results_refused"); return }
        if batch.cancelledByXAI {
            note("batch_xai_cancelled")
            route.pause()
            try finish(submission, state: "cancelled_by_xai", error: "xai_cancelled", live: true)
            return
        }
        if batch.numPending == 0 && (submission.state == "cancelling" || (batch.numRequests ?? 0) > 0) {
            try await deleteFinishedInline(batchID)
            try finish(submission, state: "collected", error: nil, live: submission.error != "purge")
            return
        }
        if let reportedExpiry, stamp >= reportedExpiry {
            note("batch_expired")
            try finish(submission, state: "collected", error: submission.error == "purge" ? nil : "expired", live: submission.error != "purge")
        }
    }

    /// R70, R74: the cancel, then `cancelling` with its reason. Only a 2xx counts (fix 3, Codex P2,
    /// Muse New C): any refusal, a 404 included, leaves the batch `open` and due, so the next pass
    /// sends the cancel again; a confirmed 404 on the batch (`goneConfirmed`) settles it instead.
    private func cancelBatch(_ submission: Submission, _ batchID: String, code: String) async throws {
        do { if wire.cancels { _ = try await call { try wire.cancel(key: $0, id: batchID) } } }
        catch let refused as Refused { note("batch_cancel_refused_\(refused.status)"); return }
        try writeDB { db in
            try db.execute(sql: "UPDATE batch_submission SET state='cancelling', error=COALESCE(error,?) WHERE id=? AND state='open'",
                           arguments: [code, submission.id])
        }
        note("batch_\(code)_cancelled")
        try hook(.cancelled(submission.id))
    }

    /// Every results page, each line in its own transaction (re-reads are harmless).
    private func readResults(_ submission: Submission, _ batchID: String) async throws {
        var token: String?
        repeat {
            let data = try await resultData(batchID, token: token)
            guard let page = wire.page(data) else { throw CallFailed() }
            for (customID, line) in page.lines {
                let stamp = now()
                var mayPublish = false
                if submission.serverCreated, let serverBatches {
                    mayPublish = try await serverBatches.mayPublish(submission: submission.id, customID: customID)
                }
                let receipt: ProcessingQueue.Receipt = try writeDB { db in
                    guard let row = try Row.fetchOne(db, sql: """
                        SELECT j.model,j.kind FROM batch_member bm JOIN job j ON j.id=bm.job_id WHERE bm.submission_id=? AND bm.custom_id=?
                        """, arguments: [submission.id, customID]) else { return .ignored }
                    let kind = ProcessingRequestKind(rawValue: row["kind"]) ?? .extract
                    let outcome = self.wire.claude
                        ? AnthropicBatchWire.parse(line, model: row["model"], kind: kind, account: self.claudeAccount)
                        : self.wire.parse(line, model: row["model"], kind: kind)
                    return try self.queue.receiveBatch(db, submission: submission.id, customID: customID, outcome: outcome,
                                                       now: stamp, serverContextChecked: mayPublish)
                }
                if receipt != .ignored { changed = true }
                try hook(.stored(submission.id, customID))
            }
            token = page.next
        } while token != nil
    }

    /// The submission's last state, and every member with no handled line settled (counted).
    private func deleteFinishedInline(_ batchID: String) async throws {
        guard wire.inline, !wire.claude else { inlineReads[batchID] = nil; return }
        do { _ = try await call { try OpenRouterBatchWire.request("DELETE", id: batchID, key: $0) } }
        catch let refused as Refused where refused.status == 404 || refused.status == 410 {}
        inlineReads[batchID] = nil
    }

    private func resultData(_ id: String, token: String?) async throws -> Data {
        if wire.claude {
            // Claude's results are a separate JSONL download, there only once the batch ended.
            let read: Data
            if let data = inlineReads[id] { read = data } else { read = try await call { try wire.get(key: $0, id: id) } }
            guard let root = XAIBatchWire.json(read), AnthropicBatchWire.ended(root) else { return Data() }
            return try await call { try AnthropicBatchWire.results(key: $0, id: id) }
        }
        if wire.inline {
            if let data = inlineReads[id] { return data }
            return try await call { try wire.get(key: $0, id: id) }
        }
        return try await call { try XAIBatchWire.results(key: $0, id: id, token: token) }
    }

    /// Cancel stops waiting; OpenRouter has no remote cancel (xAI and Claude do). Later passes still apply its results.
    func cancel(_ id: Int64) async throws {
        _ = try await perform(.cancel(id))
    }

    private func runCancel(_ id: Int64) async throws {
        guard let submission = try load(id), let batchID = submission.batchID,
              ["open", "cancelling"].contains(submission.state) else { return }
        try selectWire(id)
        try await cancelBatch(submission, batchID, code: "cancelled")
        pollRequested = true
        if wire.cancels { try await poll(try load(id) ?? submission) }
    }

    private func finish(_ submission: Submission, state: String, error: String?, live: Bool) throws {
        try writeDB { db in
            try db.execute(sql: "UPDATE batch_submission SET state=?, error=COALESCE(?,error) WHERE id=?", arguments: [state, error, submission.id])
            try self.queue.settleBatch(db, submission: submission.id, live: live, now: self.now())
        }
        changed = true
        note("batch_\(state)")
    }

    // MARK: - Local files (R133)

    /// `tmp/batch` exists and neither it nor `tmp` is a link.
    private func prepareFolder() throws {
        switch ProcessingForget.pathSafety(base: tmp, components: ["batch"], checkLast: true) {
        case .safe: return
        case .unsafe: throw CocoaError(.fileWriteNoPermission)
        case .missing:
            try FileManager.default.createDirectory(at: batchFolder, withIntermediateDirectories: true)
            guard ProcessingForget.pathSafety(base: tmp, components: ["batch"], checkLast: true) == .safe else { throw CocoaError(.fileWriteNoPermission) }
        }
    }
    private func removeLocal(_ url: URL) {
        guard ProcessingForget.pathSafety(base: tmp, components: ["batch", url.lastPathComponent], checkLast: false) == .safe else { return }
        try? FileManager.default.removeItem(at: url)
    }
    /// Launch: every file left in `tmp/batch` goes (each is rebuilt from the database when needed).
    private func sweepLocal() {
        guard ProcessingForget.pathSafety(base: tmp, components: ["batch"], checkLast: true) == .safe else { return }
        for file in (try? FileManager.default.contentsOfDirectory(at: batchFolder, includingPropertiesForKeys: nil)) ?? [] { removeLocal(file) }
    }
}

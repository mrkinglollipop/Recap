import CryptoKit
import Foundation
import GRDB

/// Flow 5 queueing, shared by the conversation builder and a settings change (R28, R53).
/// A generation (every part of one request) is queued, revived and superseded as a whole.
/// Rollups (P8) use the same path with kind `day` or `week` and their own settings
/// (`JobSettings.forKind`); the default kind keeps every extraction key and row as it was.
enum ExtractionJobs {
    /// A correction must not strand the first recap at the preceding transcript revision. Replace
    /// only unpublished automatic work; published recaps remain write-once until Update or Redo.
    static func replacePendingFirstRecap(_ db: Database, conversation: Int64, now: Int64) throws {
        let target = String(conversation)
        guard try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [target]) == true,
              let row = try Row.fetchOne(db, sql: """
                SELECT generation,provider,model,effort,prompt_version,schema_version
                FROM job WHERE kind='extract' AND target=? AND desired=1
                  AND state IN ('queued','sending','batched','received') ORDER BY id DESC LIMIT 1
                """, arguments: [target]) else { return }
        let generation: String = row["generation"]
        try db.execute(sql: "UPDATE job SET desired=0 WHERE generation=?", arguments: [generation])
        try supersedeUnsent(db, where: "generation=?", arguments: [generation], now: now)
        let revision = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation])!
        let settings = ConversationBuilder.JobSettings(provider: row["provider"], model: row["model"], effort: row["effort"],
                                                       promptVersion: row["prompt_version"], schemaVersion: row["schema_version"])
        try queue(db, target: target, rev: revision, reason: "new", settings: settings, now: now)
    }
    static let deviceOwnerUpdateFailure = "device_update_failed"
    static let deviceWriteFailure = "device_write_failed"

    static func queueOwnerUpdate(_ db: Database, conversation: Int64, settings: ConversationBuilder.JobSettings, now: Int64) throws {
        guard try Bool.fetchOne(db, sql: "SELECT update_hint IS NOT NULL FROM conversation WHERE id=?", arguments: [conversation]) == true else { return }
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND reason='owner_update'
              AND desired=1 AND state!='superseded' AND NOT (state='failed' AND error IS ?))
            """, arguments: [String(conversation), deviceOwnerUpdateFailure]) == false else { return }
        try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation])
        let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation])!
        try queue(db, target: String(conversation), rev: rev, reason: "owner_update", settings: settings, now: now)
    }

    /// The device answered Update recap, not a separately requested Improve or a cloud call already underway.
    static func finishDeviceOwnerUpdate(_ db: Database, generation: String, run: Int64, now: Int64) throws {
        guard try !updateHasActiveCloudCall(db, generation: generation),
              try !updateHasExplicitImprove(db, generation: generation) else { return }
        try supersedeUnsent(db, where: "generation=?", arguments: [generation], now: now)
        // Keep the completed request for history without reserving the cloud key. An explicit
        // Improve can still ask for the same model at this same revision.
        let suffix = ":device-done:\(run)"
        try db.execute(sql: """
            UPDATE job SET job_key=job_key || ?,generation=generation || ?,desired=0,error=NULL,updated_at=?,
                           state=CASE WHEN part<=parts THEN 'done' ELSE state END
            WHERE generation=?
            """, arguments: [suffix, suffix, now, generation])
        try db.execute(sql: "UPDATE improve_member SET generation=generation || ? WHERE generation=?", arguments: [suffix, generation])
    }

    static func updateHasActiveCloudCall(_ db: Database, generation: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job WHERE generation=? AND state IN ('sending','batched','received'))
            """, arguments: [generation]) == true
    }

    static func updateHasExplicitImprove(_ db: Database, generation: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM improve_member m JOIN improve_run i ON i.id=m.run_id
                          WHERE m.generation=? AND i.cancelled_at IS NULL)
            """, arguments: [generation]) == true
    }

    static func queue(_ db: Database, kind: String = "extract", target: String, rev: Int64, reason: String,
                      settings: ConversationBuilder.JobSettings, now: Int64, route: String? = nil, contractRefresh: Bool = false,
                      ownerRequested: Bool = false) throws {
        if kind == "extract", !ownerRequested, !["improve", "owner_update", "combined", "ask"].contains(reason),
           try requiresOwnerRetry(db, target: target) { return }
        // WRITE1: a published conversation recap is write-once. Settings/model changes, upgrade
        // recovery, late audio, imports, and migration catch-up all converge here, so none can
        // accidentally buy a second extraction. Owner actions are deliberately explicit: Improve
        // and an update-hint acceptance have distinct reasons; structural actions whose legacy
        // reason is `late_audio` opt in at their call site.
        if kind == "extract", !ownerRequested, !["improve", "owner_update", "combined"].contains(reason),
           try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [target]) == true {
            return
        }
        // First recap: every extraction but a picked-model one (Improve, the wand, an Ask redo) runs on
        // the first-recap model. Rollup callers pass their derived settings.
        let settings = try ProcessingQueue.routed(db, kind: kind, reason: reason, target: target,
                                  kind == "extract" ? settings.forJob(kind: kind, reason: reason) : settings)
        let (key, generation) = ConversationBuilder.jobKeys(kind: kind, target: target, part: 1, inputRev: rev, settings: settings)
        // The first queued generation owns the selection, even while offline or unbuilt.
        if kind == "day" { _ = try RecapTemplates.dayOutline(db, key: target) }
        if let state = try String.fetchOne(db, sql: "SELECT state FROM job WHERE job_key=?", arguments: [key]) {
            // Returning to an existing generation brings every part back, whatever state part 1
            // is in: a sibling superseded while part 1 was in flight would otherwise never be sent
            // and the all-parts barrier would never pass (A→B→A). In-flight parts keep their open
            // attempt; their response is received into the desired generation again.
            if state != "done" { try revive(db, generation: generation, now: now) }
        } else {
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                VALUES(?,?,?,?,1,1,?,?,?,'queued',?,?,?,?,?,?,?)
                """, arguments: [key, generation, kind, target, rev, reason, route ?? (reason == "transcript_replaced" ? "batch" : "live"),
                                 settings.provider, settings.model, settings.effort, settings.promptVersion, settings.schemaVersion, now, now])
        }
        // SPK5: the conversation row is mutable. In particular, a model split retains its ID for
        // the left part and shortens its span. Preserve what this first recap actually covered so
        // a recap queued for the new right part can inherit the same speaker hold.
        if kind == "extract" {
            try db.execute(sql: """
                INSERT OR IGNORE INTO speaker_hold_job_span(job_id,start_time,end_time)
                  SELECT j.id,c.start_time,c.end_time FROM job j JOIN conversation c ON c.id=CAST(j.target AS INTEGER)
                   WHERE j.generation=? AND c.import_id IS NULL
                """, arguments: [generation])
        }
        try db.execute(sql: "UPDATE job SET contract_refresh=? WHERE generation=? AND contract_refresh!=?", arguments: [contractRefresh, generation, contractRefresh])
        // Completion order never overrides request order: every other unfinished generation of
        // the target stops being desired, and its parts not yet sent are never sent.
        try db.execute(sql: "UPDATE job SET desired=0 WHERE kind=? AND target=? AND generation!=? AND state!='done'", arguments: [kind, target, generation])
        try supersedeUnsent(db, where: "kind=? AND target=? AND generation!=?", arguments: [kind, target, generation], now: now)
    }

    static func requiresOwnerRetry(_ db: Database, target: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND desired=1 AND state='failed' AND error IN (?,?,?,?,?,?))
            """, arguments: [target, ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, ServerFirstRecapHandoff.Failure.expired.rawValue,
                             ServerFirstRecapHandoff.Failure.writerChanged.rawValue, ServerFirstRecapHandoff.Failure.writerUnconfirmed.rawValue,
                             ServerFirstRecapHandoff.Failure.notText.rawValue, deviceOwnerUpdateFailure]) == true
    }

    /// A superseded or failed generation comes back whole, never one part alone (R28, R53;
    /// P6-REPORT Fix 3, invariant 7). With no live part (none `sending` or `received`, none
    /// holding a body) every unfinished row, retired ones included, returns to `queued` unbuilt,
    /// so the next prepare builds the generation whole from one split. With a live part, only the
    /// parts 1..N that are not live come back: a superseded part was never kept and is filled in
    /// against the live parts' split; a failed part keeps its stored body, so a Retry resends the
    /// bytes of the split already sent. A part recorded with `applied = 0` loses that run so
    /// `run.job_id UNIQUE` lets it apply.
    static func revive(_ db: Database, generation: String, now: Int64) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id,part,parts,state,request_body IS NOT NULL AS built FROM job WHERE generation=? AND state!='done'
            """, arguments: [generation])
        let live = rows.contains { ["sending", "received"].contains($0["state"] as String) || ($0["built"] as Bool) }
        for row in rows where ["superseded", "failed"].contains(row["state"] as String) {
            let id: Int64 = row["id"]
            if live && (row["part"] as Int) > (row["parts"] as Int) { continue }
            try db.execute(sql: "DELETE FROM run WHERE job_id=? AND applied=0", arguments: [id])
            if !(row["built"] as Bool) {
                try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [id])
                try db.execute(sql: "UPDATE job SET output_cap=NULL, source_map=NULL, inputs_unknown=0 WHERE id=?", arguments: [id])
            }
            try db.execute(sql: """
                UPDATE job SET state='queued', desired=1, attempts=0, next_attempt_at=0, error=NULL, response_body=NULL, updated_at=?
                WHERE id=?
                """, arguments: [now, id])
        }
        try db.execute(sql: "UPDATE job SET desired=1 WHERE generation=? AND state!='done' AND (?=0 OR part<=parts)", arguments: [generation, live])
    }

    /// Jobs that will not be sent (`held`, `queued`, `failed`) of a generation that stopped being
    /// desired become `superseded`; their bodies and inputs go, since nothing of them will leave
    /// the phone (invariant 5).
    static func supersedeUnsent(_ db: Database, where clause: String, arguments: StatementArguments, now: Int64) throws {
        let ids = try Int64.fetchAll(db, sql: "SELECT id FROM job WHERE state IN ('held','queued','failed') AND " + clause, arguments: arguments)
        for id in ids {
            try ProcessingQueue.clearRecoveryHold(db, jobID: id)
            try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [id])
            try db.execute(sql: """
                UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL, response_body=NULL, inputs_unknown=0, updated_at=?
                WHERE id=?
                """, arguments: [now, id])
        }
        try ServerFirstRecapPolicy.prunePhoneOwnership(db)
    }
}

/// Where a pause is kept. A pause belongs to settings, not to a job: an auth or credit failure
/// pauses the provider; a missing model or a routing miss under `data_collection: "deny"`
/// pauses that model (flow 6, R78). Saving a key or choosing the model again clears it.
protocol ProcessingPausing: AnyObject {
    func pause(provider: ProcessingProvider, model: String) -> ProviderError?
    func pauseProvider(_ provider: ProcessingProvider, _ reason: ProviderError)
    func pauseModel(_ provider: ProcessingProvider, model: String, _ reason: ProviderError)
    func clearProvider(_ provider: ProcessingProvider)
    func clearModel(_ provider: ProcessingProvider, model: String)
    /// A missing key on this iPhone is not a refused key. It pauses like one, but the pause lifts automatically
    /// once a key is available again (iCloud Keychain delivers it, or the owner adds it).
    func pauseProviderForMissingKey(_ provider: ProcessingProvider)
    func pausedForMissingKey(_ provider: ProcessingProvider) -> Bool
    /// A plain refused-key pause becomes a missing-key pause when no key is left (so a key that later arrives lifts it).
    func markMissingKey(_ provider: ProcessingProvider)
    /// A refused-key pause stored by a build before this rule cannot be told from a missing-key one. When a key is
    /// here now, lift it once per provider (true = it was lifted): a key the provider still refuses costs nothing (a
    /// 401), pauses again and then stays; a key that arrived through iCloud Keychain sends with no tap.
    func liftLegacyAuthenticationOnce(_ provider: ProcessingProvider) -> Bool
}

extension ProcessingPausing {
    func pauseProviderForMissingKey(_ provider: ProcessingProvider) { pauseProvider(provider, .authentication) }
    func pausedForMissingKey(_ provider: ProcessingProvider) -> Bool { false }
    func markMissingKey(_ provider: ProcessingProvider) {}
    func liftLegacyAuthenticationOnce(_ provider: ProcessingProvider) -> Bool { false }
}

final class ProcessingPauseStore: ProcessingPausing {
    private let defaults: AccountSettings
    private let lock = NSLock()
    init(defaults: AccountSettings = .standard) { self.defaults = defaults }
    private static func code(_ error: ProviderError) -> String? {
        switch error {
        case .authentication: return "authentication"
        case .credits: return "credits"
        case .modelUnavailable: return "model_unavailable"
        case .dataCollectionDenied: return "data_collection_denied"
        default: return nil
        }
    }
    private static func error(_ code: String?) -> ProviderError? {
        switch code {
        case "authentication", missingKey: return .authentication
        case "credits": return .credits
        case "model_unavailable": return .modelUnavailable
        case "data_collection_denied": return .dataCollectionDenied
        default: return nil
        }
    }
    private static let missingKey = "missing_key"
    private func providerKey(_ provider: ProcessingProvider) -> String { "processing.pause.provider.\(provider.rawValue)" }
    private func modelKey(_ provider: ProcessingProvider, _ model: String) -> String { "processing.pause.model.\(provider.rawValue).\(model)" }
    func pause(provider: ProcessingProvider, model: String) -> ProviderError? {
        lock.lock(); defer { lock.unlock() }
        return Self.error(defaults.string(forKey: providerKey(provider))) ?? Self.error(defaults.string(forKey: modelKey(provider, model)))
    }
    func pauseProvider(_ provider: ProcessingProvider, _ reason: ProviderError) {
        lock.lock(); defer { lock.unlock() }
        if let code = Self.code(reason) { defaults.set(code, forKey: providerKey(provider)) }
    }
    func pauseModel(_ provider: ProcessingProvider, model: String, _ reason: ProviderError) {
        lock.lock(); defer { lock.unlock() }
        if let code = Self.code(reason) { defaults.set(code, forKey: modelKey(provider, model)) }
    }
    func pauseProviderForMissingKey(_ provider: ProcessingProvider) {
        lock.lock(); defer { lock.unlock() }
        defaults.set(Self.missingKey, forKey: providerKey(provider))
    }
    func pausedForMissingKey(_ provider: ProcessingProvider) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return defaults.string(forKey: providerKey(provider)) == Self.missingKey
    }
    func markMissingKey(_ provider: ProcessingProvider) {
        lock.lock(); defer { lock.unlock() }
        if defaults.string(forKey: providerKey(provider)) == "authentication" { defaults.set(Self.missingKey, forKey: providerKey(provider)) }
    }
    func liftLegacyAuthenticationOnce(_ provider: ProcessingProvider) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let marker = "processing.pause.legacyLifted.\(provider.rawValue)"
        guard defaults.string(forKey: providerKey(provider)) == "authentication", !defaults.bool(forKey: marker) else { return false }
        defaults.set(true, forKey: marker)
        defaults.removeObject(forKey: providerKey(provider))
        return true
    }
    func clearProvider(_ provider: ProcessingProvider) { lock.lock(); defer { lock.unlock() }; defaults.removeObject(forKey: providerKey(provider)) }
    func clearModel(_ provider: ProcessingProvider, model: String) { lock.lock(); defer { lock.unlock() }; defaults.removeObject(forKey: modelKey(provider, model)) }
}

/// Flows 2, 4 and 5 for live extraction: the request build with its input dependencies, the
/// attempt ledger, and apply. Every state change is one write transaction, so a kill between
/// any two leaves a state that `recover()` finishes (processing.md, Failure cases).
final class ProcessingQueue {
    struct Job {
        let id: Int64, key: String, generation: String, desired: Bool, kind: String, target: String
        let part: Int, parts: Int, inputRev: Int64, reason: String, route: String, state: String
        let provider: String, model: String, effort: String, promptVersion: Int, schemaVersion: Int
        let attempts: Int, nextAttemptAt: Int64, outputCap: Int?
        let contractRefresh: Bool
        let requestBody: Data?, sourceMap: String?, responseBody: Data?, error: String?
        /// When the job was queued; 0 when the row was read without it.
        let createdAt: Int64
        init(_ row: Row) {
            id = row["id"]; key = row["job_key"]; generation = row["generation"]; desired = row["desired"]
            kind = row["kind"]; target = row["target"]; part = row["part"]; parts = row["parts"]
            inputRev = row["input_rev"]; reason = row["reason"]; route = row["route"]; state = row["state"]
            provider = row["provider"]; model = row["model"]; effort = row["effort"]
            promptVersion = row["prompt_version"]; schemaVersion = row["schema_version"]
            contractRefresh = row["contract_refresh"]
            attempts = row["attempts"]; nextAttemptAt = row["next_attempt_at"]; outputCap = row["output_cap"]
            requestBody = row["request_body"]; sourceMap = row["source_map"]; responseBody = row["response_body"]; error = row["error"]
            createdAt = (row["created_at"] as Int64?) ?? 0
        }
    }
    /// What the transport needs to send one attempt. The key is not here: the transport reads it
    /// from the Keychain into a local and puts it only in the Authorization header.
    struct Prepared: Equatable {
        let jobID: Int64
        let attemptID: Int64
        let jobKey: String
        let provider: ProcessingProvider
        let model: String
        let body: Data
        let outputCap: Int
        /// The job's kind (P8): `receive` parses, validates and resizes by it.
        var kind: ProcessingRequestKind = .extract
    }
    enum Outcome: Equatable {
        case response(status: Int, data: Data, headers: [String: String])
        /// Never reached the provider (no connection): not counted (Failure cases: Offline).
        case offline
        /// Timed out or the connection dropped after bytes may have gone: counted, cost unknown.
        case lost
        /// Cancelled after the provider call started: cost is unknown and the attempt is counted.
        case cancelled
        /// The call was cut while Recap was off screen (iOS took back its background time, or suspended it
        /// and dropped the connection): the model never answered, so it is not counted and retries in 5 minutes.
        case interrupted
        /// Cancelled by the On-device Only switch: cost is unknown, but the owner deliberately
        /// stopped cloud processing, so the attempt does not consume the retry allowance.
        case cancelledByPrivacySwitch
        /// Cancelled before the provider call started: cost is unknown and the attempt is not counted.
        case cancelledBeforeSend
        /// The upload file could not be written (storage full): nothing left the phone, so the
        /// attempt closes as an error with no cost and the job waits a minute, not counted.
        case notSent
    }
    /// `drained`: a result of a generation that can no longer apply, recorded with `applied = 0`.
    /// `superseded`: an attempt of such a generation ended with no result; the job is stopped,
    /// never requeued (invariant 5).
    enum Receipt: Equatable { case received, drained, requeued, failed, probe, superseded, ignored }
    enum HostedReceiveOutcome: Equatable { case applied, discarded, invalidResult }
    /// The routing-miss retry count lives in `job.error` (no schema change): "<code>;routing=<n>",
    /// and the code `routing_probe` means the endpoints must be read before any resend (R78).
    struct Routing: Equatable { var retries: Int; var probe: Bool }
    /// Durable per-job history kept after the code in `job.error` (no schema change):
    /// "<code>;routing=<n>;malformed=<n>". Every write of a new code carries them, so a later
    /// offline, cancel or interrupted attempt cannot erase a retry limit (R67, R78).
    struct Marks: Equatable { var routing = 0; var malformed = 0; var interrupted = 0 }

    static let backoff: [Int64] = [60_000, 300_000, 1_800_000, 7_200_000, 43_200_000]
    static let maxAttempts = 5
    static let reprobeDelay: Int64 = 300_000
    static let offlineDelay: Int64 = 60_000
    static let interruptedDelay: Int64 = 300_000
    static let freeInterrupts = 2
    fileprivate static let recoveryHoldPrefix = "cnt12.recovery_hold."
    static let schemaName = "recap_extraction_v\(ExtractionContract.schemaVersion)"
    static let kinds: Set<String> = ["extract", "day", "week"]
    static func schemaName(_ kind: ProcessingRequestKind) -> String {
        kind == .extract ? schemaName : RollupContract.schemaName(kind.rawValue)
    }
    static var defaultUploads: URL { FileManager.default.temporaryDirectory.appendingPathComponent("processing", isDirectory: true) }

    let store: ProcessingStore
    let uploads: URL
    private let now: () -> Int64
    /// The queue's clock, for a caller that must order its own step against attempt times.
    func timestamp() -> Int64 { now() }
    private let makeUID: () -> String
    private let authorizeServerRecap: (Database, ServerFirstRecapHandoff) throws -> Bool
    /// R109: P6 may inject a model-specific estimator; nil keeps P5's default.
    var estimateTokens: ((String) -> Int)?
    /// The stored model snapshot whose reasoning metadata goes into the request (R80).
    var snapshot: (ProcessingProvider, String) -> ProviderModel?
    /// Crash tests: called inside the apply transaction just before it commits (`false`), and
    /// after the commit, before the upload file cleanup (`true`).
    var applyHook: (String, Bool) throws -> Void = { _, _ in }
    var readFirstRecapDiagnosticBackupKey: () -> Bool = { (try? KeyStore().contains(.openrouter)) == true }
    /// P18's hook: called with a day key after a transaction commits, when the day's due build
    /// applied (here) or the scheduler found the day current at its due time (decision 2). It may
    /// fire more than once for a day (decision 10); EveningRecap guards with `notified_at`.
    var onDayDue: ((String) -> Void)?
    /// P9: true while a provider's batch route is unusable, so its jobs go live (2 at a time, `pick`).
    /// Each job follows its own provider's route, not Improve With's (`BatchRouteState.isUsable(for:)`).
    var batchRouteLive: (ProcessingProvider) -> Bool = { (_: ProcessingProvider) -> Bool in false }
    /// True when the active hosted membership owns this job, so live hosted routing and personal
    /// batch admission agree on the same boundary.
    var isHostedOwned: ((Database, Job) -> Bool)? = nil
    /// P9 (flow 10): true while month-to-date spend, plus the micro-USD reserved for batch lines
    /// still uncosted in submissions in flight (`SpendHolds.inFlight`, fix 2) and those already
    /// chosen in the same `prepareBatch`, is over the threshold; read inside `prepare`. A nil
    /// reservation means some of that work cannot be estimated; the runtime's gate
    /// (`SpendLedger.over`) then reads as over and holds replacements (fix 3, fail closed).
    var holdReplacements: (Database, _ reservedMicroUSD: Int64?) throws -> Bool = { _, _ in false }
    /// P9, decision 10: the batch file caps (lines, file bytes, one line's bytes). Tests lower them.
    var batchCaps = (lines: 1_000, fileBytes: 48_000_000, lineBytes: 25_000_000)

    init(store: ProcessingStore, uploads: URL = ProcessingQueue.defaultUploads,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() },
         authorizeServerRecap: @escaping (Database, ServerFirstRecapHandoff) throws -> Bool = { db, entry in
             try ServerFirstRecapPolicy.allowsServer(db, entry: entry, keys: KeyStore())
         },
         snapshot: @escaping (ProcessingProvider, String) -> ProviderModel? = { provider, model in
             provider == .openrouter ? ProviderModel.storedSnapshot(model: model) : nil }) {
        self.store = store; self.uploads = uploads; self.now = now; self.makeUID = makeUID; self.snapshot = snapshot
        self.authorizeServerRecap = authorizeServerRecap
    }

    static func adapter(_ provider: ProcessingProvider) -> any ProviderAdapter {
        switch provider {
        case .xai: return XAIProviderAdapter()
        case .openrouter: return OpenRouterProviderAdapter()
        case .anthropic: return ClaudeProviderAdapter()
        case .openai: return OpenAIProviderAdapter()
        case .google: return GoogleProviderAdapter()
        case .ownModel: return OwnModelRejectedProvider()
        }
    }
    static func routing(_ error: String?) -> Routing {
        Routing(retries: marks(error).routing, probe: error?.split(separator: ";").first == "routing_probe")
    }
    static func marks(_ error: String?) -> Marks {
        var marks = Marks()
        for field in (error ?? "").split(separator: ";").dropFirst() {
            if field.hasPrefix("routing="), let n = Int(field.dropFirst(8)) { marks.routing = n }
            if field.hasPrefix("malformed="), let n = Int(field.dropFirst(10)) { marks.malformed = n }
            if field.hasPrefix("interrupted="), let n = Int(field.dropFirst(12)) { marks.interrupted = n }
        }
        return marks
    }
    private static func code(_ code: String, _ marks: Marks) -> String {
        var text = code
        if marks.routing > 0 { text += ";routing=\(marks.routing)" }
        if marks.malformed > 0 { text += ";malformed=\(marks.malformed)" }
        if marks.interrupted > 0 { text += ";interrupted=\(marks.interrupted)" }
        return text
    }

    func job(id: Int64) throws -> Job? { try store.database.queue.read { try Self.job($0, id: id) } }
    private static func job(_ db: Database, id: Int64) throws -> Job? {
        try Row.fetchOne(db, sql: "SELECT * FROM job WHERE id=?", arguments: [id]).map(Job.init)
    }

    // MARK: - Due work

    /// Queued live work due now, in flow 5's order: new, combined and late-audio conversations
    /// newest first, then fallback redo, then stale (rollups: days before weeks, newest target
    /// first), then transcript replacements, then Improve. Only extraction joins its conversation:
    /// a rollup target ('2026-11-11') would cast to conversation 2026 (P8).
    /// xAI's batch route waits for P9's client; on OpenRouter the batch route goes live (the
    /// transport runs at most 2 of those at a time, flow 9).
    /// GPT1 + first recap: OpenAI has no batch wire, so its batch-route work always goes live, even
    /// while the other model (first recap or improve) is Claude's and its batch route is usable. Every
    /// other job follows its own provider's route: a Claude first recap waits for Claude's batches
    /// while Improve With is ChatGPT.
    func due(includeBatch: Bool = false) throws -> [Job] {
        let stamp = now()
        let claudeLive: Bool = batchRouteLive(.anthropic), xaiLive: Bool = batchRouteLive(.xai)
        let openRouterLive: Bool = batchRouteLive(.openrouter)
        return try store.database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT j.* FROM job j LEFT JOIN conversation c ON j.kind='extract' AND c.id=CAST(j.target AS INTEGER)
                WHERE j.kind IN ('extract','day','week') AND j.state='queued' AND j.desired=1 AND j.next_attempt_at<=?
                  AND NOT EXISTS(SELECT 1 FROM server_first_recap_handoff h WHERE h.generation=j.generation)
                  AND (j.route='live' OR ? OR (j.route='batch' AND (CASE j.provider WHEN 'anthropic' THEN ? WHEN 'xai' THEN ? WHEN 'openrouter' THEN ? ELSE 1 END)))
                  AND (NOT EXISTS(SELECT 1 FROM setting v WHERE v.key='cost1.voice_edit.' || j.generation) OR NOT EXISTS(
                    SELECT 1 FROM job_attempt a JOIN job v ON v.id=a.job_id
                    WHERE v.target=j.target AND v.generation!=j.generation AND v.kind='extract' AND EXISTS(SELECT 1 FROM setting mark WHERE mark.key='cost1.voice_edit.' || v.generation) AND a.started_at>?))
                ORDER BY CASE j.reason WHEN 'new' THEN 0 WHEN 'combined' THEN 0 WHEN 'late_audio' THEN 0 WHEN 'import' THEN 0
                  WHEN 'fallback_redo' THEN 1 WHEN 'stale' THEN 2 WHEN 'transcript_replaced' THEN 3 ELSE 4 END,
                  COALESCE(c.start_time,0) DESC,
                  CASE j.kind WHEN 'day' THEN 0 WHEN 'week' THEN 1 ELSE 2 END,
                  CASE WHEN j.kind!='extract' THEN j.target END DESC, j.target, j.part
                """, arguments: [stamp, includeBatch ? 1 : 0, claudeLive, xaiLive, openRouterLive, stamp - 3_600_000]).map(Job.init)
        }
    }

    /// The foreground transport uses this to arm one real wake for work that is not due yet.
    /// In particular, a recovery hold can move its deadline after another transcription
    /// checkpoint, so the transport re-reads this value after every pass.
    func nextAttempt(after stamp: Int64, includePhone: Bool = true) throws -> Int64? {
        try store.database.queue.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT MIN(next_attempt_at) FROM job j
                WHERE ? AND (state='queued' OR (state='sending' AND EXISTS(SELECT 1 FROM setting s WHERE s.key='hosted.current.'||j.generation))) AND desired=1 AND next_attempt_at>?
                  AND kind IN ('extract','day','week')
                  AND NOT EXISTS(SELECT 1 FROM server_first_recap_handoff h WHERE h.generation=j.generation)
                """, arguments: [includePhone, stamp])
        }
    }

    func nextServerRecapPoll(after stamp: Int64) throws -> Int64? {
        try store.database.queue.read { try Self.nextServerRecapPoll($0, after: stamp) }
    }

    func restoredServerRecapCancellations(account: String) throws -> [UUID] {
        let stamp = now()
        let (ids, expired) = try store.database.queue.read { db in
            let ids = try ServerFirstRecapCancellation.pending(db, account: account, now: stamp)
            let expired = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM server_first_recap_cancellation WHERE expires_at<=?)",
                                            arguments: [stamp]) == true
            return (ids, expired)
        }
        if expired { try store.database.queue.write { try ServerFirstRecapCancellation.expire($0, now: stamp) } }
        return ids
    }

    /// Only active handoffs schedule polls. Paid replies can still be collected on other wakes
    /// after expiry. Pending provider batches have their own deadlines once the batch ID is saved.
    static func nextServerRecapPoll(_ db: Database, after stamp: Int64) throws -> Int64? {
        let minute: Int64 = 60_000
        let newExpiry = stamp + ServerFirstRecapHandoff.maximumAge
        return try Int64.fetchOne(db, sql: """
            WITH active(expiry) AS (
                SELECT h.expires_at FROM server_first_recap_handoff h
                WHERE h.expires_at>:now AND (EXISTS(
                    SELECT 1 FROM job j WHERE j.generation=h.generation
                      AND j.desired=1 AND j.state IN ('sending','received'))
                  -- An obsolete handoff that a newer generation waits on is polled until it settles.
                  OR EXISTS(SELECT 1 FROM job w WHERE w.kind='extract' AND w.desired=1 AND w.state='queued'
                      AND w.generation!=h.generation
                      AND w.target=CAST(json_extract(CAST(h.body AS TEXT),'$.reference.conversation_id') AS TEXT)))
                UNION ALL
                SELECT b.expires_at FROM server_first_recap_batch b JOIN batch_submission s ON s.id=b.submission_id
                WHERE b.expires_at>:now AND b.saved=0 AND s.state='creating'
            ), wakes(due_at) AS (
                SELECT MIN(expiry, :now + CASE
                    WHEN expiry>:firstFiveMinutes THEN :minute
                    WHEN expiry>:firstHour THEN 5*:minute ELSE 30*:minute END)
                FROM active
                UNION ALL
                SELECT MIN(expires_at, :now+:minute) FROM server_first_recap_cancellation WHERE expires_at>:now
            )
            SELECT MIN(due_at) FROM wakes
            """, arguments: ["now": stamp, "firstFiveMinutes": newExpiry - 5 * minute,
                              "firstHour": newExpiry - 60 * minute, "minute": minute])
    }

    fileprivate static func clearRecoveryHold(_ db: Database, jobID: Int64) throws {
        try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [recoveryHoldPrefix + String(jobID)])
    }

    /// Shared by live sends, retries and batches, including bodies built before a private interval arrived.
    func isKeptPrivate(_ job: Job) throws -> Bool {
        try store.database.queue.read { try isKeptPrivate($0, job) }
    }
    /// A personal rollup whose source changed after prepare (for example during a local HTTP
    /// probe) must not send that body. Before prepare, normal queue checks govern the stored body.
    func isSendSourceCurrent(_ jobID: Int64) throws -> Bool {
        try store.database.queue.read { db in
            guard let job = try Self.job(db, id: jobID), job.desired else { return false }
            guard job.state == "sending", job.kind == "day" || job.kind == "week" else { return true }
            return try !isObsolete(db, job)
        }
    }
    /// A live call writing a conversation's first recap (`ServerFirstRecapReference.isEligible`).
    func isLiveFirstRecap(_ job: Job) throws -> Bool {
        guard job.route == "live" else { return false }
        return try store.database.queue.read { try ServerFirstRecapReference.isEligible($0, job: job) }
    }
    func isKeptPrivate(_ db: Database, _ job: Job) throws -> Bool {
        if try RuleProcessingIntervals.jobIsPrivate(db, kind: job.kind, target: job.target, timeZone: store.timeZone) { return true }
        for row in try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM job_input WHERE job_id=? AND start_time IS NOT NULL", arguments: [job.id]) {
            if try RuleProcessingIntervals.policy(db, start: row["start_time"], end: row["end_time"]).isKeptPrivate { return true }
        }
        return false
    }
    private func keepPrivate(_ db: Database, _ job: Job) throws -> Bool {
        guard try isKeptPrivate(db, job) else { return false }
        try db.execute(sql: "UPDATE job SET state='failed',error='Kept private' WHERE generation=? AND state IN ('queued','held','failed')", arguments: [job.generation])
        return true
    }

    // MARK: - Request build and send (flow 2, flow 5 "Live calls")

    /// One transaction: builds the request if this generation has none yet (every part at once,
    /// with its `job_input`), inserts the attempt with no outcome and sets `sending`. `gate` is
    /// read inside the transaction: with "On-device only" on nothing changes and nil comes back.
    func prepare(jobID: Int64, ownContext: Int? = nil, gate: () -> Bool) throws -> Prepared? {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("ai_prepare", heatCost) } // CPU per step (cloud-only audit)
        let stamp = now()
        return try store.database.queue.write { db in
            try prepare(db, jobID: jobID, stamp: stamp, gate: gate, ownContext: ownContext)
        }
    }

    /// Prepare the server's whole generation or roll back every new attempt if any part is unavailable.
    func prepareServerFirstRecap(_ picked: Job, gate: (Database) throws -> Bool) throws -> (Job, [Prepared])? {
        let stamp = now()
        return try store.database.queue.write { db in
            guard try gate(db), try ServerFirstRecapReference.isEligible(db, job: picked),
                  let id = try Int64.fetchOne(db, sql: "SELECT id FROM job WHERE generation=? AND part=1", arguments: [picked.generation]) else { return nil }
            var result: (Job, [Prepared])?
            try db.inSavepoint {
                guard let first = try prepare(db, jobID: id, stamp: stamp, gate: { true }) else { return .commit }
                guard let job = try Self.job(db, id: id) else { return .rollback }
                let remaining = try Int64.fetchAll(db, sql: "SELECT id FROM job WHERE generation=? AND part BETWEEN 2 AND parts ORDER BY part",
                                                  arguments: [job.generation])
                guard remaining.count + 1 == job.parts else { return .rollback }
                var parts = [first]
                for id in remaining {
                    guard let part = try prepare(db, jobID: id, stamp: stamp, gate: { true }) else { return .rollback }
                    parts.append(part)
                }
                // #942 item 5: until the handoff exists these attempts are local preparation only.
                for part in parts {
                    try Self.markStaging(db, attempt: part.attemptID)
                    try db.execute(sql: "UPDATE job_attempt SET server_purchase=1 WHERE id=?", arguments: [part.attemptID])
                }
                result = (job, parts)
                return .commit
            }
            return result
        }
    }

    /// Prepare every part of a hosted generation with the advertised request limits, mark its attempts staged,
    /// and stamp the hosted job ID into the rows so a restart can recover the same identity.
    func prepareHosted(_ picked: Job, limits: HostedCloudUsage.RequestLimit, hostedID: UUID,
                       joinedAfter: Int64? = nil, gate: (Database) throws -> Bool) throws -> (Job, [Prepared])? {
        let stamp = now()
        return try store.database.queue.write { db in
            guard try !HostedSummaryOutbox.recapWasErased(db, generation: picked.generation),
                  try gate(db), let id = try Int64.fetchOne(db, sql: "SELECT id FROM job WHERE generation=? AND part=1", arguments: [picked.generation]) else { return nil }
            var result: (Job, [Prepared])?
            try db.inSavepoint {
                guard let first = try prepare(db, jobID: id, stamp: stamp, gate: { true }, hosted: limits, joinedAfter: joinedAfter) else { return .commit }
                guard let job = try Self.job(db, id: id) else { return .rollback }
                let remaining = try Int64.fetchAll(db, sql: "SELECT id FROM job WHERE generation=? AND part BETWEEN 2 AND parts ORDER BY part",
                                                  arguments: [job.generation])
                guard remaining.count + 1 == job.parts else { return .rollback }
                var parts = [first]
                for id in remaining {
                    guard let part = try prepare(db, jobID: id, stamp: stamp, gate: { true }, hosted: limits, joinedAfter: joinedAfter) else { return .rollback }
                    parts.append(part)
                }
                let hosted = hostedID.uuidString.lowercased()
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: ["hosted.id." + hosted, job.generation])
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: ["hosted.current." + job.generation, hosted])
                try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: ["hosted.wait." + job.generation])
                for part in parts { try Self.markStaging(db, attempt: part.attemptID) }
                result = (job, parts)
                return .commit
            }
            return result
        }
    }

    private func prepare(_ db: Database, jobID: Int64, stamp: Int64, gate: () -> Bool,
                         hosted: HostedCloudUsage.RequestLimit? = nil, joinedAfter: Int64? = nil, ownContext: Int? = nil) throws -> Prepared? {
        guard gate() else { return nil }
        guard var job = try Self.job(db, id: jobID), Self.kinds.contains(job.kind), job.state == "queued", job.desired,
              job.part <= job.parts, job.nextAttemptAt <= stamp, !Self.routing(job.error).probe else { return nil }
        guard try ServerFirstRecapHandoff.load(db, generation: job.generation) == nil else { return nil }
        if try blockUnresolvedFirstRecapPurchase(db, job: job, at: stamp) { return nil }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: ["cost1.voice_edit." + job.generation]) == true,
           try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job_attempt a JOIN job v ON v.id=a.job_id
              WHERE v.kind='extract' AND v.target=? AND v.generation!=? AND EXISTS(SELECT 1 FROM setting mark WHERE mark.key='cost1.voice_edit.' || v.generation) AND a.started_at>?)
            """, arguments: [job.target, job.generation, stamp - 3_600_000]) == true { return nil }
        if try keepPrivate(db, job) { return nil }
        // FGT5: the recovery gate, before anything is built or bought.
        if try RecapRecovery.gate(db, generation: job.generation, kind: job.kind, target: job.target, reason: job.reason, timeZone: store.timeZone, now: stamp) { return nil }
        if job.kind == "extract", job.reason == "transcript_replaced", let conversation = Int64(job.target) {
            let key = Self.recoveryHoldPrefix + String(job.id)
            let marker = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [key])
            let recovery = try TranscriptionUpgradeQueue.recoveryActivity(db, conversation: conversation, now: stamp, aim: UpgradeAim.current)
            if marker != "released", recovery.active {
                // A due retry gets one fixed window. A building pass may extend that window,
                // but only when it durably checkpoints real transcription progress.
                let progressDeadline = recovery.progressAt.map { $0 + TranscriptionUpgradeQueue.recoveryHoldDuration }
                let fixedDeadline = marker == "holding" ? job.nextAttemptAt : (progressDeadline ?? stamp + TranscriptionUpgradeQueue.recoveryHoldDuration)
                let deadline = max(fixedDeadline, progressDeadline ?? 0)
                if deadline > stamp {
                    try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'holding') ON CONFLICT(key) DO UPDATE SET value='holding'", arguments: [key])
                    try db.execute(sql: "UPDATE job SET next_attempt_at=?,updated_at=? WHERE id=?",
                        arguments: [deadline, stamp, job.id])
                    return nil
                }
                try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'released') ON CONFLICT(key) DO UPDATE SET value='released'", arguments: [key])
            } else if marker == "holding" {
                // Recovery finished before the timer. Mark this hold released as well, so a
                // later unrelated send gate cannot allow stale activity to renew it.
                try db.execute(sql: "UPDATE setting SET value='released' WHERE key=?", arguments: [key])
            }
        }
        // Invariant 4: a generation with a failed part sends nothing more until a Retry; its
        // paid parts wait as `received`.
        if try siblingFailed(db, job) {
            _ = try fail(db, job, attempts: job.attempts, code: Self.code("sibling_failed", Self.marks(job.error)), at: stamp)
            return nil
        }
        if job.kind != "extract",
           try RollupJobs.extractionPending(db, key: job.target, timeZone: store.timeZone, now: stamp) { return nil }
        // SPK3: a first recap waits briefly for the phone to say who spoke (`SpeakerHold`). VF1: a voice still not
        // labelled when the wait ends reads "someone" and fills in later, with no model call (`VoiceFill`).
        if let until = try SpeakerHold.until(db, job: job, now: stamp) {
            try db.execute(sql: "UPDATE job SET next_attempt_at=?,updated_at=? WHERE generation=? AND state='queued'",
                           arguments: [until, stamp, job.generation])
            return nil
        }
        // A replacement or Forget whose outbox row the builder has not drained yet leaves
        // `transcript_rev` behind the chunks: nothing is sent until that row is resolved.
        if try inputsPending(db, generation: job.generation, kind: job.kind, target: job.target) { return nil }
        // A stored body is checked as a new build would be: a retry never sends stale or
        // forgotten words. Obsolescence stops the whole generation (invariant 5).
        if try refreshDisabledCalendar(db, job: job, at: stamp) { return nil }
        if job.requestBody != nil, try isObsolete(db, job) {
            try retire(db, generation: job.generation, at: stamp)
            return nil
        }
        // P9 (flow 10): a transcript replacement none of whose parts was ever attempted is held
        // whole while spend is over the threshold, built or not (a local build sends nothing).
        if job.provider != ProcessingProvider.ownModel.rawValue, job.reason == "transcript_replaced", job.error != "released",
           try SpendHolds.untouched(db, generation: job.generation),
           try holdReplacements(db, SpendHolds.inFlight(db)) {
            try SpendHolds.hold(db, generation: job.generation, now: stamp)
            return nil
        }
        if job.requestBody == nil {
            let built = job.kind == "extract" ? try buildGeneration(db, job: job, now: stamp, hosted: hosted, joinedAfter: joinedAfter, ownContext: ownContext)
                                               : try buildRollup(db, job: job, now: stamp, hosted: hosted, ownContext: ownContext)
            guard built,
                  let built = try Self.job(db, id: jobID), built.state == "queued", built.desired,
                  built.part <= built.parts, built.requestBody != nil else { return nil }
            job = built
        }
        if try keepPrivate(db, job) { return nil }
        guard let provider = ProcessingProvider(rawValue: job.provider), let body = job.requestBody else { return nil }
        guard try provider == .ownModel || allowPurchase(db, job: job, at: stamp) else { return nil }
        // A hold marker is needed only while an unsent job can be reconsidered. Once the
        // attempt starts, completion owns the job and the marker must not accumulate.
        try Self.clearRecoveryHold(db, jobID: job.id)
        // A live attempt is the phone's own call (0) until `prepareServerFirstRecap` marks it for the server (1).
        // Only an attempt that may be a server purchase can fence a conversation (`ServerFirstRecapPolicy`).
        try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,server_purchase) VALUES(?,?,0)", arguments: [job.id, stamp])
        let attempt = db.lastInsertedRowID
        try db.execute(sql: "UPDATE job SET state='sending', updated_at=? WHERE id=?", arguments: [stamp, job.id])
        let kind = ProcessingRequestKind(rawValue: job.kind) ?? .extract
        return Prepared(jobID: job.id, attemptID: attempt, jobKey: job.key, provider: provider, model: job.model,
                        body: body, outputCap: job.outputCap ?? StructuredRequest.defaultCap(kind), kind: kind)
    }

    private func allowPurchase(_ db: Database, job: Job, at stamp: Int64) throws -> Bool {
        guard let body = job.requestBody, let input = RefreshInputs.userInput(body) else { return true }
        let item = "\(job.kind):\(job.target):\(job.part)"
        guard try RefreshInputs.purchase(db, item: item, fingerprint: RefreshInputs.hash(input), now: stamp) else {
            _ = try fail(db, job, attempts: job.attempts, code: "unchanged_input_loop", at: stamp)
            return false
        }
        return true
    }

    /// The send never reached the provider, so it is not counted as a purchase (RFR1 audit).
    private func unsentPurchase(_ db: Database, job: Job) throws {
        guard let body = job.requestBody, let input = RefreshInputs.userInput(body) else { return }
        try RefreshInputs.unsent(db, item: "\(job.kind):\(job.target):\(job.part)", fingerprint: RefreshInputs.hash(input))
    }

    /// CTXI2: a body built with photos is sent with them only while both photo switches are still on.
    func photosPermitted() -> Bool {
        guard let settings = try? AccountSettings(database: store.database) else { return false }
        return settings.bool(forKey: PhotoPreferences.showKey) && settings.bool(forKey: PhotoPreferences.claudeKey)
    }
    /// CTXI2: the photos a stored body names that the owner has since hidden from its conversation's recap
    /// ("Hide from recap" while the job waited to send). They are left out at send, like a photo that can't be read.
    func hiddenPhotos(in body: Data, job id: Int64) throws -> [String] {
        let named = PhotoAttachments.identifiers(in: body)
        guard !named.isEmpty else { return [] }
        let hidden = try store.database.queue.read { db -> Set<String> in
            guard let target = try String.fetchOne(db, sql: "SELECT target FROM job WHERE id=? AND kind='extract'", arguments: [id]),
                  let conversation = Int64(target) else { return [] }
            return try ConversationPhotos.hidden(db, conversation: conversation)
        }
        return named.filter { hidden.contains($0) }
    }
    /// CTXI2: drops photos that weren't sent from a job's stored body, so the recap records only the
    /// photos Claude saw and a retry leaves them out too.
    func dropPhotos(_ ids: [String], job id: Int64) throws {
        guard !ids.isEmpty else { return }
        try store.database.queue.write { db in
            guard let body = try Data.fetchOne(db, sql: "SELECT request_body FROM job WHERE id=?", arguments: [id]) else { return }
            try db.execute(sql: "UPDATE job SET request_body=? WHERE id=?", arguments: [PhotoAttachments.removing(ids, from: body), id])
        }
    }

    /// Both live paths use the same stored request. Only photo identifiers stay in the job row.
    /// The server gets a text-only copy. The phone keeps the identifiers for a phone send and shows
    /// the conversation's photos with the recap.
    static func serverBody(_ body: Data) -> Data { PhotoAttachments.removing(PhotoAttachments.identifiers(in: body), from: body) }

    func providerBody(for prepared: Prepared, trimMissingPhotos: Bool = true) async throws -> Data {
        guard !PhotoAttachments.identifiers(in: prepared.body).isEmpty else { return prepared.body }
        let hidden = try hiddenPhotos(in: prepared.body, job: prepared.jobID)
        let library = photosPermitted() ? PhotoContext.shared.library : nil
        let result = await PhotoAttachments.expandReporting(PhotoAttachments.removing(hidden, from: prepared.body), library: library)
        if trimMissingPhotos { try dropPhotos(hidden + result.missing, job: prepared.jobID) }
        return result.body
    }

    /// Retry bytes may have been built before the owner turned calendar context off.
    func calendarPermits(_ body: Data) throws -> Bool {
        guard Self.hasCalendarLine(body) else { return true }
        return try AccountSettings(database: store.database).bool(forKey: CalendarPreferences.enabledKey)
    }
    private func refreshDisabledCalendar(_ db: Database, job: Job, at stamp: Int64) throws -> Bool {
        guard job.kind == "extract", let body = job.requestBody, try !calendarPermits(body) else { return false }
        try retireDisabledCalendar(db, job: job, at: stamp)
        return true
    }

    private func retireDisabledCalendar(_ db: Database, job: Job, at stamp: Int64) throws {
        try retire(db, generation: job.generation, at: stamp)
        try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [job.target])
        if let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [job.target]) {
            let settings = ConversationBuilder.JobSettings(provider: job.provider, model: job.model, effort: job.effort)
            try ExtractionJobs.queue(db, target: job.target, rev: rev, reason: "stale", settings: settings, now: stamp)
        }
    }

    /// Before replaying stored hosted bytes, retire calendar context if the owner has since turned Use Calendar off.
    func retireDisabledCalendarHosted(hostedID: UUID) throws -> Bool {
        let stamp = now()
        return try store.database.queue.write { db in
            guard let generation = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?",
                                                       arguments: ["hosted.id." + hostedID.uuidString.lowercased()]),
                  let job = try Row.fetchOne(db, sql: "SELECT * FROM job WHERE generation=? AND part=1", arguments: [generation]).map(Job.init),
                  job.kind == "extract", try !Self.settingEnabled(db, CalendarPreferences.enabledKey) else { return false }
            let bodies = try Data.fetchAll(db, sql: "SELECT request_body FROM job WHERE generation=? AND request_body IS NOT NULL",
                                           arguments: [generation])
            guard bodies.contains(where: { Self.hasCalendarLine(Self.serverBody($0)) }) else { return false }
            try retireDisabledCalendar(db, job: job, at: stamp)
            for row in try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND state='sending'", arguments: [generation]).map(Job.init) {
                for attempt in try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [row.id]) {
                    try close(db, attempt, outcome: nil, fallback: "error", at: stamp)
                    try Self.clearStaging(db, attempt: attempt)
                }
            }
            try db.execute(sql: """
                UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL,
                  response_body=NULL, output_cap=NULL, inputs_unknown=0, updated_at=?
                WHERE generation=? AND state!='done' AND state!='superseded'
                """, arguments: [stamp, generation])
            return true
        }
    }
    private static func hasCalendarLine(_ body: Data) -> Bool {
        // CALU2: an ALL-DAY line is calendar context too.
        func calendar(_ text: String) -> Bool { text.contains("\nCALENDAR:") || text.contains("\nALL-DAY:") }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        // OwnModelRecapWire carries the whole rendered user input in a top-level string.
        if let input = object["input"] as? String { return calendar(input) }
        let messages = (object["input"] as? [[String: Any]]) ?? (object["messages"] as? [[String: Any]]) ?? []
        return messages.contains { message in
            guard message["role"] as? String == "user" else { return false }
            if let text = message["content"] as? String { return calendar(text) }
            // CTXI2: with photos the content is image blocks then the text.
            let blocks = message["content"] as? [[String: Any]] ?? []
            return blocks.contains { ($0["text"] as? String).map(calendar) == true }
        }
    }

    /// Fixed path, `tmp/processing/<job_key>.json` (R51 f); always rewritable from the row.
    func uploadFile(for key: String) -> URL { uploads.appendingPathComponent(key + ".json") }
    func writeUpload(_ prepared: Prepared) throws -> URL {
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        let file = uploadFile(for: prepared.jobKey)
        try prepared.body.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return file
    }
    /// Idempotent: deletes every upload file whose job is not `sending`. Runs after apply and at launch.
    func cleanupUploads() throws {
        // P10 (R31): Forget's `purge_files` marks first, before the empty-folder return. A file that
        // could not be removed keeps its mark (R133) and the next run retries; the sweep below goes on.
        do { try purgeMarked() } catch is PurgeIncomplete {}
        let files = (try? FileManager.default.contentsOfDirectory(at: uploads, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { return }
        let sending = Set(try store.database.queue.read { try String.fetchAll($0, sql: "SELECT job_key FROM job WHERE state='sending'") })
        for file in files where file.pathExtension == "json" && !sending.contains(file.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Hosted relay handoff

    enum HostedQueueNeed: Equatable { case needed, obsolete, alreadyApplied }
    struct HostedQueueSnapshot: Equatable {
        let generation: String
        let kind: String
        let target: String
        let inputRevision: Int64
        let requestBodies: [Data]
    }

    /// Rows claimed for one hosted job ID, for collection and crash recovery.
    func hostedSnapshot(hostedID: UUID) throws -> HostedQueueSnapshot? {
        try store.database.queue.read { db in
            guard let generation = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?",
                                                      arguments: ["hosted.id." + hostedID.uuidString.lowercased()]) else { return nil }
            guard try !HostedSummaryOutbox.recapWasErased(db, generation: generation) else { return nil }
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation])
            guard let first = rows.first else { return nil }
            let jobs = rows.map(Job.init)
            guard let kind: String = first["kind"], let target: String = first["target"] else { return nil }
            let bodies = jobs.compactMap(\.requestBody)
            guard !bodies.isEmpty, bodies.count == jobs.count else { return nil }
            return HostedQueueSnapshot(generation: generation, kind: kind, target: target,
                                       inputRevision: jobs[0].inputRev, requestBodies: bodies)
        }
    }

    /// The original job ID may be replaced only after the server reports the unread result expired. Rebinding
    /// keeps the same queue rows and lets the collector submit the replacement's stored bytes.
    /// Pending hosted queue route IDs, for reconstructing a reservation after a kill before its file was written.
    func hostedRouteIDs() throws -> [(id: UUID, generation: String)] {
        try store.database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT key, value FROM setting
                WHERE key LIKE 'hosted.id.%'
                  AND EXISTS(SELECT 1 FROM job j WHERE j.generation=setting.value AND j.state IN ('sending','received'))
                ORDER BY value
                """).compactMap { row in
                let key: String = row["key"], generation: String = row["value"]
                guard let id = UUID(uuidString: String(key.dropFirst("hosted.id.".count))) else { return nil }
                return (id, generation)
            }
        }
    }

    /// Topics offered to a hosted recap: visible topics with at least one conversation that is eligible now.
    static func hostedThreads(_ db: Database, joinedAt: Int64) throws -> [ExtractionThread] {
        let eligibility = HostedConversationEligibility(joinedAt: joinedAt)
        var threads: [ExtractionThread] = []
        for row in try Row.fetchAll(db, sql: "SELECT t.id,t.title,t.last_seen,t.owner_named FROM thread t WHERE t.hidden=0 ORDER BY t.id") {
            let id: Int64 = row["id"]
            let members = try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_thread WHERE thread_id=?", arguments: [id])
            var eligible = 0
            for member in members {
                if try eligibility.includes(db, conversation: member) { eligible += 1 }
            }
            guard eligible > 0 else { continue }
            threads.append(ExtractionThread(id: id, title: row["title"], lastSeen: row["last_seen"], conversations: eligible, ownerNamed: row["owner_named"]))
        }
        return threads
    }

    /// True when the context lines of a stored hosted request still satisfy hosted source rules: every
    /// THREADS entry names a visible topic with at least one eligible conversation, and every PEOPLE entry
    /// carries current names and aliases with no relationship. Fails closed on anything unparseable.
    static func hostedContextEligible(_ db: Database, envelope: Data, joinedAfter: Int64) throws -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: envelope) as? [String: Any],
              let requests = object["requests"] as? [[String: Any]], !requests.isEmpty else { return false }
        for request in requests {
            guard let messages = request["messages"] as? [[String: Any]] else { return false }
            var user = ""
            for message in messages where (message["role"] as? String) == "user" {
                let text: String
                if let value = message["content"] as? String { text = value }
                else if let blocks = message["content"] as? [[String: Any]] { text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n") }
                else { return false }
                user += (user.isEmpty ? "" : "\n") + text
            }
            guard try hostedContextEligible(db, userText: user, joinedAfter: joinedAfter) else { return false }
        }
        return true
    }

    static func hostedContextEligible(_ db: Database, userText: String, joinedAfter: Int64) throws -> Bool {
        let eligibility = HostedConversationEligibility(joinedAt: joinedAfter)
        for line in userText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line == "TRANSCRIPT:" { break }
            if line.hasPrefix("THREADS: ") {
                let rest = String(line.dropFirst("THREADS: ".count))
                guard try hostedThreadsLineEligible(db, rest: rest, eligibility: eligibility) else { return false }
            } else if line.hasPrefix("PEOPLE: ") {
                let rest = String(line.dropFirst("PEOPLE: ".count))
                guard try hostedPeopleLineEligible(db, rest: rest) else { return false }
            }
        }
        return true
    }

    /// Walks a serialized THREADS/PEOPLE line left to right without splitting on " | ": a title or
    /// name may itself contain that text, even followed by something shaped like an entry. Each entry
    /// starts at the current ID prefix and must be one complete eligible canonical entry, followed by
    /// the end of the line or exactly one " | " separator. Fails closed on anything else.
    private static func hostedContextLineEligible(_ text: String, marker: Character,
                                                  candidates: (Int64) throws -> [String]) throws -> Bool {
        if text.isEmpty { return true }
        var rest = text[...]
        while true {
            guard let first = rest.first, first == marker else { return false }
            let digits = rest.dropFirst().prefix { $0.isNumber }
            guard !digits.isEmpty, rest.dropFirst(1 + digits.count).first == " ",
                  let id = Int64(String(digits)) else { return false }
            // Longest first: a person's full entry with aliases must win over its bare prefix.
            let allowed = try candidates(id).sorted { $0.count > $1.count }
            guard let entry = allowed.first(where: { rest.hasPrefix($0) }) else { return false }
            rest = rest.dropFirst(entry.count)
            if rest.isEmpty { return true }
            guard rest.hasPrefix(" | ") else { return false }
            rest = rest.dropFirst(3)
        }
    }

    private static func hostedThreadsLineEligible(_ db: Database, rest: String, eligibility: HostedConversationEligibility) throws -> Bool {
        try hostedContextLineEligible(rest, marker: "t") { id in
            guard let row = try Row.fetchOne(db, sql: "SELECT title,hidden FROM thread WHERE id=?", arguments: [id]),
                  (row["hidden"] as Bool) == false else { return [] }
            let members = try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_thread WHERE thread_id=?", arguments: [id])
            var hasEligible = false
            for member in members {
                if try eligibility.includes(db, conversation: member) { hasEligible = true; break }
            }
            guard hasEligible else { return [] }
            let title: String = row["title"]
            return ["t\(id) \(RecapTemplates.escaped(title))"]
        }
    }

    private static func hostedPersonEntry(id: Int64, name: String, aliases: [String]) -> String {
        var entry = "p\(id) \(RecapTemplates.escaped(name))"
        if !aliases.isEmpty { entry += " (\(aliases.map(RecapTemplates.escaped).joined(separator: "; ")))" }
        return entry
    }

    private static func hostedPeopleLineEligible(_ db: Database, rest: String) throws -> Bool {
        try hostedContextLineEligible(rest, marker: "p") { id in
            guard let row = try Row.fetchOne(db, sql: "SELECT name,aliases FROM person WHERE id=?", arguments: [id]) else { return [] }
            let name: String = row["name"]
            let aliases = (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String).utf8))) ?? []
            var allowed: [String] = [hostedPersonEntry(id: id, name: name, aliases: aliases)]
            let base = ExtractionPerson(id: id, name: name, aliases: aliases, lastSeen: nil)
            if let decorated = try PersonContactLinks.decorate(db, people: [base]).first, !decorated.contactAliases.isEmpty {
                allowed.append(hostedPersonEntry(id: id, name: name, aliases: aliases + decorated.contactAliases))
            }
            return allowed
        }
    }

    static func storedHostedInputsAreAfter(_ db: Database, generation: String, cutoff: Int64) throws -> Bool {
        let eligibility = HostedConversationEligibility(joinedAt: cutoff)
        let inputs = try Row.fetchAll(db, sql: """
            SELECT j.inputs_unknown,i.start_time,i.end_time,i.segment_id
            FROM job j LEFT JOIN job_input i ON i.job_id=j.id
            WHERE j.generation=? AND j.part<=j.parts AND j.request_body IS NOT NULL
            """, arguments: [generation])
        for input in inputs {
            if input["inputs_unknown"] as Bool { return false }
            if let start: Int64 = input["start_time"], let end: Int64 = input["end_time"],
               try !eligibility.safeSpan(db, start: start, end: end, segment: input["segment_id"]) { return false }
        }
        return true
    }

    func hostedNeed(forHostedID id: UUID, joinedAfter: Int64? = nil) throws -> (generation: String, need: HostedQueueNeed)? {
        try store.database.queue.read { db in
            guard let generation = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?",
                                                      arguments: ["hosted.id." + id.uuidString.lowercased()]) else { return nil }
            if try HostedSummaryOutbox.recapWasErased(db, generation: generation) { return (generation, .obsolete) }
            let jobs = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation]).map(Job.init)
            guard let first = jobs.first else { return nil }
            if jobs.allSatisfy({ $0.state == "done" }) { return (first.generation, .alreadyApplied) }
            if !first.desired || jobs.contains(where: { $0.state == "failed" || $0.state == "superseded" }) { return (first.generation, .obsolete) }
            if try isKeptPrivate(db, first) { return (first.generation, .obsolete) }
            if let joinedAfter {
                if first.kind == "extract" {
                    let eligibility = HostedConversationEligibility(joinedAt: joinedAfter)
                    guard let id = Int64(first.target), try eligibility.includes(db, conversation: id) else {
                        return (first.generation, .obsolete)
                    }
                }
                guard try Self.storedHostedInputsAreAfter(db, generation: generation, cutoff: joinedAfter) else {
                    return (first.generation, .obsolete)
                }
            }
            for job in jobs where try isObsolete(db, job) { return (first.generation, .obsolete) }
            return (first.generation, .needed)
        }
    }

    func rebindHosted(generation: String, to hostedID: UUID) throws {
        try store.database.queue.write { db in
            let hosted = hostedID.uuidString.lowercased()
            try db.execute(sql: "DELETE FROM setting WHERE key LIKE 'hosted.id.%' AND value=?", arguments: [generation])
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: ["hosted.id." + hosted, generation])
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: ["hosted.current." + generation, hosted])
        }
    }

    /// Remove the row-to-hosted-job mapping once the collector closes it.
    func clearHosted(hostedID: UUID) throws {
        try store.database.queue.write { db in
            guard let generation = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?",
                                                      arguments: ["hosted.id." + hostedID.uuidString.lowercased()]) else { return }
            try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?)", arguments: ["hosted.id." + hostedID.uuidString.lowercased(), "hosted.current." + generation])
        }
    }

    func hostedNeed(generation: String) throws -> HostedQueueNeed {
        try store.database.queue.read { db in
            let jobs = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation]).map(Job.init)
            guard let first = jobs.first else { return .obsolete }
            if jobs.allSatisfy({ $0.state == "done" }) { return .alreadyApplied }
            if !first.desired || jobs.contains(where: { $0.state == "failed" || $0.state == "superseded" }) { return .obsolete }
            if try isKeptPrivate(db, first) { return .obsolete }
            for job in jobs where try isObsolete(db, job) { return .obsolete }
            return .needed
        }
    }

    /// Store the phone's validated result text through the same response and apply path as today. The job rows
    /// are the durable apply marker: a kill before apply leaves them received, and applying again is idempotent
    /// because a done generation reports alreadyApplied.
    func receiveHosted(generation: String, hostedID: UUID, parts: [String]) throws -> HostedReceiveOutcome {
        let stamp = now()
        enum Preparation { case ready, invalid, obsolete }
        let preparation: Preparation = try store.database.queue.write { db in
            if try HostedSummaryOutbox.recapWasErased(db, generation: generation) { return .obsolete }
            let jobs = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation]).map(Job.init)
            guard !jobs.isEmpty, jobs.count == parts.count,
                  try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: ["hosted.current." + generation]) == hostedID.uuidString.lowercased()
            else { return .invalid }
            if jobs.contains(where: { !$0.desired || $0.state == "superseded" }) {
                try retire(db, generation: generation, at: stamp)
                return .obsolete
            }
            for job in jobs where try isObsolete(db, job) {
                try retire(db, generation: generation, at: stamp)
                return .obsolete
            }
            var payloads: [(Job, Data)] = []
            for (job, text) in zip(jobs, parts) {
                let requestKind = ProcessingRequestKind(rawValue: job.kind) ?? .extract
                guard let json = try? JSONDecoder().decode(ProviderJSON.self, from: Data(text.utf8)),
                      Self.parses(json, kind: requestKind) else { return .invalid }
                payloads.append((job, try JSONEncoder().encode(json)))
            }
            for (job, body) in payloads {
                let open = try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [job.id])
                try db.execute(sql: "UPDATE job_attempt SET ended_at=?, outcome='ok', cost_source='unknown' WHERE job_id=? AND ended_at IS NULL",
                               arguments: [stamp, job.id])
                for attempt in open { try Self.clearStaging(db, attempt: attempt) }
                try db.execute(sql: "UPDATE job SET state='received', response_body=?, error=NULL, updated_at=? WHERE id=?",
                               arguments: [body, stamp, job.id])
            }
            return .ready
        }
        switch preparation {
        case .invalid:
            try failHosted(generation: generation, reason: "hosted_invalid_result")
            return .invalidResult
        case .obsolete:
            return .discarded
        case .ready:
            break
        }
        _ = try applyReady()
        let states = try store.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT state FROM job WHERE generation=? AND part<=parts", arguments: [generation])
        }
        if !states.isEmpty, states.allSatisfy({ $0 == "done" }) { return .applied }
        // A reply that did not survive the phone's validation must not fall through to a personal key.
        try failHosted(generation: generation, reason: "hosted_invalid_result")
        return .invalidResult
    }

    func failHosted(generation: String, reason: String) throws {
        let stamp = now()
        try store.database.queue.write { db in
            for job in try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts", arguments: [generation]).map(Job.init)
            where job.state != "done" && job.state != "superseded" {
                let open = try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [job.id])
                try db.execute(sql: "UPDATE job_attempt SET ended_at=?, outcome='error', cost_source='unknown' WHERE job_id=? AND ended_at IS NULL", arguments: [stamp, job.id])
                for attempt in open { try Self.clearStaging(db, attempt: attempt) }
                try db.execute(sql: "UPDATE job SET state='failed', error=?, response_body=NULL, request_body=NULL, source_map=NULL, output_cap=NULL, updated_at=? WHERE id=? AND state IN ('sending','queued','received','held','failed')",
                               arguments: [reason, stamp, job.id])
            }
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: ["hosted.wait." + generation])
        }
    }

    func scheduleHostedPoll(hostedID: UUID, until: Int64) throws {
        let stamp = now()
        try store.database.queue.write { db in
            guard let generation = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?",
                                                      arguments: ["hosted.id." + hostedID.uuidString.lowercased()]) else { return }
            try db.execute(sql: "UPDATE job SET next_attempt_at=?, updated_at=? WHERE generation=? AND state IN ('sending','received') AND desired=1",
                           arguments: [until, stamp, generation])
        }
    }

    func deferHosted(generation: String, until: Int64) throws {
        let stamp = now()
        try store.database.queue.write { db in
            try db.execute(sql: "UPDATE job SET next_attempt_at=MAX(next_attempt_at,?), updated_at=? WHERE generation=? AND state='queued' AND desired=1",
                           arguments: [until, stamp, generation])
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: ["hosted.wait." + generation, String(until)])
        }
    }

    /// A build without a hosted address has no hosted runtime to finish these rows; return them to the ordinary path.
    func releaseUnconfiguredHosted() throws {
        let stamp = now()
        try store.database.queue.write { db in
            let generations = try String.fetchAll(db, sql: "SELECT value FROM setting WHERE key LIKE 'hosted.id.%'")
            for generation in generations {
                for job in try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts AND state IN ('sending','queued') ORDER BY part",
                                            arguments: [generation]).map(Job.init) {
                    try closeOpenHostedAttempts(db, jobID: job.id, at: stamp)
                    try db.execute(sql: """
                        UPDATE job SET state='queued', error=NULL, request_body=NULL, source_map=NULL,
                          response_body=NULL, output_cap=NULL, next_attempt_at=MIN(next_attempt_at,?), updated_at=?
                        WHERE id=? AND state IN ('sending','queued')
                        """, arguments: [stamp, stamp, job.id])
                }
            }
            try db.execute(sql: "DELETE FROM setting WHERE key LIKE 'hosted.current.%' OR key LIKE 'hosted.id.%' OR key LIKE 'hosted.wait.%'")
        }
    }

    /// Leaving, deletion or On-Device Only clears hosted delay markers so queued work can run again.
    func clearHostedWaits() throws {
        let stamp = now()
        try store.database.queue.write { db in
            let keys = try String.fetchAll(db, sql: "SELECT key FROM setting WHERE key LIKE 'hosted.wait.%'")
            for key in keys {
                let generation = String(key.dropFirst("hosted.wait.".count))
                try db.execute(sql: "UPDATE job SET next_attempt_at=MIN(next_attempt_at,?), updated_at=? WHERE generation=? AND state='queued' AND desired=1",
                               arguments: [stamp, stamp, generation])
            }
            try db.execute(sql: "DELETE FROM setting WHERE key LIKE 'hosted.wait.%'")
        }
    }

    /// A stored job closed after expiry, privacy or changed input: retire outdated rows or requeue
    /// still-needed rows for a fresh hosted attempt, never leaving them in sending.
    func settleClosedHosted(generation: String) throws {
        let stamp = now()
        try store.database.queue.write { db in
            let jobs = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation]).map(Job.init)
            guard let first = jobs.first, !jobs.allSatisfy({ $0.state == "done" }) else {
                try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: ["hosted.wait." + generation])
                return
            }
            var obsolete = try HostedSummaryOutbox.recapWasErased(db, generation: generation)
            if !obsolete { obsolete = !first.desired || jobs.contains(where: { $0.state == "failed" || $0.state == "superseded" }) }
            if !obsolete { obsolete = try isKeptPrivate(db, first) }
            if !obsolete {
                for job in jobs {
                    if try isObsolete(db, job) { obsolete = true; break }
                }
            }
            if obsolete {
                try retire(db, generation: generation, at: stamp)
                for job in jobs where job.state == "sending" {
                    try closeOpenHostedAttempts(db, jobID: job.id, at: stamp)
                    try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [job.id])
                    try db.execute(sql: """
                        UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL,
                          response_body=NULL, output_cap=NULL, inputs_unknown=0, updated_at=?
                        WHERE id=? AND state='sending'
                        """, arguments: [stamp, job.id])
                }
            } else {
                for job in jobs where job.state != "done" && job.state != "superseded" {
                    try closeOpenHostedAttempts(db, jobID: job.id, at: stamp)
                    try db.execute(sql: """
                        UPDATE job SET state='queued', error=NULL, request_body=NULL, source_map=NULL,
                          response_body=NULL, output_cap=NULL, next_attempt_at=?, updated_at=?
                        WHERE id=? AND state!='done' AND state!='superseded'
                        """, arguments: [stamp, stamp, job.id])
                }
            }
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: ["hosted.wait." + generation])
        }
    }

    private func closeOpenHostedAttempts(_ db: Database, jobID: Int64, at stamp: Int64) throws {
        let open = try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [jobID])
        for attempt in open {
            try close(db, attempt, outcome: nil, fallback: "error", at: stamp)
            try Self.clearStaging(db, attempt: attempt)
        }
    }

    /// Leaving before the first attempt returned the rows to the earlier path; nothing reached hosted.
    func releaseUnsentHosted(generation: String) throws {
        let stamp = now()
        try store.database.queue.write { db in
            guard let hosted = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?",
                                                  arguments: ["hosted.current." + generation]) else { return }
            for job in try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts AND state='sending' ORDER BY part",
                                        arguments: [generation]).map(Job.init) {
                for attempt in try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [job.id]) {
                    try close(db, attempt, outcome: nil, fallback: "error", at: stamp)
                    try Self.closedUnsent(db, attempt)
                }
                try unsentPurchase(db, job: job)
                try db.execute(sql: "UPDATE job SET state='queued', error=NULL, request_body=NULL, source_map=NULL, output_cap=NULL, next_attempt_at=?, updated_at=? WHERE id=? AND state='sending'",
                               arguments: [stamp, stamp, job.id])
            }
            try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?,?)", arguments: ["hosted.current." + generation, "hosted.id." + hosted, "hosted.wait." + generation])
        }
    }

    // MARK: - Receiving (the attempt ledger)

    /// Closes the attempt and moves the job on, in one transaction. A pause is saved before that
    /// transaction, so no requeued job can be sent again before its pause is visible.
    func receive(_ prepared: Prepared, _ outcome: Outcome, pauses: ProcessingPausing,
                 serverRefusal: Bool = false,
                 admit: ((Database) throws -> Bool)? = nil) throws -> Receipt {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("ai_receive", heatCost) } // CPU per step (cloud-only audit)
        if let admit, try !store.database.queue.read(admit) { return .ignored }
        let stamp = now()
        let request = StructuredRequest(model: prepared.model, system: "", input: "", schemaName: Self.schemaName(prepared.kind), schema: .object([:]), kind: prepared.kind)
        var parsed: Result<StructuredResult, ProviderFailure>?
        if case .response(let status, let data, let headers) = outcome {
            do {
                let result = try Self.adapter(prepared.provider).parse(status: status, data: data, headers: headers, request: request,
                                                                         batch: false, now: Date(timeIntervalSince1970: Double(stamp) / 1000))
                if result.outcome == .completed, !Self.parses(result.json, kind: prepared.kind) {
                    // A schema breach is a failed, paid attempt (Failure cases), not a stored result.
                    parsed = .failure(ProviderFailure(error: .malformedResponse, usage: result.usage, cost: result.cost, responseID: result.responseID))
                } else { parsed = .success(result) }
            } catch let failure as ProviderFailure { parsed = .failure(failure) }
            catch { parsed = .failure(ProviderFailure(error: .malformedResponse, usage: ProviderUsage(), cost: .unknown, responseID: nil)) }
        }
        if case .failure(let failure)? = parsed {
            if failure.error.pausesProvider { pauses.pauseProvider(prepared.provider, failure.error) }
            if failure.error.pausesModel { pauses.pauseModel(prepared.provider, model: prepared.model, failure.error) }
        }
        return try store.database.queue.write { db -> Receipt in
            if let admit, try !admit(db) { return .ignored }
            let open = try Bool.fetchOne(db, sql: "SELECT ended_at IS NULL FROM job_attempt WHERE id=? AND job_id=?", arguments: [prepared.attemptID, prepared.jobID]) ?? false
            guard let job = try Self.job(db, id: prepared.jobID), job.state == "sending", open else {
                // Not the open attempt of a sending job (recovery or a cancel closed it): its cost
                // still counts if the row is open, and nothing else changes; `run.job_id` stays unique.
                if open { try close(db, prepared.attemptID, outcome: parsed, fallback: "unknown", at: stamp) }
                return .ignored
            }
            let marks = Self.marks(job.error)
            // Obsolescence is read once, in this transaction, for the whole generation (invariant 5).
            let obsolete = try isObsolete(db, job)
            switch outcome {
            case .response:
                try close(db, prepared.attemptID, outcome: parsed, fallback: "error", at: stamp)
                if serverRefusal, case .failure(let failure)? = parsed,
                   failure.error == .authentication || failure.error == .credits {
                    try db.execute(sql: "UPDATE job_attempt SET server_refused=1 WHERE id=?", arguments: [prepared.attemptID])
                }
            case .cancelled, .cancelledByPrivacySwitch, .lost, .interrupted: try close(db, prepared.attemptID, outcome: nil, fallback: "unknown", at: stamp)
            case .cancelledBeforeSend:
                // Nothing left the phone: a known zero, not a cost that is never reported.
                try close(db, prepared.attemptID, outcome: nil, fallback: "unknown", at: stamp)
                try Self.closedUnsent(db, prepared.attemptID)
            case .offline, .notSent:
                try close(db, prepared.attemptID, outcome: nil, fallback: "error", at: stamp)
                try Self.closedUnsent(db, prepared.attemptID)
            }
            if case .success(let result)? = parsed, result.outcome == .completed {
                let json = try JSONEncoder().encode(result.json)
                try db.execute(sql: "UPDATE job SET state='received', response_body=?, error=?, updated_at=? WHERE id=?",
                               arguments: [json, marks == Marks() ? nil : Self.code("received", marks), stamp, job.id])
                // R60: a part of a generation that can no longer apply is recorded and drained in
                // the transaction that receives it, and the rest of its generation stops with it.
                if obsolete { try retire(db, generation: job.generation, at: stamp); return .drained }
                return .received
            }
            // No usable result, and the generation can no longer apply: stopped, never requeued.
            if obsolete { return try stop(db, job, at: stamp) }
            if try ServerFirstRecapPolicy.isOwnerConfirmedRetry(db, generation: job.generation) {
                return try fail(db, job, attempts: job.attempts + 1,
                                code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
            }
            if admit != nil, case .response = outcome {
                if serverRefusal, case .failure(let failure)? = parsed,
                   failure.error == .authentication || failure.error == .credits {
                    // A documented unpaid refusal may use the existing account rules.
                } else if job.parts == 1, case .success(let result)? = parsed, result.outcome == .incomplete {
                    // When the server hits the output cap and returns a reply, the recorded cost settles the purchase.
                    // Retry once from the phone with double the cap (R67, below), without a fence or a tap.
                    // Single-part only: a multi-part generation restarts at part 1 on the server, so retrying one
                    // of its parts alone would send that part from the phone; it keeps the fence as before.
                } else {
                    try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
                    return try fail(db, job, attempts: job.attempts + 1,
                                    code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
                }
            }
            switch outcome {
            case .cancelled:
                // The call may have spent credits. Count it and use the ordinary backoff rather
                // than immediately paying for repeated calls in the same transport pass.
                return try setBack(db, job, counted: true, code: Self.code("cancelled", marks), next: nil, at: stamp)
            case .cancelledByPrivacySwitch:
                return try setBack(db, job, counted: false, code: Self.code("cancelled", marks), next: stamp, at: stamp)
            case .cancelledBeforeSend:
                return try setBack(db, job, counted: false, code: Self.code("cancelled", marks), next: stamp, at: stamp)
            case .offline:
                try unsentPurchase(db, job: job)
                return try setBack(db, job, counted: false, code: Self.code("offline", marks), next: stamp + Self.offlineDelay, at: stamp)
            case .notSent:
                try unsentPurchase(db, job: job)
                return try setBack(db, job, counted: false, code: Self.code("upload_file", marks), next: stamp + Self.offlineDelay, at: stamp)
            case .lost:
                return try setBack(db, job, counted: true, code: Self.code("lost", marks), next: nil, at: stamp)
            case .interrupted:
                // A cut call may still have been billed, so the first two cuts are free and every later one
                // counts: at most 2 + 5 calls per generation, never an endless off-screen retry loop.
                var cut = marks; cut.interrupted += 1
                return try setBack(db, job, counted: cut.interrupted > Self.freeInterrupts, code: Self.code("interrupted", cut),
                                   next: stamp + Self.interruptedDelay, at: stamp)
            case .response:
                break
            }
            switch parsed {
            case .success(let result)? where result.outcome == .incomplete:
                // R67: one retry with the output cap doubled, then failed. The doubled limit is
                // written in this transaction, so a kill before the resend still sends it. The
                // base is the kind's own default: 8000 for extraction, 4000 for a rollup (P8).
                let base = StructuredRequest.defaultCap(prepared.kind)
                let cap = job.outputCap ?? base
                guard cap <= base, job.attempts + 1 < Self.maxAttempts, let body = job.requestBody,
                      let doubled = try? Self.doubledBody(body, provider: prepared.provider, cap: cap * 2, model: prepared.model) else {
                    return try fail(db, job, attempts: job.attempts + 1, code: Self.code("incomplete", marks), at: stamp)
                }
                return try requeue(db, job, attempts: job.attempts + 1, next: stamp, code: Self.code("incomplete", marks),
                                   body: doubled, cap: cap * 2, at: stamp)
            case .success?:
                // No adapter returns another outcome; a result that is neither is unusable.
                return try malformed(db, job, marks, at: stamp)
            case .failure(let failure)?:
                switch failure.error {
                case .authentication:
                    try unsentPurchase(db, job: job)
                    return try setBack(db, job, counted: false, code: Self.code("authentication", marks), next: stamp, at: stamp)
                case .routingUnavailable(let after):
                    switch OpenRouterRoutingPolicy.decision(retriesUsed: marks.routing, retryAfter: after) {
                    case .retry(let delay):
                        let next = stamp + (delay.map { Int64(($0 * 1000).rounded()) } ?? Self.backoff[min(job.attempts, Self.backoff.count - 1)])
                        return try setBack(db, job, counted: true, code: Self.code("routing_unavailable", Marks(routing: marks.routing + 1, malformed: marks.malformed)), next: next, at: stamp)
                    case .probeEndpoints:
                        // Never resent: the endpoints are read first, and the job waits on that (R78).
                        let receipt = try requeue(db, job, attempts: job.attempts + 1, next: stamp, code: Self.code("routing_probe", marks), at: stamp)
                        return receipt == .requeued ? .probe : receipt
                    }
                case .malformedResponse:
                    return try malformed(db, job, marks, at: stamp)
                case .retry(let after):
                    let backoff = Self.backoff[min(job.attempts, Self.backoff.count - 1)]
                    let next = stamp + max(backoff, after.map { Int64(($0 * 1000).rounded()) } ?? 0)
                    return try setBack(db, job, counted: true, code: Self.code("retry", marks), next: next, at: stamp)
                case .credits, .modelUnavailable, .dataCollectionDenied:
                    // Paused above; the job waits for a new choice (flow 6) at no extra cost.
                    let name = failure.error == .credits ? "credits" : failure.error == .modelUnavailable ? "model_unavailable" : "data_collection_denied"
                    return try setBack(db, job, counted: true, code: Self.code(name, marks), next: stamp, at: stamp)
                case .rejected(let status):
                    return try setBack(db, job, counted: true, code: Self.code("rejected_\(status)", marks), next: nil, at: stamp)
                case .invalidRequest, .transport, .unsupportedAttachment:
                    return try setBack(db, job, counted: true, code: Self.code(failure.error == .transport ? "transport" : "invalid_request", marks), next: nil, at: stamp)
                }
            case nil:
                return .ignored
            }
        }
    }

    /// Settles a personal-model attempt on the normal generation/apply path. Nothing here can
    /// reserve paid work, and the queue keeps the same generation while the computer is away.
    func receiveOwnModel(_ prepared: Prepared, _ result: Result<Data, OwnModelError>, cancelled: Bool = false) throws -> Receipt {
        let stamp = now()
        return try store.database.queue.write { db in
            guard prepared.provider == .ownModel, let job = try Self.job(db, id: prepared.jobID), job.state == "sending",
                  try Bool.fetchOne(db, sql: "SELECT ended_at IS NULL FROM job_attempt WHERE id=? AND job_id=?",
                                    arguments: [prepared.attemptID, job.id]) == true else { return .ignored }
            guard try !isObsolete(db, job), try !isKeptPrivate(db, job) else {
                try close(db, prepared.attemptID, outcome: nil, fallback: "unknown", at: stamp)
                try Self.closedUnsent(db, prepared.attemptID)
                return try stop(db, job, at: stamp)
            }
            let marks = Self.marks(job.error)
            if !cancelled, case .success(let data) = result, let json = try? JSONDecoder().decode(ProviderJSON.self, from: data),
               Self.parses(json, kind: prepared.kind) {
                let finished = StructuredResult(json: json, usage: ProviderUsage(), cost: .init(microUSD: 0, source: .provider),
                                                responseID: nil, outcome: .completed)
                try close(db, prepared.attemptID, outcome: .success(finished), fallback: "ok", at: stamp)
                try db.execute(sql: "UPDATE job SET state='received', response_body=?, error=?, updated_at=? WHERE id=?",
                               arguments: [try JSONEncoder().encode(json), marks == Marks() ? nil : Self.code("received", marks), stamp, job.id])
                return .received
            }
            try close(db, prepared.attemptID, outcome: nil, fallback: "error", at: stamp)
            // There is no personal API account or charge. Cancelled and offline sends don't consume retry allowance.
            try Self.closedUnsent(db, prepared.attemptID)
            if cancelled {
                return try setBack(db, job, counted: false, code: Self.code("interrupted", marks),
                                   next: stamp + OwnModelRecapRetry.waitMilliseconds(previousWait: false), at: stamp)
            }
            switch result {
            case .failure(.unreachable):
                let waited = OwnModelRecapRetry.isWaiting(job.error)
                let next = stamp + OwnModelRecapRetry.waitMilliseconds(previousWait: waited)
                // A sleeping computer is shared by every queued recap on this route; do not
                // open one failed TCP connection per conversation in a large queue.
                try delayOwnModelJobs(db, model: job.model, until: next)
                return try setBack(db, job, counted: false, code: Self.code(OwnModelRecapRetry.waiting, marks), next: next, at: stamp)
            case .failure(.contextLimit):
                return try fail(db, job, attempts: job.attempts, code: OwnModelRecapRetry.context, at: stamp)
            case .failure(.thinkingOnly):
                return try fail(db, job, attempts: job.attempts + 1, code: OwnModelRecapRetry.thinking, at: stamp)
            case .failure(.outputLimit):
                let cap = job.outputCap ?? prepared.outputCap
                guard cap <= StructuredRequest.defaultCap(prepared.kind), job.attempts + 1 < Self.maxAttempts else {
                    return try fail(db, job, attempts: job.attempts + 1, code: "incomplete", at: stamp)
                }
                return try requeue(db, job, attempts: job.attempts + 1, next: stamp, code: Self.code("incomplete", marks),
                                   cap: cap * 2, at: stamp)
            case .failure(.localNetworkDenied), .failure(.secureConnection), .failure(.authentication),
                 .failure(.publicHTTP), .failure(.invalidAddress), .failure(.wrongServer):
                return try fail(db, job, attempts: job.attempts, code: OwnModelRecapRetry.connection, at: stamp)
            case .failure(.settingsUnavailable), .failure(.noModels), .failure(.unavailable):
                return try fail(db, job, attempts: job.attempts, code: OwnModelRecapRetry.settings, at: stamp)
            default:
                return try malformed(db, job, marks, at: stamp)
            }
        }
    }

    func failUnconfiguredOwnModel(_ job: Job, code: String = OwnModelRecapRetry.settings) throws {
        let stamp = now()
        try store.database.queue.write { db in
            guard let current = try Self.job(db, id: job.id), current.provider == ProcessingProvider.ownModel.rawValue,
                  current.state == "queued", current.desired else { return }
            if try keepPrivate(db, current) { return }
            _ = try fail(db, current, attempts: current.attempts, code: code, at: stamp)
        }
    }

    func deferOwnModel(_ job: Job) throws {
        let stamp = now()
        try store.database.queue.write { db in
            guard let current = try Self.job(db, id: job.id), current.provider == ProcessingProvider.ownModel.rawValue,
                  current.state == "queued", current.desired else { return }
            if try keepPrivate(db, current) { return }
            let waited = OwnModelRecapRetry.isWaiting(current.error)
            let next = stamp + OwnModelRecapRetry.waitMilliseconds(previousWait: waited)
            try delayOwnModelJobs(db, model: job.model, until: next)
        }
    }

    private func delayOwnModelJobs(_ db: Database, model: String, until next: Int64) throws {
        // Replace the waiting reason, not the retry marks on jobs whose earlier reply failed validation.
        try db.execute(sql: """
            UPDATE job SET next_attempt_at=MAX(next_attempt_at,?), error=? ||
                CASE WHEN INSTR(error,';')>0 THEN SUBSTR(error,INSTR(error,';')) ELSE '' END
              WHERE provider='own_model' AND model=? AND desired=1 AND state='queued'
            """, arguments: [next, OwnModelRecapRetry.waiting, model])
    }

    /// Waking the foreground app gives waiting recaps one new chance without removing their
    /// marker or making the background scheduler poll every time unrelated work runs.
    func wakeOwnModel() throws {
        let stamp = now()
        try store.database.queue.write { db in
            try db.execute(sql: """
                UPDATE job SET next_attempt_at=MIN(next_attempt_at,?) WHERE provider='own_model'
                  AND desired=1 AND state='queued' AND error LIKE 'own_model_waiting%'
                """, arguments: [stamp])
        }
    }

    /// Reopen the original attempt description, never reserve a second purchase to retrieve a reply.
    func serverRecapPrepared(_ db: Database, _ part: ServerFirstRecapHandoff.Part) throws -> Prepared? {
        guard let job = try Self.job(db, id: part.jobID), let provider = ProcessingProvider(rawValue: job.provider),
              let body = job.requestBody else { return nil }
        return Prepared(jobID: job.id, attemptID: part.attemptID, jobKey: job.key, provider: provider,
                        model: job.model, body: body, outputCap: job.outputCap ?? StructuredRequest.defaultCap(.extract))
    }

    /// #942 item 7: an obsolete server part whose request body is gone (Forget) closes its open attempt
    /// as cost unknown and stops, so the handoff can be acknowledged. False while the part is still wanted.
    /// It was paid: the purchase fence stays, as for any charge whose cost is unknown (#944 re-review).
    func closeObsoleteWithoutBody(_ part: ServerFirstRecapHandoff.Part, target: String) throws -> Bool {
        let stamp = now()
        return try store.database.queue.write { db in
            guard let job = try Self.job(db, id: part.jobID) else {
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: target)
                try db.execute(sql: "UPDATE job_attempt SET ended_at=?, outcome='unknown', cost_source='unknown' WHERE id=? AND ended_at IS NULL",
                               arguments: [stamp, part.attemptID])
                return true
            }
            guard !job.desired, job.requestBody == nil else { return false }
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
            try close(db, part.attemptID, outcome: nil, fallback: "unknown", at: stamp)
            if job.state == "sending" { _ = try stop(db, job, at: stamp) }
            return true
        }
    }

    /// Transfer ownership back to the queue only after the server proves no part was sent.
    /// Release the purchase slots and remove the reservation in the same transaction.
    func releaseUnsentServerRecap(_ entry: ServerFirstRecapHandoff, fallback: ServerFirstRecapDelivery.State? = nil,
                                 terminal: ServerFirstRecapHandoff.Failure? = nil) throws {
        let stamp = now()
        try store.database.queue.write { db in
            guard try ServerFirstRecapHandoff.load(db, generation: entry.generation) == entry else { return }
            if let fallback {
                guard try ServerFirstRecapPolicy.dispatchEnabled(db),
                      try ServerFirstRecapPolicy.allowsPhoneFallback(db, state: fallback),
                      try serverRecapAdmitted(db, entry) else { return }
                // A later phone timeout or restart must not switch this generation back to the server.
                try ServerFirstRecapPolicy.recordPhoneOwnership(db, generation: entry.generation)
            }
            for part in entry.parts {
                guard let job = try Self.job(db, id: part.jobID), job.generation == entry.generation else { continue }
                let open = try Bool.fetchOne(db, sql: "SELECT ended_at IS NULL FROM job_attempt WHERE id=? AND job_id=?",
                                             arguments: [part.attemptID, job.id])
                guard open == true else { continue }
                try close(db, part.attemptID, outcome: nil, fallback: "error", at: stamp)
                try Self.closedUnsent(db, part.attemptID)
                try unsentPurchase(db, job: job)
                if try isObsolete(db, job) { _ = try stop(db, job, at: stamp) }
                else if job.state == "sending" {
                    if let terminal { _ = try fail(db, job, attempts: job.attempts, code: terminal.rawValue, at: stamp) }
                    else { _ = try setBack(db, job, counted: false, code: Self.code("cancelled", Self.marks(job.error)), next: stamp, at: stamp) }
                }
            }
            try entry.remove(db)
        }
    }

    /// No automatic send follows an unconfirmed charge. Keep the attempt ledger and let the existing
    /// failed-recap action start another attempt only after the owner chooses to pay again.
    func failServerRecap(_ entry: ServerFirstRecapHandoff, reason: ServerFirstRecapHandoff.Failure, keepHandoff: Bool = false) throws {
        let stamp = now()
        try store.database.queue.write { db in
            _ = try failServerRecap(db, entry, reason: reason, at: stamp, keepHandoff: keepHandoff)
        }
    }

    /// The phone deadline stops new uploads. It never destroys a paid or possibly paid receipt.
    func serverRecapUploadExpired(_ entry: ServerFirstRecapHandoff) throws -> Bool {
        try store.database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT expires_at<=? FROM server_first_recap_handoff WHERE id=?",
                              arguments: [now(), entry.id.uuidString]) == true
        }
    }

    private func failServerRecap(_ db: Database, _ entry: ServerFirstRecapHandoff,
                                 reason: ServerFirstRecapHandoff.Failure, at stamp: Int64, keepHandoff: Bool) throws -> Bool {
        guard try ServerFirstRecapHandoff.load(db, generation: entry.generation) == entry,
              try entry.disposition(db, accountID: entry.accountID) != .acknowledge else { return false }
        if reason.mayHaveBeenCharged { try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(entry.reference.conversationID)) }
        for part in entry.parts {
            guard let job = try Self.job(db, id: part.jobID), job.generation == entry.generation, job.state != "done" else { continue }
            try close(db, part.attemptID, outcome: nil, fallback: "unknown", at: stamp)
            let latest = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM job_attempt WHERE job_id=?", arguments: [job.id])
            guard latest == part.attemptID else { continue }
            if try isObsolete(db, job) { _ = try stop(db, job, at: stamp) }
            else {
                try db.execute(sql: "UPDATE job SET state='failed',response_body=NULL,error=?,updated_at=? WHERE id=?",
                               arguments: [reason.rawValue, stamp, job.id])
            }
        }
        if !keepHandoff { try entry.remove(db) }
        return true
    }

    private func blockUnresolvedFirstRecapPurchase(_ db: Database, job: Job, at stamp: Int64) throws -> Bool {
        if try ServerFirstRecapPolicy.priorUnresolvedPurchase(db, job: job) {
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
        }
        guard try ServerFirstRecapPolicy.purchaseFenced(db, job: job) else { return false }
        if try ServerFirstRecapPolicy.canPrepareOwnerRetry(db, job: job) { return false }
        if try ServerFirstRecapPolicy.retainedFence(db, job: job) {
            _ = try fail(db, job, attempts: job.attempts, code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
            return true
        }
        // Only another generation's open purchase: wait for it to settle (late audio).
        try db.execute(sql: "UPDATE job SET next_attempt_at=MAX(next_attempt_at,?) WHERE generation=? AND state='queued'",
                       arguments: [stamp + Self.openPurchaseWait, job.generation])
        return true
    }

    /// How long a generation waits before checking again on another generation's open purchase.
    static let openPurchaseWait: Int64 = 2 * 60_000

    /// The existing first-recap safety checks, with consent read from the same transaction as the result.
    func serverRecapAdmitted(_ db: Database, _ entry: ServerFirstRecapHandoff) throws -> Bool {
        guard try entry.disposition(db, accountID: entry.accountID) == .waiting,
              try !ServerProcessingMode.onDeviceOnly(db),
              try !RuleProcessingIntervals.conversation(db, id: entry.reference.conversationID).isKeptPrivate,
              try !RecapRecovery.gatesConversation(db, id: entry.reference.conversationID),
              try !inputsPending(db, generation: entry.generation, target: String(entry.reference.conversationID)),
              try authorizeServerRecap(db, entry) else { return false }
        for part in entry.parts {
            guard let job = try Self.job(db, id: part.jobID), let body = job.requestBody, try !isObsolete(db, job) else { return false }
            // Photo settings don't gate it: the server copy (`serverBody`) carries no photo.
            if Self.hasCalendarLine(Self.serverBody(body)), try !Self.settingEnabled(db, CalendarPreferences.enabledKey) { return false }
        }
        return true
    }

    func currentTime() -> Int64 { now() }

    /// Photo access can change outside the database. Re-resolve the exact provider bytes
    /// before admitting a photo-bearing result, without changing the original stored inputs.
    func serverRecapPhotosStillMatch(_ entry: ServerFirstRecapHandoff) async throws -> Bool {
        let prepared = try await store.database.queue.read { db in
            try entry.parts.compactMap { try self.serverRecapPrepared(db, $0) }
        }
        guard prepared.count == entry.parts.count, let first = prepared.first else { return false }
        guard prepared.contains(where: { !PhotoAttachments.identifiers(in: $0.body).isEmpty }) else { return true }
        // The server was sent the text-only copy, so photo access no longer matters; the copy must still match.
        let bodies = prepared.map { Self.serverBody($0.body) }
        return try await store.database.queue.read { db in
            guard let job = try Self.job(db, id: first.jobID) else { return false }
            return try ServerFirstRecapReference.make(db, job: job, requestBodies: bodies) == entry.reference
        }
    }

    private static func settingEnabled(_ db: Database, _ key: String) throws -> Bool {
        (try AccountSettings.object(db, forKey: key) as? NSNumber)?.boolValue ?? false
    }

    /// After an endpoint probe: a pause (saved by the transport first) or a re-probe later.
    /// The job keeps its `routing_probe` code, so it is never resent without another probe.
    func probeSettled(jobID: Int64, paused: Bool) throws {
        let stamp = now()
        try store.database.queue.write { db in
            try db.execute(sql: "UPDATE job SET next_attempt_at=?, updated_at=? WHERE id=? AND state='queued'",
                           arguments: [paused ? stamp : stamp + Self.reprobeDelay, stamp, jobID])
        }
    }

    /// Launch (flow 5 "On launch"): there is no background session, so no `sending` job has a
    /// live task. Each closes its open attempt as `unknown` with cost unknown and goes back to
    /// `queued` (the call may have been paid twice; items are never doubled). Then received
    /// jobs are applied and stray upload files deleted. With `settings` (the persisted choice),
    /// unfinished generations made under other settings are replaced before anything is applied
    /// or sent: a settings change saved just before a kill is never lost (R53). The transport
    /// calls this once per process, before its first pass, so no task of this process is open.
    /// `settings` is read inside each transaction that acts on it, never sampled before (L7).
    func recover(settings: (() -> ConversationBuilder.JobSettings)? = nil) throws {
        let stamp = now()
        try store.database.queue.write { db in
            // Ids first, then a fresh read of each row: stopping one part retires its whole
            // generation, so a sibling's earlier snapshot would still say desired (fix 4, C1).
            for id in try Int64.fetchAll(db, sql: """
                SELECT j.id FROM job j WHERE j.state='sending'
                  AND NOT EXISTS(SELECT 1 FROM setting s WHERE s.key='hosted.current.'||j.generation)
                  AND NOT EXISTS(SELECT 1 FROM server_first_recap_handoff h WHERE h.generation=j.generation) ORDER BY j.id
                """) {
                guard let job = try Self.job(db, id: id), job.state == "sending" else { continue }
                if try Self.stagedOnly(db, job: job) {
                    // #942 item 5: killed after preparing for the server but before its handoff
                    // existed. Nothing left the phone, so the attempt is a known zero, not "may be paid".
                    for attempt in try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [job.id]) {
                        try close(db, attempt, outcome: nil, fallback: "error", at: stamp)
                        try Self.closedUnsent(db, attempt)
                    }
                    if try isObsolete(db, job) { _ = try stop(db, job, at: stamp); continue }
                    try unsentPurchase(db, job: job)
                    _ = try setBack(db, job, counted: false, code: Self.code("upload_file", Self.marks(job.error)), next: stamp, at: stamp)
                    continue
                }
                try db.execute(sql: "UPDATE job_attempt SET ended_at=?, outcome='unknown', cost_source='unknown' WHERE job_id=? AND ended_at IS NULL", arguments: [stamp, job.id])
                // Invariant 8: a part of a generation that can no longer apply is stopped, not requeued.
                if try isObsolete(db, job) { _ = try stop(db, job, at: stamp); continue }
                if try ServerFirstRecapPolicy.isOwnerConfirmedRetry(db, generation: job.generation) {
                    _ = try fail(db, job, attempts: job.attempts + 1, code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
                } else {
                    _ = try setBack(db, job, counted: true, code: Self.code("interrupted", Self.marks(job.error)), next: stamp, at: stamp)
                }
            }
            try db.execute(sql: """
                UPDATE job_attempt SET ended_at=?, outcome='unknown', cost_source='unknown'
                WHERE ended_at IS NULL AND id NOT IN (SELECT attempt_id FROM batch_member WHERE result_at IS NULL)
                  AND NOT EXISTS(SELECT 1 FROM job j JOIN server_first_recap_handoff h ON h.generation=j.generation
                                 WHERE j.id=job_attempt.job_id)
                  AND NOT EXISTS(SELECT 1 FROM job j WHERE j.id=job_attempt.job_id
                                 AND EXISTS(SELECT 1 FROM setting s WHERE s.key='hosted.current.'||j.generation))
                """, arguments: [stamp])
        }
        if let settings { try replaceGenerations(settings: settings) }
        _ = try applyReady(settings: settings)
        try cleanupUploads()
    }
    func recover(settings: ConversationBuilder.JobSettings) throws { try recover(settings: { settings }) }

    private func close(_ db: Database, _ attempt: Int64, outcome parsed: Result<StructuredResult, ProviderFailure>?, fallback: String, at stamp: Int64) throws {
        var outcome = fallback
        var usage = ProviderUsage(), cost = ProviderCost.unknown, responseID: String?
        switch parsed {
        case .success(let result)?:
            outcome = result.outcome == .incomplete ? "incomplete" : result.outcome == .completed ? "ok" : "error"
            usage = result.usage; cost = result.cost; responseID = result.responseID
        case .failure(let failure)?:
            outcome = "error"; usage = failure.usage; cost = failure.cost; responseID = failure.responseID
        case nil: break
        }
        try db.execute(sql: """
            UPDATE job_attempt SET ended_at=?, outcome=?, input_tokens=?, cached_tokens=?, output_tokens=?, reasoning_tokens=?,
              cost_microusd=?, cost_source=?, response_id=? WHERE id=? AND ended_at IS NULL
            """, arguments: [stamp, outcome, usage.inputTokens, usage.cachedTokens, usage.outputTokens, usage.reasoningTokens,
                             cost.microUSD, cost.source.rawValue, responseID, attempt])
        if db.changesCount > 0 { try ClaudeLedger.record(db, table: "job_attempt", id: attempt, usage: usage) }
        try Self.clearStaging(db, attempt: attempt)
    }

    /// Back to `queued` with the normal backoff (1 min, 5 min, 30 min, 2 h), or `failed` after 5
    /// counted attempts. An uncounted setback (auth, offline, or a pre-send cancel) never fails the job.
    private func setBack(_ db: Database, _ job: Job, counted: Bool, code: String, next: Int64?, at stamp: Int64) throws -> Receipt {
        let attempts = job.attempts + (counted ? 1 : 0)
        if counted && attempts >= Self.maxAttempts { return try fail(db, job, attempts: attempts, code: code, at: stamp) }
        let when = next ?? stamp + Self.backoff[max(0, min(attempts, Self.backoff.count) - 1)]
        return try requeue(db, job, attempts: attempts, next: when, code: code, at: stamp)
    }

    /// The one way back to `queued` after an attempt. A part whose sibling failed meanwhile is
    /// failed instead (invariant 4): nothing more of that generation is sent until a Retry.
    private func requeue(_ db: Database, _ job: Job, attempts: Int, next: Int64, code: String,
                         body: Data? = nil, cap: Int? = nil, at stamp: Int64) throws -> Receipt {
        if try Improve.isCancelled(db, generation: job.generation) { return try stop(db, job, at: stamp) }
        // Desired is read from the row, not the caller's copy: a generation retired since that copy
        // was read is stopped (invariant 5), never parked as `queued` with its body (fix 4, C1).
        if !(try Bool.fetchOne(db, sql: "SELECT desired FROM job WHERE id=?", arguments: [job.id]) ?? false) {
            return try stop(db, job, at: stamp)
        }
        if try siblingFailed(db, job) {
            return try fail(db, job, attempts: attempts, code: Self.code("sibling_failed", Self.marks(code)), at: stamp)
        }
        try db.execute(sql: """
            UPDATE job SET state='queued', attempts=?, next_attempt_at=?, error=?, request_body=COALESCE(?,request_body),
              output_cap=COALESCE(?,output_cap), updated_at=? WHERE id=?
            """, arguments: [attempts, next, code, body, cap, stamp, job.id])
        return .requeued
    }

    /// The one way to `failed`. In the same transaction every `held` or `queued` part of the
    /// generation fails too, bodies kept (invariant 4): the generation cannot apply until a Retry,
    /// so none of its parts is paid for meanwhile. Received parts keep their result and wait.
    private func fail(_ db: Database, _ job: Job, attempts: Int, code: String, at stamp: Int64) throws -> Receipt {
        try db.execute(sql: "UPDATE job SET state='failed', attempts=?, error=?, updated_at=? WHERE id=?", arguments: [attempts, code, stamp, job.id])
        try db.execute(sql: """
            UPDATE job SET state='failed', error='sibling_failed', updated_at=? WHERE generation=? AND id!=? AND state IN ('held','queued') AND part<=parts
            """, arguments: [stamp, job.generation, job.id])
        try ServerFirstRecapPolicy.prunePhoneOwnership(db)
        return .failed
    }

    /// A malformed result: retried once, then failed. The count is a durable mark, so an offline
    /// or interrupted attempt in between cannot buy another paid send.
    private func malformed(_ db: Database, _ job: Job, _ marks: Marks, at stamp: Int64) throws -> Receipt {
        if marks.malformed >= 1 { return try fail(db, job, attempts: job.attempts + 1, code: Self.code("malformed", marks), at: stamp) }
        return try setBack(db, job, counted: true, code: Self.code("malformed", Marks(routing: marks.routing, malformed: marks.malformed + 1)), next: stamp, at: stamp)
    }

    private func siblingFailed(_ db: Database, _ job: Job) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE generation=? AND id!=? AND state='failed' AND part<=parts)",
                          arguments: [job.generation, job.id]) ?? false
    }

    /// Invariant 5 for a part whose attempt ended with no usable result (or was cut off by a kill):
    /// it is superseded with its bodies and inputs gone, and its generation stops as a whole.
    private func stop(_ db: Database, _ job: Job, at stamp: Int64) throws -> Receipt {
        try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [job.id])
        try db.execute(sql: """
            UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL, response_body=NULL, inputs_unknown=0, updated_at=? WHERE id=?
            """, arguments: [stamp, job.id])
        try retire(db, generation: job.generation, at: stamp)
        return .superseded
    }

    /// Invariant 5: a generation that can no longer apply stops as a whole, in one transaction.
    /// Nothing of it is desired; its unsent parts are superseded with bodies and inputs gone; each
    /// received part is recorded with `applied = 0` and cleared (R60). Parts still in flight are
    /// stopped the same way when their attempt ends.
    private func retire(_ db: Database, generation: String, at stamp: Int64) throws {
        try db.execute(sql: "UPDATE job SET desired=0 WHERE generation=? AND state!='done'", arguments: [generation])
        try ExtractionJobs.supersedeUnsent(db, where: "generation=?", arguments: [generation], now: stamp)
        for job in try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND state='received'", arguments: [generation]).map(Job.init) {
            try drainObsolete(db, job, at: stamp)
        }
    }

    private static func parses(_ json: ProviderJSON?, kind: ProcessingRequestKind) -> Bool {
        guard let json, let data = try? JSONEncoder().encode(json) else { return false }
        if kind == .day || kind == .week {
            // Shape and limits at receive (decision 6); unknown refs are pruned at apply.
            return (try? RollupValidator().validate(data, kind: kind.rawValue)) != nil
        }
        return (try? ExtractionValidator().validate(data, sourceMap: [:], people: [], threads: [], existingPeople: [])) != nil
    }

    /// Rewrites only the output limit (R67): `max_output_tokens` on xAI, twice the visible cap
    /// as `max_tokens` on OpenRouter. Only the digits of that one integer change; every other
    /// byte (the schema in its written order, the extraction input) is kept. Anything unexpected throws.
    static func doubledBody(_ body: Data, provider: ProcessingProvider, cap: Int, model: String? = nil) throws -> Data {
        let name = provider == .xai || provider == .openai ? "max_output_tokens" : "max_tokens"
        // OpenAI's adapter sends twice the visible cap (reasoning shares it), up to the model's limit.
        let value: Int
        switch provider {
        case .xai: value = cap
        // LIVE1: a live-list model's own limit when the job names it.
        case .openai: value = min(cap * 2, model.map(AIModels.maxOutputTokens(model:)) ?? OpenAIAPI.maxOutputTokens)
        case .google: value = min(cap * 2, model.map(AIModels.maxOutputTokens(model:)) ?? GeminiAPI.maxOutputTokens)
        default: value = cap * 2
        }
        let needle = Data("\"\(name)\":".utf8)
        guard let found = body.range(of: needle),
              body.range(of: needle, in: found.upperBound..<body.endIndex) == nil else { throw ProviderError.invalidRequest }
        var end = found.upperBound
        while end < body.endIndex, (0x30...0x39).contains(body[end]) { end += 1 }
        guard end > found.upperBound, end < body.endIndex, body[end] == 0x2C || body[end] == 0x7D else { throw ProviderError.invalidRequest }
        var out = body
        out.replaceSubrange(found.upperBound..<end, with: Data(String(value).utf8))
        // The result must mean the input with that one integer changed (a nested hit would not).
        guard var before = try JSONSerialization.jsonObject(with: body) as? [String: Any], before[name] is NSNumber,
              let after = try JSONSerialization.jsonObject(with: out) as? [String: Any] else { throw ProviderError.invalidRequest }
        before[name] = value
        guard (before as NSDictionary).isEqual(to: after) else { throw ProviderError.invalidRequest }
        return out
    }

    // MARK: - Settings change (R53)

    /// Every target whose desired generation is not `done` and was made under other settings
    /// gets a complete new generation; the old one is superseded whole in the same transaction.
    @discardableResult
    func replaceGenerations(settings: ConversationBuilder.JobSettings) throws -> Int { try replaceGenerations(settings: { settings }) }

    /// `settings` is read inside the transaction, so the choice acted on is the one persisted
    /// when the rows are written (L7).
    @discardableResult
    func replaceGenerations(settings read: () -> ConversationBuilder.JobSettings) throws -> Int {
        let stamp = now()
        return try store.database.queue.write { db in
            // Review 921: no local expiry here. A handoff is settled only after the server is asked (ServerFirstRecapDelivery).
            let settings = read()
            // FGT4: a rewrite held for the delete recovery keeps its row; a new generation would be queued, unheld.
            try ExtractionJobs.supersedeUnsent(db, where: "kind='extract' AND reason='transcript_replaced' AND route='live' AND state='queued' AND attempts=0 AND request_body IS NULL AND next_attempt_at=updated_at+120000 AND created_at=updated_at", arguments: [], now: stamp)
            let rows = try Row.fetchAll(db, sql: """
                SELECT MIN(id) AS first_id,generation,kind,target,reason,provider,model,effort,prompt_version,schema_version,MAX(contract_refresh) AS contract_refresh FROM job
                WHERE kind IN ('extract','day','week') AND desired=1 AND state!='done'
                  AND NOT (state='held' AND error IN ('\(ForgetSweepRepair.heldError)','\(RecapRecovery.unmatchedError)','\(RecapRecovery.gatedError)'))
                GROUP BY generation ORDER BY MIN(id)
                """)
            var queued = 0
            for row in rows {
                // ASK-R: an explicit, confirmed Claude run keeps its chosen wire.
                if (row["reason"] as String) == "ask" { continue }
                // Each kind against its own derived settings (P8): a week's `medium` is not a change.
                // A first recap uses the first-recap model; a picked-model job keeps its pick.
                let kind: String = row["kind"], reason: String = row["reason"]
                if kind == "extract", try ExtractionJobs.requiresOwnerRetry(db, target: row["target"]) { continue }
                let first = try Self.job(db, id: row["first_id"])
                let wanted = try Self.routed(db, kind: kind, reason: reason, target: row["target"],
                                             first.map { Self.wanted($0, settings) } ?? settings.forJob(kind: kind, reason: reason))
                // A formatting-only app upgrade must not discard a stored request or paid reply.
                if let first, Self.matches(first, settings) { continue }
                let same = (row["provider"] as String) == wanted.provider && (row["model"] as String) == wanted.model
                    && (row["effort"] as String) == wanted.effort && (row["prompt_version"] as Int) == wanted.promptVersion
                    && (row["schema_version"] as Int) == wanted.schemaVersion
                let contractOnly = (row["provider"] as String) == wanted.provider && (row["model"] as String) == wanted.model
                    && (row["effort"] as String) == wanted.effort && !same
                let explicit = ["improve", "transcript_replaced"].contains(row["reason"] as String)
                    || ((row["reason"] as String) == "stale" && !(row["contract_refresh"] as Bool))
                if kind == "extract", contractOnly, !explicit,
                   try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM conversation c JOIN run r ON r.id=c.run_id
                      WHERE CAST(c.id AS TEXT)=? AND c.end_time<? AND r.input_rev=c.transcript_rev)
                    """, arguments: [row["target"] as String, stamp - Self.contractWindow]) == true {
                    try retire(db, generation: row["generation"], at: stamp)
                    continue
                }
                if try keepsLegacyBatch(db, generation: row["generation"], settings: wanted) { continue }
                guard !same, try replace(db, kind: kind, target: row["target"], reason: row["reason"], settings: kind == "extract" ? wanted : settings, now: stamp, contractRefresh: row["contract_refresh"]) else { continue }
                queued += 1
            }
            return queued
        }
    }

    static let contractWindow: Int64 = 7 * 86_400_000

    /// Write Recap With (ROUT4): a first recap of a conversation that started while a routine chose a model is
    /// written by that model, at the first-recap effort (or the nearest that vendor has). A model the owner picked
    /// (Improve, the wand, an Ask redo) and every other kind keep `settings`.
    static func routed(_ db: Database, kind: String, reason: String, target: String,
                       _ settings: ConversationBuilder.JobSettings) throws -> ConversationBuilder.JobSettings {
        guard kind == "extract", settings.provider != ProcessingProvider.ownModel.rawValue,
              !ConversationBuilder.JobSettings.pickedModelReasons.contains(reason),
              let model = try RuleProcessingIntervals.recapModel(db, conversation: target), model != settings.model else { return settings }
        return settings.picking(model)
    }

    static func previousContract(_ db: Database, conversation: Int64, revision: Int64, settings: ConversationBuilder.JobSettings) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND input_rev=?
              AND provider=? AND model=? AND effort=? AND (prompt_version!=? OR schema_version!=?)
              AND (prompt_version<? OR schema_version<?))
            """, arguments: [String(conversation), revision, settings.provider, settings.model, settings.effort, settings.promptVersion, settings.schemaVersion,
                             ExtractionContract.refreshPromptVersion, ExtractionContract.refreshSchemaVersion]) ?? false
    }

    /// Shared by automatic recent refresh and the recap-open path; never revives a failed
    /// current key. Explicit Improve owns retries and the one-time CS2 pass is unchanged.
    @discardableResult
    static func refreshContract(_ db: Database, conversation id: Int64, settings: ConversationBuilder.JobSettings, now: Int64) throws -> Bool {
        // A refresh is a first recap (no recap is published yet), so it is keyed on the first-recap model.
        let settings = settings.forJob(kind: "extract", reason: "stale")
        // AIQ1: a written recap is final. Contract drift can only refresh a conversation whose
        // first recap has not been published yet.
        guard try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(id)]) == true else { return false }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.transcript_rev,r.prompt_version,r.schema_version,r.origin FROM conversation c JOIN run r ON r.id=c.run_id
            WHERE c.id=? AND c.state='closed' AND r.input_rev<c.transcript_rev
            """, arguments: [id]) else { return false }
        let revision: Int64 = row["transcript_rev"]
        if (row["origin"] as String) == "device" {
            guard try previousContract(db, conversation: id, revision: revision, settings: settings) else { return false }
        } else {
            guard (row["origin"] as String) == "cloud",
                  (row["prompt_version"] as Int) != settings.promptVersion || (row["schema_version"] as Int) != settings.schemaVersion,
                  // TPL-A: a recap already at the layout-free contract is current enough; no regeneration.
                  (row["prompt_version"] as Int) < ExtractionContract.refreshPromptVersion
                    || (row["schema_version"] as Int) < ExtractionContract.refreshSchemaVersion else { return false }
        }
        let key = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: revision, settings: settings).key
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE job_key=? AND state!='superseded')", arguments: [key]) == true { return false }
        try ExtractionJobs.queue(db, target: String(id), rev: revision, reason: "stale", settings: settings, now: now, contractRefresh: true)
        return true
    }

    /// OR1: already-paid xAI batch work may finish on its own wire during the provider switch.
    /// Only the equivalent OpenRouter model qualifies; any real model/revision change still replaces it.
    private func keepsLegacyBatch(_ db: Database, generation: String, settings: ConversationBuilder.JobSettings) throws -> Bool {
        guard settings.provider == "openrouter" else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job j JOIN batch_member bm ON bm.job_id=j.id
              WHERE j.generation=? AND j.provider='xai' AND j.kind='extract' AND j.state IN ('batched','received')
                AND ?='x-ai/' || j.model AND j.effort=?
                AND ((j.prompt_version=? AND j.schema_version=?) OR
                     (?=? AND ?=? AND j.prompt_version=8 AND j.schema_version=3 AND j.request_body IS NOT NULL)))
              AND NOT EXISTS(SELECT 1 FROM job WHERE generation=? AND state NOT IN ('batched','received','done'))
            """, arguments: [generation, settings.model, settings.effort, settings.promptVersion, settings.schemaVersion,
                             settings.promptVersion, ExtractionContract.promptVersion, settings.schemaVersion, ExtractionContract.schemaVersion,
                             generation]) ?? false
    }

    /// Same processing choice, including stored pre-template requests which remain readable.
    /// Unbuilt jobs still move to the current contract; real provider/model/effort changes replace.
    static func matches(_ job: Job, _ persisted: ConversationBuilder.JobSettings) -> Bool {
        let settings = wanted(job, persisted)
        let templateUpgrade = job.requestBody != nil && (job.kind == "extract"
            ? job.promptVersion == 8 && job.schemaVersion == 3
                && settings.promptVersion == ExtractionContract.promptVersion && settings.schemaVersion == ExtractionContract.schemaVersion
            // TTR1: a request already built under any earlier rollup contract stays readable
            // (the validator still accepts the older body), so it is kept, never restarted.
            : job.promptVersion <= RollupContract.promptVersion && job.schemaVersion <= RollupContract.schemaVersion
                && settings.promptVersion == RollupContract.promptVersion && settings.schemaVersion == RollupContract.schemaVersion)
        return job.provider == settings.provider && job.model == settings.model && job.effort == settings.effort
            && ((job.promptVersion == settings.promptVersion && job.schemaVersion == settings.schemaVersion) || templateUpgrade)
    }

    /// The settings `job` should be under now. A first recap follows the first-recap model; an extraction
    /// whose model the owner picked (Improve, the wand, an Ask redo) keeps that model. Only a contract change
    /// replaces it, so a later settings change never discards or re-buys their choice. A rollup follows
    /// the improve model (`forKind`).
    static func wanted(_ job: Job, _ persisted: ConversationBuilder.JobSettings) -> ConversationBuilder.JobSettings {
        guard job.kind == "extract", ConversationBuilder.JobSettings.pickedModelReasons.contains(job.reason),
              AIModels.vendor(of: job.model) != nil else {
            return persisted.forJob(kind: job.kind, reason: job.reason)
        }
        return ConversationBuilder.JobSettings(provider: job.provider, model: job.model, effort: job.effort,
                                               promptVersion: persisted.promptVersion, schemaVersion: persisted.schemaVersion)
    }

    /// Queues the target's generation under `settings` at its current revision, which supersedes
    /// every other unfinished generation of the target in this transaction. Closed conversations
    /// only. A rollup target is only retired here (P8 fix 1): the scheduler queues it again.
    private func replace(_ db: Database, kind: String = "extract", target: String, reason: String,
                         settings: ConversationBuilder.JobSettings, now stamp: Int64, contractRefresh: Bool = false) throws -> Bool {
        if kind != "extract" {
            // A rollup is retired, not re-queued (P8 fix 1): whether and when the scope is built
            // again is `RollupScheduler.consider`'s call (current, empty, provisional wait, the
            // 30-minute rule, a failed key at 5 attempts), and the next pass under the new
            // settings makes it. Re-queueing here would skip all of those.
            try db.execute(sql: "UPDATE job SET desired=0 WHERE kind=? AND target=? AND state!='done'", arguments: [kind, target])
            try ExtractionJobs.supersedeUnsent(db, where: "kind=? AND target=?", arguments: [kind, target], now: stamp)
            return true
        }
        guard let id = Int64(target),
              let conv = try Row.fetchOne(db, sql: "SELECT state,transcript_rev FROM conversation WHERE id=?", arguments: [id]),
              (conv["state"] as String) == "closed" else { return false }
        try ExtractionJobs.queue(db, target: target, rev: conv["transcript_rev"], reason: reason, settings: settings, now: stamp, contractRefresh: contractRefresh)
        return true
    }

    // MARK: - Building the request (flow 2)

    /// Shared with the rollup request build (P8), so a run's inputs are read one way.
    struct Inputs {
        var spans = Set<[Int64]>()
        var people = Set<Int64>()
        var threads = Set<Int64>()
        /// `[segment, start, end]`: a span of one import segment (IM3); `spans` stay the pendant lane's.
        var segmentSpans = Set<[Int64]>()
        /// R140: something that went in has provenance nothing records, so it may hold any span's words.
        var unknown = false
        func isAfter(_ cutoff: Int64) -> Bool {
            !unknown && spans.allSatisfy { $0[0] > cutoff } && segmentSpans.allSatisfy { $0[1] > cutoff }
        }

        mutating func formUnion(_ other: Inputs) {
            spans.formUnion(other.spans); people.formUnion(other.people); threads.formUnion(other.threads); segmentSpans.formUnion(other.segmentSpans)
            unknown = unknown || other.unknown
        }
    }

    /// A run's inputs are the `job_input` rows of every job of its generation; a run with no job
    /// (device, journal replay) read only its own conversation's lines (Data model, R57 a, c).
    func runInputs(_ db: Database, run: Int64?) throws -> Inputs { try Self.recordedInputs(db, run: run) }

    /// `runInputs`, static so the store's journal write, KEEP's union all read
    /// it the same way: the one rule. R140: unknown when any job of the generation has `inputs_unknown`, when the
    /// run's row is gone, and for a run with no job that names no conversation here (the shared `journal_replay`
    /// run, or a device run whose conversation is gone).
    ///
    /// Fix 6: a run with no job read its conversation's lines at `run.input_rev`, which nothing records. Its span
    /// as it stands now is what the run read only while the conversation still has that revision; once a split,
    /// combine, Separate again, span change or forget has moved it on, the run's words may come from lines the
    /// conversation no longer holds, so the inputs are unknown. The current span is still recorded, as a job's
    /// unknown generation records its rows, so a reader of it as PREVIOUS keeps what Forget had (R57 a).
    static func recordedInputs(_ db: Database, run: Int64?) throws -> Inputs {
        var inputs = Inputs()
        guard let run else { return inputs }
        guard let row = try Row.fetchOne(db, sql: "SELECT job_id,target,input_rev FROM run WHERE id=?", arguments: [run]) else {
            inputs.unknown = true
            return inputs
        }
        if let job: Int64 = row["job_id"] {
            let generation = "SELECT id FROM job WHERE generation=(SELECT generation FROM job WHERE id=?)"
            for input in try Row.fetchAll(db, sql: "SELECT start_time,end_time,person_id,thread_id,segment_id FROM job_input WHERE job_id IN (\(generation))", arguments: [job]) {
                if let start: Int64 = input["start_time"], let end: Int64 = input["end_time"] {
                    if let segment: Int64 = input["segment_id"] { inputs.segmentSpans.insert([segment, start, end]) } else { inputs.spans.insert([start, end]) }
                }
                if let person: Int64 = input["person_id"] { inputs.people.insert(person) }
                if let thread: Int64 = input["thread_id"] { inputs.threads.insert(thread) }
            }
            inputs.unknown = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE id IN (\(generation)) AND inputs_unknown=1)", arguments: [job]) ?? true
        } else if let id = Int64(row["target"] as String),
                  let span = try Row.fetchOne(db, sql: "SELECT start_time,end_time,transcript_rev FROM conversation WHERE id=?", arguments: [id]) {
            inputs.spans.insert([span["start_time"], span["end_time"]])
            inputs.unknown = (span["transcript_rev"] as Int64) != (row["input_rev"] as Int64)
        } else {
            inputs.unknown = true
        }
        return inputs
    }

    /// R140: an item's provenance. Its own `item_input` rows when it has any (a restore wrote them: spans, or one
    /// `unknown` row); otherwise its run's (`recordedInputs`). A restored item with no rows reads its no-job
    /// `journal_replay` run, which is unknown.
    static func itemInputs(_ db: Database, item: Int64) throws -> Inputs {
        let rows = try Row.fetchAll(db, sql: "SELECT start_time,end_time,unknown FROM item_input WHERE item_id=?", arguments: [item])
        guard rows.isEmpty else {
            var inputs = Inputs()
            for row in rows {
                if let start: Int64 = row["start_time"], let end: Int64 = row["end_time"] { inputs.spans.insert([start, end]) }
                if row["unknown"] as Bool { inputs.unknown = true }
            }
            return inputs
        }
        return try recordedInputs(db, run: Int64.fetchOne(db, sql: "SELECT run_id FROM item WHERE id=?", arguments: [item]))
    }

    /// Builds the parts of the job's generation that have no body, in this transaction, and
    /// writes `request_body`, `source_map`, `output_cap` and `job_input` for each (P2 decision 7:
    /// the builder queues `parts = 1`; the split belongs to the request build). Invariants 1 and 2:
    /// with no live part every part is written from one split and rows past it are retired; with
    /// a live part a missing part is filled in only when the new split has the same parts and
    /// the same line ranges for every live part. Otherwise it waits while a part is in flight,
    /// then restarts the generation whole. Returns false when nothing may be sent now.
    private func buildGeneration(_ db: Database, job: Job, now stamp: Int64,
                                 hosted: HostedCloudUsage.RequestLimit? = nil, joinedAfter: Int64? = nil, ownContext: Int? = nil) throws -> Bool {
        var rows = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? ORDER BY part", arguments: [job.generation]).map(Job.init)
        func failGeneration(_ code: String) throws -> Bool {
            try db.execute(sql: "UPDATE job SET state='failed', error=?, updated_at=? WHERE generation=? AND state IN ('held','queued') AND part<=parts",
                           arguments: [code, stamp, job.generation])
            return false
        }
        guard let conversationID = Int64(job.target),
              let conv = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=?", arguments: [conversationID]),
              (conv["state"] as String) != "merged", job.inputRev >= (conv["transcript_rev"] as Int64) else {
            // Stale: the generation stops as a whole (invariant 5).
            try retire(db, generation: job.generation, at: stamp)
            return false
        }
        guard (conv["state"] as String) == "closed" else { return false }
        guard job.promptVersion == ExtractionContract.promptVersion, job.schemaVersion == ExtractionContract.schemaVersion,
              let provider = ProcessingProvider(rawValue: job.provider), let effort = ProcessingEffort(rawValue: job.effort) else {
            return try failGeneration("contract_mismatch")
        }
        let start: Int64 = conv["start_time"], end: Int64 = conv["end_time"]
        let day: String = conv["day"]
        let importID: Int64? = conv["import_id"]
        var inputs = Inputs()
        if let importID {
            // IM3: an import's request names each of its segments with the span it covers, never a bare span.
            for row in try Row.fetchAll(db, sql: """
                SELECT s.id,CAST(round(s.start_time*1000) AS INTEGER) AS lo,CAST(round(COALESCE(s.end_time,s.start_time)*1000) AS INTEGER) AS hi,
                  (SELECT MAX(CAST(round(t.end_time*1000) AS INTEGER)) FROM transcript_chunk t WHERE t.segment_id=s.id) AS chunk_end
                FROM segment s WHERE s.import_id=? ORDER BY s.id
                """, arguments: [importID]) {
                let lo: Int64 = row["lo"]
                inputs.segmentSpans.insert([row["id"], lo, max(lo, row["hi"] as Int64, (row["chunk_end"] as Int64?) ?? lo)])
            }
        } else {
            inputs.spans.insert([start, end])
        }

        // PREVIOUS: the conversation just before it that day, only when it has a summary (R58).
        // Pendant lane only: an import has none, and is never a pendant conversation's (C8).
        var previous: ExtractionInputBuilder.Previous?
        if importID == nil, let before = try Row.fetchOne(db, sql: """
            SELECT id,start_time,end_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND day=? AND start_time<? AND id!=?
            ORDER BY start_time DESC,id DESC LIMIT 1
            """, arguments: [day, start, conversationID]),
           joinedAfter.map({ (before["start_time"] as Int64) > $0 }) ?? true,
           try !RuleProcessingIntervals.conversation(db, id: before["id"]).isKeptPrivate,
           let summary = try Row.fetchOne(db, sql: "SELECT body,run_id FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(before["id"] as Int64)]),
           let body = try? JSONSerialization.jsonObject(with: Data((summary["body"] as String).utf8)) as? [String: Any] {
            var context = try runInputs(db, run: summary["run_id"])
            // A newer recap may itself have read older material, or have unknown provenance.
            if joinedAfter.map({ context.isAfter($0) }) ?? true {
                previous = .init(startTime: before["start_time"], endTime: before["end_time"],
                                 title: body["title"] as? String ?? "", gist: body["gist"] as? String ?? "")
                inputs.spans.insert([before["start_time"], before["end_time"]])
                // R139 (and R140): PREVIOUS is context, not a source; its run's inputs are recorded
                // for Forget (R57 a), but an unknown there never makes this run unknown.
                context.unknown = false
                inputs.formUnion(context)
            }
        }
        // R173: the soft pause before a pendant conversation, with the other side's last lines, so
        // the model can say whether the talk continues across it. Not over an owner's Separate.
        var pauseBefore: ExtractionInputBuilder.Pause?
        var sleeps: [ConversationRules.Sleep] = []
        if importID == nil {
            sleeps = try ConversationRules.sleeps(db, from: start, to: end)
            if let before = try Row.fetchOne(db, sql: """
                SELECT id,start_time,end_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND end_time<=? AND id!=?
                ORDER BY end_time DESC,id DESC LIMIT 1
                """, arguments: [start, conversationID]),
               joinedAfter.map({ (before["start_time"] as Int64) > $0 }) ?? true,
               try !RuleProcessingIntervals.conversation(db, id: before["id"]).isKeptPrivate,
               ConversationOperations.joinable(db, after: before["end_time"], before: start),
               try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_separation WHERE at_time=?", arguments: [start]) == 0,
               try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment WHERE kind='split' AND origin='manual' AND undone_at IS NULL AND at_time=?", arguments: [start]) == 0 {
                let beforeEnd: Int64 = before["end_time"]
                let stops = try ConversationRules.stops(db, from: beforeEnd - ConversationRules.hardGap, to: start + ConversationRules.hardGap)
                let ending = Array((try ConversationTranscript.read(db, conversationID: before["id"], store: store)?.lines ?? []).suffix(8))
                pauseBefore = .init(gap: start - beforeEnd,
                                    slept: ConversationRules.slept(try ConversationRules.sleeps(db, from: beforeEnd, to: start), from: beforeEnd, to: start),
                                    placeChanged: ConversationRules.placeChanged(stops, before: beforeEnd, after: start), ending: ending)
                // Its words went in as context (R57 a).
                if let first = ending.first { inputs.spans.insert([first.startTime, beforeEnd]) }
            }
        }
        var people = try PeopleTopicsStore.extractionPeople(db, conversationID: conversationID)
        // CTXI1: a linked contact's names and relationship, for the PEOPLE line only.
        if try AccountSettings(database: store.database).bool(forKey: ContactsPreferences.enabledKey) {
            people = try PersonContactLinks.decorate(db, people: people)
        }
        let threads: [ExtractionThread]
        if let joinedAfter {
            // Hosted context: current names, spellings and aliases only; no relationship from contacts,
            // and topics need at least one linked conversation that is eligible now.
            people = people.map { person in
                var clean = person
                clean.relation = nil
                return clean
            }
            threads = try Self.hostedThreads(db, joinedAt: joinedAfter)
        } else {
            threads = try Row.fetchAll(db, sql: """
                SELECT t.id,t.title,t.last_seen,t.owner_named,(SELECT COUNT(*) FROM conversation_thread ct WHERE ct.thread_id=t.id) AS n
                FROM thread t WHERE t.hidden=0
                """).map {
                ExtractionThread(id: $0["id"], title: $0["title"], lastSeen: $0["last_seen"], conversations: $0["n"], ownerNamed: $0["owner_named"])
            }
        }
        var keep: [ExtractionInputBuilder.FrozenItem] = [], dropped: [ExtractionInputBuilder.FrozenItem] = []
        for item in try Row.fetchAll(db, sql: """
            SELECT id,kind,text,owner_state,run_id FROM item WHERE conversation_id=? AND owner_state IN ('confirmed','edited','dropped') ORDER BY id
            """, arguments: [conversationID]) {
            let provenance = try Self.itemInputs(db, item: item["id"])
            guard joinedAfter.map({ provenance.isAfter($0) }) ?? true else { continue }
            let frozen = ExtractionInputBuilder.FrozenItem(id: item["id"], kind: item["kind"], text: item["text"])
            if (item["owner_state"] as String) == "dropped" { dropped.append(frozen) } else { keep.append(frozen) }
            for source in try Row.fetchAll(db, sql: "SELECT segment_id,start_time,end_time FROM item_source WHERE item_id=?", arguments: [item["id"] as Int64]) {
                if importID != nil { inputs.segmentSpans.insert([source["segment_id"], source["start_time"], source["end_time"]]) }
                else { inputs.spans.insert([source["start_time"], source["end_time"]]) }
            }
            // R140: a KEEP (or DROPPED) item's own provenance, which a restore carries; unknown makes this run unknown.
            inputs.formUnion(provenance)
        }
        let place = importID != nil ? nil : try (conv["place_id"] as Int64?).flatMap { try String.fetchOne(db, sql: "SELECT \(PlaceStore.displayNameSQL) FROM place p WHERE p.id=?", arguments: [$0]) }
        try SpeakerStore(database: store.database).assignPendingClusters(db)
        let transcript = try ConversationTranscript.read(db, conversationID: conversationID, store: store)
        let lines = transcript?.lines ?? []
        guard !lines.isEmpty else { return try failGeneration("no_transcript") }
        var context = ExtractionInputBuilder.Context(startTime: start, endTime: end, timeZone: store.timeZone, placeName: place,
                                                     previous: previous, people: people, threads: threads, keep: keep, dropped: dropped, lines: lines,
                                                     source: transcript?.source, pauseBefore: pauseBefore, sleeps: sleeps)
        // TPL-A: the outline frozen at the conversation's creation, so every part, retry and upgrade sends the same one.
        // LAY1: the built-in outline is Auto and sends no TEMPLATE line.
        let outline = try RecapTemplates.conversationOutline(db, id: conversationID)
        context.template = RecapTemplates.isAuto(outline) ? nil : outline
        // TPLCTX: the owner's note goes on its own line, with or without headings.
        context.note = RecapTemplates.context(outline)
        let speakerStore = SpeakerStore(database: store.database)
        context.speakers = try speakerStore.speakers(db, turns: speakerStore.turns(db, conversationID: conversationID)).compactMap { speaker in
            guard let id = speaker.personID, let person = people.first(where: { $0.id == id }), speaker.nonPersonReason == nil else { return nil }
            return .init(number: speaker.number, personID: id, name: speaker.label, ownerNamed: person.ownerNamed || speaker.assignment == .owner)
        }
        if importID == nil, try AccountSettings(database: store.database).bool(forKey: CalendarPreferences.enabledKey) {
            context.calendar = try ConversationHints.invite(db, conversation: conversationID)
            context.allDay = try ConversationHints.allDay(db, start: start, end: end)
        }
        // Library-wide prompt examples are not scoped to enrollment.
        if joinedAfter == nil, importID == nil, ConversationLearning.fewShotEnabled {
            let features = try ConversationLearning.features(db, conversation: conv, root: store.database.storageRoot, timeZone: store.timeZone)
            context.classificationFeatures = features
            context.ownerLabels = ConversationLearning.fewShot(try ConversationLearning.examples(db), for: features, excluding: conversationID)
        }
        // IMP1: a few of the owner's own importance marks, as preferences for signal. Like PREVIOUS, each example's
        // title and gist went in as context (R57 a): its span and its run's inputs are this run's inputs too.
        if joinedAfter == nil, importID == nil, ConversationImportance.examplesEnabled {
            let examples = try ConversationImportance.examples(db, excluding: conversationID,
                                                               people: Set(context.speakers.map(\.personID)), place: conv["place_id"])
            for example in examples {
                inputs.spans.insert([example.start, example.end])
                if let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM summary WHERE scope='conversation' AND scope_key=?",
                                                arguments: [String(example.conversationID)]) {
                    var read = try runInputs(db, run: run)
                    read.unknown = false
                    inputs.formUnion(read)
                }
            }
            context.ownerMarks = examples
        }
        let schema = try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8))
        var hostedResponseFormatBytes = 0
        var builder = ExtractionInputBuilder()
        if let estimateTokens { builder.estimateTokens = estimateTokens }
        if let hosted {
            hostedResponseFormatBytes = try HostedChatWire.encodedByteCount(
                HostedChatWire.responseFormat(schemaName: Self.schemaName, schema: schema))
            builder.separatesRequestFraming = true
            builder.framingTokens = HostedChatWire.framingTokens(system: ExtractionContract.prompt,
                                                                   responseFormatBytes: hostedResponseFormatBytes)
            builder.tokenLimit = hosted.maxInputTokens + 1
        }
        if provider == .ownModel {
            let window = ownContext ?? OwnModelClient.defaultContext
            let cap = min(1800, window / 4)
            let instructions = OwnModelClient.recapInstructions(system: ExtractionContract.prompt, schema: ExtractionContract.schema)
            builder.estimateTokens = OwnModelClient.tokenEstimate
            builder.separatesRequestFraming = true
            builder.framingTokens = OwnModelClient.tokenEstimate(instructions) + OwnModelClient.framingReserve
            builder.tokenLimit = window - cap
        }
        let parts: [ExtractionInputBuilder.Part]
        do {
            parts = try builder.build(context, identity: .init(target: job.target, inputRevision: job.inputRev, provider: job.provider, model: job.model, effort: job.effort))
        } catch let error as ExtractionInputBuilder.BuildError {
            switch error {
            case .contextTooLarge, .unsplittableLine:
                return try failGeneration(provider == .ownModel ? OwnModelRecapRetry.context : hosted == nil ? "build_failed" : "hosted_too_large")
            case .invalidSource:
                return try failGeneration("build_failed")
            }
        } catch { return try failGeneration("build_failed") }
        if let hosted {
            for part in parts {
                let estimate = HostedChatWire.inputTokenEstimate(system: ExtractionContract.prompt, input: part.input,
                                                                 responseFormatBytes: hostedResponseFormatBytes)
                if estimate > hosted.maxInputTokens { return try failGeneration("hosted_too_large") }
            }
        }
        guard parts.first?.key == rows.first(where: { $0.part == 1 })?.key else { return try failGeneration("key_mismatch") }
        if let hosted, parts.count > hosted.maxParts { return try failGeneration("hosted_too_large") }
        // R28: a generation is frozen as a whole once any part is live. Keys hash no content, so
        // the split itself is compared: the line ranges each live part carries.
        let live = rows.filter { $0.part <= $0.parts && $0.state != "done" && (["sending", "received"].contains($0.state) || $0.requestBody != nil) }
        let fits = live.allSatisfy { row in
            row.parts == parts.count && row.part <= parts.count && Self.ranges(row.sourceMap) == Self.ranges(parts[row.part - 1].sourceMap)
        }
        if !fits {
            // The parts already out no longer match one split with the rest: no overlap and no
            // gap is possible by filling in. Wait for any send to land (its cost is sunk), then
            // build the whole generation again from one split (invariant 2, restart).
            // P9: a `batched` part is out too; its line may still arrive, so it is never reset.
            if live.contains(where: { ["sending", "batched"].contains($0.state) }) { return false }
            for row in rows where row.state != "done" {
                try db.execute(sql: "DELETE FROM run WHERE job_id=? AND applied=0", arguments: [row.id])
                try db.execute(sql: """
                    UPDATE job SET state='queued', desired=1, attempts=0, next_attempt_at=0, error=NULL, output_cap=NULL,
                      request_body=NULL, source_map=NULL, response_body=NULL, updated_at=? WHERE id=?
                    """, arguments: [stamp, row.id])
            }
            rows = try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? ORDER BY part", arguments: [job.generation]).map(Job.init)
        }
        for part in parts {
            inputs.people.formUnion(part.people.map(\.id))
            inputs.threads.formUnion(part.threads.map(\.id))
        }
        // CTXI2: with "Let AI see photos" on, up to six of the conversation's photos, spread across its time,
        // each with the part whose lines are nearest. A build is always a new recap or a Redo, so turning the
        // switch on never rewrites a recap. Only identifiers go into the stored body; the JPEG is read at send.
        var partPhotos: [Int: [String]] = [:]
        if provider != .ownModel, importID == nil, let library = PhotoContext.shared.library, library.canRead {
            let photoSettings = try AccountSettings(database: store.database)
            if photoSettings.bool(forKey: PhotoPreferences.showKey), photoSettings.bool(forKey: PhotoPreferences.claudeKey) {
                let chosen = try ConversationPhotos.forClaude(db, conversation: conversationID, library: library)
                partPhotos = PhotoMatcher.parts(chosen, spans: parts.map { part in
                    (part.part, part.sourceMap.values.map(\.startTime).min() ?? start, part.sourceMap.values.map(\.endTime).max() ?? end)
                })
            }
        }
        for part in parts {
            var request = StructuredRequest(model: job.model, system: ExtractionContract.prompt, input: part.input, schemaName: Self.schemaName,
                                            schema: schema, kind: .extract, promptVersion: job.promptVersion, schemaVersion: job.schemaVersion,
                                            effort: effort)
            // The schema goes out as the contract text, in its written order (OFL 4).
            request.schemaText = ExtractionContract.schema
            request.photos = partPhotos[part.part] ?? []
            if provider == .openrouter, let model = snapshot(provider, job.model) {
                // The stored snapshot's reasoning metadata decides the sent effort (R80).
                request.supportedParameters = model.supportedParameters
                request.reasoning = model.reasoning
            }
            let body: Data
            if provider == .ownModel {
                request.outputCap = min(1800, (ownContext ?? OwnModelClient.defaultContext) / 4)
                body = try JSONEncoder().encode(OwnModelRecapWire(system: request.system, input: request.input, schema: ExtractionContract.schema))
            } else if let hosted {
                body = try HostedChatWire.body(for: request, maxOutputTokens: hosted.maxOutputTokens)
                guard body.count <= hosted.maxPartBytes else { return try failGeneration("hosted_too_large") }
            } else { body = try Self.adapter(provider).body(for: request) }
            let map = String(decoding: try JSONEncoder().encode(part.sourceMap), as: UTF8.self)
            let id: Int64
            if let row = rows.first(where: { $0.part == part.part }) {
                // Only an unbuilt part is written; a retired row (superseded, past an earlier,
                // shorter split) is a part again when a whole build reaches it.
                let retired = row.state == "superseded" && row.part > row.parts && live.isEmpty
                guard row.requestBody == nil, ["held", "queued"].contains(row.state) || retired else { continue }
                try db.execute(sql: "DELETE FROM run WHERE job_id=? AND applied=0", arguments: [row.id])
                try db.execute(sql: """
                    UPDATE job SET state=CASE WHEN state='superseded' THEN 'queued' ELSE state END, desired=1, attempts=CASE WHEN state='superseded' THEN 0 ELSE attempts END,
                      request_body=?, source_map=?, output_cap=?, parts=?, updated_at=? WHERE id=?
                    """, arguments: [body, map, request.effectiveOutputCap, parts.count, stamp, row.id])
                id = row.id
            } else {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,desired,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                      prompt_version,schema_version,output_cap,request_body,source_map,created_at,updated_at,contract_refresh)
                    VALUES(?,?,1,'extract',?,?,?,?,?,?,'queued',?,?,?,?,?,?,?,?,?,?,?)
                    """, arguments: [part.key, job.generation, job.target, part.part, parts.count, job.inputRev, job.reason, job.route,
                                     job.provider, job.model, job.effort, job.promptVersion, job.schemaVersion,
                                     request.effectiveOutputCap, body, map, stamp, stamp, job.contractRefresh])
                id = db.lastInsertedRowID
            }
            try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [id])
            try db.execute(sql: "UPDATE job SET inputs_unknown=? WHERE id=?", arguments: [inputs.unknown, id])
            for span in inputs.spans.sorted(by: { ($0[0], $0[1]) < ($1[0], $1[1]) }) {
                try db.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(?,?,?)", arguments: [id, span[0], span[1]])
            }
            try Self.writeSegmentSpans(db, job: id, inputs.segmentSpans)
            // An entity deleted since its run carried it has nothing left to name (its rows cascaded).
            for person in inputs.people.sorted() {
                try db.execute(sql: "INSERT INTO job_input(job_id,person_id) SELECT ?,id FROM person WHERE id=?", arguments: [id, person])
            }
            for thread in inputs.threads.sorted() {
                try db.execute(sql: "INSERT INTO job_input(job_id,thread_id) SELECT ?,id FROM thread WHERE id=?", arguments: [id, thread])
            }
        }
        if let hosted {
            let bodies = try Data.fetchAll(db, sql: "SELECT request_body FROM job WHERE generation=? AND part<=? ORDER BY part",
                                           arguments: [job.generation, parts.count]).compactMap { $0 }
            guard bodies.count == parts.count,
                  let envelope = try? HostedChatWire.envelope(kind: .recap, requestBodies: bodies),
                  envelope.count <= hosted.maxBodyBytes else { return try failGeneration("hosted_too_large") }
        }
        // Invariant 1: rows past this split are retired, never sent, counted or waited for.
        for row in rows where row.part > parts.count && row.state != "done" {
            try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [row.id])
            try db.execute(sql: """
                UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL, response_body=NULL, inputs_unknown=0, updated_at=? WHERE id=?
                """, arguments: [stamp, row.id])
        }
        try db.execute(sql: "UPDATE job SET parts=? WHERE generation=?", arguments: [parts.count, job.generation])
        return true
    }

    /// IM3: one `job_input` row per import-segment span, with its `segment_id`.
    private static func writeSegmentSpans(_ db: Database, job: Int64, _ spans: Set<[Int64]>) throws {
        for span in spans.sorted(by: { ($0[0], $0[1], $0[2]) < ($1[0], $1[1], $1[2]) }) {
            try db.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time,segment_id) VALUES(?,?,?,?)", arguments: [job, span[1], span[2], span[0]])
        }
    }

    /// The line ranges a part carries, as `segment|start|end`, from its source map.
    private static func ranges(_ map: String?) -> Set<String> {
        guard let map, let decoded = try? JSONDecoder().decode([String: ExtractionSource].self, from: Data(map.utf8)) else { return [] }
        return ranges(decoded)
    }
    private static func ranges(_ map: [String: ExtractionSource]) -> Set<String> {
        Set(map.values.map { "\($0.segmentID)|\($0.startTime)|\($0.endTime)" })
    }

    // MARK: - Apply (flow 4)

    /// Applies every generation that has a received part: obsolete parts are drained on their own
    /// (R60); a desired, current generation applies when all its parts are in. One transaction
    /// per generation. Returns the number of generations that changed.
    /// With `settings`, the persisted choice is read inside each generation's apply transaction
    /// (never sampled before it, L7): a generation made under other settings is replaced there
    /// instead of applied, so an outdated choice never becomes `done` (R53).
    @discardableResult
    func applyReady(settings: (() -> ConversationBuilder.JobSettings)? = nil, checkedServerPhotos: UUID? = nil) throws -> Int {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("ai_apply", heatCost) } // CPU per step (cloud-only audit)
        let generations = try store.database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT generation,MIN(kind) AS kind FROM job WHERE kind IN ('extract','day','week') AND state='received'
                GROUP BY generation ORDER BY MIN(id)
                """).map { ($0["generation"] as String, $0["kind"] as String) }
        }
        var changed = 0
        for (generation, kind) in generations {
            var dueDay: String?
            if kind == "extract" {
                guard try applyGeneration(generation, settings: settings, checkedServerPhotos: checkedServerPhotos) else { continue }
            } else {
                guard let applied = try applyRollup(generation, settings: settings) else { continue }
                dueDay = applied
            }
            changed += 1
            try applyHook(generation, true)
            try cleanupUploads()
            // P18: after commit, a day whose due build this apply served.
            if let dueDay, !dueDay.isEmpty { onDayDue?(dueDay) }
        }
        return changed
    }

    /// Not desired, merged, behind its conversation's revision, or carrying words that were
    /// forgotten since its request was built. A forgotten range is written before any rebuild can
    /// read the words, so a sent citation inside one means the words went out and were forgotten
    /// afterwards: the forget's own durable mark, checked in the transaction that would apply.
    private func isObsolete(_ db: Database, _ job: Job) throws -> Bool {
        if job.kind != "extract" {
            // Broad revisions also cover metadata. Retire only an undesired request or one
            // whose rendered inputs changed; unrelated bumps preserve its paid result.
            guard job.desired else { return true }
            let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [job.target]) ?? 0
            guard let body = job.requestBody, let input = RefreshInputs.userInput(body),
                  let material = try RollupInputBuilder.collect(db, key: job.target, timeZone: store.timeZone) else { return job.inputRev < rev }
            let template = job.kind == "day" ? try RecapTemplates.dayOutline(db, key: job.target) : nil
            let current = RollupInputBuilder.fingerprint(material, timeZone: store.timeZone, template: template)
            let fingerprint = try rollupSourceFingerprint(db, generation: job.generation) ?? RefreshInputs.hash(input)
            return fingerprint != current
        }
        guard job.desired, let id = Int64(job.target),
              let conv = try Row.fetchOne(db, sql: "SELECT state,transcript_rev FROM conversation WHERE id=?", arguments: [id]) else { return true }
        if (conv["state"] as String) == "merged" || job.inputRev < (conv["transcript_rev"] as Int64) { return true }
        return try citesForgotten(db, job)
    }

    private func rollupSourceFingerprint(_ db: Database, generation: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: ["rollup.fingerprint." + generation])
    }

    private func citesForgotten(_ db: Database, _ job: Job) throws -> Bool {
        guard let text = job.sourceMap,
              let map = try? JSONDecoder().decode([String: ExtractionSource].self, from: Data(text.utf8)) else { return false }
        for source in map.values {
            let hit = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND start_time<? AND ?<end_time)",
                                        arguments: [source.segmentID, source.endTime, source.startTime]) ?? false
            if hit { return true }
        }
        return false
    }

    /// R2: a replacement or Forget commits its chunks and its `transcript_change` row together,
    /// and the builder bumps `transcript_rev` only when it drains that row. Until then the
    /// revision is not current for any generation whose inputs (its `job_input` spans, or its
    /// conversation's span before the request is built) overlap the row: it waits.
    private func inputsPending(_ db: Database, generation: String, kind: String = "extract", target: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM transcript_change tc WHERE
              EXISTS(SELECT 1 FROM job_input ji JOIN job j ON j.id=ji.job_id
                     WHERE j.generation=? AND ji.start_time IS NOT NULL AND tc.start_time<=ji.end_time AND ji.start_time<=tc.end_time)
              OR (?='extract' AND EXISTS(SELECT 1 FROM conversation c WHERE c.id=CAST(? AS INTEGER) AND tc.start_time<=c.end_time AND c.start_time<=tc.end_time)))
            """, arguments: [generation, kind, target]) ?? false
    }

    /// Local provenance mark for a run whose recap was written through Recap Cloud's relay. The run
    /// keeps its provider and model so personal routing stays unchanged; only the credit line reads this.
    private static let hostedRunPrefix = "processing.hostedRun."

    static func isHostedRun(_ db: Database, run: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)",
                          arguments: [hostedRunPrefix + String(run)]) == true
    }

    private static func markHostedRunIfNeeded(_ db: Database, generation: String, run: Int64) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)",
                                arguments: ["hosted.current." + generation]) == true else { return }
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1') ON CONFLICT(key) DO UPDATE SET value='1'",
                       arguments: [hostedRunPrefix + String(run)])
    }

    /// Flow 4 step 1: the run is recorded with `applied = 0`, the job is `superseded`, its bodies
    /// are deleted. Its attempt (and cost) was closed when it was received.
    private func drainObsolete(_ db: Database, _ job: Job, at stamp: Int64) throws {
        try db.execute(sql: """
            INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
            VALUES(?,?,?,?,?,?,?,?,?,'cloud',EXISTS(SELECT 1 FROM batch_member bm WHERE bm.job_id=? AND bm.attempt_id=(SELECT MAX(id) FROM job_attempt WHERE job_id=?)),0,?)
            """, arguments: [job.id, job.kind, job.target, job.inputRev, job.provider, job.model, job.promptVersion, job.schemaVersion, job.effort, job.id, job.id, stamp])
        try db.execute(sql: """
            UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL, response_body=NULL, updated_at=? WHERE id=?
            """, arguments: [stamp, job.id])
    }

    // MARK: - Rollups (P8, flow 8)

    /// The rollup request build, inside the prepare transaction. A job behind its scope's
    /// revision is superseded unsent, as a stale extraction is. An empty input is superseded
    /// unsent too, and the same transaction runs decision 3 (the scope's old summary deleted, a
    /// passed `due_at` cleared). An input over 120K estimated tokens fails as `input_too_large`
    /// (decision 11: not revived by the scheduler); it is never truncated. Otherwise it writes
    /// `request_body`, `output_cap`, the sent refs as `source_map` (a JSON array, so apply
    /// validates citations against what was sent) and `job_input`: every span of a conversation
    /// whose title or gist went in, every source span of every item, every person and topic
    /// named, and the inputs of the run behind each summary and item that went in (R51 a, R57 a),
    /// each written once. Nothing here sends or writes an attempt.
    private func buildRollup(_ db: Database, job: Job, now stamp: Int64, hosted: HostedCloudUsage.RequestLimit? = nil,
                             ownContext: Int? = nil) throws -> Bool {
        let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [job.target]) ?? 0
        guard job.inputRev >= rev else {
            try retire(db, generation: job.generation, at: stamp)
            return false
        }
        guard job.part == 1, job.promptVersion == RollupContract.promptVersion, job.schemaVersion == RollupContract.schemaVersion,
              let provider = ProcessingProvider(rawValue: job.provider), let effort = ProcessingEffort(rawValue: job.effort),
              let kind = ProcessingRequestKind(rawValue: job.kind),
              let material = try RollupInputBuilder.collect(db, key: job.target, timeZone: store.timeZone) else {
            _ = try fail(db, job, attempts: job.attempts, code: "contract_mismatch", at: stamp)
            return false
        }
        if material.isEmpty {
            try retire(db, generation: job.generation, at: stamp)
            try RollupJobs.clearEmpty(db, key: job.target, now: stamp)
            return false
        }
        var builder = RollupInputBuilder()
        if let estimateTokens { builder.estimateTokens = estimateTokens }
        // TPL-A: a day's nightly outline, frozen at its first generation; counted at its largest size.
        let template = job.kind == "day" ? try RecapTemplates.dayOutline(db, key: job.target) : nil
        var chosenMaterial = material
        var input = builder.render(material, timeZone: store.timeZone, template: template)
        let schema = try JSONDecoder().decode(ProviderJSON.self, from: Data(RollupContract.schema(job.kind).utf8))
        let prompt = RollupContract.prompt(job.kind)
        let schemaName = RollupContract.schemaName(job.kind)
        if provider == .ownModel {
            let instructions = OwnModelClient.recapInstructions(system: prompt, schema: RollupContract.schema(job.kind))
            let estimate = OwnModelClient.tokenEstimate(instructions) + OwnModelClient.tokenEstimate(input)
            do {
                _ = try OwnModelClient.outputBudget(context: ownContext, requested: StructuredRequest.defaultCap(kind), inputTokens: estimate)
            } catch {
                _ = try fail(db, job, attempts: job.attempts, code: OwnModelRecapRetry.context, at: stamp)
                return false
            }
        } else if let hosted {
            let format = try HostedChatWire.responseFormat(schemaName: schemaName, schema: schema)
            let formatBytes = try HostedChatWire.encodedByteCount(format)
            let fits: (String) -> Bool = { candidate in
                HostedChatWire.inputTokenEstimate(system: prompt, input: candidate, responseFormatBytes: formatBytes) <= hosted.maxInputTokens
            }
            if !fits(input) {
                guard let trimmed = builder.fitting(material, timeZone: store.timeZone, template: template, fits: fits) else {
                    _ = try fail(db, job, attempts: job.attempts, code: "hosted_too_large", at: stamp)
                    return false
                }
                chosenMaterial = trimmed.material
                input = trimmed.input
            }
        } else {
            let estimated = template == nil ? builder.estimateTokens(input)
                : builder.estimateTokens(builder.render(material, timeZone: store.timeZone)) + builder.estimateTokens("\n" + RecapTemplates.allowanceLine)
            guard estimated <= RollupInputBuilder.tokenLimit else {
                _ = try fail(db, job, attempts: job.attempts, code: "input_too_large", at: stamp)
                return false
            }
        }
        var request = StructuredRequest(model: job.model, system: prompt, input: input,
                                        schemaName: schemaName, schema: schema, kind: kind,
                                        promptVersion: job.promptVersion, schemaVersion: job.schemaVersion, effort: effort)
        if provider == .openrouter, let model = snapshot(provider, job.model) {
            request.supportedParameters = model.supportedParameters
            request.reasoning = model.reasoning
        }
        let body: Data
        if provider == .ownModel {
            body = try JSONEncoder().encode(OwnModelRecapWire(system: prompt, input: input, schema: RollupContract.schema(job.kind)))
        } else if let hosted {
            body = try HostedChatWire.body(for: request, maxOutputTokens: hosted.maxOutputTokens)
            guard body.count <= hosted.maxPartBytes,
                  let envelope = try? HostedChatWire.envelope(kind: .summary, requestBodies: [body]),
                  envelope.count <= hosted.maxBodyBytes else {
                _ = try fail(db, job, attempts: job.attempts, code: "hosted_too_large", at: stamp)
                return false
            }
        } else { body = try Self.adapter(provider).body(for: request) }
        if hosted != nil {
            let source = RollupInputBuilder.fingerprint(material, timeZone: store.timeZone, template: template)
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: ["rollup.fingerprint." + job.generation, source])
        } else {
            try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: ["rollup.fingerprint." + job.generation])
        }
        let map = String(decoding: try JSONEncoder().encode(chosenMaterial.refs), as: UTF8.self)
        var inputs = Inputs()
        for note in chosenMaterial.conversations {
            inputs.spans.insert([note.startTime, note.endTime])
            inputs.formUnion(try runInputs(db, run: note.runID))
        }
        for item in chosenMaterial.items {
            for span in item.sources { inputs.spans.insert(span) }
            if let person = item.personID { inputs.people.insert(person) }
            if let thread = item.threadID { inputs.threads.insert(thread) }
            inputs.formUnion(try Self.itemInputs(db, item: item.id))
        }
        try db.execute(sql: "UPDATE job SET request_body=?, source_map=?, output_cap=?, parts=1, updated_at=? WHERE id=?",
                       arguments: [body, map, request.effectiveOutputCap, stamp, job.id])
        try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [job.id])
        try db.execute(sql: "UPDATE job SET inputs_unknown=? WHERE id=?", arguments: [inputs.unknown, job.id])
        for span in inputs.spans.sorted(by: { ($0[0], $0[1]) < ($1[0], $1[1]) }) {
            try db.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(?,?,?)", arguments: [job.id, span[0], span[1]])
        }
        try Self.writeSegmentSpans(db, job: job.id, inputs.segmentSpans)
        for person in inputs.people.sorted() {
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) SELECT ?,id FROM person WHERE id=?", arguments: [job.id, person])
        }
        for thread in inputs.threads.sorted() {
            try db.execute(sql: "INSERT INTO job_input(job_id,thread_id) SELECT ?,id FROM thread WHERE id=?", arguments: [job.id, thread])
        }
        return true
    }

    /// Applies one rollup generation in one transaction. Returns nil when nothing changed, the
    /// day key when this apply cleared a passed `due_at` of a day (P18's hook, fired by the
    /// caller after commit), and "" otherwise.
    ///
    /// Applies only while desired and its rendered inputs still match. An unrelated revision
    /// is acknowledged without another purchase; changed inputs drain the result the R60 way
    /// (`applied = 0`, superseded, bodies gone; decision 1).
    /// The result is validated again against the sent refs: a line citing a ref not sent is
    /// dropped, then a section left with no lines; a day left with its paragraph alone still
    /// applies. Then the `run`, the `summary` upsert, `due_at` cleared when it is at or before
    /// now (a build landing before 21:00 leaves a future due time, decision 2), the job `done`
    /// with its bodies cleared and its `job_input` kept. Apply never bumps a scope.
    private func applyRollup(_ generation: String, settings: (() -> ConversationBuilder.JobSettings)?) throws -> String? {
        let stamp = now()
        return try store.database.queue.write { db -> String? in
            func load() throws -> Job? {
                try Row.fetchOne(db, sql: "SELECT * FROM job WHERE generation=? AND part=1", arguments: [generation]).map(Job.init)
            }
            guard var job = try load() else { return nil }
            // The persisted choice, read inside this transaction (L7), as for extraction.
            if let settings, job.desired, job.state != "done" {
                let current = settings()
                if !Self.matches(job, current), try replace(db, kind: job.kind, target: job.target, reason: job.reason, settings: Self.wanted(job, current), now: stamp) {
                    job = try load() ?? job
                }
            }
            if job.state != "done", try isObsolete(db, job) {
                try retire(db, generation: generation, at: stamp)
                return ""
            }
            if try inputsPending(db, generation: generation, kind: job.kind, target: job.target) { return nil }
            guard job.state == "received" else { return nil }
            guard let body = job.responseBody, let mapText = job.sourceMap,
                  let refs = try? JSONDecoder().decode([String].self, from: Data(mapText.utf8)) else {
                _ = try fail(db, job, attempts: job.attempts, code: "missing_body", at: stamp)
                return ""
            }
            let result: RollupBody
            do { result = try RollupValidator().validate(body, kind: job.kind, sent: Set(refs)) }
            catch {
                // The same limit as a malformed response at receive: one resend, then failed.
                let marks = Self.marks(job.error)
                let code = Self.code("malformed", Marks(routing: marks.routing, malformed: marks.malformed + 1))
                try db.execute(sql: "UPDATE job SET response_body=NULL WHERE id=?", arguments: [job.id])
                if marks.malformed >= 1 || job.attempts + 1 >= Self.maxAttempts {
                    _ = try fail(db, job, attempts: job.attempts + 1, code: code, at: stamp)
                } else {
                    _ = try requeue(db, job, attempts: job.attempts + 1, next: stamp, code: code, at: stamp)
                }
                return ""
            }
            try db.execute(sql: """
                INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
                VALUES(?,?,?,?,?,?,?,?,?,'cloud',0,1,?)
                """, arguments: [job.id, job.kind, job.target, job.inputRev, job.provider, job.model, job.promptVersion, job.schemaVersion, job.effort, stamp])
            let run = db.lastInsertedRowID
            let currentRev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [job.target]) ?? job.inputRev
            if let request = job.requestBody, let input = RefreshInputs.userInput(request) {
                // Audit 2 #16: isObsolete just matched this request to the current input, so the
                // week's current material is what was sent; keep its zone- and name-free identity.
                let material = try job.kind == "week" ? RollupInputBuilder.collect(db, key: job.target, timeZone: store.timeZone) : nil
                let fingerprint = try rollupSourceFingerprint(db, generation: job.generation) ?? RefreshInputs.hash(input)
                try RefreshInputs.saveBuilt(db, scope: job.target, run: run, fingerprint: fingerprint,
                                            content: material.map { RollupInputBuilder.contentFingerprint($0) })
            }
            try db.execute(sql: """
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES(?,?,?,?,?)
                ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body,input_rev=excluded.input_rev,run_id=excluded.run_id
                """, arguments: [job.kind, job.target, try result.encoded(), currentRev, run])
            try db.execute(sql: "UPDATE rollup_input SET due_at=NULL WHERE scope_key=? AND due_at IS NOT NULL AND due_at<=?",
                           arguments: [job.target, stamp])
            let cleared = db.changesCount > 0
            try db.execute(sql: """
                UPDATE job SET state='done', request_body=NULL, source_map=NULL, response_body=NULL, error=NULL, updated_at=? WHERE id=?
                """, arguments: [stamp, job.id])
            try applyHook(generation, false)
            return job.kind == "day" && cleared ? job.target : ""
        }
    }

    private static func normalized(_ text: String) -> String {
        let folded = text.lowercased(with: Locale(identifier: "en_US_POSIX"))
        let kept = folded.unicodeScalars.map { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) ? " " : Character($0) }
        return String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func wasServerBatch(_ db: Database, jobID: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM batch_member m JOIN batch_submission b ON b.id=m.submission_id
              WHERE m.job_id=? AND b.server_created=1 AND m.attempt_id=(SELECT MAX(id) FROM job_attempt WHERE job_id=?))
            """, arguments: [jobID, jobID]) == true
    }

    private func applyGeneration(_ generation: String, settings: (() -> ConversationBuilder.JobSettings)?,
                                 checkedServerPhotos: UUID?) throws -> Bool {
        let stamp = now()
        let recapCost = HeatActivity.begin()
        let diagnosticSettings = recapCost.flatMap { _ in
            try? ServerFirstRecapPolicy.diagnosticSettings(store.database, readBackupKey: readFirstRecapDiagnosticBackupKey)
        }
        var diagnosticPath: ServerFirstRecapPolicy.DiagnosticPath?
        let applied = try store.database.queue.write { db -> Bool in
            // Parts 1..N only: rows past `parts` are retired and never waited for (invariant 1).
            func load() throws -> [Job] {
                try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation]).map(Job.init)
            }
            var jobs = try load()
            // The persisted choice, read now, inside this transaction (L7).
            if let settings, let first = jobs.first, first.reason != "ask", first.desired, first.state != "done" {
                let current = settings()
                if !Self.matches(first, current), try !keepsLegacyBatch(db, generation: generation, settings: Self.wanted(first, current)), try replace(db, target: first.target, reason: first.reason, settings: Self.wanted(first, current), now: stamp) {
                    jobs = try load()
                }
            }
            // R60 and invariant 5: when any part is obsolete the generation stops as a whole, each
            // received part drained once (`run.job_id` is unique), before any wait for siblings. A
            // failed sibling is not a reason to drain: the received parts wait for a Retry
            // (processing.md, Failure cases).
            if try jobs.contains(where: { try $0.state != "done" && isObsolete(db, $0) }) {
                try retire(db, generation: generation, at: stamp)
                return true
            }
            if let first = jobs.first, try inputsPending(db, generation: generation, target: first.target) { return false }
            // The all-parts barrier (flow 4 step 2).
            guard let first = jobs.first, jobs.count == first.parts,
                  jobs.enumerated().allSatisfy({ $0.element.state == "received" && $0.element.part == $0.offset + 1 }),
                  let conversationID = Int64(first.target),
                  let conv = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=?", arguments: [conversationID]) else { return false }
            let handoff = try ServerFirstRecapHandoff.load(db, generation: generation)
            if let handoff {
                guard try serverRecapAdmitted(db, handoff) else { return false }
                if checkedServerPhotos != handoff.id,
                   jobs.contains(where: { $0.requestBody.map { !PhotoAttachments.identifiers(in: $0).isEmpty } ?? false }) { return false }
            }
            let convEnd: Int64 = conv["end_time"]
            let existingPeople = try PeopleTopicsStore.extractionPeople(db, conversationID: conversationID)
            var validated: [(job: Job, result: ExtractionResult)] = []
            for job in jobs {
                guard let body = job.responseBody, let mapText = job.sourceMap,
                      let map = try? JSONDecoder().decode([String: ExtractionSource].self, from: Data(mapText.utf8)) else {
                    _ = try fail(db, job, attempts: job.attempts, code: "missing_body", at: stamp)
                    return true
                }
                // The refs the request named are its `job_input` people and topics (Decision 6 in P6-REPORT).
                let listed = Set(try Int64.fetchAll(db, sql: "SELECT person_id FROM job_input WHERE job_id=? AND person_id IS NOT NULL", arguments: [job.id]))
                let people = existingPeople.filter { listed.contains($0.id) }
                let threads = try Row.fetchAll(db, sql: "SELECT t.id,t.title,t.last_seen FROM thread t WHERE t.id IN (SELECT thread_id FROM job_input WHERE job_id=?)", arguments: [job.id]).map {
                    ExtractionThread(id: $0["id"], title: $0["title"], lastSeen: $0["last_seen"])
                }
                let result: ExtractionResult
                do { result = try ExtractionValidator().validate(body, sourceMap: map, people: people, threads: threads, existingPeople: existingPeople) }
                catch {
                    if try handoff != nil || Self.wasServerBatch(db, jobID: job.id)
                        || ServerFirstRecapPolicy.isOwnerConfirmedRetry(db, generation: job.generation) {
                        try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
                        _ = try fail(db, job, attempts: job.attempts + 1, code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
                        return true
                    }
                    // The same limit as a malformed response at receive: one resend, then failed.
                    // Nothing of this generation was written yet (runs are inserted below).
                    let marks = Self.marks(job.error)
                    let code = Self.code("malformed", Marks(routing: marks.routing, malformed: marks.malformed + 1))
                    try db.execute(sql: "UPDATE job SET response_body=NULL WHERE id=?", arguments: [job.id])
                    if marks.malformed >= 1 || job.attempts + 1 >= Self.maxAttempts {
                        _ = try fail(db, job, attempts: job.attempts + 1, code: code, at: stamp)
                    } else {
                        _ = try requeue(db, job, attempts: job.attempts + 1, next: stamp, code: code, at: stamp)
                    }
                    return true
                }
                validated.append((job, result))
            }
            var results: [(job: Job, result: ExtractionResult, run: Int64)] = []
            if let diagnosticSettings {
                diagnosticPath = try? ServerFirstRecapPolicy.diagnosticPath(db, job: first, hasHandoff: handoff != nil, settings: diagnosticSettings)
            }
            for (job, result) in validated {
                try db.execute(sql: """
                    INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
                    VALUES(?,?,?,?,?,?,?,?,?,'cloud',EXISTS(SELECT 1 FROM batch_member bm WHERE bm.job_id=? AND bm.attempt_id=(SELECT MAX(id) FROM job_attempt WHERE job_id=?)),1,?)
                    """, arguments: [job.id, job.kind, job.target, job.inputRev, job.provider, job.model, job.promptVersion, job.schemaVersion, job.effort, job.id, job.id, stamp])
                let run = db.lastInsertedRowID
                try Self.markHostedRunIfNeeded(db, generation: generation, run: run)
                results.append((job, result, run))
            }

            // Step 3 and 4 inputs as they are now, not as the request listed them.
            try db.execute(sql: "DELETE FROM item WHERE conversation_id=? AND owner_state='none'", arguments: [conversationID])
            // PPL4: only the extraction's own links are replaced; people the owner or Claude added stay.
            try db.execute(sql: "DELETE FROM conversation_person WHERE conversation_id=? AND owner_added=0", arguments: [conversationID])
            var linkedTopics: [Int64: Int64] = [:]
            struct Held { let id: Int64; let kind: String; let text: String; let dropped: Bool; let sources: [(Int64, Int64)] }
            let held = try Row.fetchAll(db, sql: "SELECT id,kind,text,owner_state FROM item WHERE conversation_id=? AND owner_state!='none' ORDER BY id", arguments: [conversationID]).map { row in
                Held(id: row["id"], kind: row["kind"], text: row["text"], dropped: (row["owner_state"] as String) == "dropped",
                     sources: try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM item_source WHERE item_id=?", arguments: [row["id"] as Int64]).map { ($0["start_time"], $0["end_time"]) })
            }

            // People and topics: existing refs by id; new ones by name, merged across parts.
            var personFor: [String: Int64] = [:], threadFor: [String: Int64] = [:]
            var newPeople: [String: Int64] = [:], newThreads: [String: Int64] = [:]
            let itemPersonRefs = Set(results.flatMap { entry in
                entry.result.items.compactMap { item in
                    item.personRef.isEmpty ? nil : "\(entry.job.part)|\(item.personRef)"
                }
            })
            let voicePeople = Set(try SpeakerStore(database: store.database).turns(db, conversationID: conversationID).compactMap { turn in
                turn.mixedClip || turn.suppressedProfileID != nil ? nil : turn.personID
            })
            for (job, result, run) in results {
                for person in result.people {
                    let qualifiedRef = "\(job.part)|\(person.ref)"
                    var id: Int64?
                    if person.ref.hasPrefix("np") {
                        let key = Self.normalized(person.name)
                        if let earlier = newPeople[key] { id = earlier }
                        else if try PeopleTopicsStore.isBlocked(db, kind: "person", name: person.name) { id = nil }  // PT1a: the owner deleted this name
                        else if let existing = PersonNameMatcher.match(person.name, among: try PeopleTopicsStore.extractionPeople(db, conversationID: conversationID)) {
                            id = existing.id; newPeople[key] = id
                        }
                        else {
                            guard itemPersonRefs.contains(qualifiedRef) else { continue }
                            try db.execute(sql: "INSERT INTO person(name,run_id,last_seen) VALUES(?,?,?)", arguments: [person.name, run, convEnd])
                            id = db.lastInsertedRowID; newPeople[key] = id
                        }
                    } else if let existing = Int64(person.ref.dropFirst()),
                              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [existing]) == true { id = existing }
                    guard let id else { continue }
                    guard itemPersonRefs.contains(qualifiedRef) || voicePeople.contains(id) else { continue }
                    personFor[qualifiedRef] = id
                    try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [conversationID, id, run])
                    try db.execute(sql: "UPDATE person SET last_seen=MAX(COALESCE(last_seen,0),?) WHERE id=?", arguments: [convEnd, id])
                }
                for thread in result.threads {
                    var id: Int64?
                    if thread.ref.hasPrefix("nt") {
                        let key = Self.normalized(thread.title)
                        if let earlier = newThreads[key] { id = earlier }
                        // PT1a: a title the owner renamed away from, hid or deleted resolves to what they chose, or to nothing.
                        else if let owned = try PeopleTopicsStore.topic(db, matching: thread.title, ownerChoicesOnly: true) {
                            id = try Bool.fetchOne(db, sql: "SELECT hidden FROM thread WHERE id=?", arguments: [owned]) == true ? nil : owned
                        }
                        else if try PeopleTopicsStore.isBlocked(db, kind: "topic", name: thread.title) { id = nil }
                        // TOP1: a "new" topic whose title an existing one already has (or had) is that topic, even when
                        // THREADS did not offer it; one the owner hid stays hidden and is not made again.
                        else if let same = try PeopleTopicsStore.topic(db, matching: thread.title, busiestFirst: true) {
                            id = try Bool.fetchOne(db, sql: "SELECT hidden FROM thread WHERE id=?", arguments: [same]) == true ? nil : same
                        }
                        else {
                            try db.execute(sql: "INSERT INTO thread(title,run_id,last_seen) VALUES(?,?,?)", arguments: [thread.title, run, convEnd])
                            id = db.lastInsertedRowID; newThreads[key] = id
                        }
                    } else if let existing = Int64(thread.ref.dropFirst()),
                              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM thread WHERE id=? AND hidden=0)", arguments: [existing]) == true { id = existing }
                    guard let id else { continue }
                    threadFor["\(job.part)|\(thread.ref)"] = id
                    linkedTopics[id] = run
                    try db.execute(sql: "UPDATE thread SET last_seen=MAX(COALESCE(last_seen,0),?) WHERE id=?", arguments: [convEnd, id])
                }
            }

            // An item may name a listed person or topic ("p5", "t2") without declaring it: the
            // prompt asks declarations for new refs only, and the validator keeps a ref the
            // request listed. Those resolve and link like declared ones.
            for (job, result, run) in results {
                for item in result.items {
                    if item.personRef.hasPrefix("p"), personFor["\(job.part)|\(item.personRef)"] == nil,
                       let id = Int64(item.personRef.dropFirst()),
                       try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [id]) == true {
                        personFor["\(job.part)|\(item.personRef)"] = id
                        try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [conversationID, id, run])
                        try db.execute(sql: "UPDATE person SET last_seen=MAX(COALESCE(last_seen,0),?) WHERE id=?", arguments: [convEnd, id])
                    }
                    if item.threadRef.hasPrefix("t"), threadFor["\(job.part)|\(item.threadRef)"] == nil,
                       let id = Int64(item.threadRef.dropFirst()),
                       try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM thread WHERE id=? AND hidden=0)", arguments: [id]) == true {
                        threadFor["\(job.part)|\(item.threadRef)"] = id
                        linkedTopics[id] = run
                        try db.execute(sql: "UPDATE thread SET last_seen=MAX(COALESCE(last_seen,0),?) WHERE id=?", arguments: [convEnd, id])
                    }
                }
            }

            // PPL4: voice-tagged people need no row here. They stay on the recap through their speaker
            // turns (PersonConversationLinks.voice), which follow any later speaker correction.

            // IPL1: an item the owner edited or kept is held through the Redo with its person, so that person stays
            // on the recap even when the new write-up does not name them (`PersonConversationLinks.itemPersonChanged`).
            if let run = results.first?.run {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id)
                    SELECT DISTINCT i.conversation_id,i.person_id,? FROM item i JOIN person p ON p.id=i.person_id
                    WHERE i.conversation_id=? AND i.owner_state NOT IN ('none','dropped')
                    """, arguments: [run, conversationID])
            }

            // Preserve identical links: the membership triggers fire only for real additions
            // and removals, while provenance is updated without a membership UPDATE.
            for id in try Int64.fetchAll(db, sql: "SELECT thread_id FROM conversation_thread WHERE conversation_id=?", arguments: [conversationID]) where linkedTopics[id] == nil {
                try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [conversationID, id])
            }
            for (id, run) in linkedTopics {
                try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [conversationID, id, run])
                try db.execute(sql: "UPDATE conversation_thread SET run_id=? WHERE conversation_id=? AND thread_id=? AND run_id IS NOT ?", arguments: [run, conversationID, id, run])
            }

            // Items, reconciled with the frozen and dropped items as they are now (flow 4 step 3).
            // TPL-A: each part's item positions map to the uid it became (a kept item for same_as),
            // or nil when it was not retained, so the layout cites only items that exist.
            var layoutUIDs: [String?] = []
            var layoutGroups: [(heading: String, items: [Int])] = []
            var layoutBodies: [Int: String] = [:]
            var layoutNotes: [Int: RecapLayout.Note] = [:]
            for (job, result, run) in results {
                let base = layoutUIDs.count
                // FMT1: each section's prose, by its group's index, its citations moved past the earlier windows' items.
                for (index, body) in result.sectionBodies { layoutBodies[layoutGroups.count + index] = RecapProse.shifted(body, by: base) }
                layoutGroups += result.sections.map { ($0.heading, $0.items.map { $0 + base }) }
                for item in result.items {
                    // LAY1: the item's label and sub-lines, kept in the layout by uid; key details too.
                    if !item.label.isEmpty || !item.subpoints.isEmpty || item.key {
                        layoutNotes[layoutUIDs.count] = .init(label: item.label.isEmpty ? nil : item.label,
                                                              subpoints: item.subpoints.isEmpty ? nil : item.subpoints,
                                                              key: item.key ? true : nil,
                                                              type: item.key && !item.detailType.isEmpty ? item.detailType : nil)
                    }
                    layoutUIDs.append(nil)
                    let sameAs = Int64(item.sameAs.dropFirst())
                    if let sameAs, let target = held.first(where: { $0.id == sameAs }) {
                        if !target.dropped {
                            try db.execute(sql: "UPDATE item SET last_seen_run_id=? WHERE id=?", arguments: [run, sameAs])
                            layoutUIDs[layoutUIDs.count - 1] = try String.fetchOne(db, sql: "SELECT uid FROM item WHERE id=? AND dup_of IS NULL", arguments: [sameAs])
                        }
                        continue
                    }
                    let text = Self.normalized(item.text)
                    if held.contains(where: { $0.dropped && Self.normalized($0.text) == text }) { continue }
                    let dup = held.first { other in
                        other.kind == item.kind && other.sources.contains { source in item.sources.contains { $0.startTime < source.1 && source.0 < $0.endTime } }
                    }?.id
                    let sources = try item.sources.filter { try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE id=?)", arguments: [$0.segmentID]) == true }
                    guard !sources.isEmpty else { continue }
                    let uid = makeUID()
                    if dup == nil { layoutUIDs[layoutUIDs.count - 1] = uid }
                    try db.execute(sql: """
                        INSERT INTO item(uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,dup_of)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                        """, arguments: [uid, conversationID, run, item.kind, item.text, item.evidence, item.direction,
                                         item.personRef.isEmpty ? nil : personFor["\(job.part)|\(item.personRef)"],
                                         item.threadRef.isEmpty ? nil : threadFor["\(job.part)|\(item.threadRef)"],
                                         item.dueDate, item.confidence, dup])
                    let itemID = db.lastInsertedRowID
                    for source in sources {
                        try db.execute(sql: "INSERT OR IGNORE INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?)",
                                       arguments: [itemID, source.segmentID, source.startTime, source.endTime, source.quote])
                    }
                    // VF1: a "someone" the voices can fill in later.
                    if item.textTemplate != nil || item.ownerVoice != nil {
                        try VoiceFill.save(db, conversationID: conversationID, itemID: itemID, template: item.textTemplate ?? item.text,
                                           rendered: item.text, ownerVoice: item.ownerVoice, now: stamp)
                    }
                }
            }

            // PT1a: the owner's moves into and out of topics hold over whatever this run decided.
            try PeopleTopicsStore.reapplyMembership(db, conversation: conversationID, run: results[0].run)

            // Step 4: delete unsupported people and topics once nothing names them, even in an input (R57 d).
            try PeopleTopicsStore.removeUnsupported(db)

            // Step 5.
            let lead = results[0]
            var summary: [String: Any] = ["title": lead.result.title, "gist": lead.result.gist]
            // C8: an import offers no Combine or Separate again, so its suggestion flags are dropped.
            if (conv["import_id"] as Int64?) == nil {
                summary["continues_previous"] = lead.result.continuesPrevious; summary["looks_like_two"] = lead.result.looksLikeTwo
            }
            // Read ownership at apply time, like held items: an edit made after prepare wins too.
            let body = try OwnerCorrections.summaryBody(db, conversation: conversationID, generated: summary)
            // An explicit empty layout still sends unmatched items to Key points. Only legacy
            // replies without a usable sections field keep the previous grouping.
            let outline = try RecapTemplates.conversationOutline(db, id: conversationID)
            // Prompt 34: one signal for the whole recap, from every window it was read in.
            let signal = RecapSignal.combined(results.map(\.result.signal))
            let layout = !results.contains(where: { $0.result.hasLayout }) ? nil : RecapLayout.make(
                headings: RecapTemplates.isAuto(outline) ? [] : RecapTemplates.headings(outline),
                groups: layoutGroups, uids: layoutUIDs, notes: layoutNotes, signal: signal, bodies: layoutBodies).encoded()
            // When a first recap arrives late, the routine's own eligibility still uses the
            // original conversation time. Only its scan window starts at the saved recap.
            if try handoff != nil || Self.wasServerBatch(db, jobID: lead.job.id) {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO routine_server_recap_commit(conversation_id,committed_at)
                    SELECT ?,? WHERE NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)
                    """, arguments: [conversationID, stamp, String(conversationID)])
            }
            // Any recap this result replaces is kept in Versions first (a no-op for a first recap).
            try RecapVersionStore.saveCurrent(db, conversationID: conversationID, source: "Redo", now: stamp)
            // CTXI2: the photos Claude saw for this recap (identifiers only), from the bodies that were sent.
            // A server-written recap saw none: the server gets text only.
            var sentPhotos: [String] = []
            if handoff == nil, try !Self.wasServerBatch(db, jobID: lead.job.id) {
                for entry in results { for id in PhotoAttachments.identifiers(in: entry.job.requestBody ?? Data()) where !sentPhotos.contains(id) { sentPhotos.append(id) } }
            }
            try db.execute(sql: """
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id,layout,photo_ids) VALUES('conversation',?,?,?,?,?,?)
                ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body,input_rev=excluded.input_rev,run_id=excluded.run_id,layout=excluded.layout,
                  photo_ids=excluded.photo_ids,
                  -- RV3: owner-edited text kept from a restored recap keeps that recap's coverage.
                  coverage_start=CASE WHEN summary.title_owner_edited+summary.gist_owner_edited+summary.sections_owner_edited>0 THEN summary.coverage_start END,
                  coverage_end=CASE WHEN summary.title_owner_edited+summary.gist_owner_edited+summary.sections_owner_edited>0 THEN summary.coverage_end END
                """, arguments: [String(conversationID), body, lead.job.inputRev, lead.run, layout, ConversationPhotos.encode(sentPhotos)])
            // VF1: the new gist's "someone"s, unless the owner's own gist was kept; then every name the voices
            // already give is written in now (a conversation diarized before the request was built).
            try db.execute(sql: "DELETE FROM voice_fill WHERE conversation_id=? AND item_id IS NULL", arguments: [conversationID])
            if let template = lead.result.gistTemplate,
               try String.fetchOne(db, sql: "SELECT json_extract(body,'$.gist') FROM summary WHERE scope='conversation' AND scope_key=?",
                                   arguments: [String(conversationID)]) == lead.result.gist {
                try VoiceFill.save(db, conversationID: conversationID, itemID: nil, template: template, rendered: lead.result.gist,
                                   ownerVoice: nil, now: stamp)
            }
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: store.database), conversationID: conversationID)
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [lead.run, conversationID])
            if (conv["import_id"] as Int64?) == nil {
                // A full rewrite consumes the old hint. Its new baseline is exactly the speech sent in
                // the lead request, not the card as it stands now: a fold or late chunk can arrive after
                // prepare without making the response obsolete. Provenance inputs can overlap the card
                // input, so merge them before measuring. With no spans, the safe baseline is current speech.
                let convStart: Int64 = conv["start_time"]
                let inputSpans = ForgetSteps.union(try Row.fetchAll(db, sql: """
                    SELECT start_time,end_time FROM job_input
                    WHERE job_id=? AND start_time IS NOT NULL AND end_time>? AND start_time<?
                    """, arguments: [lead.job.id, convStart, convEnd]).map { row -> (Int64, Int64) in
                        (max(convStart, row["start_time"] as Int64), min(convEnd, row["end_time"] as Int64))
                    })
                let currentSpeech = try ConversationBuilder.speechDuration(db, from: convStart, to: convEnd)
                let recapSpeech = try inputSpans.isEmpty ? currentSpeech : inputSpans.reduce(0) { total, span in
                    total + (try ConversationBuilder.speechDuration(db, from: span.0, to: span.1))
                }
                var updateHint: [String: Any] = [:]
                if currentSpeech > recapSpeech { updateHint["added_speech_ms"] = currentSpeech - recapSpeech }
                if let hullStart = inputSpans.first?.0, let hullEnd = inputSpans.last?.1,
                   convStart < hullStart || convEnd > hullEnd {
                    updateHint["regrouped"] = true
                    // The write was allowed to finish on the input it actually read. Group the
                    // later speech on the next drain even if no more transcript arrives.
                    if hullStart == convStart, hullEnd < convEnd {
                        updateHint[ConversationBuilder.publishedTailAnchor] = hullEnd
                        updateHint[ConversationBuilder.publishedTailNeedsRegroup] = true
                        updateHint[ConversationBuilder.publishedTailSeen] = stamp
                    }
                }
                let encodedHint = updateHint.isEmpty ? nil : String(
                    decoding: try JSONSerialization.data(withJSONObject: updateHint, options: [.sortedKeys]), as: UTF8.self)
                try db.execute(sql: "UPDATE conversation SET update_hint=?,recap_speech_ms=? WHERE id=?",
                               arguments: [encodedHint, recapSpeech, conversationID])
            } else {
                // Import cards never fold, and their request inputs are segment spans rather than
                // conversation speech. Applying their recap only consumes any stale offer.
                try db.execute(sql: "UPDATE conversation SET update_hint=NULL WHERE id=?", arguments: [conversationID])
                try db.execute(sql: "UPDATE conversation SET ambient=? WHERE id=?", arguments: [lead.result.ambient, conversationID])
            }
            // The builder advanced the scopes when this conversation changed. Applying the recap
            // consumes that same revision; the summary trigger marks the day dirty. Advancing here
            // again creates a phantom revision and can queue two day jobs for one recap.
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=1 WHERE scope_key=?", arguments: [conv["day"] as String])
            try db.execute(sql: """
                UPDATE job SET state='done', request_body=NULL, source_map=NULL, response_body=NULL, error=NULL, updated_at=?
                WHERE generation=? AND part<=parts
                """, arguments: [stamp, generation])
            try ServerFirstRecapPolicy.removePhoneOwnership(db, generation: generation)
            // ASK-R confirms recap work only. Boundary changes have their own confirm card.
            if (conv["import_id"] as Int64?) == nil, first.reason != "ask" {
                let judgments = try validated.map { entry -> (ExtractionResult, [String: ExtractionSource]) in
                    let map = try JSONDecoder().decode([String: ExtractionSource].self, from: Data(entry.job.sourceMap!.utf8))
                    return (entry.result, map)
                }
                let jobSettings = ConversationBuilder.JobSettings(provider: first.provider, model: first.model, effort: first.effort)
                // An owner's rewrite (Redo, Redo All, an update or a Combine's recap) never moves an existing boundary
                // or changes the card's classification: a rewrite must not regroup conversations or hide the recap.
                // The owner's Separate and Combine still move boundaries.
                let ownerRewrite = ["improve", "owner_update", "combined"].contains(first.reason)
                // SPL1: whether new audio reached a one-read part is measured against the recap that made
                // it (`conv`, read before this apply reset `recap_speech_ms` to the speech this reply read).
                let written = try ConversationOperations(store: store, settings: { jobSettings }, now: { stamp }).applyModel(db, conversation: conversationID, judgments: judgments, boundaries: !ownerRewrite, reclassify: !ownerRewrite,
                                                                                                                         recapSpeechBefore: .some(conv["recap_speech_ms"] as Int64?))
                // SPL1: the reply split its stretch in one read; each part's recap comes from it.
                if !written.isEmpty {
                    var partLayout: PartLayout? = nil
                    if results.contains(where: { $0.result.hasLayout }) {
                        partLayout = PartLayout(headings: RecapTemplates.isAuto(outline) ? [] : RecapTemplates.headings(outline),
                                                groups: layoutGroups, uids: layoutUIDs, notes: layoutNotes, signal: signal, bodies: layoutBodies)
                    }
                    try writeParts(db, written, parent: conversationID, run: lead.run, continuesPrevious: lead.result.continuesPrevious,
                                   layout: partLayout, now: stamp)
                }
            }
            try applyHook(generation, false)
            return true
        }
        if let diagnosticPath { HeatActivity.end(diagnosticPath.rawValue, recapCost, scheduleFlush: false) }
        return applied
    }
}

// MARK: - One-read split (SPL1)

extension ProcessingQueue {
    /// The reply's layout pieces: template headings, the model's groups by item position, each
    /// position's item uid (nil when not kept) and its label and sub-lines.
    struct PartLayout {
        let headings: [String]
        let groups: [(heading: String, items: [Int])]
        let uids: [String?]
        let notes: [Int: RecapLayout.Note]
        /// Prompt 34: the reply's signal, guarded by every item it holds. SIG3: a part the reply rated on its own keeps
        /// its own instead (`WrittenPart.signal`); this is the fallback for a part with none.
        var signal: RecapSignal? = nil
        /// FMT1: each group's prose by its index in `groups`, citing positions as `[[k]]`.
        var bodies: [Int: String] = [:]
    }

    /// SPL1: after `applyModel` cut the stretch in one read, every conversation it now holds gets its
    /// own recap from the same reply, as a first recap would be written: the part's title and gist,
    /// a layout of the items that moved to it (the rebuild moves items by time), and the people and
    /// topics those items and its voices name. The parent keeps the recap written above, narrowed to
    /// its own part, and the photos the reply saw. No part is queued or read again. Owner-edited
    /// fields on the parent stay.
    fileprivate func writeParts(_ db: Database, _ written: [ConversationOperations.WrittenPart], parent: Int64, run: Int64,
                                continuesPrevious: Bool, layout: PartLayout?, now stamp: Int64) throws {
        let declared = Set(try Int64.fetchAll(db, sql: "SELECT person_id FROM conversation_person WHERE conversation_id=? AND owner_added=0", arguments: [parent]))
        let speakers = SpeakerStore(database: store.database)
        var itemThreads: [Int64: Set<Int64>] = [:]
        for part in written {
            itemThreads[part.conversation] = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT thread_id FROM item WHERE conversation_id=? AND thread_id IS NOT NULL", arguments: [part.conversation]))
        }
        let movedThreads = itemThreads.filter { $0.key != parent }.values.reduce(into: Set<Int64>()) { $0.formUnion($1) }
        for part in written {
            let id = part.conversation
            guard let conv = try Row.fetchOne(db, sql: "SELECT transcript_rev,day FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) else { continue }
            let generated: [String: Any] = ["title": part.title, "gist": part.gist,
                                            "continues_previous": id == parent && continuesPrevious, "looks_like_two": false]
            let body = try OwnerCorrections.summaryBody(db, conversation: id, generated: generated)
            var encoded: String? = nil
            if let layout {
                let here = Set(try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? AND uid IS NOT NULL", arguments: [id]))
                encoded = RecapLayout.make(headings: layout.headings, groups: layout.groups,
                                           uids: layout.uids.map { uid in uid.flatMap { here.contains($0) ? $0 : nil } }, notes: layout.notes,
                                           signal: part.signal ?? layout.signal,
                                           bodies: layout.bodies).encoded()
            }
            if id == parent {
                try db.execute(sql: "UPDATE summary SET body=?,layout=? WHERE scope='conversation' AND scope_key=?", arguments: [body, encoded, String(id)])
            } else {
                try db.execute(sql: """
                    INSERT INTO summary(scope,scope_key,body,input_rev,run_id,layout,photo_ids) VALUES('conversation',?,?,?,?,?,NULL)
                    ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body,input_rev=excluded.input_rev,run_id=excluded.run_id,layout=excluded.layout
                    """, arguments: [String(id), body, conv["transcript_rev"] as Int64, run, encoded])
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, id])
                try db.execute(sql: "UPDATE rollup_input SET dirty_recap=1 WHERE scope_key=?", arguments: [conv["day"] as String])
            }
            // VF1: this part's gist fills in its names later, as a first recap's would; the parent's row for the whole
            // reply's gist goes. A gist the owner wrote (kept by `summaryBody`) has none.
            try db.execute(sql: "DELETE FROM voice_fill WHERE conversation_id=? AND item_id IS NULL", arguments: [id])
            if let template = part.gistTemplate,
               try String.fetchOne(db, sql: "SELECT json_extract(body,'$.gist') FROM summary WHERE scope='conversation' AND scope_key=?",
                                   arguments: [String(id)]) == part.gist {
                try VoiceFill.save(db, conversationID: id, itemID: nil, template: template, rendered: part.gist, ownerVoice: nil, now: stamp)
            }
            // People: those its own items name, and the reply's people whose voices speak in it.
            let voices = Set(try speakers.turns(db, conversationID: id).compactMap { turn in
                turn.mixedClip || turn.suppressedProfileID != nil ? nil : turn.personID
            })
            let named = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT person_id FROM item WHERE conversation_id=? AND person_id IS NOT NULL", arguments: [id]))
            let wanted = named.union(declared.intersection(voices))
            if id == parent {
                for person in declared.subtracting(wanted) {
                    try db.execute(sql: "DELETE FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=0", arguments: [id, person])
                }
            } else {
                for person in wanted {
                    try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)", arguments: [id, person, run])
                }
            }
            // Topics: those its own items name. The parent keeps the reply's other topics.
            if id == parent {
                for thread in movedThreads.subtracting(itemThreads[parent] ?? []) {
                    try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [id, thread])
                }
            } else {
                for thread in itemThreads[id] ?? [] {
                    try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [id, thread, run])
                }
            }
        }
        // PT1a: the owner's moves into and out of topics still hold over what this run decided.
        try PeopleTopicsStore.reapplyMembership(db, conversation: parent, run: run)
        // VF1: names the voices already give are written in now, each part from its own voices.
        for part in written { try VoiceFill.refresh(db, speakers: speakers, conversationID: part.conversation) }
    }
}

extension StructuredRequest {
    static var extractionDefaultCap: Int { defaultCap(.extract) }
    /// The kind's own default visible cap: 8000 for extraction, 4000 for a rollup (flow 6).
    static func defaultCap(_ kind: ProcessingRequestKind) -> Int {
        StructuredRequest(model: "", system: "", input: "", schemaName: "", schema: .object([:]), kind: kind).effectiveOutputCap
    }
}

extension ProviderAdapter {
    /// The exact body bytes, which hold no key. Built with a fixed non-secret placeholder (the
    /// adapters require a well-formed key); `ProcessingWire.request` adds the real header at send.
    func body(for request: StructuredRequest) throws -> Data {
        guard let body = try self.request(for: request, key: "body-only").httpBody else { throw ProviderError.invalidRequest }
        return body
    }
}

extension ProviderModel {
    /// The saved OpenRouter snapshot for this model id (P3/P4 settings), else the built-in one.
    static func storedSnapshot(model: String, defaults: AccountSettings = .standard) -> ProviderModel? {
        if let data = defaults.data(forKey: "processing.modelSnapshot.openrouter"),
           let snapshot = try? JSONDecoder().decode(ProviderModel.self, from: data), snapshot.id == model { return snapshot }
        return builtInSnapshot(for: model)
    }
}

// MARK: - Batch (P9)

/// Flow 5, batch steps 1 and 4 to 7, on the queue's side. In the same file so the P6 transitions
/// (`close`, `setBack`, `requeue`, `fail`, `malformed`, `stop`, `retire`, `isObsolete`,
/// `inputsPending`, `siblingFailed`, `parses`, `buildGeneration`) are reused as they are, with no
/// access widened. Every function runs inside the caller's write transaction. A batch takes whole
/// generations (decision 3), so the all-parts barrier applies batch results unchanged, and every
/// line has its open `job_attempt` before it can be written to a file (invariant 3).
extension ProcessingQueue {
    /// The fingerprint a late line is matched against (R73): SHA-256 of the body as batched, hex.
    static func bodySHA(_ body: Data) -> String { SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined() }

    /// #942 item 5: an attempt opened for the server path stays "local preparation only" until its
    /// handoff commits (`ServerFirstRecapHandoff.reserve`) or the attempt closes. One row per attempt,
    /// so a marker can never describe a later attempt.
    static func stagingKey(_ attempt: Int64) -> String { "frs_staging.\(attempt)" }
    static func markStaging(_ db: Database, attempt: Int64) throws {
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'1') ON CONFLICT(key) DO UPDATE SET value='1'",
                       arguments: [stagingKey(attempt)])
    }
    static func clearStaging(_ db: Database, attempt: Int64) throws {
        try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [stagingKey(attempt)])
    }
    /// Every open attempt of this sending job is still marked as preparation, and no handoff holds it.
    static func stagedOnly(_ db: Database, job: Job) throws -> Bool {
        guard try ServerFirstRecapHandoff.load(db, generation: job.generation) == nil else { return false }
        let open = try Int64.fetchAll(db, sql: "SELECT id FROM job_attempt WHERE job_id=? AND ended_at IS NULL", arguments: [job.id])
        guard !open.isEmpty else { return false }
        for attempt in open {
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: [stagingKey(attempt)]) == true
            else { return false }
        }
        return true
    }

    /// An attempt that provably sent nothing (P6's `offline` and `notSent`, a batch member left out
    /// of its file or whose file could not be written): its cost is known, and it is zero.
    static func closedUnsent(_ db: Database, _ attempt: Int64) throws {
        try db.execute(sql: "UPDATE job_attempt SET cost_microusd=0, cost_source='price_table' WHERE id=? AND cost_microusd IS NULL AND input_tokens IS NULL",
                       arguments: [attempt])
    }

    /// One JSONL line, `{"custom_id", "method", "url", "body"}`, with the stored body spliced in.
    /// The stored body carries the schema as written (OFL 4), line breaks included; a raw CR or LF
    /// in valid JSON can only be whitespace between tokens (inside a string it must be escaped),
    /// so those bytes are dropped and every other byte is kept: one request per line.
    static func batchLine(key: String, body: Data) -> Data {
        var line = Data("{\"custom_id\":".utf8)
        line.append((try? JSONEncoder().encode(key)) ?? Data("\"\"".utf8))
        line.append(Data(",\"method\":\"POST\",\"url\":\"/v1/responses\",\"body\":".utf8))
        line.append(body.filter { $0 != 0x0A && $0 != 0x0D })
        line.append(Data("}\n".utf8))
        return line
    }

    private func batchParts(_ db: Database, _ generation: String) throws -> [Job] {
        try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND part<=parts ORDER BY part", arguments: [generation]).map(Job.init)
    }
    private func submission(of job: Job, _ db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT submission_id FROM job WHERE id=?", arguments: [job.id])
    }
    /// Decision 4: every unfinished part of the generation goes to the live route (the route is not in the key).
    private func routeLive(_ db: Database, generation: String, at stamp: Int64) throws {
        try db.execute(sql: "UPDATE job SET route='live', updated_at=? WHERE generation=? AND state!='done' AND route!='live'", arguments: [stamp, generation])
    }

    /// Batch step 1 inside the submission's transaction: xAI, `extract`, `queued`, desired,
    /// batch-route generations that are due, whole, with `prepare`'s guards in its order (state,
    /// desired, parts, `next_attempt_at`, routing probe, a failed sibling, pending inputs, a stored
    /// body that is obsolete, the persisted settings, the spend hold), then the build. A generation
    /// that does not fit the remaining caps stays queued and built for the next submission. Each
    /// part that goes in gets its open attempt and its `batch_member` row, and becomes `batched`.
    func prepareBatch(_ db: Database, submission: Int64, provider: ProcessingProvider = .xai, settings: (() -> ConversationBuilder.JobSettings)?,
                      now stamp: Int64, firstRecapsOnly: Bool = false) throws -> [Int64] {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("ai_prepare", heatCost) } // CPU per step (cloud-only audit)
        let generations = try String.fetchAll(db, sql: """
            SELECT generation FROM job j WHERE kind='extract' AND provider=? AND route='batch' AND state='queued' AND desired=1
              AND next_attempt_at<=? AND part<=parts
              AND NOT EXISTS(SELECT 1 FROM server_first_recap_handoff h WHERE h.generation=j.generation)
            GROUP BY generation ORDER BY MIN(CASE reason WHEN 'transcript_replaced' THEN 0 ELSE 1 END), MIN(id)
            """, arguments: [provider.rawValue, stamp])
        let persisted = settings?()
        var batched: [Int64] = [], bytes = 0
        var batchModel: String?
        // Muse 6: the estimated cost of every line already chosen in this submission counts
        // toward the threshold before the next replacement goes in (decision 11's estimate at the
        // batch price).
        // Fix 2 (Muse New 1): and every line still uncosted in the other submissions in flight.
        // Fix 3 (Muse New A): and every unsettled duplicate's uncharged lines; nil once anything in
        // flight, or placed in this file, has no estimate (the gate then fails closed).
        var reserved: Int64? = try SpendHolds.inFlight(db, excluding: submission)
        var perJob: [String: Int64?] = [:]
        for generation in generations {
            var rows = try batchParts(db, generation)
            guard let first = rows.first else { continue }
            if isHostedOwned?(db, first) == true { continue }
            if try blockUnresolvedFirstRecapPurchase(db, job: first, at: stamp) { continue }
            if firstRecapsOnly, try !ServerFirstRecapReference.isEligible(db, job: first) { continue }
            if firstRecapsOnly, try ServerFirstRecapPolicy.chosePhone(db, generation: generation) { continue }
            if try keepPrivate(db, first) { continue }
            if try refreshDisabledCalendar(db, job: first, at: stamp) { continue }
            if provider == .openrouter, let batchModel, first.model != batchModel { continue }
            if rows.contains(where: { $0.state == "failed" }), let queued = rows.first(where: { $0.state == "queued" }) {
                // Invariant 4, as `prepare` does: the queued parts fail with the sibling, bodies kept.
                _ = try fail(db, queued, attempts: queued.attempts, code: Self.code("sibling_failed", Self.marks(queued.error)), at: stamp)
                continue
            }
            if rows.contains(where: { $0.state != "queued" }) {
                // A part is already out (sent, batched or received): a batch takes whole generations
                // only, so the rest goes live (decision 3). A held part waits for its release.
                if !rows.contains(where: { $0.state == "held" }) { try routeLive(db, generation: generation, at: stamp) }
                continue
            }
            guard rows.allSatisfy({ $0.desired && $0.nextAttemptAt <= stamp && !Self.routing($0.error).probe }) else { continue }
            if try RecapRecovery.gate(db, generation: generation, kind: first.kind, target: first.target, reason: first.reason, timeZone: store.timeZone, now: stamp) { continue }
            if try inputsPending(db, generation: generation, kind: first.kind, target: first.target) { continue }
            if let until = try SpeakerHold.until(db, job: first, now: stamp) {
                try db.execute(sql: "UPDATE job SET next_attempt_at=?,updated_at=? WHERE generation=? AND state='queued'",
                               arguments: [until, stamp, generation])
                continue
            }
            if try rows.contains(where: { try $0.requestBody != nil && isObsolete(db, $0) }) {
                try retire(db, generation: generation, at: stamp)
                continue
            }
            if let persisted, !Self.matches(first, persisted) { continue }
            // Every part is `queued` here; none was ever attempted when `attempts` is 0 on each.
            if first.reason == "transcript_replaced", first.error != "released", rows.allSatisfy({ $0.attempts == 0 }),
               try holdReplacements(db, reserved) {
                try SpendHolds.hold(db, generation: generation, now: stamp)
                continue
            }
            if rows.contains(where: { $0.requestBody == nil }) {
                guard try buildGeneration(db, job: first, now: stamp) else { continue }
                rows = try batchParts(db, generation)
                guard !rows.isEmpty, rows.allSatisfy({ $0.state == "queued" && $0.desired && $0.requestBody != nil }) else { continue }
            }
            if try rows.contains(where: { try keepPrivate(db, $0) }) { continue }
            let lines = rows.map { Self.batchLine(key: $0.key, body: $0.requestBody ?? Data()) }
            let size = lines.reduce(0) { $0 + $1.count }
            if lines.contains(where: { $0.count > batchCaps.lineBytes }) || rows.count > batchCaps.lines || size > batchCaps.fileBytes {
                // Decision 10: a body over 25 MB (or a generation no file could hold) goes live.
                try routeLive(db, generation: generation, at: stamp)
                continue
            }
            guard batched.count + rows.count <= batchCaps.lines, bytes + size <= batchCaps.fileBytes else { continue }
            var allowed = true
            for row in rows { if try !allowPurchase(db, job: row, at: stamp) { allowed = false } }
            guard allowed else { continue }
            batchModel = first.model
            for row in rows {
                // A first-recaps-only batch may be created by the server (a possible server purchase); any other is the phone's.
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,server_purchase) VALUES(?,?,?)",
                               arguments: [row.id, stamp, firstRecapsOnly ? 1 : 0])
                let attempt = db.lastInsertedRowID
                let customID = firstRecapsOnly ? AnthropicBatchWire.newRecoveryID() : row.key
                try db.execute(sql: "INSERT INTO batch_member(submission_id,job_id,attempt_id,custom_id,body_sha) VALUES(?,?,?,?,?)",
                               arguments: [submission, row.id, attempt, customID, Self.bodySHA(row.requestBody ?? Data())])
                try db.execute(sql: "UPDATE job SET state='batched', submission_id=?, updated_at=? WHERE id=?", arguments: [submission, stamp, row.id])
                batched.append(row.id)
            }
            bytes += size
            if perJob[first.model] == nil {
                perJob[first.model] = try SpendEstimate.perJob(db, provider: first.provider, model: first.model, batch: true, price: { _ in nil })
            }
            if let each = perJob[first.model] ?? nil { reserved = reserved.map { $0 + each * Int64(rows.count) } } else { reserved = nil }
        }
        return batched
    }

    /// The lines a submission's file holds now (batch step 2): members still `batched` in it,
    /// desired, not marked for purge, with a stored body. Forgotten or superseded members are left out.
    func batchFileLines(_ db: Database, submission: Int64) throws -> [(jobID: Int64, line: Data)] {
        try Row.fetchAll(db, sql: """
            SELECT j.*, bm.custom_id FROM batch_member bm JOIN job j ON j.id=bm.job_id
            WHERE bm.submission_id=? AND bm.result_at IS NULL AND j.state='batched' AND j.submission_id=? AND j.desired=1
              AND j.purge_files=0 AND j.request_body IS NOT NULL ORDER BY j.id
            """, arguments: [submission, submission]).filter { try !isKeptPrivate(db, Job($0)) && calendarPermits($0["request_body"]) }.map { ($0["id"], Self.batchLine(key: $0["custom_id"], body: $0["request_body"])) }
    }

    /// Decision 12: a member counts as forgotten when its job is marked for purge or has lost its
    /// body (Forget nulls it in its own transaction; a built member always has one).
    static func batchForgotten(_ db: Database, jobs: Set<Int64>) throws -> Bool {
        guard !jobs.isEmpty else { return false }
        let list = jobs.sorted().map(String.init).joined(separator: ",")
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE id IN (\(list)) AND (purge_files=1 OR request_body IS NULL))") ?? false
    }

    /// One result line, in its own transaction (batch step 4). Re-reads are harmless: a line whose
    /// member was already handled changes nothing more than decision 6's one late cost fill and
    /// R73's late apply. The attempt closes with the line's usage and cost; then the job moves on
    /// by its state: `batched` here goes `received` (drained when obsolete, R60), through
    /// `malformed` on a schema breach, live with the doubled cap when incomplete (R67), or live
    /// with the normal backoff as `batch_item_error` (R72). A job still `queued`, desired and
    /// current takes the result instead of its live send (R73). Anything else: only the attempt.
    @discardableResult
    func receiveBatch(_ db: Database, submission: Int64, customID: String, outcome: BatchResultParser.Outcome,
                      now stamp: Int64, serverContextChecked: Bool = false) throws -> Receipt {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("ai_receive", heatCost) } // CPU per step (cloud-only audit)
        guard let member = try Row.fetchOne(db, sql: "SELECT job_id,attempt_id,result_at,body_sha FROM batch_member WHERE submission_id=? AND custom_id=?",
                                            arguments: [submission, customID]),
              let job = try Self.job(db, id: member["job_id"]) else { return .ignored }
        let attemptID: Int64 = member["attempt_id"]
        let kind = ProcessingRequestKind(rawValue: job.kind) ?? .extract
        var parsed: Result<StructuredResult, ProviderFailure>?
        if case .body(let result, _) = outcome { parsed = result }
        if case .success(let result)? = parsed, result.outcome == .completed, !Self.parses(result.json, kind: kind) {
            // A schema breach is a failed, paid attempt, as for a live result.
            parsed = .failure(ProviderFailure(error: .malformedResponse, usage: result.usage, cost: result.cost, responseID: result.responseID))
        }
        let open = try Bool.fetchOne(db, sql: "SELECT ended_at IS NULL FROM job_attempt WHERE id=?", arguments: [attemptID]) ?? false
        if open {
            try close(db, attemptID, outcome: parsed, fallback: "error", at: stamp)
        } else if let parsed {
            // Decision 6: an attempt closed with no cost (cancel, expiry, settle) takes the line's
            // usage and cost once; never a second row, never another outcome.
            let (usage, cost, id): (ProviderUsage, ProviderCost, String?) = {
                switch parsed {
                case .success(let r): return (r.usage, r.cost, r.responseID)
                case .failure(let f): return (f.usage, f.cost, f.responseID)
                }
            }()
            try db.execute(sql: """
                UPDATE job_attempt SET input_tokens=?, cached_tokens=?, output_tokens=?, reasoning_tokens=?, cost_microusd=?, cost_source=?,
                  response_id=COALESCE(response_id,?) WHERE id=? AND cost_source='unknown' AND cost_microusd IS NULL AND input_tokens IS NULL
                """, arguments: [usage.inputTokens, usage.cachedTokens, usage.outputTokens, usage.reasoningTokens, cost.microUSD, cost.source.rawValue, id, attemptID])
        }
        let handled = (member["result_at"] as Int64?) != nil
        if !handled {
            try db.execute(sql: "UPDATE batch_member SET result_at=? WHERE submission_id=? AND custom_id=?", arguments: [stamp, submission, customID])
        }
        let marks = Self.marks(job.error)
        let serverCreated = try Bool.fetchOne(db, sql: "SELECT server_created FROM batch_submission WHERE id=?",
                                              arguments: [submission]) == true
        if !handled, job.state == "batched", try self.submission(of: job, db) == submission {
            let obsolete = try isObsolete(db, job)
            if serverCreated, try !serverContextChecked || isKeptPrivate(db, job) {
                if obsolete { return try stop(db, job, at: stamp) }
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
                return try fail(db, job, attempts: job.attempts + 1,
                                code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
            }
            switch parsed {
            case .success(let result)? where result.outcome == .completed:
                try storeBatchResult(db, job, result, marks, at: stamp)
                if obsolete { try retire(db, generation: job.generation, at: stamp); return .drained }
                return .received
            case _ where serverCreated:
                if obsolete { return try stop(db, job, at: stamp) }
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
                return try fail(db, job, attempts: job.attempts + 1,
                                code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
            case .success(let result)? where result.outcome == .incomplete:
                if obsolete { return try stop(db, job, at: stamp) }
                // R67: one retry, live, with the output cap doubled; then failed.
                try routeLive(db, generation: job.generation, at: stamp)
                let base = StructuredRequest.defaultCap(kind), cap = job.outputCap ?? base
                guard cap <= base, job.attempts + 1 < Self.maxAttempts, let body = job.requestBody,
                      let doubled = try? Self.doubledBody(body, provider: ProcessingProvider(rawValue: job.provider) ?? .xai, cap: cap * 2, model: job.model) else {
                    return try fail(db, job, attempts: job.attempts + 1, code: Self.code("incomplete", marks), at: stamp)
                }
                return try requeue(db, job, attempts: job.attempts + 1, next: stamp, code: Self.code("incomplete", marks), body: doubled, cap: cap * 2, at: stamp)
            case .failure(let failure)? where failure.error == .malformedResponse:
                if obsolete { return try stop(db, job, at: stamp) }
                return try malformed(db, job, marks, at: stamp)
            default:
                // R72: an error string, an unknown shape or any other failed body: one counted
                // attempt, `batch_item_error` (never a code P7's redo sweep revives, R134), live.
                if obsolete { return try stop(db, job, at: stamp) }
                try routeLive(db, generation: job.generation, at: stamp)
                return try setBack(db, job, counted: true, code: Self.code("batch_item_error", marks), next: nil, at: stamp)
            }
        }
        // R73: the job went live (or back to the queue) before this line was read. Applied only
        // while it is still `queued`, desired and current, and still holds the very body that was
        // batched (Muse 4: a rebuild from another split has another body, so another fingerprint).
        guard !serverCreated, job.state == "queued", job.desired, job.attempts > 0, let body = job.requestBody,
              Self.bodySHA(body) == (member["body_sha"] as String?),
              case .success(let result)? = parsed, result.outcome == .completed, !(try isObsolete(db, job)) else { return .ignored }
        try storeBatchResult(db, job, result, marks, at: stamp)
        return .received
    }

    /// Which unsent members `dropUnsent` takes: those forgotten since the file was written
    /// (decision 12, checked before the create), every one `batchFileLines` leaves out (before
    /// the file is written), or all of them (the file could not be written: `writeFailed`).
    enum Unsent { case forgotten, excluded, writeFailed }

    /// Members that will not be sent with the submission's file. Nothing of theirs left the phone,
    /// so the attempt closes as an `error` whose cost is known to be zero, and the job is stopped
    /// when obsolete, otherwise set back on its own route: now and not counted when it was left
    /// out, counted with the normal backoff when the file could not be written (Muse 7: a full
    /// disk or an unsafe folder retries at 1 min, 5 min, 30 min, 2 h, then the job fails).
    @discardableResult
    func dropUnsent(_ db: Database, submission: Int64, _ which: Unsent, now stamp: Int64) throws -> Int {
        let filter: String
        switch which {
        case .forgotten: filter = "(j.purge_files=1 OR j.request_body IS NULL)"
        case .excluded: filter = "(j.purge_files=1 OR j.request_body IS NULL OR j.state!='batched' OR j.submission_id IS NOT bm.submission_id OR j.desired=0)"
        case .writeFailed: filter = "1"
        }
        let rows = try Row.fetchAll(db, sql: """
            SELECT bm.job_id,bm.attempt_id FROM batch_member bm JOIN job j ON j.id=bm.job_id
            WHERE bm.submission_id=? AND bm.result_at IS NULL AND \(filter) ORDER BY bm.job_id
            """, arguments: [submission])
        for member in rows {
            let jobID: Int64 = member["job_id"]
            try db.execute(sql: "UPDATE job_attempt SET ended_at=?, outcome='error' WHERE id=? AND ended_at IS NULL",
                           arguments: [stamp, member["attempt_id"] as Int64])
            try Self.closedUnsent(db, member["attempt_id"])
            // Fix 3 (Muse New D): never in an uploaded file, so Forget's membership purge skips it.
            try db.execute(sql: "UPDATE batch_member SET result_at=?, dropped_at=? WHERE submission_id=? AND job_id=?", arguments: [stamp, stamp, submission, jobID])
            guard let job = try Self.job(db, id: jobID), job.state == "batched", try self.submission(of: job, db) == submission else { continue }
            // Nothing of this member left the phone: not a purchase for the loop guard.
            try unsentPurchase(db, job: job)
            if try isObsolete(db, job) { _ = try stop(db, job, at: stamp); continue }
            if which == .writeFailed {
                _ = try setBack(db, job, counted: true, code: Self.code("batch_write_failed", Self.marks(job.error)), next: nil, at: stamp)
            } else {
                _ = try setBack(db, job, counted: false, code: Self.code("batch_no_result", Self.marks(job.error)), next: stamp, at: stamp)
            }
        }
        return rows.count
    }

    private func storeBatchResult(_ db: Database, _ job: Job, _ result: StructuredResult, _ marks: Marks, at stamp: Int64) throws {
        let json = try JSONEncoder().encode(result.json)
        try db.execute(sql: "UPDATE job SET state='received', response_body=?, error=?, updated_at=? WHERE id=?",
                       arguments: [json, marks == Marks() ? nil : Self.code("received", marks), stamp, job.id])
    }

    /// Every member with no handled line: its attempt closes `unknown` with cost unknown (counted,
    /// decision 4), and a job still `batched` here is stopped when obsolete, otherwise counted as
    /// `batch_no_result` and set back. `live` (cancel, expiry, xAI cancel, abandon) moves the
    /// generation to the live route; without it (R76's purge) it keeps its own route.
    func settleBatch(_ db: Database, submission: Int64, live: Bool, now stamp: Int64) throws {
        let serverCreated = try Bool.fetchOne(db, sql: "SELECT server_created FROM batch_submission WHERE id=?",
                                              arguments: [submission]) == true
        for member in try Row.fetchAll(db, sql: "SELECT job_id,attempt_id FROM batch_member WHERE submission_id=? AND result_at IS NULL ORDER BY job_id",
                                       arguments: [submission]) {
            let jobID: Int64 = member["job_id"]
            try db.execute(sql: "UPDATE job_attempt SET ended_at=?, outcome='unknown', cost_source='unknown' WHERE id=? AND ended_at IS NULL",
                           arguments: [stamp, member["attempt_id"] as Int64])
            try db.execute(sql: "UPDATE batch_member SET result_at=? WHERE submission_id=? AND job_id=?", arguments: [stamp, submission, jobID])
            guard let job = try Self.job(db, id: jobID), job.state == "batched", try self.submission(of: job, db) == submission else { continue }
            if try isObsolete(db, job) { _ = try stop(db, job, at: stamp); continue }
            if serverCreated {
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
                _ = try fail(db, job, attempts: job.attempts + 1,
                             code: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, at: stamp)
                continue
            }
            if live { try routeLive(db, generation: job.generation, at: stamp) }
            _ = try setBack(db, job, counted: true, code: Self.code("batch_no_result", Self.marks(job.error)), next: stamp, at: stamp)
        }
    }

    /// A missing creation receipt is never a reason to submit a second paid batch.
    func settleServerBatchCreation(_ db: Database, submission: Int64, unpaid: Bool, retry: Bool,
                                   failure: ServerFirstRecapHandoff.Failure, now stamp: Int64) throws {
        let members = try Row.fetchAll(db, sql: """
            SELECT job_id,attempt_id FROM batch_member WHERE submission_id=? AND result_at IS NULL
            """, arguments: [submission])
        for member in members {
            let jobID: Int64 = member["job_id"]
            let attemptID: Int64 = member["attempt_id"]
            try close(db, attemptID, outcome: nil, fallback: "unknown", at: stamp)
            if unpaid { try Self.closedUnsent(db, attemptID) }
            try db.execute(sql: "UPDATE batch_member SET result_at=? WHERE submission_id=? AND job_id=?", arguments: [stamp, submission, jobID])
            guard let job = try Self.job(db, id: jobID), job.state == "batched", try self.submission(of: job, db) == submission else { continue }
            if !unpaid { try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target) }
            if try isObsolete(db, job) { _ = try stop(db, job, at: stamp) }
            else if unpaid && retry {
                _ = try setBack(db, job, counted: false, code: "server_batch_unsent", next: stamp, at: stamp)
            } else {
                try db.execute(sql: "UPDATE job SET state='failed',error=?,updated_at=? WHERE id=?", arguments: [failure.rawValue, stamp, jobID])
            }
        }
        try db.execute(sql: "UPDATE batch_submission SET state='collected',error=?,reconciled_at=? WHERE id=?",
                       arguments: [retry ? "abandoned" : failure.rawValue, stamp, submission])
    }
}

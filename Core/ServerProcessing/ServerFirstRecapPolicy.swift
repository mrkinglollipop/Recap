import Foundation
import GRDB

enum ServerFirstRecapPolicy {
    enum DiagnosticPath: String {
        case server = "first_recap.server"
        case phoneMode = "first_recap.phone.mode"
        case phoneOpenRouterBackup = "first_recap.phone.openrouter_backup"
        case phoneFallback = "first_recap.phone.fallback"
        case phoneOther = "first_recap.phone.other"
    }

    static let fallbackKey = "processing.firstRecapPhoneFallback"
    private static let phoneOwnershipPrefix = "processing.firstRecapPhoneOwner."

    static func pilotAdmission(_ db: Database) throws -> ServerFirstRecapPilot.Admission {
        let answer = try Int.fetchOne(db, sql: "SELECT recap_first_recap_pilot()")
        return answer.flatMap(ServerFirstRecapPilot.Admission.init(rawValue:)) ?? .unknown
    }

    static func dispatchEnabled(_ db: Database,
                                session: () -> AccountSession? = { try? AccountConfiguration.savedSession() }) throws -> Bool {
        guard try !hasPersonalModel(db), try pilotAdmission(db) == .on else { return false }
        return try ServerProcessingEngine.modeInForce(db, session: session) == .serverOnly
    }

    private static func hasPersonalModel(_ db: Database) throws -> Bool {
        let selected = try AccountSettings.object(db, forKey: OwnModelSelection.settingKey) as? String
        return selected.flatMap(UUID.init(uuidString:)) != nil
    }

    struct DiagnosticSettings {
        let dispatchEnabled: Bool
        let openRouterBackup: Bool
    }

    /// Resolve preferences and any Keychain access before the caller starts writing a recap.
    static func diagnosticSettings(_ database: RecapDatabase, readBackupKey: (() -> Bool)? = nil) throws -> DiagnosticSettings {
        let (enabled, mode) = try database.queue.read { db in
            (try !hasPersonalModel(db) && pilotAdmission(db) == .on,
             // On-Device Only wins over a stored server choice (STT-3): This iPhone only then.
             try ServerProcessingMode.onDeviceOnly(db) ? .iphone
                : ServerProcessingMode.choice(try AccountSettings.object(db, forKey: ServerProcessingMode.settingKey) as? String))
        }
        guard enabled else { return .init(dispatchEnabled: false, openRouterBackup: false) }
        let dispatch: Bool
        if let mode {
            dispatch = mode == .serverOnly
        } else {
            let session = try? AccountConfiguration.ordinarySession()
            dispatch = try database.queue.read { try dispatchEnabled($0, session: { session }) }
        }
        guard dispatch, let readBackupKey else { return .init(dispatchEnabled: dispatch, openRouterBackup: false) }
        let backup = try database.queue.read {
            (try AccountSettings.object($0, forKey: ClaudeAccounts.fallbackKey) as? NSNumber)?.boolValue == true
        }
        return .init(dispatchEnabled: dispatch, openRouterBackup: backup && readBackupKey())
    }

    /// Count the writer that actually delivered the first recap. Read current routing preferences
    /// for the reasons that have no receipt. The caller emits the mark only after commit.
    static func diagnosticPath(_ db: Database, job: ProcessingQueue.Job, hasHandoff: Bool,
                               settings: DiagnosticSettings) throws -> DiagnosticPath? {
        guard try ServerFirstRecapReference.isEligible(db, job: job) else { return nil }
        if hasHandoff { return .server }
        let batchOrigin = try Bool.fetchOne(db, sql: """
            SELECT s.server_created FROM batch_member m JOIN batch_submission s ON s.id=m.submission_id
            WHERE m.job_id=? AND m.attempt_id=(SELECT MAX(id) FROM job_attempt WHERE job_id=?)
            """, arguments: [job.id, job.id])
        if batchOrigin == true { return .server }
        if !settings.dispatchEnabled { return .phoneMode }
        if try chosePhone(db, generation: job.generation) { return .phoneFallback }
        if batchOrigin == nil, job.provider == ProcessingProvider.anthropic.rawValue, settings.openRouterBackup {
            return .phoneOpenRouterBackup
        }
        return .phoneOther
    }

    static func deviceDiagnosticPath(_ db: Database, conversation: Int64, settings: DiagnosticSettings) throws -> DiagnosticPath? {
        guard try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)",
                                arguments: [String(conversation)]) == true else { return nil }
        return try !settings.dispatchEnabled || ServerProcessingMode.onDeviceOnly(db) ? .phoneMode : .phoneOther
    }

    static func allowsServer(_ db: Database, entry: ServerFirstRecapHandoff, keys: ProviderKeyStoring,
                             secrets: ServerFirstRecapSecretStore = .init(),
                             session: () throws -> AccountSession? = { try AccountConfiguration.ordinarySession() }) throws -> Bool {
        guard let current = try session(), current.accountID == entry.accountID,
              try ServerProcessingEngine.modeInForce(db, session: { current }) == .serverOnly else { return false }
        return try allowsReceipt(entry, keys: keys, secrets: secrets, session: { current })
    }

    /// Dispatch can stop while an already-paid, still-valid receipt is being collected.
    static func allowsReceipt(_ entry: ServerFirstRecapHandoff, keys: ProviderKeyStoring,
                              secrets: ServerFirstRecapSecretStore = .init(),
                              session: () throws -> AccountSession? = { try AccountConfiguration.ordinarySession() }) throws -> Bool {
        guard let current = try session(), current.accountID == entry.accountID,
              let credentials = entry.credentials, credentials.count == entry.parts.count,
              let secret = try secrets.read() else { return false }
        return try (credentials + (entry.alternateCredentials ?? [])).allSatisfy { try $0.matches(keys, secret: secret) }
    }

    /// An unavailable server alone cannot tell us if it already sent the request.
    static func allowsPhoneFallback(_ db: Database, state: ServerFirstRecapDelivery.State) throws -> Bool {
        guard state == .cancelled(beforeSend: true),
              try ServerProcessingEngine.modeInForce(db) == .serverOnly,
              try !ServerProcessingMode.onDeviceOnly(db) else { return false }
        return (try AccountSettings.object(db, forKey: fallbackKey) as? NSNumber)?.boolValue ?? false
    }

    static func chosePhone(_ db: Database, generation: String) throws -> Bool {
        (try AccountSettings.object(db, forKey: phoneOwnershipPrefix + generation) as? NSNumber)?.boolValue == true
    }

    static func recordPhoneOwnership(_ db: Database, generation: String) throws {
        try AccountSettings.set(db, value: true, forKey: phoneOwnershipPrefix + generation)
    }

    static func removePhoneOwnership(_ db: Database, generation: String) throws {
        try db.execute(sql: "DELETE FROM setting WHERE key=?", arguments: [phoneOwnershipPrefix + generation])
    }

    private static func purchaseFenceKey(_ target: String) -> String { "processing.firstRecapPaymentUnresolved." + target }

    static func retainPurchaseFence(_ db: Database, target: String) throws {
        try AccountSettings.set(db, value: true, forKey: purchaseFenceKey(target))
    }

    private static let ownerRetryPrefix = "processing.firstRecapConfirmedRetry."

    static func authorizeOneRetry(_ db: Database, generation: String) throws {
        try AccountSettings.set(db, value: true, forKey: ownerRetryPrefix + generation)
    }

    static func isOwnerConfirmedRetry(_ db: Database, generation: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)",
                          arguments: [ownerRetryPrefix + generation]) == true
    }

    static func canPrepareOwnerRetry(_ db: Database, job: ProcessingQueue.Job) throws -> Bool {
        guard job.reason == "improve", try isOwnerConfirmedRetry(db, generation: job.generation) else { return false }
        return try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM job_attempt WHERE job_id=?)", arguments: [job.id]) == true
    }

    static func purchaseFenced(_ db: Database, job: ProcessingQueue.Job) throws -> Bool {
        try retainedFence(db, job: job) || openOtherPurchase(db, job: job)
    }

    /// A purchase whose outcome may never be known. Only the owner's confirmed retry passes it.
    static func retainedFence(_ db: Database, job: ProcessingQueue.Job) throws -> Bool {
        guard job.kind == "extract" else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)
              AND EXISTS(SELECT 1 FROM setting WHERE key=?)
            """, arguments: [job.target, purchaseFenceKey(job.target)]) == true
    }

    /// Another generation's server purchase for this conversation is still open, whether or not
    /// that generation is still wanted: `desired` decides what is shown, not what was bought. The
    /// new generation waits for it to settle instead of failing.
    static func openOtherPurchase(_ db: Database, job: ProcessingQueue.Job) throws -> Bool {
        guard job.kind == "extract", let target = Int64(job.target) else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)
              AND (EXISTS(SELECT 1 FROM server_first_recap_handoff h WHERE h.generation!=?
                  AND json_extract(CAST(h.body AS TEXT),'$.reference.conversation_id')=?)
                OR EXISTS(SELECT 1 FROM batch_member m JOIN job j ON j.id=m.job_id
                  JOIN batch_submission s ON s.id=m.submission_id
                  WHERE j.kind='extract' AND j.target=? AND j.generation!=? AND m.result_at IS NULL AND
                    (s.server_created=1 OR EXISTS(SELECT 1 FROM server_first_recap_batch b WHERE b.submission_id=s.id))))
            """, arguments: [job.target, job.generation, target, job.target, job.generation]) == true
    }

    static func priorUnresolvedPurchase(_ db: Database, job: ProcessingQueue.Job) throws -> Bool {
        guard job.kind == "extract", try dispatchEnabled(db),
              try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)",
                                arguments: [job.target]) == true else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job old JOIN job_attempt a ON a.job_id=old.id
              WHERE old.kind='extract' AND old.target=? AND old.part=? AND a.ended_at IS NOT NULL
                AND \(unresolvedServerPurchase))
            """, arguments: [job.target, job.part]) == true
    }

    /// An ended attempt that may have bought a recap through the server without delivering it. The phone's own call
    /// (`server_purchase=0`) never counts. A cut-off phone call retries on the queue's ordinary backoff
    /// instead (two cuts free, then counted, then failed), never failing on the first cut. NULL is an attempt
    /// from before the marker existed: it counts until the server proves otherwise (`liftUnsentFence`).
    private static let unresolvedServerPurchase = """
        COALESCE(a.server_purchase,1)=1
        AND ((a.outcome='unknown' AND COALESCE(a.cost_microusd,-1)!=0) OR COALESCE(a.cost_microusd,0)>0)
        AND NOT \(deliveredPurchase)
        """

    /// Conversations whose fence may be lifted with the server's proof: fenced, still without a recap, and with
    /// nothing open on the phone (no attempt in flight, no handoff or server batch for any generation).
    /// One question per conversation until it is due again (`deferProof`).
    static func fencedForProof(_ db: Database, now: Int64) throws -> [Int64] {
        let target = "substr(s.key, \(purchaseFenceKey("").count + 1))"
        return try Int64.fetchAll(db, sql: """
            SELECT CAST(\(target) AS INTEGER) AS conversation FROM setting s
            WHERE s.key GLOB ? AND \(nothingOpen(target))
              AND COALESCE((SELECT CAST(d.value AS INTEGER) FROM setting d WHERE d.key=? || \(target)), 0)<=?
            ORDER BY conversation
            """, arguments: [purchaseFenceKey("*"), proofDueKey(""), now])
    }

    private static func proofDueKey(_ target: String) -> String { "processing.firstRecapProofDue." + target }
    /// After "may have bought", ask again in 6 hours (the server may settle it); after no answer, in 15 minutes.
    static let proofAfterPurchase: Int64 = 6 * 3_600_000
    static let proofAfterError: Int64 = 15 * 60_000

    /// Release review of #985: never ask about the same conversation on every pass. Also drops the marks of
    /// conversations no longer fenced.
    static func deferProof(_ db: Database, conversation: Int64, until: Int64) throws {
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [proofDueKey(String(conversation)), String(until)])
        try db.execute(sql: "DELETE FROM setting WHERE key GLOB ? AND NOT EXISTS(SELECT 1 FROM setting f WHERE f.key=? || substr(setting.key, ?))",
                       arguments: [proofDueKey("*"), purchaseFenceKey(""), proofDueKey("").count + 1])
    }

    /// No recap yet, and no purchase of any generation that could still change: every attempt ended, no handoff names
    /// the conversation, and no server batch holds one of its jobs.
    private static func nothingOpen(_ target: String) -> String {
        """
        NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=\(target))
        AND NOT EXISTS(SELECT 1 FROM job j JOIN job_attempt a ON a.job_id=j.id
                       WHERE j.kind='extract' AND j.target=\(target) AND a.ended_at IS NULL)
        AND NOT EXISTS(SELECT 1 FROM server_first_recap_handoff h
                       WHERE CAST(json_extract(CAST(h.body AS TEXT),'$.reference.conversation_id') AS TEXT)=\(target))
        AND NOT EXISTS(SELECT 1 FROM batch_member m JOIN job j ON j.id=m.job_id
                       WHERE j.kind='extract' AND j.target=\(target)
                         AND (m.result_at IS NULL OR EXISTS(SELECT 1 FROM server_first_recap_batch b WHERE b.submission_id=m.submission_id)))
        """
    }

    /// A cut-off phone call can leave its cost unknown. The server's answer, requested at `asked`, proves it never took a
    /// first recap for this conversation past a proven unsent cancel, so no live attempt that ended before that moment
    /// was a server purchase. Batch attempts are excluded: a server batch names only its first conversation, so the answer
    /// cannot speak for the rest. Covered attempts are marked as the phone's own; their costs stay as recorded, since a
    /// cut-off phone call may still be billed. Once nothing else counts, the fence is lifted and failed generations go back
    /// to the queue whole. The ordinary prepare checks every fence again before anything is built or bought. True when the
    /// fence was lifted.
    @discardableResult
    static func liftUnsentFence(_ db: Database, conversation: Int64, asked: Int64) throws -> Bool {
        let target = String(conversation)
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?) AND \(nothingOpen("?"))",
                                arguments: [purchaseFenceKey(target), target, target, target, target]) == true else { return false }
        try db.execute(sql: """
            UPDATE job_attempt SET server_purchase=0
            WHERE COALESCE(server_purchase,1)=1 AND ended_at IS NOT NULL AND ended_at<?
              AND job_id IN (SELECT id FROM job WHERE kind='extract' AND target=?)
              AND id NOT IN (SELECT attempt_id FROM batch_member)
            """, arguments: [asked, target])
        guard try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM job j JOIN job_attempt a ON a.job_id=j.id
              WHERE j.kind='extract' AND j.target=? AND \(unresolvedServerPurchase))
            """, arguments: [target]) == true else { return false }
        try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?)", arguments: [purchaseFenceKey(target), proofDueKey(target)])
        try db.execute(sql: """
            UPDATE job SET state='queued', error=NULL, next_attempt_at=0
            WHERE state='failed' AND desired=1 AND generation IN (
              SELECT generation FROM job WHERE kind='extract' AND target=? AND desired=1 AND state='failed' AND error=?)
            """, arguments: [target, ServerFirstRecapHandoff.Failure.unconfirmed.rawValue])
        return true
    }

    /// A paid attempt whose result reached the phone is settled, published or not (late audio can
    /// make it stale, or retire it unpublished). Only a purchase whose result never arrived stays open.
    /// A reply cut short at the output limit (`incomplete`) also arrived: the outcome is only ever set from a
    /// parsed reply, so that purchase is settled too and its R67 retry is not fenced.
    private static let deliveredPurchase = """
        ((a.outcome='ok' AND EXISTS(SELECT 1 FROM run r WHERE r.job_id=a.job_id)) OR a.outcome='incomplete')
        """

    /// One-time repair for a late-audio clash: a later generation whose first recap the server already wrote can fail as
    /// "unconfirmed" before anything is sent.
    /// A fence is lifted only with positive proof: a delivered purchase for that conversation, and
    /// no attempt that is open, of unknown cost, or paid without a delivered result. The failed
    /// generations it then frees, with no attempt on any part, go back to the queue whole; the
    /// ordinary prepare checks every fence again before anything is built or bought.
    static func repairDeliveredPurchaseFences(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM setting WHERE key GLOB ?
              AND EXISTS(SELECT 1 FROM job j JOIN job_attempt a ON a.job_id=j.id
                WHERE j.kind='extract' AND j.target=substr(setting.key, ?) AND \(deliveredPurchase))
              AND NOT EXISTS(SELECT 1 FROM job j JOIN job_attempt a ON a.job_id=j.id
                WHERE j.kind='extract' AND j.target=substr(setting.key, ?)
                  AND (a.ended_at IS NULL OR (COALESCE(a.cost_microusd,-1)!=0 AND NOT \(deliveredPurchase))))
            """, arguments: [purchaseFenceKey("*"), purchaseFenceKey("").count + 1, purchaseFenceKey("").count + 1])
        try db.execute(sql: """
            UPDATE job SET state='queued', error=NULL, next_attempt_at=0
            WHERE state='failed' AND desired=1 AND generation IN (
              SELECT g.generation FROM job g
              WHERE g.kind='extract' AND g.desired=1 AND g.state='failed' AND g.error=?
                AND NOT EXISTS(SELECT 1 FROM setting WHERE key=? || g.target)
                AND NOT EXISTS(SELECT 1 FROM job sibling JOIN job_attempt a ON a.job_id=sibling.id
                               WHERE sibling.generation=g.generation))
            """, arguments: [ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, purchaseFenceKey("")])
    }

    /// One-time repair: before `ProcessingQueue.receive` handled replies cut short at the output limit, a reply could reach
    /// the phone and have its cost recorded but still fail the recap as "unconfirmed". A failed single-part first recap
    /// with no recap yet gets its R67 retry (once, live, with the output cap doubled) and loses its fence when nothing else
    /// is unresolved. The old handoff is acknowledged on the next pass (`ServerFirstRecapHandoff.disposition`), and the
    /// ordinary prepare checks every fence again before anything is bought.
    static func repairIncompleteServerReplies(_ db: Database, now: Int64) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT j.id,j.target,j.provider,j.model,j.output_cap,j.attempts,j.request_body FROM job j
            WHERE j.kind='extract' AND j.state='failed' AND j.desired=1 AND j.parts=1 AND j.error=?
              AND j.request_body IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=j.target)
              AND (SELECT a.outcome FROM job_attempt a WHERE a.job_id=j.id ORDER BY a.id DESC LIMIT 1)='incomplete'
            """, arguments: [ServerFirstRecapHandoff.Failure.unconfirmed.rawValue])
        let base = StructuredRequest.defaultCap(.extract)
        for row in rows {
            let id: Int64 = row["id"], target: String = row["target"], attempts: Int = row["attempts"]
            let cap = (row["output_cap"] as Int?) ?? base
            guard cap <= base, attempts < ProcessingQueue.maxAttempts,
                  let provider = ProcessingProvider(rawValue: row["provider"]), let body: Data = row["request_body"],
                  let doubled = try? ProcessingQueue.doubledBody(body, provider: provider, cap: cap * 2, model: row["model"]) else { continue }
            try db.execute(sql: """
                UPDATE job SET state='queued', error='incomplete', next_attempt_at=0, request_body=?, output_cap=?, updated_at=?
                WHERE id=?
                """, arguments: [doubled, cap * 2, now, id])
            if try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM job j JOIN job_attempt a ON a.job_id=j.id
                  WHERE j.kind='extract' AND j.target=? AND (a.ended_at IS NULL OR (\(unresolvedServerPurchase))))
                """, arguments: [target]) == true {
                try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?)", arguments: [purchaseFenceKey(target), proofDueKey(target)])
            }
        }
    }

    static func prunePhoneOwnership(_ db: Database) throws {
        for prefix in [phoneOwnershipPrefix, ownerRetryPrefix] {
            try db.execute(sql: """
                DELETE FROM setting WHERE key GLOB ? AND NOT EXISTS (
                    SELECT 1 FROM job WHERE generation=substr(setting.key, ?) AND desired=1
                      AND part<=parts AND state IN ('queued','held','sending','batched','received')
                )
                """, arguments: [prefix + "*", prefix.count + 1])
        }
    }
}

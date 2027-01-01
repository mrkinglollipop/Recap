import Foundation
import GRDB

/// Flow 9, Improve, as an API only (R136: no button and no confirm sheet until mocks are
/// approved). `plan` is what a confirmation shows; `queue` acts only with the confirmations the
/// plan asked for, and re-plans inside its own transaction, refusing when the work grew or now
/// needs a confirmation it was not given. Improve is never held by the spend threshold.
enum ImproveScope: Equatable {
    case conversation(Int64)
    /// A local day key, `2026-11-11`: its conversations, then its day rollup.
    case day(String)
    /// The conversations checked in Select, across any days: only those conversations, then their
    /// days' summaries by the stale rule, as with one conversation.
    case conversations([Int64])
    /// Every conversation, then every rollup scope.
    case everything
}

/// What an Improve would do (flow 9; brief section 5).
struct ImprovePlan: Equatable {
    static let batchAt = 25

    let scope: ImproveScope
    /// Conversation ids to re-extract, ascending: closed, in scope, whose key under the current
    /// settings at the current revision is new, superseded or failed (any run origin, or none).
    let conversations: [Int64]
    /// Rollup scope keys to rebuild: only scopes with no extraction queued by this plan.
    let rollups: [String]
    /// Conversations in scope whose replacement is held by the threshold; Improve releases them.
    let held: Int
    /// `live` under 25 extraction jobs, `batch` at 25 or more.
    let route: String
    /// Decision 11's estimate for the extractions, at the price of the route they will take;
    /// nil when there is no past attempt or no price (show the count only).
    let estimateMicroUSD: Int64?
    /// Library-wide work must be confirmed after showing its count and estimate.
    let needsConfirmation: Bool
    /// `.everything` while month-to-date spend is over the threshold.
    let needsExtraConfirmation: Bool
    /// What the confirmation is bound to (P9 fix 2, Codex 5): the settings the plan was made
    /// under, and the job key of every extraction and rollup it would queue (each key carries the
    /// target, revision, provider, model, effort, prompt and schema version). `queue` refuses
    /// with `.changed` when either differs from what was shown.
    let settings: ConversationBuilder.JobSettings
    let keys: [String]

    var extractCount: Int { conversations.count }
    var rollupCount: Int { rollups.count }
}

/// Inputs both `plan` and `queue` read: the current settings, the spend threshold and zone,
/// whether the batch route is usable (an unusable route sends batch jobs live, at the live
/// price), and OpenRouter's stored price snapshot.
struct ImproveContext {
    var settings: ConversationBuilder.JobSettings
    var threshold: Int64
    var timeZone: TimeZone
    var batchUsable: Bool
    var price: (String) -> ProviderPriceSnapshot? = { _ in nil }
}

enum Improve {
    struct Confirmations: OptionSet {
        let rawValue: Int
        /// The count and estimate were shown for library-wide work.
        static let count = Confirmations(rawValue: 1)
        /// Improve-everything while over the threshold.
        static let overThreshold = Confirmations(rawValue: 2)
    }
    enum Refusal: Error, Equatable {
        case needsConfirmation, needsExtraConfirmation, retryNoLongerAvailable
        /// The work in scope grew, or its settings or request identities changed, since the plan was
    /// shown: show the new one.
        case changed(ImprovePlan)
    }

    private static func conversationIDs(_ db: Database, scope: ImproveScope) throws -> [Int64] {
        switch scope {
        case .conversation(let id):
            return try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE id=? AND state='closed'", arguments: [id])
        case .day(let key):
            return try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE day=? AND state='closed' ORDER BY id", arguments: [key])
        case .conversations(let ids):
            guard !ids.isEmpty else { return [] }
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE id IN (\(marks)) AND state='closed' ORDER BY id", arguments: StatementArguments(ids))
        case .everything:
            return try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE state='closed' ORDER BY id")
        }
    }

    /// A key that exists in any state but `superseded` or `failed` is already produced, queued,
    /// held or on its way; a superseded or failed key is revived whole by `queue` (R28, R134).
    private static func needed(_ db: Database, key: String) throws -> Bool {
        guard let state = try String.fetchOne(db, sql: "SELECT state FROM job WHERE job_key=?", arguments: [key]) else { return true }
        return state == "superseded" || state == "failed"
    }

    /// SO-F: why a recap is worth remaking. Improve does not offer a recap just because its job key differs;
    /// effort alone never counts.
    enum Reason: Equatable {
        /// Made by another provider or model (an on-device recap included).
        case olderModel
        /// The transcript moved on since: a cloud upgrade, an edit, a Forget, or new speaker
        /// names (DZ1's `changingLabels` bumps the revision when a line's speaker label changes).
        case newerTranscript
        case failed
        case missing
    }

    /// The reason the closed conversation's recap would be remade under `settings`, or nil when it
    /// is current in every way that matters, or its current request is already queued or done.
    static func reason(_ db: Database, conversation id: Int64, settings: ConversationBuilder.JobSettings) throws -> Reason? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.transcript_rev,c.run_id,r.provider,r.model,r.prompt_version,r.schema_version,r.input_rev
            FROM conversation c LEFT JOIN run r ON r.id=c.run_id WHERE c.id=? AND c.state='closed'
            """, arguments: [id]) else { return nil }
        let revision: Int64 = row["transcript_rev"]
        let key = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: revision, settings: settings).key
        guard try needed(db, key: key) else { return nil }
        // A recap kept private by a recording rule fails on purpose; offering it would offer it forever.
        if try RuleProcessingIntervals.jobIsPrivate(db, kind: "extract", target: String(id), timeZone: .current) { return nil }
        // The newest request for this recap failed and nothing has replaced it.
        if try String.fetchOne(db, sql: "SELECT state FROM job WHERE kind='extract' AND target=? ORDER BY id DESC LIMIT 1", arguments: [String(id)]) == "failed" {
            return .failed
        }
        guard (row["run_id"] as Int64?) != nil, let provider: String = row["provider"] else { return .missing }
        if provider != settings.provider || (row["model"] as String) != settings.model { return .olderModel }
        if (row["input_rev"] as Int64) < revision, try !ConversationOperations.writtenInOneRead(db, conversation: id) { return .newerTranscript }
        return nil
    }

    /// Whether Improve should rebuild a day or week summary (part 5 of SO-F). The scheduler keeps
    /// summaries current as conversations change (the 30-minute rule, the week's due time), so a
    /// newer input alone is its work, not Improve's. Improve offers a scope only when its input has
    /// something to say (an empty scope is retired unsent at the build, so offering it would offer
    /// it forever) and its summary was made under another model or an older rollup contract, or
    /// the newest request at the current revision failed. Effort alone never counts.
    static func rollupNeeded(_ db: Database, key: String, settings: ConversationBuilder.JobSettings, timeZone: TimeZone) throws -> String? {
        let kind = RollupScopes.kind(of: key)
        let wanted = settings.forKind(kind)
        let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [key]) ?? 0
        let rollupKey = ConversationBuilder.jobKeys(kind: kind, target: key, part: 1, inputRev: rev, settings: wanted).key
        guard try needed(db, key: rollupKey) else { return nil }
        guard let material = try RollupInputBuilder.collect(db, key: key, timeZone: timeZone), !material.isEmpty,
              try !RuleProcessingIntervals.jobIsPrivate(db, kind: kind, target: key, timeZone: timeZone) else { return nil }
        if try Row.fetchOne(db, sql: "SELECT state,input_rev FROM job WHERE kind=? AND target=? ORDER BY id DESC LIMIT 1", arguments: [kind, key])
            .map({ ($0["state"] as String) == "failed" && ($0["input_rev"] as Int64) == rev }) == true { return rollupKey }
        guard let run = try Row.fetchOne(db, sql: """
            SELECT r.provider,r.model,r.prompt_version,r.schema_version FROM summary s JOIN run r ON r.id=s.run_id WHERE s.scope=? AND s.scope_key=?
            """, arguments: [kind, key]) else { return nil }
        if (run["provider"] as String) != wanted.provider || (run["model"] as String) != wanted.model
            || (run["prompt_version"] as Int) < wanted.promptVersion || (run["schema_version"] as Int) < wanted.schemaVersion { return rollupKey }
        return nil
    }

    /// `force` (ASK-R, MRGM1): an explicit owner request to redo, as from an Ask card. It plans every
    /// recap whose current job key is free, even one SO-F's `reason` calls current, and rollups by
    /// key alone. Improve's own screens never force.
    static func plan(_ db: Database, scope: ImproveScope, context: ImproveContext, now stamp: Int64, force: Bool = false) throws -> ImprovePlan {
        let settings = context.settings
        let inScope = try conversationIDs(db, scope: scope)
        var conversations: [Int64] = []
        var keys: [String] = []
        var days: Set<String> = []
        for id in inScope {
            guard let row = try Row.fetchOne(db, sql: "SELECT transcript_rev,day FROM conversation WHERE id=?", arguments: [id]) else { continue }
            if !force {
                guard try reason(db, conversation: id, settings: settings) != nil else { continue }
            }
            conversations.append(id)
            keys.append(ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: row["transcript_rev"], settings: settings).key)
            days.insert(row["day"])
        }
        // Rollups: none for one conversation; the day's for a day; every scope for everything.
        // A scope with an extraction queued by this plan is left to P8's stale rule.
        var scopes: [String] = []
        switch scope {
        case .conversation, .conversations: break
        case .day(let key): scopes = try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input WHERE scope_key=?", arguments: [key])
        case .everything: scopes = try String.fetchAll(db, sql: "SELECT scope_key FROM rollup_input ORDER BY scope_key")
        }
        let weeks = Set(days.compactMap { RollupScopes.week(ofDay: $0, timeZone: context.timeZone) })
        var rollups: [String] = []
        for key in scopes where !days.contains(key) && !weeks.contains(key) {
            if force {
                let kind = RollupScopes.kind(of: key)
                let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [key]) ?? 0
                let rollupKey = ConversationBuilder.jobKeys(kind: kind, target: key, part: 1, inputRev: rev, settings: settings.forKind(kind)).key
                if try needed(db, key: rollupKey) { rollups.append(key); keys.append(rollupKey) }
            } else if let rollupKey = try rollupNeeded(db, key: key, settings: settings, timeZone: context.timeZone) { rollups.append(key); keys.append(rollupKey) }
        }
        let held = try heldTargets(db, scope: scope, inScope: inScope).count
        let personal = settings.provider == ProcessingProvider.ownModel.rawValue
        let route = !personal && conversations.count >= ImprovePlan.batchAt ? "batch" : "live"
        var estimate: Int64?
        if !conversations.isEmpty {
            let batchPrice = route == "batch" && context.batchUsable
            estimate = try SpendEstimate.perJob(db, provider: settings.provider, model: settings.model, batch: batchPrice, price: context.price)
                .map { $0 * Int64(conversations.count) }
        }
        let over = try !personal && SpendLedger.over(db, now: stamp, timeZone: context.timeZone, threshold: context.threshold)
        return ImprovePlan(scope: scope, conversations: conversations, rollups: rollups, held: held, route: route, estimateMicroUSD: estimate,
                           needsConfirmation: scope == .everything && (!conversations.isEmpty || !rollups.isEmpty),
                           needsExtraConfirmation: scope == .everything && over, settings: settings, keys: keys)
    }

    private static func heldTargets(_ db: Database, scope: ImproveScope, inScope: [Int64]) throws -> [String] {
        let targets = try String.fetchAll(db, sql: "SELECT DISTINCT target FROM job WHERE kind='extract' AND state='held' AND error='held_spend' ORDER BY target")
        if scope == .everything { return targets }
        let ids = Set(inScope.map(String.init))
        return targets.filter(ids.contains)
    }

    /// One transaction (the caller's write): re-plans, refuses without the confirmations the
    /// fresh plan needs or when it holds work the shown plan did not, then queues the confirmed
    /// conversations still needed (reason `improve`, the plan's route; a revived key keeps its
    /// old route), releases the scope's held replacements (`released`, never held again), and
    /// queues the rollups (live). Returns what it queued.
    @discardableResult
    static func queue(_ db: Database, plan shown: ImprovePlan, confirmations: Confirmations, context: ImproveContext, now stamp: Int64, force: Bool = false,
                      confirmedAmbiguousRetry: Bool = false) throws -> ImprovePlan {
        let fresh = try plan(db, scope: shown.scope, context: context, now: stamp, force: force)
        if fresh.needsConfirmation, !confirmations.contains(.count) { throw Refusal.needsConfirmation }
        if fresh.needsExtraConfirmation, !confirmations.contains(.overThreshold) { throw Refusal.needsExtraConfirmation }
        // Codex 5 (fix 2): the same conversations under other settings are other paid work.
        if !Set(fresh.conversations).isSubset(of: shown.conversations) || !Set(fresh.rollups).isSubset(of: shown.rollups)
            || fresh.route != shown.route || fresh.settings != shown.settings || !Set(fresh.keys).isSubset(of: shown.keys) { throw Refusal.changed(fresh) }
        if confirmedAmbiguousRetry {
            guard case .conversation(let id) = fresh.scope, fresh.conversations == [id], fresh.route == "live",
                  let failure = try String.fetchOne(db, sql: """
                      SELECT error FROM job WHERE kind='extract' AND target=? AND desired=1 AND state='failed'
                      AND error IN (?,?) AND NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=job.target)
                      ORDER BY id DESC LIMIT 1
                      """, arguments: [String(id), ServerFirstRecapHandoff.Failure.unconfirmed.rawValue,
                                       ServerFirstRecapHandoff.Failure.writerUnconfirmed.rawValue]),
                  ServerFirstRecapHandoff.Failure(rawValue: failure)?.mayHaveBeenCharged == true else {
                throw Refusal.retryNoLongerAvailable
            }
        }
        try db.execute(sql: "INSERT INTO improve_run(created_at,route) VALUES(?,?)", arguments: [stamp, fresh.route == "batch" && context.batchUsable ? "batch" : "live"])
        let runID = db.lastInsertedRowID
        for id in fresh.conversations {
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id]) ?? 0
            if force {
                let key = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: rev, settings: context.settings)
                if let generation = try String.fetchOne(db, sql: "SELECT generation FROM job WHERE job_key=?", arguments: [key.key]) {
                    let suffix = ":before-redo:" + String(runID)
                    try db.execute(sql: "UPDATE job SET job_key=job_key || ?,generation=generation || ?,desired=0 WHERE generation=?", arguments: [suffix, suffix, generation])
                    try db.execute(sql: "UPDATE improve_member SET generation=generation || ? WHERE generation=?", arguments: [suffix, generation])
                }
            }
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "improve", settings: context.settings, now: stamp, route: fresh.route)
            if confirmedAmbiguousRetry {
                guard let generation = try String.fetchOne(db, sql: """
                    SELECT generation FROM job WHERE kind='extract' AND target=? AND desired=1 AND reason='improve' AND state='queued' AND part=1
                    """, arguments: [String(id)]) else { throw Refusal.retryNoLongerAvailable }
                try ServerFirstRecapPolicy.authorizeOneRetry(db, generation: generation)
            }
        }
        for target in try heldTargets(db, scope: shown.scope, inScope: try conversationIDs(db, scope: shown.scope)) {
            try SpendHolds.release(db, target: target, now: stamp)
        }
        for key in fresh.rollups {
            let kind = RollupScopes.kind(of: key)
            let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [key]) ?? 0
            try ExtractionJobs.queue(db, kind: kind, target: key, rev: rev, reason: "improve", settings: context.settings.forKind(kind), now: stamp, route: "live")
        }
        for key in fresh.keys {
            if let row = try Row.fetchOne(db, sql: "SELECT generation,kind FROM job WHERE job_key=?", arguments: [key]) {
                // A new explicit run owns revived generations; an old cancellation must not stop them.
                try db.execute(sql: "DELETE FROM improve_member WHERE generation=?", arguments: [row["generation"] as String])
                try db.execute(sql: "INSERT INTO improve_member(run_id,generation,kind) VALUES(?,?,?)", arguments: [runID, row["generation"] as String, row["kind"] as String])
            }
        }
        return fresh
    }
}

struct ImproveProgress: Equatable {
    let id: Int64
    let total: Int
    let done: Int
    let pending: Int
    let route: String
    let cancelled: Bool
    var running: Bool { pending > 0 }
    /// The recaps this run writes (its extract members).
    var conversations: Int = 0
    /// A run over more than one conversation (Settings › Improve, a day, a selection) holds other writes until it ends.
    /// One conversation's wand write can run alongside another conversation's write.
    var blocksOtherWrites: Bool { running && conversations != 1 }
    /// SO-F part 3. When the run started, and when its last recap finished.
    var startedAt: Int64? = nil
    var lastDoneAt: Int64? = nil
    /// The conversation being improved now (sending, else next up), its title and start time.
    var currentTitle: String? = nil
    var currentStart: Int64? = nil
    /// Paid so far by this run's requests, and the estimate for all of them (nil: not known).
    var spentMicroUSD: Int64 = 0
    var estimateMicroUSD: Int64? = nil
    /// 0...1. The live route does not stream (`ClaudeAccounts.send` reads whole responses), so the
    /// bar steps once per finished recap.
    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    /// From the average time per recap so far; nil until one has finished or on the batch route.
    func remainingMs(now: Int64) -> Int64? {
        guard route != "batch", done > 0, total > done, let startedAt, let lastDoneAt, lastDoneAt > startedAt else { return nil }
        let average = (lastDoneAt - startedAt) / Int64(done)
        return max(0, average * Int64(total - done) - max(0, now - lastDoneAt))
    }
}

extension Improve {
    /// Counts recap generations, not split requests. The same plan supplies every UI count.
    static func progress(_ db: Database) throws -> ImproveProgress? {
        guard let run = try Row.fetchOne(db, sql: "SELECT * FROM improve_run ORDER BY id DESC LIMIT 1") else { return nil }
        let id: Int64 = run["id"]
        let members = try Row.fetchAll(db, sql: """
            SELECT m.kind,
              (EXISTS(SELECT 1 FROM job j WHERE j.generation=m.generation AND j.part<=j.parts) AND NOT EXISTS(SELECT 1 FROM job j WHERE j.generation=m.generation AND j.part<=j.parts AND j.state!='done')) AS done,
              (NOT EXISTS(SELECT 1 FROM job j WHERE j.generation=m.generation AND j.part<=j.parts AND j.state='failed')
               AND EXISTS(SELECT 1 FROM job j WHERE j.generation=m.generation AND j.part<=j.parts AND j.state IN ('queued','held','sending','batched','received'))) AS pending
            FROM improve_member m WHERE m.run_id=?
            """, arguments: [id])
        let recaps = members.filter { ($0["kind"] as String) == "extract" }
        let displayed = recaps.isEmpty ? members : recaps
        var progress = ImproveProgress(id: id, total: displayed.count, done: displayed.filter { $0["done"] as Bool }.count,
                                       pending: members.filter { $0["pending"] as Bool }.count, route: run["route"], cancelled: (run["cancelled_at"] as Int64?) != nil)
        progress.conversations = recaps.count
        let started: Int64 = run["created_at"]
        progress.startedAt = started
        let kind = recaps.isEmpty ? "%" : "extract"
        progress.lastDoneAt = try Int64.fetchOne(db, sql: """
            SELECT MAX(j.updated_at) FROM improve_member m JOIN job j ON j.generation=m.generation
            WHERE m.run_id=? AND m.kind LIKE ? AND j.state='done' AND j.part<=j.parts
            """, arguments: [id, kind])
        if let current = try Row.fetchOne(db, sql: """
            SELECT j.kind,j.target,c.start_time,s.body FROM improve_member m JOIN job j ON j.generation=m.generation
              LEFT JOIN conversation c ON j.kind='extract' AND c.id=CAST(j.target AS INTEGER)
              LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=j.target
            WHERE m.run_id=? AND j.desired=1 AND j.part<=j.parts AND j.state IN ('sending','batched','received','queued','held')
              AND NOT EXISTS(SELECT 1 FROM job failed WHERE failed.generation=j.generation AND failed.part<=failed.parts AND failed.state='failed')
            ORDER BY CASE j.state WHEN 'sending' THEN 0 WHEN 'received' THEN 1 ELSE 2 END, COALESCE(c.start_time,0) DESC, j.id LIMIT 1
            """, arguments: [id]) {
            if (current["kind"] as String) == "extract" {
                let title = (current["body"] as String?).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["title"] as? String
                progress.currentTitle = title?.isEmpty == false ? title : "Conversation"
                progress.currentStart = current["start_time"]
            } else {
                progress.currentTitle = (current["kind"] as String) == "week" ? "Week summary" : "Day summary"
            }
        }
        progress.spentMicroUSD = try Int64.fetchOne(db, sql: """
            SELECT COALESCE(SUM(a.cost_microusd),0) FROM job_attempt a JOIN job j ON j.id=a.job_id
            WHERE j.generation IN (SELECT generation FROM improve_member WHERE run_id=?) AND a.started_at>=?
            """, arguments: [id, started]) ?? 0
        if !recaps.isEmpty, let job = try Row.fetchOne(db, sql: """
            SELECT j.provider,j.model FROM improve_member m JOIN job j ON j.generation=m.generation WHERE m.run_id=? AND m.kind='extract' LIMIT 1
            """, arguments: [id]) {
            progress.estimateMicroUSD = try SpendEstimate.perJob(db, provider: job["provider"], model: job["model"], batch: progress.route == "batch", price: { _ in nil })
                .map { $0 * Int64(recaps.count) }
        }
        return progress
    }
    static func isCancelled(_ db: Database, generation: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM improve_member m JOIN improve_run r ON r.id=m.run_id
              WHERE m.generation=? AND r.cancelled_at IS NOT NULL)
            """, arguments: [generation]) ?? false
    }
    /// Keeps applied and received output. In-flight successes can still finish; retries stop.
    /// The caller uses the returned submissions with BatchWorker.cancel (which collects results).
    static func cancel(_ db: Database, run: Int64, now: Int64) throws -> [Int64] {
        try db.execute(sql: "UPDATE improve_run SET cancelled_at=COALESCE(cancelled_at,?) WHERE id=?", arguments: [now, run])
        let generations = try String.fetchAll(db, sql: "SELECT generation FROM improve_member WHERE run_id=?", arguments: [run])
        for generation in generations {
            try ExtractionJobs.supersedeUnsent(db, where: "generation=?", arguments: [generation], now: now)
        }
        return try Int64.fetchAll(db, sql: """
            SELECT DISTINCT bm.submission_id FROM batch_member bm JOIN job j ON j.id=bm.job_id
              JOIN improve_member m ON m.generation=j.generation JOIN batch_submission s ON s.id=bm.submission_id
            WHERE m.run_id=? AND s.state IN ('creating','open','cancelling')
            """, arguments: [run])
    }
    /// Cancel a Redo, Improve or wand rewrite for a single conversation and keep the existing recap unchanged.
    /// Unlike `cancel`, which keeps in-flight successes of a library run, nothing from this rewrite may apply.
    /// All of the card's unfinished generations stop being desired (as in Restore), unsent parts are superseded,
    /// and a reply still in flight or already received is drained as obsolete. Only for a card that already has
    /// a recap; a first recap is not a rewrite. Returns whether it stopped a rewrite.
    @discardableResult
    static func cancelRewrite(_ db: Database, conversation: Int64, now: Int64) throws -> Bool {
        let key = String(conversation)
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [key]) == true,
              try Bool.fetchOne(db, sql: "SELECT " + ProcessingStore.rewritingSQL("?", in: db), arguments: [conversation]) == true else { return false }
        try db.execute(sql: "UPDATE job SET desired=0 WHERE kind='extract' AND target=? AND state!='done'", arguments: [key])
        try ExtractionJobs.supersedeUnsent(db, where: "kind='extract' AND target=?", arguments: [key], now: now)
        return true
    }
    struct Reasons: Equatable {
        var olderModel = 0
        var newerTranscript = 0
        var failed = 0
        var missing = 0
        /// The row's subtitle: one reason in words, or the counts of each when they differ.
        var line: String {
            let parts: [(Int, String, String)] = [
                (olderModel, "Made with an older model", "older model"),
                (newerTranscript, "Transcript or speakers changed since", "transcript changed"),
                (failed + missing, "Failed or missing", "failed or missing")]
            let present = parts.filter { $0.0 > 0 }
            if present.count == 1 { return present[0].1 }
            return present.map { "\($0.0) \($0.2)" }.joined(separator: " · ")
        }
    }
    static func reasons(_ db: Database, plan: ImprovePlan) throws -> Reasons {
        var result = Reasons()
        for id in plan.conversations {
            switch try reason(db, conversation: id, settings: plan.settings) {
            case .olderModel?: result.olderModel += 1
            case .newerTranscript?: result.newerTranscript += 1
            case .failed?: result.failed += 1
            case .missing?: result.missing += 1
            case nil: break
            }
        }
        return result
    }
}

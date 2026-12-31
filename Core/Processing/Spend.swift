import Foundation
import GRDB

/// Flow 10: month-to-date spend from the attempt ledgers (`job_attempt` and Ask's `ask_attempt`,
/// R42), for attempts started in the local calendar month. Every amount is micro-USD.
struct MonthSpend: Equatable {
    var xaiMicroUSD: Int64 = 0
    var openRouterMicroUSD: Int64 = 0
    var claudeMicroUSD: Int64 = 0
    /// GPT1: recaps, summaries and templates paid to OpenAI.
    var openAIMicroUSD: Int64 = 0
    /// GEM1: paid to Google for Gemini.
    var googleMicroUSD: Int64 = 0
    var otherMicroUSD: Int64 = 0
    var claudeAccounts: [String: Int64] = [:]
    var openAIAccounts: [String: Int64] = [:]
    /// Ask's own line (R42), with its call count.
    var askMicroUSD: Int64 = 0
    var askCalls = 0
    var keyTestMicroUSD: Int64 = 0
    var keyTestCalls = 0
    /// Processing attempts started this month that reached a provider: one that provably sent
    /// nothing (`ProcessingQueue.closedUnsent`, a known zero with no tokens) is not a request.
    var calls = 0
    /// Attempts (processing and Ask, ended or not) whose cost is unknown: `cost_microusd IS NULL`
    /// or `cost_source = 'unknown'`, whatever the outcome (Codex 8); duplicate batch lines the same
    /// way, plus one for each duplicate batch not yet settled (P9 fix 2). A late batch line that fills
    /// the cost takes the attempt out; an attempt that provably sent nothing has a known zero cost.
    var unknownCost = 0
    /// About what those unreported calls cost: each kind's count times that kind's average known
    /// paid call this month (`KindSpend.unreported`). Shown as an estimate, never added to the total.
    var unreportedMicroUSD: Int64 = 0
    /// How many of `unknownCost` that estimate covers: a kind with no known paid call this month, and
    /// an unsettled duplicate batch, have no average and are counted but not estimated.
    var unreportedEstimated = 0
    /// Queued and held extraction jobs, and their estimate (decision 11); nil shows the count only.
    var queued = 0
    var estimateMicroUSD: Int64?
    /// What the threshold compares against: processing plus Ask (R42).
    var totalMicroUSD: Int64 { xaiMicroUSD + openRouterMicroUSD + claudeMicroUSD + openAIMicroUSD + googleMicroUSD + askMicroUSD + keyTestMicroUSD + otherMicroUSD }
}

struct KindSpend: Equatable, Identifiable {
    let id: String
    let today: Int64
    let month: Int64
    let unknown: Int
    var todayCalls: Int = 0
    var monthCalls: Int = 0
    var voiceEditCalls: Int = 0
    var retryCalls: Int = 0
    /// The average known, non-zero cost of this kind's calls this month.
    var average: Int64 = 0
    /// About what this month's calls with no reported cost cost (zero when no call of the kind has a known cost).
    var unreported: Int64 { Int64(unknown) * average }
    var todayDetail: String {
        var parts = ["\(todayCalls) \(todayCalls == 1 ? "call" : "calls")"]
        if voiceEditCalls > 0 { parts.append("\(voiceEditCalls) after voice edits") }
        if retryCalls > 0 { parts.append("retries: \(retryCalls)") }
        if unknown > 0 { parts.append("\(unknown) not reported this month") }
        return parts.joined(separator: " · ")
    }
}

enum SpendLedger {
    static func byKind(_ db: Database, now: Int64, timeZone: TimeZone) throws -> [KindSpend] {
        let month = monthBounds(now: now, timeZone: timeZone)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let day = calendar.dateInterval(of: .day, for: Date(timeIntervalSince1970: Double(now) / 1000))!
        let today = Int64(day.start.timeIntervalSince1970 * 1000), tomorrow = Int64(day.end.timeIntervalSince1970 * 1000)
        let rows = try Row.fetchAll(db, sql: """
            WITH charges(kind,started_at,cost_microusd,cost_source,voice_edit,retry) AS (
              SELECT CASE WHEN j.kind='extract' THEN 'Extraction' ELSE 'Summaries' END,a.started_at,a.cost_microusd,a.cost_source,EXISTS(SELECT 1 FROM setting v WHERE v.key='cost1.voice_edit.' || j.generation),EXISTS(SELECT 1 FROM job_attempt earlier WHERE earlier.job_id=a.job_id AND earlier.id<a.id)
                FROM job_attempt a JOIN job j ON j.id=a.job_id
              UNION ALL SELECT 'Summaries',started_at,cost_microusd,cost_source,0,EXISTS(SELECT 1 FROM setting WHERE key='cost1.topic.retry.' || topic_summary_attempt.id) FROM topic_summary_attempt
              UNION ALL SELECT 'Summaries',started_at,cost_microusd,cost_source,0,0 FROM template_result_attempt
              UNION ALL SELECT 'Ask',started_at,cost_microusd,cost_source,0,0 FROM ask_attempt
              UNION ALL SELECT 'Transcription',started_at,cost_microusd,cost_source,0,EXISTS(SELECT 1 FROM setting WHERE key='cost1.transcription.retry.' || transcription_attempt.id) FROM transcription_attempt
              UNION ALL SELECT CASE WHEN j.kind='extract' THEN 'Extraction' ELSE 'Summaries' END,l.started_at,l.cost_microusd,l.cost_source,0,1
                FROM batch_duplicate_line l JOIN batch_duplicate d ON d.batch_id=l.batch_id
                JOIN batch_member m ON m.submission_id=d.submission_id AND m.job_id=(SELECT MIN(job_id) FROM batch_member WHERE submission_id=d.submission_id)
                JOIN job j ON j.id=m.job_id)
            SELECT kind,COALESCE(SUM(CASE WHEN started_at>=? AND started_at<? THEN cost_microusd ELSE 0 END),0) AS today,
              COALESCE(SUM(cost_microusd),0) AS month,
              SUM(CASE WHEN cost_microusd IS NULL OR cost_source='unknown' THEN 1 ELSE 0 END) AS unknown,
              CAST(COALESCE(AVG(CASE WHEN cost_microusd>0 AND COALESCE(cost_source,'')!='unknown' THEN cost_microusd END),0) AS INTEGER) AS average,
              SUM(CASE WHEN started_at>=? AND started_at<? THEN 1 ELSE 0 END) AS today_calls, COUNT(*) AS month_calls,
              SUM(CASE WHEN started_at>=? AND started_at<? THEN voice_edit ELSE 0 END) AS voice_calls,
              SUM(CASE WHEN started_at>=? AND started_at<? THEN retry ELSE 0 END) AS retry_calls
              FROM charges WHERE started_at>=? AND started_at<? GROUP BY kind
            """, arguments: [today, tomorrow, today, tomorrow, today, tomorrow, today, tomorrow, month.start, month.end])
        return ["Extraction", "Summaries", "Ask", "Transcription"].map { kind in
            let row = rows.first { ($0["kind"] as String) == kind }
            return KindSpend(id: kind, today: row?["today"] ?? 0, month: row?["month"] ?? 0, unknown: row?["unknown"] ?? 0, todayCalls: row?["today_calls"] ?? 0, monthCalls: row?["month_calls"] ?? 0, voiceEditCalls: row?["voice_calls"] ?? 0, retryCalls: row?["retry_calls"] ?? 0, average: row?["average"] ?? 0)
        }
    }

    /// `[month start, next month start)` in `timeZone`, in wall-clock ms.
    static func monthBounds(now: Int64, timeZone: TimeZone) -> (start: Int64, end: Int64) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = Date(timeIntervalSince1970: Double(now) / 1000)
        let interval = calendar.dateInterval(of: .month, for: date)!
        return (Int64((interval.start.timeIntervalSince1970 * 1000).rounded()), Int64((interval.end.timeIntervalSince1970 * 1000).rounded()))
    }

    /// The queued estimate prices xAI batch-route jobs at the batch price only while the route is
    /// usable (`batchUsable`); otherwise they go live, and are priced live (Claude C5, C13).
    static func month(_ db: Database, now: Int64, timeZone: TimeZone, batchUsable: Bool,
                      price: (String) -> ProviderPriceSnapshot? = { _ in nil }) throws -> MonthSpend {
        let (start, end) = monthBounds(now: now, timeZone: timeZone)
        var spend = MonthSpend()
        for row in try Row.fetchAll(db, sql: """
            SELECT COALESCE(a.paid_provider,j.provider) AS provider, COALESCE(SUM(a.cost_microusd),0) AS total,
              SUM(CASE WHEN a.cost_microusd=0 AND a.input_tokens IS NULL THEN 0 ELSE 1 END) AS calls,
              SUM(CASE WHEN a.cost_microusd IS NULL OR a.cost_source='unknown' THEN 1 ELSE 0 END) AS unknown
            FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE a.started_at>=? AND a.started_at<? GROUP BY COALESCE(a.paid_provider,j.provider)
            """, arguments: [start, end]) {
            let provider: String = row["provider"]
            if provider == ProcessingProvider.xai.rawValue { spend.xaiMicroUSD += row["total"] }
            else if provider == ProcessingProvider.openrouter.rawValue { spend.openRouterMicroUSD += row["total"] }
            else if provider == "anthropic" { spend.claudeMicroUSD += row["total"] }
            else if provider == "openai" { spend.openAIMicroUSD += row["total"] }
            else if provider == "google" { spend.googleMicroUSD += row["total"] }
            else { spend.otherMicroUSD += row["total"] }
            spend.calls += row["calls"]
            spend.unknownCost += row["unknown"]
        }
        // P9 fix 2 (Codex 4): a duplicate batch's lines are xAI charges too, each recorded once; a
        // duplicate not yet settled is a charge not yet known.
        for duplicates in try Row.fetchAll(db, sql: """
            SELECT j.provider, COALESCE(SUM(l.cost_microusd),0) AS total, COUNT(*) AS calls,
              COALESCE(SUM(CASE WHEN l.cost_microusd IS NULL OR l.cost_source='unknown' THEN 1 ELSE 0 END),0) AS unknown
            FROM batch_duplicate_line l JOIN batch_duplicate d ON d.batch_id=l.batch_id
              JOIN batch_submission s ON s.id=d.submission_id
              JOIN job j ON j.id=(SELECT MIN(bm.job_id) FROM batch_member bm WHERE bm.submission_id=s.id)
            WHERE l.started_at>=? AND l.started_at<? GROUP BY j.provider
            """, arguments: [start, end]) {
            if (duplicates["provider"] as String) == "openrouter" { spend.openRouterMicroUSD += duplicates["total"] }
            else if (duplicates["provider"] as String) == "anthropic" { spend.claudeMicroUSD += duplicates["total"] }
            else if (duplicates["provider"] as String) == "xai" { spend.xaiMicroUSD += duplicates["total"] }
            else { spend.otherMicroUSD += duplicates["total"] }
            spend.calls += duplicates["calls"]; spend.unknownCost += duplicates["unknown"]
        }
        spend.unknownCost += try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM batch_duplicate WHERE settled_at IS NULL AND found_at>=? AND found_at<?",
                                              arguments: [start, end]) ?? 0
        if let ask = try Row.fetchOne(db, sql: """
            SELECT COALESCE(SUM(CASE WHEN purpose IN ('ask','related','profile') THEN cost_microusd ELSE 0 END),0) AS total,
              COALESCE(SUM(CASE WHEN purpose IN ('ask','related','profile') THEN 1 ELSE 0 END),0) AS calls,
              COALESCE(SUM(CASE WHEN purpose='key_test' THEN cost_microusd ELSE 0 END),0) AS key_cost,
              COALESCE(SUM(CASE WHEN purpose='key_test' THEN 1 ELSE 0 END),0) AS key_calls,
              COALESCE(SUM(CASE WHEN cost_microusd IS NULL OR cost_source='unknown' THEN 1 ELSE 0 END),0) AS unknown
            FROM ask_attempt WHERE started_at>=? AND started_at<?
            """, arguments: [start, end]) {
            spend.askMicroUSD = ask["total"]; spend.askCalls = ask["calls"]; spend.keyTestMicroUSD = ask["key_cost"]; spend.keyTestCalls = ask["key_calls"]; spend.unknownCost += ask["unknown"]
        }
        for topics in try Row.fetchAll(db, sql: "SELECT COALESCE(paid_provider,provider) AS provider,COALESCE(SUM(cost_microusd),0) AS total,COUNT(*) AS calls,COALESCE(SUM(CASE WHEN cost_microusd IS NULL OR cost_source='unknown' THEN 1 ELSE 0 END),0) AS unknown FROM (SELECT paid_provider,provider,cost_microusd,cost_source,started_at FROM topic_summary_attempt UNION ALL SELECT paid_provider,provider,cost_microusd,cost_source,started_at FROM template_result_attempt) WHERE started_at>=? AND started_at<? GROUP BY COALESCE(paid_provider,provider)", arguments: [start, end]) {
            switch topics["provider"] as String {
            case "anthropic": spend.claudeMicroUSD += topics["total"]
            case "openai": spend.openAIMicroUSD += topics["total"]
            case "google": spend.googleMicroUSD += topics["total"]
            case "xai": spend.xaiMicroUSD += topics["total"]
            case "openrouter": spend.openRouterMicroUSD += topics["total"]
            default: spend.otherMicroUSD += topics["total"]
            }
            spend.calls += topics["calls"]; spend.unknownCost += topics["unknown"]
        }
        if let audio = try Row.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) AS total,COUNT(*) AS calls,COALESCE(SUM(CASE WHEN cost_microusd IS NULL OR cost_source='unknown' THEN 1 ELSE 0 END),0) AS unknown FROM transcription_attempt WHERE started_at>=? AND started_at<?", arguments: [start, end]) {
            spend.openRouterMicroUSD += audio["total"]; spend.calls += audio["calls"]; spend.unknownCost += audio["unknown"]
        }
        let kinds = try byKind(db, now: now, timeZone: timeZone)
        spend.unreportedMicroUSD = kinds.reduce(0) { $0 + $1.unreported }
        spend.unreportedEstimated = kinds.reduce(0) { $0 + ($1.average > 0 ? $1.unknown : 0) }
        spend.claudeAccounts = try ClaudeLedger.accounts(db, start: start, end: end)
        spend.openAIAccounts = try ClaudeLedger.accounts(db, start: start, end: end, provider: "openai")
        // The queued estimate, per provider, model and route; any group with no estimate shows the count only.
        var estimate: Int64? = 0
        for group in try Row.fetchAll(db, sql: """
            SELECT provider, model, route, COUNT(*) AS n FROM job
            WHERE kind='extract' AND desired=1 AND state IN ('queued','held') AND part<=parts GROUP BY provider, model, route
            """) {
            let count: Int = group["n"]
            spend.queued += count
            let provider: String = group["provider"], route: String = group["route"]
            if let each = try SpendEstimate.perJob(db, provider: provider, model: group["model"],
                                                   batch: batchUsable && route == "batch", price: price),
               let sum = estimate { estimate = sum + each * Int64(count) } else { estimate = nil }
        }
        spend.estimateMicroUSD = spend.queued == 0 ? nil : estimate
        return spend
    }

    /// Processing (duplicate batches' lines included) plus Ask, this month.
    static func total(_ db: Database, now: Int64, timeZone: TimeZone) throws -> Int64 {
        let (start, end) = monthBounds(now: now, timeZone: timeZone)
        let jobs = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) FROM job_attempt WHERE started_at>=? AND started_at<?", arguments: [start, end]) ?? 0
        let ask = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) FROM ask_attempt WHERE started_at>=? AND started_at<?", arguments: [start, end]) ?? 0
        let duplicates = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) FROM batch_duplicate_line WHERE started_at>=? AND started_at<?", arguments: [start, end]) ?? 0
        let topics = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) FROM topic_summary_attempt WHERE started_at>=? AND started_at<?", arguments: [start, end]) ?? 0
        let templates = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) FROM template_result_attempt WHERE started_at>=? AND started_at<?", arguments: [start, end]) ?? 0
        let audio = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_microusd),0) FROM transcription_attempt WHERE started_at>=? AND started_at<?", arguments: [start, end]) ?? 0
        return jobs + ask + duplicates + topics + templates + audio
    }
    /// "Over" means the month's total plus Ask's, plus what a batch being prepared has reserved,
    /// is above the threshold. A nil reservation means something in flight cannot be estimated
    /// (`SpendHolds.inFlight`): over, failing closed (P9 fix 3, Muse New A).
    /// With No Limit nothing is ever over, whatever is in flight (SO-F).
    static func over(_ db: Database, now: Int64, timeZone: TimeZone, threshold: Int64, reserved: Int64? = 0) throws -> Bool {
        guard threshold != SpendThreshold.noLimit else { return false }
        guard let reserved else { return true }
        return try total(db, now: now, timeZone: timeZone) + reserved > threshold
    }
}

/// Decision 11: the average input, cached and output tokens of the last 50 `ok` extraction
/// attempts of the same provider and model, priced through `ProviderCostParser` on xAI (the
/// batch price on the batch route) and from the stored price snapshot on OpenRouter. No past
/// attempt, or no price: nil, and the caller shows the count only.
enum SpendEstimate {
    static let sample = 50

    static func perJob(_ db: Database, provider: String, model: String, batch: Bool,
                       price: (String) -> ProviderPriceSnapshot?) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS n, AVG(input_tokens) AS input, AVG(COALESCE(cached_tokens,0)) AS cached, AVG(COALESCE(cache_write_tokens,0)) AS writes, AVG(output_tokens) AS output FROM
              (SELECT a.input_tokens, a.cached_tokens, a.cache_write_tokens, a.output_tokens FROM job_attempt a JOIN job j ON j.id=a.job_id
               WHERE j.kind='extract' AND COALESCE(a.paid_provider,j.provider)=? AND COALESCE(a.paid_model,j.model)=? AND a.outcome='ok' AND a.input_tokens IS NOT NULL AND a.output_tokens IS NOT NULL
               ORDER BY a.id DESC LIMIT \(sample))
            """, arguments: [provider, model]), (row["n"] as Int) > 0,
              let input = row["input"] as Double?, let cached = row["cached"] as Double?, let output = row["output"] as Double? else {
            return provider == ProcessingProvider.ownModel.rawValue ? 0 : nil
        }
        let tokens = ProviderUsage(inputTokens: Int64(input.rounded()), cachedTokens: Int64(cached.rounded()), outputTokens: Int64(output.rounded()), reasoningTokens: nil, cacheWriteTokens: (row["writes"] as Double?).map { Int64($0.rounded()) })
        switch ProcessingProvider(rawValue: provider) {
        case .anthropic?: return ClaudeAPI.cost(model: model, usage: tokens, batch: batch).microUSD
        // OpenAI jobs never go to the batch route (ProcessingRuntime sends them live), so never price a discount.
        case .openai?: return OpenAIAPI.cost(model: model, usage: tokens, batch: false).microUSD
        case .google?: return GeminiAPI.cost(model: model, usage: tokens).microUSD
        case .ownModel?: return 0
        case .xai?:
            let cost = ProviderCostParser.cost(provider: .xai, usage: nil, model: model, tokens: tokens, batch: batch)
            return cost.source == .priceTable ? cost.microUSD : nil
        case .openrouter?:
            if batch {
                let cost = ProviderCostParser.cost(provider: .openrouter, usage: nil, model: model, tokens: tokens, batch: true)
                return cost.source == .priceTable ? cost.microUSD : nil
            }
            guard let snapshot = price(model), let prompt = snapshot.prompt.flatMap({ Decimal(string: $0) }),
                  let completion = snapshot.completion.flatMap({ Decimal(string: $0) }) else { return nil }
            let cachedPrice = snapshot.cached.flatMap { Decimal(string: $0) } ?? prompt
            let inTokens = tokens.inputTokens ?? 0, cachedTokens = min(tokens.cachedTokens ?? 0, inTokens)
            let usd = Decimal(inTokens - cachedTokens) * prompt + Decimal(cachedTokens) * cachedPrice + Decimal(tokens.outputTokens ?? 0) * completion
            return ProviderCostParser.roundedMicroUSD(usd * 1_000_000)
        case nil:
            return nil
        }
    }
}

/// The monthly limit, AccountSettings `processing.spendThresholdMicroUSD`. SO-F: No Limit is the default
/// for new installs and the first choice in the limit sheet.
/// It is stored as `-1` (older builds read anything not above zero as their $50 default). No total ever
/// exceeds `noLimit`, so nothing is held or asks for over-limit confirmation. An install with existing
/// data keeps the legacy $50 limit (`settle`, once at launch) unless it already has a saved choice.
struct SpendThreshold {
    static let key = "processing.spendThresholdMicroUSD"
    /// The limit every install had before No Limit, and the sheet's "Default" before SO-F.
    static let legacyMicroUSD: Int64 = 50_000_000
    static let noLimit = Int64.max
    static let noLimitStored: Int64 = -1
    let defaults: AccountSettings
    var microUSD: Int64 {
        guard let value = (defaults.object(forKey: Self.key) as? NSNumber)?.int64Value, value > 0 else { return Self.noLimit }
        return value
    }
    var isNoLimit: Bool { microUSD == Self.noLimit }
    /// A dollar limit above zero, or `noLimit`. Zero or less is refused.
    func set(_ microUSD: Int64) {
        if microUSD == Self.noLimit { defaults.set(NSNumber(value: Self.noLimitStored), forKey: Self.key) }
        else if microUSD > 0 { defaults.set(NSNumber(value: microUSD), forKey: Self.key) }
    }
    /// Once, before anything reads the limit on this build: an install with conversations or jobs
    /// from before No Limit existed was under the implicit $50, so it is written down and kept.
    /// A new install (nothing yet) stores No Limit. A stored choice is never changed.
    static func settle(defaults: AccountSettings, existingData: Bool) {
        guard defaults.object(forKey: key) == nil else { return }
        defaults.set(NSNumber(value: existingData ? legacyMicroUSD : noLimitStored), forKey: key)
    }
    static func settle(defaults: AccountSettings, database: RecapDatabase) {
        guard defaults.object(forKey: key) == nil else { return }
        let existing = (try? database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation) OR EXISTS(SELECT 1 FROM job)") ?? false
        }) ?? true
        settle(defaults: defaults, existingData: existing)
    }
}

/// Flow 9 and 10: the hold sweep. While over the threshold, every `transcript_replaced`
/// generation none of whose parts was ever attempted (each part 1..N `queued` with `attempts = 0`,
/// none released, and no part of it sending, batched, received or done) is held whole with
/// `held_spend`, whether or not its body was built (a local build sends nothing; Muse 5). A
/// generation with a part out is never held (invariants 2 and 4). When no longer over,
/// `held_spend` jobs return to `queued`. New conversations, Improve and rollups are never held.
enum SpendHolds {
    /// Every part 1..N of the generation is `queued` and was never attempted.
    static func untouched(_ db: Database, generation: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM job WHERE generation=? AND part<=parts)
              AND NOT EXISTS(SELECT 1 FROM job WHERE generation=? AND part<=parts AND NOT (state='queued' AND attempts=0))
              AND NOT EXISTS(SELECT 1 FROM job WHERE generation=? AND state IN ('sending','batched','received','done'))
            """, arguments: [generation, generation, generation]) ?? false
    }
    /// P9 fix 2 (Muse New 1): what batches still in flight are expected to cost. Every member of a
    /// submission that is `creating`, `open` or `cancelling` (other than `excluding`, the one being
    /// prepared) whose attempt has no recorded cost, at decision 11's per-model estimate at the
    /// batch price. Added to the month before any threshold check (a new file, a live send, the
    /// hold sweep), so a second submission cannot be prepared against a total that does not yet
    /// show the first.
    /// P9 fix 3 (Muse New A): a duplicate batch is a second paid run of the same members, so every
    /// unsettled duplicate reserves the estimate of each member line it has not yet charged
    /// (`batch_duplicate_line`), whatever its kept submission's state. And when any of these lines
    /// cannot be estimated (no `ok` history or no price-table price for its model, as right after a
    /// model switch), the result is nil: the gate fails closed and holds replacements, rather than
    /// reserving zero for work that is certainly running.
    /// R149: each unmatched create also reserves every sent member, even after the kept batch
    /// collects. Registering a duplicate subtracts one unmatched create in the same transaction,
    /// transferring its reservation to the duplicate above without counting it twice.
    static func inFlight(_ db: Database, excluding submission: Int64? = nil) throws -> Int64? {
        var total: Int64 = 0
        for group in try Row.fetchAll(db, sql: """
            WITH unmatched AS (
              SELECT id, COALESCE(creates,0) - (batch_id IS NOT NULL)
                - (SELECT COUNT(*) FROM batch_duplicate d WHERE d.submission_id=batch_submission.id) AS surplus
              FROM batch_submission WHERE \(BatchWorker.unreconciled)
            )
            SELECT provider, model, SUM(n) AS n FROM (
              SELECT j.provider, j.model, COUNT(*) AS n FROM batch_member bm
                JOIN batch_submission s ON s.id=bm.submission_id JOIN job j ON j.id=bm.job_id JOIN job_attempt a ON a.id=bm.attempt_id
              WHERE s.state IN ('creating','open','cancelling') AND s.id IS NOT ? AND a.cost_microusd IS NULL
              GROUP BY j.provider, j.model
              UNION ALL
              SELECT j.provider, j.model, COUNT(*) AS n FROM batch_duplicate d
                JOIN batch_member bm ON bm.submission_id=d.submission_id JOIN job j ON j.id=bm.job_id
              WHERE d.settled_at IS NULL
                AND NOT EXISTS(SELECT 1 FROM batch_duplicate_line l WHERE l.batch_id=d.batch_id AND l.custom_id=bm.custom_id)
              GROUP BY j.provider, j.model
              UNION ALL
              SELECT j.provider, j.model, SUM(u.surplus) AS n FROM unmatched u
                JOIN batch_member bm ON bm.submission_id=u.id JOIN job j ON j.id=bm.job_id
              WHERE bm.dropped_at IS NULL
              GROUP BY j.provider, j.model)
            GROUP BY provider, model ORDER BY provider, model
            """, arguments: [submission]) {
            guard let each = try SpendEstimate.perJob(db, provider: group["provider"], model: group["model"], batch: true, price: { _ in nil }) else {
                return nil
            }
            total += each * Int64(group["n"] as Int)
        }
        return total
    }

    /// The generation's `queued` parts become `held` with `held_spend`.
    static func hold(_ db: Database, generation: String, now stamp: Int64) throws {
        try db.execute(sql: "UPDATE job SET state='held', error='held_spend', updated_at=? WHERE generation=? AND state='queued'", arguments: [stamp, generation])
    }

    @discardableResult
    static func sweep(_ db: Database, over: Bool, now stamp: Int64) throws -> (held: Int, released: Int) {
        if over {
            try db.execute(sql: """
                UPDATE job SET state='held', error='held_spend', updated_at=? WHERE kind='extract' AND state='queued' AND desired=1 AND provider!='own_model' AND generation IN (
                  SELECT g.generation FROM job g WHERE g.kind='extract' AND g.reason='transcript_replaced' AND g.desired=1 AND g.part<=g.parts
                  GROUP BY g.generation
                  HAVING SUM(CASE WHEN g.state='queued' AND g.attempts=0 AND COALESCE(g.error,'')!='released' THEN 0 ELSE 1 END)=0)
                  AND NOT EXISTS(SELECT 1 FROM job s WHERE s.generation=job.generation AND s.state IN ('sending','batched','received','done'))
                """, arguments: [stamp])
            return (db.changesCount, 0)
        }
        try db.execute(sql: "UPDATE job SET state='queued', error=NULL, updated_at=? WHERE state='held' AND error='held_spend'", arguments: [stamp])
        return (0, db.changesCount)
    }

    /// The owner's "process anyway" for one conversation (no control is built, R136): its held
    /// generation returns to `queued` marked `released`, which no hold sweep or gate holds again.
    @discardableResult
    static func release(_ db: Database, target: String, now stamp: Int64) throws -> Int {
        try db.execute(sql: "UPDATE job SET state='queued', error='released', updated_at=? WHERE kind='extract' AND target=? AND state='held' AND error='held_spend'",
                       arguments: [stamp, target])
        return db.changesCount
    }

    /// Conversations whose replacement is held by the threshold.
    static func heldConversations(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT target) FROM job WHERE kind='extract' AND state='held' AND error='held_spend'") ?? 0
    }
    /// Flow 9: closed, non-merged conversations whose current run (`conversation.run_id`) was made
    /// by another provider or model. A conversation with no run is not counted (not extracted yet).
    static func notOnCurrentModel(_ db: Database, settings: ConversationBuilder.JobSettings) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.state='closed' AND (r.provider!=? OR r.model!=?)
            """, arguments: [settings.provider, settings.model]) ?? 0
    }
}

/// The read API for the Settings spend rows (scope item 6, R136). `rows` provides their display text.
struct SpendOverview: Equatable {
    static let pausedLine = "Batch paused: the provider refused a batch file."
    let month: MonthSpend
    let thresholdMicroUSD: Int64
    let over: Bool
    let heldConversations: Int
    let notOnCurrentModel: Int
    let route: BatchRouteState.State
    let batchPaused: Bool

    static func load(_ db: Database, now: Int64, timeZone: TimeZone, threshold: Int64, settings: ConversationBuilder.JobSettings,
                     route: BatchRouteState, price: (String) -> ProviderPriceSnapshot? = { _ in nil }) throws -> SpendOverview {
        let month = try SpendLedger.month(db, now: now, timeZone: timeZone, batchUsable: route.usable, price: price)
        return SpendOverview(month: month, thresholdMicroUSD: threshold, over: threshold != SpendThreshold.noLimit && month.totalMicroUSD > threshold,
                             heldConversations: try SpendHolds.heldConversations(db),
                             notOnCurrentModel: try SpendHolds.notOnCurrentModel(db, settings: settings),
                             route: route.state, batchPaused: route.paused)
    }

    static func dollars(_ microUSD: Int64) -> String {
        let cents = (microUSD + 5_000) / 10_000
        return String(format: "$%lld.%02lld", cents / 100, cents % 100)
    }
    private static func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

    /// Plain text rows in the existing Settings style: (title, value).
    var rows: [(title: String, value: String)] {
        var rows: [(String, String)] = [
            ("This month", Self.dollars(month.totalMicroUSD)),
            ("xAI", Self.dollars(month.xaiMicroUSD)),
            ("OpenRouter", Self.dollars(month.openRouterMicroUSD)),
            ("Ask", "\(Self.dollars(month.askMicroUSD)) · \(Self.count(month.askCalls, "call", "calls"))"),
            ("Calls", "\(month.calls)"),
            ("Cost unknown", Self.count(month.unknownCost, "call", "calls")),
            ("Queued", month.estimateMicroUSD.map { "\(Self.count(month.queued, "job", "jobs")) · about \(Self.dollars($0))" } ?? Self.count(month.queued, "job", "jobs")),
            ("Monthly limit", thresholdMicroUSD == SpendThreshold.noLimit ? "No limit" : Self.dollars(thresholdMicroUSD)),
            ("Held transcript updates", Self.count(heldConversations, "conversation", "conversations")),
            ("Not on the current model", Self.count(notOnCurrentModel, "conversation", "conversations")),
            ("Batch", route == .verified ? "On" : route == .off ? "Off" : "Not checked yet"),
        ]
        if batchPaused { rows.append(("", Self.pausedLine)) }
        return rows
    }
    static func == (a: SpendOverview, b: SpendOverview) -> Bool {
        a.month == b.month && a.thresholdMicroUSD == b.thresholdMicroUSD && a.over == b.over && a.heldConversations == b.heldConversations
            && a.notOnCurrentModel == b.notOnCurrentModel && a.route == b.route && a.batchPaused == b.batchPaused
    }
}

extension SpendHolds {
    struct Held: Identifiable, Equatable {
        let id: String
        let title: String
        let day: String
    }
    static func heldList(_ db: Database) throws -> [Held] {
        try Row.fetchAll(db, sql: """
            SELECT DISTINCT j.target,c.day,s.body FROM job j JOIN conversation c ON CAST(c.id AS TEXT)=j.target
              LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=j.target
            WHERE j.kind='extract' AND j.state='held' AND j.error='held_spend' ORDER BY c.day DESC,c.start_time DESC
            """).map { row in
                let title = (row["body"] as String?).flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONDecoder().decode(ProviderJSON.self, from: $0) }?["title"]?.string
                return Held(id: row["target"], title: title?.isEmpty == false ? title! : "Conversation", day: row["day"])
            }
    }
}

extension SpendOverview {
    struct HoldStatus: Equatable {
        let holding: Bool
        let noEstimate: Bool
        let reconciling: Bool
    }
    static func holdStatus(_ db: Database, now: Int64, timeZone: TimeZone, threshold: Int64) throws -> HoldStatus {
        let reserved = try SpendHolds.inFlight(db)
        return HoldStatus(holding: try SpendLedger.over(db, now: now, timeZone: timeZone, threshold: threshold, reserved: reserved),
                          noEstimate: reserved == nil,
                          reconciling: try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM batch_submission WHERE \(BatchWorker.unreconciled))") ?? false)
    }
    /// R152: zero-cost requests still count as use, but unused providers stay hidden.
    static func usedProviders(_ db: Database, now: Int64, timeZone: TimeZone) throws -> Set<String> {
        let bounds = SpendLedger.monthBounds(now: now, timeZone: timeZone)
        return Set(try String.fetchAll(db, sql: """
            SELECT DISTINCT COALESCE(a.paid_provider,j.provider) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE a.started_at>=? AND a.started_at<?
            UNION SELECT DISTINCT j.provider FROM batch_duplicate_line l JOIN batch_duplicate d ON d.batch_id=l.batch_id
              JOIN batch_member m ON m.submission_id=d.submission_id JOIN job j ON j.id=m.job_id WHERE l.started_at>=? AND l.started_at<?
            UNION SELECT DISTINCT COALESCE(paid_provider,provider) FROM topic_summary_attempt WHERE started_at>=? AND started_at<?
            UNION SELECT DISTINCT COALESCE(paid_provider,provider) FROM template_result_attempt WHERE started_at>=? AND started_at<?
            UNION SELECT 'openrouter' FROM transcription_attempt WHERE started_at>=? AND started_at<?
            """, arguments: [bounds.start, bounds.end, bounds.start, bounds.end, bounds.start, bounds.end, bounds.start, bounds.end, bounds.start, bounds.end]))
    }
}

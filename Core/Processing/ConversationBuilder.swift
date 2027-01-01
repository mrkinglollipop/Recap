import Foundation
import CryptoKit
import GRDB
import os

/// Flow 1 (processing.md): conversations as a function of the current transcript chunks.
///
/// R173 (CS2) replaces R34's hard 120 s split for pendant audio: under 120 s of awake silence never
/// splits, 120 s to 10 min is a soft boundary the processing model decides, over 10 min or a place
/// change splits (`ConversationRules`). CS1 layers recorded splits/joins and audio signals on top. For the same chunks, any arrival order gives the same chunk sets (R50). A drain
/// reads transcription's `transcript_change` outbox (R2), recomputes the neighbourhood of each
/// change from the chunks as they now stand, applies the result to the `conversation` rows with
/// the identity rules, closes conversations against `coverage()` (R3), queues extraction jobs
/// and deletes the outbox rows it handled, all in one transaction.
final class ConversationBuilder {
    /// R34's number, now R173's soft floor: under this much awake silence a pause never splits.
    static let gap: Int64 = ConversationRules.softGap
    /// How far a recomputation reaches around a change: the longest pause a join can bridge
    /// without an owner's combine (R173's 10 min).
    static let reach: Int64 = ConversationRules.hardGap
    static let publishedTailAnchor = "published_tail_anchor_ms"
    static let publishedTailNeedsRegroup = "published_tail_needs_regroup"
    static let publishedTailSeen = "published_tail_seen_ms"
    static let publishedTailHintSQL = "update_hint LIKE '%\"\(publishedTailAnchor)\"%'"
    static let pendantBacklogMaximum: Int64 = 2 * 60 * 60 * 1_000
    /// A pendant tail (`pendant_backlog.tail_from`, the time of the last ring INFO whose audio the phone has persisted)
    /// older than this is ignored, the same bound as the backlog hold. While custody streams it moves on every read and
    /// 10 s poll; it stands still only while audio really is unread (a failing read, the app suspended), and a
    /// disconnect clears it (an unrequested drop holds instead).
    static let pendantTailMaximum: Int64 = pendantBacklogMaximum
    /// Battery Saver rests can last much of a day, but a missing pendant must not hold the conversation indefinitely.
    static let pendantRestMaximum: Int64 = 8 * 60 * 60 * 1_000

    /// One current transcript chunk, with times already converted to milliseconds (R10).
    struct Chunk: Equatable {
        let id: Int64
        let segmentID: Int64
        let segmentUID: String
        let start: Int64
        let end: Int64
    }

    /// What decides an extraction job's key (flow 5). P3 and P6 own the settings screen;
    /// the builder only reads them when it queues a job.
    struct JobSettings: Equatable {
        var provider: String
        var model: String
        var effort: String
        var promptVersion: Int = ExtractionContract.promptVersion
        var schemaVersion: Int = ExtractionContract.schemaVersion
        /// First recap: the model that writes a conversation's first recap, when it is not this one.
        /// `provider`, `model` and `effort` above are the improve model (AI › Improve With).
        /// nil: this one writes first recaps too.
        var firstRecap: Model? = nil
        /// AI › Other Uses › Day & Week Summaries, when it is not the improve model.
        /// nil: day and week summaries use the improve model.
        var rollup: Model? = nil

        /// One model choice without its contract versions.
        struct Model: Equatable {
            var provider: String
            var model: String
            var effort: String
        }

        /// Extraction reasons whose model the owner picked: Improve and Redo (the improve model), the
        /// wand (any model) and an Ask redo. Every other extraction reason is a first recap or an owner
        /// rewrite of the same recap (update hint, Combine, Separate), which use the first-recap model.
        static let pickedModelReasons: Set<String> = ["improve", "ask"]

        /// R175 + GPT1: Claude, or OpenAI when a ChatGPT model is chosen in AI › Model. A saved
        /// `processing.provider` from the old picker is ignored; OpenRouter is reached only as the
        /// opted-in Claude backup inside `ClaudeAccounts.send`.
        static func current(defaults: AccountSettings = .standard) -> JobSettings {
            let model = AIPreferences.model(defaults)
            var settings = JobSettings(provider: (AIModels.vendor(of: model) ?? .anthropic).rawValue, model: model,
                                       effort: AIPreferences.effort(defaults, ask: false).rawValue)
            let first = Model(provider: AIPreferences.firstRecapVendor(defaults).rawValue, model: AIPreferences.firstRecapModel(defaults),
                              effort: AIPreferences.firstRecapEffort(defaults).rawValue)
            if first != Model(provider: settings.provider, model: settings.model, effort: settings.effort) { settings.firstRecap = first }
            let rollupModel = AIPreferences.model(for: .summaries, defaults)
            let rollup = Model(provider: (AIModels.vendor(of: rollupModel) ?? .anthropic).rawValue, model: rollupModel,
                               effort: AIPreferences.effort(for: .summaries, defaults).rawValue)
            if rollup != Model(provider: settings.provider, model: settings.model, effort: settings.effort) { settings.rollup = rollup }
            if let choice = OwnModelSelection(defaults: defaults).id {
                settings.rollup = nil
                settings.provider = ProcessingProvider.ownModel.rawValue
                settings.model = OwnModelSelection.modelID(choice)
                settings.effort = ProcessingEffort.none.rawValue
                settings.firstRecap = nil
            }
            return settings
        }

        /// One of AI › Other Uses: its model, that model's vendor, and its effort
        /// (`AIPreferences.effort(for:)`). No contract versions apply.
        static func forUse(_ use: AIPreferences.Use, defaults: AccountSettings = .standard, includeOwnModel: Bool = true) -> JobSettings {
            if includeOwnModel, use == .summaries || use == .topics || use == .ideas,
               let id = OwnModelSelection(defaults: defaults).id {
                return JobSettings(provider: ProcessingProvider.ownModel.rawValue, model: OwnModelSelection.modelID(id),
                                   effort: ProcessingEffort.none.rawValue)
            }
            let model = AIPreferences.model(for: use, defaults)
            return JobSettings(provider: (AIModels.vendor(of: model) ?? .anthropic).rawValue, model: model,
                               effort: AIPreferences.effort(for: use, defaults).rawValue)
        }

        /// The first-recap model's own settings (this one when it is the same).
        var firstRecapSettings: JobSettings {
            guard let firstRecap else { return self }
            return JobSettings(provider: firstRecap.provider, model: firstRecap.model, effort: firstRecap.effort,
                               promptVersion: promptVersion, schemaVersion: schemaVersion)
        }

        /// The wand: the selected model from either vendor, at the improve effort
        /// (or `medium` when that vendor has no such level). Never a first recap.
        func picking(_ model: String) -> JobSettings {
            if provider == ProcessingProvider.ownModel.rawValue, self.model == model { return withoutFirstRecap }
            let vendor = AIModels.vendor(of: model) ?? .anthropic
            // LIVE1: an effort the model does not take goes to its nearest lower level (Extra High is High on Gemini).
            let wanted = ProcessingEffort(rawValue: effort).map { AIModels.effort($0, for: model) } ?? .medium
            return JobSettings(provider: vendor.rawValue, model: model, effort: wanted.rawValue,
                               promptVersion: promptVersion, schemaVersion: schemaVersion)
        }

        /// The settings an extraction of `reason` is made under: the first-recap model unless the
        /// owner picked the model (`pickedModelReasons`). Rollups derive from the improve model
        /// (`forKind`).
        func forJob(kind: String, reason: String) -> JobSettings {
            guard kind == "extract" else { return forKind(kind) }
            return Self.pickedModelReasons.contains(reason) ? withoutFirstRecap : firstRecapSettings
        }
        private var withoutFirstRecap: JobSettings { var copy = self; copy.firstRecap = nil; return copy }

        /// The settings a job of `kind` is made under, derived from the one persisted choice
        /// (P8): the same provider and model (a rollup: the Day & Week Summaries model); extraction keeps these exactly, a day rollup runs
        /// at `low` and a week at `medium` (decision summary 9), each under the rollup contract's
        /// prompt and schema versions.
        func forKind(_ kind: String) -> JobSettings {
            switch kind {
            case "day", "week":
                let base = rollup ?? Model(provider: provider, model: model, effort: effort)
                return JobSettings(provider: base.provider, model: base.model,
                                   effort: ["anthropic", "openai", "google", "own_model"].contains(base.provider) ? base.effort : kind == "week" ? ProcessingEffort.medium.rawValue : ProcessingEffort.low.rawValue,
                                   promptVersion: RollupContract.promptVersion, schemaVersion: RollupContract.schemaVersion)
            default:
                return self
            }
        }
    }

    private struct Change {
        let id: Int64
        let segmentID: Int64
        let kind: String
        let start: Int64
        let end: Int64
        let wordsChanged: Bool
    }
    /// A closed range of wall-clock milliseconds.
    struct Span {
        var lo: Int64
        var hi: Int64
        static let everything = Span(lo: -(Int64.max / 4), hi: Int64.max / 4)
        var isEverything: Bool { lo == Span.everything.lo && hi == Span.everything.hi }
    }
    /// Deterministic inner-loop work counters reported by `adjustedGroups` for regression tests.
    struct AdjustedGroupsMetrics: Equatable {
        var piecePairs = 0
        var decisionChecks = 0
        var pointDecisionChecks = 0
        var closedChecks = 0
        var closedAllChecks = 0
        var joinChecks = 0
        var separationChecks = 0
        var historyChecks = 0
    }
    private struct ConvRow {
        let id: Int64
        let start: Int64
        let end: Int64
        let day: String
        let state: String
        let rev: Int64
        let bookmarked: Bool
        let bookmarkOverride: Bool?
        /// IMP1: the owner's importance mark ("matters" or "noise"), carried like a bookmark through rebuilds.
        let ownerSignal: String?
        init(_ row: Row) {
            id = row["id"]; start = row["start_time"]; end = row["end_time"]
            day = row["day"]; state = row["state"]; rev = row["transcript_rev"]
            bookmarked = row["bookmarked"]; bookmarkOverride = row["bookmark_override"]
            ownerSignal = row["owner_signal"]
        }
    }
    private struct Context {
        /// Days whose rollup scopes (and their ISO weeks) go stale when the drain commits.
        var days: Set<String> = []
        /// Only Undo Combine may revive a historical right-hand identity (R59): one per card it joined.
        var reviveIDs: Set<Int64> = []
        /// The protected recap end of a closed card whose unwritten continuation is being grouped.
        var publishedEnds: [Int64: Int64] = [:]
    }

    private let store: ProcessingStore
    private let coverage: (Database) throws -> Int64?
    private let now: () -> Int64
    private let settings: () -> JobSettings
    private let audioSignals: ((Database, [Chunk]) throws -> [ConversationBoundarySignals.Activity])?
    private let makePauseScorer: ([ConversationBoundarySignals.Activity], ConversationBoundarySignals.Tuning) -> ConversationBoundarySignals.PauseScorer
    private let tuning: ConversationBoundarySignals.Tuning
    private let context: ContextBoundary.Source?
    /// Only the live capture owner opts in. Rebuild, restore, sync, import and edit callers use
    /// the default so rows they recreate can never trigger a paid automatic template run.
    private let markAutomaticTemplateEligible: Bool
    /// SPL1: the conversation whose own recap reply split it in one read. The parts carved out of it
    /// get their recaps from that reply (`ProcessingQueue` writes them after the rebuild), so no
    /// first recap is queued for them here.
    var writtenSplit: Int64? = nil
    /// Test-only hook receiving inner-loop lookup counts from `adjustedGroups`.
    var adjustedGroupsMetricsHandler: ((AdjustedGroupsMetrics) -> Void)?
    /// Benchmark hook reporting whether an around-rebuild took the full-library fallback.
    var regroupScopeHandler: ((Bool) -> Void)?

    /// `coverage` is transcription's `TranscriptRepository.coverage(in:)` (R3). The drain reads it
    /// inside its own write transaction, on that transaction's connection, so no closure runs on
    /// a coverage value older than the transaction's view (fix round 1, finding 1).
    init(store: ProcessingStore, coverage: @escaping (Database) throws -> Int64?,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         settings: @escaping () -> JobSettings = { JobSettings.current() },
         tuning: ConversationBoundarySignals.Tuning = .init(),
         audioSignals: ((Database, [Chunk]) throws -> [ConversationBoundarySignals.Activity])? = nil,
         context: ContextBoundary.Source? = ContextBoundary.Source.builderDefault,
         markAutomaticTemplateEligible: Bool = false,
         makePauseScorer: @escaping ([ConversationBoundarySignals.Activity], ConversationBoundarySignals.Tuning) -> ConversationBoundarySignals.PauseScorer = ConversationBoundarySignals.pauseScorer) {
        self.store = store
        self.coverage = coverage
        self.now = now
        self.settings = settings
        self.tuning = tuning; self.audioSignals = audioSignals
        self.makePauseScorer = makePauseScorer
        self.context = context
        self.markAutomaticTemplateEligible = markAutomaticTemplateEligible
    }

    // MARK: - The function itself

    /// Chunks in the order every rule reads them: start, then end, then segment uid (then row id,
    /// so the order is total).
    static func order(_ a: Chunk, _ b: Chunk) -> Bool {
        if a.start != b.start { return a.start < b.start }
        if a.end != b.end { return a.end < b.end }
        if a.segmentUID != b.segmentUID { return a.segmentUID < b.segmentUID }
        return a.id < b.id
    }

    /// Splits chunks at every gap of 120,000 ms or more from the latest end so far (R34).
    static func group(_ chunks: [Chunk]) -> [[Chunk]] {
        var groups: [[Chunk]] = []
        var latestEnd = Int64.min
        for chunk in chunks.sorted(by: order) {
            if groups.isEmpty || chunk.start - latestEnd >= gap { groups.append([]) }
            groups[groups.count - 1].append(chunk)
            latestEnd = max(latestEnd, chunk.end)
        }
        return groups
    }

    /// `sha256("k2|kind|target|part|input_rev|prompt_version|schema_version|provider|model|effort")`
    /// and the same hash without the part, exactly as `ExtractionInputBuilder` computes them.
    /// `kind` defaults to `extract`, whose keys are unchanged; a rollup passes `day` or `week`
    /// with its own settings (`JobSettings.forKind`).
    static func jobKeys(kind: String = "extract", target: String, part: Int, inputRev: Int64, settings: JobSettings) -> (key: String, generation: String) {
        func hash(_ fields: [String]) -> String {
            SHA256.hash(data: Data(fields.joined(separator: "|").utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let leading = ["k2", kind, target]
        let trailing = [String(inputRev), String(settings.promptVersion), String(settings.schemaVersion),
                        settings.provider, settings.model, settings.effort]
        return (hash(leading + [String(part)] + trailing), hash(leading + trailing))
    }

    // MARK: - Drain

    /// Handles every outbox row, then closes what may close. Returns the number of outbox rows
    /// handled. A failure rolls the whole drain back, so the outbox rows and the conversations
    /// stay as they were and the next drain starts from the same state.
    @discardableResult
    func drain() throws -> Int {
        // The clock is read before the transaction: time only moves forward, so an older `now`
        // can only close less. Coverage is not monotonic (transcription can register earlier
        // unconsumed audio at any time), so it is read inside the transaction, just before closing.
        let current = now()
        // WD1: no audio is decoded inside this transaction (`DrainAudio.write`).
        return try DrainAudio.write(store.database) { db in try drain(db, now: current) }
    }
    /// WD1: attempts per drain; the last one decodes inline.
    static let audioAttempts = 4

    /// The same drain inside a caller's write transaction (Forget, flow 12 step 3; journal replay),
    /// so the recomputation commits or rolls back with the caller's changes. The clock is read now.
    /// It cannot roll back to decode outside the transaction, so it decodes audio inline as before (WD1).
    @discardableResult
    func drain(_ db: Database) throws -> Int { try drain(db, now: now()) }

    private func drain(_ db: Database, now current: Int64) throws -> Int {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("conversation_drain", heatCost) } // CPU per step (cloud-only audit)
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_change")!
            let lastID = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM transcript_change")
            // IM3: the import lane's rows, read before the delete below removes every row.
            let importChanges = try Row.fetchAll(db, sql: "SELECT c.segment_id,s.import_id,c.kind,c.words_changed FROM transcript_change c JOIN segment s ON s.id=c.segment_id WHERE s.import_id IS NOT NULL ORDER BY c.id").map {
                ImportChange(importID: $0["import_id"], kind: $0["kind"], wordsChanged: ($0["words_changed"] as Int64) != 0)
            }
            let changes = try Row.fetchAll(db, sql: "SELECT c.id,c.segment_id,c.kind,c.start_time,c.end_time,c.words_changed FROM transcript_change c JOIN segment s ON s.id=c.segment_id WHERE s.import_id IS NULL ORDER BY c.id").map {
                Change(id: $0["id"], segmentID: $0["segment_id"], kind: $0["kind"], start: $0["start_time"], end: $0["end_time"], wordsChanged: ($0["words_changed"] as Int64) != 0)
            }
            var context = Context()
            let changedSpans = changes.map { Span(lo: min($0.start, $0.end), hi: max($0.start, $0.end)) }
            let repairs = try publishedTails(db, extending: changedSpans, repair: true, context: &context)
            let spans = repairs + changedSpans
            if !spans.isEmpty {
                try recompute(db, spans: spans, changes: changes, context: &context)
            }
            try contextBoundaries(db, context: &context)
            try placeBoundaries(db, context: &context)
            try lengthBoundaries(db, context: &context)
            try close(db, coverage: try self.coverage(db), now: current, context: &context)
            try importLanes(db, changes: importChanges, context: &context)
            try reprocessOnce(db, now: current, context: &context)
            try ConversationOperations.applyAmbient(db)
            try showLengthOnlyHides(db, now: current, context: &context)
            for day in context.days.sorted() { try store.bumpScopes(db, day: day) }
            if let lastID { try db.execute(sql: "DELETE FROM transcript_change WHERE id<=?", arguments: [lastID]) }
            return count
    }

    /// A recap protects the speech it was written from, not every line attached since. For older
    /// cards, only repair untouched cards that grew past the soft maximum and whose original
    /// request proves the covered span. A pre-fold coverage marker can be later than that request.
    private func publishedTails(_ db: Database, extending: [Span], repair: Bool, context: inout Context) throws -> [Span] {
        let lo = extending.map(\.lo).min() ?? Int64.max, hi = extending.map(\.hi).max() ?? Int64.min
        let maximum = (repair ? tuning.settle?.softMaximum?.length : nil) ?? Int64.max
        // Allow late evidence during the usual settling window, measured from when the tail
        // reached the phone. Keep its anchor for future audio/calendar changes, not a perpetual scan.
        let recent = now() - (tuning.settle?.quiet ?? Self.reach)
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.id,c.start_time,c.end_time,c.recap_speech_ms,c.update_hint,
              CASE WHEN j.target=CAST(c.id AS TEXT) AND j.inputs_unknown=0
                AND EXISTS(SELECT 1 FROM job_input i WHERE i.job_id=j.id AND i.start_time=c.start_time)
                THEN (SELECT MAX(i.end_time) FROM job_input i WHERE i.job_id=j.id AND i.end_time>c.start_time)
              END AS request_end,
              (s.title_owner_edited OR s.gist_owner_edited OR s.sections_owner_edited) AS recap_edited,
              (SELECT MAX(v.span_end) FROM recap_version v WHERE v.conversation_id=c.id
                AND v.source IN ('Edit','Rename','Ask','Restore')) AS version_end,
              (SELECT MAX(end_time) FROM (
                SELECT a.end_time FROM conversation_adjustment a WHERE a.origin='manual' AND a.kind!='split'
                  AND a.start_time<=c.end_time AND a.end_time>=c.start_time
                UNION ALL SELECT a.end_time FROM conversation_join a WHERE a.start_time<=c.end_time AND a.end_time>=c.start_time
              )) AS owner_end
            FROM conversation c
            JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            LEFT JOIN run r ON r.id=s.run_id
            LEFT JOIN job j ON j.id=r.job_id
            WHERE c.state='closed' AND c.import_id IS NULL
              AND ((c.end_time>=? AND c.start_time<=?) OR ((\(Self.publishedTailHintSQL)) AND
                    (? OR CASE WHEN json_valid(c.update_hint) THEN
                         json_extract(c.update_hint,'$.\(Self.publishedTailSeen)')>=?
                         OR json_extract(c.update_hint,'$.\(Self.publishedTailNeedsRegroup)') END))
                   OR (c.end_time-c.start_time>=? AND c.update_hint IS NOT NULL AND NOT (\(Self.publishedTailHintSQL))))
              AND NOT EXISTS(SELECT 1 FROM job editing WHERE editing.target=CAST(c.id AS TEXT)
                AND editing.kind='extract' AND editing.desired=1 AND editing.state IN ('held','queued','sending','batched','received')
                AND (editing.request_body IS NOT NULL OR editing.source_map IS NOT NULL OR editing.state IN ('sending','batched','received')
                     OR editing.reason IN ('owner_update','improve','ask','combined')))
            """, arguments: [lo - Self.gap, hi, !repair, recent, maximum])
        var repairs: [Span] = []
        for row in rows {
            let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            let requestEnd: Int64? = row["request_end"]
            let hint = Self.hint(row["update_hint"])
            let ownerEnd: Int64? = row["owner_end"], versionEnd: Int64? = row["version_end"]
            if let anchor = hint[Self.publishedTailAnchor] as? Int64, start <= anchor, anchor <= end {
                // An owner decision that keeps content together can extend the prefix; a split or tap
                // only adds a boundary. The grouping plan already honours both kinds of cut.
                context.publishedEnds[id] = min(end, max(anchor, ownerEnd ?? anchor, versionEnd ?? anchor))
                if repair, hint[Self.publishedTailNeedsRegroup] as? Bool == true {
                    repairs.append(Span(lo: start, hi: end))
                }
            } else if end - start >= maximum, !(row["recap_edited"] as Bool), ownerEnd == nil, versionEnd == nil,
               let requestEnd, start < requestEnd, requestEnd < end, requestEnd - start < maximum,
               let baseline: Int64 = row["recap_speech_ms"],
               (hint["added_speech_ms"] as? Int64 ?? 0) > 0,
               try Self.speechDuration(db, from: start, to: requestEnd) == baseline {
                context.publishedEnds[id] = requestEnd
                repairs.append(Span(lo: start, hi: end))
            } else if extending.contains(where: { $0.hi > end && $0.lo <= end + Self.gap }) {
                // Start prospective tracking at the span the owner already sees. An ordinary
                // transcript swap must not reinterpret an old card as an eligible repair.
                context.publishedEnds[id] = end
            }
        }
        return repairs
    }

    /// Recomputes every boundary from every current chunk, with no outbox rows. The neighbourhood
    /// recomputation must give the same chunk sets (tested); this is also the safe fallback.
    func rebuildAll() throws {
        try store.database.queue.write { db in try rebuildAll(db) }
    }
    /// Shared transaction for manual edits and extraction decisions.
    func rebuildAll(_ db: Database, reviving conversations: Set<Int64> = [],
                    preserveExistingAutomaticTemplateEligibility: Bool = false) throws {
        try rebuild(db, spans: [.everything], reviving: conversations,
                    preserveExistingAutomaticTemplateEligibility: preserveExistingAutomaticTemplateEligibility)
    }
    /// `rebuildAll` for a decision that only moves boundaries inside [lo, hi] (a recap reply's cuts or joins
    /// for its own conversation): only the stretch around it is regrouped, which gives the boundaries a full
    /// recomputation would (`stretch(around:)`) without scanning the library inside the write transaction.
    ///
    /// The stretch gives a full recomputation's boundaries only when nothing outside it bears on the groups inside it.
    /// Where something might, this rebuilds everything as before (see #1049):
    /// - a calendar event within two hours of the stretch: an event's edges, its ranking against overlapping events and its
    ///   listening and overrun rules read speech across the whole event and up to `overrunReach` past it;
    /// - an owner's or the model's decision, or an owner's join, that crosses the stretch's edge (its range
    ///   reaches conversations the stretch does not hold);
    /// - transcript changes inside it that no drain has consumed yet (a conversation they emptied is retired
    ///   into its neighbour, which may lie outside the stretch).
    func rebuild(_ db: Database, around lo: Int64, to hi: Int64,
                 preserveExistingAutomaticTemplateEligibility: Bool = false) throws {
        let window = Span(lo: min(lo, hi), hi: max(lo, hi))
        // `recompute` widens `window` to this same stretch; the checks read the span it will recompute.
        let span = try Self.standsAlone(db, stretch(db, around: window)) ? window : Span.everything
        let fullFallback = span.isEverything
        HeatActivity.count(fullFallback ? "conversation_regroup.all" : "conversation_regroup.stretch")
        regroupScopeHandler?(fullFallback)
        try rebuild(db, spans: [span], reviving: [],
                    preserveExistingAutomaticTemplateEligibility: preserveExistingAutomaticTemplateEligibility)
    }
    private static func standsAlone(_ db: Database, _ span: Span) throws -> Bool {
        guard !span.isEverything else { return false }
        // Wider than any rule's reach past an event (overrun 30 min, listening 45 min plus its 2 min window, the
        // 15 min read margin), with room to spare: a nearby event costs a full rebuild, never a wrong group.
        let near: Int64 = 2 * 3_600_000
        let crosses = "(start_time<? AND end_time>?) OR (start_time<? AND end_time>?)"
        let edges: [DatabaseValueConvertible] = [span.lo, span.lo, span.hi, span.hi]
        let sql = """
            SELECT EXISTS(SELECT 1 FROM calendar_event WHERE start_time<? AND end_time>?)
                OR EXISTS(SELECT 1 FROM conversation_adjustment WHERE kind!='ambient' AND (\(crosses)))
                OR EXISTS(SELECT 1 FROM conversation_join WHERE \(crosses))
                OR EXISTS(SELECT 1 FROM transcript_change c JOIN segment s ON s.id=c.segment_id
                          WHERE s.import_id IS NULL AND MAX(c.start_time,c.end_time)>=? AND MIN(c.start_time,c.end_time)<=?)
            """
        let values: [DatabaseValueConvertible] = [span.hi + near, span.lo - near] + edges + edges + [span.lo, span.hi]
        return try !Bool.fetchOne(db, sql: sql, arguments: StatementArguments(values))!
    }
    private func rebuild(_ db: Database, spans: [Span], reviving conversations: Set<Int64>,
                         preserveExistingAutomaticTemplateEligibility: Bool) throws {
        var context = Context()
        context.reviveIDs = conversations
        // Matched rows retain their identity during recompute. Non-live rebuilds normally clear
        // eligibility on those rows too. A live pendant boundary preserves existing eligibility
        // independently of whether this builder can mark newly created rows eligible.
        if !markAutomaticTemplateEligible && !preserveExistingAutomaticTemplateEligibility {
            try db.execute(sql: "UPDATE conversation SET automatic_template_eligible=0 WHERE automatic_template_eligible!=0")
        }
        try recompute(db, spans: spans, changes: [], context: &context)
        try buildImportLanes(db, context: &context)
        try ConversationOperations.applyAmbient(db)
        for day in context.days.sorted() { try store.bumpScopes(db, day: day) }
    }

    /// CALB1: recomputes the stretch around [lo, hi] with no outbox rows, in the caller's
    /// transaction, after the calendar copy changed under open conversations.
    func recompute(_ db: Database, from lo: Int64, to hi: Int64) throws {
        var context = Context()
        let spans = [Span(lo: lo, hi: hi)]
        _ = try publishedTails(db, extending: [], repair: false, context: &context)
        try recompute(db, spans: spans, changes: [], context: &context)
        try ConversationOperations.applyAmbient(db)
        for day in context.days.sorted() { try store.bumpScopes(db, day: day) }
    }

    /// BNDS6: before closing, read the contextual evidence of the open chains (late turns and
    /// places included, in any arrival order), record or retract reversible cuts, and regroup the
    /// stretches they touch. A written recap is protected; only its unwritten tail can be cut.
    private func contextBoundaries(_ db: Database, context: inout Context) throws {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("boundary_context", heatCost, scheduleFlush: false) }
        guard let source = self.context else { return }
        let operations = ConversationOperations(store: store, settings: settings, now: now, tuning: tuning)
        let spans = try ContextBoundary.detect(db, source: source, root: store.database.storageRoot,
                                              publishedEnds: context.publishedEnds) { start, end, point, reason in
            try operations.record(db, kind: "split", start: start, end: end, point: point, reason: reason, origin: .signal)
        }
        guard !spans.isEmpty else { return }
        try recompute(db, spans: spans.map { Span(lo: $0.lo, hi: $0.hi) }, changes: [], context: &context)
    }

    /// R36: where the owner moved to another place during an open talk, one reversible cut (`PlaceBoundary`) before
    /// closing, so the part before the move settles 3 min after its last line.
    private func placeBoundaries(_ db: Database, context: inout Context) throws {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("boundary_place", heatCost, scheduleFlush: false) }
        let ends = context.publishedEnds
        try signalCuts(db, context: &context) { record in try PlaceBoundary.detect(db, now: now(), publishedEnds: ends, record: record) }
    }

    /// Conversation ending, stage ii: an open chain past the soft maximum is cut at its best pause before
    /// closing, so the part before the cut settles in this drain or the next while the talk goes on.
    private func lengthBoundaries(_ db: Database, context: inout Context) throws {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("boundary_length", heatCost, scheduleFlush: false) }
        guard let length = tuning.settle?.softMaximum else { return }
        let ends = context.publishedEnds
        try signalCuts(db, context: &context) { record in try SoftMaximum.detect(db, tuning: length, publishedEnds: ends, record: record) }
    }

    /// Records an automatic cut's splits in the ledger and regroups the stretches they touch.
    private func signalCuts(_ db: Database, context: inout Context,
                            detect: (_ record: (Int64, Int64, Int64, String) throws -> Void) throws -> [(lo: Int64, hi: Int64)]) throws {
        let operations = ConversationOperations(store: store, settings: settings, now: now, tuning: tuning)
        let spans = try detect { start, end, point, reason in
            try operations.record(db, kind: "split", start: start, end: end, point: point, reason: reason, origin: .signal)
        }
        guard !spans.isEmpty else { return }
        try recompute(db, spans: spans.map { Span(lo: $0.lo, hi: $0.hi) }, changes: [], context: &context)
    }

    // MARK: - Neighbourhood

    private func recompute(_ db: Database, spans: [Span], changes: [Change], context: inout Context) throws {
        var stretches = try spans.map { try stretch(db, around: $0) }
        stretches.sort { $0.lo < $1.lo }
        var merged: [Span] = []
        for stretch in stretches {
            if var last = merged.last, stretch.lo <= last.hi + Self.reach {
                last.hi = max(last.hi, stretch.hi)
                merged[merged.count - 1] = last
            } else { merged.append(stretch) }
        }
        let removals = try removalWindows(db, changes: changes)
        for stretch in merged { try rebuild(db, in: stretch, changes: changes, removals: removals, context: &context) }
    }

    /// Windows where chunks were removed (fix round 1, finding 2): a `replaced` row with changed
    /// words in whose window no current chunk of its segment survives, and which overlaps an owner
    /// `forgotten_range` for that same segment. Automatic transcription may also turn a segment
    /// silent; that is not an owner structural action. There is no
    /// stored membership, so `rebuild` matches these against the rows' spans from before the
    /// recompute; a window with surviving chunks is a text replacement, judged by `words`.
    private func removalWindows(_ db: Database, changes: [Change]) throws -> [Span] {
        try changes.filter { $0.kind == "replaced" && $0.wordsChanged }.compactMap { change in
            let window = Span(lo: min(change.start, change.end), hi: max(change.start, change.end))
            let survives = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM transcript_chunk WHERE segment_id=?
                  AND CAST(round(start_time*1000) AS INTEGER) < ? AND CAST(round(end_time*1000) AS INTEGER) > ?)
                """, arguments: [change.segmentID, window.hi, window.lo])!
            let forgotten = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=?
                  AND start_time < ? AND end_time > ?)
                """, arguments: [change.segmentID, window.hi, window.lo])!
            return survives || !forgotten ? nil : window
        }
    }

    /// Every non-merged conversation within 120,000 ms of the window, plus the conversation just
    /// before and just after them, widened to hold any chunk (held or not yet held) within
    /// 120,000 ms of what it covers. The result starts and ends on a boundary, so recomputing it
    /// from its own chunks gives the boundaries a full recomputation would.
    private func stretch(_ db: Database, around window: Span) throws -> Span {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("conversation_stretch", heatCost, scheduleFlush: false) }
        if window.isEverything { return window }
        var lo = window.lo, hi = window.hi
        var needNeighbours = true
        for _ in 0..<24 {
            var grew = true
            while grew {
                grew = false
                var newLo = lo, newHi = hi
                if let row = try Row.fetchOne(db, sql: "SELECT MIN(start_time) AS lo, MAX(end_time) AS hi FROM conversation WHERE state!='merged' AND import_id IS NULL AND end_time >= ? AND start_time <= ?", arguments: [lo - Self.reach, hi + Self.reach]),
                   let a: Int64 = row["lo"], let b: Int64 = row["hi"] {
                    newLo = min(newLo, a); newHi = max(newHi, b)
                }
                if let row = try Row.fetchOne(db, sql: Self.chunkRangeSQL, arguments: [lo - Self.reach, hi + Self.reach + 1, lo - Self.reach, hi + Self.reach + 1]),
                   let a: Int64 = row["lo"], let b: Int64 = row["hi"] {
                    newLo = min(newLo, a); newHi = max(newHi, b)
                }
                if newLo != lo || newHi != hi { lo = newLo; hi = newHi; grew = true; needNeighbours = true }
            }
            guard needNeighbours else { return Span(lo: lo, hi: hi) }
            needNeighbours = false
            var extended = false
            if let before = try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time < ? ORDER BY start_time DESC, id DESC LIMIT 1", arguments: [lo]), before < lo {
                lo = before; extended = true
            }
            if let after = try Int64.fetchOne(db, sql: "SELECT end_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time > ? ORDER BY start_time ASC, id ASC LIMIT 1", arguments: [hi]), after > hi {
                hi = after; extended = true
            }
            if !extended { return Span(lo: lo, hi: hi) }
        }
        return .everything // cannot happen with a consistent table; recompute it all rather than guess
    }

    /// Chunk reads use the 1 ms seek margin around the exact rounded predicates (R101).
    private static let chunkRangeSQL = """
        SELECT MIN(start_ms) AS lo, MAX(end_ms) AS hi FROM (
          SELECT CAST(round(t.start_time*1000) AS INTEGER) AS start_ms, CAST(round(t.end_time*1000) AS INTEGER) AS end_ms
          FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE s.import_id IS NULL AND t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0)
        WHERE start_ms >= ? AND start_ms < ?
        """
    private static let chunkRowsSQL = """
        SELECT t.id, t.segment_id, COALESCE(s.uid,'') AS segment_uid,
          CAST(round(t.start_time*1000) AS INTEGER) AS start_ms, CAST(round(t.end_time*1000) AS INTEGER) AS end_ms
        FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
        WHERE s.import_id IS NULL AND t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
          AND CAST(round(t.start_time*1000) AS INTEGER) >= ? AND CAST(round(t.start_time*1000) AS INTEGER) < ?
        """

    private func loadChunks(_ db: Database, in span: Span) throws -> [Chunk] { try Self.chunks(db, from: span.lo, to: span.hi) }
    /// Current pendant chunks starting in [lo, hi], in builder order.
    static func chunks(_ db: Database, from lo: Int64, to hi: Int64) throws -> [Chunk] {
        try Row.fetchAll(db, sql: chunkRowsSQL, arguments: [lo, hi + 1, lo, hi + 1]).map {
            Chunk(id: $0["id"], segmentID: $0["segment_id"], segmentUID: $0["segment_uid"], start: $0["start_ms"], end: $0["end_ms"])
        }.sorted(by: order)
    }

    /// Speech represented by the current chunk set, clipped to the conversation span. Both the
    /// close baseline and later rebuilds use this path so edge chunks cannot manufacture growth.
    static func speechDuration(_ chunks: [Chunk], from start: Int64, to end: Int64) -> Int64 {
        chunks.reduce(0) { total, chunk in
            total + max(0, min(chunk.end, end) - max(chunk.start, start))
        }
    }

    static func speechDuration(_ db: Database, from start: Int64, to end: Int64) throws -> Int64 {
        speechDuration(try chunks(db, from: start, to: end), from: start, to: end)
    }

    /// R173: owner Separate and Combine always win. Otherwise over 10 min or a place change
    /// splits; 120 s to 10 min of awake silence splits until the model says the talk continues
    /// (a model `combine`); under that it joins unless a model or audio signal split it (CS1).
    /// Boundaries are wall-clock anchors, so out-of-order drains preserve decisions.
    /// SET1: soft pauses join while the whole talk waits to settle. Preserve boundaries between
    /// already closed recaps, so rebuilding history does not merge and re-extract old talks.
    /// CALB1: after the owner's decisions and before the pause rules, a phone call's start and end
    /// and a matched calendar event's edges split (`ConversationHints`); inside a meeting a soft
    /// pause joins. A calendar edge never cuts a recap that closed without it (the calendar copy can
    /// arrive later), unless the owner undid a Combine there; calls are recorded live, so always split.
    func adjustedGroups(_ db: Database, chunks: [Chunk], removals: [Span] = [],
                        publishedEnds: [Int64: Int64] = [:]) throws -> (groups: [[Chunk]], snapped: [Int64: Int64]) {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("conversation_group", heatCost, scheduleFlush: false) }
        let closedRows = try Row.fetchAll(db, sql: """
            SELECT c.id,c.start_time,c.end_time,r.finished_at AS summary_finished_at
            FROM conversation c
            JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            LEFT JOIN run r ON r.id=s.run_id
            WHERE c.state='closed' AND c.import_id IS NULL
            ORDER BY c.start_time,c.id
            """)
        let existingRows = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' AND import_id IS NULL ORDER BY start_time,id")
        let scorePause = makePauseScorer(try audioSignals?(db, chunks) ?? [], tuning)
        let operations = ConversationOperations(store: store, settings: settings, now: now, tuning: tuning)
        let decisionRows = try Row.fetchAll(db, sql: "SELECT * FROM conversation_adjustment WHERE kind!='ambient' ORDER BY CASE origin WHEN 'manual' THEN 1 ELSE 0 END,id")
        let joinRows = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation_join")
        let separations = try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation")
        let ordered = chunks.sorted(by: Self.order)
        let lo = ordered.first?.start ?? 0, hi = ordered.map(\.end).max() ?? 0
        let sleeps = ordered.isEmpty ? [] : try ConversationRules.sleeps(db, from: lo, to: hi)
        let hints = try ConversationHints.plan(db, chunks: ordered)
        let historyRows = hints.calendar.isEmpty ? [] : existingRows.filter { ($0["state"] as String) == "closed" }
        // The owner's Separate at a sentence cuts its chunk at that clock, so the right part starts
        // exactly there; the transcript reader splits the words the same way (`TranscriptCut`).
        // A chunk that can no longer be cut by its words (an edit cleared them) stays whole and the
        // cut moves to its start (`snapped`), as the reader puts it whole on the right.
        // Hints keep their chunk indexes; a cut's right part has none.
        // Only the chunk a cut was made in decides it (`TranscriptCut.ownedCuts`); another chunk
        // across the point, such as an overlapping stream's, goes whole by its start.
        let owned = try TranscriptCut.ownedCuts(db)
        var snapped: [Int64: Int64] = [:]
        var pieces: [(chunk: Chunk, index: Int)] = []
        for (index, chunk) in ordered.enumerated() {
            let inside = TranscriptCut.inside(owned[chunk.id] ?? [], chunkStart: chunk.start, chunkEnd: chunk.end)
            var cuttable = !inside.isEmpty
            if cuttable {
                let stored = try Row.fetchOne(db, sql: "SELECT text,words,owner_edited FROM transcript_chunk WHERE id=?", arguments: [chunk.id])
                cuttable = stored.flatMap { row in
                    TranscriptCut.cutWords(words: TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: chunk.start)), text: row["text"],
                                           ownerEdited: row["owner_edited"], chunkStart: chunk.start, cuts: inside)
                } != nil
                if !cuttable { for point in inside { snapped[point] = chunk.start } }
            }
            var start = chunk.start
            for point in inside where cuttable {
                pieces.append((Chunk(id: chunk.id, segmentID: chunk.segmentID, segmentUID: chunk.segmentUID, start: start, end: point), start == chunk.start ? index : -1))
                start = point
            }
            pieces.append((Chunk(id: chunk.id, segmentID: chunk.segmentID, segmentUID: chunk.segmentUID, start: start, end: chunk.end), start == chunk.start ? index : -1))
        }
        // Pieces in the builder's order, so a right part never sits before an overlapping stream's
        // chunk that starts earlier (the rebuild's lookup binary-searches these starts).
        pieces.sort { Self.order($0.chunk, $1.chunk) }
        var state = AdjustedGroupsIndex(
            closedRows: closedRows, existingRows: existingRows, decisionRows: decisionRows,
            joinRows: joinRows, separations: separations, historyRows: historyRows, snapped: snapped, publishedEnds: publishedEnds
        )
        var groups: [[Chunk]] = [], latestEnd = Int64.min
        func scoreSplit(_ previousEnd: Int64, _ chunk: Chunk, start: Int64, state: inout AdjustedGroupsIndex) throws -> Bool {
            guard chunk.start - previousEnd < Self.gap, !state.hasRawAtTime(chunk.start),
                  scorePause(previousEnd, chunk.start) else { return false }
            let token = try operations.record(db, kind: "split", start: start, end: chunk.end, point: chunk.start, origin: .signal)
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation_adjustment WHERE id=?", arguments: [token.id]) else { return false }
            return state.append(row, snapped: snapped).kind == .split
        }
        for (chunk, index) in pieces {
            guard let previous = groups.last?.last else { groups.append([chunk]); latestEnd = chunk.end; continue }
            state.metrics.piecePairs += 1
            let pause = chunk.start - latestEnd
            // R36's place change arrives as a `place:` cut in the ledger (`PlaceBoundary`, one per move), not per pause.
            let boundary: ConversationRules.Boundary = pause < ConversationRules.placePause ? .join
                : ConversationRules.boundary(gap: pause, slept: ConversationRules.slept(sleeps, from: latestEnd, to: chunk.start))
            let choice = state.lastActiveDecision(previousStart: previous.start, chunkStart: chunk.start)
            let manual: AdjustedGroupsIndex.DecisionKind? = choice?.origin == .manual ? choice?.kind : nil
            // applyModel records its boundary decision with the extraction's completion stamp.
            // Although the summary has already been inserted by then, this is still the decision
            // that produced that first recap, rather than an automatic rewrite of an older card.
            // It may only reshape the card it wrote: a split inside that card, or a combine with
            // a neighbour that has no recap yet. A first recap's `continues_previous` never absorbs
            // an older published card (v2 step 8).
            let decisionCard: Int64? = choice?.origin == .model ? choice?.createdAt.flatMap { state.closedByFinishedAt[$0] } : nil
            let firstRecapDecision = decisionCard.map { card in
                (state.publishedCard(at: previous.start).map { $0 == card } ?? true)
                    && (state.publishedCard(at: chunk.start).map { $0 == card } ?? true)
            } ?? false
            // The owner's Combine across a pendant New Conversation tap wins over it (the later owner
            // choice; R173: the owner's Combine always wins). Its Undo brings the tap's boundary back.
            let ownerSeparate = (manual != .combine && state.hasSeparation(after: previous.start, through: chunk.start)) || manual == .split
            let ownerJoin = state.hasJoin(previousStart: previous.start, chunkStart: chunk.start) || manual == .combine
            let split: Bool
            // Forget is an owner structural action (v2 step 8), so it may split a published card
            // where the published-card guard below would not. It splits only where the hole it
            // leaves is at least the soft gap: forgetting one line between lines a few seconds
            // apart never manufactures a second card.
            let removedBridge = pause >= Self.gap && removals.contains { $0.lo < chunk.start && previous.end < $0.hi }
            // Undo of the owner's combine restores the boundary it removed, at the right-hand card's start,
            // even after the combined card has been written: the published-card guards below would
            // otherwise keep the combined card's span and Undo would leave one card. Not when an older
            // cut at the same point (owner, model or signal) has been undone too: undoing that cut is
            // also a decision, and the ordinary rules then join (ContextBoundaryTests, CS1's undo-both).
            let (undoneOwnerCombine, undoneOwnerSplit) = state.undoneOwnerPointState(previousStart: previous.start, chunkStart: chunk.start)
            if ownerSeparate || removedBridge { split = true }
            else if ownerJoin { split = false }
            else if undoneOwnerCombine { split = true }
            else if undoneOwnerSplit { split = false }
            // A chunk already owned by another published card must split before considering the
            // previous card's ordinary soft gap. Otherwise two recaps less than `gap` apart can
            // collapse into one and retire the second card without an owner action.
            // GRP-1: the card that owns `chunk` is one that does not also hold `previous`. Two cards that
            // touch (a context, call or model cut with no pause) share the instant `left.end == right.start`,
            // and taking the first card there found the left one, so a rebuild merged them and retired the right recap.
            else if !firstRecapDecision, state.hasDistinctPublishedCard(previousStart: previous.start, chunkStart: chunk.start) {
                split = true
            } else if !firstRecapDecision, let card = state.lastPublishedCard(previousStart: previous.start, previousEnd: previous.end) {
                // A published recap owns its written span and the ordinary soft gap after it. Model,
                // place, calendar, signal and recompute decisions cannot split or absorb it.
                // EDGE1: speech after the card's end that a standing cut (a place move, the soft maximum,
                // a contextual cut), a call or a calendar edge separates from it is not part of it.
                // This prevents a recap from growing past the cut on each rebuild. A later continuation
                // is grouped by the normal rules.
                let recapEnd = card.end
                let cutAfterCard = chunk.start >= recapEnd && (hints.calls.contains(index) || hints.calendar.contains(index)
                    || choice?.kind == .split || state.hasActiveSignalSplit(previousStart: previous.start, chunkStart: chunk.start))
                let scoredAfterCard = try chunk.start >= recapEnd && !cutAfterCard && choice == nil && publishedEnds[card.id] != nil
                    && scoreSplit(latestEnd, chunk, start: groups.last!.first!.start, state: &state)
                split = chunk.start > recapEnd + Self.gap || cutAfterCard || scoredAfterCard
            } else if hints.calls.contains(index) || hints.calendar.contains(index)
                        && (!state.hasHistory(previousStart: previous.start, chunkStart: chunk.start)
                            || state.hasUndoneCombine(previousStart: previous.start, chunkStart: chunk.start)) { split = true }
            else {
                switch boundary {
                case .split: split = true
                case .soft where tuning.settle == nil && hints.inMeeting(after: latestEnd, before: chunk.start):
                    // The meeting carries on; the model's split flags still apply. With the settle
                    // rule on, SET1's soft join below already does this and keeps closed history.
                    split = choice?.kind == .split
                case .soft:
                    let undoneSplit = state.hasUndoneSplit(previousStart: previous.start, chunkStart: chunk.start)
                    if tuning.settle != nil {
                        // Settling applies to fresh pendant backlogs as well as rows materialized
                        // by an earlier drain. Published-card guards above protect final recaps;
                        // all remaining closed rows only preserve an existing boundary when the
                        // model explicitly combines them.
                        let oldLeft = state.firstClosedAllID(at: previous.start)
                        let oldRight = state.firstClosedAllID(at: chunk.start)
                        if oldLeft == nil || oldRight == nil || oldLeft == oldRight || undoneSplit {
                            split = choice?.kind == .split
                        } else {
                            split = choice?.kind != .combine
                        }
                    } else { split = choice?.kind != .combine }
                case .join:
                    split = try choice?.kind == .split || (choice == nil
                        && scoreSplit(latestEnd, chunk, start: groups.last!.first!.start, state: &state))
                }
            }
            if split { groups.append([]) }
            groups[groups.count - 1].append(chunk)
            latestEnd = max(latestEnd, chunk.end)
        }
        adjustedGroupsMetricsHandler?(state.metrics)
        return (groups, snapped)
    }

    // MARK: - Applying a recomputed stretch

    private func rebuild(_ db: Database, in span: Span, changes: [Change], removals: [Span], context: inout Context) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT c.*, \(ConversationBookmarks.effectiveSQL) AS bookmarked FROM conversation c WHERE state!='merged' AND import_id IS NULL AND end_time >= ? AND start_time <= ? ORDER BY start_time,end_time,id", arguments: [span.lo, span.hi]).map(ConvRow.init)
        let (groups, snapped) = try adjustedGroups(db, chunks: loadChunks(db, in: span), removals: removals,
                                                   publishedEnds: context.publishedEnds)
        if rows.isEmpty && groups.isEmpty { return }

        // Chunks flattened in order, each with its group, to find a row's earliest chunk by time.
        var flatStarts: [Int64] = [], flatGroup: [Int] = []
        for (index, group) in groups.enumerated() { for chunk in group { flatStarts.append(chunk.start); flatGroup.append(index) } }
        let ownerCuts = Set(try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_adjustment WHERE kind='split' AND origin='manual' AND at_time IS NOT NULL"))
        let activeCuts = Set(try TranscriptCut.ownerCuts(db))
        func groupHoldingEarliestChunk(of row: ConvRow) -> Int? {
            // A row an owner's Separate started inside a chunk, once that chunk is whole again (the
            // Separate was undone, or an edit left the chunk with no usable word timings, `snapped`):
            // it belongs with the group whose chunk runs across its start. Checked first: the next
            // chunk by start may be a later conversation's, which this row must never absorb. An
            // active cut that still cuts its chunk leaves no chunk across it.
            if ownerCuts.contains(row.start), !activeCuts.contains(row.start) || snapped[row.start] != nil,
               let group = groups.firstIndex(where: { group in
                   group.contains { chunk in
                       chunk.start < row.start && row.start < chunk.end && (snapped[row.start].map { $0 == chunk.start } ?? true)
                   }
               }) {
                return group
            }
            var low = 0, high = flatStarts.count
            while low < high { let mid = (low + high) / 2; if flatStarts[mid] < row.start { low = mid + 1 } else { high = mid } }
            guard low < flatStarts.count, flatStarts[low] <= row.end else { return nil }
            return flatGroup[low]
        }
        let starts = groups.map { $0[0].start }
        let ends = groups.map { $0.map(\.end).max()! }

        var matched = [[ConvRow]](repeating: [], count: groups.count)
        var orphans: [ConvRow] = []
        for row in rows {
            if let group = groupHoldingEarliestChunk(of: row) { matched[group].append(row) } else { orphans.append(row) }
        }

        // Identity: a group continues the earliest row matched to it; a group matched by no row
        // is a new row that takes its parent's state (the row whose old span held its start).
        var finalID = [Int64](repeating: 0, count: groups.count)
        var days: [Int64: String] = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.day) })
        var finalSpans: [(id: Int64, start: Int64, end: Int64)] = []
        var splitParents = Set<Int64>()
        for (index, group) in matched.enumerated() { if let first = group.first { finalID[index] = first.id } }
        for index in groups.indices where matched[index].isEmpty {
            let start = starts[index]
            let parent = rows.first { $0.start <= start && start <= $0.end }
            let isContinuation = parent.flatMap { context.publishedEnds[$0.id] }.map { start >= $0 } ?? false
            let closed = parent?.state == "closed" && !isContinuation
            let rev = closed ? parent!.rev + 1 : 0
            let day = localDay(start)
            // Undo Combine revives the original right-hand identity when its first line returns.
            var revived: Row? = nil
            for reviveID in context.reviveIDs.sorted() where revived == nil {
                revived = try Row.fetchOne(db, sql: "SELECT id,transcript_rev FROM conversation WHERE id=? AND state='merged' AND import_id IS NULL AND start_time=?", arguments: [reviveID, start])
            }
            if let old = revived {
                let id: Int64 = old["id"], oldRev: Int64 = old["transcript_rev"]
                try db.execute(sql: "UPDATE conversation SET end_time=?,day=?,state=?,merged_into=NULL,transcript_rev=? WHERE id=?", arguments: [ends[index], day, closed ? "closed" : "open", max(rev, oldRev + 1), id])
                finalID[index] = id
            } else {
                // TPL3: eligibility is provenance, not merely recency. Only a conversation made
                // by the live on-device builder may auto-run a default template. Import, restore,
                // and sync insert their own rows and deliberately retain the column default (0).
                // A row carved out of an existing conversation is a rebuild/re-split, not a new
                // live capture. Inheriting eligibility here could spend credits after a swap.
                // A replacement can move a chunk beyond its old row's span, so the time-based
                // parent lookup above no longer finds the closed row it was carved from. Keep
                // that replacement provenance ineligible just like an ordinary in-span split.
                let movedFromExisting = changes.contains { change in
                    change.kind == "replaced" && groups[index].contains { $0.segmentID == change.segmentID }
                }
                let automaticEligible = markAutomaticTemplateEligible && parent == nil && !movedFromExisting
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev,automatic_template_eligible) VALUES(?,?,?,?,?,?)", arguments: [start, ends[index], day, closed ? "closed" : "open", rev, automaticEligible])
                finalID[index] = db.lastInsertedRowID
            }
            if let parent {
                try CollectionsStore.copyMembership(db, from: parent.id, to: finalID[index])
                let inherited: Bool? = parent.bookmarked ? true : parent.bookmarkOverride
                if let inherited {
                    try db.execute(sql: "UPDATE conversation SET bookmark_override=? WHERE id=?", arguments: [inherited, finalID[index]])
                }
                // IMP1: every part of a conversation the owner marked keeps the mark.
                if let mark = parent.ownerSignal {
                    try db.execute(sql: "UPDATE conversation SET owner_signal=? WHERE id=?", arguments: [mark, finalID[index]])
                }
            }
            days[finalID[index]] = day
            if let parent {
                splitParents.insert(parent.id)
                context.days.insert(parent.day); context.days.insert(day)
            }
            if closed, writtenSplit == nil || parent?.id != writtenSplit {
                let actualRev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [finalID[index]])!
                var ownerSplit = false
                if let parent {
                    ownerSplit = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE origin='manual' AND kind!='ambient' AND start_time<=? AND end_time>=?)", arguments: [parent.end, parent.start]) ?? false
                }
                try queueExtract(db, conversationID: finalID[index], rev: actualRev, reason: "late_audio", ownerRequested: ownerSplit)
            }
        }

        var mergedInto: [Int64: Int64] = [:]
        for (index, group) in groups.enumerated() {
            finalSpans.append((finalID[index], starts[index], ends[index]))
            guard let row = matched[index].first else { continue }
            let newDay = localDay(starts[index])
            days[row.id] = newDay
            let absorbed = matched[index].count > 1
            let split = splitParents.contains(row.id)
            if (split && row.bookmarked) || matched[index].dropFirst().contains(where: \.bookmarked) {
                try db.execute(sql: "UPDATE conversation SET bookmark_override=1 WHERE id=? AND bookmark_override IS NOT 1", arguments: [row.id])
            }
            // IMP1: a joined conversation matters when any piece of it did; a noise mark never spreads to what it joins.
            if matched[index].dropFirst().contains(where: { $0.ownerSignal == ConversationImportance.matters }) {
                try ConversationImportance.raise(db, conversation: row.id)
            }
            let added = changes.contains { change in
                change.kind == "added" && group.contains { $0.segmentID == change.segmentID && $0.start >= change.start && $0.start <= change.end }
            }
            let words = changes.contains { change in
                change.kind == "replaced" && change.wordsChanged && group.contains { $0.segmentID == change.segmentID && $0.start < change.end && $0.end > change.start }
            }
            // Lost membership: a removal window met the old span of a row this group continues or absorbs.
            let removed = removals.contains { window in matched[index].contains { $0.start <= window.hi && window.lo <= $0.end } }
            let setChanged = absorbed || split || added || removed
            let spanChanged = row.start != starts[index] || row.end != ends[index]
            let hasRecap = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)
                """, arguments: [String(row.id)]) ?? false
            let speech = Self.speechDuration(group, from: starts[index], to: ends[index])
            let recapSpeech = try Int64.fetchOne(db, sql: "SELECT recap_speech_ms FROM conversation WHERE id=?", arguments: [row.id]) ?? speech
            let growth = max(0, speech - recapSpeech)
            let protectedEnd = context.publishedEnds[row.id]
            let tailShortened = protectedEnd.map { $0 <= ends[index] && ends[index] < row.end } ?? false
            // Once written, automatic transcript and grouping signals never rewrite a recap.
            // Manual boundaries are the sole structural exception and are already represented by
            // the adjustment ledger consumed by adjustedGroups.
            // SPL1: the conversation whose reply just cut it in one read keeps the recap that reply
            // wrote (narrowed to its own part), even inside an owner's earlier Separate.
            let manualStructural = try hasRecap && (removed || (!tailShortened && row.id != writtenSplit && (absorbed || split) && (Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE origin='manual' AND kind!='ambient'
                  AND COALESCE(end_time,at_time,?)>=? AND COALESCE(start_time,at_time,?)<=?)
                """, arguments: [row.end, row.start, row.start, row.end]) ?? false)))
            let bump = row.state == "closed" && (!hasRecap && (setChanged || spanChanged || words) || manualStructural)
            if spanChanged || row.day != newDay || bump {
                try db.execute(sql: "UPDATE conversation SET start_time=?,end_time=?,day=?,transcript_rev=transcript_rev+? WHERE id=?", arguments: [starts[index], ends[index], newDay, bump ? 1 : 0, row.id])
            }
            if row.day != newDay { context.days.insert(row.day); context.days.insert(newDay) }
            if setChanged && (!hasRecap || manualStructural) {
                // A group change clears derived text (R58). An owner-edited summary stays;
                // its untouched fields refresh when the new extraction applies.
                // The span before this pass's UPDATE above: the saved recap still covers all of it.
                if hasRecap { try RecapVersionStore.saveBeforeRemoving(db, conversationID: row.id, span: (row.start, row.end)) }
                // The owner's Separate: each part gets its own recap from its own lines. Owner-edited
                // fields described the whole card, so they go too; the whole recap is kept in Versions above.
                // Only for an active Separate inside this row's old span that no later Combine joined
                // again, and that starts a group of this pass there (moved to its chunk's start when
                // that chunk can't be cut by words): Forget, Combine, Undo and older owner adjustments
                // keep owner-edited fields, as does a later split of a half an older cut moved into.
                let ownerSeparated = try split && Int64.fetchAll(db, sql: """
                    SELECT s.at_time FROM conversation_adjustment s
                      WHERE s.kind='split' AND s.origin='manual' AND s.undone_at IS NULL AND s.at_time>? AND s.at_time<?
                        AND NOT EXISTS(SELECT 1 FROM conversation_adjustment c WHERE c.kind='combine' AND c.origin='manual'
                                       AND c.undone_at IS NULL AND c.id>s.id AND c.start_time<=s.at_time AND c.end_time>=s.at_time)
                    """, arguments: [row.start, row.end]).contains { cut in
                        let point = snapped[cut] ?? cut
                        return row.start < point && point < row.end && starts.contains(point)
                    }
                try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=? AND (? OR (title_owner_edited=0 AND gist_owner_edited=0 AND sections_owner_edited=0))", arguments: [String(row.id), ownerSeparated])
                if db.changesCount > 0 || row.state == "closed" { context.days.insert(row.day); context.days.insert(newDay) }
            }
            if bump {
                try queueExtract(db, conversationID: row.id, rev: row.rev + 1, reason: setChanged ? "late_audio" : "transcript_replaced", ownerRequested: manualStructural)
                context.days.insert(row.day); context.days.insert(newDay)
            }
            if hasRecap, let protectedEnd, tailShortened, !manualStructural {
                // Correct legacy pre-fold coverage when the old card is shortened at a proven boundary.
                try db.execute(sql: """
                    UPDATE summary SET coverage_start=?,coverage_end=? WHERE scope='conversation' AND scope_key=?
                      AND coverage_end>?
                    """, arguments: [row.start, protectedEnd, String(row.id), protectedEnd])
            }
            let hasTail = protectedEnd.map { ends[index] > $0 } ?? false
            if hasRecap && (growth > 0 || words || tailShortened || hasTail) {
                let old = try String.fetchOne(db, sql: "SELECT update_hint FROM conversation WHERE id=?", arguments: [row.id])
                var hint = Self.hint(old)
                if protectedEnd != nil {
                    hint[Self.publishedTailAnchor] = hasTail ? protectedEnd : nil
                    hint.removeValue(forKey: Self.publishedTailNeedsRegroup)
                    if !hasTail { hint.removeValue(forKey: Self.publishedTailSeen) }
                    else if spanChanged || hint[Self.publishedTailSeen] == nil { hint[Self.publishedTailSeen] = now() }
                }
                if tailShortened && !manualStructural {
                    hint["added_speech_ms"] = growth > 0 ? growth : nil
                    if growth == 0 { hint.removeValue(forKey: "regrouped") }
                    context.days.insert(row.day); context.days.insert(newDay)
                } else {
                    hint["added_speech_ms"] = max(hint["added_speech_ms"] as? Int64 ?? 0, growth)
                }
                let recoveredFailure = try words && (changes.contains { change in
                    guard change.kind == "replaced", change.wordsChanged,
                          group.contains(where: { $0.segmentID == change.segmentID }) else { return false }
                    // LCL2: Cloud's transcript of audio this iPhone wrote while offline is a better
                    // transcript too; the written recap stays and is offered for Update.
                    let sql = "SELECT EXISTS(SELECT 1 FROM transcript_run WHERE segment_id=? AND state='failed') OR EXISTS(SELECT 1 FROM cloud_offline_retry WHERE segment_id=? AND state='replaced')"
                    return try Bool.fetchOne(db, sql: sql, arguments: [change.segmentID, change.segmentID]) ?? false
                })
                if recoveredFailure { hint["transcript_improved"] = true }
                let data = try JSONSerialization.data(withJSONObject: hint, options: [.sortedKeys])
                try db.execute(sql: "UPDATE conversation SET update_hint=? WHERE id=?", arguments: [hint.isEmpty ? nil : String(decoding: data, as: UTF8.self), row.id])
            }
            var carried: ConvRow?
            for other in matched[index].dropFirst() {
                if try retire(db, row: other, into: row.id, context: &context) { carried = other }
                mergedInto[other.id] = row.id
            }
            // REG1: an automatic regroup keeps the card's published recap (write-once above), but
            // the card now holds conversation that recap was never written for. Record the span it
            // covers and offer Update recap; the owner decides whether to pay for the rewrite.
            let covered: (start: Int64, end: Int64)? = hasRecap ? (start: row.start, end: row.end) : carried.map { (start: $0.start, end: $0.end) }
            if absorbed, !manualStructural, let covered {
                try Self.markRecapPartial(db, conversationID: row.id, covered: covered)
            }
        }

        // A row left with no chunk is merged into the continuing row nearest before it, or after
        // it when none is before; the first resolved result stays with the row if there is none.
        let candidates = groups.indices.filter { !matched[$0].isEmpty }.map { (start: starts[$0], id: finalID[$0]) }
        let anyRow = groups.indices.map { (start: starts[$0], id: finalID[$0]) }
        for orphan in orphans {
            let published = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(orphan.id)]) ?? false
            let ownerRemoved = removals.contains { orphan.start <= $0.hi && $0.lo <= orphan.end }
            // A replacement engine can decide that a whole segment is silence. That must not
            // retire a published card; only Forget's same-segment removal window is structural.
            if published && !ownerRemoved { continue }
            func pick(_ list: [(start: Int64, id: Int64)]) -> Int64? {
                list.last(where: { $0.start <= orphan.start })?.id ?? list.first?.id
            }
            guard let target = pick(candidates) ?? pick(anyRow) else { continue }
            try retire(db, row: orphan, into: target, context: &context)
            mergedInto[orphan.id] = target
        }

        try ConversationHints.link(db, spans: finalSpans)

        let moved = try Self.reassignItems(db, rowIDs: rows.map(\.id), groups: groups, finalIDs: finalID, mergedInto: mergedInto)
        for id in moved {
            if let day = days[id] { context.days.insert(day) }
        }
    }

    /// Follow the earliest source's actual chunk piece, not the overall span of an overlapping card.
    /// Missing or ambiguous sources keep their owner (or follow it into the row it merged into).
    private static func reassignItems(_ db: Database, rowIDs: [Int64], groups: [[Chunk]], finalIDs: [Int64],
                                      mergedInto: [Int64: Int64]) throws -> Set<Int64> {
        guard !rowIDs.isEmpty else { return [] }
        let marks = rowIDs.map { _ in "?" }.joined(separator: ",")
        let sources = try Row.fetchAll(db, sql: """
            SELECT i.id,i.conversation_id,s.segment_id,s.start_time
            FROM item i LEFT JOIN item_source s ON s.item_id=i.id AND s.start_time=(
                SELECT MIN(origin.start_time) FROM item_source origin WHERE origin.item_id=i.id
            )
            WHERE i.conversation_id IN (\(marks))
            """, arguments: StatementArguments(rowIDs))
        guard !sources.isEmpty else { return [] }
        var pieces: [Int64: [(id: Int64, start: Int64, end: Int64)]] = [:]
        for (group, id) in zip(groups, finalIDs) {
            for chunk in group { pieces[chunk.segmentID, default: []].append((id, chunk.start, chunk.end)) }
        }
        var moved = Set<Int64>()
        for (item, earliest) in Dictionary(grouping: sources, by: { $0["id"] as Int64 }) {
            let owner: Int64 = earliest[0]["conversation_id"]
            let resolved = earliest.compactMap { source -> Int64? in
                guard let segment: Int64 = source["segment_id"], let start: Int64 = source["start_time"] else { return nil }
                // An end is exclusive: a source at the exact cut belongs to the piece starting there.
                var owners = Set<Int64>()
                for piece in pieces[segment] ?? [] where piece.start == start || (piece.start < start && start < piece.end) {
                    owners.insert(piece.id)
                }
                return owners.count == 1 ? owners.first : nil
            }
            let owners = Set(resolved)
            // Tied sources must all agree; dropping a stale source would make an uncertain move look certain.
            let sourceOwner = resolved.count == earliest.count && owners.count == 1 ? owners.first : nil
            let target = sourceOwner ?? mergedInto[owner] ?? owner
            guard target != owner else { continue }
            try db.execute(sql: "UPDATE item SET conversation_id=? WHERE id=?", arguments: [target, item])
            moved.insert(owner)
            moved.insert(target)
        }
        return moved
    }

    /// Marks a row `merged` into another (flow 1, identity). Automatic regrouping carries a
    /// written recap to an unrecapped successor; an owner Combine/Separate deliberately clears
    /// it so the requested structural rewrite can run. Items, people, and topics follow the row.
    /// Returns true when it carried this row's recap to the target.
    @discardableResult
    private func retire(_ db: Database, row: ConvRow, into target: Int64, context: inout Context) throws -> Bool {
        var carried = false
        let id = String(row.id)
        try CollectionsStore.copyMembership(db, from: row.id, to: target)
        try CollectionsStore.clearMembership(db, conversation: row.id)
        if row.bookmarked {
            try db.execute(sql: "UPDATE conversation SET bookmark_override=1 WHERE id=? AND bookmark_override IS NOT 1", arguments: [target])
        }
        if row.ownerSignal == ConversationImportance.matters { try ConversationImportance.raise(db, conversation: target) }
        try db.execute(sql: "UPDATE conversation SET state='merged', merged_into=?, calendar_event_id=NULL WHERE id=?", arguments: [target, row.id])
        let ownerStructural = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE origin='manual' AND kind!='ambient'
              AND COALESCE(end_time,at_time,?)>=? AND COALESCE(start_time,at_time,?)<=?)
            """, arguments: [row.end, row.start, row.start, row.end]) ?? false
        let targetHasRecap = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(target)]) ?? false
        if !ownerStructural && !targetHasRecap {
            try db.execute(sql: "UPDATE summary SET scope_key=? WHERE scope='conversation' AND scope_key=?", arguments: [String(target), id])
            if db.changesCount > 0 {
                carried = true
                // The carried recap now belongs to the target. An automatic extraction queued for
                // the target earlier in this pass (its group changed) must not overwrite it.
                let automatic = "kind='extract' AND target=? AND reason NOT IN ('improve','owner_update','combined')"
                try db.execute(sql: "UPDATE job SET desired=0 WHERE " + automatic + " AND state!='done'", arguments: [String(target)])
                try ExtractionJobs.supersedeUnsent(db, where: automatic, arguments: [String(target)], now: now())
            }
        } else {
            try RecapVersionStore.saveBeforeRemoving(db, conversationID: row.id, span: (row.start, row.end))
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [id])
        }
        let stamp = now()
        try db.execute(sql: "UPDATE job SET desired=0 WHERE kind='extract' AND target=? AND state!='done'", arguments: [id])
        try ExtractionJobs.supersedeUnsent(db, where: "kind='extract' AND target=?", arguments: [id], now: stamp)
        try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id,owner_added) SELECT ?,person_id,run_id,owner_added FROM conversation_person WHERE conversation_id=?", arguments: [target, row.id])
        // PPL4: a person the owner or Claude added stays theirs in the combined conversation.
        try db.execute(sql: "UPDATE conversation_person SET owner_added=1 WHERE conversation_id=? AND owner_added=0 AND person_id IN (SELECT person_id FROM conversation_person WHERE conversation_id=? AND owner_added=1)", arguments: [target, row.id])
        try db.execute(sql: "DELETE FROM conversation_person WHERE conversation_id=?", arguments: [row.id])
        try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) SELECT ?,thread_id,run_id FROM conversation_thread WHERE conversation_id=?", arguments: [target, row.id])
        try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=?", arguments: [row.id])
        // PT1a: the owner's topic moves follow the conversation into the one that absorbed it.
        try db.execute(sql: "INSERT OR IGNORE INTO topic_membership(conversation_id,thread_id,state,at) SELECT ?,thread_id,state,at FROM topic_membership WHERE conversation_id=?", arguments: [target, row.id])
        try db.execute(sql: "DELETE FROM topic_membership WHERE conversation_id=?", arguments: [row.id])
        context.days.insert(row.day)
        return carried
    }

    /// REG1: the card's recap now covers only part of it. `covered` is the span the recap was written
    /// for; a coverage already recorded (an earlier regroup, a Restore) is kept. The `regrouped` hint
    /// shows the Update recap offer; nothing is queued, and an owner Update clears both.
    private static func markRecapPartial(_ db: Database, conversationID: Int64, covered: (start: Int64, end: Int64)) throws {
        try db.execute(sql: """
            UPDATE summary SET coverage_start=COALESCE(coverage_start,?),coverage_end=COALESCE(coverage_end,?)
            WHERE scope='conversation' AND scope_key=?
            """, arguments: [covered.start, covered.end, String(conversationID)])
        let old = try String.fetchOne(db, sql: "SELECT update_hint FROM conversation WHERE id=?", arguments: [conversationID])
        var hint = Self.hint(old)
        hint["regrouped"] = true
        let data = try JSONSerialization.data(withJSONObject: hint, options: [.sortedKeys])
        try db.execute(sql: "UPDATE conversation SET update_hint=? WHERE id=?", arguments: [String(decoding: data, as: UTF8.self), conversationID])
    }

    private static func hint(_ raw: String?) -> [String: Any] {
        (raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }) ?? [:]
    }

    // MARK: - Closing and jobs

    /// R3: an open conversation closes when its last line ended at least 120 s before
    /// `coverage()`, or before now when `coverage()` is nil. Closing queues its first extraction.
    /// SET1 replaces the 120 s with the settle rule (`ConversationRules.Settle`): a settled chain
    /// is checked by the brief pre-filter first, so hidden noise never reaches the upgrade, and a
    /// visible conversation stays open until its eligible segment upgrades finish; then it
    /// closes and its one extraction is queued.
    private func close(_ db: Database, coverage: Int64?, now: Int64, context: inout Context) throws {
        let heatCost = HeatActivity.begin()
        defer { HeatActivity.end("conversation_close", heatCost, scheduleFlush: false) }
        let backlog = try Row.fetchOne(db, sql: "SELECT first_seen,tail_from,rest_until FROM pendant_backlog WHERE id=1")
        let restUntil: Int64? = backlog?["rest_until"]
        // The rest's pull may set first_seen too. Its bounded tail, not a global hold, governs those closes.
        if restUntil == nil, let firstSeen: Int64 = backlog?["first_seen"],
           now - firstSeen < Self.pendantBacklogMaximum {
            CloseTiming.note { try CloseTiming.held(db, "pendant_backlog age_s=\(max(0, now - firstSeen) / 1000)", now: now) }
            return
        }
        let unclamped = coverage ?? now
        var limit = unclamped, tailAge: Int64?
        // The last seconds of audio may still be on the pendant. Close only against what the phone holds (the last ring
        // INFO whose audio it has persisted), so speech recorded after it joins the open conversation instead of
        // reopening a closed one. A normal tail expires after two hours; a rest uses its own persisted deadline.
        if let tail: Int64 = backlog?["tail_from"], tail <= now, tail < limit,
           restUntil.map({ now < $0 }) ?? (now - tail <= Self.pendantTailMaximum) {
            limit = tail; tailAge = now - tail
        }
        // Log only: the tail kept a conversation open that would close against `coverage ?? now` in this drain.
        func heldByTail() { if let tailAge { CloseTiming.note { try CloseTiming.held(db, "pendant_tail age_s=\(tailAge / 1000)", now: now) } } }
        if let settle = tuning.settle {
            let aim = settle.aim()
            let knownEndSettleLimit = restUntil != nil && tailAge != nil ? unclamped : nil
            let chains = try ConversationRules.settledChains(db, limit: limit, settle: settle, knownEndSettleLimit: knownEndSettleLimit)
            if tailAge != nil {
                CloseTiming.note {
                    let closing = Set(chains.flatMap(\.ids))
                    let wouldClose = try ConversationRules.settledChains(db, limit: unclamped, settle: settle)
                    if wouldClose.contains(where: { chain in chain.ids.contains { !closing.contains($0) } }) { heldByTail() }
                }
            }
            // Log only: conversations that would close against now but not against transcription coverage.
            if let coverage, coverage < now {
                CloseTiming.note {
                    let atCoverage = tailAge == nil ? Set(chains.flatMap(\.ids))
                        : Set(try ConversationRules.settledChains(db, limit: unclamped, settle: settle).flatMap(\.ids))
                    for chain in try ConversationRules.settledChains(db, limit: now, settle: settle) {
                        for id in chain.ids where !atCoverage.contains(id) { try CloseTiming.heldByCoverage(db, conversation: id, now: now) }
                    }
                }
            }
            for chain in chains {
                for id in chain.ids {
                    guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,transcript_rev,ambient FROM conversation WHERE id=? AND state='open'", arguments: [id]) else { continue }
                    let brief = try tuning.brief.map { try ConversationOperations.prefilter(db, conversation: id, brief: $0, now: now, store: store) } ?? false
                    if !brief, !(row["ambient"] as Bool),
                       try TranscriptionUpgradeQueue.pending(db, start: row["start_time"], end: row["end_time"], aim: aim) {
                        CloseTiming.note { try CloseTiming.held(db, "upgrade_pending id=\(id) end_lag_s=\(max(0, now - (row["end_time"] as Int64)) / 1000)", now: now) }
                        continue
                    }
                    try RuleProcessingIntervals.endConversation(db, end: row["end_time"])
                    try db.execute(sql: "UPDATE conversation SET state='closed' WHERE id=?", arguments: [id])
                    try queueExtract(db, conversationID: id, rev: row["transcript_rev"], reason: "new")
                    CloseTiming.note { try CloseTiming.closed(db, id: id, end: row["end_time"], limit: limit, now: now) }
                    let speech = try Self.speechDuration(db, from: row["start_time"], to: row["end_time"])
                    try db.execute(sql: "UPDATE conversation SET automatic_extractions=1,recap_speech_ms=? WHERE id=?", arguments: [speech, id])
                    if let day = try String.fetchOne(db, sql: "SELECT day FROM conversation WHERE id=?", arguments: [id]) { context.days.insert(day) }
                }
            }
            return
        }
        for row in try Row.fetchAll(db, sql: "SELECT id,end_time,transcript_rev FROM conversation WHERE state='open' AND import_id IS NULL ORDER BY start_time,id") {
            let end: Int64 = row["end_time"]
            guard end + Self.gap <= limit else {
                if end + Self.gap <= unclamped { heldByTail() }
                if let coverage, coverage < now, end + Self.gap <= now, end + Self.gap > coverage {
                    CloseTiming.note { try CloseTiming.heldByCoverage(db, conversation: row["id"], now: now) }
                }
                continue
            }
            try RuleProcessingIntervals.endConversation(db, end: end)
            try db.execute(sql: "UPDATE conversation SET state='closed' WHERE id=?", arguments: [row["id"] as Int64])
            try queueExtract(db, conversationID: row["id"], rev: row["transcript_rev"], reason: "new")
            let id: Int64 = row["id"]
            CloseTiming.note { try CloseTiming.closed(db, id: id, end: end, limit: limit, now: now) }
            let conversation = try Row.fetchOne(db, sql: "SELECT start_time,end_time,day FROM conversation WHERE id=?", arguments: [id])!
            let speech = try Self.speechDuration(db, from: conversation["start_time"], to: conversation["end_time"])
            try db.execute(sql: "UPDATE conversation SET automatic_extractions=1,recap_speech_ms=? WHERE id=?", arguments: [speech, id])
            context.days.insert(conversation["day"])
        }
    }

    /// Flow 5: the job key makes this idempotent. A finished key does nothing; a superseded or
    /// failed one returns to `queued`; a new key becomes the target's desired generation and
    /// every other unfinished generation of the target stops being desired.
    /// Shared with P6's settings change (`ExtractionJobs.queue`), so both supersede whole generations.
    /// BAR1 audit: with no length filter, a hide an earlier build's length filter recorded (origin
    /// `signal`, reason `brief`, no NC1 features) would otherwise stand forever, with no recap.
    /// Show it again, as the filter itself did once speech grew, and queue its first recap. The
    /// owner's own decision and any content classification (model, device, NC1) are untouched.
    private func showLengthOnlyHides(_ db: Database, now current: Int64, context: inout Context) throws {
        guard tuning.brief == nil else { return }
        let candidates = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,state,run_id,transcript_rev,day FROM conversation WHERE ambient=1 AND hidden_reason='brief' AND import_id IS NULL AND state!='merged' ORDER BY start_time,id")
        var shown: [Row] = []
        for row in candidates {
            let start: Int64 = row["start_time"]
            let active = try Row.fetchAll(db, sql: "SELECT origin,value,reason,nc1_features FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) AND undone_at IS NULL ORDER BY id", arguments: [start, start, start])
            guard !active.contains(where: { ($0["origin"] as String) == "manual" }), let latest = active.last,
                  (latest["origin"] as String) == "signal", (latest["value"] as Int?) == 1,
                  (latest["reason"] as String?) == ConversationRules.Reason.brief.rawValue,
                  (latest["nc1_features"] as String?) == nil else { continue }
            try db.execute(sql: """
                INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at)
                VALUES('ambient','signal',?,?,0,1,NULL,?)
                """, arguments: [start, row["end_time"] as Int64, current])
            shown.append(row)
        }
        guard !shown.isEmpty else { return }
        try ConversationOperations.applyAmbient(db)
        for row in shown {
            context.days.insert(row["day"])
            let target = String(row["id"] as Int64)
            // Open ones close and queue through `close` as usual; a closed one never had its recap.
            guard (row["state"] as String) == "closed", (row["run_id"] as Int64?) == nil,
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND desired=1 AND state!='superseded')", arguments: [target]) == false else { continue }
            try queueExtract(db, conversationID: row["id"], rev: row["transcript_rev"], reason: "new")
        }
    }

    /// R173's pre-filter runs first: a brief pendant candidate is hidden and gets no model call.
    private func queueExtract(_ db: Database, conversationID: Int64, rev: Int64, reason: String, ownerRequested: Bool = false) throws {
        if try Bool.fetchOne(db, sql: "SELECT i.local_only FROM outside_import i JOIN conversation c ON c.import_id=i.id WHERE c.id=?", arguments: [conversationID]) == true { return }
        if let brief = tuning.brief, try ConversationOperations.prefilter(db, conversation: conversationID, brief: brief, now: now(), store: store) { return }
        if try ConversationOperations.learnedPrefilter(db, conversation: conversationID, store: store, now: now()) { return }
        try ExtractionJobs.queue(db, target: String(conversationID), rev: rev, reason: reason, settings: settings(), now: now(), ownerRequested: ownerRequested)
    }

    /// R173 step 3: once after install, at the first drain (foreground, or the charger's catch-up),
    /// regroup under the new rules and queue every closed pendant conversation of today and the 7
    /// days before it under the current prompt. Owner decisions are in the ledger and replay;
    /// owner-kept and dropped items go in as KEEP and DROPPED.
    private func reprocessOnce(_ db: Database, now current: Int64, context: inout Context) throws {
        guard try Int.fetchOne(db, sql: "PRAGMA user_version") == ConversationRules.reprocessPending else { return }
        try recompute(db, spans: [.everything], changes: [], context: &context)
        let first = localDay(current - Int64(ConversationRules.reprocessDays) * 86_400_000)
        // Not the ones the owner hid: no recap was wanted.
        for row in try Row.fetchAll(db, sql: """
            SELECT c.id,c.transcript_rev FROM conversation c WHERE c.state='closed' AND c.import_id IS NULL AND c.day>=?
              AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT))
              AND NOT EXISTS(SELECT 1 FROM conversation_adjustment a WHERE a.kind='ambient' AND a.origin='manual' AND a.undone_at IS NULL
                             AND a.value=1 AND \(ConversationRules.ambientCovers("c.start_time", decision: "a"))
                             AND a.id=(SELECT MAX(b.id) FROM conversation_adjustment b WHERE b.kind='ambient' AND b.origin='manual' AND b.undone_at IS NULL
                                       AND \(ConversationRules.ambientCovers("c.start_time", decision: "b"))))
            ORDER BY c.start_time,c.id
            """, arguments: [first]) {
            try queueExtract(db, conversationID: row["id"], rev: row["transcript_rev"], reason: "stale")
        }
        try db.execute(sql: "PRAGMA user_version = 0")
    }

    // MARK: - Import lanes (IM3)

    /// One outbox row of an import's segment: only which import, the kind and whether words changed.
    private struct ImportChange { let importID: Int64; let kind: String; let wordsChanged: Bool }

    /// IR1: an import is exactly one conversation, never split, joined, retired or given a place;
    /// nothing here touches a pendant row. Runs after the pendant close, in the drain's transaction.
    private func importLanes(_ db: Database, changes: [ImportChange], context: inout Context) throws {
        try buildImportLanes(db, context: &context)
        // (b) After close an import mirrors the pendant rules: `added` bumps, clears the summary
        // (R58) and queues `late_audio`; changed words bump and queue `transcript_replaced` (batch
        // route, R8); a replacement with no word change does nothing. Any other kind (P10 refuses
        // Forget on imports) is treated as changed words. Open rows wait for close; rows of an
        // import with no conversation go with the outbox delete, since (a) reads `outside_import`.
        var added = Set<Int64>(), replaced = Set<Int64>()
        for change in changes {
            if change.kind == "added" { added.insert(change.importID) }
            else if change.kind != "replaced" || change.wordsChanged { replaced.insert(change.importID) }
        }
        for importID in added.union(replaced).sorted() {
            guard let row = try Row.fetchOne(db, sql: "SELECT id,day,transcript_rev FROM conversation WHERE import_id=? AND state='closed'", arguments: [importID]) else { continue }
            let id: Int64 = row["id"], rev = (row["transcript_rev"] as Int64) + 1
            try db.execute(sql: "UPDATE conversation SET transcript_rev=? WHERE id=?", arguments: [rev, id])
            let hasRecap = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(id)]) ?? false
            if added.contains(importID) && !hasRecap {
                try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=? AND title_owner_edited=0 AND gist_owner_edited=0 AND sections_owner_edited=0", arguments: [String(id)])
                context.days.insert(row["day"])
            }
            try queueExtract(db, conversationID: id, rev: rev, reason: added.contains(importID) ? "late_audio" : "transcript_replaced")
        }
        // (c) C2, IR4: closes when the import is text, or when every one of its segments is sealed (a
        // missing progress row is unsealed, as in `recapSnapshot`); never by `coverage()`. Closing
        // queues `import`; an import with no chunk (no speech) closes with no job.
        for row in try Row.fetchAll(db, sql: """
            SELECT c.id,c.transcript_rev,
              EXISTS(SELECT 1 FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE s.import_id=i.id) AS spoken
            FROM conversation c JOIN outside_import i ON i.id=c.import_id
            WHERE c.state='open' AND i.state='ready' AND (i.kind='text' OR NOT EXISTS(
              SELECT 1 FROM segment s LEFT JOIN transcription_progress p ON p.segment_id=s.id WHERE s.import_id=i.id AND COALESCE(p.sealed,0)=0))
            ORDER BY c.start_time,c.id
            """) {
            try db.execute(sql: "UPDATE conversation SET state='closed' WHERE id=?", arguments: [row["id"] as Int64])
            if row["spoken"] as Bool { try queueExtract(db, conversationID: row["id"], rev: row["transcript_rev"], reason: "import") }
        }
    }

    /// (a) One conversation for each `ready` import that has none, from `outside_import` itself, so
    /// it is also the first-run backfill (an import with no speech has no outbox row). The span is
    /// `recorded_at` plus the duration; never a place.
    private func buildImportLanes(_ db: Database, context: inout Context) throws {
        for row in try Row.fetchAll(db, sql: """
            SELECT i.id,i.recorded_at,MAX(0,COALESCE(i.duration_ms,0)) AS duration FROM outside_import i
            WHERE i.state='ready' AND NOT EXISTS(SELECT 1 FROM conversation c WHERE c.import_id=i.id) ORDER BY i.id
            """) {
            let start: Int64 = row["recorded_at"], day = localDay(start)
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev,import_id) VALUES(?,?,?,'open',0,?)",
                           arguments: [start, start + (row["duration"] as Int64), day, row["id"] as Int64])
            context.days.insert(day)
        }
    }

    // MARK: - Day

    /// The local date of a time in the phone's current time zone (R50).
    private func localDay(_ milliseconds: Int64) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }
}

/// Log-only timing for conversation ending, in the capture log (`connection_event`), so a report like "it never
/// closed" or "the recap took hours" can be answered from the phone's data. Nothing reads these lines; they change no
/// decision. Lines carry ids and lags in seconds, never transcript words or absolute audio times.
///
/// - `conversation_closed`: once per close, `id`, how long ago its last line ended (`end_lag_s`) and how far
///   transcription had reached (`coverage_lag_s`). Queued, sent and stored are already in `job.created_at`,
///   `job_attempt.started_at` and `job_attempt.ended_at`.
/// - `conversation_close_held`: why a drain closed nothing it otherwise could, at most one line per reason every
///   `heldEvery` ms, so a hold that lasts all day costs a few lines an hour: `pendant_backlog age_s=` (the hold),
///   `upgrade_pending id= end_lag_s=`, and `pendant_tail age_s=` (closing against the pendant's tail, the last INFO
///   whose audio is persisted, kept a conversation open that would close against coverage or now; the age is the
///   tail's), and `coverage id= end_lag_s= segment= age_s=` (transcription coverage is behind the time the conversation
///   would otherwise close; `segment` is the oldest unsealed segment, `none` when no segment row holds coverage, and
///   `age_s` is how long ago it started; at most one line a minute per conversation). `pendant_*` lines carry no conversation time, so Forget keeps them; retention applies to all.
enum CloseTiming {
    static let closedKind = "conversation_closed"
    static let heldKind = "conversation_close_held"
    static let heldEvery: Int64 = 10 * 60 * 1000
    /// `coverage` holds repeat per conversation, so they log more often than the other reasons.
    static let coverageHeldEvery: Int64 = 60 * 1000
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Conversations")

    /// Runs log-only work inside the close transaction. These lines explain closes; they never decide one, so a failed
    /// line (or a failed log-only query) is dropped and the drain's closes and their first recaps still commit.
    static func note(_ body: () throws -> Void) {
        do { try body() } catch { log.info("close timing line not saved: \(String(describing: type(of: error)), privacy: .public)") }
    }

    /// Phone-local like the `boundary_shadow` lines and kept as long (`BoundaryObservation.retention`). A line's time
    /// less its `end_lag_s` is a conversation's end, so Forget deletes the lines whose end falls within 15 minutes of a
    /// forgotten range (the margin `BoundaryObservation.migrate` uses), from whichever path writes the range.
    static func migrate(_ db: Database) throws {
        let end = "(CAST(round(time*1000) AS INTEGER)-1000*CAST(substr(detail,instr(detail,' end_lag_s=')+11) AS INTEGER))"
        let forgetLines = """
            DELETE FROM connection_event WHERE kind IN ('\(closedKind)','\(heldKind)') AND instr(detail,' end_lag_s=')>0
              AND \(end)>=new.start_time-900000 AND \(end)<new.end_time+900000;
            """
        try db.execute(sql: """
            CREATE TRIGGER close_timing_forget_ai AFTER INSERT ON forgotten_range BEGIN
              \(forgetLines)
            END;
            CREATE TRIGGER close_timing_forget_au AFTER UPDATE OF start_time,end_time ON forgotten_range BEGIN
              \(forgetLines)
            END;
            """)
    }

    /// Deletes phone-local diagnostic lines older than the retention; at every launch, with the shadow log's
    /// (`BoundaryShadow.prune`).
    static func prune(_ db: Database, now: Int64) throws {
        try db.execute(sql: "DELETE FROM connection_event WHERE kind IN (?,?,?,?) AND time<?",
                       arguments: [closedKind, heldKind, "notification_presented", "notification_scheduled",
                                   Double(now - BoundaryObservation.retention) / 1000])
    }

    /// A close held because transcription coverage is behind: the oldest unsealed segment and its age. Segment times
    /// are seconds, conversation and `now` times are ms. At most one line per conversation every `coverageHeldEvery`.
    static func heldByCoverage(_ db: Database, conversation id: Int64, now: Int64) throws {
        let prefix = "coverage id=\(id) "
        let last = try Double.fetchOne(db, sql: "SELECT max(time) FROM connection_event WHERE kind=? AND substr(detail,1,?)=?",
                                       arguments: [heldKind, prefix.count, prefix])
        if let last, Int64((last * 1000).rounded()) > now - coverageHeldEvery, Int64((last * 1000).rounded()) <= now { return }
        let endLag = try Int64.fetchOne(db, sql: "SELECT end_time FROM conversation WHERE id=?", arguments: [id]).map { max(0, now - $0) / 1000 } ?? 0
        let oldest = try Row.fetchOne(db, sql: """
            SELECT s.id,s.start_time FROM transcription_progress p JOIN segment s ON s.id=p.segment_id
            WHERE p.sealed=0 AND s.import_id IS NULL AND s.audio_path IS NOT NULL ORDER BY s.start_time,s.id LIMIT 1
            """)
        let segment = (oldest?["id"] as Int64?).map(String.init) ?? "none"
        let age = (oldest?["start_time"] as Double?).map { max(0, Int64(Double(now) / 1000 - $0)) } ?? 0
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'unknown')",
                       arguments: [Double(now) / 1000, heldKind, prefix + "end_lag_s=\(endLag) segment=\(segment) age_s=\(age)"])
    }

    static func closed(_ db: Database, id: Int64, end: Int64, limit: Int64, now: Int64) throws {
        let detail = "id=\(id) end_lag_s=\(max(0, now - end) / 1000) coverage_lag_s=\(max(0, now - limit) / 1000)"
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'unknown')",
                       arguments: [Double(now) / 1000, closedKind, detail])
    }

    /// `detail` starts with the reason, a word followed by a space.
    static func held(_ db: Database, _ detail: String, now: Int64) throws {
        let reason = String(detail.prefix { $0 != " " })
        let last = try Double.fetchOne(db, sql: "SELECT max(time) FROM connection_event WHERE kind=? AND substr(detail,1,?)=?",
                                       arguments: [heldKind, reason.count + 1, reason + " "])
        if let last, Int64((last * 1000).rounded()) > now - heldEvery, Int64((last * 1000).rounded()) <= now { return }
        try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'unknown')",
                       arguments: [Double(now) / 1000, heldKind, detail])
    }
}

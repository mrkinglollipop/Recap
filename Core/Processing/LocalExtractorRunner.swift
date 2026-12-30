import Foundation
import GRDB
import Network
import os

/// Flow 7: when the on-device fallback runs, and its apply. One pass at a time, newest
/// conversation first, one conversation at a time, only while the app is in the foreground.
///
/// A conversation is eligible when it is closed, has no run or a device run behind its
/// revision, ended or explicitly requested in the last 48 hours (R127; any age while the "On-device only" switch is
/// one Recap set itself), and either "On-device only" is on (no wait, decision 9) or its cloud job is waiting on the
/// network or a key (decision 5) and it closed more than 10 minutes ago (decision 4). A pass takes at most 10
/// conversations (R127).
///
/// The device result goes through its own apply, in one write transaction, only when the input
/// it read is still current and the conversation still has no run or a device run: a device
/// result never replaces a cloud run (flow 4 step 2), and the cloud result replaces device
/// output through P6's apply, untouched (flow 7, precedence).
actor LocalExtractorRunner {
    /// Decision 4: the cloud gets this long after close before the fallback writes anything.
    static let fallbackDelay: Int64 = 600_000
    /// R127: automatic work is limited to conversations that ended in the last 48 hours.
    static let recencyWindow: Int64 = 48 * 3_600_000
    /// R127: at most this many conversations are run per foreground pass.
    static let maxPerPass = 10
    /// Decision 5: the cloud job's last error codes that let the fallback run. `retry` (a 5xx or
    /// 429), `malformed`, `credits`, `cancelled`, `interrupted`, `model_unavailable` and the rest do not.
    static let qualifyingCodes: Set<String> = ["offline", "transport", "lost", "authentication"]
    /// "Closed at" when a conversation has no extract job: its end plus the close gap (decision 4).
    static let closeGap: Int64 = 120_000

    private let store: ProcessingStore
    private let extractors: [any LocalExtractor]
    private let pauses: ProcessingPausing
    private let isActive: @Sendable () async -> Bool
    private let isOnDeviceOnly: @Sendable () -> Bool
    private let now: () -> Int64
    private let makeUID: () -> String
    /// Decision 6: a conversation whose pass produced nothing or threw is not run again in this
    /// process at the same revision. Keys are `[conversation id, transcript_rev]`.
    private var skipped = Set<[Int64]>()
    private var current: Task<Int, Never>?
    /// Follow-up work invoked only after a successful commit.
    private let applyHook: (Int64) throws -> Void
    private var beforeCommitHook: () throws -> Void = {}
    private var pendingApplyHooks = Set<Int64>()
    private let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "LocalExtractor")

    init(store: ProcessingStore, extractors: [any LocalExtractor], pauses: ProcessingPausing,
         isActive: @escaping @Sendable () async -> Bool, isOnDeviceOnly: @escaping @Sendable () -> Bool,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() },
         applyHook: @escaping (Int64) throws -> Void = { _ in }) {
        self.store = store; self.extractors = extractors; self.pauses = pauses
        self.isActive = isActive; self.isOnDeviceOnly = isOnDeviceOnly; self.now = now; self.makeUID = makeUID
        self.applyHook = applyHook
    }

    func setBeforeCommitHook(_ hook: @escaping () throws -> Void) { beforeCommitHook = hook }
    var isRunning: Bool { current != nil }

    /// One pass. A start while a pass runs does nothing and returns 0. Returns how many
    /// conversations were applied. Cancelling the caller's task, or `cancelPass()`, stops the
    /// pass: the conversation in flight applies nothing; those already applied stay.
    private var deleted = false
    func stopForAccountDeletion() async { deleted = true; await stopPass() }
    @discardableResult
    func pass() async -> Int {
        guard !deleted, current == nil else { return 0 }
        let task = Task { await self.walk() }
        current = task
        let applied = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        current = nil
        return applied
    }

    /// The app left the foreground (the runtime's `didEnterBackground` observer).
    func cancelPass() { current?.cancel() }

    /// P7 fix 1: cancels the running pass, if any, and returns once it has ended. The runtime
    /// calls it before the redo sweep (switch off, network satisfied), so no device result lands
    /// after the sweep has looked: a cancelled pass commits nothing.
    func stopPass() async {
        guard let current else { return }
        current.cancel()
        _ = await current.value
    }

    private func walk() async -> Int {
        retryApplyHooks()
        guard await isActive() else { return 0 }
        // The first available engine, in order; with none, nothing runs and nothing is skipped,
        // and the cloud job stays as it is.
        var chosen: (any LocalExtractor)?
        for extractor in extractors where await extractor.isAvailable() { chosen = extractor; break }
        guard let extractor = chosen, let candidates = try? eligible() else { return 0 }
        var applied = 0, attempted = 0
        for id in candidates {
            guard attempted < Self.maxPerPass, !Task.isCancelled, await isActive() else { break }
            // Nil: it no longer qualifies, or an outbox change is pending (not a reason to skip).
            guard let snapshot = try? read(id) else { continue }
            let key = [id, snapshot.rev]
            guard !skipped.contains(key) else { continue }
            guard let input = try? LocalExtractionInput.build(startTime: snapshot.start, endTime: snapshot.end, timeZone: store.timeZone,
                                                              lines: snapshot.lines, template: snapshot.template, isTextImport: snapshot.isTextImport),
                  !input.lines.isEmpty else { skipped.insert(key); continue }
            attempted += 1
            let output: LocalExtractionOutput?
            // Whether asking again could not help: the model answered with nothing, or cannot take these words.
            var cannotWrite = true
            do { output = try await extractor.extract(input) }
            catch {
                // A cancellation (the app left the foreground) is not a reason to skip.
                if error is CancellationError || Task.isCancelled { break }
                let failure = error as? LocalModelError
                cannotWrite = failure == .refused || failure == .failed("unsupported_language")
                output = nil
            }
            // P7 fix 1: a cancel while the foreground check is suspended is seen after it.
            guard !Task.isCancelled, await isActive(), !Task.isCancelled else { break }
            do {
                switch try apply(snapshot, output, extractor: extractor) {
                case .applied: applied += 1
                case .unusable:
                    if !Task.isCancelled {
                        skipped.insert(key)
                        if cannotWrite { try giveUp(id, rev: snapshot.rev) }
                    }
                case .stale: break
                }
            } catch {
                // A failed write leaves the request eligible for another pass.
            }
        }
        return applied
    }

    /// Apple's model cannot write this one and nothing else may: its waiting job fails, so the card says so and it is
    /// not tried again. New words, or the switch going off (the redo sweep), bring it back.
    private func giveUp(_ id: Int64, rev: Int64) throws {
        guard isOnDeviceOnly() else { return }
        try store.database.queue.write { db in
            try db.execute(sql: """
                UPDATE job SET state='failed',error=?,updated_at=? WHERE kind='extract' AND target=? AND input_rev=?
                  AND desired=1 AND part<=parts AND state IN ('queued','held')
                  AND NOT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=job.target)
                """, arguments: [ExtractionJobs.deviceWriteFailure, now(), String(id), rev])
        }
    }

    // MARK: - Eligibility (flow 7, decisions 4, 5 and 9, R127)

    /// R127 keeps the device writer to recent conversations: it stood in for a cloud writer, and nothing it writes is
    /// redone. Where Recap set the switch itself there is no other writer, so age does not limit it.
    private func recentSince(_ db: Database, now stamp: Int64) throws -> Int64 {
        let setByRecap = (try AccountSettings.object(db, forKey: ServerProcessingMode.onDeviceOnlyKey) as? NSNumber)?.intValue == 2
        return setByRecap ? 0 : stamp - Self.recencyWindow
    }

    private static let notGivenUpSQL = """
        NOT EXISTS(SELECT 1 FROM job g WHERE g.kind='extract' AND g.target=CAST(c.id AS TEXT) AND g.input_rev=c.transcript_rev
                   AND g.desired=1 AND g.state='failed' AND g.error IS '\(ExtractionJobs.deviceWriteFailure)')
        """

    /// Eligible conversation ids, newest first.
    func eligible() throws -> [Int64] {
        let stamp = now()
        let onDevice = isOnDeviceOnly()
        return try store.database.queue.read { db in
            let recent = try recentSince(db, now: stamp)
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id FROM conversation c LEFT JOIN run r ON r.id=c.run_id
                WHERE c.state='closed' AND (c.run_id IS NULL OR (r.origin='device' AND r.input_rev<c.transcript_rev))
                  AND \(Self.recentEnoughSQL) AND \(Self.notGivenUpSQL) AND COALESCE(c.hidden_reason,'')!='brief'
                  AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT) AND s.run_id IS NOT c.run_id)
                  AND (NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)) OR \(Self.ownerAskedSQL))
                ORDER BY c.start_time DESC,c.id DESC
                """, arguments: ["recent": recent]).filter { row in
                    // Imports without speech are not candidates either.
                    try hasLines(db, conversation: row["id"])
                }
            if onDevice { return rows.map { $0["id"] } }
            return try rows.filter { row in try RuleProcessingIntervals.conversation(db, id: row["id"]).isKeptPrivate }.map { $0["id"] }
        }
    }

    /// P7 fix 1: the full eligibility of one conversation, read again at its turn (in its read
    /// transaction) and at commit (in its apply transaction), with the switch, the clock and the
    /// pauses read now: closed, no run or a device run behind the revision, recently ended or
    /// requested, and On-device Only is on or a recording rule kept it private. A candidate selected
    /// under rules that no longer hold is neither extracted nor applied.
    private func qualifies(_ db: Database, id: Int64) throws -> Bool {
        let stamp = now()
        let recent = try recentSince(db, now: stamp)
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.state,c.transcript_rev,c.run_id,c.hidden_reason,r.origin,r.input_rev
            FROM conversation c LEFT JOIN run r ON r.id=c.run_id WHERE c.id=:id AND \(Self.recentEnoughSQL) AND \(Self.notGivenUpSQL)
            """, arguments: ["id": id, "recent": recent]) else { return false }
        // R173: the pre-filter's brief exchanges get no model call, on the device either.
        guard (row["hidden_reason"] as String?) != ConversationRules.Reason.brief.rawValue else { return false }
        let rev: Int64 = row["transcript_rev"]
        guard (row["state"] as String) == "closed" else { return false }
        guard try hasLines(db, conversation: id) else { return false }
        if (row["run_id"] as Int64?) != nil {
            guard (row["origin"] as String?) == "device", let input = row["input_rev"] as Int64?, input < rev else { return false }
        }
        // RV3: a recap the owner restored onto a card with no run of its own is the owner's: the
        // device fallback never replaces it (it would overwrite it without keeping a version).
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM summary s JOIN conversation c ON s.scope_key=CAST(c.id AS TEXT)
            WHERE s.scope='conversation' AND c.id=? AND s.run_id IS NOT c.run_id)
            """, arguments: [id]) == false else { return false }
        // Audit 2 (#7): a written recap, the device's own included, is never rewritten on its own
        // (WRITE1). Only an owner's request at this revision (accepting an update hint, a Forget,
        // a Combine) lets the fallback replace it; a bare revision bump (Unlink Calendar, a
        // Claude transcript fix) does not.
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(id)]) == true {
            guard try Bool.fetchOne(db, sql: "SELECT \(Self.ownerAskedSQL) FROM conversation c WHERE c.id=?", arguments: [id]) == true else { return false }
        }
        return try isOnDeviceOnly() || RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate
    }

    /// Whether `c` (a conversation row in the query) has a live extract job at its current revision.
    /// WRITE1 refuses every automatic job once a recap exists, so a job for a recapped conversation
    /// must be requested manually.
    static let ownerAskedSQL = """
        EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(c.id AS TEXT) AND j.desired=1
               AND j.input_rev=c.transcript_rev AND j.state!='superseded'
               AND NOT (j.state='failed' AND j.error IS '\(ExtractionJobs.deviceOwnerUpdateFailure)'))
        """

    /// A recent tap on Update or Retry is fresh work even if the recording itself is older.
    private static let recentEnoughSQL = """
        (c.end_time>=:recent OR EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(c.id AS TEXT)
          AND j.input_rev=c.transcript_rev AND j.desired=1 AND j.part=1 AND j.reason='owner_update'
          AND j.state NOT IN ('superseded','done') AND j.created_at>=:recent))
        """

    /// The cloud job waits on the network or a key, and the conversation closed more than 10
    /// minutes ago. A desired job that is sending, batched or received, or done at this
    /// revision, means the cloud is working or finished.
    private func cloudIsDown(_ db: Database, id: Int64, end: Int64, rev: Int64, now stamp: Int64) throws -> Bool {
        let jobs = try Row.fetchAll(db, sql: "SELECT state,input_rev,provider,model,error FROM job WHERE kind='extract' AND target=? AND desired=1",
                                    arguments: [String(id)])
        if jobs.contains(where: { ["sending", "batched", "received"].contains($0["state"] as String) || (($0["state"] as String) == "done" && ($0["input_rev"] as Int64) >= rev) }) {
            return false
        }
        let down = jobs.contains { job in
            guard ["queued", "failed"].contains(job["state"] as String) else { return false }
            let code = (job["error"] as String?)?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if Self.qualifyingCodes.contains(code) { return true }
            guard let provider = ProcessingProvider(rawValue: job["provider"]) else { return false }
            if case .authentication? = pauses.pause(provider: provider, model: job["model"]) { return true }
            return false
        }
        guard down else { return false }
        let closedAt = try Int64.fetchOne(db, sql: "SELECT MIN(created_at) FROM job WHERE kind='extract' AND target=?", arguments: [String(id)]) ?? (end + Self.closeGap)
        return stamp - closedAt > Self.fallbackDelay
    }

    // MARK: - Read and apply

    private enum ApplyResult { case applied, stale, unusable }

    struct Snapshot {
        let id: Int64, start: Int64, end: Int64, rev: Int64, day: String
        var importID: Int64?
        var isTextImport = false
        let lines: [ProcessingStore.TranscriptLine]
        let forgetRevisions: [Int64: Int64]
        /// TPL-A: the outline frozen at creation; a later cloud upgrade reads the same one.
        var template: String = RecapTemplates.conversationOutline
    }

    /// One read transaction: the conversation, its lines and each segment's forget revision.
    /// Nil when it no longer qualifies (the full rule, read again) or an outbox change for its
    /// span is still pending.
    private func read(_ id: Int64) throws -> Snapshot? {
        try store.database.queue.read { db in
            guard try qualifies(db, id: id), let conv = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=?", arguments: [id]) else { return nil }
            let start: Int64 = conv["start_time"], end: Int64 = conv["end_time"]
            let importID: Int64? = conv["import_id"]
            guard try !Self.outboxPending(db, start: start, end: end, importID: importID),
                  let transcript = try ConversationTranscript.read(db, conversationID: id, store: store) else { return nil }
            let lines = transcript.lines
            var revisions: [Int64: Int64] = [:]
            for segment in Set(lines.map(\.segmentID)) { revisions[segment] = try TranscriptRepository.forgetRevision(in: db, segmentID: segment) }
            return Snapshot(id: id, start: start, end: end, rev: conv["transcript_rev"], day: conv["day"], importID: importID,
                            isTextImport: transcript.source?.kind == .text,
                            lines: lines, forgetRevisions: revisions,
                            template: try RecapTemplates.conversationOutline(db, id: id))
        }
    }

    private func hasLines(_ db: Database, conversation: Int64) throws -> Bool {
        try ConversationTranscript.read(db, conversationID: conversation, store: store)?.lines.isEmpty == false
    }

    private static func outboxPending(_ db: Database, start: Int64, end: Int64, importID: Int64?) throws -> Bool {
        if let importID {
            // Estimated transcript lines can predate the clock shown on the import's card.
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM transcript_change t JOIN segment s ON s.id=t.segment_id WHERE s.import_id=?)
                """, arguments: [importID]) == true
        }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM transcript_change t JOIN segment s ON s.id=t.segment_id
                          WHERE s.import_id IS NULL AND t.start_time<=? AND ?<=t.end_time)
            """, arguments: [end, start]) == true
    }

    /// `ProcessingQueue.normalized`'s rule: lowercase, punctuation and symbols to spaces,
    /// whitespace collapsed.
    static func normalized(_ text: String) -> String {
        let folded = text.lowercased(with: Locale(identifier: "en_US_POSIX"))
        let kept = folded.unicodeScalars.map { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) ? " " : Character($0) }
        return String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The device apply, in one write transaction. Writes nothing unless the conversation is
    /// still closed at the revision read, no outbox row overlaps it, no segment read was
    /// forgotten into since, its lines are the lines sent, and it has no run or a device run.
    /// An unusable result may end a device-only Update without touching the previous recap.
    private func apply(_ snapshot: Snapshot, _ output: LocalExtractionOutput?, extractor: any LocalExtractor) throws -> ApplyResult {
        let stamp = now()
        let recapCost = HeatActivity.begin()
        let diagnosticSettings = recapCost.flatMap { _ in try? ServerFirstRecapPolicy.diagnosticSettings(store.database) }
        var diagnosticPath: ServerFirstRecapPolicy.DiagnosticPath?
        // P7 fix 1: the pass's own task, read from inside the transaction (which may run on the
        // database's queue, where `Task.isCancelled` sees no task). Cancelled: nothing commits.
        let pass = current
        let cancelled = { pass?.isCancelled == true || Task.isCancelled }
        let result = try store.database.queue.write { db -> ApplyResult in
            guard !cancelled(), try qualifies(db, id: snapshot.id) else { return .stale }
            guard let conv = try Row.fetchOne(db, sql: """
                SELECT c.state,c.transcript_rev,c.run_id,c.day,c.start_time,c.end_time,r.origin
                FROM conversation c LEFT JOIN run r ON r.id=c.run_id WHERE c.id=?
                """, arguments: [snapshot.id]),
                  (conv["state"] as String) == "closed", (conv["transcript_rev"] as Int64) == snapshot.rev,
                  (conv["run_id"] as Int64?) == nil || (conv["origin"] as String?) == "device" else { return .stale }
            if try Self.outboxPending(db, start: snapshot.start, end: snapshot.end, importID: snapshot.importID) { return .stale }
            for (segment, revision) in snapshot.forgetRevisions where try TranscriptRepository.forgetRevision(in: db, segmentID: segment) != revision { return .stale }
            guard let transcript = try ConversationTranscript.read(db, conversationID: snapshot.id, store: store),
                  transcript.importID == snapshot.importID, transcript.lines == snapshot.lines else { return .stale }
            let ownerUpdate = try String.fetchOne(db, sql: """
                SELECT generation FROM job WHERE kind='extract' AND target=? AND input_rev=? AND part=1
                  AND reason='owner_update' AND desired=1 AND state NOT IN ('done','superseded')
                """, arguments: [String(snapshot.id), snapshot.rev])
            // A published card can move without bumping its revision. Don't consume the request
            // or clear its tail on a result that missed part of the card's current span.
            if ownerUpdate != nil {
                guard (conv["start_time"] as Int64) == snapshot.start,
                      (conv["end_time"] as Int64) == snapshot.end else { return .stale }
            }
            guard let output, output.readAllWindows || ownerUpdate == nil else {
                if let ownerUpdate, (conv["origin"] as String?) == "device",
                   try isOnDeviceOnly() || RuleProcessingIntervals.conversation(db, id: snapshot.id).isKeptPrivate {
                    // A privacy switch may still be settling an active send. Don't skip this
                    // revision while that call can still land or return the job to the queue.
                    guard try !ExtractionJobs.updateHasActiveCloudCall(db, generation: ownerUpdate) else { return .stale }
                    guard try !ExtractionJobs.updateHasExplicitImprove(db, generation: ownerUpdate) else { return .unusable }
                    try db.execute(sql: """
                        UPDATE job SET state='failed',error=?,updated_at=?
                        WHERE generation=? AND desired=1 AND part<=parts AND state IN ('queued','held','failed')
                        """, arguments: [ExtractionJobs.deviceOwnerUpdateFailure, stamp, ownerUpdate])
                    if cancelled() { throw CancellationError() }
                }
                return .unusable
            }
            if let diagnosticSettings {
                diagnosticPath = try? ServerFirstRecapPolicy.deviceDiagnosticPath(db, conversation: snapshot.id, settings: diagnosticSettings)
            }

            try db.execute(sql: """
                INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
                VALUES(NULL,'extract',?,?,?,?,?,?,'','device',0,1,?)
                """, arguments: [String(snapshot.id), snapshot.rev, extractor.engine.rawValue, extractor.modelName,
                                 LocalExtractionContract.promptVersion, LocalExtractionContract.schemaVersion, stamp])
            let run = db.lastInsertedRowID
            // Decision 2: only untouched device-run items go. Untouched cloud items moved in by
            // recomputation stay, and so does every owner-touched item.
            try db.execute(sql: """
                DELETE FROM item WHERE conversation_id=? AND owner_state='none' AND run_id IN (SELECT id FROM run WHERE origin='device')
                """, arguments: [snapshot.id])
            struct Held { let kind: String; let text: String; let dropped: Bool; let sources: [(Int64, Int64)] }
            let held = try Row.fetchAll(db, sql: "SELECT id,kind,text,owner_state FROM item WHERE conversation_id=? ORDER BY id", arguments: [snapshot.id]).map { row in
                Held(kind: row["kind"], text: row["text"], dropped: (row["owner_state"] as String) == "dropped",
                     sources: try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM item_source WHERE item_id=?", arguments: [row["id"] as Int64]).map { ($0["start_time"], $0["end_time"]) })
            }
            var uids: [String?] = []
            for item in output.items {
                uids.append(nil)
                let text = Self.normalized(item.text)
                if held.contains(where: { $0.dropped && Self.normalized($0.text) == text }) { continue }
                // No Review entries from the fallback (flow 7): an item over a frozen, dropped or
                // kept cloud item of its kind is not inserted, never inserted with `dup_of`.
                if held.contains(where: { other in
                    other.kind == item.kind && other.sources.contains { source in item.sources.contains { $0.startTime < source.1 && source.0 < $0.endTime } }
                }) { continue }
                let sources = try item.sources.filter { try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE id=?)", arguments: [$0.segmentID]) == true }
                guard !sources.isEmpty else { continue }
                try db.execute(sql: """
                    INSERT INTO item(uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,dup_of)
                    VALUES(?,?,?,?,?,?,?,NULL,NULL,?,?,NULL)
                    """, arguments: [{ let uid = makeUID(); uids[uids.count - 1] = uid; return uid }(), snapshot.id, run, item.kind, item.text, item.evidence, item.direction, item.dueDate, item.confidence])
                let itemID = db.lastInsertedRowID
                for source in sources {
                    try db.execute(sql: "INSERT OR IGNORE INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?)",
                                   arguments: [itemID, source.segmentID, source.startTime, source.endTime, source.quote])
                }
            }
            // Title, gist and (R173) the classification; the fallback writes neither boundary flag (flow 3).
            let body = try OwnerCorrections.summaryBody(db, conversation: snapshot.id, generated: ["gist": output.gist, "title": output.title])
            // TPL-A: the device reply's groups, in the frozen template's order.
            let layout = RecapLayout.make(headings: RecapTemplates.headings(snapshot.template),
                groups: output.sections.map { ($0.heading, $0.items) }, uids: uids).encoded()
            // Any recap this result replaces is kept in Versions first, as the cloud apply does
            // (a no-op for a first recap).
            try RecapVersionStore.saveCurrent(db, conversationID: snapshot.id, source: "Redo", now: stamp)
            try db.execute(sql: """
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id,layout) VALUES('conversation',?,?,?,?,?)
                ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body,input_rev=excluded.input_rev,run_id=excluded.run_id,layout=excluded.layout,
                  photo_ids=NULL -- CTXI2: the on-device writer sees no photos
                """, arguments: [String(snapshot.id), body, snapshot.rev, run, layout])
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, snapshot.id])
            if let ownerUpdate {
                try ExtractionJobs.finishDeviceOwnerUpdate(db, generation: ownerUpdate, run: run, now: stamp)
                try advanceUpdateCoverage(db, snapshot)
            }
            try ConversationOperations.applyDeviceClassification(db, conversation: snapshot.id,
                reason: try SpeakerStore(database: store.database).allNonPersonReason(db, conversationID: snapshot.id) ?? (output.classification == ConversationRules.Reason.conversation ? nil : output.classification), now: stamp)
            // Conversation creation/rebuild already advanced the input revision. Publishing its
            // first recap only makes that revision eligible for a day write; the summary trigger
            // owns `dirty_recap` and must not double-bump both the day and week.
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=1 WHERE scope_key=?", arguments: [conv["day"] as String])
            // A cancel during the transaction rolls it back whole.
            try beforeCommitHook()
            if cancelled() { throw CancellationError() }
            return .applied
        }
        // The automatic-template hook reads the final summary on another queue. Never expose it
        // to uncommitted state, and never schedule work for a transaction that rolls back.
        if result == .applied {
            if let diagnosticPath { HeatActivity.end(diagnosticPath.rawValue, recapCost) }
            pendingApplyHooks.insert(snapshot.id)
            retryApplyHooks()
        }
        return result
    }

    private func advanceUpdateCoverage(_ db: Database, _ snapshot: Snapshot) throws {
        guard snapshot.importID == nil else {
            try db.execute(sql: "UPDATE conversation SET update_hint=NULL WHERE id=?", arguments: [snapshot.id])
            return
        }
        // Use the stored chunks actually read, once each even if the reader split them by speaker.
        // After Separate, the first words of this card can come from a chunk that starts before it.
        let ids = Set(snapshot.lines.compactMap(\.chunkID))
        let chunks = try ConversationBuilder.chunks(db, from: snapshot.start - TranscriptCut.lookback, to: snapshot.end)
        let speech = ConversationBuilder.speechDuration(chunks.filter { ids.contains($0.id) }, from: snapshot.start, to: snapshot.end)
        try db.execute(sql: "UPDATE conversation SET recap_speech_ms=?,update_hint=NULL WHERE id=?", arguments: [speech, snapshot.id])
        // As on cloud apply, keep the old coverage if owner-edited text from it survives.
        try db.execute(sql: """
            UPDATE summary SET coverage_start=?,coverage_end=? WHERE scope='conversation' AND scope_key=?
              AND title_owner_edited+gist_owner_edited+sections_owner_edited=0
            """, arguments: [snapshot.start, snapshot.end, String(snapshot.id)])
    }

    /// Post-commit work must never change the outcome of the durable apply. Failed hooks stay in
    /// memory and are retried at the next pass; the normal runtime hook only schedules work.
    private func retryApplyHooks() {
        for id in pendingApplyHooks.sorted() {
            do { try applyHook(id); pendingApplyHooks.remove(id) }
            catch { log.error("Post-commit hook failed for conversation \(id, privacy: .public): \(String(describing: error), privacy: .public)") }
        }
    }

    // MARK: - Redo sweep (flow 7, last bullet; decision 12)

    /// The next foreground pass revives a recap job that gave up after iOS cut its calls (`lost`, `cancelled`),
    /// even if the conversation never got a recap (no run), within the same 3-per-process budget.
    /// R134: the only last-error codes for which the sweep revives a `failed` cloud job.
    /// Anything else (`malformed`, `credits`, `authentication`, a refusal, ...) waits for the
    /// owner's Improve or a settings change, as before P7.
    static let revivableCodes: Set<String> = ["lost", "transport", "offline", "cancelled", "interrupted"]

    /// Queues `fallback_redo` at the current revision under the persisted settings for every
    /// closed conversation whose current run is a device run and that has no pending extract job,
    /// in one transaction. WRITE1 (#143): a conversation with a written recap (a device recap
    /// included) is never redone automatically, so the sweep skips it and spends nothing; it only
    /// redoes a device run whose recap is gone (Forget, a rebuild). `ExtractionJobs.queue` revives a `failed` or `superseded` job at the
    /// same key with its old reason, and leaves a `done` one alone. Callers run it when the
    /// network path becomes satisfied, "On-device only" is turned off, or on `kick()`; never while
    /// the switch is on. Returns the number of conversations queued.
    ///
    /// R134, here so every trigger shares it: a generation at the key with a `failed` part is
    /// revived only when its root codes are all in `revivableCodes`, and only while `budget` has
    /// a revive left for that conversation (3 per process). Fix 4: the root codes are the failed
    /// parts of the current split (`part<=parts`, as every other generation query reads it) other
    /// than `sibling_failed`, which `fail()` stamps on siblings that never caused anything. A
    /// generation whose failed parts are all `sibling_failed` has no root and stays blocked. A
    /// multipart revive spends once, like any other. A new key (no job yet at
    /// this revision and settings) and a `superseded` generation are queued as before and spend
    /// nothing: neither repeats without a failure first.
    ///
    /// Fix 5: active work (`held`, `queued`, `sending`, `batched`) still blocks the sweep, but a
    /// `received` part does not on its own. A conversation whose desired `received` parts belong
    /// to the key's generation, and whose generation has a failed root, goes through the same
    /// filter and budget; `ExtractionJobs.revive` keeps the received result and revives only the
    /// failed parts, so the received part is never sent again. A `received` part with nothing
    /// failed (waiting for its siblings, or for apply) or in another generation is left alone.
    @discardableResult
    static func redoSweep(database: RecapDatabase, settings: ConversationBuilder.JobSettings, now: Int64,
                          budget: RedoReviveBudget = RedoReviveBudget()) throws -> Int {
        var revived: [Int64] = []
        let queued = try database.queue.write { db -> Int in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id,c.transcript_rev,c.end_time FROM conversation c LEFT JOIN run r ON r.id=c.run_id
                WHERE c.state='closed'
                  AND (r.origin='device'
                       OR (c.run_id IS NULL AND EXISTS(SELECT 1 FROM job f WHERE f.kind='extract' AND f.target=CAST(c.id AS TEXT)
                                                       AND f.desired=1 AND f.state='failed')))
                  AND NOT EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(c.id AS TEXT) AND j.desired=1
                                 AND j.state IN ('held','queued','sending','batched'))
                  AND NOT EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT))
                ORDER BY c.start_time DESC,c.id DESC
                """)
            var count = 0
            for row in rows {
                let id: Int64 = row["id"], rev: Int64 = row["transcript_rev"]
                if try ExtractionJobs.requiresOwnerRetry(db, target: String(id)) { continue }
                // Reuse compatible pre-template work so a new formatting key cannot bypass
                // its failed root codes, received siblings or per-conversation retry budget.
                var selection = settings.forJob(kind: "extract", reason: "fallback_redo")
                if let prior = try Row.fetchOne(db, sql: """
                    SELECT * FROM job WHERE kind='extract' AND target=? AND input_rev=? AND desired=1
                      AND part=1 AND state IN ('failed','received') ORDER BY id DESC LIMIT 1
                    """, arguments: [String(id), rev]).map(ProcessingQueue.Job.init), ProcessingQueue.matches(prior, settings) {
                    selection.promptVersion = prior.promptVersion; selection.schemaVersion = prior.schemaVersion
                }
                let generation = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: rev, settings: selection).generation
                // A contract bump must not restart the archive's old fallback failures.
                // First cloud processing, real transcript changes, and recent work still run.
                if (row["end_time"] as Int64) < now - ProcessingQueue.contractWindow,
                   try ProcessingQueue.previousContract(db, conversation: id, revision: rev, settings: selection),
                   try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE generation=? AND state!='superseded')", arguments: [generation]) != true { continue }
                let failed = try String?.fetchAll(db, sql: "SELECT error FROM job WHERE generation=? AND state='failed' AND part<=parts",
                                                  arguments: [generation])
                let received = try Row.fetchAll(db, sql: """
                    SELECT generation FROM job WHERE kind='extract' AND target=? AND desired=1 AND state='received'
                    """, arguments: [String(id)]).map { $0["generation"] as String }
                if !received.isEmpty {
                    // Fix 5: a received part waits unless its own generation (the key's) has failed.
                    guard received.allSatisfy({ $0 == generation }), !failed.isEmpty else { continue }
                }
                if !failed.isEmpty {
                    let codes = failed.map { ($0 ?? "").split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "" }
                    let roots = codes.filter { $0 != "sibling_failed" }
                    guard !roots.isEmpty else { continue }
                    // What the device gave up on is the cloud's to write once the switch is off.
                    if roots.allSatisfy({ Self.revivableCodes.contains($0) || $0 == ExtractionJobs.deviceWriteFailure }) {
                        guard budget.remaining(id) > 0 else { continue }
                        revived.append(id)
                    } else {
                        // B2: a reply cut off or unreadable on every try comes back later, a few times at most.
                        guard roots.allSatisfy({ Self.revivableCodes.contains($0) || LaterRecapRetry.codes.contains($0) }),
                              try LaterRecapRetry.remains(db, conversation: id),
                              let failedAt = try Int64.fetchOne(db, sql: "SELECT max(updated_at) FROM job WHERE generation=? AND state='failed'",
                                                                arguments: [generation]),
                              failedAt <= now - LaterRecapRetry.delay else { continue }
                        try LaterRecapRetry.spend(db, conversation: id)
                    }
                }
                try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "fallback_redo", settings: selection, now: now)
                count += 1
            }
            return count
        }
        // Spent only once the transaction committed.
        revived.forEach(budget.spend)
        return queued
    }
}

/// B2: A first recap whose reply is cut off (`incomplete`) or unreadable (`malformed`) on every try is not
/// a passing network fault, so the redo sweep does not revive it at once as it does `revivableCodes`.
/// It comes back automatically no sooner than `delay` after it failed, at most `limit` times per conversation.
/// The count lives in the account settings, in the same transaction as the revive, so a relaunch neither
/// resets it nor spends one twice. After that, the wand writes it.
/// Each revive is a full run of the queue's own attempts, so it adds at most `limit` more paid rounds.
enum LaterRecapRetry {
    static let codes: Set<String> = ["incomplete", "malformed"]
    static let delay: Int64 = 6 * 3_600_000
    static let limit = 2
    static let key = "processing.laterRecapRetries"

    static func used(_ db: Database, conversation: Int64) throws -> Int {
        let all = try AccountSettings.object(db, forKey: key) as? [String: Any]
        return (all?[String(conversation)] as? NSNumber)?.intValue ?? 0
    }
    static func remains(_ db: Database, conversation: Int64) throws -> Bool {
        try used(db, conversation: conversation) < limit
    }
    static func spend(_ db: Database, conversation: Int64) throws {
        var all = (try AccountSettings.object(db, forKey: key) as? [String: Any]) ?? [:]
        all[String(conversation)] = NSNumber(value: try used(db, conversation: conversation) + 1)
        try AccountSettings.set(db, value: all, forKey: key)
    }
}

/// R134: the redo sweep's revives per conversation in this process. In memory only, so a
/// relaunch starts again at zero. The transport holds one, so every trigger of its sweep
/// (switch off, network satisfied, `kick()`) spends from the same count.
final class RedoReviveBudget: @unchecked Sendable {
    static let maxRevivesPerConversation = 3
    private let lock = NSLock()
    private var spent: [Int64: Int] = [:]
    func remaining(_ conversation: Int64) -> Int {
        lock.lock(); defer { lock.unlock() }
        return Self.maxRevivesPerConversation - spent[conversation, default: 0]
    }
    func spend(_ conversation: Int64) { lock.lock(); spent[conversation, default: 0] += 1; lock.unlock() }
}

// MARK: - What Settings can show while the switch is on (flow 11)

/// Read-only counts for the Settings line, not drawn yet: extract jobs waiting (`queued` or
/// `held`, desired), and attempts still open (requests whose bytes may already have left and
/// cannot be recalled).
enum OnDeviceOnlyStatus {
    static func waitingJobs(_ database: RecapDatabase) throws -> Int {
        try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM job WHERE kind='extract' AND desired=1 AND state IN ('queued','held')") ?? 0 }
    }
    static func openAttempts(_ database: RecapDatabase) throws -> Int {
        try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM job_attempt WHERE outcome IS NULL") ?? 0 }
    }
}

// MARK: - Network path

/// Reports the network path's status: true when satisfied. The runtime counts the first
/// satisfied report, and a later one only after an unsatisfied one.
protocol NetworkPathWatching: AnyObject {
    func start(_ handler: @escaping @Sendable (Bool) -> Void)
    func cancel()
}

/// `NWPathMonitor` on its own queue. Nothing starts until `start`.
final class NWPathNetworkWatcher: NetworkPathWatching, @unchecked Sendable {
    private let queue = DispatchQueue(label: RecapIdentity.id("network-path"))
    private var monitor: NWPathMonitor?
    var isStarted: Bool { monitor != nil }
    func start(_ handler: @escaping @Sendable (Bool) -> Void) {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { handler($0.status == .satisfied) }
        monitor.start(queue: queue)
        self.monitor = monitor
    }
    func cancel() { monitor?.cancel(); monitor = nil }
}

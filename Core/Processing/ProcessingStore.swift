import Foundation
import GRDB

/// Processing's database boundary. Times exposed here are wall-clock milliseconds;
/// transcript seconds are converted once at the read boundary (R10).
final class ProcessingStore {
    enum StoreError: Error { case itemNotFound, missingSegmentUID, missingSources, invalidDay, invalidDueDate }

    struct Conversation: Equatable {
        let id: Int64
        let startTime: Int64
        let endTime: Int64
        let day: String
        let state: String
        let mergedInto: Int64?
        let transcriptRev: Int64
        let ambient: Bool
        let placeID: Int64?
        let hintDismissedAt: Int64?
        let runID: Int64?
        /// The import whose lane this is (IM3); nil for the pendant lane.
        var importID: Int64? = nil
        var privateLevel: RulePrivateLevel? = nil
        var isKeptPrivate: Bool { privateLevel != nil }
    }
    struct Source: Equatable {
        let segmentID: Int64
        let segmentUID: String
        let startTime: Int64
        let endTime: Int64
        let quote: String
    }
    struct Item: Equatable {
        let id: Int64
        let uid: String
        let conversationID: Int64
        let runID: Int64
        let kind: String
        let text: String
        let evidence: String
        let direction: String
        let personID: Int64?
        let personName: String?
        let threadID: Int64?
        let threadTitle: String?
        let dueDate: String
        let confidence: String
        let ownerState: String
        let ownerAt: Int64?
        let lastSeenRunID: Int64?
        let dupOf: Int64?
        let sources: [Source]
        var followUpStatus = "open"
        var followUpOwner: String? = nil
    }
    /// All editable item fields, supplied together. Editing preserves the original
    /// provenance, confidence and sources; a said date is never a task deadline.
    struct ItemEdit {
        let kind: String
        let text: String
        let evidence: String
        let direction: String
        let personID: Int64?
        let threadID: Int64?
        let dueDate: String
    }
    struct Person: Equatable {
        let id: Int64
        let name: String
        let aliases: String
        let isSelf: Bool
        let ownerNamed: Bool
        let runID: Int64?
        let lastSeen: Int64?
    }
    struct Thread: Equatable {
        let id: Int64
        let title: String
        let ownerNamed: Bool
        let runID: Int64?
        let lastSeen: Int64?
    }
    struct Summary: Equatable {
        let id: Int64
        let scope: String
        let scopeKey: String
        let body: String
        let inputRev: Int64
        let runID: Int64
    }
    struct TranscriptLine: Equatable {
        var chunkID: Int64? = nil
        let segmentID: Int64
        let segmentUID: String
        let startTime: Int64
        let endTime: Int64
        let text: String
        var words: [TimedTranscript.Word]? = nil
        var wordRange: Range<Int>? = nil
        var ownerEdited = false
        /// DZ1: who said it, by voice: a person's name ("Me" for the owner) or "Speaker N". nil when not diarized.
        var speaker: String? = nil
        var nonPersonReason: NonPersonReason? = nil
    }

    let database: RecapDatabase
    private let calendar: () -> Calendar
    private let now: () -> Int64
    private let makeUID: () -> String

    init(database: RecapDatabase, calendar: @autoclosure @escaping () -> Calendar = .autoupdatingCurrent,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.database = database
        self.calendar = calendar
        self.now = now
        self.makeUID = makeUID
    }

    /// Pending jobs in the queue, excluding retired generations.
    func queuedJobCount() throws -> Int {
        try database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job WHERE state='queued' AND desired=1") ?? 0
        }
    }

    func conversations(day: String? = nil) throws -> [Conversation] {
        try database.queue.read { db in
            let sql = "SELECT * FROM conversation WHERE state != 'merged'" + (day == nil ? "" : " AND day=?") + " ORDER BY start_time,end_time,id"
            let arguments: StatementArguments = day.map { [$0] } ?? []
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
                Conversation(id: row["id"], startTime: row["start_time"], endTime: row["end_time"], day: row["day"], state: row["state"], mergedInto: row["merged_into"], transcriptRev: row["transcript_rev"], ambient: row["ambient"], placeID: row["place_id"], hintDismissedAt: row["hint_dismissed_at"], runID: row["run_id"], importID: row["import_id"], privateLevel: try RuleProcessingIntervals.policy(db, start: row["start_time"], end: row["end_time"]).privateLevel)
            }
        }
    }

    func item(uid: String) throws -> Item? {
        try database.queue.read { db in try readItem(db, uid: uid) }
    }

    func items(conversationID: Int64, includeDropped: Bool = false) throws -> [Item] {
        try database.queue.read { db in
            let sql = "SELECT uid FROM item WHERE conversation_id=?" + (includeDropped ? "" : " AND owner_state != 'dropped'") + " ORDER BY id"
            return try String.fetchAll(db, sql: sql, arguments: [conversationID]).compactMap { try readItem(db, uid: $0) }
        }
    }

    func people() throws -> [Person] {
        try database.queue.read { db in
            // Unsupported model entities remain stored for provenance, but are not listed (R57 d).
            try Row.fetchAll(db, sql: """
                SELECT p.* FROM person p WHERE p.owner_named=1
                OR EXISTS(SELECT 1 FROM conversation_person cp WHERE cp.person_id=p.id)
                OR EXISTS(SELECT 1 FROM item i WHERE i.person_id=p.id AND i.owner_state != 'dropped' AND i.dup_of IS NULL)
                ORDER BY p.name COLLATE NOCASE,p.id
                """).map { row in
                    Person(id: row["id"], name: row["name"], aliases: row["aliases"], isSelf: row["is_self"], ownerNamed: row["owner_named"], runID: row["run_id"], lastSeen: row["last_seen"])
                }
        }
    }

    func threads() throws -> [Thread] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.* FROM thread t WHERE t.owner_named=1
                OR EXISTS(SELECT 1 FROM conversation_thread ct WHERE ct.thread_id=t.id)
                OR EXISTS(SELECT 1 FROM item i WHERE i.thread_id=t.id AND i.owner_state != 'dropped' AND i.dup_of IS NULL)
                ORDER BY t.title COLLATE NOCASE,t.id
                """).map { row in
                    Thread(id: row["id"], title: row["title"], ownerNamed: row["owner_named"], runID: row["run_id"], lastSeen: row["last_seen"])
                }
        }
    }

    func summary(scope: String, key: String) throws -> Summary? {
        try database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM summary WHERE scope=? AND scope_key=?", arguments: [scope, key]) else { return nil }
            return Summary(id: row["id"], scope: row["scope"], scopeKey: row["scope_key"], body: row["body"], inputRev: row["input_rev"], runID: row["run_id"])
        }
    }

    struct RecapDetail: Equatable {
        var placeName: String? = nil
        var calendar: ConversationHints.Invite? = nil
        var gist: String? = nil
        var summarySections: ClaudeJSON? = nil
        /// TPL-A: the validated template order, when the recap was made with one.
        var layout: RecapLayout? = nil
        var byClaude = false
        var items: [Item] = []
        var files: [AskStore.MadeItem] = []
        /// SUM1: the people this conversation names (linked by the run or by an item), so the summary
        /// can show their names as links. Never the owner.
        var people: [NamedPerson] = []
        var updateNote: String? = nil
        var ownerCorrection: OwnerCorrectionNote? = nil
        var transcriptCorrections: [TranscriptCorrections.History] = []
        /// REDO1: the existing recap is being written again; see `rewritingSQL`.
        var isRewriting = false
        /// VF1: the person glyph's state; nil when the voices are done (or never will be worked out here).
        var voices: VoiceFill.Status? = nil
        /// VF1: some text here still follows the voices (`VoiceFill.refresh`).
        var followsVoices = false
        /// The recap's writer: a model id, or `device`; nil before a recap.
        var writerModel: String? = nil
        /// "Written by Claude Haiku 5.5" or "Written on this iPhone", for the end of the recap.
        var writtenBy: String? = nil
        /// The owner's template this recap was written in (its frozen outline); nil for Auto. Shown on the
        /// "Written by" line and marked in the wand.
        var recapTemplate: String? = nil
        /// The model of the extraction queued or running now (any reason), for "Improving with …".
        var workingModel: String? = nil
        /// That extraction's model was picked by the owner (Improve, the wand, an Ask redo).
        var workingPicked = false
        var waitingOnRecapServer = false
        var waitingOnOwnModel = false
        var ownModelFailed = false
        var serverRecapFailed = false
        var serverRecapPurchaseHeld = false
        /// The newest request failed: one plain line saying why.
        var failure: String? = nil
        var deviceUpdateFailed = false
        /// B2: what happens next to that failed recap (`RecapWriter.nextStep`), or nil.
        var failureNextStep: String? = nil
        /// A recording rule keeps this conversation private: no cloud model may be offered for it.
        var keptPrivate = false
        /// Whether this detail carries a first-recap state Home must keep on its row.
        var hasUnwrittenRecapStatus: Bool { failure != nil || waitingOnRecapServer || waitingOnOwnModel }

        /// Copies the first-recap state Home's row and the recap page both read from this detail.
        /// Unrelated card states stay as the snapshot read them.
        func applyUnwrittenRecapStatus(to card: inout RecapConversation) {
            card.recapFailed = failure != nil
            card.waitingOnRecapServer = waitingOnRecapServer
            card.waitingOnOwnModel = waitingOnOwnModel
        }
    }
    /// The recap's writer, the model working on it now, and, with no recap yet, why the newest request
    /// for it failed for good. A kept-private conversation fails its cloud request on purpose (the
    /// device writes it), so it never reads as a failure.
    static func writer(_ db: Database, conversation id: Int64, into detail: inout RecapDetail) throws {
        let key = String(id)
        detail.keptPrivate = try RuleProcessingIntervals.jobIsPrivate(db, kind: "extract", target: key, timeZone: .current)
        let hasRecap = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [key]) == true
        // A Restore puts back an earlier version's words but keeps the card's run, so after one the
        // run names no writer until a newer run is applied.
        if hasRecap, let run = try Row.fetchOne(db, sql: """
            SELECT r.id,r.origin,r.model FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?
              AND NOT EXISTS(SELECT 1 FROM recap_version v WHERE v.conversation_id=c.id AND v.source='Restore' AND v.created_at>=r.finished_at)
            """, arguments: [id]) {
            let origin: String = run["origin"], model: String = run["model"]
            let runID: Int64 = run["id"]
            let hosted = try ProcessingQueue.isHostedRun(db, run: runID)
            detail.writerModel = origin == "device" ? "device" : model
            detail.writtenBy = OwnModelSelection.isModelID(model) ? "Written on your computer"
                : RecapWriter.writtenBy(origin: origin, model: model, hosted: hosted)
        }
        if hasRecap, let row = try Row.fetchOne(db, sql: "SELECT template_name,template_outline FROM conversation WHERE id=?", arguments: [id]),
           let name = row["template_name"] as String?, !RecapTemplates.isAuto(row["template_outline"] as String?) {
            detail.recapTemplate = name
        }
        // The newest desired generation, every part of it: a split conversation fails or works as one.
        guard let generation = try String.fetchOne(db, sql: """
            SELECT generation FROM job WHERE kind='extract' AND target=? AND desired=1 ORDER BY id DESC LIMIT 1
            """, arguments: [key]) else { return }
        let parts = try Row.fetchAll(db, sql: """
            SELECT part,state,model,reason,attempts,error FROM job WHERE generation=? AND desired=1 AND part<=parts ORDER BY part
            """, arguments: [generation])
        let failed = parts.filter { ($0["state"] as String) == "failed" }
        if failed.isEmpty {
            guard let working = parts.first(where: { ["queued", "held", "sending", "batched", "received"].contains($0["state"] as String) }) else { return }
            detail.workingModel = working["model"]
            detail.waitingOnOwnModel = !detail.keptPrivate && parts.contains {
                RecapWriter.code($0["error"]) == OwnModelRecapRetry.waiting
            }
            detail.workingPicked = ConversationBuilder.JobSettings.pickedModelReasons.contains(working["reason"] as String)
            if !hasRecap, !detail.keptPrivate {
                detail.waitingOnRecapServer = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM server_first_recap_handoff WHERE generation=?)
                       OR EXISTS(
                            SELECT 1 FROM job j
                            JOIN batch_member m ON m.job_id=j.id AND m.result_at IS NULL
                            JOIN batch_submission s ON s.id=m.submission_id
                            WHERE j.generation=? AND j.desired=1 AND j.state='batched' AND (
                                (s.state='creating' AND EXISTS(SELECT 1 FROM server_first_recap_batch b WHERE b.submission_id=s.id))
                                OR (s.state='open' AND s.server_created=1)
                            )
                       )
                    """, arguments: [generation, generation]) == true
            }
            return
        }
        // The part that caused it, not a sibling `fail()` stamped `sibling_failed`.
        let root = failed.first { !(($0["error"] as String?) ?? "").hasPrefix("sibling_failed") } ?? failed[0]
        let error: String? = root["error"]
        if error == ExtractionJobs.deviceOwnerUpdateFailure {
            detail.deviceUpdateFailed = true
            detail.failure = "This iPhone couldn’t update the recap."
            return
        }
        if error == ExtractionJobs.deviceWriteFailure, !hasRecap {
            detail.failure = "This iPhone couldn’t write this recap."
            // A recording rule's private one has no way out. Recap's own switch goes off when a key is added.
            if !detail.keptPrivate {
                let setByRecap = (try AccountSettings.object(db, forKey: ServerProcessingMode.onDeviceOnlyKey) as? NSNumber)?.intValue == 2
                detail.failureNextStep = setByRecap ? "Add an API key in Settings and Recap writes it."
                    : "Turn off On-Device Only in Settings so an API key can write it."
            }
            return
        }
        detail.ownModelFailed = !detail.keptPrivate && OwnModelSelection.isModelID(root["model"])
        guard (!hasRecap || detail.ownModelFailed), !detail.keptPrivate else { return }
        detail.serverRecapFailed = error.flatMap(ServerFirstRecapHandoff.Failure.init(rawValue:)) != nil
        detail.serverRecapPurchaseHeld = error.flatMap(ServerFirstRecapHandoff.Failure.init(rawValue:))?.mayHaveBeenCharged == true
        detail.failure = RecapWriter.failure(model: root["model"], attempts: root["attempts"], error: error)
        // The sweep revives only when every failed part (siblings aside) is a network fault, cut off or unreadable, so
        // the next step follows a part that blocks it (credits, a key) when there is one, not just the first.
        let selfHealing = LocalExtractorRunner.revivableCodes.union(LaterRecapRetry.codes)
        let roots = failed.map { $0["error"] as String? }.filter { RecapWriter.code($0) != "sibling_failed" }
        // A cut-off or unreadable part holds a mix with network faults to the later-retry budget, as the sweep does.
        let stepError = roots.first { !selfHealing.contains(RecapWriter.code($0)) }
            ?? roots.first { LaterRecapRetry.codes.contains(RecapWriter.code($0)) } ?? error
        let laterLeft = LaterRecapRetry.codes.contains(RecapWriter.code(stepError)) ? try LaterRecapRetry.remains(db, conversation: id) : false
        // The sweep only looks at conversations with no run or a device run (LocalExtractorRunner.redoSweep).
        let swept = try Bool.fetchOne(db, sql: """
            SELECT c.run_id IS NULL OR r.origin='device' FROM conversation c LEFT JOIN run r ON r.id=c.run_id WHERE c.id=?
            """, arguments: [id]) == true
        detail.failureNextStep = detail.ownModelFailed ? RecapWriter.ownModelStep(error) : RecapWriter.nextStep(stepError, laterRetryLeft: laterLeft, swept: swept)
    }
    struct OwnerCorrectionNote: Equatable {
        let count: Int
        let oldWords: String
        let newWords: String
    }
    /// REDO1: an extraction is running for a conversation (the SQL expression naming its id),
    /// until the new recap is applied. With On-Device Only on, hide only queued automatic first
    /// writes for revisions the device already wrote. An Improve run can revive an old job without
    /// changing its reason. Keep those, other explicit requests, and structural reasons whose
    /// stored values do not distinguish automatic and manual actions.
    static func rewritingSQL(_ conversation: String, in db: Database) throws -> String {
        let deviceAlreadyWrote = try ServerProcessingMode.onDeviceOnly(db) ? """
            AND NOT (j.state='queued' AND j.reason IN ('new','import','stale','fallback_redo')
                AND NOT EXISTS(SELECT 1 FROM improve_member m JOIN improve_run i ON i.id=m.run_id
                    WHERE m.generation=j.generation AND i.cancelled_at IS NULL)
                AND EXISTS(SELECT 1 FROM conversation current JOIN run r ON r.id=current.run_id
                    WHERE current.id=CAST(j.target AS INTEGER) AND r.origin='device' AND r.input_rev>=j.input_rev))
            """ : ""
        return """
            EXISTS(SELECT 1 FROM job j WHERE j.kind='extract' AND j.target=CAST(\(conversation) AS TEXT)
                AND j.desired=1 AND j.state IN ('queued','sending','batched','received') \(deviceAlreadyWrote))
            """
    }
    struct NamedPerson: Hashable { let id: Int64; let name: String; var aliases: [String] = [] }

    /// Output-only stored recap content shared by the recap screen (`recapDetail`) and the Claude mirror
    /// (`MirrorDocument.build`): summary title/gist/sections/layout and live items with their sources and follow-ups.
    struct RecapContent: Equatable {
        var title: String? = nil
        var gist: String? = nil
        var summarySections: ClaudeJSON? = nil
        var layout: RecapLayout? = nil
        var items: [Item] = []
    }

    /// Reads only the stored output content of one conversation (one `summary` query plus batched active items
    /// and their sources), without UI-only status, history, voices, writer state, or made-item lookups.
    func recapContent(_ db: Database, conversationID: Int64) throws -> RecapContent {
        var content = RecapContent()
        if let summaryRow = try Row.fetchOne(db, sql: "SELECT body,layout FROM summary WHERE scope='conversation' AND scope_key=?",
                                             arguments: [String(conversationID)]) {
            if let body: String = summaryRow["body"] {
                let data = Data(body.utf8)
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    content.title = object["title"] as? String
                    if let gist = object["gist"] as? String, !gist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        content.gist = gist
                    }
                }
                if let decoded = try? JSONDecoder().decode([String: ClaudeJSON].self, from: data) {
                    content.summarySections = decoded["summary_sections"]
                }
            }
            content.layout = RecapLayout.decode(summaryRow["layout"] as String?)
        }
        content.items = try activeItems(db, conversationID: conversationID)
        return content
    }

    private func activeItems(_ db: Database, conversationID: Int64) throws -> [Item] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT i.*,p.name AS person_name,t.title AS thread_title FROM item i
            LEFT JOIN person p ON p.id=i.person_id LEFT JOIN thread t ON t.id=i.thread_id
            WHERE i.conversation_id=? AND i.owner_state!='dropped' AND i.dup_of IS NULL
            ORDER BY i.id
            """, arguments: [conversationID])
        guard !rows.isEmpty else { return [] }
        var sourcesByItem: [Int64: [Source]] = [:]
        for source in try Row.fetchAll(db, sql: """
            SELECT src.*,s.uid AS segment_uid FROM item i
            CROSS JOIN item_source src ON src.item_id=i.id
            JOIN segment s ON s.id=src.segment_id
            WHERE i.conversation_id=? AND i.owner_state!='dropped' AND i.dup_of IS NULL
            ORDER BY src.item_id,src.start_time,src.end_time,s.uid
            """, arguments: [conversationID]) {
            guard let segmentUID: String = source["segment_uid"], !segmentUID.isEmpty else { throw StoreError.missingSegmentUID }
            let itemID: Int64 = source["item_id"]
            sourcesByItem[itemID, default: []].append(Source(
                segmentID: source["segment_id"], segmentUID: segmentUID,
                startTime: source["start_time"], endTime: source["end_time"], quote: source["quote"]
            ))
        }
        return rows.map { row in
            let itemID: Int64 = row["id"]
            return Self.makeItem(row, sources: sourcesByItem[itemID] ?? [])
        }
    }

    /// One observed snapshot for the recap page. Imports resolve by their lane; pendant
    /// cards use RC1's stored ID. Files follow source anchors, including after a split.
    func recapDetail(_ db: Database, conversationID: Int64?, importID: Int64?,
                     startTime: Int64, endTime: Int64) throws -> RecapDetail {
        let row: Row?
        if let importID {
            row = try Row.fetchOne(db, sql: "SELECT id FROM conversation WHERE import_id=? AND state!='merged' ORDER BY id LIMIT 1", arguments: [importID])
        } else if let conversationID {
            row = try Row.fetchOne(db, sql: "SELECT id FROM conversation WHERE id=? AND import_id IS NULL AND state!='merged'", arguments: [conversationID])
        } else { row = nil }
        var detail = RecapDetail()
        if let id: Int64 = row?["id"] {
            let content = try recapContent(db, conversationID: id)
            detail.gist = content.gist
            detail.summarySections = content.summarySections
            detail.layout = content.layout
            detail.items = content.items
            detail.transcriptCorrections = try TranscriptCorrections.history(db, conversation: id)
            detail.placeName = try String.fetchOne(db, sql: "SELECT \(PlaceStore.displayNameSQL) FROM conversation c JOIN place p ON p.id=c.place_id WHERE c.id=?", arguments: [id])
            if let raw = try String.fetchOne(db, sql: "SELECT update_hint FROM conversation WHERE id=?", arguments: [id]),
               let hint = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
                let ms = hint["added_speech_ms"] as? Int64 ?? Int64(hint["added_speech_ms"] as? Int ?? 0)
                let correctionCount = hint["owner_correction_count"] as? Int ?? 0
                if correctionCount > 0, let old = hint["owner_correction_from"] as? String,
                   let new = hint["owner_correction_to"] as? String {
                    detail.ownerCorrection = OwnerCorrectionNote(count: correctionCount, oldWords: old, newWords: new)
                }
                // Voice names never offer a recap update (an older build stored `newly_named_voices`; it is ignored).
                // REG1: an automatic regroup folded more conversation into this card than its recap covers.
                if hint["regrouped"] as? Bool == true { detail.updateNote = "This card now includes more conversation than its recap covers" }
                else if ms >= 60_000 { detail.updateNote = "\(max(1, Int((Double(ms) / 60_000).rounded()))) more minutes added" }
                else if hint["transcript_improved"] as? Bool == true { detail.updateNote = "Better transcript" }
            }
            detail.calendar = try ConversationHints.invite(db, conversation: id)
            if detail.gist != nil {
                let rewriting = try Bool.fetchOne(db, sql: "SELECT " + Self.rewritingSQL("?", in: db), arguments: [id])
                detail.isRewriting = rewriting == true
            }
            try Self.writer(db, conversation: id, into: &detail)
            detail.byClaude = try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM claude_feed_application WHERE state='applied' AND undone=0 AND json_extract(undo_json,'$.conversationID')=?)",arguments:[id]) == true
            detail.voices = try VoiceFill.status(db, speakers: SpeakerStore(database: database), conversationID: id, now: now())
            detail.followsVoices = try VoiceFill.hasRows(db, conversationID: id)
            detail.people = try Row.fetchAll(db, sql: """
                SELECT p.id,p.name,p.aliases FROM person p JOIN conversation c ON c.id=? WHERE p.is_self=0 AND (
                  \(PersonConversationLinks.any())
                  OR EXISTS(SELECT 1 FROM item i WHERE i.person_id=p.id AND i.conversation_id=c.id AND i.owner_state!='dropped'))
                ORDER BY p.id
                """, arguments: [id]).map { NamedPerson(id: $0["id"], name: $0["name"], aliases: (try? JSONDecoder().decode([String].self, from: Data(($0["aliases"] as String).utf8))) ?? []) }
        }
        let fileUIDs = try String.fetchAll(db, sql: """
            SELECT m.uid FROM made_item m WHERE EXISTS (
              SELECT 1 FROM made_item_source src JOIN segment seg ON seg.id=src.segment_id
              WHERE src.made_item_id=m.id AND seg.import_id IS ?
                AND src.start_time<? AND src.end_time>?)
            ORDER BY m.created_at DESC,m.id DESC
            """, arguments: [importID, endTime, startTime])
        let asks = AskStore(database: database)
        detail.files = try fileUIDs.compactMap { try asks.madeItem(db, uid: $0) }
        return detail
    }

    /// One read of the same snapshot, for a share started where the recap page isn't loaded (Home's hold menu).
    func recapDetail(for card: RecapConversation) throws -> RecapDetail {
        try database.queue.read { db in
            try recapDetail(db, conversationID: card.conversationID, importID: card.importID,
                            startTime: card.startMilliseconds, endTime: card.endMilliseconds)
        }
    }

    /// A half-open range of line start times, with the ordering the builder needs.
    /// No numeric chunk id escapes this boundary or becomes a processing anchor.
    /// Pendant lane only (R118): an import is its own lane and never joins pendant audio, as in the builder.
    func transcriptLines(startTime: Int64, endTime: Int64) throws -> [TranscriptLine] {
        try database.queue.read { db in try transcriptLines(db, startTime: startTime, endTime: endTime) }
    }

    /// The same read on a caller's connection, so a write transaction (P6's request build)
    /// reads the lines it saves in its own view without re-entering the queue.
    /// Word-precise at an owner's Separate point inside a chunk: such a chunk
    /// gives only its words whose clock is in the range, as a piece keyed by its `wordRange` in the
    /// chunk (`TranscriptCut`). Every other chunk goes whole, by its start, as before.
    func transcriptLines(_ db: Database, startTime: Int64, endTime: Int64) throws -> [TranscriptLine] {
            let owned = try TranscriptCut.ownedCuts(db, from: startTime - TranscriptCut.lookback, to: endTime)
            let lines = try Row.fetchAll(db, sql: """
                SELECT t.id AS chunk_id,t.segment_id,s.uid AS segment_uid,t.owner_edited,
                  CAST(round(t.start_time*1000) AS INTEGER) AS start_ms,
                  CAST(round(t.end_time*1000) AS INTEGER) AS end_ms,t.text,t.words
                FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                WHERE s.import_id IS NULL
                  AND t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
                  AND CAST(round(t.start_time*1000) AS INTEGER)<?
                  AND (CAST(round(t.start_time*1000) AS INTEGER)>=? OR CAST(round(t.end_time*1000) AS INTEGER)>?)
                ORDER BY start_ms,end_ms,s.uid,t.id
                """, arguments: [startTime - TranscriptCut.lookback, endTime, endTime, startTime, startTime]).compactMap { row -> TranscriptLine? in
                    guard let uid: String = row["segment_uid"], !uid.isEmpty else { throw StoreError.missingSegmentUID }
                    let start: Int64 = row["start_ms"], end: Int64 = row["end_ms"]
                    let words = TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: start))
                    let line = TranscriptLine(chunkID: row["chunk_id"], segmentID: row["segment_id"], segmentUID: uid, startTime: start, endTime: end, text: row["text"], words: words, ownerEdited: row["owner_edited"])
                    switch TranscriptCut.share(chunkStart: start, chunkEnd: end, words: words, text: line.text, ownerEdited: line.ownerEdited, start: startTime, end: endTime,
                                               cuts: owned[row["chunk_id"] as Int64] ?? []) {
                    case .outside: return nil
                    case .whole: return line
                    case .words(let range): return TranscriptCut.piece(line, range)
                    }
                }
            return try SpeakerStore(database: database).label(db, lines: lines, start: startTime, end: endTime, importID: nil)
    }

    func edit(uid: String, changes: ItemEdit) throws { try act(uid: uid, kind: "edit", changes: changes) }
    func confirm(uid: String) throws { try act(uid: uid, kind: "confirm") }
    func drop(uid: String) throws { try act(uid: uid, kind: "drop") }

    private func act(uid: String, kind: String, changes: ItemEdit? = nil) throws {
        try database.queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT c.day,i.conversation_id,i.person_id,i.run_id FROM item i JOIN conversation c ON c.id=i.conversation_id WHERE i.uid=?", arguments: [uid]) else { throw StoreError.itemNotFound }
            let at = now()
            let state = kind == "edit" ? "edited" : kind == "confirm" ? "confirmed" : "dropped"
            if let changes {
                guard changes.dueDate.isEmpty || Self.strictDate(changes.dueDate, timeZone: TimeZone(secondsFromGMT: 0)!) != nil else { throw StoreError.invalidDueDate }
                try db.execute(sql: """
                    UPDATE item SET kind=?,text=?,evidence=?,direction=?,person_id=?,thread_id=?,due_date=?,
                      owner_state=?,owner_at=?,dup_of=NULL WHERE uid=?
                    """, arguments: [changes.kind, changes.text, changes.evidence, changes.direction, changes.personID, changes.threadID, changes.dueDate, state, at, uid])
                // IPL1: the person the owner names on the item is on the recap, and the person page lists it.
                try PersonConversationLinks.itemPersonChanged(db, conversation: row["conversation_id"], from: row["person_id"], to: changes.personID, run: row["run_id"])
            } else {
                // Keeping a Review item resolves its duplicate flag. Drop leaves it hidden.
                try db.execute(sql: "UPDATE item SET owner_state=CASE WHEN ?='confirmed' AND owner_state!='none' THEN owner_state ELSE ? END,owner_at=?,dup_of=CASE WHEN ?='confirmed' THEN NULL ELSE dup_of END WHERE uid=?", arguments: [state, state, at, state, uid])
                // IPL1: a dropped item no longer keeps its person on the recap.
                if state == "dropped" {
                    try PersonConversationLinks.itemPersonChanged(db, conversation: row["conversation_id"], from: row["person_id"], to: nil, run: row["run_id"])
                }
            }
            guard let item = try readItem(db, uid: uid) else { throw StoreError.itemNotFound }
            guard !item.sources.isEmpty else { throw StoreError.missingSources }
            let payload: [String: Any] = [
                "inputs": try Self.journalInputs(db, item: item.id),
                "uid": item.uid, "kind": item.kind, "text": item.text, "evidence": item.evidence,
                "direction": item.direction, "person_name": item.personName ?? "", "thread_title": item.threadTitle ?? "",
                "due_date": item.dueDate, "confidence": item.confidence, "owner_state": item.ownerState, "owner_at": at,
                "sources": item.sources.map { source -> [String: Any] in
                    ["segment_uid": source.segmentUID, "start_time": source.startTime, "end_time": source.endTime, "quote": source.quote]
                }
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let json = String(decoding: data, as: UTF8.self)
            // Local actions are already applied. NULL replayed_at is reserved for restored rows.
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,?,?,?,?,?)", arguments: [makeUID(), kind, at, uid, json, at])
            try bumpScopes(db, day: row["day"])
        }
    }

    /// R140: the item's provenance for the journal, so a restore carries it. `{"spans": [[start, end], ...]}` (wall-clock
    /// ms, import segment spans by time) when it is known and holds a span; otherwise `{"unknown": true}`, since an item
    /// whose run read no recorded span cannot be vouched for. Spans only: names and titles would be text to blank (R18).
    static func journalInputs(_ db: Database, item: Int64) throws -> [String: Any] {
        let inputs = try ProcessingQueue.itemInputs(db, item: item)
        let spans = Set(inputs.spans).union(inputs.segmentSpans.map { [$0[1], $0[2]] }).sorted { ($0[0], $0[1]) < ($1[0], $1[1]) }
        guard !inputs.unknown, !spans.isEmpty else { return ["unknown": true] }
        return ["spans": spans.map { $0.map { NSNumber(value: $0) } }]
    }

    func readItem(_ db: Database, uid: String) throws -> Item? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT i.*,p.name AS person_name,t.title AS thread_title FROM item i
            LEFT JOIN person p ON p.id=i.person_id LEFT JOIN thread t ON t.id=i.thread_id WHERE i.uid=?
            """, arguments: [uid]) else { return nil }
        let sources = try Row.fetchAll(db, sql: """
            SELECT src.*,s.uid AS segment_uid FROM item_source src JOIN segment s ON s.id=src.segment_id
            WHERE src.item_id=? ORDER BY src.start_time,src.end_time,s.uid
            """, arguments: [row["id"] as Int64]).map { source -> Source in
                guard let segmentUID: String = source["segment_uid"], !segmentUID.isEmpty else { throw StoreError.missingSegmentUID }
                return Source(segmentID: source["segment_id"], segmentUID: segmentUID, startTime: source["start_time"], endTime: source["end_time"], quote: source["quote"])
            }
        return Self.makeItem(row, sources: sources)
    }

    private static func makeItem(_ row: Row, sources: [Source]) -> Item {
        Item(id: row["id"], uid: row["uid"], conversationID: row["conversation_id"], runID: row["run_id"],
             kind: row["kind"], text: row["text"], evidence: row["evidence"], direction: row["direction"],
             personID: row["person_id"], personName: row["person_name"], threadID: row["thread_id"],
             threadTitle: row["thread_title"], dueDate: row["due_date"], confidence: row["confidence"],
             ownerState: row["owner_state"], ownerAt: row["owner_at"], lastSeenRunID: row["last_seen_run_id"],
             dupOf: row["dup_of"], sources: sources, followUpStatus: row["follow_up_status"],
             followUpOwner: row["follow_up_owner"])
    }

    private static func strictDate(_ value: String, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }

    /// The phone's current zone, read per call (R50: a conversation's day uses the zone as it is now).
    var timeZone: TimeZone { calendar().timeZone }

    /// Bumps the day's and its ISO week's rollup scope (flow 8). Shared with the conversation builder.
    func bumpScopes(_ db: Database, day: String) throws {
        // Snapshot the current zone per action; keep the conversation's persisted local date.
        // The week and both due times come from `RollupScopes`, the one place that computes them (P8).
        guard let scopes = RollupScopes.scopes(day: day, timeZone: calendar().timeZone) else { throw StoreError.invalidDay }
        let stamp = now()
        for (key, due) in [(day, scopes.dayDue), (scopes.week, scopes.weekDue)] {
            // A deadline still ahead is local 21:00 (or the week's end) in the zone the phone is in now, so a later
            // edit after a trip moves it; one that has passed stays, so an edit never pushes a due write back.
            try db.execute(sql: """
                INSERT INTO rollup_input(scope_key,rev,due_at) VALUES(?,1,?)
                ON CONFLICT(scope_key) DO UPDATE SET rev=rollup_input.rev+1,
                  due_at=CASE WHEN rollup_input.due_at IS NULL OR rollup_input.due_at>? THEN excluded.due_at ELSE rollup_input.due_at END
                """, arguments: [key, due, stamp])
        }
    }
}

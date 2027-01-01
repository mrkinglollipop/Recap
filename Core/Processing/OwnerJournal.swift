import Foundation
import GRDB

/// Flow 13 (processing.md): owner-journal replay after a restore. Steps 3 to 6 on the handed
/// database (decision 16), in one write transaction, so a kill leaves either nothing or all of
/// it applied. Rows restored with `replayed_at IS NULL` are the work; a row that cannot apply
/// yet (its conversation not built, a uid not known) keeps NULL and `retryPending` tries it again.
final class OwnerJournal {
    struct Result: Equatable {
        /// Rows marked replayed in this call, by id.
        var replayed: [Int64] = []
        /// Rows still waiting, by id.
        var waiting: [Int64] = []
        /// Hulls this call inserted or widened; steps 2 to 6 ran over these.
        var hulls: [ForgottenHull] = []
        /// The `journal_replay` run new rows were attached to, when one was needed.
        var runID: Int64?
    }

    let database: RecapDatabase
    let steps: ForgetSteps
    private let now: () -> Int64
    /// Tests: called inside the transaction just before it commits (the kill test throws here).
    var beforeCommit: () throws -> Void = {}

    /// `repository` should be built with `rewriteAfterCommit: false` for a staged restore: the
    /// rewriter's first launch after cutover owns the audio (TranscriptRepository's init).
    init(database: RecapDatabase, repository: TranscriptRepository, builder: ConversationBuilder, store: ProcessingStore,
         settings: @escaping () -> ConversationBuilder.JobSettings,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() },
         dependents: [DependentForget] = []) {
        self.database = database
        self.now = now
        steps = ForgetSteps(repository: repository, builder: builder, store: store, settings: settings, now: now, makeUID: makeUID, dependents: dependents)
    }

    /// The first replay after a restore: a new `journal_replay` run when anything needs one.
    @discardableResult func replay() throws -> Result { try run(reuseRun: false) }
    /// Later tries (after a build made the conversations that waiting rows need): the newest
    /// `journal_replay` run is reused, so one restore never mints a run per launch (decision 15).
    @discardableResult func retryPending() throws -> Result { try run(reuseRun: true) }

    /// Registration can make a pending Forget resolvable. Apply all of its effects before
    /// the receipt becomes visible, not just the audio hull that would mark the replay a no-op.
    static func replayCustodyForgets(_ db: Database, identity: CustodyRecordingIdentity, segment: Int64,
                                    repository: TranscriptRepository, previous: [JournalRange] = []) throws {
        func matches(_ range: JournalRange) -> Bool {
            (range.segmentUID == identity.uid || range.segmentUID == identity.legacyUID) &&
                range.end > range.start && range.chosenEnd > range.chosenStart
        }
        let rows = try Row.fetchAll(db, sql: """
            SELECT id,payload FROM owner_action WHERE kind='forget' AND replayed_at IS NULL
              AND (instr(payload,?)>0 OR instr(payload,?)>0) ORDER BY id
            """, arguments: [identity.uid, identity.legacyUID])
        let extra = previous.filter(matches)
        guard !rows.isEmpty || !extra.isEmpty else { return }
        let store = ProcessingStore(database: repository.database)
        let builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) })
        let journal = OwnerJournal(database: repository.database, repository: repository, builder: builder,
                                   store: store, settings: { ConversationBuilder.JobSettings.current() })
        var hulls: [ForgottenHull] = [], settled: [Int64] = [], anchors: [ForgetSteps.JournalAnchor] = []
        func apply(_ ranges: [JournalRange]) throws {
            guard !ranges.isEmpty else { return }
            _ = try journal.replayForget(db, ranges: ranges, hulls: &hulls, custodySegment: segment)
            for range in ranges {
                for uid in [identity.uid, identity.legacyUID] {
                    anchors.append(.init(segmentUID: uid, start: min(range.start, range.chosenStart), end: max(range.end, range.chosenEnd)))
                }
            }
        }
        for row in rows {
            let all = ranges(row["payload"])
            let relevant = all.filter(matches)
            try apply(relevant)
            if !relevant.isEmpty && relevant.count == all.count { settled.append(row["id"]) }
        }
        try apply(extra)
        if !hulls.isEmpty { try journal.steps.apply(db, hulls: hulls, journal: false) }
        try ForgetSteps.blankJournal(db, anchors: anchors, names: [], titles: [], madeItems: [])
        for id in settled { try journal.markReplayed(db, id, at: journal.now()) }
    }

    private func run(reuseRun: Bool) throws -> Result {
        try database.queue.write { db in
            var result = Result()
            var context = Context(reuseRun: reuseRun, now: now())
            steps.matchBounds = [:]; steps.journalCuts = [:]; steps.historicalCorrectionOwners = [:]; steps.forgottenWords = []
            steps.forgottenEditedLines = []
            // Decision 15: the run is made (or, on a retry, the newest reused) only when a row this
            // replay can act on is pending, so a replay with nothing pending writes nothing.
            // `merge`, `unmerge` and `import` rows wait for P13 and IM6 and do not count.
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM owner_action WHERE replayed_at IS NULL AND kind NOT IN ('merge','unmerge','import'))")! {
                _ = try journalRun(db, context: &context)
            }
            // Step 3: forget rows first, so no later row brings back what a forget removed.
            for row in try Row.fetchAll(db, sql: "SELECT id,payload FROM owner_action WHERE kind='forget' AND replayed_at IS NULL ORDER BY id") {
                if try replayForget(db, ranges: Self.ranges(row["payload"]), hulls: &result.hulls) {
                    try markReplayed(db, row["id"], at: context.now); result.replayed.append(row["id"])
                } else { result.waiting.append(row["id"]) }
            }
            // Step 4: every other row in journal order.
            for row in try Row.fetchAll(db, sql: "SELECT id,uid,kind,at,item_uid,payload FROM owner_action WHERE kind!='forget' AND replayed_at IS NULL ORDER BY id") {
                if try replayAction(db, row, context: &context) {
                    try markReplayed(db, row["id"], at: context.now); result.replayed.append(row["id"])
                } else { result.waiting.append(row["id"]) }
            }
            // Step 5: steps 2 to 6 of Forget once, over what this call inserted or widened, without
            // a new journal row (the forget rows are the journal).
            if !result.hulls.isEmpty {
                try steps.apply(db, hulls: result.hulls, journal: false)
                if let root = database.storageRoot { try HostedSummaryOutbox.eraseAfterTransaction(db, in: root) }
            }
            // Step 6: every row blanked by every forget row's ranges (decision 21: the wider of the
            // journal's hull and chosen bounds), whether or not the segment exists here.
            try ForgetSteps.blankJournal(db, anchors: try Self.journalAnchors(db), names: [], titles: [], madeItems: [])
            result.runID = context.runID
            result.waiting.sort()
            try beforeCommit()
            return result
        }
    }

    private func markReplayed(_ db: Database, _ id: Int64, at: Int64) throws {
        try db.execute(sql: "UPDATE owner_action SET replayed_at=? WHERE id=?", arguments: [at, id])
    }

    // MARK: - Step 3

    struct JournalRange: Equatable {
        let segmentUID: String, start: Int64, end: Int64, chosenStart: Int64, chosenEnd: Int64
        /// Owner cut points inside a line the forget kept a side of; empty in older rows.
        var cuts: [Int64] = []
        var custodyLegacyUID: String?
        var custodyStart: Int64?
    }

    static func ranges(_ payload: String) -> [JournalRange] {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
              let ranges = object["ranges"] as? [[String: Any]] else { return [] }
        return ranges.compactMap { range in
            guard let uid = range["segment_uid"] as? String, !uid.isEmpty,
                  let start = (range["start_time"] as? NSNumber)?.int64Value, let end = (range["end_time"] as? NSNumber)?.int64Value else { return nil }
            let chosenStart = (range["chosen_start"] as? NSNumber)?.int64Value ?? start
            let chosenEnd = (range["chosen_end"] as? NSNumber)?.int64Value ?? end
            let cuts = (range["cuts"] as? [NSNumber])?.map(\.int64Value) ?? []
            let custodyUID = range["custody_uid"] as? String
            return JournalRange(segmentUID: custodyUID ?? uid, start: start, end: end, chosenStart: chosenStart, chosenEnd: chosenEnd, cuts: cuts,
                                custodyLegacyUID: custodyUID == nil ? range["custody_legacy_uid"] as? String : uid,
                                custodyStart: (range["custody_start_ms"] as? NSNumber)?.int64Value)
        }
    }

    static func journalAnchors(_ db: Database) throws -> [ForgetSteps.JournalAnchor] {
        try String.fetchAll(db, sql: "SELECT payload FROM owner_action WHERE kind='forget' ORDER BY id").flatMap { payload in
            ranges(payload).flatMap { range in
                ([range.segmentUID] + [range.custodyLegacyUID].compactMap { $0 }).map {
                    ForgetSteps.JournalAnchor(segmentUID: $0, start: min(range.start, range.chosenStart), end: max(range.end, range.chosenEnd))
                }
            }
        }
    }

    /// Recreates each range on its segment: transcription's forget at the chosen bounds, then the
    /// journal's hull where it is wider (R106, decision 21). True when every range resolved.
    private func replayForget(_ db: Database, ranges: [JournalRange], hulls: inout [ForgottenHull], custodySegment: Int64? = nil) throws -> Bool {
        guard !ranges.isEmpty else { return true }  // nothing to apply; the row carries no range
        var resolved = true
        for range in ranges {
            guard let segmentID = try custodySegment ?? CustodyRecordingIdentity.segmentID(db, uid: range.segmentUID)
                    ?? CustodyRecordingIdentity.repairPathless(db, uid: range.segmentUID, legacyUID: range.custodyLegacyUID, start: range.custodyStart) else {
                resolved = false; continue
            }
            let chosenStart = range.chosenStart, chosenEnd = max(range.chosenEnd, range.chosenStart + 1)
            // A line the owner's Separate cut keeps the other conversation's words, as the live forget did,
            // by the cuts the row carries even when the restored ledger predates that Separate.
            let cutLines = try ForgetSteps.cutLines(db, segmentID: segmentID, start: chosenStart, end: chosenEnd, extraCuts: range.cuts)
            let nearby = try ForgetSteps.nearby(db, segmentID: segmentID, start: chosenStart, end: chosenEnd)
            let changes = try ForgetSteps.lastChange(db)
            let correctionOwners = try ForgetSteps.correctionOwners(db, segmentID: segmentID,
                                                                     start: min(range.start, chosenStart) - ForgetSteps.widening,
                                                                     end: max(range.end, chosenEnd) + ForgetSteps.widening)
            // DEL2: the words this replay deletes, read first, so step 5 can tell a recap that quotes them.
            let lines = try ForgetSteps.lines(db, segmentID: segmentID, start: min(range.start, chosenStart) - ForgetSteps.widening,
                                              end: max(range.end, chosenEnd) + ForgetSteps.widening)
            let edited = try ForgetSteps.editedLines(db, segmentID: segmentID, start: min(range.start, chosenStart) - ForgetSteps.widening,
                                                     end: max(range.end, chosenEnd) + ForgetSteps.widening)
            var hull: ForgottenHull
            var changed = false
            if let row = try Row.fetchOne(db, sql: """
                SELECT f.id,f.segment_id,s.uid,f.start_time,f.end_time,f.chosen_start,f.chosen_end FROM forgotten_range f
                JOIN segment s ON s.id=f.segment_id WHERE f.segment_id=? AND f.chosen_start=? AND f.chosen_end=? ORDER BY f.id DESC LIMIT 1
                """, arguments: [segmentID, chosenStart, chosenEnd]) {
                hull = try ForgetSteps.hull(row)
            } else {
                try steps.repository.forget(segmentID: segmentID, start: chosenStart, end: chosenEnd, in: db)
                hull = try ForgetSteps.newestHull(db, segmentID: segmentID)
                changed = true
            }
            let start = min(hull.start, range.start, chosenStart), end = max(hull.end, range.end, chosenEnd)
            if start < hull.start || end > hull.end {
                try db.execute(sql: "UPDATE forgotten_range SET start_time=?,end_time=? WHERE id=?", arguments: [start, end, hull.id])
                try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?",
                               arguments: [segmentID, Double(end) / 1000, Double(start) / 1000])
                try TranscriptRepository.signalForget(in: db, segmentID: segmentID, start: start, end: end, insertedRange: false)
                hull = ForgottenHull(id: hull.id, segmentID: hull.segmentID, segmentUID: hull.segmentUID, start: start, end: end,
                                     chosenStart: hull.chosenStart, chosenEnd: hull.chosenEnd)
                changed = true
            }
            steps.historicalCorrectionOwners[hull.id, default: []].formUnion(correctionOwners.compactMap { owner in
                ForgetSteps.overlaps(start: owner.start, end: owner.end, hull: hull) ? owner.conversationID : nil
            })
            if changed {
                let kept = try ForgetSteps.keepOtherSide(db, cutLines, start: chosenStart, end: chosenEnd, hull: (hull.start, hull.end), strict: false)
                steps.matchBounds[hull.id] = try ForgetSteps.narrow(db, segmentID: segmentID, chosen: (chosenStart, chosenEnd), hull: (hull.start, hull.end),
                                                                    nearby: nearby, kept: kept, changesAfter: changes)
                hulls.removeAll { $0.id == hull.id }; hulls.append(hull)
            }
            steps.forgottenEditedLines += edited.filter { ForgetSteps.overlaps(start: $0.start, end: $0.end, hull: hull) }
            // After the other side of a cut line is back: its words were kept, not deleted.
            steps.forgottenWords += try ForgetSteps.forgottenText(db, segmentID: segmentID, before: lines, hull: hull,
                                                                  start: min(range.start, chosenStart) - ForgetSteps.widening,
                                                                  end: max(range.end, chosenEnd) + ForgetSteps.widening)
        }
        return resolved
    }

    // MARK: - Step 4

    private struct Context {
        let reuseRun: Bool
        let now: Int64
        var runID: Int64?
    }

    /// The owner state an action leaves (decision 14). nil: the row has no item effect here.
    static func appliedKind(_ kind: String) -> String? {
        switch kind {
        case "edit": return "edit"
        case "confirm", "done", "handoff": return "confirm"
        case "drop", "not-mine": return "drop"
        default: return nil
        }
    }

    /// True when the row is settled (applied, or settled with no effect).
    private func replayAction(_ db: Database, _ row: Row, context: inout Context) throws -> Bool {
        let kind: String = row["kind"]
        if let object = (try? JSONSerialization.jsonObject(with:Data((row["payload"] as String).utf8))) as? [String:Any] {
            // DEL-4: an edit whose words a delete took keeps only its ids; it settles with no effect.
            if object[ForgetSteps.forgottenEditKey] != nil, object["mcp4"] != nil || object["mcp4_undo"] != nil { return true }
            if let raw = object["mcp4"] as? String {
                let item = try JSONDecoder().decode(ClaudeFeedItem.self,from:Data(raw.utf8))
                // External destinations are never written again during journal restore. FU1's handoff
                // journal recreates a reminder's local follow-up using stable source anchors.
                if ["create_event","create_reminder","delete_conversation"].contains(item.kind) { return true }
                // PRF1: profile rows restore with the snapshot, like the owner's own profile edits (which are not
                // journaled). Applying a profile correction again could repeat a remove, move or edit.
                if item.kind == "update_person", item.payload.profile != nil { return true }
                // The action's own journal time, so its replayed Undo still matches what it wrote (Audit 2 #8).
                do { _ = try ClaudeEdits.apply(item,key:row["uid"],db:db,database:database,at:row["at"],replaying:true); return true }
                catch is ClaudeFeedRejection { return false }
            }
            if let raw = object["mcp4_undo"] as? String {
                let undo = try JSONDecoder().decode(ClaudeEditUndo.self,from:Data(raw.utf8))
                if undo.audio != nil && !undo.deleteCanRestore { return true }
                if undo.audio == nil, let cid = undo.conversationID, try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM conversation WHERE id=?)",arguments:[cid]) != true { return false }
                try undo.runReplay(db)
                if let day = undo.day { try steps.store.bumpScopes(db,day:day) }
                return true
            }
        }
        switch kind {
        case "transcript-correction":
            guard let payload = (try? JSONSerialization.jsonObject(with: Data((row["payload"] as String).utf8))) as? [String: Any] else { return false }
            do {
                var replayed = false
                try db.inSavepoint {
                    replayed = try TranscriptCorrections.replay(db, payload: payload, now: context.now)
                    return replayed ? .commit : .rollback
                }
                return replayed
            } catch is ClaudeFeedRejection {
                return false
            }
        case "voice-sample-delete":
            guard let payload = (try? JSONSerialization.jsonObject(with: Data((row["payload"] as String).utf8))) as? [String: Any],
                  let id = payload["enrollment_id"] as? String, !id.isEmpty else { return false }
            try SpeakerStore(database: database).replayEnrollmentDeletion(db, id: id)
            return true
        case "made-rename", "made-delete":
            return true  // made items are F-slice data with no table here; nothing to apply
        case "merge", "unmerge", "import":
            return false  // owned by the combine (R37) and import (IM6) replays; left for them
        default: break
        }
        guard let applied = Self.appliedKind(kind),
              let payload = (try? JSONSerialization.jsonObject(with: Data((row["payload"] as String).utf8))) as? [String: Any],
              let uid = (payload["uid"] as? String) ?? (row["item_uid"] as String?), !uid.isEmpty else { return false }
        let ownerAt = (payload["owner_at"] as? NSNumber)?.int64Value ?? (row["at"] as Int64)
        let state = applied == "edit" ? "edited" : applied == "confirm" ? "confirmed" : "dropped"

        var itemID = try Int64.fetchOne(db, sql: "SELECT id FROM item WHERE uid=?", arguments: [uid])
        if let id = itemID {
            // Fix 1 round (finding 3): a row applied again to an item already in its state changes
            // nothing, its day's rollup scope included, so replaying a replayed journal is a no-op.
            let snapshot = "SELECT kind,text,evidence,direction,person_id,thread_id,due_date,owner_state,owner_at,dup_of FROM item WHERE id=?"
            let before = try Row.fetchOne(db, sql: snapshot, arguments: [id])
            // Hunt 3 SYNC-3: an older action never overwrites a newer owner decision already on the item, as when Restore
            // reads an action from a former backup phone that the newer snapshot had already moved past.
            // A hand-off record still comes back: it says the item was sent, whatever the item says now.
            if let current = before?["owner_at"] as Int64?, current > ownerAt {
                return try settleHandoff(db, kind, payload, row, itemID: id, uid: uid, text: (payload["text"] as? String) ?? "")
            }
            if applied == "edit" {
                guard let fields = Self.fields(payload) else { return false }
                let named = try person(db, payload["person_name"] as? String, context: &context)
                let item = try Row.fetchOne(db, sql: "SELECT conversation_id,run_id,person_id FROM item WHERE id=?", arguments: [id])
                try db.execute(sql: """
                    UPDATE item SET kind=?,text=?,evidence=?,direction=?,person_id=?,thread_id=?,due_date=?,owner_state='edited',owner_at=?,dup_of=NULL WHERE id=?
                    """, arguments: [fields.kind, fields.text, fields.evidence, fields.direction, named,
                                     try thread(db, payload["thread_title"] as? String, context: &context),
                                     fields.dueDate, ownerAt, id])
                // IPL1: as the owner's edit did on the phone, the named person is on the recap.
                if let item {
                    try PersonConversationLinks.itemPersonChanged(db, conversation: item["conversation_id"], from: item["person_id"], to: named, run: item["run_id"])
                }
            } else {
                // As the store's confirm: an edited item stays edited, and keeping clears the repeat flag.
                try db.execute(sql: """
                    UPDATE item SET owner_state=CASE WHEN ?='confirmed' AND owner_state!='none' THEN owner_state ELSE ? END,owner_at=?,
                      dup_of=CASE WHEN ?='confirmed' THEN NULL ELSE dup_of END WHERE id=?
                    """, arguments: [state, state, ownerAt, state, id])
                if state == "dropped", let item = try Row.fetchOne(db, sql: "SELECT conversation_id,run_id,person_id FROM item WHERE id=?", arguments: [id]) {
                    try PersonConversationLinks.itemPersonChanged(db, conversation: item["conversation_id"], from: item["person_id"], to: nil, run: item["run_id"])
                }
            }
            if try Row.fetchOne(db, sql: snapshot, arguments: [id]) != before { try bumpDay(db, item: id) }
        } else {
            let sources = Self.sources(payload)
            // A source inside a forgotten range: the item is gone for good (flow 13 step 4).
            for source in sources {
                guard let segment = try CustodyRecordingIdentity.segmentID(db, uid: source.segmentUID) else { continue }
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND start_time<? AND ?<end_time)",
                                     arguments: [segment, max(source.end, source.start + 1), source.start])! { return try settleHandoff(db, kind, payload, row, itemID: nil, uid: uid, text: "") }
            }
            guard let first = sources.first, let fields = Self.fields(payload),
                  let segments = try resolve(db, sources),
                  let conversation = try replayConversation(db, segment: segments.first, at: first.start) else { return false }
            let run = try journalRun(db, context: &context)
            let named = try person(db, payload["person_name"] as? String, context: &context)
            try db.execute(sql: """
                INSERT INTO item(uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,owner_state,owner_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [uid, conversation, run, fields.kind, fields.text, fields.evidence, fields.direction, named,
                                 try thread(db, payload["thread_title"] as? String, context: &context),
                                 fields.dueDate, fields.confidence, state, ownerAt])
            let id = db.lastInsertedRowID
            if state != "dropped" { try PersonConversationLinks.itemPersonChanged(db, conversation: conversation, from: nil, to: named, run: run) }
            for (source, segment) in zip(sources, segments) {
                try db.execute(sql: "INSERT OR IGNORE INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?)",
                               arguments: [id, segment, source.start, source.end, source.quote])
            }
            // R140: the item's provenance comes back with it; the shared replay run vouches for nothing.
            if let spans = Self.inputSpans(payload) {
                for span in spans { try db.execute(sql: "INSERT INTO item_input(item_id,start_time,end_time) VALUES(?,?,?)", arguments: [id, span[0], span[1]]) }
            } else {
                try db.execute(sql: "INSERT INTO item_input(item_id,unknown) VALUES(?,1)", arguments: [id])
            }
            itemID = id
            try bumpDay(db, item: id)
        }
        return try settleHandoff(db, kind, payload, row, itemID: itemID, uid: uid, text: (payload["text"] as? String) ?? "")
    }

    /// A `handoff` row also restores its hand-off record as `sent`, never sent again (R44).
    private func settleHandoff(_ db: Database, _ kind: String, _ payload: [String: Any], _ row: Row, itemID: Int64?, uid: String, text: String) throws -> Bool {
        guard kind == "handoff" else { return true }
        // The hand-off slice owns the record's shape: a nested "handoff" object, or its keys at the top level.
        let nested = payload["handoff"] as? [String: Any]
        let record = nested ?? payload
        guard let destination = record["destination"] as? String, ["reminders", "notion"].contains(destination) else { return true }
        let handoffUID = (record["handoff_uid"] as? String) ?? (nested?["uid"] as? String) ?? (row["uid"] as String)
        let at = (record["sent_at"] as? NSNumber)?.int64Value ?? (row["at"] as Int64)
        try db.execute(sql: """
            INSERT OR IGNORE INTO handoff(uid,item_id,item_uid,destination,target_id,state,external_id,sent_text,created_at,sent_at)
            VALUES(?,?,?,?,'','sent',?,?,?,?)
            """, arguments: [handoffUID, itemID, uid, destination, record["external_id"] as? String, itemID == nil ? "" : text, at, at])
        guard db.changesCount > 0 else { return true }
        let handoff = db.lastInsertedRowID
        for source in Self.sources(payload) {
            guard let segment = try CustodyRecordingIdentity.segmentID(db, uid: source.segmentUID) else { continue }
            try db.execute(sql: "INSERT OR IGNORE INTO handoff_source(handoff_id,segment_id,start_time,end_time) VALUES(?,?,?,?)",
                           arguments: [handoff, segment, source.start, source.end])
        }
        return true
    }

    private struct Fields { let kind, text, evidence, direction, dueDate, confidence: String }
    private static func fields(_ payload: [String: Any]) -> Fields? {
        let kind = payload["kind"] as? String ?? "", direction = payload["direction"] as? String ?? "none"
        let confidence = payload["confidence"] as? String ?? "medium"
        guard ["promise", "decision", "fact"].contains(kind), ["i_owe", "owed_to_me", "none"].contains(direction),
              ["high", "medium", "low"].contains(confidence) else { return nil }
        return Fields(kind: kind, text: payload["text"] as? String ?? "", evidence: payload["evidence"] as? String ?? "",
                      direction: direction, dueDate: payload["due_date"] as? String ?? "", confidence: confidence)
    }

    /// R140: the spans of the payload's `"inputs"` (`ProcessingStore.journalInputs`). Nil, so the item's provenance is
    /// unknown, for an entry with none (older entries), one that says unknown, and anything malformed or empty.
    static func inputSpans(_ payload: [String: Any]) -> [[Int64]]? {
        guard let inputs = payload["inputs"] as? [String: Any], inputs["unknown"] == nil,
              let raw = inputs["spans"] as? [Any], !raw.isEmpty else { return nil }
        var spans: [[Int64]] = []
        for entry in raw {
            guard let pair = entry as? [NSNumber], pair.count == 2 else { return nil }
            let start = pair[0].int64Value, end = pair[1].int64Value
            guard start <= end else { return nil }
            spans.append([start, end])
        }
        return Array(Set(spans)).sorted { ($0[0], $0[1]) < ($1[0], $1[1]) }
    }

    struct Source: Equatable { let segmentUID: String; let start: Int64; let end: Int64; let quote: String }
    static func sources(_ payload: [String: Any]) -> [Source] {
        (payload["sources"] as? [[String: Any]] ?? []).compactMap { source in
            guard let uid = source["segment_uid"] as? String, let start = (source["start_time"] as? NSNumber)?.int64Value,
                  let end = (source["end_time"] as? NSNumber)?.int64Value else { return nil }
            return Source(segmentUID: uid, start: start, end: end, quote: source["quote"] as? String ?? "")
        }
    }
    /// Every source's segment by uid, or nil when any is unknown here (the row waits).
    private func resolve(_ db: Database, _ sources: [Source]) throws -> [Int64]? {
        var ids: [Int64] = []
        for source in sources {
            guard let id = try CustodyRecordingIdentity.segmentID(db, uid: source.segmentUID) else { return nil }
            ids.append(id)
        }
        return ids.isEmpty ? nil : ids
    }

    /// The conversation a replayed item goes on (C3): an import segment's item goes on its import's
    /// conversation; any other goes on the pendant conversation whose span holds the first source.
    private func replayConversation(_ db: Database, segment: Int64?, at start: Int64) throws -> Int64? {
        if let segment, let importID = try Int64.fetchOne(db, sql: "SELECT import_id FROM segment WHERE id=?", arguments: [segment]) {
            return try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE state!='merged' AND import_id=?", arguments: [importID])
        }
        return try Int64.fetchOne(db, sql: """
            SELECT id FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time<=? AND ?<=end_time ORDER BY start_time,id LIMIT 1
            """, arguments: [start, start])
    }

    private func bumpDay(_ db: Database, item: Int64) throws {
        if let day = try String.fetchOne(db, sql: "SELECT c.day FROM item i JOIN conversation c ON c.id=i.conversation_id WHERE i.id=?", arguments: [item]) {
            try steps.store.bumpScopes(db, day: day)
        }
    }

    /// The run new rows attach to (decision 15): new for `replay()`, the newest for `retryPending()`.
    private func journalRun(_ db: Database, context: inout Context) throws -> Int64 {
        if let id = context.runID { return id }
        if context.reuseRun, let id = try Int64.fetchOne(db, sql: "SELECT id FROM run WHERE kind='journal_replay' ORDER BY id DESC LIMIT 1") {
            context.runID = id; return id
        }
        try db.execute(sql: """
            INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
            VALUES(NULL,'journal_replay','restore',0,'journal','journal',0,0,'','journal',0,1,?)
            """, arguments: [context.now])
        context.runID = db.lastInsertedRowID
        return db.lastInsertedRowID
    }

    /// Matched by name ignoring case (Unicode-aware, in Swift), or made with the replay run.
    private func person(_ db: Database, _ name: String?, context: inout Context) throws -> Int64? {
        guard let name, !name.isEmpty else { return nil }
        let key = name.lowercased()
        for row in try Row.fetchAll(db, sql: "SELECT id,name FROM person ORDER BY owner_named DESC,id") where (row["name"] as String).lowercased() == key {
            return row["id"]
        }
        let run = try journalRun(db, context: &context)
        try db.execute(sql: "INSERT INTO person(name,owner_named,run_id) VALUES(?,0,?)", arguments: [name, run])
        return db.lastInsertedRowID
    }
    private func thread(_ db: Database, _ title: String?, context: inout Context) throws -> Int64? {
        guard let title, !title.isEmpty else { return nil }
        let key = title.lowercased()
        for row in try Row.fetchAll(db, sql: "SELECT id,title FROM thread ORDER BY owner_named DESC,id") where (row["title"] as String).lowercased() == key {
            return row["id"]
        }
        let run = try journalRun(db, context: &context)
        try db.execute(sql: "INSERT INTO thread(title,owner_named,run_id) VALUES(?,0,?)", arguments: [title, run])
        return db.lastInsertedRowID
    }
}

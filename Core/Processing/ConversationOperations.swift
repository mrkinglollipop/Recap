import Foundation
import GRDB

/// CS1: the shared, durable operations used by extraction and PT0. Lines are one-based,
/// matching c1…cN in extraction input. A split starts the right side at the selected line.
final class ConversationOperations {
    enum OperationError: Error, Equatable { case missingConversation, importedConversation, invalidLine, overlappingLines, notAdjacent, hardGap, missingOperation, alreadyUndone }
    struct UndoToken: Equatable { let id: Int64 }
    enum Origin: String { case manual, model, signal }
    let store: ProcessingStore
    let settings: () -> ConversationBuilder.JobSettings
    let tuning: ConversationBoundarySignals.Tuning
    let now: () -> Int64
    init(store: ProcessingStore, settings: @escaping () -> ConversationBuilder.JobSettings = { .current() },
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         tuning: ConversationBoundarySignals.Tuning = .init()) {
        self.store = store; self.settings = settings; self.now = now; self.tuning = tuning
    }
    @discardableResult func separate(_ conversation: Int64, at line: Int) throws -> UndoToken {
        try store.database.queue.write { try separate($0, conversation, at: line) }
    }
    @discardableResult func separate(_ db: Database, _ conversation: Int64, at line: Int) throws -> UndoToken {
        _ = try Self.conversation(db, conversation)
        let lines = try ConversationTranscript.read(db, conversationID: conversation, store: store)!.lines
        guard line >= 1, line <= lines.count else { throw OperationError.invalidLine }
        return try separate(db, conversation, lines: lines, line: line - 1, word: 0)
    }
    /// The right side starts at word `word` of line `index` (zero-based). A cut inside a chunk (a
    /// speaker piece or a sentence) is durable only where the transcript reader would put exactly
    /// that word and the ones after it on the right (`TranscriptCut`); a whole chunk cuts at its start.
    func separate(_ db: Database, _ conversation: Int64, lines: [ProcessingStore.TranscriptLine], line index: Int, word: Int,
                  rebuilding: Bool = true) throws -> UndoToken {
        let row = try Self.conversation(db, conversation)
        let line = lines[index]
        let first = (line.wordRange?.lowerBound ?? 0) + word
        var point = line.startTime
        if let id = line.chunkID, let chunk = try Row.fetchOne(db, sql: """
            SELECT CAST(round(start_time*1000) AS INTEGER) AS start_ms,CAST(round(end_time*1000) AS INTEGER) AS end_ms,text,words,owner_edited
            FROM transcript_chunk WHERE id=?
            """, arguments: [id]) {
            let start: Int64 = chunk["start_ms"], end: Int64 = chunk["end_ms"]
            if first == 0 { point = start } else {
                let words = TranscriptWordCodec.decode(chunk["words"], chunkStart: UInt64(clamping: start))
                guard let words, first < words.count else { throw OperationError.invalidLine }
                point = TranscriptCut.clocks(words, chunkStart: start)[first]
                let share = TranscriptCut.share(chunkStart: start, chunkEnd: end, words: words, text: chunk["text"], ownerEdited: chunk["owner_edited"],
                                                start: point, end: Int64.max, cuts: [point])
                guard share == .words(first..<words.count) else { throw OperationError.invalidLine }
            }
        } else if first > 0 { throw OperationError.invalidLine }
        guard point > (row["start_time"] as Int64) else { throw OperationError.invalidLine }
        // Earlier pieces of the same chunk go left by their words' clocks (checked above); any
        // other earlier line must end by the cut, or the split would move it unpredictably.
        guard lines.prefix(index).allSatisfy({ ($0.chunkID != nil && $0.chunkID == line.chunkID && first > 0) || ($0.endTime <= point && $0.startTime < point) }) else {
            throw OperationError.overlappingLines
        }
        // Every later line must go right too: the builder places another chunk by its start, so a
        // chunk of an overlapping stream that starts before the cut would stay on the left.
        for later in lines.suffix(from: index + 1) where !(later.chunkID != nil && later.chunkID == line.chunkID) {
            let start = try later.chunkID.flatMap { id in
                try Int64.fetchOne(db, sql: "SELECT CAST(round(start_time*1000) AS INTEGER) FROM transcript_chunk WHERE id=?", arguments: [id])
            } ?? later.startTime
            guard start >= point else { throw OperationError.overlappingLines }
        }
        let token = try record(db, kind: "split", start: row["start_time"], end: row["end_time"], point: point, origin: .manual)
        if rebuilding { try settleSeparate(db, start: row["start_time"], end: row["end_time"], cuts: [(point, token)]) }
        return token
    }
    @discardableResult func combine(_ a: Int64, _ b: Int64) throws -> UndoToken {
        try store.database.queue.write { db in
            let token = try combine(db, a, b, origin: .manual)
            try rebuild(db)
            return token
        }
    }
    @discardableResult func markNotConversation(_ conversation: Int64, _ value: Bool = true, reason: ConversationLearning.Reason = .other) throws -> UndoToken {
        try store.database.queue.write { db in
            let row = try Self.conversation(db, conversation)
            let features = try ConversationLearning.features(db, conversation: row, root: store.database.storageRoot, timeZone: store.timeZone)
            let token = try mark(db, row, value: value, reason: value ? reason.rawValue : nil, origin: .manual)
            try ConversationLearning.label(db, conversation: row, token: token, features: features, store: store, settings: settings(), now: now())
            // R173: a conversation the pre-filter hid had no model call; shown again, it gets its recap.
            if !value { try Self.queueIfNeverExtracted(db, row, settings: settings(), now: now()) }
            try store.bumpScopes(db, day: row["day"])
            return token
        }
    }
    /// Unlink the occurrence, rebuild without its hints, then refresh every recap that used it.
    func unlinkCalendar(_ conversation: Int64) throws {
        try store.database.queue.write { db in
            _ = try Self.conversation(db, conversation)
            guard let event = try ConversationHints.invite(db, conversation: conversation) else { return }
            let affected = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation WHERE calendar_event_id=? AND state!='merged'", arguments: [event.id])
            try db.execute(sql: "UPDATE calendar_event SET unlinked=1 WHERE id=?", arguments: [event.id])
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=NULL WHERE calendar_event_id=?", arguments: [event.id])
            try rebuild(db)
            // Visible recaps only: a hidden one (owner's choice or the brief pre-filter) gets no model call, as at close.
            for row in try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,transcript_rev,day FROM conversation WHERE state='closed' AND import_id IS NULL AND ambient=0") {
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
                guard affected.contains(where: { ($0["start_time"] as Int64) < end && start < ($0["end_time"] as Int64) }) else { continue }
                let id: Int64 = row["id"]
                let rev = (row["transcript_rev"] as Int64) + 1
                try db.execute(sql: "UPDATE conversation SET transcript_rev=? WHERE id=?", arguments: [rev, id])
                try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "stale", settings: settings(), now: now(), route: "live")
                try store.bumpScopes(db, day: row["day"])
            }
        }
    }
    func undo(_ token: UndoToken) throws {
        try store.database.queue.write { try undo($0, token) }
    }
    func undo(_ db: Database, _ token: UndoToken) throws { try undo(db, [token]) }
    /// SEP3: one Undo for operations made together (a Separate at several cuts): every one is marked undone, then the
    /// conversations are rebuilt once, so no in-between grouping is ever written. A Separate's whole recap comes back once.
    func undo(_ tokens: [UndoToken]) throws {
        try store.database.queue.write { try undo($0, tokens) }
    }
    func undo(_ db: Database, _ tokens: [UndoToken]) throws {
        var rows: [Row] = []
        for token in tokens {
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation_adjustment WHERE id=?", arguments: [token.id]) else { throw OperationError.missingOperation }
            guard (row["undone_at"] as Int64?) == nil else { throw OperationError.alreadyUndone }
            rows.append(row)
        }
        guard !rows.isEmpty else { return }
        var revive = Set<Int64>()
        for row in rows {
            let id: Int64 = row["id"]
            try db.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE id=?", arguments: [now(), id])
            guard (row["kind"] as String) == "combine" else { continue }
            if let right = row["right_conversation_id"] as Int64? { revive.insert(right) }
            // The owner's combine of several cards is one Undo: its other join points go too (combineAny).
            guard (row["origin"] as String) == "manual" else { continue }
            let others = try Row.fetchAll(db, sql: """
                SELECT id,right_conversation_id FROM conversation_adjustment
                WHERE kind='combine' AND origin='manual' AND undone_at IS NULL AND start_time=? AND end_time=? AND created_at=? AND id!=?
                """, arguments: [row["start_time"] as Int64, row["end_time"] as Int64, row["created_at"] as Int64, id])
            for other in others {
                try db.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE id=?", arguments: [now(), other["id"] as Int64])
                if let right = other["right_conversation_id"] as Int64? { revive.insert(right) }
            }
        }
        try undoSeparateSideEffects(db, rows)
        try ConversationLearning.retrain(db, store: store, settings: settings(), now: now())
        let versions = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM recap_version") ?? 0
        try rebuild(db, reviving: revive)
        // Splits made together share their card's span, so one restore covers them all.
        var restored = Set<[Int64]>()
        for row in rows where (row["kind"] as String) == "split" && (row["origin"] as String) == "manual" {
            guard restored.insert([row["start_time"] as Int64, row["end_time"] as Int64]).inserted else { continue }
            try restoreSeparatedRecap(db, row, versionsThrough: versions)
        }
        var days = Set<String>()
        for row in rows {
            days.formUnion(try String.fetchAll(db, sql: "SELECT DISTINCT day FROM conversation WHERE import_id IS NULL AND end_time>=? AND start_time<=?",
                                               arguments: [row["start_time"] as Int64, row["end_time"] as Int64]))
        }
        for day in days.sorted() { try store.bumpScopes(db, day: day) }
    }
    /// Undo of the owner's Separate gives the card back the recap that Separate kept in Versions
    /// (the whole card's, saved by that card's span before this Undo ran), as the owner last read
    /// it, instead of buying and writing a new one. The halves' recaps stay in Versions. With no
    /// such version (the card had no recap yet), the recap the rebuild queued is written.
    private func restoreSeparatedRecap(_ db: Database, _ adjustment: Row, versionsThrough last: Int64) throws {
        guard (adjustment["at_time"] as Int64?) != nil,
              let version = try Row.fetchOne(db, sql: """
                SELECT id,conversation_id FROM recap_version WHERE source='Regroup' AND span_start=? AND span_end=? AND id<=?
                ORDER BY id DESC LIMIT 1
                """, arguments: [adjustment["start_time"] as Int64, adjustment["end_time"] as Int64, last]) else { return }
        // The card that version was saved on, or the one it has since been merged into.
        var id: Int64 = version["conversation_id"]
        var seen: Set<Int64> = [id]
        while let next = try Int64.fetchOne(db, sql: "SELECT merged_into FROM conversation WHERE id=? AND state='merged'", arguments: [id]),
              seen.insert(next).inserted { id = next }
        // Only onto the card that Separate cut, rejoined whole: a later Separate inside it (A|BC, then
        // B|C, then Undo of the first gives AB|C) leaves a card the whole recap doesn't describe.
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND state!='merged' AND import_id IS NULL AND start_time=? AND end_time=?)
            """, arguments: [id, adjustment["start_time"] as Int64, adjustment["end_time"] as Int64]) == true else { return }
        do { try RecapVersionStore.restore(db, versionID: version["id"], conversationID: id, now: now()) }
        catch ProcessingStore.StoreError.itemNotFound { return }  // no run stands behind it: the queued recap is written instead
    }
    /// PT0 can list automatic and manual decisions with their tokens, including undone decisions.
    func history() throws -> [Row] { try store.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM conversation_adjustment ORDER BY id") } }

    static func conversation(_ db: Database, _ id: Int64) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) else { throw OperationError.missingConversation }
        guard (row["import_id"] as Int64?) == nil else { throw OperationError.importedConversation }
        return row
    }
    @discardableResult func record(_ db: Database, kind: String, start: Int64, end: Int64, point: Int64? = nil,
                                  value: Bool? = nil, previous: Bool? = nil, rightID: Int64? = nil, reason: String? = nil, origin: Origin,
                                  createdAt: Int64? = nil) throws -> UndoToken {
        try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,value,previous_value,right_conversation_id,reason,created_at) VALUES(?,?,?,?,?,?,?,?,?,?)",
                       arguments: [kind, origin.rawValue, start, end, point, value, previous, rightID, reason, createdAt ?? now()])
        return UndoToken(id: db.lastInsertedRowID)
    }
    func rebuild(_ db: Database, reviving conversations: Set<Int64> = [], writtenSplit: Int64? = nil) throws {
        let builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: now, settings: settings, tuning: tuning)
        builder.writtenSplit = writtenSplit
        try builder.rebuildAll(db, reviving: conversations)
    }
    /// A recap reply's own cuts or joins, all inside its conversation [start, end]: regroups only the stretch
    /// around it (`ConversationBuilder.rebuild(around:)`), not the whole library.
    private func rebuild(_ db: Database, around start: Int64, to end: Int64, writtenSplit: Int64? = nil) throws {
        let builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: now, settings: settings, tuning: tuning)
        builder.writtenSplit = writtenSplit
        try builder.rebuild(db, around: start, to: end)
    }
    @discardableResult private func mark(_ db: Database, _ row: Row, value: Bool, reason: String? = nil, origin: Origin) throws -> UndoToken {
        let token = try record(db, kind: "ambient", start: row["start_time"], end: row["end_time"], value: value, previous: row["ambient"],
                               reason: value ? reason : nil, origin: origin)
        try db.execute(sql: "UPDATE conversation SET ambient=?,hidden_reason=? WHERE id=?", arguments: [value, value ? reason : nil, row["id"] as Int64])
        return token
    }
    private func combine(_ db: Database, _ a: Int64, _ b: Int64, origin: Origin) throws -> UndoToken {
        let rows = try [Self.conversation(db, a), Self.conversation(db, b)].sorted { ($0["start_time"] as Int64) < ($1["start_time"] as Int64) }
        let left = rows[0], right = rows[1]
        let end: Int64 = left["end_time"], start: Int64 = right["start_time"]
        guard a != b, start >= end else { throw OperationError.notAdjacent }
        // R173: the owner's Combine always wins; the model may join only across a soft pause.
        guard origin == .manual || start - end < ConversationRules.hardGap else { throw OperationError.hardGap }
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time>? AND start_time<?", arguments: [left["start_time"] as Int64, start]) == 0 else { throw OperationError.notAdjacent }
        return try record(db, kind: "combine", start: left["start_time"], end: right["end_time"], point: start, rightID: right["id"], origin: origin)
    }
    static func applyAmbient(_ db: Database) throws {
        // Replay from the first recorded baseline, so even out-of-order Undo restores the
        // right classification. New children inherit the decision at their first line.
        let history = try Row.fetchAll(db, sql: "SELECT * FROM conversation_adjustment WHERE kind='ambient' ORDER BY id")
        guard !history.isEmpty else { return }
        for conversation in try Row.fetchAll(db, sql: "SELECT id,start_time,ambient,hidden_reason FROM conversation WHERE import_id IS NULL AND state!='merged'") {
            // R173: the reason travels with the decision that hid it.
            let decision = ConversationRules.effective(history, start: conversation["start_time"])
            guard decision.applies else { continue }
            let value = decision.hidden ? 1 : 0
            // A no-op drain must not dirty change_seq and trigger another account snapshot.
            guard value != (conversation["ambient"] as Int) || decision.reason != (conversation["hidden_reason"] as String?) else { continue }
            try db.execute(sql: "UPDATE conversation SET ambient=?,hidden_reason=? WHERE id=?",
                           arguments: [value, decision.reason, conversation["id"] as Int64])
        }
    }
    /// SPL1: a conversation whose recap comes from the reply that split its stretch in one read,
    /// with the fields that reply gave it. `ProcessingQueue` writes these after `applyModel`.
    struct WrittenPart: Equatable {
        let conversation: Int64
        let title: String
        let gist: String
        /// VF1: `gist` with the line tokens of its pieces (`VoiceFill`); nil when none has one, or when the joined
        /// gist had to be cut to fit, so the template could never render to the stored gist.
        var gistTemplate: String? = nil
        /// SIG3: the part's own signal, from every piece inside it (`RecapSignal.combined`); nil when any piece has
        /// none, so the part keeps the whole reply's signal as before.
        var signal: RecapSignal? = nil
    }
    /// SPL1: marks the model's cuts that came with a recap for every part (the `reason` of the split).
    static let oneReadReason = "one_read"

    /// SQL predicate for an extraction that is current for a conversation. A one-read split shares
    /// the parent's run, so the run revision can be behind a new part even though that part's own
    /// summary was written at its current revision. Callers provide `conversation c` and `run r`.
    static let currentRecapSQL = """
        (r.input_rev = c.transcript_rev OR EXISTS(
            SELECT 1 FROM summary current_summary
            WHERE current_summary.scope='conversation'
              AND current_summary.scope_key=CAST(c.id AS TEXT)
              AND current_summary.run_id=c.run_id
              AND current_summary.input_rev=c.transcript_rev
        ))
        """

    /// SPL1: a part an earlier one-read split made, which no new audio has reached since: it lies
    /// inside the stretch that split and holds no more speech than when its recap was written.
    /// `recorded` is the speech its recap covered; by default the row's `recap_speech_ms`. `read` is the
    /// speech the reply being applied read; by default the part's speech now. Audio that lands while a
    /// reply is out is not in that reply, so it does not unsettle the part for it.
    static func isSettledPart(_ db: Database, _ row: Row, recorded override: Int64?? = nil, read: Int64? = nil) throws -> Bool {
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE kind='split' AND origin='model' AND reason=? AND undone_at IS NULL
              AND start_time<=? AND end_time>=?)
            """, arguments: [oneReadReason, start, end]) == true else { return false }
        guard let recorded = override ?? (row["recap_speech_ms"] as Int64?) else { return true }
        return try (read ?? ConversationBuilder.speechDuration(db, from: start, to: end)) <= recorded
    }

    /// SPL1: the speech a reply read inside `start..<end`: the chunks under the lines its source maps sent.
    /// nil when the maps name no line there.
    ///
    /// Measured like the `recap_speech_ms` baseline (`ConversationBuilder.speechDuration` over the
    /// conversation): whole chunks of the conversation, each counted once. A line can be narrower than
    /// its chunk (a speaker piece is bounded by its first and last words) and one chunk can send
    /// several lines, so each line is resolved to the chunks it lies in rather than measured itself.
    static func speechRead(_ db: Database, judgments: [(ExtractionResult, [String: ExtractionSource])], from start: Int64, to end: Int64) throws -> Int64? {
        let lines = judgments.flatMap { $0.1.values }.compactMap { source -> (Int64, Int64)? in
            let lo = max(start, source.startTime), hi = min(end, source.endTime)
            return lo <= hi ? (lo, hi) : nil
        }
        guard !lines.isEmpty else { return nil }
        let read = try ConversationBuilder.chunks(db, from: start, to: end).filter { chunk in
            lines.contains { lo, hi in lo < hi ? chunk.start < hi && chunk.end > lo : chunk.start <= lo && lo < chunk.end }
        }
        return read.reduce(0) { total, chunk in total + max(0, min(chunk.end, end) - max(chunk.start, start)) }
    }

    /// SPL1: whether a model cut at this time starts a conversation exactly there. Only the owner's
    /// Separate cuts inside a chunk (`TranscriptCut.ownedCuts`); a model cut at a speaker piece inside
    /// a chunk keeps that chunk whole on the left, so the right part starts at the next chunk and the
    /// reply's part would not match the rebuilt card. Such a reply takes the old path (each side read).
    static func cutsExactly(_ db: Database, at point: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
              WHERE s.import_id IS NULL AND t.start_time>=(?-1)/1000.0 AND t.start_time<(?+1)/1000.0
                AND CAST(round(t.start_time*1000) AS INTEGER)=?)
            """, arguments: [point, point, point]) ?? false
    }

    /// SPL1: a part's recap was written from the reply that cut it, at the part's own revision, and
    /// nothing has changed since. The run it shares is the parent's, whose `input_rev` is the parent's
    /// revision, so `Improve` reads this instead of offering to pay for a recap that is current.
    static func writtenInOneRead(_ db: Database, conversation id: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation c JOIN run r ON r.id=c.run_id
              WHERE c.id=? AND \(currentRecapSQL)
                AND EXISTS(SELECT 1 FROM conversation_adjustment a WHERE a.kind='split' AND a.origin='model' AND a.reason=?
                           AND a.undone_at IS NULL AND a.at_time=c.start_time))
            """, arguments: [id, oneReadReason]) ?? false
    }

    /// Inside the extraction apply transaction, after all parts have been validated and drained.
    /// Imported files stay one conversation (C8). Bad/unsupported judgments never discard a recap.
    ///
    /// SPL1: a schema 5 reply names every part of its request at once, each with its own title, gist
    /// and classification. All of its cuts are applied together, the recap just written stays, and
    /// the parts are returned for `ProcessingQueue` to write from the same reply: no part is read
    /// again, and a part made this way is not split again until new audio reaches it
    /// (`isSettledPart`). An older reply (one `split_at_line`) still discards the recap and queues a
    /// first recap for each side, as before. Returns the parent first, then each new part; empty
    /// when nothing was split in one read.
    ///
    /// `recapSpeechBefore` is the card's `recap_speech_ms` from before this reply was applied. The
    /// apply resets it to the speech this reply read (REG1, #403), so the settled check needs the
    /// baseline of the recap that made the part; otherwise a reply that read new audio finds the
    /// part already settled and its cut is dropped. The speech compared with it is what this reply read
    /// (`speechRead`), not the part's speech now: audio that lands while the reply is out cannot let a
    /// reply that never heard it split the part.
    @discardableResult
    func applyModel(_ db: Database, conversation: Int64, judgments: [(ExtractionResult, [String: ExtractionSource])], boundaries: Bool = true, reclassify: Bool = true,
                    recapSpeechBefore: Int64?? = nil) throws -> [WrittenPart] {
        let row = try Self.conversation(db, conversation)
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let settled = try boundaries && Self.isSettledPart(db, row, recorded: recapSpeechBefore,
                                                           read: Self.speechRead(db, judgments: judgments, from: start, to: end))
        var proposed: [(point: Int64, part: ExtractionResult.Part?)] = []
        // SPL2: a short aside the model cut out on its own joins the stretch around it (`joiningShortParts`).
        let joined = Self.joiningShortParts(Self.pieces(judgments, start: start), end: end)
        for (result, map) in judgments where boundaries && !settled {
            if result.hasParts {
                for part in result.parts.dropFirst() {
                    if let source = map["c\(part.line)"], joined.kept.contains(source.startTime) { proposed.append((source.startTime, part)) }
                }
            } else if result.looksLikeTwo || result.topicShift, let line = result.splitAtLine, let source = map["c\(line)"] {
                proposed.append((source.startTime, nil))
            }
        }
        var cuts: [(point: Int64, part: ExtractionResult.Part?)] = []
        if !proposed.isEmpty {
            let lines = try ConversationTranscript.read(db, conversationID: conversation, store: store)!.lines
            // SEP5: on a part the owner made, a cut near a place departure moves to the departure (part dropped:
            // the recap was read for the other point); and none stands beside one of the owner's own cuts.
            let ownerMade = try Self.ownerMade(db, start: start, end: end)
            for var cut in proposed.sorted(by: { $0.point < $1.point }) {
                if ownerMade, let departure = try departureCut(db, near: cut.point, start: start, end: end), departure != cut.point {
                    cut = (departure, nil)
                }
                guard try !Self.nearOwnerCut(db, cut.point) else { continue }
                let point = cut.point
                guard point > start, point <= end, !cuts.contains(where: { $0.point == point }) else { continue }
                guard lines.filter({ $0.startTime < point }).allSatisfy({ $0.endTime <= point }) else { continue }
                // Includes undone decisions: Undo is an owner's override, not a prompt to repeat it.
                guard try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment WHERE at_time=?", arguments: [point]) == 0 else { continue }
                cuts.append(cut)
            }
        }
        // A reply's parts are kept only when the rebuild will start each part exactly at its cut:
        // otherwise its recap would describe speech the card before still holds (`cutsExactly`).
        let oneRead = try !cuts.isEmpty && cuts.allSatisfy { $0.part != nil } && cuts.allSatisfy { try Self.cutsExactly(db, at: $0.point) }
        for cut in cuts {
            _ = try record(db, kind: "split", start: start, end: end, point: cut.point, reason: oneRead ? Self.oneReadReason : nil, origin: .model)
        }
        var changed = !cuts.isEmpty
        var from = start   // the earliest time this reply's decisions reach: its own start, or the card it joins
        // R173: across a pause under 10 min with no place change, the model's "continues" joins it to
        // the conversation before; never over an owner's Separate, its own split, or an Undo.
        if boundaries, !changed, judgments.first?.0.continuesPrevious == true,
           let previous = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE state!='merged' AND import_id IS NULL AND end_time<=? AND id!=? ORDER BY end_time DESC,id DESC LIMIT 1", arguments: [start, conversation]),
           // Once a recap has been published its right edge is final. A later conversation may
           // grow on its own, but must not absorb and visibly rewrite that settled card (NX5).
           // Any recap counts, not only one at the current revision: a voice name carried over
           // bumps the revision without unpublishing the recap the owner already read.
           try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(previous["id"] as Int64)]) == false,
           Self.joinable(db, after: previous["end_time"], before: start),
           // SPL1: any decision between the two, not only one exactly at this start. A model cut
           // inside a chunk starts the right side at that chunk's end, after the cut's own time.
           // An exact match would miss it, letting the right side's first recap undo the cut.
           try Int.fetchOne(db, sql: """
               SELECT count(*) FROM conversation_adjustment WHERE at_time>=? AND at_time<=?
                 AND (origin='manual' OR kind='split' AND origin='model' OR undone_at IS NOT NULL)
               """, arguments: [previous["end_time"] as Int64, start]) == 0,
           try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_separation WHERE at_time>=? AND at_time<=?", arguments: [previous["end_time"] as Int64, start]) == 0 {
            _ = try combine(db, previous["id"], conversation, origin: .model)
            from = previous["start_time"]
            changed = true
        }
        if oneRead { return try applyOneRead(db, row, cuts: cuts, judgments: judgments, reclassify: reclassify) }
        // Undo of a model classification also prevents that classification being immediately repeated.
        let classified = try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) AND (origin='manual' OR undone_at IS NOT NULL)", arguments: [start, start, start]) ?? 0
        // An owner's rewrite (Redo, Redo All, an update, a Combine's recap) keeps the card's current
        // classification: a rewrite they request must never hide the recap.
        if reclassify, classified == 0, !judgments.isEmpty {
            // TRV1: every window must agree on one non-conversation reason (all parts arrive
            // together at the apply barrier); any conversation vote or mixed reasons keep it visible.
            let votes = judgments.map { $0.0.hiddenReason ?? ConversationRules.Reason.conversation }
            let reason = try SpeakerStore(database: store.database).allNonPersonReason(db, conversationID: conversation) ?? ConversationRules.Reason.aggregate(votes)?.rawValue
            if (reason != nil) != (row["ambient"] as Bool) || reason != (row["hidden_reason"] as String?) {
                _ = try mark(db, row, value: reason != nil, reason: reason, origin: .model)
            }
        }
        try Self.applyAmbient(db)
        if changed {
            // A boundary chosen by the extraction that just wrote this first recap is part of that
            // write, not a later automatic rewrite. Remove that provisional whole-card summary
            // before rebuilding so both resulting identities queue their own first extraction.
            // Owner-owned fields are never discarded by this path.
            try db.execute(sql: """
                DELETE FROM summary WHERE scope='conversation' AND scope_key=?
                  AND title_owner_edited=0 AND gist_owner_edited=0 AND sections_owner_edited=0
                  AND EXISTS(SELECT 1 FROM run WHERE run.id=summary.run_id AND run.finished_at=?)
                """, arguments: [String(conversation), now()])
            try rebuild(db, around: from, to: end)
        }
        return []
    }

    /// SPL2: a part shorter than this is an aside, not a conversation of its own (the prompt's "never split for a short
    /// aside"; a change between talk and dictation needs "several minutes or more").
    /// Tests of other split mechanics, written at second scale, set it to 0 and restore it.
    static var shortPart: Int64 = 180_000

    /// Every part of every window, at the time it starts: a window that did not split is one part with the recap's own
    /// fields, and a window's first part starts at its first line. `continues`: a later window's first part, which goes
    /// on with whatever the window before ended on (a long recording read in several windows), so it starts no part.
    static func pieces(_ judgments: [(ExtractionResult, [String: ExtractionSource])], start: Int64) -> [(time: Int64, part: ExtractionResult.Part, continues: Bool)] {
        var pieces: [(time: Int64, part: ExtractionResult.Part, continues: Bool)] = []
        for (window, (result, map)) in judgments.enumerated() {
            let first = map["c1"]?.startTime ?? map.values.map(\.startTime).min() ?? start
            let parts = result.parts.isEmpty
                ? [ExtractionResult.Part(line: 1, title: result.title, gist: result.gist, classification: result.classification,
                                         gistTemplate: result.gistTemplate)] : result.parts
            for (index, part) in parts.enumerated() {
                pieces.append((index == 0 ? first : map["c\(part.line)"]?.startTime ?? first, part, index == 0 && window > 0))
            }
        }
        return pieces.sorted { $0.time < $1.time }
    }

    /// SPL2: a part under `shortPart` (to the next part's start, the last to `end`) joins the part before it, or
    /// the one after when it has none before or that one is media or background. It takes that part's kind, so a
    /// brief aside stays with the surrounding conversation or dictation. Never merge into media or background;
    /// an aside with no suitable neighbour stands on its own. Repeats until nothing joins, so a run of asides
    /// ends up in one part. A later window's first piece continues the part before it, so the window edge does not
    /// make a part look short.
    /// `kept`: the start times that keep their own cut; `kind`: the kind each joined aside's pieces are judged as, by
    /// start time (pieces not listed keep their own).
    static func joiningShortParts(_ pieces: [(time: Int64, part: ExtractionResult.Part, continues: Bool)], end: Int64) -> (kept: Set<Int64>, kind: [Int64: String]) {
        var parts: [(time: Int64, kind: String, own: [Int64], asides: [Int64])] = []
        for piece in pieces {
            if piece.continues, !parts.isEmpty { parts[parts.count - 1].own.append(piece.time); continue }
            parts.append((piece.time, piece.part.classification, [piece.time], []))
        }
        let absorbs = { (kind: String) in kind != ConversationRules.Reason.media.rawValue && kind != ConversationRules.Reason.background.rawValue }
        var joining = true
        while joining {
            joining = false
            for at in parts.indices {
                let length = (at + 1 < parts.count ? parts[at + 1].time : end) - parts[at].time
                guard length < shortPart, parts.count > 1 else { continue }
                let into = at > 0 && absorbs(parts[at - 1].kind) ? at - 1 : at + 1 < parts.count && absorbs(parts[at + 1].kind) ? at + 1 : nil
                guard let into else { continue }
                parts[into].asides += parts[at].own + parts[at].asides
                parts[into].time = min(parts[into].time, parts[at].time)
                parts.remove(at: at)
                joining = true
                break
            }
        }
        var kind: [Int64: String] = [:]
        for part in parts { for aside in part.asides { kind[aside] = part.kind } }
        return (Set(parts.map(\.time)), kind)
    }

    /// SPL1: the cuts are recorded. Rebuild without queueing a recap for the new parts, find the
    /// conversation each cut started, and give every conversation the reply's part that starts it
    /// (title, gist) and the classifications of every part inside it. A cut the rebuild did not make
    /// leaves its part inside the conversation before it, whose gist then carries that part's too.
    private func applyOneRead(_ db: Database, _ row: Row, cuts: [(point: Int64, part: ExtractionResult.Part?)],
                              judgments: [(ExtractionResult, [String: ExtractionSource])], reclassify: Bool) throws -> [WrittenPart] {
        let conversation: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        try rebuild(db, around: start, to: end, writtenSplit: conversation)
        // Each conversation from its first point: the parent at its own start, a part at its cut.
        var targets: [(id: Int64, from: Int64)] = [(conversation, start)]
        for cut in cuts {
            // Only a conversation the rebuild started exactly at the cut takes that part's recap.
            if let id = try Int64.fetchOne(db, sql: """
                SELECT id FROM conversation WHERE state!='merged' AND import_id IS NULL AND id!=? AND start_time=?
                ORDER BY id LIMIT 1
                """, arguments: [conversation, cut.point]), !targets.contains(where: { $0.id == id }) {
                targets.append((id, cut.point))
            }
        }
        // Not expected (`cutsExactly` checked each cut): a conversation of this stretch that no cut
        // started has no recap from this reply, so it is read on its own, as before SPL1.
        for orphan in try Row.fetchAll(db, sql: """
            SELECT id,transcript_rev FROM conversation WHERE state!='merged' AND import_id IS NULL AND id!=? AND start_time>? AND start_time<=?
            """, arguments: [conversation, start, end]) where !targets.contains(where: { $0.id == orphan["id"] as Int64 }) {
            let id: Int64 = orphan["id"], rev: Int64 = orphan["transcript_rev"]
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "late_audio", settings: settings(), now: now())
        }
        // Rebuild uses closed ranges and gives an item at a zero-gap boundary to the preceding
        // card. Assign by earliest cited source using half-open part ranges before memberships are
        // used to save layouts, people and topics.
        targets.sort { $0.from < $1.from }
        let targetIDs = targets.map(\.id).map(String.init).joined(separator: ",")
        for (index, target) in targets.enumerated() {
            let next = index + 1 < targets.count ? targets[index + 1].from : end + 1
            try db.execute(sql: """
                UPDATE item SET conversation_id=?
                WHERE conversation_id IN (\(targetIDs))
                  AND (SELECT MIN(s.start_time) FROM item_source s WHERE s.item_id=item.id)>=?
                  AND (SELECT MIN(s.start_time) FROM item_source s WHERE s.item_id=item.id)<?
                """, arguments: [target.id, target.from, next])
        }
        // Every part of every window, at the time it starts; an aside SPL2 joined is judged as the part it joined.
        let joined = Self.joiningShortParts(Self.pieces(judgments, start: start), end: end)
        let pieces = Self.pieces(judgments, start: start).map { piece -> (time: Int64, part: ExtractionResult.Part) in
            var part = piece.part
            if let kind = joined.kind[piece.time], kind != part.classification {
                part = ExtractionResult.Part(line: part.line, title: part.title, gist: part.gist, classification: kind, gistTemplate: part.gistTemplate,
                                             signal: part.signal)
            }
            return (piece.time, part)
        }
        var written: [WrittenPart] = []
        let speakers = SpeakerStore(database: store.database)
        for (index, target) in targets.enumerated() {
            let until = index + 1 < targets.count ? targets[index + 1].from : Int64.max
            let inside = pieces.filter { $0.time >= (index == 0 ? Int64.min : target.from) && $0.time < until }
            guard let head = inside.first?.part else {
                // Not expected (each cut's own part starts its conversation); then it is read on its own.
                if target.id != conversation, let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [target.id]) {
                    try ExtractionJobs.queue(db, target: String(target.id), rev: rev, reason: "late_audio", settings: settings(), now: now())
                }
                continue
            }
            // The gist covers every piece inside this conversation: a later request window's first
            // piece (a long recording read in several windows) and a part whose own cut was not made.
            let kept = inside.filter { !$0.part.gist.isEmpty }
            let gist = kept.map(\.part.gist).joined(separator: " ")
            let trimmed = ExtractionValidator.trimmed(gist, limit: 1000)
            let template = kept.contains { $0.part.gistTemplate != nil } && trimmed == gist
                ? kept.map { $0.part.gistTemplate ?? $0.part.gist }.joined(separator: " ") : nil
            // SIG3: rated by what it holds (an aside SPL2 joined counts, so one that mattered lifts it), never by the
            // rest of the stretch the reply read.
            let own = inside.allSatisfy { $0.part.signal != nil } ? RecapSignal.combined(inside.map(\.part.signal)) : nil
            written.append(.init(conversation: target.id, title: head.title, gist: trimmed, gistTemplate: template, signal: own))
            guard let current = try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=? AND state!='merged'", arguments: [target.id]) else { continue }
            let from: Int64 = current["start_time"], to: Int64 = current["end_time"]
            // The speech this recap covers, so new audio later shows as growth (and allows a new split).
            let speech = try ConversationBuilder.speechDuration(db, from: from, to: to)
            try db.execute(sql: "UPDATE conversation SET recap_speech_ms=? WHERE id=?", arguments: [speech, target.id])
            let classified = try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment WHERE kind='ambient' AND \(ConversationRules.ambientCovers("?")) AND (origin='manual' OR undone_at IS NOT NULL)", arguments: [from, from, from]) ?? 0
            guard reclassify, classified == 0 else { continue }
            // TRV1's rule per conversation: every part inside it must agree on one non-conversation reason.
            let votes = inside.map { $0.part.classification }
            let reason = try speakers.allNonPersonReason(db, conversationID: target.id) ?? ConversationRules.Reason.aggregate(votes)?.rawValue
            // Against the ledger, not the row: the part before's decision ends where this part
            // starts, so with no gap between them it would otherwise apply here too (`effective`).
            let ledger = ConversationRules.effective(try Row.fetchAll(db, sql: "SELECT * FROM conversation_adjustment WHERE kind='ambient' ORDER BY id"), start: from)
            let hidden = ledger.applies ? ledger.hidden : current["ambient"] as Bool
            let shown = ledger.applies ? ledger.reason : current["hidden_reason"] as String?
            if (reason != nil) != hidden || reason != shown {
                _ = try mark(db, current, value: reason != nil, reason: reason, origin: .model)
            }
        }
        try Self.applyAmbient(db)
        return written
    }
}

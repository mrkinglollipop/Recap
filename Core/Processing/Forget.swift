import Foundation
import GRDB
import os

// Flow 12 (processing.md): Forget. Steps 1 to 7 run in one write transaction on a caller's
// `Database` (`ForgetSteps`), so journal replay (flow 13, `OwnerJournal`) reuses steps 2 to 6 with
// journal writing off. `ProcessingForget` adds the order around the transaction: the launch
// marker, playback stop (R22), the after-commit cleanup (R31, R51 f, R62 a) and the checkpoint (R38).

/// One range the owner chose, on one segment, in wall-clock milliseconds.
struct ForgetRange: Equatable, Hashable {
    let segmentID: Int64
    let start: Int64
    let end: Int64
}

/// A `forgotten_range` row as stored. Every step after step 1 matches on the hull
/// `[start, end)`: chunks were deleted over it, so anything quoting them overlaps it (R63a).
struct ForgottenHull: Equatable {
    let id: Int64
    let segmentID: Int64
    let segmentUID: String
    let start: Int64
    let end: Int64
    let chosenStart: Int64
    let chosenEnd: Int64
}

/// What a dependent forget (Ask's `AskStore.forget`, F4; IM6) receives inside the transaction,
/// before the step-4 people and topics are deleted (decision 18).
struct ForgetScope {
    let ranges: [ForgottenHull]
    let people: [Int64]
    let threads: [Int64]
}

/// Returns the uids of made items it deleted; step 6 blanks their `made-rename` titles.
typealias DependentForget = (Database, ForgetScope) throws -> [String]

enum ForgetError: Error, Equatable {
    case noRanges, emptyRange, importLane(Int64), missingSegment(Int64), missingSegmentUID(Int64)
    /// Decision 7's guard: a wholly covered conversation still held an item after step 2.
    case conversationHoldsItems(Int64)
    /// The range holds only some words of one part of a line the owner's Separate cut (chunk id),
    /// or the audio widening would take a kept part's words: that part can't be kept apart.
    case separatedLine(Int64)
    case unreadableRecording

    /// What the owner sees for `separatedLine`.
    static let separatedLineMessage = "One line here is shared with the conversation next to it, where you separated them. Combine the two first, or delete the other lines without it."
}

/// Every delete surface that shows `localizedDescription` (Ask's deletion screen among them) shows
/// the owner's message for a refusal, not the type's name and case number.
extension ForgetError: LocalizedError {
    var errorDescription: String? {
        if case .separatedLine = self { return Self.separatedLineMessage }
        return nil
    }
}

/// Steps 1 to 7 of flow 12 as functions on a caller's transaction.
final class ForgetSteps {
    let repository: TranscriptRepository
    let builder: ConversationBuilder
    let store: ProcessingStore
    let settings: () -> ConversationBuilder.JobSettings
    let now: () -> Int64
    let makeUID: () -> String
    let dependents: [DependentForget]
    /// Per hull id: the part of the hull steps 2 to 6 match on, when narrower (`narrow`). Set by step 1
    /// or journal replay, read and cleared by `apply` in the same transaction.
    var matchBounds: [Int64: (start: Int64, end: Int64)] = [:]
    /// Per hull id: the owner cut points of the lines step 1 kept a side of. The journal row carries
    /// them, so a replay after a restore that predates the Separate keeps the same side (`replayForget`).
    var journalCuts: [Int64: [Int64]] = [:]
    /// Correction-owning conversations captured before step 1 deletes transcript chunks and the
    /// correction rows that cascade from them. Keyed by the hull written for that deletion.
    var historicalCorrectionOwners: [Int64: Set<Int64>] = [:]
    /// DEL2: the text of the lines step 1 deleted, read before it deletes them, so step 5 can tell a recap
    /// outside the delete that quotes them from one that only had them as background. Empty on journal replay.
    var forgottenWords: [String] = []
    /// DEL-4: the owner-edited lines (fixed by Claude, Ask or the owner) step 1 or a replayed forget deleted, read
    /// before the delete, so step 6 can tell a transcript fix whose words went. Cleared with `forgottenWords`.
    var forgottenEditedLines: [ForgottenEditedLine] = []

    init(repository: TranscriptRepository, builder: ConversationBuilder, store: ProcessingStore,
         settings: @escaping () -> ConversationBuilder.JobSettings,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() },
         dependents: [DependentForget] = []) {
        self.repository = repository; self.builder = builder; self.store = store
        self.settings = settings; self.now = now; self.makeUID = makeUID; self.dependents = dependents
    }

    /// What steps 2 to 6 did, for the result and the tests.
    struct Outcome: Equatable {
        var hulls: [ForgottenHull] = []
        var deletedConversations: [Int64] = []
        var partlyCovered: [Int64] = []
        var deletedPeople: [Int64] = []
        var deletedThreads: [Int64] = []
        var cancelledGenerations: [String] = []
        var redone: [Int64] = []
        var madeItems: [String] = []
        /// Rounds of steps 4 and 5 until no new unsupported entity appeared (fix 2).
        var sweepRounds = 0
        /// DEL2: recaps outside the delete that depended on it only as background (a PREVIOUS card, a name on
        /// the PEOPLE or TOPICS list) and quote none of it, so they stay as they are, Versions included.
        var keptRecaps: [Int64] = []
        /// DEL2: recaps outside the delete that quote it, past `outsideRedoLimit`. Left as they are.
        var heldByLimit: [Int64] = []
    }

    /// DEL2: the most recaps outside the deleted time one delete may throw out and rewrite.
    /// Past it the rest are left alone: a delete never destroys more than a handful of recaps the owner did not delete.
    /// Live deletes only: journal replay after a restore redoes every recap that quotes what was deleted.
    static let outsideRedoLimit = 5

    /// Span overlap against a hull `[start, end)`, strict (decision 2). A zero-length span
    /// `[a, a]` counts as `[a, a + 1)`, so a point inside the hull is never missed.
    static func overlaps(_ start: String, _ end: String) -> String { "(\(start) < ? AND ? < MAX(\(end), \(start) + 1))" }
    static func overlaps(start: Int64, end: Int64, hull: ForgottenHull) -> Bool { start < hull.end && hull.start < max(end, start + 1) }

    struct HistoricalCorrectionOwner {
        let conversationID: Int64
        let start: Int64
        let end: Int64
    }

    /// Read before transcript deletion, which cascades the correction rows that identify retired
    /// conversation owners. Replay uses the same capture as a live Forget. An Undo deletes its
    /// correction row but writes the reversed words into the hint, so a row whose span holds one of
    /// these lines and whose hint quotes a correction counts too, merged or not.
    static func correctionOwners(_ db: Database, segmentID: Int64, start: Int64,
                                 end: Int64) throws -> [HistoricalCorrectionOwner] {
        try Row.fetchAll(db, sql: """
            SELECT DISTINCT x.conversation_id,
              CAST(round(tc.start_time*1000) AS INTEGER) AS start_time,
              CAST(round(tc.end_time*1000) AS INTEGER) AS end_time
            FROM transcript_correction x JOIN transcript_chunk tc ON tc.id=x.chunk_id
            WHERE tc.segment_id=? AND tc.start_time<? AND tc.end_time>?
            UNION
            SELECT DISTINCT c.id AS conversation_id,
              CAST(round(tc.start_time*1000) AS INTEGER) AS start_time,
              CAST(round(tc.end_time*1000) AS INTEGER) AS end_time
            FROM transcript_chunk tc JOIN segment s ON s.id=tc.segment_id
            JOIN conversation c ON c.import_id IS NULL AND c.update_hint LIKE '%owner_correction%'
              AND c.start_time<CAST(round(tc.end_time*1000) AS INTEGER)
              AND CAST(round(tc.start_time*1000) AS INTEGER)<MAX(c.end_time,c.start_time+1)
            WHERE tc.segment_id=? AND s.import_id IS NULL AND tc.start_time<? AND tc.end_time>?
            """, arguments: [segmentID, Double(end) / 1000, Double(start) / 1000,
                             segmentID, Double(end) / 1000, Double(start) / 1000]).map {
                HistoricalCorrectionOwner(conversationID: $0["conversation_id"], start: $0["start_time"], end: $0["end_time"])
            }
    }

    // MARK: - Step 1

    /// More than the audio widening of a forget range can add on either side.
    static let widening: Int64 = 60_000

    /// Transcription's forget for each range, then the rows it wrote read back with their hulls.
    func step1(_ db: Database, ranges: [ForgetRange], sourceSHA256: String? = nil,
               validateHull: ((ForgottenRange) throws -> Void)? = nil) throws -> [ForgottenHull] {
        guard !ranges.isEmpty else { throw ForgetError.noRanges }
        if sourceSHA256 != nil && ranges.count != 1 { throw ForgetError.unreadableRecording }
        // Nothing left from a forget whose transaction rolled back (its hull ids can come again).
        matchBounds = [:]; journalCuts = [:]; historicalCorrectionOwners = [:]; forgottenWords = []; forgottenEditedLines = []
        var hulls: [ForgottenHull] = []
        for range in ranges {
            guard range.end > range.start else { throw ForgetError.emptyRange }
            guard let segment = try Row.fetchOne(db, sql: "SELECT uid,import_id FROM segment WHERE id=?", arguments: [range.segmentID]) else {
                throw ForgetError.missingSegment(range.segmentID)
            }
            // The import lane is IM6's (C3, C5): a time-range forget here never cuts it.
            if (segment["import_id"] as Int64?) != nil { throw ForgetError.importLane(range.segmentID) }
            guard let uid: String = segment["uid"], !uid.isEmpty else { throw ForgetError.missingSegmentUID(range.segmentID) }
            let correctionOwners = try Self.correctionOwners(db, segmentID: range.segmentID,
                                                              start: range.start - Self.widening,
                                                              end: range.end + Self.widening)
            let shared = try Self.cutLines(db, segmentID: range.segmentID, start: range.start, end: range.end)
            let nearby = try Self.nearby(db, segmentID: range.segmentID, start: range.start, end: range.end)
            let changes = try Self.lastChange(db)
            let lines = try Self.lines(db, segmentID: range.segmentID, start: range.start - Self.widening, end: range.end + Self.widening)
            let edited = try Self.editedLines(db, segmentID: range.segmentID, start: range.start - Self.widening, end: range.end + Self.widening)
            try repository.forget(segmentID: range.segmentID, start: range.start, end: range.end, in: db,
                                  sourceSHA256: sourceSHA256, validateHull: validateHull)
            let hull = try Self.newestHull(db, segmentID: range.segmentID)
            forgottenEditedLines += edited.filter { Self.overlaps(start: $0.start, end: $0.end, hull: hull) }
            historicalCorrectionOwners[hull.id] = Set(correctionOwners.compactMap { owner in
                Self.overlaps(start: owner.start, end: owner.end, hull: hull) ? owner.conversationID : nil
            })
            // Thrown inside the caller's transaction, so the deletion above rolls back.
            let kept = try Self.keepOtherSide(db, shared, start: range.start, end: range.end, hull: (hull.start, hull.end), strict: true)
            // After the other side of a cut line is back: its words were kept, not deleted.
            forgottenWords += try Self.forgottenText(db, segmentID: range.segmentID, before: lines, hull: hull,
                                                     start: range.start - Self.widening, end: range.end + Self.widening)
            if let bounds = try Self.narrow(db, segmentID: range.segmentID, chosen: (range.start, range.end), hull: (hull.start, hull.end),
                                            nearby: nearby, kept: kept, changesAfter: changes) {
                matchBounds[hull.id] = bounds
            }
            let cuts = Set(shared.filter { !(kept[$0.row["id"] as Int64] ?? []).isEmpty }.flatMap(\.cuts)).sorted()
            if !cuts.isEmpty { journalCuts[hull.id] = cuts }
            hulls.append(hull)
        }
        return hulls
    }

    // MARK: - Lines the owner's Separate cut

    /// A line the owner's Separate cut inside, read before a forget deletes it.
    struct CutLine {
        let row: Row
        let start: Int64
        let end: Int64
        let cuts: [Int64]
    }

    /// The lines a forget of [start, end] on this segment could delete (over its audio-widened
    /// range) without covering all of them, that an owner's Separate cut inside.
    /// `extraCuts` are cut points a journal row carried (a restore may predate the Separate's ledger
    /// row): each cuts the line across it on this segment, as well as the active owner cuts.
    static func cutLines(_ db: Database, segmentID: Int64, start: Int64, end: Int64, extraCuts: [Int64] = []) throws -> [CutLine] {
        let owned = try TranscriptCut.ownedCuts(db, from: start - TranscriptCut.lookback)
        guard !owned.isEmpty || !extraCuts.isEmpty else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT id,segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at,provider_speaker_hints,words,owner_edited,
              CAST(round(start_time*1000) AS INTEGER) AS lo,CAST(round(end_time*1000) AS INTEGER) AS hi
            FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?
            """, arguments: [segmentID, Double(end + widening) / 1000, Double(start - widening) / 1000]).compactMap { row -> CutLine? in
                let id: Int64 = row["id"], lo: Int64 = row["lo"], hi: Int64 = row["hi"]
                guard !(start <= lo && hi <= end) else { return nil }
                let cuts = TranscriptCut.inside(Set((owned[id] ?? []) + extraCuts).sorted(), chunkStart: lo, chunkEnd: hi)
                return cuts.isEmpty ? nil : CutLine(row: row, start: lo, end: hi, cuts: cuts)
            }
    }

    /// Every line on this segment a forget of [start, end] could delete, with its span, read before it does.
    static func nearby(_ db: Database, segmentID: Int64, start: Int64, end: Int64) throws -> [(id: Int64, start: Int64, end: Int64)] {
        try Row.fetchAll(db, sql: """
            SELECT id,CAST(round(start_time*1000) AS INTEGER) AS lo,CAST(round(end_time*1000) AS INTEGER) AS hi
            FROM transcript_chunk WHERE segment_id=? AND start_time<? AND end_time>?
            """, arguments: [segmentID, Double(end + widening) / 1000, Double(start - widening) / 1000]).map { (id: $0["id"] as Int64, start: $0["lo"] as Int64, end: $0["hi"] as Int64) }
    }
    static func lastChange(_ db: Database) throws -> Int64 { try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM transcript_change") ?? 0 }

    /// The part of the hull that holds the chosen range and the words this forget deleted (whole
    /// lines, and of a line the owner's Separate cut, the parts not kept). Anything quoting a
    /// forgotten word overlaps it. The audio widening past it holds no deleted word, so a card that
    /// only starts or ends there (the kept side of a cut line) is not touched by steps 2 to 6.
    /// The `transcript_change` rows this forget wrote get the same bounds, stopping 1 ms short of a
    /// kept part's edge, so the builder never counts the card starting or ending there as having
    /// lost a line. nil when steps 2 to 6 match on the whole hull.
    static func narrow(_ db: Database, segmentID: Int64, chosen: (start: Int64, end: Int64), hull: (start: Int64, end: Int64),
                       nearby: [(id: Int64, start: Int64, end: Int64)], kept: [Int64: [(start: Int64, end: Int64)]],
                       changesAfter: Int64) throws -> (start: Int64, end: Int64)? {
        var low = chosen.start, high = chosen.end
        func deleted(_ start: Int64, _ end: Int64) { low = min(low, start); high = max(high, end) }
        var edges: [(start: Int64, end: Int64)] = []
        for line in nearby {
            if let parts = kept[line.id] {
                // A cut line put back: what it no longer holds was deleted.
                var cursor = line.start
                for part in parts.sorted(by: { $0.start < $1.start }) {
                    if part.start > cursor { deleted(cursor, part.start) }
                    cursor = max(cursor, part.end)
                }
                if cursor < line.end { deleted(cursor, line.end) }
                edges += parts
            } else if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM transcript_chunk WHERE id=?)", arguments: [line.id]) == false {
                deleted(line.start, line.end)
            }
        }
        let bounds = (start: max(hull.start, low), end: min(hull.end, high))
        guard bounds.start < bounds.end else { return nil }
        let changeStart = bounds.start + (edges.contains { $0.end == bounds.start } ? 1 : 0)
        let changeEnd = bounds.end - (edges.contains { $0.start == bounds.end } ? 1 : 0)
        if changeStart < changeEnd, changeStart != hull.start || changeEnd != hull.end {
            try db.execute(sql: """
                UPDATE transcript_change SET start_time=MAX(start_time,?),end_time=MIN(end_time,?) WHERE segment_id=? AND id>? AND kind='replaced'
                """, arguments: [changeStart, changeEnd, segmentID, changesAfter])
        }
        return bounds.start == hull.start && bounds.end == hull.end ? nil : bounds
    }

    /// A line the owner's Separate cut holds words of two conversations, and transcription's forget
    /// deletes whole lines. Each such line the forget deleted comes back holding the parts of it
    /// (its words between its owner cuts, as every transcript reader splits it) that the chosen
    /// range [start, end) holds none of, with its times clipped to the hull, so the forgotten range
    /// still holds no chunk. Its provider hints inside a kept part stay; the rest go. A line its
    /// cuts can't split by words goes whole, by `TranscriptCut.share`, as the readers place it.
    /// A part the range holds only some words of, or one the hull covers or splits, can't be kept
    /// apart: it throws `separatedLine` when `strict` (the caller's transaction rolls back), and is
    /// left deleted otherwise (journal replay).
    /// Returns, for each line it found deleted, the spans its kept parts had in it (empty when none was kept).
    @discardableResult
    static func keepOtherSide(_ db: Database, _ lines: [CutLine], start: Int64, end: Int64, hull: (start: Int64, end: Int64),
                              strict: Bool) throws -> [Int64: [(start: Int64, end: Int64)]] {
        var result: [Int64: [(start: Int64, end: Int64)]] = [:]
        for line in lines {
            let id: Int64 = line.row["id"]
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM transcript_chunk WHERE id=?)", arguments: [id]) == true { continue }
            result[id] = []
            let text: String = line.row["text"], ownerEdited: Bool = line.row["owner_edited"]
            let words = TranscriptWordCodec.decode(line.row["words"], chunkStart: UInt64(clamping: line.start))
            // The words each kept part holds (nil: all of them, the text as stored) and its clock span.
            var parts: [(words: Range<Int>?, start: Int64, end: Int64)] = []
            if let words, let cut = TranscriptCut.cutWords(words: words, text: text, ownerEdited: ownerEdited, chunkStart: line.start, cuts: line.cuts) {
                let clock = TranscriptCut.clocks(words, chunkStart: line.start)
                let points = [line.start] + line.cuts + [line.end]
                let bounds = [0] + line.cuts.map { cut.at[$0] ?? cut.count } + [cut.count]
                for index in 0..<(bounds.count - 1) where bounds[index] < bounds[index + 1] {
                    let range = bounds[index]..<bounds[index + 1]
                    let inside = range.filter { start <= clock[$0] && clock[$0] < end }.count
                    if inside == range.count { continue }
                    if inside > 0 {
                        if strict { throw ForgetError.separatedLine(id) }
                        continue
                    }
                    // Kept parts next to each other stay one line.
                    if let last = parts.last, let held = last.words, held.upperBound == range.lowerBound {
                        parts[parts.count - 1] = (held.lowerBound..<range.upperBound, last.start, points[index + 1])
                    } else {
                        parts.append((range, points[index], points[index + 1]))
                    }
                }
            } else {
                switch TranscriptCut.share(chunkStart: line.start, chunkEnd: line.end, words: words, text: text, ownerEdited: ownerEdited,
                                           start: start, end: end, cuts: line.cuts) {
                case .outside: parts = [(nil, line.start, line.end)]
                case .whole, .words: continue
                }
            }
            let ranges = TranscriptCut.ranges(words: words, text: text, ownerEdited: ownerEdited, chunkStart: line.start)
            let hints = (line.row["provider_speaker_hints"] as String?).flatMap {
                try? JSONDecoder().decode([TimedTranscript.ProviderSpeakerHint].self, from: Data($0.utf8))
            }
            var reuse: Int64? = id
            for part in parts {
                var low = part.start, high = part.end
                if hull.start <= low && low < hull.end { low = hull.end }
                if hull.start < high && high <= hull.end { high = hull.start }
                let partText: String
                if let range = part.words {
                    guard let ranges else { continue }
                    partText = TranscriptCut.text(text, ranges: ranges, words: range)
                } else { partText = text }
                guard !partText.isEmpty else { continue }
                guard low < high, !(low < hull.end && high > hull.start) else {
                    if strict { throw ForgetError.separatedLine(id) }
                    continue
                }
                // Stored word offsets never go before their chunk's start.
                let kept = words.map { all in
                    Array(all[part.words ?? all.indices]).map { word -> TimedTranscript.Word in
                        let wordStart = max(word.startUnixMilliseconds, UInt64(clamping: low))
                        return TimedTranscript.Word(startUnixMilliseconds: wordStart, endUnixMilliseconds: max(word.endUnixMilliseconds, wordStart), text: word.text)
                    }
                }
                let encoded: String? = try kept.flatMap { try TranscriptWordCodec.encode($0, chunkStart: UInt64(clamping: low)) }
                let rawWords: DatabaseValue = line.row["words"]
                // Words that don't decode stay as stored only while their chunk's start does.
                let storedWords: DatabaseValue = encoded.map { $0.databaseValue } ?? (kept == nil && low == line.start ? rawWords : .null)
                let keptHints = try hints.map { all -> String in
                    let inside = all.filter { Int64(clamping: $0.startUnixMilliseconds) >= low && Int64(clamping: $0.endUnixMilliseconds) <= high }
                    return String(decoding: try JSONEncoder().encode(inside), as: UTF8.self)
                }
                let engine: DatabaseValue = line.row["engine"], run: DatabaseValue = line.row["run_id"]
                let engineID: DatabaseValue = line.row["engine_id"], created: DatabaseValue = line.row["created_at"]
                try db.execute(sql: """
                    INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine,run_id,engine_id,created_at,provider_speaker_hints,words,owner_edited)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                    """, arguments: [reuse, line.row["segment_id"] as Int64, Double(low) / 1000, Double(high) / 1000, partText,
                                     engine, run, engineID, created, keptHints, storedWords, ownerEdited])
                reuse = nil
                result[id, default: []].append((part.start, part.end))
            }
        }
        return result
    }

    static func newestHull(_ db: Database, segmentID: Int64) throws -> ForgottenHull {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT f.id,f.segment_id,s.uid,f.start_time,f.end_time,f.chosen_start,f.chosen_end FROM forgotten_range f
            JOIN segment s ON s.id=f.segment_id WHERE f.segment_id=? ORDER BY f.id DESC LIMIT 1
            """, arguments: [segmentID]) else { throw ForgetError.missingSegment(segmentID) }
        return try hull(row)
    }
    static func hull(_ row: Row) throws -> ForgottenHull {
        // R106: chosen bounds never fall back on read.
        guard let chosenStart: Int64 = row["chosen_start"], let chosenEnd: Int64 = row["chosen_end"] else {
            throw ForgottenRange.ReadError.missingChosenBounds
        }
        return ForgottenHull(id: row["id"], segmentID: row["segment_id"], segmentUID: row["uid"] ?? "", start: row["start_time"],
                             end: row["end_time"], chosenStart: chosenStart, chosenEnd: chosenEnd)
    }

    // MARK: - Steps 2 to 6

    private struct Conversation { let id: Int64; let start: Int64; let end: Int64; let day: String; let state: String }

    /// Steps 2 to 6 over the hulls step 1 wrote (or replay recreated), then step 7 when `journal`.
    @discardableResult
    func apply(_ db: Database, hulls stored: [ForgottenHull], journal: Bool, reversibleConnector: Bool = false) throws -> Outcome {
        var outcome = Outcome(hulls: stored)
        let stamp = now()
        // Steps 2 to 6 match on the part of each hull that held forgotten words (`narrow`); the
        // audio (voice samples), the journal and the result keep the whole hull.
        let hulls = stored.map { hull in
            matchBounds[hull.id].map { ForgottenHull(id: hull.id, segmentID: hull.segmentID, segmentUID: hull.segmentUID, start: $0.start, end: $0.end,
                                                     chosenStart: hull.chosenStart, chosenEnd: hull.chosenEnd) } ?? hull
        }
        matchBounds = [:]
        let cuts = journalCuts
        journalCuts = [:]
        let capturedCorrectionOwners = historicalCorrectionOwners
        historicalCorrectionOwners = [:]
        // DEL2: what was deleted, as text a recap could quote, and the people and topics that had no
        // support before this delete began (an earlier rewrite's leftovers are not this delete's to sweep).
        var quotes = ForgetQuotes()
        for text in forgottenWords { quotes.add(text) }
        forgottenWords = []
        let unsupportedPeopleBefore = Set(try Self.unsupportedPeople(db).map(\.id))
        let unsupportedThreadsBefore = Set(try Self.unsupportedThreads(db).map(\.id))
        // Apply also runs during journal replay after restore, so forgotten enrollment
        // recordings disappear with their embedding in both paths.
        for hull in stored {
            try db.execute(sql: "DELETE FROM voice_sample WHERE enrollment_id IS NOT NULL AND recorded_start<? AND recorded_end>?", arguments: [hull.end, hull.start])
        }
        for hull in hulls {
            // RV3: a version whose recap covered these words goes, wherever a Separate or Combine
            // has since filed it (by its saved span, not by today's conversation ids).
            try db.execute(sql: "DELETE FROM recap_version WHERE span_start IS NOT NULL AND conversation_id IN (SELECT id FROM conversation WHERE import_id IS NULL) AND " + Self.overlaps("span_start", "span_end"), arguments: [hull.end, hull.start])
        }

        // Read before anything is deleted: a day is known only until its rows are gone.
        var overlapped: [Int64: Conversation] = [:]
        var days = Set<String>()
        var doomedItems = Set<Int64>()
        var covered = Set<Int64>()
        var historicalCorrections = Set(capturedCorrectionOwners.values.joined())
        for hull in hulls {
            for row in try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,day,state FROM conversation WHERE state!='merged' AND import_id IS NULL AND " + Self.overlaps("start_time", "end_time"), arguments: [hull.end, hull.start]) {
                let conversation = Conversation(id: row["id"], start: row["start_time"], end: row["end_time"], day: row["day"], state: row["state"])
                overlapped[conversation.id] = conversation
                days.insert(conversation.day)
            }
            doomedItems.formUnion(try Int64.fetchAll(db, sql: "SELECT DISTINCT item_id FROM item_source WHERE segment_id=? AND " + Self.overlaps("start_time", "end_time"), arguments: [hull.segmentID, hull.end, hull.start]))
            // RV3: a recap restored from a version made before a Separate still quotes words that now
            // live in another card. Its coverage, not its card's span, says whether these words are in it.
            for row in try Row.fetchAll(db, sql: """
                SELECT c.id,c.day FROM summary s JOIN conversation c ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE c.state!='merged' AND c.import_id IS NULL AND s.coverage_start IS NOT NULL AND
                """ + Self.overlaps("s.coverage_start", "s.coverage_end"), arguments: [hull.end, hull.start]) {
                let id: Int64 = row["id"]
                if overlapped[id] == nil { covered.insert(id); days.insert(row["day"]) }
            }
            // Combine retains the retired row (and its hint), while the corrected chunk is now
            // displayed by the survivor. Scrub correction metadata from every historical owner
            // of a correction whose chunk overlaps the forgotten audio, including merged rows.
            historicalCorrections.formUnion(try Int64.fetchAll(db, sql: """
                SELECT DISTINCT x.conversation_id FROM transcript_correction x
                JOIN transcript_chunk tc ON tc.id=x.chunk_id JOIN segment s ON s.id=tc.segment_id
                WHERE s.id=? AND
                """ + Self.overlaps("CAST(round(tc.start_time*1000) AS INTEGER)",
                                    "CAST(round(tc.end_time*1000) AS INTEGER)"),
                arguments: [hull.segmentID, hull.end, hull.start]))
        }
        covered.subtract(overlapped.keys)
        // DEL2: a touched card's recap and key details are what a neighbour could have read (PREVIOUS,
        // importance examples), so they are the forgotten text a recap outside the delete must not quote.
        let touched = Set(overlapped.keys).union(covered)
        try Self.clearTopicSummaries(db, conversations: touched)
        // DEL-4: the Claude, Ask and owner edits (`mcp4` journal rows) step 6 must find are read now, while
        // the conversations and items they name still exist.
        let edits = try ForgottenEdits.read(db, conversations: touched, deletedLines: forgottenEditedLines)
        forgottenEditedLines = []
        var touchedRuns = Set<Int64>()
        for id in touched {
            try quotes.addTexts(of: db, conversation: id, untouchedOnly: false)
            touchedRuns.formUnion(try Int64.fetchAll(db, sql: "SELECT id FROM run WHERE kind='extract' AND target=?", arguments: [String(id)]))
            try ProfileStore.forget(db, conversationID: id)  // PRF1: read the sources before their conversation can cascade-delete them.
        }
        // A correction notice copies transcript words into the conversation row. Forget may leave
        // that row alive, so retire only the correction portion of its hint; other update reasons
        // remain useful. Covered conversations can quote the same forgotten correction even when
        // their current span no longer overlaps it.
        for id in Set(overlapped.keys).union(covered).union(historicalCorrections) {
            try TranscriptCorrections.clearHint(db, conversation: id)
        }
        for id in doomedItems {
            if let day = try String.fetchOne(db, sql: "SELECT c.day FROM item i JOIN conversation c ON c.id=i.conversation_id WHERE i.id=?", arguments: [id]) {
                days.insert(day)
            }
        }

        // Step 2: hand-offs by their own anchors (ids, state and times stay), then every item with
        // a source in a range, frozen ones too. Sources cascade; handoff.item_id becomes NULL.
        for hull in hulls {
            try db.execute(sql: "UPDATE handoff SET sent_text='' WHERE id IN (SELECT handoff_id FROM handoff_source WHERE segment_id=? AND " + Self.overlaps("start_time", "end_time") + ")",
                           arguments: [hull.segmentID, hull.end, hull.start])
        }
        // DEL2: a held repeat of a deleted item restates it, so its card counts as quoting the delete (step 5).
        // Read now: the deleted item's id leaves `dup_of` with it (ON DELETE SET NULL).
        let repeats = Set(try Int64.fetchAll(db, sql: "SELECT id FROM item WHERE dup_of IN (SELECT value FROM json_each(?))",
                                             arguments: [Self.jsonArray(doomedItems)])).subtracting(doomedItems)
        for id in doomedItems.sorted() { try db.execute(sql: "DELETE FROM item WHERE id=?", arguments: [id]) }

        // Step 3.
        var handled = Set<Int64>()  // conversations whose revision step 3 advanced (and queued when closed)
        let union = Self.union(hulls.map { ($0.start, $0.end) })
        var wholly: [Conversation] = [], partly: [Conversation] = []
        for conversation in overlapped.values.sorted(by: { ($0.start, $0.id) < ($1.start, $1.id) }) {
            let inside = union.contains { $0.0 <= conversation.start && conversation.end <= $0.1 }
            // A line starting where the next conversation starts is that one's (zero-gap cut), as every
            // reader has it: the kept half of a line the owner's Separate cut starts there.
            let endExclusive = try ConversationTranscript.pendantEndExclusive(db, start: conversation.start, end: conversation.end)
            let survivor = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE s.import_id IS NULL
                  AND t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
                  AND CAST(round(t.start_time*1000) AS INTEGER) >= ? AND CAST(round(t.start_time*1000) AS INTEGER) < ?)
                """, arguments: [conversation.start, conversation.end, conversation.start, endExclusive])!
            if inside && !survivor { wholly.append(conversation) } else { partly.append(conversation) }
        }
        // 3.1: wholly covered rows go before the builder runs, or it would retire them into a neighbour.
        for conversation in wholly {
            try deleteConversation(db, id: conversation.id, outcome: &outcome, at: stamp)
        }
        // 3.2: partly covered rows lose their links (the next run rebuilds them) and advance (R30).
        // A person the owner added (PPL4, a pet from Pet Suggestions) is no run's to rebuild, so stays.
        for conversation in partly {
            // DEL2: a person still named in the words this card keeps keeps the link, so deleting a few lines of a
            // long conversation does not delete everyone it mentions (and send their names through step 5).
            let kept = (try ConversationTranscript.read(db, conversationID: conversation.id, store: store)?.lines ?? []).map(\.text).joined(separator: "\n")
            for row in try Row.fetchAll(db, sql: """
                SELECT p.id,p.name,p.aliases FROM conversation_person cp JOIN person p ON p.id=cp.person_id
                WHERE cp.conversation_id=? AND cp.owner_added=0
                """, arguments: [conversation.id]) {
                let names = [row["name"] as String] + ForgetQuotes.aliases(row["aliases"])
                // A kept line that says only "Dana" still names Dana Miller.
                let firsts = names.compactMap { ForgetQuotes.firstName($0) }
                if (names + firsts).contains(where: { ForgetQuotes.names($0, in: kept) }) { continue }
                try db.execute(sql: "DELETE FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=0",
                               arguments: [conversation.id, row["id"] as Int64])
            }
            try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=?", arguments: [conversation.id])
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation.id])
            handled.insert(conversation.id)
            outcome.partlyCovered.append(conversation.id)
        }
        // 3.3: the builder recomputes inside this transaction (splits, bumps, queues `late_audio`,
        // R58). Scopes it bumped are found by comparing revisions around it.
        let revisionsBefore = try Self.rollupRevisions(db)
        try builder.drain(db)
        let revisionsAfter = try Self.rollupRevisions(db)
        var scopeKeys = Set(revisionsAfter.keys.filter { revisionsAfter[$0] != revisionsBefore[$0] })
        for conversation in partly {
            guard let row = try Row.fetchOne(db, sql: "SELECT state,transcript_rev FROM conversation WHERE id=?", arguments: [conversation.id]),
                  (row["state"] as String) == "closed" else { continue }
            let rev: Int64 = row["transcript_rev"]
            let waiting = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND input_rev=? AND desired=1 AND state NOT IN ('done','superseded'))
                """, arguments: [String(conversation.id), rev])!
            if !waiting {
                // Decision 4 keeps Forget on its owner-structural late-audio lane. It is not an
                // automatic word-upgrade refresh (v2 step 8).
                try ExtractionJobs.queue(db, target: String(conversation.id), rev: rev, reason: "late_audio", settings: settings(), now: stamp, ownerRequested: true)
            }
        }
        // 3.4 and 3.5: summaries of every overlapped conversation and every affected day and week.
        // RV3: a card whose restored recap covered these words loses that recap and gets a new one.
        for id in covered.sorted() {
            guard let old = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=? AND state='closed'", arguments: [id]) else { continue }
            // A new revision, as for a partly covered card: a done generation at the old one is never revived.
            let rev = old + 1
            try db.execute(sql: "UPDATE conversation SET transcript_rev=? WHERE id=?", arguments: [rev, id])
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "late_audio", settings: settings(), now: stamp, ownerRequested: true)
        }
        for id in Array(overlapped.keys) + covered.sorted() {
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
            try TemplateResults.forget(db, conversationID: id)  // TPL2: written results quote forgotten words
            try db.execute(sql: RecapVersionStore.lineageSQL + " DELETE FROM recap_version WHERE conversation_id IN (SELECT id FROM lineage)", arguments: [id])  // RV1, RV3 (merged-in rows too): prior recaps quote them too
            try RelatedLinks.forget(db, conversationID: id)  // REL1: links were found from those words
        }
        for day in days {
            let keys = try store.rollupScopeKeys(forDay: day)
            scopeKeys.insert(keys.day); scopeKeys.insert(keys.week)
        }
        for key in scopeKeys { try db.execute(sql: "DELETE FROM summary WHERE scope IN ('day','week') AND scope_key=?", arguments: [key]) }
        for day in days.sorted() { try store.bumpScopes(db, day: day) }

        // Steps 4 and 5, to a fixpoint (fix 2). Step 4: every person and topic in the database left
        // with no support, read after steps 2 and 3, as flow 12 says. A held repeat (`dup_of`) is
        // not support (R99); any other item is, dropped ones included, as in apply's sweep; a
        // `conversation_person` / `conversation_thread` link is. A `job_input` row is not support
        // (R57 d). Owner-named entities and the self row never qualify.
        // Step 5 deletes dependent untouched items, which can be some entity's last support (an
        // item moved by recomputation after its first links were replaced). So step 4 runs again
        // after each round of step 5, over entities not yet found, until a round finds none.
        // Each round collects the generations and runs that depend on its new entities before
        // anything cascades; the entities themselves are deleted only after the last round.
        var people: [(Int64, String)] = [], threads: [(Int64, String)] = []
        var foundPeople = Set<Int64>(), foundThreads = Set<Int64>()
        var seenGenerations = Set<String>(), seenRuns = Set<Int64>()
        var rollupsBumped = Set<String>()
        var redone = Set<Int64>()
        var pendingOutside = Set<Int64>(), heldByLimit = Set<Int64>(), pendingRollups = Set<[String]>()
        var outsideRedone = 0
        var examined = Set<Int64>()  // outside cards step 5 checked, redone or kept
        var timeConversations = Set<Int64>(), timeRollups = Set<[String]>()
        var round = 0, entityRounds = 0
        var quotedTexts = -1  // forgotten texts at the last round's start: an outside redo adds what it quoted
        while true {
            // DEL2: one this delete left unsupported, or one already unsupported that a touched card's run made
            // or whose name is in the deleted words. An earlier rewrite's unrelated leftover is not swept here.
            func ours(_ entity: Entity, before: Set<Int64>) -> Bool {
                !before.contains(entity.id) || entity.run.map({ touchedRuns.contains($0) }) == true || entity.names.contains(where: { quotes.names($0) })
            }
            let newPeople: [(Int64, String)] = try Self.unsupportedPeople(db)
                .filter { !foundPeople.contains($0.id) && ours($0, before: unsupportedPeopleBefore) }.map { ($0.id, $0.names[0]) }
            let newThreads: [(Int64, String)] = try Self.unsupportedThreads(db)
                .filter { !foundThreads.contains($0.id) && ours($0, before: unsupportedThreadsBefore) }.map { ($0.id, $0.names[0]) }
            // A round with no new name runs again while the last one added forgotten text (a recap it redid), so a
            // card or day summary kept earlier that repeats that recap is checked against it too.
            if round > 0 && newPeople.isEmpty && newThreads.isEmpty && quotes.texts.count == quotedTexts { break }
            if round == 0 || !newPeople.isEmpty || !newThreads.isEmpty { entityRounds += 1 }
            quotedTexts = quotes.texts.count
            round += 1
            people += newPeople; threads += newThreads
            foundPeople.formUnion(newPeople.map(\.0)); foundThreads.formUnion(newThreads.map(\.0))
            for entity in try Self.entities(db, people: [], threads: newThreads.map(\.0)) {
                entity.names.forEach { quotes.addName($0, firstAlone: false) }  // a topic's first word ("The", "Home") is no name
            }
            for entity in try Self.entities(db, people: newPeople.map(\.0), threads: []) {
                for name in entity.names {
                    // "Dana" alone stands for a removed "Dana Miller" only while no one else kept is called Dana.
                    guard let first = ForgetQuotes.firstName(name) else { quotes.addName(name, firstAlone: false); continue }
                    // Any word of a kept person's name or aliases counts ("Dana" as an alias of "Danielle Ruiz").
                    let shared = try Row.fetchAll(db, sql: "SELECT name,aliases FROM person WHERE id NOT IN (SELECT value FROM json_each(?))",
                                                  arguments: [Self.jsonArray(foundPeople)]).contains { row in
                        ([row["name"] as String] + ForgetQuotes.aliases(row["aliases"])).contains { ForgetQuotes.words($0).contains(first) }
                    }
                    quotes.addName(name, firstAlone: !shared)
                }
            }

            // Step 5: one predicate for unfinished jobs and applied outputs (R57 b). A generation
            // depends when any of its jobs' inputs overlaps a hull (time only: `job_input` has no
            // segment column until IM6) or names a step-4 person or topic. Inputs are already
            // transitive (P6 writes the union), so no recursion is needed for spans.
            var dependent = Set<String>()
            if round == 1 {
                for hull in hulls {
                    dependent.formUnion(try String.fetchAll(db, sql: "SELECT DISTINCT j.generation FROM job_input ji JOIN job j ON j.id=ji.job_id WHERE ji.start_time IS NOT NULL AND " + Self.overlaps("ji.start_time", "ji.end_time"), arguments: [hull.end, hull.start]))
                }
                // FGT1: a generation that carried text of unknown provenance (R140) depends on this
                // forget only where the forgotten words could be in it: its own conversation held or quoted them
                // (step 3's overlapped and covered rows), or, for a day or week summary, it is one of the scopes
                // this forget touched. R140's old rule (every unknown generation) and R141/R143's spread through
                // PREVIOUS spans reached almost every recap in the library, because PREVIOUS inputs chain back
                // through earlier conversations. A delete must never rewrite unrelated recaps.
                if !hulls.isEmpty {
                    for row in try Row.fetchAll(db, sql: "SELECT DISTINCT generation,kind,target FROM job WHERE inputs_unknown=1") {
                        let kind: String = row["kind"], target: String = row["target"]
                        let reached = kind == "extract" ? Int64(target).map { touched.contains($0) } ?? false : scopeKeys.contains(target)
                        if reached { dependent.insert(row["generation"]) }
                    }
                }
            }
            // DEL2: what reached a run through the deleted time (its own span, PREVIOUS, an example) may be quoted
            // in any words; what reached it only as a name on the PEOPLE or TOPICS list is quoted only by that name.
            let throughTime = dependent
            for (id, _) in newPeople { dependent.formUnion(try String.fetchAll(db, sql: "SELECT DISTINCT j.generation FROM job_input ji JOIN job j ON j.id=ji.job_id WHERE ji.person_id=?", arguments: [id])) }
            for (id, _) in newThreads { dependent.formUnion(try String.fetchAll(db, sql: "SELECT DISTINCT j.generation FROM job_input ji JOIN job j ON j.id=ji.job_id WHERE ji.thread_id=?", arguments: [id])) }
            dependent.subtract(seenGenerations)
            seenGenerations.formUnion(dependent)

            // Applied outputs are found through their own runs (R57 c) before any job row changes.
            var dependentRuns: [Int64] = [], timeRuns = Set<Int64>()
            for generation in dependent.sorted() {
                let runs = try Int64.fetchAll(db, sql: "SELECT r.id FROM run r JOIN job j ON j.id=r.job_id WHERE j.generation=? AND r.applied=1", arguments: [generation])
                dependentRuns += runs
                if throughTime.contains(generation) { timeRuns.formUnion(runs) }
            }
            dependentRuns = dependentRuns.filter { seenRuns.insert($0).inserted }

            // Unfinished work: cancelled with its whole generation (invariant 5), target advanced and queued again.
            for generation in dependent.sorted() {
                // A done (applied) generation has nothing left to cancel, but its uploaded file may still be remote.
                try Self.purgeBatchFiles(db, generation: generation)
                let rows = try Row.fetchAll(db, sql: "SELECT kind,target,reason,desired,state FROM job WHERE generation=? AND state!='done' ORDER BY part", arguments: [generation])
                guard !rows.isEmpty else { continue }
                let wasDesired = rows.contains { ($0["desired"] as Bool) && ($0["state"] as String) != "superseded" }
                try cancel(db, generation: generation, at: stamp)
                outcome.cancelledGenerations.append(generation)
                guard wasDesired, let first = rows.first else { continue }
                let kind: String = first["kind"], target: String = first["target"]
                switch kind {
                case "extract":
                    guard let id = Int64(target), !handled.contains(id) else { continue }
                    try redo(db, conversation: id, reason: first["reason"], handled: &handled, at: stamp)
                case "day":
                    // Decision 6: the scope is advanced; P8's scheduler queues the stale scope.
                    if rollupsBumped.insert(target).inserted { try store.bumpScopes(db, day: target) }
                default:
                    if rollupsBumped.insert(target).inserted { try Self.bumpWeek(db, key: target) }
                }
            }

            // Applied outputs (R56 a, R57 c). Owner-touched items stay (R57 b); repeats go with the
            // other untouched items (R100).
            // DEL2: an output outside the delete (a card it did not touch, a day or week it did not bump) is
            // thrown out only when it quotes what was deleted: a phrase of the deleted words or of a touched
            // card's recap, or the name of a person or topic this delete removes. Having had them as background
            // (PREVIOUS, the PEOPLE and TOPICS lists every request carries) is not quoting them. One kept this
            // round is checked again in later rounds, against the names those rounds remove.
            var redoConversations = Set<Int64>(), rollups = pendingRollups
            for run in dependentRuns {
                var reached = Set<Int64>()
                for row in try Row.fetchAll(db, sql: "SELECT scope,scope_key FROM summary WHERE run_id=?", arguments: [run]) {
                    let scope: String = row["scope"], key: String = row["scope_key"]
                    if scope == "conversation" { if let id = Int64(key) { reached.insert(id) } }
                    else {
                        rollups.insert([scope, key])
                        if timeRuns.contains(run) { timeRollups.insert([scope, key]) }
                    }
                }
                reached.formUnion(try Int64.fetchAll(db, sql: "SELECT DISTINCT conversation_id FROM item WHERE run_id=? AND owner_state='none'", arguments: [run]))
                redoConversations.formUnion(reached)
                if timeRuns.contains(run) { timeConversations.formUnion(reached) }
            }
            pendingRollups = []
            for rollup in rollups.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                let scope = rollup[0], key = rollup[1]
                if !scopeKeys.contains(key) && !rollupsBumped.contains(key) {
                    let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope=? AND scope_key=?", arguments: [scope, key]) ?? ""
                    guard quotes.quoted(in: ForgetQuotes.strings(json: body), phrases: timeRollups.contains(rollup)) else { pendingRollups.insert(rollup); continue }
                }
                try db.execute(sql: "DELETE FROM summary WHERE scope=? AND scope_key=?", arguments: [scope, key])
                if rollupsBumped.insert(key).inserted {
                    if scope == "day" { try store.bumpScopes(db, day: key) } else { try Self.bumpWeek(db, key: key) }
                }
            }
            redoConversations.formUnion(pendingOutside)
            pendingOutside = []
            for id in redoConversations.sorted() {
                if !touched.contains(id) && !redone.contains(id) {
                    examined.insert(id)
                    var own = ForgetQuotes()
                    try own.addTexts(of: db, conversation: id, untouchedOnly: true)
                    // Linked to a removed person or topic, made by a run that read a touched card's own words (an item
                    // moved here by recomputation), or a held repeat of a deleted item: it came from the deleted words.
                    let linked = try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM item WHERE conversation_id=? AND owner_state='none'
                          AND (person_id IN (SELECT value FROM json_each(?)) OR thread_id IN (SELECT value FROM json_each(?))
                               OR run_id IN (SELECT value FROM json_each(?)) OR id IN (SELECT value FROM json_each(?))))
                          OR EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=? AND run_id IN (SELECT value FROM json_each(?)))
                        """, arguments: [id, Self.jsonArray(foundPeople), Self.jsonArray(foundThreads), Self.jsonArray(touchedRuns),
                                         Self.jsonArray(repeats), String(id), Self.jsonArray(touchedRuns)]) ?? false
                    guard linked || quotes.quoted(in: own.texts, phrases: timeConversations.contains(id)) else { pendingOutside.insert(id); continue }
                    // Replay after a restore (journal == false) has no stop: the snapshot predates the delete, so every
                    // recap that quotes it must lose those words before they reach the mirror or a backup (#984 M1).
                    guard !journal || outsideRedone < Self.outsideRedoLimit else { heldByLimit.insert(id); continue }
                    outsideRedone += 1
                    // What it quoted is forgotten text too: a later card that read this recap must not keep it.
                    for text in own.texts { quotes.add(text) }
                    try Self.clearTopicSummaries(db, conversations: [id])
                }
                try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
                try db.execute(sql: RecapVersionStore.lineageSQL + " DELETE FROM recap_version WHERE conversation_id IN (SELECT id FROM lineage)", arguments: [id])  // RV1, RV3 (merged-in rows too): prior recaps read the same words
                try db.execute(sql: "DELETE FROM item WHERE conversation_id=? AND owner_state='none'", arguments: [id])
                try RelatedLinks.forget(db, conversationID: id)
                if let day = try String.fetchOne(db, sql: "SELECT day FROM conversation WHERE id=?", arguments: [id]) { try store.bumpScopes(db, day: day) }
                if !handled.contains(id) { try redo(db, conversation: id, reason: "transcript_replaced", handled: &handled, at: stamp) }
                if redone.insert(id).inserted { outcome.redone.append(id) }
            }
        }
        outcome.sweepRounds = entityRounds
        // DEL2: a kept recap's earlier Versions can quote what its current one does not. A Version that names a
        // removed person or topic goes, and so does one of a card the deleted time reached that repeats its words.
        // Only cards whose recap depended on this delete are read: the others never had its words or names.
        // A card's Versions include those of rows merged into it (RV1's lineage), as the recap screen shows them.
        for id in examined.sorted() {
            for row in try Row.fetchAll(db, sql: RecapVersionStore.lineageSQL + " SELECT id,body,layout FROM recap_version WHERE conversation_id IN (SELECT id FROM lineage)",
                                        arguments: [id]) {
                let texts = ForgetQuotes.strings(json: row["body"]) + ((row["layout"] as String?).map(ForgetQuotes.strings(json:)) ?? [])
                if quotes.quoted(in: texts, phrases: timeConversations.contains(id)) {
                    try db.execute(sql: "DELETE FROM recap_version WHERE id=?", arguments: [row["id"] as Int64])
                }
            }
        }
        outcome.keptRecaps = pendingOutside.subtracting(redone).sorted()
        outcome.heldByLimit = heldByLimit.subtracting(redone).sorted()
        if !outcome.heldByLimit.isEmpty {
            Self.log.error("forget_redo_limit held=\(outcome.heldByLimit.count, privacy: .public)")
        }

        // Dependent forgets (Ask F4, IM6), with the entities still in place (decision 18).
        let scope = ForgetScope(ranges: hulls, people: people.map(\.0), threads: threads.map(\.0))
        try AskStore.markForForget(db, scope: scope)
        if !reversibleConnector {
            outcome.madeItems += try AskStore.finishForget(db, rangeIDs: hulls.map(\.id), at: stamp)
        }
        if !hulls.isEmpty { try AskStore.stopWritingForForget(db) }
        for hook in dependents { outcome.madeItems += try hook(db, scope) }

        // Last, the step-4 entities. A surviving repeat's pointer is cleared first (decision 8): a
        // repeat never props up an entity (R99), and the foreign key would otherwise fail.
        var deletedNames: [String] = [], deletedTitles: [String] = []
        for (id, name) in people {
            try db.execute(sql: "UPDATE item SET person_id=NULL WHERE person_id=? AND dup_of IS NOT NULL", arguments: [id])
            try db.execute(sql: """
                DELETE FROM person WHERE id=? AND owner_named=0 AND is_self=0
                  AND NOT EXISTS(SELECT 1 FROM item WHERE person_id=person.id) AND NOT EXISTS(SELECT 1 FROM conversation_person WHERE person_id=person.id)
                """, arguments: [id])
            if db.changesCount > 0 { outcome.deletedPeople.append(id); deletedNames.append(name) }
        }
        for (id, title) in threads {
            try db.execute(sql: "UPDATE item SET thread_id=NULL WHERE thread_id=? AND dup_of IS NOT NULL", arguments: [id])
            try db.execute(sql: """
                DELETE FROM thread WHERE id=? AND owner_named=0
                  AND NOT EXISTS(SELECT 1 FROM item WHERE thread_id=thread.id) AND NOT EXISTS(SELECT 1 FROM conversation_thread WHERE thread_id=thread.id)
                """, arguments: [id])
            if db.changesCount > 0 { outcome.deletedThreads.append(id); deletedTitles.append(title) }
        }

        // Step 6: earlier journal rows (R18, R25, R51 d), and the edits whose words this delete took (DEL-4).
        try Self.blankEdits(db, edits)
        try Self.blankJournal(db, anchors: stored.map { JournalAnchor(segmentUID: $0.segmentUID, start: $0.start, end: $0.end) },
                              names: deletedNames, titles: deletedTitles, madeItems: outcome.madeItems)

        // Step 7: the forget row, ranges only (R14; IM-E's shape, decision 3). `forget_clock` moved in step 1 (R107).
        if journal { try Self.journalForget(db, hulls: stored, cuts: cuts, uid: makeUID(), at: stamp) }
        return outcome
    }

    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Forget")

    /// DEL2: a segment's lines around a range to be deleted, read before the delete (with the audio widening,
    /// since the hull can be wider than the chosen range).
    /// DEL-4: the owner-edited lines in the window, as `lines` reads them.
    static func editedLines(_ db: Database, segmentID: Int64, start: Int64, end: Int64) throws -> [ForgottenEditedLine] {
        try Row.fetchAll(db, sql: """
            SELECT CAST(round(start_time*1000) AS INTEGER) AS lo,CAST(round(end_time*1000) AS INTEGER) AS hi,text FROM transcript_chunk
            WHERE segment_id=? AND owner_edited=1 AND start_time*1000 < ? AND end_time*1000 > ? ORDER BY start_time,id
            """, arguments: [segmentID, end, start]).map { ForgottenEditedLine(segmentID: segmentID, start: $0["lo"], end: $0["hi"], text: $0["text"]) }
    }
    static func lines(_ db: Database, segmentID: Int64, start: Int64, end: Int64) throws -> [(id: Int64, start: Int64, end: Int64, text: String)] {
        try Row.fetchAll(db, sql: """
            SELECT id,CAST(round(start_time*1000) AS INTEGER) AS lo,CAST(round(end_time*1000) AS INTEGER) AS hi,text FROM transcript_chunk
            WHERE segment_id=? AND start_time*1000 < ? AND end_time*1000 > ? ORDER BY start_time,id
            """, arguments: [segmentID, end, start]).map { ($0["id"], $0["lo"], $0["hi"], $0["text"]) }
    }
    /// The words the hull took from those lines, read after the delete and after `keepOtherSide`: a line put back
    /// (a new row, or the old row reused) holds kept words, which are cut out. The rest stays one text, so a phrase
    /// across two lines is still a phrase; it breaks only where kept words were taken out.
    static func forgottenText(_ db: Database, segmentID: Int64, before lines: [(id: Int64, start: Int64, end: Int64, text: String)],
                              hull: ForgottenHull, start: Int64, end: Int64) throws -> [String] {
        let gone = lines.filter { overlaps(start: $0.start, end: $0.end, hull: hull) }
        let goneIDs = Set(gone.map(\.id)), earlier = Set(lines.map(\.id))
        // Each kept part is cut out once, from its own line: a reused row from the line it was, a new row from the
        // first line that holds it (longest first, so a short part never breaks a longer one). The cut is a break.
        var texts = gone.map(\.text), newRows: [String] = []
        let cut = "\u{0}"
        func take(_ text: String, at index: Int) -> Bool {
            guard let range = texts[index].range(of: text) else { return false }
            texts[index].replaceSubrange(range, with: cut)
            return true
        }
        for line in try Self.lines(db, segmentID: segmentID, start: start, end: end)
        where (!earlier.contains(line.id) || goneIDs.contains(line.id)) && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let index = gone.firstIndex(where: { $0.id == line.id }), take(line.text, at: index) { continue }
            newRows.append(line.text)
        }
        for text in newRows.sorted(by: { $0.count > $1.count }) {
            _ = texts.indices.first { take(text, at: $0) }
        }
        return texts.joined(separator: " ").components(separatedBy: cut).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// A person or topic as step 4 reads it: its name (and earlier names) and the run that made it.
    struct Entity { let id: Int64; let names: [String]; let run: Int64? }
    /// Step 4's test: no owner name, no item but a held repeat (R99), no link.
    static func unsupportedPeople(_ db: Database) throws -> [Entity] {
        try Row.fetchAll(db, sql: """
            SELECT id,name,aliases,run_id FROM person WHERE owner_named=0 AND is_self=0
              AND NOT EXISTS(SELECT 1 FROM item WHERE person_id=person.id AND dup_of IS NULL)
              AND NOT EXISTS(SELECT 1 FROM conversation_person WHERE person_id=person.id)
            ORDER BY id
            """).map(Self.person)
    }
    static func unsupportedThreads(_ db: Database) throws -> [Entity] {
        try Row.fetchAll(db, sql: """
            SELECT id,title AS name,aliases,run_id FROM thread WHERE owner_named=0
              AND NOT EXISTS(SELECT 1 FROM item WHERE thread_id=thread.id AND dup_of IS NULL)
              AND NOT EXISTS(SELECT 1 FROM conversation_thread WHERE thread_id=thread.id)
            ORDER BY id
            """).map(Self.person)
    }
    static func entities(_ db: Database, people: [Int64], threads: [Int64]) throws -> [Entity] {
        try Row.fetchAll(db, sql: "SELECT id,name,aliases,run_id FROM person WHERE id IN (SELECT value FROM json_each(?))", arguments: [jsonArray(Set(people))]).map(person)
            + Row.fetchAll(db, sql: "SELECT id,title AS name,aliases,run_id FROM thread WHERE id IN (SELECT value FROM json_each(?))", arguments: [jsonArray(Set(threads))]).map(person)
    }
    private static func person(_ row: Row) -> Entity {
        Entity(id: row["id"], names: [row["name"] as String] + ForgetQuotes.aliases(row["aliases"]), run: row["run_id"])
    }
    static func jsonArray(_ ids: Set<Int64>) -> String { "[" + ids.sorted().map(String.init).joined(separator: ",") + "]" }

    /// The R30 way: revision advanced, queued again at it (closed only), day and week bumped.
    private func redo(_ db: Database, conversation id: Int64, reason: String, handled: inout Set<Int64>, at stamp: Int64) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT state,day FROM conversation WHERE id=?", arguments: [id]),
              (row["state"] as String) != "merged" else { return }
        try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id])
        handled.insert(id)
        try store.bumpScopes(db, day: row["day"])
        // An open conversation gets `new` at close (decision 5).
        guard (row["state"] as String) == "closed" else { return }
        let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id])!
        try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: reason, settings: settings(), now: stamp, ownerRequested: true)
    }

    /// Stops a generation as a whole (invariant 5) and marks its files for purge (R31). Every
    /// unfinished part loses `desired`, its bodies and its `job_input`. Unsent parts are superseded.
    /// A `received` part is recorded with `applied = 0` and superseded here, with the two
    /// statements of `drainObsolete` (its cost was counted at receive; `run.job_id` is unique).
    /// A `sending` part is left to `receive`, which stops it. Every submission whose file holds a
    /// part of the generation, in any state, is flagged for the batch worker (R76, P9; `purgeBatchFiles`).
    func cancel(_ db: Database, generation: String, at stamp: Int64) throws {
        try Self.cancelGeneration(db, generation: generation, at: stamp)
    }
    /// `cancel`'s statements, shared with IM3's minimal Delete this import (`ImportLanes`).
    static func cancelGeneration(_ db: Database, generation: String, at stamp: Int64) throws {
        try purgeBatchFiles(db, generation: generation)
        for row in try Row.fetchAll(db, sql: "SELECT * FROM job WHERE generation=? AND state!='done'", arguments: [generation]) {
            let job = ProcessingQueue.Job(row)
            try db.execute(sql: "DELETE FROM job_input WHERE job_id=?", arguments: [job.id])
            try db.execute(sql: "UPDATE job SET inputs_unknown=0 WHERE id=?", arguments: [job.id])
            if job.state == "received" {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
                    VALUES(?,?,?,?,?,?,?,?,?,'cloud',
                      EXISTS(SELECT 1 FROM batch_member bm WHERE bm.job_id=? AND bm.attempt_id=(SELECT MAX(id) FROM job_attempt WHERE job_id=?)),0,?)
                    """, arguments: [job.id, job.kind, job.target, job.inputRev, job.provider, job.model, job.promptVersion, job.schemaVersion, job.effort,
                                     job.id, job.id, stamp])
                try db.execute(sql: """
                    UPDATE job SET state='superseded', desired=0, request_body=NULL, source_map=NULL, response_body=NULL, updated_at=? WHERE id=?
                    """, arguments: [stamp, job.id])
            }
            try db.execute(sql: """
                UPDATE job SET desired=0, request_body=NULL, source_map=NULL, response_body=NULL, purge_files=1, updated_at=? WHERE id=?
                """, arguments: [stamp, job.id])
        }
        try ExtractionJobs.supersedeUnsent(db, where: "generation=?", arguments: [generation], now: stamp)
    }

    /// R76 by durable membership (P9 fix 2; Codex 1, Muse New 4): every submission whose uploaded file holds a line of
    /// `generation`, whatever that job's state now (`batched`, `received`, `done`, superseded), is marked for purge
    /// (cancelled and its file deleted) while anything of it is still remote: a batch not yet collected, or a file
    /// not yet deleted. Keyed off `batch_member` (plus the job's own `submission_id`, which only adds), never off the
    /// job's state, so a part already read (or applied) while another member of its file is pending still takes the
    /// file down.
    /// P9 fix 3 (Muse New D): a member dropped unsent (`dropped_at`: left out before the upload, or removed in a
    /// re-upload) was never in the file that went up, so it marks nothing; nor does the job's `submission_id` left
    /// pointing at the submission that dropped it.
    static func purgeBatchFiles(_ db: Database, generation: String) throws {
        try HostedSummaryOutbox.markRecapErased(db, generation: generation)
        try db.execute(sql: """
            UPDATE batch_submission SET purge_remote=1 WHERE purge_remote=0
              AND id IN (SELECT bm.submission_id FROM batch_member bm JOIN job j ON j.id=bm.job_id WHERE j.generation=? AND bm.dropped_at IS NULL
                UNION SELECT j.submission_id FROM job j WHERE j.generation=? AND j.submission_id IS NOT NULL
                  AND NOT EXISTS(SELECT 1 FROM batch_member d WHERE d.submission_id=j.submission_id AND d.job_id=j.id AND d.dropped_at IS NOT NULL))
              AND (state IN ('open','cancelling') OR (state='creating' AND input_file_id IS NOT NULL)
                OR (input_file_id IS NOT NULL AND file_deleted_at IS NULL))
            """, arguments: [generation, generation])
    }

    /// Decision 7 and R59: every historical row whose `merged_into` chain points at it goes first,
    /// deepest first, then the row; each with its jobs stopped and its summary deleted.
    private func deleteConversation(_ db: Database, id: Int64, outcome: inout Outcome, at stamp: Int64) throws {
        let history = try Int64.fetchAll(db, sql: """
            WITH RECURSIVE h(id,depth) AS (
              SELECT id,1 FROM conversation WHERE merged_into=?
              UNION ALL SELECT c.id,h.depth+1 FROM conversation c JOIN h ON c.merged_into=h.id)
            SELECT id FROM h ORDER BY depth DESC,id
            """, arguments: [id])
        for row in history + [id] {
            // Every generation of the conversation, applied ones too, takes its uploaded batch file down (R76).
            for generation in try String.fetchAll(db, sql: "SELECT DISTINCT generation FROM job WHERE kind='extract' AND target=?", arguments: [String(row)]) {
                try Self.purgeBatchFiles(db, generation: generation)
            }
            for generation in try String.fetchAll(db, sql: "SELECT DISTINCT generation FROM job WHERE kind='extract' AND target=? AND state!='done'", arguments: [String(row)]) {
                try cancel(db, generation: generation, at: stamp)
                outcome.cancelledGenerations.append(generation)
            }
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(row)])
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE conversation_id=?)", arguments: [row])! {
                throw ForgetError.conversationHoldsItems(row)
            }
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [row])
            outcome.deletedConversations.append(row)
        }
    }

    static func bumpWeek(_ db: Database, key: String) throws {
        try db.execute(sql: "INSERT INTO rollup_input(scope_key,rev) VALUES(?,1) ON CONFLICT(scope_key) DO UPDATE SET rev=rollup_input.rev+1", arguments: [key])
    }
    /// A surviving topic's paragraph may quote a recap that is about to go. Clear it now,
    /// including the claim an in-flight reply would otherwise use to write it back.
    static func clearTopicSummaries(_ db: Database, conversations: Set<Int64>) throws {
        guard !conversations.isEmpty else { return }
        try db.execute(sql: """
            UPDATE thread SET topic_summary='',summary_fingerprint=NULL,summary_dirty=1,
                              summary_claim=NULL,summary_started_at=NULL
            WHERE id IN (SELECT thread_id FROM conversation_thread
                         WHERE conversation_id IN (SELECT value FROM json_each(?)))
            """, arguments: [Self.jsonArray(conversations)])
    }
    private static func rollupRevisions(_ db: Database) throws -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT scope_key,rev FROM rollup_input").map { ($0["scope_key"] as String, $0["rev"] as Int64) })
    }
    /// Half-open spans merged where they touch or overlap.
    static func union(_ spans: [(Int64, Int64)]) -> [(Int64, Int64)] {
        var merged: [(Int64, Int64)] = []
        for span in spans.sorted(by: { $0 < $1 }) {
            if let last = merged.last, span.0 <= last.1 { merged[merged.count - 1].1 = max(last.1, span.1) } else { merged.append(span) }
        }
        return merged
    }

    // MARK: - Journal (steps 6 and 7)

    struct JournalAnchor: Equatable { let segmentUID: String; let start: Int64; let end: Int64 }

    /// The forget journal row: `{"ranges":[{"chosen_end","chosen_start","end_time","segment_uid","start_time"}]}`,
    /// sorted keys, no text; `start_time`/`end_time` is the hull (R106). `item_uid` NULL, `replayed_at = at`.
    static func journalForget(_ db: Database, hulls: [ForgottenHull], cuts: [Int64: [Int64]] = [:], uid: String, at: Int64) throws {
        let ranges: [[String: Any]] = try hulls.map { hull in
            var range: [String: Any] = ["segment_uid": hull.segmentUID, "start_time": hull.start, "end_time": hull.end,
                                        "chosen_start": hull.chosenStart, "chosen_end": hull.chosenEnd]
            // The owner cuts inside a line this forget kept a side of (step 1).
            if let points = cuts[hull.id], !points.isEmpty { range["cuts"] = points }
            // Keep the original journal anchor for an actually rekeyed row. A pre-repair
            // snapshot still knows that anchor; a current reader prefers the canonical UID.
            if let row = try Row.fetchOne(db, sql: """
                SELECT custody_legacy_uid,CAST(round(start_time*1000) AS INTEGER) AS start_ms
                FROM segment WHERE id=? AND custody_legacy_uid IS NOT NULL
                """, arguments: [hull.segmentID]) {
                range["segment_uid"] = row["custody_legacy_uid"] as String
                range["custody_uid"] = hull.segmentUID
                range["custody_start_ms"] = row["start_ms"] as Int64
            }
            return range
        }
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: ["ranges": ranges], options: [.sortedKeys]), as: UTF8.self)
        try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,'forget',?,NULL,?,?)", arguments: [uid, at, payload, at])
    }

    static let textKeys = ["text", "evidence", "person_name", "thread_title", "title", "sent_text"]

    /// Step 6: blanks copied text in `owner_action` payloads, whether or not their items exist.
    /// By anchor (segment uid and time) for any kind; by deleted person name and topic title,
    /// ignoring case, no aliases (R56 d); by made item for `made-rename` titles. Ids, uids,
    /// kinds, times, `uploaded_at` and anchors stay; other keys stay; sorted keys on rewrite.
    static func blankJournal(_ db: Database, anchors: [JournalAnchor], names: [String], titles: [String], madeItems: [String]) throws {
        let names = Set(names.map { $0.lowercased() }.filter { !$0.isEmpty })
        let titles = Set(titles.map { $0.lowercased() }.filter { !$0.isEmpty })
        let made = Set(madeItems)
        let anchors = try anchors.filter { !$0.segmentUID.isEmpty }.flatMap { anchor -> [JournalAnchor] in
            // A pre-repair journal may quote the old UID even if this Forget used the UUID.
            guard let id = try CustodyRecordingIdentity.segmentID(db, uid: anchor.segmentUID),
                  let row = try Row.fetchOne(db, sql: "SELECT uid,custody_legacy_uid FROM segment WHERE id=? AND custody_legacy_uid IS NOT NULL", arguments: [id])
            else { return [anchor] }
            let uid: String = row["uid"], legacy: String = row["custody_legacy_uid"]
            let alias = anchor.segmentUID == uid ? legacy : uid
            return [anchor, JournalAnchor(segmentUID: alias, start: anchor.start, end: anchor.end)]
        }
        guard !anchors.isEmpty || !names.isEmpty || !titles.isEmpty || !made.isEmpty else { return }
        for row in try Row.fetchAll(db, sql: "SELECT id,kind,payload FROM owner_action ORDER BY id") {
            let text: String = row["payload"]
            if names.isEmpty && titles.isEmpty && made.isEmpty && !anchors.contains(where: { text.contains($0.segmentUID) }) { continue }
            guard var payload = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { continue }
            var changed = false
            func clear(_ key: String) {
                if let value = payload[key] as? String, !value.isEmpty { payload[key] = ""; changed = true }
            }
            let sources = payload["sources"] as? [[String: Any]] ?? []
            let anchored = sources.contains { source in
                guard let uid = source["segment_uid"] as? String, let start = (source["start_time"] as? NSNumber)?.int64Value,
                      let end = (source["end_time"] as? NSNumber)?.int64Value else { return false }
                return anchors.contains { $0.segmentUID == uid && start < $0.end && $0.start < max(end, start + 1) }
            }
            if anchored {
                for key in textKeys { clear(key) }
                payload["sources"] = sources.map { source -> [String: Any] in
                    var source = source
                    if let quote = source["quote"] as? String, !quote.isEmpty { source["quote"] = ""; changed = true }
                    return source
                }
            }
            if var changes = payload["changes"] as? [[String: Any]] {
                for index in changes.indices {
                    guard let uid = changes[index]["segment_uid"] as? String,
                          let startSeconds = (changes[index]["start_time"] as? NSNumber)?.doubleValue else { continue }
                    let start = Int64((startSeconds * 1_000).rounded())
                    let endSeconds = (changes[index]["end_time"] as? NSNumber)?.doubleValue
                    let end = endSeconds.map { Int64(($0 * 1_000).rounded()) } ?? (start + 1)
                    guard anchors.contains(where: {
                        $0.segmentUID == uid && start < $0.end && $0.start < max(end, start + 1)
                    }) else { continue }
                    for key in ["original_text", "corrected_text", "original_words", "corrected_words",
                                "old_words", "new_words"] {
                        if let value = changes[index][key] as? String, !value.isEmpty {
                            changes[index][key] = ""; changed = true
                        }
                    }
                }
                payload["changes"] = changes
            }
            if let name = payload["person_name"] as? String, names.contains(name.lowercased()) { clear("person_name") }
            if let title = payload["thread_title"] as? String, titles.contains(title.lowercased()) { clear("thread_title") }
            if (row["kind"] as String) == "made-rename",
               let uid = (payload["uid"] as? String) ?? (payload["made_uid"] as? String), made.contains(uid) { clear("title") }
            guard changed else { continue }
            let rewritten = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
            try db.execute(sql: "UPDATE owner_action SET payload=? WHERE id=?", arguments: [rewritten, row["id"] as Int64])
        }
    }
}

// MARK: - The forget call

/// Decision 20: one forget at a time, so one forget's cleanup never removes another's marker
/// while that one is between its commit and its cleanup.
actor ForgetSerial {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }  // ownership is handed over by `release`
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

final class ProcessingForget {
    /// The data-free archive tick (decision 10): posted after commit, no `userInfo`. Nothing observes it yet.
    static let didCommit = Notification.Name("ProcessingForget.didCommit")
    /// Review #715: when the last Forget committed (ms), kept so work that starts later (a diagnostics copy) can tell it
    /// was made before a Forget, even one finished at launch before any observer existed. It lives in the account's own
    /// setting table (the database the Forget ran on), written directly because a launch finish runs while storage is
    /// still opening, before `AccountSettings.standard` can.
    static let lastCommittedKey = "forget.lastCommittedAt"
    static func lastCommitted(_ settings: AccountSettings = .standard) -> Int64 {
        settings.string(forKey: lastCommittedKey).flatMap { Int64($0) } ?? 0
    }
    static func noteCommitted(_ database: RecapDatabase) {
        let now = String(Int64(Date().timeIntervalSince1970 * 1000))
        try? database.queue.write { db in try AccountSettings.set(db, value: now, forKey: lastCommittedKey) }
        NotificationCenter.default.post(name: didCommit, object: nil)
    }
    /// Decision 9: "cleanup pending" has no place in the schema, so it is a file in the root.
    static let markerName = "forget-cleanup.pending"
    /// Fixed temporary paths under the storage root that Forget deletes after commit (R51 f, R62 a).
    /// The archive scope is being rewritten (R121 to R125) and may move them; the slice that
    /// writes these files owns this list.
    static let archiveTemporaryPaths = ["archive/outbox/snapshot.tmp.sqlite", "archive/outbox/snapshot.a4.lzfse", "archive/outbox/journal.a4.jsonl", "archive/restore"]

    struct Result: Equatable {
        let ranges: [ForgottenHull]
        let outcome: ForgetSteps.Outcome
        /// False when the FTS5 `secure-delete` option was not available at open (decision 13).
        let indexOverwrite: Bool
        let checkpoint: RecapDatabase.Checkpoint?
        /// False when a file could not be deleted; the marker stays and launch repeats the cleanup.
        let cleanedUp: Bool
    }

    let database: RecapDatabase
    let steps: ForgetSteps
    private let stopPlayback: (Set<Int64>) async -> Void
    private let cancelTransfers: () async -> Void
    let root: URL
    let temporaryDirectory: URL
    /// Decision 20: process-wide, so two engines (a screen's and a hook's) still run one at a time.
    private static let serial = ForgetSerial()
    /// Tests: called after the commit, before the cleanup (`true`), and after the cleanup, before the checkpoint (`false`).
    var afterCommitHook: (Bool) throws -> Void = { _ in }
    /// Tests (FG1): runs with the playback gate closed and playback stopped, just before the transaction.
    var beforeCommitHook: () async throws -> Void = {}
    var transactionCompletion: (Database) throws -> Void = { _ in }
    /// FG1: nil means the process-wide `PlaybackGate.shared` (resolved on the main actor at forget time).
    private let gate: PlaybackGate?

    init(database: RecapDatabase, repository: TranscriptRepository, builder: ConversationBuilder, store: ProcessingStore,
         settings: @escaping () -> ConversationBuilder.JobSettings,
         stopPlayback: @escaping (Set<Int64>) async -> Void, cancelTransfers: @escaping () async -> Void,
         root: URL, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() },
         dependents: [DependentForget] = [], gate: PlaybackGate? = nil) {
        self.database = database
        self.gate = gate
        steps = ForgetSteps(repository: repository, builder: builder, store: store, settings: settings, now: now, makeUID: makeUID, dependents: dependents)
        self.stopPlayback = stopPlayback; self.cancelTransfers = cancelTransfers
        self.root = root.standardizedFileURL; self.temporaryDirectory = temporaryDirectory
    }

    var markerURL: URL { root.appendingPathComponent(Self.markerName) }

    /// Every non-import segment a wall-clock span overlaps, as the owner's chosen ranges.
    static func ranges(_ db: Database, start: Int64, end: Int64) throws -> [ForgetRange] {
        try Int64.fetchAll(db, sql: """
            SELECT id FROM segment WHERE import_id IS NULL AND start_time*1000 < ? AND COALESCE(end_time*1000, 9.0e18) > ? ORDER BY start_time,id
            """, arguments: [end, start]).map { ForgetRange(segmentID: $0, start: start, end: end) }
    }
    func ranges(start: Int64, end: Int64) throws -> [ForgetRange] { try database.queue.read { try Self.ranges($0, start: start, end: end) } }

    /// Flow 12, one at a time: marker, playback gate closed and playback stopped (R22, FG1), the
    /// transaction, playback stopped again and the gate reopened, cleanup, checkpoint, marker removed.
    @discardableResult
    func forget(ranges: [ForgetRange]) async throws -> Result {
        try await forget(ranges: { ranges }, transaction: { try self.commit(ranges: ranges) })
    }

    func forget(ranges: () throws -> [ForgetRange], transaction: () throws -> ForgetSteps.Outcome) async throws -> Result {
        await Self.serial.acquire()
        do {
            let result = try await forgetNow(ranges(), transaction: transaction)
            await Self.serial.release()
            return result
        } catch {
            await Self.serial.release()
            throw error
        }
    }

    private func forgetNow(_ ranges: [ForgetRange], transaction: () throws -> ForgetSteps.Outcome) async throws -> Result {
        // Fix 2: a marker already there is an earlier forget's pending cleanup (decision 9). A
        // failed transaction removes the marker only when this call created it.
        let created = try writeMarker()
        // FG1: the playback gate is closed from before the stop (R22) until after the commit and a
        // second stop, so no player can start sound from the audio being forgotten in between.
        // Every path out of this block (a thrown commit, a thrown hook, a cancelled task) stops
        // again and reopens; nothing between `close()` and the `open()` below can leave early.
        let gate = await Self.resolve(self.gate)
        await gate.close()
        let outcome: ForgetSteps.Outcome
        do {
            await stopPlayback(Set(ranges.map(\.segmentID)))
            try await beforeCommitHook()
            do { outcome = try transaction() } catch { if created { removeMarker() }; throw error }
        } catch {
            await gate.stopAllAndOpen()
            throw error
        }
        await gate.stopAllAndOpen()
        try afterCommitHook(true)
        await cancelTransfers()
        let cleaned = cleanupFiles()
        Self.noteCommitted(database)
        try afterCommitHook(false)
        let checkpoint = database.checkpoint()
        if cleaned && checkpoint?.busy == 0 { removeMarker() }
        return Result(ranges: outcome.hulls, outcome: outcome, indexOverwrite: database.openReport.ftsSecureDelete,
                      checkpoint: checkpoint, cleanedUp: cleaned)
    }

    @MainActor private static func resolve(_ gate: PlaybackGate?) -> PlaybackGate { gate ?? .shared }

    /// The transaction (steps 1 to 7), synchronous so a test hook on the transport's actor can
    /// call it. It does none of the after-commit work.
    @discardableResult
    func commit(ranges: [ForgetRange]) throws -> ForgetSteps.Outcome {
        try database.queue.write { db in
            let recordings = try ServerForgetOutbox.completedRecordings(db, touchedBy: ranges)
            let hulls = try steps.step1(db, ranges: ranges)
            let outcome = try steps.apply(db, hulls: hulls, journal: true)
            if !outcome.deletedConversations.isEmpty {
                try ServerForgetOutbox.enqueueUnownedRecordings(db, recordings: recordings)
            }
            try transactionCompletion(db)
            return outcome
        }
    }

    /// True when this call created the marker; false when an earlier forget's marker was there.
    /// A successful cleanup removes it either way: the cleanup is idempotent and covers what any
    /// earlier forget left.
    private func writeMarker() throws -> Bool {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let created = !FileManager.default.fileExists(atPath: markerURL.path)
        if created {
            try Data().write(to: markerURL, options: [.completeFileProtectionUntilFirstUserAuthentication])
        }
        let handle = try FileHandle(forWritingTo: markerURL)
        try handle.synchronize(); try handle.close()
        try CaptureFileRewriter.syncDirectory(root)
        return created
    }
    private func removeMarker() { try? FileManager.default.removeItem(at: markerURL) }

    /// The idempotent after-commit file work (R31, R51 f, R62 a). True when nothing failed.
    func cleanupFiles() -> Bool { Self.cleanupFiles(root: root, database: database, temporaryDirectory: temporaryDirectory) }

    static func cleanupFiles(root: URL, database: RecapDatabase, temporaryDirectory: URL) -> Bool {
        var ok = (try? ProcessingQueue.purgeMarked(database: database, uploads: temporaryDirectory.appendingPathComponent("processing", isDirectory: true),
                                                   below: temporaryDirectory)) != nil
        if !HostedSummaryOutbox.erase(in: root) { ok = false }
        if !HostedSummaryOutbox.scrubRecaps(in: root, database: database) { ok = false }
        let manager = FileManager.default
        // Fix 3: no `fileExists` preflight. Foundation answers false both for "missing" and for
        // "cannot be determined" (an inaccessible parent), so the operation is attempted and only
        // an explicit no-such-file error counts as nothing to do. Any other error fails the
        // cleanup: the marker stays and launch repeats it.
        // Fix 4 (R133): nothing is listed or removed through a symbolic link at or below the base
        // folder. Every component under the base is checked first; a link component means the path
        // is unsafe and the cleanup fails. A final item that is itself a link is removed as a link.
        func remove(_ url: URL) {
            do { try manager.removeItem(at: url) } catch where isMissing(error) {} catch { ok = false }
        }
        func contents(_ directory: URL) -> [URL] {
            do { return try listDirectory(directory) } catch where isMissing(error) { return [] } catch { ok = false; return [] }
        }
        // `tmp/batch` is listed, so the folder itself must not be a link either.
        switch pathSafety(base: temporaryDirectory, components: ["batch"], checkLast: true) {
        case .safe: for file in contents(temporaryDirectory.appendingPathComponent("batch", isDirectory: true)) { remove(file) }
        case .missing: break
        case .unsafe: ok = false
        }
        for path in archiveTemporaryPaths {
            switch pathSafety(base: root, components: path.split(separator: "/").map(String.init), checkLast: false) {
            case .missing: continue
            case .unsafe: ok = false; continue
            case .safe: break
            }
            let url = root.appendingPathComponent(path)
            // A directory keeps its own entry and loses its contents; anything else is removed. The
            // kind is read from the item itself, and a failure to read it is not "missing".
            do {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isSymbolicLink != true, values.isDirectory == true { for file in contents(url) { remove(file) } }
                else { remove(url) }
            } catch where isMissing(error) {} catch { ok = false }
        }
        if !MadeSweep.purge(root: root, temporaryDirectory: temporaryDirectory, database: database) { ok = false }
        if !silenceQuarantinedAudio(root: root, database: database) { ok = false }
        return ok
    }

    /// A restore moves the old audio tree to `audio-before-restore` (ArchiveRestoreCutover) and keeps it
    /// with no expiry. No segment points at those files any more, so the per-segment rewrite (R17)
    /// never reaches them and their rows end `none`. Here every forgotten range, old or new, is
    /// silenced in them the same way (R63: each frame and its clocks stay, only the payload goes), so
    /// forgotten words do not live on in the moved copy. Idempotent: a file nothing changes in is
    /// left as it is. A file that fails keeps the cleanup failing, so the marker stays and launch retries.
    static func silenceQuarantinedAudio(root: URL, database: RecapDatabase) -> Bool {
        switch pathSafety(base: root, components: [quarantineFolder], checkLast: true) {
        case .missing: return true
        case .unsafe: return false
        case .safe: break
        }
        let ranges: [ForgottenRange]
        do {
            ranges = try database.queue.read { db in try forgottenCaptureRanges(db) }
        } catch { return false }
        guard !ranges.isEmpty else { return true }
        var ok = true
        let manager = FileManager.default
        let base = root.appendingPathComponent(quarantineFolder, isDirectory: true)
        // The enumerator does not descend through links; a linked file is skipped, never rewritten.
        guard let walker = manager.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                              errorHandler: { _, error in if !Self.isMissing(error) { ok = false }; return true }) else { return false }
        var files: [URL] = []
        for case let url as URL in walker {
            // Outside imports (`<digest>/external/<uid>`) are their own lane: Forget never reaches an
            // import (ForgetSteps.step1), so their moved-aside recordings are left whole. Import Delete
            // removes them (OutsideAudioPlacement.delete).
            if walker.level == 2, url.lastPathComponent == "external" { walker.skipDescendants(); continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { ok = false; continue }
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            files.append(url)
        }
        for url in files {
            if url.pathExtension == "rewrite" {
                // A temporary copy a killed run left; the original beside it is still whole.
                do { try manager.removeItem(at: url) } catch where isMissing(error) {} catch { ok = false }
                continue
            }
            do { try silence(url, ranges: ranges) } catch { ok = false }
        }
        return ok
    }
    /// Every forgotten range on a capture segment (outside imports are their own lane).
    static func forgottenCaptureRanges(_ db: Database) throws -> [ForgottenRange] {
        try Row.fetchAll(db, sql: "SELECT f.start_time,f.end_time,f.chosen_start,f.chosen_end FROM forgotten_range f JOIN segment s ON s.id=f.segment_id WHERE s.import_id IS NULL ORDER BY f.id").map {
            ForgottenRange(start: $0["start_time"], end: $0["end_time"], chosenStart: $0["chosen_start"], chosenEnd: $0["chosen_end"])
        }
    }
    /// Silences `ranges` in one capture file in place (R63). A file nothing changes in, or that is not
    /// a capture file, is left as it is.
    static func silence(_ url: URL, ranges: [ForgottenRange]) throws {
        guard !ranges.isEmpty else { return }
        let manager = FileManager.default
        let temporary = url.appendingPathExtension("rewrite")
        do {
            // Only a file holding a forgotten frame that still has sound is rewritten, so a file
            // the ranges never touch (or an unreadable tail) is never copied over.
            guard try holdsForgottenSound(url, ranges: ranges) else { return }
            if manager.fileExists(atPath: temporary.path) { try manager.removeItem(at: temporary) }
            try CaptureFileRewriter.removeFrames(from: url, to: temporary, ranges: ranges)
            guard Darwin.rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try CaptureFileRewriter.syncDirectory(url.deletingLastPathComponent())
        } catch CaptureStoreError.invalidHeader {
            try? manager.removeItem(at: temporary)  // not a capture file: nothing of a recording to silence
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }
    private static func holdsForgottenSound(_ url: URL, ranges: [ForgottenRange]) throws -> Bool {
        let reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true)
        var clock = CaptureWallClock()
        while true {
            let next: CapturedFrame?
            do { next = try reader.next() } catch CaptureStoreError.invalidRecord { return false }
            guard let frame = next else { return false }
            let wall = clock.map(frame)
            if frame.opus != CaptureSilence.packet,
               ranges.contains(where: { $0.selectsFrame(arrival: frame.arrivalUnixMilliseconds, wall: wall) }) { return true }
        }
    }
    /// The folder ArchiveRestoreCutover moves the old audio tree into.
    static let quarantineFolder = "audio-before-restore"

    /// The directory listing the cleanup uses; tests replace it to inject an enumeration error.
    static var listDirectory: (URL) throws -> [URL] = { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }

    /// Only an explicit no-such-file error means "already gone": Cocoa 260 or 4, POSIX `ENOENT`, or
    /// an `ENOENT` underneath. EACCES, EPERM, ENOTDIR, EIO and the rest are failures (fix 3).
    static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOENT) { return true }
        return false
    }

    enum PathSafety { case safe, missing, unsafe }
    /// R133. Checks, one component at a time and without following links, `base` itself and then the
    /// path `components` below it (folders above `base` are not checked). `checkLast: false`
    /// leaves the final item to the caller, which removes a final link as a link. A component that
    /// is a link, or cannot be read for any reason but no-such-file, makes the path `.unsafe`; a
    /// component that is explicitly missing makes it `.missing` (nothing there to touch). The race
    /// between this check and the use is accepted by R133: only the app writes in its container.
    static func pathSafety(base: URL, components: [String], checkLast: Bool) -> PathSafety {
        // Fix 5: the base itself first. R133 covers the data root and the temporary folder as well
        // as everything below them, so a base that is a link (to an outside folder holding its own
        // `batch`, `processing` or `archive`) is unsafe. Folders above the base are not checked:
        // system paths such as /var are links on the test host. The path is rebuilt without a
        // trailing slash, because lstat on `link/` follows the link.
        let baseURL = URL(fileURLWithPath: base.path)
        do {
            if try baseURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { return .unsafe }
        } catch where isMissing(error) { return .missing } catch { return .unsafe }
        var url = baseURL
        for (index, component) in components.enumerated() {
            url = url.appendingPathComponent(component)
            if index == components.count - 1 && !checkLast { break }
            do {
                if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { return .unsafe }
            } catch where isMissing(error) { return .missing } catch { return .unsafe }
        }
        return .safe
    }

    /// Launch (decision 9): a marker left by a killed forget repeats the cleanup and the
    /// checkpoint, then goes. The open already ran one checkpoint (R38). A job still `sending`
    /// here is a stale row of the killed process: its mark stays, and `recover` finishes it.
    @discardableResult
    static func finishInterrupted(root: URL, database: RecapDatabase,
                                  temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> Bool {
        let marker = root.appendingPathComponent(markerName)
        guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        let cleaned = cleanupFiles(root: root, database: database, temporaryDirectory: temporaryDirectory)
        noteCommitted(database)
        if cleaned && database.checkpoint()?.busy == 0 { try? FileManager.default.removeItem(at: marker) }
        return true
    }
}

// MARK: - The queue's purge (R31, P6 gap 3)

extension ProcessingQueue {
    /// Deletes the upload file of every `purge_files` job that is not `sending`, and clears the
    /// mark once the file is gone. A `sending` job keeps its mark until its transfer ends.
    func purgeMarked() throws { try Self.purgeMarked(database: store.database, uploads: uploads) }

    /// Fix 4 (R133): a file that could not be removed, or reached without crossing a link, leaves its
    /// mark. Thrown after every other job has been handled and its mark cleared.
    struct PurgeIncomplete: Error {}

    /// `below` is the folder `uploads` lives under, whose components are checked for links (R133);
    /// without it only `uploads` itself is. A mark is cleared once the removal succeeds or the file
    /// is explicitly missing; any other failure keeps the mark and, after the other jobs, throws
    /// `PurgeIncomplete` (so Forget's cleanup fails and keeps its marker).
    static func purgeMarked(database: RecapDatabase, uploads: URL, below: URL? = nil) throws {
        let marked = try database.queue.read { try Row.fetchAll($0, sql: "SELECT id,job_key,state FROM job WHERE purge_files=1") }
        guard !marked.isEmpty else { return }
        var base = uploads.deletingLastPathComponent(), folders = [uploads.lastPathComponent]
        if let below {
            let parts = uploads.standardizedFileURL.pathComponents, root = below.standardizedFileURL.pathComponents
            if parts.count > root.count, Array(parts.prefix(root.count)) == root { base = below; folders = Array(parts.dropFirst(root.count)) }
        }
        var cleared: [Int64] = [], failed = false
        for row in marked where (row["state"] as String) != "sending" {
            let name = (row["job_key"] as String) + ".json"
            switch ProcessingForget.pathSafety(base: base, components: folders + [name], checkLast: false) {
            case .missing: cleared.append(row["id"]); continue
            case .unsafe: failed = true; continue
            case .safe: break
            }
            do { try FileManager.default.removeItem(at: uploads.appendingPathComponent(name)); cleared.append(row["id"]) }
            catch where ProcessingForget.isMissing(error) { cleared.append(row["id"]) }
            catch { failed = true }
        }
        if !cleared.isEmpty {
            try database.queue.write { db in
                for id in cleared { try db.execute(sql: "UPDATE job SET purge_files=0 WHERE id=? AND state!='sending'", arguments: [id]) }
            }
        }
        if failed { throw PurgeIncomplete() }
    }
}

// MARK: - Scope keys (decision 19)

extension ProcessingStore {
    /// The day and ISO-week keys `bumpScopes` writes to `rollup_input`, from the same
    /// `RollupScopes` rule and the store's zone. P8 may add a similar helper: merge them then.
    func rollupScopeKeys(forDay day: String) throws -> (day: String, week: String) {
        guard let week = RollupScopes.week(ofDay: day, timeZone: timeZone) else { throw StoreError.invalidDay }
        return (day, week)
    }
}

// MARK: - FGT1 repair

/// FGT1: older delete rules could queue a paid rewrite of nearly every recap in the library (R140/R141/R143).
/// On the first launch after the fix, an unsent rewrite for a conversation that holds none of the forgotten ranges
/// is held (`held_forget_sweep`); it is never sent or released by the spending sweep. Only the sweep's
/// `transcript_replaced` redos are held: step 3's own `late_audio` rewrites (cards that held or quoted the words,
/// whose spans the forget already shortened, split or only covered) stay queued. The forget row and its jobs
/// share the forget's stamp (`journalForget(at:)` and `ExtractionJobs.queue(now:)`).
enum ForgetSweepRepair {
    static let migration = "fgt1-hold-forget-sweep-rewrites"
    static let heldError = "held_forget_sweep"

    @discardableResult
    static func holdRunawayRewrites(_ db: Database, now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws -> Int {
        try db.execute(sql: """
            UPDATE job SET state='held', error=?, updated_at=?
            WHERE kind='extract' AND desired=1 AND reason='transcript_replaced'
              AND (state='queued' OR (state='held' AND error='held_spend'))
              AND EXISTS(SELECT 1 FROM owner_action a WHERE a.kind='forget' AND a.at=job.created_at)
              AND NOT EXISTS(
                SELECT 1 FROM owner_action a, json_each(a.payload,'$.ranges') r, conversation c
                WHERE a.kind='forget' AND a.at=job.created_at AND c.id=CAST(job.target AS INTEGER)
                  AND c.start_time < json_extract(r.value,'$.end_time') AND json_extract(r.value,'$.start_time') < MAX(c.end_time, c.start_time + 1))
            """, arguments: [heldError, now])
        return db.changesCount
    }
}

// MARK: - DEL2: what a recap quotes

/// DEL2: a recap outside a delete depends on it only if the recap itself quotes what was deleted. Context alone
/// (PREVIOUS or the list of people and topics) is not enough. The recap must hold the whole name of a person or
/// topic the delete removes, or, when the deleted time reached it (its PREVIOUS or an importance example), a run
/// of `phrase` words from the deleted lines or from a touched card's recap.
/// Matching is on lowercased letters and digits, so case and punctuation do not hide a quote.
struct ForgetQuotes {
    static let phrase = 5
    private(set) var texts: [String] = []
    private var runs = Set<[String]>()
    private var nameList: [[String]] = []

    mutating func add(_ text: String) {
        texts.append(text)
        let words = Self.words(text)
        guard words.count >= Self.phrase else { return }
        for start in 0...(words.count - Self.phrase) { runs.insert(Array(words[start..<(start + Self.phrase)])) }
    }
    /// Titles that come before a name and are no name of their own ("Dr Patel" is not "Dr").
    static let honorifics: Set<String> = ["mr", "mrs", "ms", "miss", "mx", "dr", "doctor", "prof", "professor", "sir", "madam",
                                          "aunt", "auntie", "uncle", "grandma", "grandpa", "nana", "papa", "pastor", "rev", "father", "sister", "brother", "coach"]
    /// A removed name; for a person (`firstAlone`) also their first name on its own when the name has more words
    /// ("Dana Miller" is "Dana" in most recaps). Topics never: a title's first word is no name.
    mutating func addName(_ name: String, firstAlone: Bool) {
        let words = Self.words(name)
        if !words.isEmpty { nameList.append(words) }
        if firstAlone, let first = Self.firstName(name) { nameList.append([first]) }
    }
    /// The first word of a name of two or more words, past any honorific ("Dr Patel" is "Patel"), when it is a name on its own.
    static func firstName(_ name: String) -> String? {
        let parts = Self.words(name)
        // "Dr Patel" and "Uncle Bob" are "Patel" and "Bob": the word after an honorific is the name even when it is the last.
        guard let index = parts.firstIndex(where: { !honorifics.contains($0) }), index > 0 || index < parts.count - 1,
              parts[index].count >= 3 else { return nil }
        return parts[index]
    }
    /// The recap (its text and layout, not section headings) and key details (text and evidence) of a conversation; `untouchedOnly` leaves
    /// out the owner's confirmed and edited ones, which stay whatever step 5 decides.
    mutating func addTexts(of db: Database, conversation id: Int64, untouchedOnly: Bool) throws {
        if let row = try Row.fetchOne(db, sql: "SELECT body,layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]) {
            Self.strings(json: row["body"]).forEach { add($0) }
            if let layout: String = row["layout"] { Self.strings(json: layout).forEach { add($0) } }
        }
        for item in try Row.fetchAll(db, sql: "SELECT text,evidence FROM item WHERE conversation_id=?" + (untouchedOnly ? " AND owner_state='none'" : ""), arguments: [id]) {
            add(item["text"]); add(item["evidence"])
        }
    }

    /// Whether `name` is in the deleted words or a touched recap, as whole words.
    func names(_ name: String) -> Bool { texts.contains { Self.names(name, in: $0) } }

    /// A removed name in any candidate, or, with `phrases`, a run of `phrase` words of the forgotten text.
    func quoted(in candidates: [String], phrases: Bool) -> Bool {
        candidates.contains { text in
            let words = Self.words(text)
            if nameList.contains(where: { Self.contains(words, $0) }) { return true }
            guard phrases, words.count >= Self.phrase else { return false }
            return (0...(words.count - Self.phrase)).contains { runs.contains(Array(words[$0..<($0 + Self.phrase)])) }
        }
    }

    /// Lowercased words; an apostrophe stays inside a word ("don't" is not "don") and a possessive 's goes ("Dana's" is "dana").
    static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { word -> String in
                var word = String(word)
                if word.hasSuffix("'s") { word.removeLast(2) }
                return word.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            }
            .filter { !$0.isEmpty }
    }
    static func names(_ name: String, in text: String) -> Bool {
        let needle = words(name)
        return !needle.isEmpty && contains(words(text), needle)
    }
    private static func contains(_ words: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, words.count >= needle.count else { return false }
        return (0...(words.count - needle.count)).contains { Array(words[$0..<($0 + needle.count)]) == needle }
    }
    static func aliases(_ json: String?) -> [String] {
        guard let json, let list = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String] else { return [] }
        return list
    }
    /// Every string value of a recap body but section headings: titles, gists, write-up text.
    static func strings(json: String) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { return [json] }
        var out: [String] = []
        func walk(_ value: Any, key: String?) {
            switch value {
            case let text as String: if key != "heading" { out.append(text) }
            case let list as [Any]: list.forEach { walk($0, key: key) }
            case let map as [String: Any]: map.forEach { walk($0.value, key: $0.key) }
            default: break
            }
        }
        walk(object, key: nil)
        return out
    }
}

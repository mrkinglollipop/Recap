import Foundation
import GRDB

/// One reader for a conversation's transcript (scope-import, "Where the lanes are kept apart"; the
/// doc calls it `lines(for:)`). A pendant conversation reads pendant-lane chunks in its span, exactly
/// as `ProcessingStore.transcriptLines` does; an import conversation reads its own segments' chunks
/// and nothing else, whatever their times (IR1, C3).
enum ConversationTranscript {
    /// A zero-gap cut shares the left's last end with the right's first start. The line at
    /// that clock belongs to the right only, including during settlement and local extraction.
    static func pendantEndExclusive(_ db: Database, start: Int64, end: Int64) throws -> Int64 {
        try Int64.fetchOne(db, sql: """
            SELECT MIN(start_time) FROM conversation WHERE import_id IS NULL AND state!='merged'
              AND start_time>? AND start_time<=?
            """, arguments: [start, end]) ?? (end + 1)
    }

    static func pendantLines(_ db: Database, start: Int64, end: Int64, store: ProcessingStore) throws -> [ProcessingStore.TranscriptLine] {
        try store.transcriptLines(db, startTime: start, endTime: pendantEndExclusive(db, start: start, end: end))
    }

    struct Transcript {
        var lines: [ProcessingStore.TranscriptLine]
        /// nil for the pendant lane.
        var importID: Int64?
        /// What the `SOURCE:` line says; nil for the pendant lane.
        var source: ExtractionInputBuilder.ImportSource?
    }

    /// nil when the conversation row does not exist.
    static func read(_ db: Database, conversationID: Int64, store: ProcessingStore) throws -> Transcript? {
        guard let conversation = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [conversationID]) else { return nil }
        guard let importID: Int64 = conversation["import_id"] else {
            let start: Int64 = conversation["start_time"], end: Int64 = conversation["end_time"]
            return Transcript(lines: try pendantLines(db, start: start, end: end, store: store), importID: nil, source: nil)
        }
        // The same columns, rounding, error and order as `transcriptLines`, keyed by segment, not time.
        var lines = try Row.fetchAll(db, sql: """
            SELECT t.id AS chunk_id,t.segment_id,s.uid AS segment_uid,t.owner_edited,
              CAST(round(t.start_time*1000) AS INTEGER) AS start_ms,
              CAST(round(t.end_time*1000) AS INTEGER) AS end_ms,t.text,t.words
            FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id JOIN outside_import i ON i.id=s.import_id
            WHERE s.import_id=? AND i.state='ready'
            ORDER BY start_ms,end_ms,s.uid,t.id
            """, arguments: [importID]).map { row -> ProcessingStore.TranscriptLine in
                guard let uid: String = row["segment_uid"], !uid.isEmpty else { throw ProcessingStore.StoreError.missingSegmentUID }
                let start: Int64 = row["start_ms"]
                let words = TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(start))
                return ProcessingStore.TranscriptLine(chunkID: row["chunk_id"], segmentID: row["segment_id"], segmentUID: uid, startTime: start, endTime: row["end_ms"], text: row["text"], words: words, ownerEdited: row["owner_edited"])
            }
        lines = try SpeakerStore(database: store.database).label(db, lines: lines, start: 0, end: 0, importID: importID)
        guard let row = try Row.fetchOne(db, sql: "SELECT kind,timing,time_known FROM outside_import WHERE id=?", arguments: [importID]) else {
            return Transcript(lines: [], importID: importID, source: nil)
        }
        let kind: ExtractionInputBuilder.ImportSource.Kind = (row["kind"] as String) == "text" ? .text : .audio
        let timeKnown = (row["time_known"] as Int64) != 0
        // A NULL `timing` (audio) is not estimated. Invented clock times (R117) are not shown either.
        let timed = (row["timing"] as String?) != "estimated" && timeKnown
        let ownerIsMe = kind == .text && lines.contains { SpeakerLabels.splitLabel($0.text)?.name == "Me" }
        return Transcript(lines: lines, importID: importID,
                          source: .init(kind: kind, timed: timed, timeKnown: timeKnown, ownerIsMe: ownerIsMe))
    }
}

/// Word-precise conversation membership. The owner's Separate at a tapped sentence puts a
/// conversation boundary inside a chunk; the chunk row is not rewritten (only a Forget of one side's words is). Each side reads the
/// words whose clock is in its span, so Undo restores the chunk whole. Only the owner's active
/// Separate points cut words; every other edge keeps a chunk whole, by its start. A cut chunk
/// that loses usable word timings (none stored or words that no longer match its text) stays whole
/// on the right of the cut, and the builder moves the cut to its start. Corrections retain adjusted
/// word timings, so an owner-edited correction can preserve an existing Separate boundary. The processing reader, Home's snapshot and the Separate operation
/// all use these rules, so the line the owner sees is where the split lands.
enum TranscriptCut {
    /// How far before a span a chunk that runs into it can start: longer than any pendant chunk (600 s).
    static let lookback: Int64 = 900_000

    /// The clock that places each word: the chunk's start for its first word, otherwise the
    /// word's start but never before the chunk's start.
    static func clocks(_ words: [TimedTranscript.Word], chunkStart: Int64) -> [Int64] {
        words.indices.map { clock(words[$0], at: $0, chunkStart: chunkStart) }
    }
    /// The clock of the word at `index` in its chunk's words.
    static func clock(_ word: TimedTranscript.Word, at index: Int, chunkStart: Int64) -> Int64 {
        index == 0 ? chunkStart : max(chunkStart, Int64(clamping: word.startUnixMilliseconds))
    }

    /// The words' text ranges when the words can place a cut: they match the text and their clocks never go back.
    static func ranges(words: [TimedTranscript.Word]?, text: String, ownerEdited _: Bool, chunkStart: Int64) -> [Range<String.Index>]? {
        guard let words, !words.isEmpty else { return nil }
        let clock = clocks(words, chunkStart: chunkStart)
        guard zip(clock, clock.dropFirst()).allSatisfy({ $0.0 <= $0.1 }) else { return nil }
        return SpeakerStore.textRanges(for: words, in: text)
    }

    enum Share: Equatable { case whole, outside, words(Range<Int>) }

    /// The owner's active Separate points, sorted: the only edges that cut inside a chunk. Every
    /// other edge (automatic boundaries, a forget, a span's own end) keeps a chunk whole, by its start.
    static func ownerCuts(_ db: Database, from: Int64 = Int64.min, to: Int64 = Int64.max) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT DISTINCT at_time FROM conversation_adjustment
            WHERE kind='split' AND origin='manual' AND undone_at IS NULL AND at_time IS NOT NULL AND at_time>=? AND at_time<=?
            ORDER BY at_time
            """, arguments: [from, to])
    }
    /// Each active owner cut, keyed by the one chunk it cuts (chunk id to its sorted cuts). That is
    /// the chunk the cut was made in: the pendant chunk across the point that its words still cut
    /// exactly there; failing that, one its words still cut; failing that, the first across it by
    /// start (a cut chunk that lost its word timings). Any other chunk across the point, such as an
    /// overlapping stream's, ignores the cut and goes whole by its start. The builder and every
    /// reader use this one map, so they agree on which chunk a cut splits or moves. `to` bounds it to
    /// the span's end (inclusive), so a read of one conversation never walks the cuts after it.
    static func ownedCuts(_ db: Database, from: Int64 = Int64.min, to: Int64 = Int64.max) throws -> [Int64: [Int64]] {
        var owned: [Int64: [Int64]] = [:]
        for point in try ownerCuts(db, from: from, to: to) {
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.id,CAST(round(t.start_time*1000) AS INTEGER) AS lo,t.text,t.words,t.owner_edited
                FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                WHERE s.import_id IS NULL AND t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
                  AND CAST(round(t.start_time*1000) AS INTEGER)<? AND CAST(round(t.end_time*1000) AS INTEGER)>?
                ORDER BY lo,CAST(round(t.end_time*1000) AS INTEGER),s.uid,t.id
                """, arguments: [point - lookback, point, point, point])
            // 0: its words cut exactly at the point; 1: its words still cut there; 2: they can't.
            let ranks = rows.map { row -> Int in
                let lo: Int64 = row["lo"]
                let words = TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: lo))
                guard let words, let found = cutWords(words: words, text: row["text"], ownerEdited: row["owner_edited"], chunkStart: lo, cuts: [point]),
                      let index = found.at[point] else { return 2 }
                return clocks(words, chunkStart: lo)[index] == point ? 0 : 1
            }
            guard let best = ranks.indices.min(by: { ranks[$0] < ranks[$1] }) else { continue }
            owned[rows[best]["id"] as Int64, default: []].append(point)
        }
        return owned
    }

    /// The owner cuts strictly inside (chunkStart, chunkEnd), from sorted `cuts`.
    static func inside(_ cuts: [Int64], chunkStart: Int64, chunkEnd: Int64) -> [Int64] {
        var low = 0, high = cuts.count
        while low < high { let mid = (low + high) / 2; if cuts[mid] <= chunkStart { low = mid + 1 } else { high = mid } }
        var result: [Int64] = []
        while low < cuts.count && cuts[low] < chunkEnd { result.append(cuts[low]); low += 1 }
        return result
    }

    /// The one rule the builder and every reader share for a chunk with owner cuts inside it: the
    /// first word each cut puts on its right (the first word whose clock is at or after it), and
    /// the chunk's word count. nil when the chunk can't be cut by words (no usable timings, words
    /// that do not match its text, or a cut after its last word): then it stays whole and goes to the right
    /// of its first cut, and the builder moves those cuts to the chunk's start (`snapped`).
    static func cutWords(words: [TimedTranscript.Word]?, text: String, ownerEdited: Bool, chunkStart: Int64,
                         cuts inside: [Int64]) -> (count: Int, at: [Int64: Int])? {
        guard let words, ranges(words: words, text: text, ownerEdited: ownerEdited, chunkStart: chunkStart) != nil else { return nil }
        let clock = clocks(words, chunkStart: chunkStart)
        var at: [Int64: Int] = [:]
        for cut in inside {
            // Index 0 clocks at the chunk's start, before any inside cut, so a found index is at least 1.
            guard let index = clock.firstIndex(where: { $0 >= cut }) else { return nil }
            at[cut] = index
        }
        return (words.count, at)
    }

    /// What a chunk gives the span [start, end). An edge cuts inside the chunk only when it is one
    /// of the owner's cuts this chunk owns (`ownedCuts`, sorted): then the span gets the words whose
    /// clock is inside it. Otherwise the whole chunk goes to the span its start is in.
    static func share(chunkStart: Int64, chunkEnd: Int64, words: [TimedTranscript.Word]?, text: String, ownerEdited: Bool,
                      start: Int64, end: Int64, cuts: [Int64]) -> Share {
        let byStart: Share = start <= chunkStart && chunkStart < end ? .whole : .outside
        let inside = Self.inside(cuts, chunkStart: chunkStart, chunkEnd: chunkEnd)
        let startCut = inside.contains(start), endCut = inside.contains(end)
        guard startCut || endCut else { return byStart }
        guard let cut = cutWords(words: words, text: text, ownerEdited: ownerEdited, chunkStart: chunkStart, cuts: inside) else {
            // Whole, on the right of its first cut: the side that cut never ends up empty.
            return start == inside[0] ? .whole : .outside
        }
        if !startCut && chunkStart < start { return .outside }
        let first = startCut ? cut.at[start] ?? 0 : 0
        let last = endCut ? cut.at[end] ?? cut.count : cut.count
        guard first < last else { return .outside }
        return first == 0 && last == cut.count ? .whole : .words(first..<last)
    }

    /// The text of `words` (indexes into the chunk's words), trimmed.
    static func text(_ text: String, ranges: [Range<String.Index>], words: Range<Int>) -> String {
        String(text[ranges[words.lowerBound].lowerBound..<ranges[words.upperBound - 1].upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The part of a whole chunk line that holds `range` of its words; nil when that part has no text.
    static func piece(_ line: ProcessingStore.TranscriptLine, _ range: Range<Int>) -> ProcessingStore.TranscriptLine? {
        guard let words = line.words, let ranges = Self.ranges(words: words, text: line.text, ownerEdited: line.ownerEdited, chunkStart: line.startTime) else { return line }
        let text = Self.text(line.text, ranges: ranges, words: range)
        guard !text.isEmpty else { return nil }
        let kept = Array(words[range])
        let clock = clocks(words, chunkStart: line.startTime)
        var piece = ProcessingStore.TranscriptLine(chunkID: line.chunkID, segmentID: line.segmentID, segmentUID: line.segmentUID,
            startTime: clock[range.lowerBound], endTime: range.upperBound == words.count ? line.endTime : Int64(clamping: kept[kept.count - 1].endUnixMilliseconds),
            text: text, words: kept, wordRange: range)
        piece.ownerEdited = line.ownerEdited
        return piece
    }

    /// Word indexes in a chunk where a sentence starts and a cut lands exactly there: every word
    /// before it places before its clock, and the clock is inside the chunk. Always starts with 0.
    static func sentenceStarts(words: [TimedTranscript.Word]?, text: String, ownerEdited: Bool, chunkStart: Int64, chunkEnd: Int64) -> [Int] {
        guard let words, let ranges = Self.ranges(words: words, text: text, ownerEdited: ownerEdited, chunkStart: chunkStart) else { return [0] }
        let clock = clocks(words, chunkStart: chunkStart)
        var starts = [0]
        for index in words.indices.dropFirst() where clock[index - 1] < clock[index] && clock[index] < chunkEnd {
            let previous = text[ranges[index - 1]].trimmingCharacters(in: .whitespacesAndNewlines)
            if Chunker.endsSentence(previous[...]) { starts.append(index) }
        }
        return starts
    }

    /// Whether Separate has somewhere to cut: two or more lines, or one recorded line that Separate
    /// mode shows as two or more sentences. For one line that is the mode's own rule (`sentences`),
    /// read from the stored words (the snapshot's lines carry none) and ownership: an owner-corrected
    /// line, or one without usable word timings, has nothing to cut.
    static func canSeparate(_ db: Database, lines: [TranscriptChunk]) throws -> Bool {
        guard lines.count == 1 else { return lines.count > 1 }
        guard lines[0].importID == nil else { return false }
        return try !sentences(db, lines: lines).isEmpty
    }

    /// Home's per-conversation lines: the part of `chunk` inside [start, end), or nil when none is.
    /// `stored` reads the chunk's words and ownership only for a chunk an owner cut falls inside.
    static func line(_ chunk: TranscriptChunk, start: Int64, end: Int64, cuts: [Int64],
                     stored: (Int64) throws -> (words: [TimedTranscript.Word]?, ownerEdited: Bool)?) rethrows -> TranscriptChunk? {
        let chunkStart = Int64((chunk.start * 1000).rounded()), chunkEnd = Int64((chunk.end * 1000).rounded())
        let inside = Self.inside(cuts, chunkStart: chunkStart, chunkEnd: chunkEnd)
        guard inside.contains(start) || inside.contains(end), let saved = try stored(chunk.id) else {
            return start <= chunkStart && chunkStart < end ? chunk : nil
        }
        switch share(chunkStart: chunkStart, chunkEnd: chunkEnd, words: saved.words, text: chunk.text, ownerEdited: saved.ownerEdited,
                     start: start, end: end, cuts: inside) {
        case .outside: return nil
        case .whole: return chunk
        case .words(let range):
            guard let words = saved.words, let ranges = Self.ranges(words: words, text: chunk.text, ownerEdited: saved.ownerEdited, chunkStart: chunkStart) else { return nil }
            return Self.part(chunk, words: words, ranges: ranges, range: range, chunkStart: chunkStart)
        }
    }

    /// One part of a chunk as a line: its words, text and clocks. `firstWord` keeps the part's place in the chunk.
    static func part(_ chunk: TranscriptChunk, words: [TimedTranscript.Word], ranges: [Range<String.Index>], range: Range<Int>, chunkStart: Int64) -> TranscriptChunk {
        let clock = clocks(words, chunkStart: chunkStart)
        let end = range.upperBound == words.count ? chunk.end : Double(words[range.upperBound - 1].endUnixMilliseconds) / 1000
        var result = TranscriptChunk(id: chunk.id, segmentID: chunk.segmentID, start: Double(clock[range.lowerBound]) / 1000, end: end,
                                     text: Self.text(chunk.text, ranges: ranges, words: range), audioPath: chunk.audioPath, importID: chunk.importID,
                                     providerSpeakerHints: chunk.providerSpeakerHints, words: Array(words[range]))
        result.firstWord = range.lowerBound
        return result
    }

    /// Separate mode: each word-timed line as one row per sentence, keyed by chunk id. A line with
    /// one sentence, or no usable word timings, is left out and shows whole, as it does elsewhere.
    static func sentences(_ db: Database, lines: [TranscriptChunk]) throws -> [TranscriptChunk.ID: [TranscriptChunk]] {
        var result: [TranscriptChunk.ID: [TranscriptChunk]] = [:]
        for line in lines where line.importID == nil {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT CAST(round(start_time*1000) AS INTEGER) AS start_ms,CAST(round(end_time*1000) AS INTEGER) AS end_ms,text,words,owner_edited
                FROM transcript_chunk WHERE id=?
                """, arguments: [line.id]) else { continue }
            let chunkStart: Int64 = row["start_ms"], chunkEnd: Int64 = row["end_ms"], text: String = row["text"], ownerEdited: Bool = row["owner_edited"]
            guard let words = TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: chunkStart)),
                  let ranges = Self.ranges(words: words, text: text, ownerEdited: ownerEdited, chunkStart: chunkStart) else { continue }
            let lower = line.firstWord
            let upper = min(words.count, line.words.map { lower + $0.count } ?? words.count)
            guard lower < upper else { continue }
            let starts = [lower] + sentenceStarts(words: words, text: text, ownerEdited: ownerEdited, chunkStart: chunkStart, chunkEnd: chunkEnd)
                .filter { lower < $0 && $0 < upper }
            guard starts.count > 1 else { continue }
            let whole = TranscriptChunk(id: line.id, segmentID: line.segmentID, start: line.start, end: line.end, text: text, audioPath: line.audioPath,
                                        importID: line.importID, providerSpeakerHints: line.providerSpeakerHints)
            result[line.id] = starts.indices.map { index in
                Self.part(whole, words: words, ranges: ranges, range: starts[index]..<(index + 1 < starts.count ? starts[index + 1] : upper), chunkStart: chunkStart)
            }
        }
        return result
    }
}

import Foundation
import GRDB

/// Owner-initiated transcript corrections. They change transcript data only; a recap rewrite is
/// queued separately, when the owner accepts the update card.
enum TranscriptCorrections {
    enum Scope: String { case line, conversation }
    struct Result: Equatable { let count: Int; let oldWords: String; let newWords: String }
    struct History: Equatable, Identifiable {
        let id: Int64
        let chunkID: Int64
        let oldWords: String
        let newWords: String
        let rangeStart: Int
        let rangeLength: Int
    }

    static func history(_ db: Database, conversation: Int64) throws -> [History] {
        let visible = Dictionary(uniqueKeysWithValues: try chunks(db, conversation: conversation).map { ($0.id, $0.visibleUTF16) })
        return try Row.fetchAll(db, sql: """
            SELECT id,chunk_id,old_words,new_words,range_start,range_length
            FROM transcript_correction ORDER BY id
            """).compactMap {
                let chunkID: Int64 = $0["chunk_id"]
                let start: Int = $0["range_start"], length: Int = $0["range_length"]
                guard let range = visible[chunkID], range.overlaps(start..<(start + length)) else { return nil }
                return History(id: $0["id"], chunkID: $0["chunk_id"], oldWords: $0["old_words"],
                               newWords: $0["new_words"], rangeStart: start, rangeLength: length)
            }
    }

    /// FIXL1: the transcript line nearest `near` (wall-clock ms) that holds `words` as whole words, with its visible
    /// text, so a recap line's fix can offer the same words in what was said. Lines more than a minute outside
    /// the cited span are not offered: the same words elsewhere are a different moment.
    static func line(_ db: Database, conversation: Int64, holding words: String, near: ClosedRange<Int64>) throws -> (chunkID: Int64, text: String)? {
        guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let window = (near.lowerBound - 60_000)...(near.upperBound + 60_000)
        let distance = { (start: Int64) -> Int64 in near.contains(start) ? 0 : min(abs(start - near.lowerBound), abs(start - near.upperBound)) }
        return try chunks(db, conversation: conversation)
            .filter { window.contains($0.chunkStart) && !ranges(of: words, in: $0.text).isEmpty }
            .min { distance($0.chunkStart) < distance($1.chunkStart) }
            .map { ($0.id, $0.text) }
    }

    static func matchCount(_ db: Database, conversation: Int64, words: String) throws -> Int {
        try chunks(db, conversation: conversation).reduce(0) { $0 + ranges(of: words, in: $1.text).count }
    }

    @discardableResult
    static func apply(_ db: Database, conversation: Int64, chunkID: Int64, oldWords: String,
                      newWords: String, scope: Scope, now: Int64, journal shouldJournal: Bool = true) throws -> Result {
        guard !oldWords.isEmpty, !newWords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClaudeFeedRejection(reason: "A correction needs both the old and new words.")
        }
        let candidates = try chunks(db, conversation: conversation)
        guard candidates.contains(where: { $0.id == chunkID }) else {
            throw ClaudeFeedRejection(reason: "The transcript line no longer exists on this iPhone.")
        }
        let selected = scope == .conversation ? candidates : candidates.filter { $0.id == chunkID }
        var changed = 0
        for chunk in selected {
            let matches = ranges(of: oldWords, in: chunk.text)
            guard !matches.isEmpty else { continue }
            var corrected = chunk.storedText
            let storedMatches = matches.map { chunk.storedRange(for: $0) }
            for range in storedMatches.reversed() { corrected.replaceSubrange(range, with: newWords) }
            let first = storedMatches[0]
            let start = chunk.storedText.utf16.distance(from: chunk.storedText.utf16.startIndex,
                                                        to: first.lowerBound.samePosition(in: chunk.storedText.utf16)!)
            let length = chunk.storedText.utf16.distance(from: first.lowerBound.samePosition(in: chunk.storedText.utf16)!,
                                                         to: first.upperBound.samePosition(in: chunk.storedText.utf16)!)
            let words = try chunk.correctedWords(matches: storedMatches, replacement: newWords,
                                                  correctedText: corrected)
            try db.execute(sql: """
                INSERT INTO transcript_correction
                    (conversation_id,chunk_id,original_text,corrected_text,original_words,corrected_words,
                     original_owner_edited,old_words,new_words,range_start,range_length,scope,created_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [conversation, chunk.id, chunk.storedText, corrected, chunk.storedWords, words,
                                   chunk.ownerEdited, oldWords, newWords,
                                   start, length, scope.rawValue, now])
            try db.execute(sql: "UPDATE transcript_chunk SET text=?,owner_edited=1,words=? WHERE id=?",
                           arguments: [corrected, words, chunk.id])
            changed += matches.count
        }
        guard changed > 0 else { throw ClaudeFeedRejection(reason: "Those words are no longer in the transcript line.") }
        try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation])
        try mergeHint(db, conversation: conversation, oldWords: oldWords, newWords: newWords, count: changed)
        if shouldJournal { try journal(db, conversation: conversation, at: now) }
        try ExtractionJobs.replacePendingFirstRecap(db, conversation: conversation, now: now)
        return Result(count: changed, oldWords: oldWords, newWords: newWords)
    }

    static func undo(_ db: Database, correctionID: Int64,
                     now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM transcript_correction WHERE id=?", arguments: [correctionID]) else { return }
        let chunk: Int64 = row["chunk_id"]
        let conversations = try currentConversations(db, correction: row)
        let expected: String = row["corrected_text"], original: String = row["original_text"]
        guard try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk WHERE id=?", arguments: [chunk]) == expected else {
            throw ClaudeFeedRejection(reason: "This line changed again, so Recap left it as you made it.")
        }
        let originalWords: String? = row["original_words"]
        let originalOwnerEdited: Bool = row["original_owner_edited"]
        try db.execute(sql: "UPDATE transcript_chunk SET text=?,owner_edited=?,words=? WHERE id=?",
                       arguments: [original, originalOwnerEdited, originalWords, chunk])
        try journalUndo(db, row: row, at: now)
        try db.execute(sql: "DELETE FROM transcript_correction WHERE id=?", arguments: [correctionID])
        let oldWords: String = row["old_words"], newWords: String = row["new_words"]
        for conversation in conversations {
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation])
            try mergeHint(db, conversation: conversation, oldWords: newWords, newWords: oldWords, count: 1)
            try ExtractionJobs.replacePendingFirstRecap(db, conversation: conversation, now: now)
        }
    }

    /// Structural operations retain old conversation rows as a lineage. Actions exposed through
    /// that lineage must invalidate the card which currently owns the transcript.
    private static func currentConversation(_ db: Database, from original: Int64) throws -> Int64 {
        var current = original
        var seen: Set<Int64> = [current]
        while let next = try Int64.fetchOne(db, sql: "SELECT merged_into FROM conversation WHERE id=? AND state='merged'",
                                            arguments: [current]),
              seen.insert(next).inserted {
            current = next
        }
        return current
    }

    /// Separate creates a new row without lineage, so resolve the correction through the chunk's
    /// current word-precise membership before falling back to Combine's merged-row lineage.
    private static func currentConversations(_ db: Database, correction: Row) throws -> [Int64] {
        try currentConversations(db, chunkID: correction["chunk_id"], original: correction["original_text"],
                                 corrected: correction["corrected_text"],
                                 oldWords: correction["old_words"], newWords: correction["new_words"],
                                 fallback: correction["conversation_id"])
    }

    private static func currentConversations(_ db: Database, chunkID: Int64, original: String, corrected: String,
                                             oldWords: String, newWords: String,
                                             fallback: Int64) throws -> [Int64] {
        let changedRanges = replacedRanges(original: original, corrected: corrected,
                                           oldWords: oldWords, newWords: newWords)
        let conversations = try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE state<>'merged' ORDER BY id")
        let affected = try conversations.filter { conversation in
            try chunks(db, conversation: conversation).contains { chunk in
                chunk.id == chunkID && changedRanges.contains(where: { chunk.visibleUTF16.overlaps($0) })
            }
        }
        if !affected.isEmpty { return affected }
        return [try currentConversation(db, from: fallback)]
    }

    /// The UTF-16 ranges of `corrected` that hold a replacement. A line-scope correction after a
    /// Separate replaces only the occurrences one side shows, so these come from aligning the two
    /// texts (every other character is copied), never from assuming every occurrence changed. When
    /// more than one alignment fits, every possibly replaced occurrence counts; when none fits, the
    /// whole line does, so an Undo always invalidates each conversation it may have changed.
    static func replacedRanges(original: String, corrected: String, oldWords: String, newWords: String) -> [Range<Int>] {
        let source = Array(original.utf16), target = Array(corrected.utf16)
        let old = Array(oldWords.utf16), new = Array(newWords.utf16)
        let whole = [0..<target.count]
        guard !old.isEmpty else { return whole }
        let starts = ranges(of: oldWords, in: original).map {
            original.utf16.distance(from: original.utf16.startIndex, to: $0.lowerBound.samePosition(in: original.utf16)!)
        }
        let count = starts.count, delta = new.count - old.count
        func same(_ from: Int, _ to: Int, at position: Int) -> Bool {
            position >= 0 && position + (to - from) <= target.count
                && source[from..<to].elementsEqual(target[position..<(position + to - from)])
        }
        // Before occurrence `index` with `replaced` earlier replacements: the copied text since the
        // previous occurrence lines up.
        func gap(_ index: Int, _ replaced: Int) -> Bool {
            let from = index == 0 ? 0 : starts[index - 1] + old.count
            return same(from, starts[index], at: from + replaced * delta)
        }
        func position(_ index: Int, _ replaced: Int) -> Int { starts[index] + replaced * delta }
        func holds(_ words: [UInt16], _ index: Int, _ replaced: Int) -> Bool {
            let at = position(index, replaced)
            return at >= 0 && at + words.count <= target.count && target[at..<(at + words.count)].elementsEqual(words)
        }
        func tail(_ replaced: Int) -> Bool {
            let from = count == 0 ? 0 : starts[count - 1] + old.count
            return source.count + replaced * delta == target.count && same(from, source.count, at: from + replaced * delta)
        }
        var forward = Array(repeating: Array(repeating: false, count: count + 1), count: count + 1)
        forward[0][0] = true
        for index in 0..<count {
            for replaced in 0...index where forward[index][replaced] && gap(index, replaced) {
                if holds(old, index, replaced) { forward[index + 1][replaced] = true }
                if holds(new, index, replaced) { forward[index + 1][replaced + 1] = true }
            }
        }
        var backward = Array(repeating: Array(repeating: false, count: count + 2), count: count + 1)
        for replaced in 0...count { backward[count][replaced] = tail(replaced) }
        for index in stride(from: count - 1, through: 0, by: -1) {
            for replaced in 0...index where gap(index, replaced) {
                backward[index][replaced] = (holds(old, index, replaced) && backward[index + 1][replaced])
                    || (holds(new, index, replaced) && backward[index + 1][replaced + 1])
            }
        }
        guard backward[0][0] else { return whole }
        var changed: [Range<Int>] = []
        for index in 0..<count {
            for replaced in 0...index where forward[index][replaced] && gap(index, replaced)
                && holds(new, index, replaced) && backward[index + 1][replaced + 1] {
                let at = position(index, replaced)
                changed.append(at..<(at + new.count))
            }
        }
        return changed
    }

    static func replay(_ db: Database, payload: [String: Any], now: Int64) throws -> Bool {
        guard let changes = payload["changes"] as? [[String: Any]], !changes.isEmpty else { return false }
        let undo = payload["action"] as? String == "undo"
        var resolved: [(change: [String: Any], row: Row, current: String, original: String, corrected: String)] = []
        for change in changes {
            guard let segmentUID = change["segment_uid"] as? String,
                  let start = (change["start_time"] as? NSNumber)?.doubleValue,
                  let original = change["original_text"] as? String,
                  let corrected = change["corrected_text"] as? String,
                  let row = try replayRow(db, change: change, segmentUID: segmentUID, start: start) else { return false }
            let current: String = row["text"]
            guard current == (undo ? corrected : original) || current == (undo ? original : corrected) else { return false }
            resolved.append((change, row, current, original, corrected))
        }
        for entry in resolved {
            let destination = undo ? entry.original : entry.corrected
            if undo {
                if entry.current != destination {
                    let oldWords = entry.change["old_words"] as? String
                    let newWords = entry.change["new_words"] as? String
                    let conversations = try currentConversations(
                        db, chunkID: entry.row["id"], original: entry.original, corrected: entry.corrected,
                        oldWords: oldWords ?? "", newWords: newWords ?? "",
                        fallback: entry.row["conversation_id"])
                    let originalWords = entry.change["original_words"] as? String
                    let originalOwnerEdited = entry.change["original_owner_edited"] as? Bool ?? true
                    try db.execute(sql: "UPDATE transcript_chunk SET text=?,owner_edited=?,words=? WHERE id=?",
                                   arguments: [destination, originalOwnerEdited, originalWords, entry.row["id"] as Int64])
                    for conversation in conversations {
                        try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?",
                                       arguments: [conversation])
                        if let oldWords, let newWords {
                            try mergeHint(db, conversation: conversation, oldWords: newWords,
                                          newWords: oldWords, count: 1)
                        }
                        try ExtractionJobs.replacePendingFirstRecap(db, conversation: conversation, now: now)
                    }
                }
                try db.execute(sql: """
                    DELETE FROM transcript_correction
                    WHERE chunk_id=? AND original_text=? AND corrected_text=?
                    """, arguments: [entry.row["id"] as Int64, entry.original, entry.corrected])
            } else {
                guard entry.current != destination else { continue }
                guard let oldWords = entry.change["old_words"] as? String,
                      let newWords = entry.change["new_words"] as? String else { return false }
                _ = try apply(db, conversation: entry.row["conversation_id"], chunkID: entry.row["id"], oldWords: oldWords,
                              newWords: newWords, scope: .line, now: now, journal: false)
            }
        }
        return true
    }

    private static func replayRow(_ db: Database, change: [String: Any], segmentUID: String, start: Double) throws -> Row? {
        guard let segment = try CustodyRecordingIdentity.segmentID(db, uid: segmentUID) else { return nil }
        if let conversationStart = (change["conversation_start"] as? NSNumber)?.int64Value {
            // After a Separate inside a chunk the left side's span can still reach past the cut, so
            // the side starting latest at the journaled start is the one the correction was made in.
            return try Row.fetchOne(db, sql: """
                SELECT tc.id,tc.text,c.id AS conversation_id FROM transcript_chunk tc
                JOIN segment s ON s.id=tc.segment_id
                JOIN conversation c ON (s.import_id IS NOT NULL AND c.import_id=s.import_id)
                  OR (s.import_id IS NULL AND c.import_id IS NULL
                      AND c.start_time<=? AND c.end_time>?)
                WHERE c.state<>'merged' AND s.id=? AND tc.start_time=?
                ORDER BY c.start_time DESC, c.id LIMIT 1
                """, arguments: [conversationStart, conversationStart, segment, start])
        }
        return try Row.fetchOne(db, sql: """
                    SELECT tc.id,tc.text,c.id AS conversation_id FROM transcript_chunk tc
                    JOIN segment s ON s.id=tc.segment_id
                    JOIN conversation c ON (c.import_id=s.import_id AND s.import_id IS NOT NULL)
                      OR (c.import_id IS NULL AND s.import_id IS NULL
                          AND CAST(round(tc.start_time*1000) AS INTEGER)>=c.start_time
                          AND CAST(round(tc.start_time*1000) AS INTEGER)<=c.end_time)
                    WHERE c.state<>'merged' AND s.id=? AND tc.start_time=? ORDER BY c.id LIMIT 1
                    """, arguments: [segment, start])
    }

    private struct Chunk {
        let id: Int64
        let text: String
        let storedText: String
        let storedStart: String.Index
        let words: [TimedTranscript.Word]?
        let storedWords: String?
        let chunkStart: Int64
        let ownerEdited: Bool

        var visibleUTF16: Range<Int> {
            let start = storedText.utf16.distance(from: storedText.utf16.startIndex,
                                                  to: storedStart.samePosition(in: storedText.utf16)!)
            return start..<(start + text.utf16.count)
        }

        func storedRange(for visible: Range<String.Index>) -> Range<String.Index> {
            let lower = text.distance(from: text.startIndex, to: visible.lowerBound)
            let upper = text.distance(from: text.startIndex, to: visible.upperBound)
            return storedText.index(storedStart, offsetBy: lower)..<storedText.index(storedStart, offsetBy: upper)
        }

        func correctedWords(matches: [Range<String.Index>], replacement: String,
                            correctedText: String) throws -> String? {
            guard var words,
                  let wordRanges = TranscriptCut.ranges(words: words, text: storedText,
                                                         ownerEdited: false, chunkStart: chunkStart) else { return nil }
            for match in matches.reversed() {
                let indexes = wordRanges.indices.filter {
                    wordRanges[$0].lowerBound < match.upperBound && wordRanges[$0].upperBound > match.lowerBound
                }
                guard !indexes.isEmpty else { return nil }
                if indexes.count == 1,
                   let local = TranscriptCorrections.ranges(of: String(storedText[match]), in: words[indexes[0]].text).first {
                    let index = indexes[0], old = words[index]
                    var value = old.text
                    value.replaceSubrange(local, with: replacement)
                    words[index] = .init(startUnixMilliseconds: old.startUnixMilliseconds,
                                         endUnixMilliseconds: old.endUnixMilliseconds, text: value)
                    continue
                }
                let covered = wordRanges[indexes.first!].lowerBound..<wordRanges[indexes.last!].upperBound
                var adjusted = String(storedText[covered])
                let localLower = adjusted.index(adjusted.startIndex,
                    offsetBy: storedText.distance(from: covered.lowerBound, to: match.lowerBound))
                let localUpper = adjusted.index(adjusted.startIndex,
                    offsetBy: storedText.distance(from: covered.lowerBound, to: match.upperBound))
                adjusted.replaceSubrange(localLower..<localUpper, with: replacement)
                let pieces = adjusted.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                for (offset, index) in indexes.enumerated() {
                    let old = words[index]
                    let value: String
                    if offset < indexes.count - 1 {
                        value = offset < pieces.count ? pieces[offset] : ""
                    } else {
                        value = pieces.dropFirst(offset).joined(separator: " ")
                    }
                    words[index] = .init(startUnixMilliseconds: old.startUnixMilliseconds,
                                         endUnixMilliseconds: old.endUnixMilliseconds, text: value)
                }
            }
            guard TranscriptCut.ranges(words: words, text: correctedText, ownerEdited: true,
                                       chunkStart: chunkStart) != nil else { return nil }
            return try TranscriptWordCodec.encode(words, chunkStart: UInt64(clamping: chunkStart))
        }
    }
    private static func chunks(_ db: Database, conversation: Int64) throws -> [Chunk] {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [conversation]) else { return [] }
        let rows: [Row]
        if let importID: Int64 = row["import_id"] {
            rows = try Row.fetchAll(db, sql: """
                SELECT tc.id,tc.text,tc.words,tc.owner_edited,CAST(round(tc.start_time*1000) AS INTEGER) AS start_ms
                FROM transcript_chunk tc JOIN segment s ON s.id=tc.segment_id
                WHERE s.import_id=? ORDER BY tc.start_time,tc.id
                """, arguments: [importID])
        } else {
            let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            let exclusiveEnd = try ConversationTranscript.pendantEndExclusive(db, start: start, end: end)
            let owned = try TranscriptCut.ownedCuts(db, from: start - TranscriptCut.lookback, to: exclusiveEnd)
            rows = try Row.fetchAll(db, sql: """
                SELECT tc.id,tc.text,tc.words,tc.owner_edited,
                  CAST(round(tc.start_time*1000) AS INTEGER) AS start_ms,
                  CAST(round(tc.end_time*1000) AS INTEGER) AS end_ms
                FROM transcript_chunk tc JOIN segment s ON s.id=tc.segment_id
                WHERE s.import_id IS NULL AND tc.start_time >= (? - 1)/1000.0
                  AND tc.start_time < (? + 1)/1000.0
                  AND CAST(round(tc.start_time*1000) AS INTEGER)<?
                  AND (CAST(round(tc.start_time*1000) AS INTEGER)>=?
                       OR CAST(round(tc.end_time*1000) AS INTEGER)>?)
                ORDER BY tc.start_time,tc.id
                """, arguments: [start - TranscriptCut.lookback, exclusiveEnd, exclusiveEnd, start, start])
            return rows.compactMap { row in
                let text: String = row["text"], chunkStart: Int64 = row["start_ms"], chunkEnd: Int64 = row["end_ms"]
                let words = TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: chunkStart))
                switch TranscriptCut.share(chunkStart: chunkStart, chunkEnd: chunkEnd, words: words, text: text,
                                           ownerEdited: row["owner_edited"], start: start, end: exclusiveEnd,
                                           cuts: owned[row["id"] as Int64] ?? []) {
                case .outside: return nil
                case .whole:
                    return Chunk(id: row["id"], text: text, storedText: text, storedStart: text.startIndex,
                                 words: words, storedWords: row["words"], chunkStart: chunkStart,
                                 ownerEdited: row["owner_edited"])
                case .words(let range):
                    guard let ranges = TranscriptCut.ranges(words: words, text: text, ownerEdited: row["owner_edited"],
                                                            chunkStart: chunkStart) else { return nil }
                    let lower = ranges[range.lowerBound].lowerBound
                    let upper = ranges[range.upperBound - 1].upperBound
                    let piece = String(text[lower..<upper])
                    return Chunk(id: row["id"], text: piece, storedText: text, storedStart: lower,
                                 words: words, storedWords: row["words"], chunkStart: chunkStart,
                                 ownerEdited: row["owner_edited"])
                }
            }
        }
        return rows.map { row in
            let text: String = row["text"], start: Int64 = row["start_ms"]
            let spoken: String
            let spokenStart: String.Index
            if let label = SpeakerLabels.splitLabel(text) {
                spoken = label.rest
                let restStart = text.index(text.endIndex, offsetBy: -label.rest.count)
                spokenStart = restStart
            } else {
                spoken = text
                spokenStart = text.startIndex
            }
            return Chunk(id: row["id"], text: spoken, storedText: text, storedStart: spokenStart,
                         words: TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: start)),
                         storedWords: row["words"], chunkStart: start, ownerEdited: row["owner_edited"])
        }
    }

    private static func journal(_ db: Database, conversation: Int64, at: Int64) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT s.uid,tc.start_time,tc.end_time,x.original_text,x.corrected_text,x.original_words,x.corrected_words,
              x.original_owner_edited,x.old_words,x.new_words,
              c.start_time AS conversation_start,c.end_time AS conversation_end
            FROM transcript_correction x JOIN transcript_chunk tc ON tc.id=x.chunk_id
            JOIN segment s ON s.id=tc.segment_id JOIN conversation c ON c.id=x.conversation_id
            WHERE x.conversation_id=? AND x.created_at=? ORDER BY x.id
            """, arguments: [conversation, at])
        let changes: [[String: Any]] = rows.map { row in
            var change: [String: Any] = ["segment_uid": row["uid"] as String, "start_time": row["start_time"] as Double,
             "end_time": row["end_time"] as Double,
             "original_text": row["original_text"] as String, "corrected_text": row["corrected_text"] as String,
             "old_words": row["old_words"] as String,
             "new_words": row["new_words"] as String, "conversation_start": row["conversation_start"] as Int64,
             "conversation_end": row["conversation_end"] as Int64,
             "original_owner_edited": row["original_owner_edited"] as Bool]
            if let words: String = row["original_words"] { change["original_words"] = words }
            if let words: String = row["corrected_words"] { change["corrected_words"] = words }
            return change
        }
        let payload: [String: Any] = ["action": "apply", "changes": changes]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try db.execute(sql: """
            INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at)
            VALUES(?,'transcript-correction',?,NULL,?,?)
            """, arguments: [UUID().uuidString.lowercased(), at, String(decoding: data, as: UTF8.self), at])
    }

    private static func journalUndo(_ db: Database, row: Row, at: Int64) throws {
        guard let anchor = try Row.fetchOne(db, sql: """
            SELECT s.uid,tc.start_time,tc.end_time,c.start_time AS conversation_start,c.end_time AS conversation_end
            FROM transcript_chunk tc JOIN segment s ON s.id=tc.segment_id JOIN conversation c ON c.id=? WHERE tc.id=?
            """, arguments: [row["conversation_id"] as Int64, row["chunk_id"] as Int64]) else { return }
        var change: [String: Any] = [
            "segment_uid": anchor["uid"] as String, "start_time": anchor["start_time"] as Double,
            "end_time": anchor["end_time"] as Double,
            "original_text": row["original_text"] as String, "corrected_text": row["corrected_text"] as String,
            "old_words": row["old_words"] as String, "new_words": row["new_words"] as String,
            "conversation_start": anchor["conversation_start"] as Int64,
            "conversation_end": anchor["conversation_end"] as Int64,
            "original_owner_edited": row["original_owner_edited"] as Bool
        ]
        if let words: String = row["original_words"] { change["original_words"] = words }
        if let words: String = row["corrected_words"] { change["corrected_words"] = words }
        let data = try JSONSerialization.data(withJSONObject: ["action": "undo", "changes": [change]], options: [.sortedKeys])
        try db.execute(sql: """
            INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at)
            VALUES(?,'transcript-correction',?,NULL,?,?)
            """, arguments: [UUID().uuidString.lowercased(), at, String(decoding: data, as: UTF8.self), at])
    }

    /// Exact-case, whole Unicode letter/number words. Punctuation (including currency signs and commas)
    /// remains part of a multi-character selection, while a name does not match inside another name.
    private static func ranges(of needle: String, in text: String) -> [Range<String.Index>] {
        let escaped = NSRegularExpression.escapedPattern(for: needle)
        guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])") else { return [] }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: full).compactMap { Range($0.range, in: text) }
    }

    private static func mergeHint(_ db: Database, conversation: Int64, oldWords: String, newWords: String, count: Int) throws {
        let raw = try String.fetchOne(db, sql: "SELECT update_hint FROM conversation WHERE id=?", arguments: [conversation])
        var hint = (raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }) ?? [:]
        let previous = hint["owner_correction_count"] as? Int ?? 0
        hint["owner_correction_count"] = previous + count
        hint["owner_correction_from"] = oldWords
        hint["owner_correction_to"] = newWords
        let data = try JSONSerialization.data(withJSONObject: hint, options: [.sortedKeys])
        try db.execute(sql: "UPDATE conversation SET update_hint=? WHERE id=?",
                       arguments: [String(decoding: data, as: UTF8.self), conversation])
    }

    static func clearHint(_ db: Database, conversation: Int64) throws {
        guard let raw = try String.fetchOne(db, sql: "SELECT update_hint FROM conversation WHERE id=?", arguments: [conversation]),
              var hint = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return }
        hint.removeValue(forKey: "owner_correction_count")
        hint.removeValue(forKey: "owner_correction_from")
        hint.removeValue(forKey: "owner_correction_to")
        let replacement: String? = hint.isEmpty ? nil : String(decoding: try JSONSerialization.data(withJSONObject: hint, options: [.sortedKeys]), as: UTF8.self)
        try db.execute(sql: "UPDATE conversation SET update_hint=? WHERE id=?", arguments: [replacement, conversation])
    }
}

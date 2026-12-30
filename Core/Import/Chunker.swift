import Foundation

/// One cue, entry or paragraph as read from a file, before chunking. Offsets are milliseconds from the start of
/// the recording (the "confirmed start"); nil when the source gave no time.
struct ImportTextUnit: Equatable, Sendable {
    var speaker: String?
    var text: String
    var start: Int64?
    var end: Int64?
    /// Units cut from one WebVTT cue (one per voice) share this number; the 20,000 character limit is on the
    /// cue as a whole, after speaker labels are recognised. Nil for every other shape.
    var cue: Int? = nil
}

/// A stored-ready piece of a transcript. Offsets are milliseconds from the start of the recording for timed
/// imports, and estimated positions laid end to end from 0 for untimed ones (`ParsedTranscript.place(at:)` shifts
/// them to wall-clock time).
struct ParsedChunk: Equatable, Sendable {
    var speaker: String?
    var text: String
    var startOffsetMs: Int64
    var endOffsetMs: Int64

    /// The text as it is stored in `transcript_chunk.text`: the label stays in front of the words.
    var storedText: String {
        guard let speaker else { return text }
        return text.isEmpty ? "\(speaker):" : "\(speaker): \(text)"
    }
}

/// Slice IM1. Timing decision, chunking and estimated positions (docs/scope-import.md, Part 2: "Times", "Chunks").
enum Chunker {
    /// Timed cues from one speaker (or none) with a gap under 2 s merge...
    static let mergeGapMs: Int64 = 2_000
    /// ...until the chunk would pass 60 s...
    static let maxChunkMs: Int64 = 60_000
    /// ...or 800 characters.
    static let maxChunkCharacters = 800
    /// Untimed paragraphs stay whole up to 150 words, then are cut at the nearest sentence end after that.
    static let untimedParagraphWords = 150
    /// Estimated length: word count ÷ 2.5 per second (400 ms a word), at least 2 s.
    static let estimatedMsPerWord: Int64 = 400
    static let minEstimatedChunkMs: Int64 = 2_000

    // MARK: Timing decision

    enum TimingDecision: Equatable {
        /// Units with every time filled in and made non-decreasing.
        case timed([ImportTextUnit])
        /// Whole import untimed; the units carry no times.
        case untimed([ImportTextUnit])
    }

    /// An import is timed when at least 90% of the units have a time and times run backwards for no more than 10%.
    /// "Backwards" is a unit whose start is earlier than the latest start seen so far (the running maximum, not the
    /// previous unit): a clock that restarts, or one far-ahead outlier that pins everything after it, therefore
    /// counts every unit it holds back. Otherwise the whole import is untimed. Integer arithmetic only, so the two
    /// lines are exact: 90% and 10% themselves are timed.
    static func decideTiming(_ units: [ImportTextUnit]) -> TimingDecision {
        let total = units.count
        var timed = 0
        var backwards = 0
        var latest: Int64?
        for unit in units {
            guard let start = unit.start else { continue }
            timed += 1
            if let latest, start < latest { backwards += 1 }
            latest = max(latest ?? start, start)
        }
        guard total > 0, timed * 10 >= total * 9, backwards * 10 <= total else {
            return .untimed(units.map { var u = $0; u.start = nil; u.end = nil; return u })
        }
        var filled: [ImportTextUnit] = []
        filled.reserveCapacity(total)
        var runningStart: Int64 = 0
        var runningEnd: Int64 = 0
        for var unit in units {
            if let start = unit.start {
                let s = max(start, runningStart)
                unit.start = s
                unit.end = max(unit.end ?? s, s)
            } else { // an untimed straggler sits where the previous unit ended
                unit.start = runningEnd
                unit.end = runningEnd
            }
            runningStart = unit.start ?? runningStart
            runningEnd = max(runningEnd, unit.end ?? runningEnd)
            filled.append(unit)
        }
        return .timed(filled)
    }

    // MARK: Chunking

    /// Merges timed units into chunks. A speaker change always starts a new chunk. A chunk stays within 60 s and
    /// 800 characters; both limits are inclusive. A single unit longer than either limit stays whole.
    static func chunkTimed(_ units: [ImportTextUnit]) -> [ParsedChunk] {
        var chunks: [ParsedChunk] = []
        var characters = 0
        for unit in units {
            let text = unit.text
            guard !text.isEmpty else { continue }
            let start = unit.start ?? 0
            let end = max(unit.end ?? start, start)
            let unitCharacters = text.unicodeScalars.count
            if var last = chunks.last, last.speaker == unit.speaker,
               start - last.endOffsetMs < mergeGapMs,
               max(end, last.endOffsetMs) - last.startOffsetMs <= maxChunkMs,
               characters + 1 + unitCharacters <= maxChunkCharacters {
                last.text += " " + text
                last.endOffsetMs = max(end, last.endOffsetMs)
                chunks[chunks.count - 1] = last
                characters += 1 + unitCharacters
            } else {
                chunks.append(ParsedChunk(speaker: unit.speaker, text: text, startOffsetMs: start, endOffsetMs: end))
                characters = unitCharacters
            }
        }
        return chunks
    }

    /// Cuts untimed paragraphs and lays estimated positions end to end from 0. Paragraphs of 150 words or fewer
    /// stay whole; a longer one is cut at the first sentence end at or after each 150th word.
    static func chunkUntimed(_ units: [ImportTextUnit]) -> [ParsedChunk] {
        var chunks: [ParsedChunk] = []
        var cursor: Int64 = 0
        for unit in units {
            for piece in cutParagraph(unit.text) {
                let length = estimatedLength(words: wordCount(piece))
                chunks.append(ParsedChunk(speaker: unit.speaker, text: piece, startOffsetMs: cursor, endOffsetMs: cursor + length))
                cursor += length
            }
        }
        return chunks
    }

    static func estimatedLength(words: Int) -> Int64 {
        max(minEstimatedChunkMs, Int64(words) * estimatedMsPerWord)
    }

    /// Splits `text` into pieces of at least `untimedParagraphWords` words (except the last), each ending at a
    /// sentence end. A paragraph of 150 words or fewer, or with no sentence end after word 150, is one piece.
    static func cutParagraph(_ text: String) -> [String] {
        let tokens = text.split(whereSeparator: { $0 == " " })
        guard tokens.count > untimedParagraphWords else { return text.isEmpty ? [] : [text] }
        var pieces: [String] = []
        var current: [Substring] = []
        for (index, token) in tokens.enumerated() {
            current.append(token)
            if current.count >= untimedParagraphWords, endsSentence(token), index < tokens.count - 1 {
                pieces.append(current.joined(separator: " "))
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { pieces.append(current.joined(separator: " ")) }
        return pieces
    }

    static func endsSentence(_ token: Substring) -> Bool {
        var scalars = token.unicodeScalars[...]
        while let last = scalars.last, "\"'”’)]»›".unicodeScalars.contains(last) { scalars = scalars.dropLast() }
        guard let last = scalars.last else { return false }
        return ".!?…。！？".unicodeScalars.contains(last)
    }

    /// Whitespace-separated tokens.
    static func wordCount(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if scalar == " " || scalar == "\n" {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }

    // MARK: Flow 2 amendment for imports

    /// Where to cut a long import into `parts` pieces: "the speaker turn nearest an even division". Returns the
    /// indices of the first chunk of each part after the first, strictly increasing. The division is by
    /// characters. Speaker turns (a chunk whose speaker differs from the one before it) are preferred; when there
    /// are none, any chunk boundary is used. Two equally near candidates: the earlier one. Returns fewer cuts when
    /// the chunks cannot make `parts` pieces.
    static func evenSplitPoints(_ chunks: [ParsedChunk], parts: Int) -> [Int] {
        guard parts > 1, chunks.count > 1 else { return [] }
        var cumulative: [Int] = [0] // characters before chunk i
        cumulative.reserveCapacity(chunks.count + 1)
        for chunk in chunks { cumulative.append(cumulative[cumulative.count - 1] + chunk.text.unicodeScalars.count + 1) }
        let total = cumulative[chunks.count]
        let turns = (1..<chunks.count).filter { chunks[$0].speaker != chunks[$0 - 1].speaker }
        let candidates = turns.isEmpty ? Array(1..<chunks.count) : turns
        var cuts: [Int] = []
        for k in 1..<parts {
            let target = total * k / parts
            let floor = (cuts.last ?? 0) + 1
            guard let best = candidates.filter({ $0 >= floor }).min(by: {
                (abs(cumulative[$0] - target), $0) < (abs(cumulative[$1] - target), $1)
            }) else { break }
            cuts.append(best)
        }
        return cuts
    }
}

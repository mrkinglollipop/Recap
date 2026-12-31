import Foundation
import CryptoKit

/// Pure request preparation. P6 owns reading a consistent database snapshot, saving
/// these bytes/maps with job_input dependencies, and applying all parts atomically.
struct ExtractionInputBuilder {
    struct Previous {
        let startTime: Int64
        let endTime: Int64
        let title: String
        let gist: String
    }
    struct FrozenItem { let id: Int64; let kind: String; let text: String }
    /// What an import conversation's `SOURCE:` line says (IM3, scope-import "Extraction").
    struct ImportSource: Equatable {
        enum Kind { case audio, text }
        var kind: Kind
        /// false when the import's line times are estimated or its clock is invented (R117).
        var timed: Bool
        var timeKnown: Bool
        /// Text only: a line carries the stored owner label `Me`.
        var ownerIsMe: Bool
    }
    struct SpeakerName { let number: Int; let personID: Int64; let name: String; let ownerNamed: Bool }
    struct Context {
        var startTime: Int64
        var endTime: Int64
        var timeZone: TimeZone
        var placeName: String?
        /// nil when no summary exists, including a changed group awaiting extraction (R58).
        var previous: Previous?
        var people: [ExtractionPerson]
        var threads: [ExtractionThread]
        var keep: [FrozenItem]
        var dropped: [FrozenItem]
        var lines: [ProcessingStore.TranscriptLine]
        /// Set for an import conversation; nil (the pendant lane) leaves the bytes and keys as they were.
        var source: ImportSource? = nil
        /// R173: the soft pause before this pendant conversation, for `continues_previous`.
        var pauseBefore: Pause? = nil
        /// MIC1 sleep spans over the conversation, so a pause inside it says how long the mic slept.
        var sleeps: [ConversationRules.Sleep] = []
        /// NC1 candidate: feature summaries and labels only, never example transcripts.
        var ownerLabels: String? = nil
        var classificationFeatures: ConversationLearning.Features? = nil
        /// IMP1: the owner's importance marks chosen for this recap (`ConversationImportance.examples`); empty sends nothing.
        var ownerMarks: [ConversationImportance.Example] = []
        /// TPL-A: the conversation's frozen template outline; nil sends no TEMPLATE line.
        var template: String? = nil
        /// TPLCTX: the owner's note from the template (Auto included); nil sends no CONTEXT line.
        var note: String? = nil
        var calendar: ConversationHints.Invite? = nil
        /// CALU2: the titles of the day's all-day calendar entries; empty sends no ALL-DAY line.
        var allDay: [String] = []
        var speakers: [SpeakerName] = []
    }
    /// The pause since the pendant conversation before this one ended, and that one's last lines.
    struct Pause {
        var gap: Int64
        var slept: Int64
        var placeChanged: Bool?
        var ending: [ProcessingStore.TranscriptLine]
    }
    /// "4m 12s", "45s".
    static func duration(_ milliseconds: Int64) -> String {
        let seconds = max(0, milliseconds) / 1000
        return seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }
    struct Identity {
        var target: String
        var inputRevision: Int64
        var provider: String
        var model: String
        var effort: String
    }
    struct Part {
        let part: Int
        let parts: Int
        let key: String
        let generation: String
        let input: String
        let sourceMap: [String: ExtractionSource]
        /// Exact entity lists sent; use these to validate existing p/t refs.
        let people: [ExtractionPerson]
        let threads: [ExtractionThread]
        let estimatedTokens: Int
    }
    enum BuildError: Error { case contextTooLarge, unsplittableLine, invalidSource }
    /// R109: default heuristic; P6 may inject a model-specific per-line estimator.
    var estimateTokens: (String) -> Int = { ($0.utf8.count + 2) / 3 }
    /// The hosted relay advertises a lower per-request input limit; ordinary builds keep the default.
    var tokenLimit = Self.tokenLimit
    static let tokenLimit = 120_000
    /// Hosted Chat Completions sends the prompt as a system message and the schema in response_format;
    /// their framing tokens are counted separately instead of in the old combined prefix.
    var separatesRequestFraming = false
    /// Message overhead, system prompt and response_format tokens outside the user transcript.
    var framingTokens = 0
    /// ULB1: the note that no line of the transcript has a speaker label, in one place. An import
    /// without voice recognition says it in its SOURCE line; a pendant conversation in which no voice
    /// was recognized says it in `unlabelledLine`. What a bare line means is `RecapNaming.unlabelled`.
    /// `tools/recap-eval/run_eval.py` reads both constants from this file at its `--ref`.
    static let noSpeakerLabels = "The transcript has no speaker labels."
    static let unlabelledLine = "VOICES: \(noSpeakerLabels)"
    /// TIM1: how every recap input writes a time of day, in one place: 12-hour with AM or PM
    /// ("9:45 PM"), never 24-hour ("21:45"), because a model copies the input's clock into what the
    /// owner reads. Used here, by the device input (`LocalExtractionInput`) and by the day and week
    /// input (`RollupInputBuilder`). `tools/recap-eval/run_eval.py` reads the patterns at its `--ref`.
    enum Clock {
        static let date = "EEE yyyy-MM-dd"
        static let minute = "h:mm a"
        static let second = "h:mm:ss a"
        /// en_US_POSIX keeps "AM", "PM" and the weekday in English whatever the phone's language,
        /// so the same conversation is the same input on every phone.
        static func formatter(_ timeZone: TimeZone) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.calendar = Calendar(identifier: .gregorian)
            return formatter
        }
    }
    /// A line's speaker label as sent; a blank label is no label, so the line goes out bare.
    static func label(_ line: ProcessingStore.TranscriptLine) -> String? {
        line.speaker.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
    /// ULB1: true when the transcript has a person's line and none of its person lines has a label.
    /// A partly labelled transcript is false: `RecapNaming.unlabelled` covers its bare lines.
    static func hasNoSpeakerLabels(_ lines: [ProcessingStore.TranscriptLine]) -> Bool {
        let people = lines.filter { $0.nonPersonReason == nil }
        return !people.isEmpty && !people.contains { label($0) != nil }
    }
    /// EX-1: the lines a recap is built from (cloud and on device), each with a span every later step accepts: a cited
    /// line needs `startTime < endTime` (`ExtractionValidator`, `VoiceFill`, `LocalExtractor`). A line with no length
    /// (an import's two cues stamped in the same second, a cue raised to the running start, an untimed straggler, or
    /// times that round to the same millisecond) is kept and given the smallest span, 1 ms; its words and rendered time
    /// are unchanged. nil when a line is truly invalid: no segment, or it ends before it starts.
    static func spanned(_ lines: [ProcessingStore.TranscriptLine]) -> [ProcessingStore.TranscriptLine]? {
        var result: [ProcessingStore.TranscriptLine] = []
        result.reserveCapacity(lines.count)
        for line in lines {
            guard line.segmentID > 0, line.startTime <= line.endTime else { return nil }
            guard line.startTime == line.endTime else { result.append(line); continue }
            guard line.startTime < Int64.max else { return nil }
            var widened = ProcessingStore.TranscriptLine(chunkID: line.chunkID, segmentID: line.segmentID, segmentUID: line.segmentUID,
                                                         startTime: line.startTime, endTime: line.startTime + 1, text: line.text)
            widened.words = line.words; widened.wordRange = line.wordRange; widened.ownerEdited = line.ownerEdited
            widened.speaker = line.speaker; widened.nonPersonReason = line.nonPersonReason
            result.append(widened)
        }
        return result
    }

    /// TOP1: how many topics THREADS offers, and how far back a topic the owner never touched stays on offer.
    static let topicLimit = 120
    static let topicWindowDays: Double = 365

    func build(_ context: Context, identity: Identity) throws -> [Part] {
        let people = Array(context.people.sorted {
            if $0.voiceTagged != $1.voiceTagged { return $0.voiceTagged }
            if $0.lastSeen != $1.lastSeen { return ($0.lastSeen ?? Int64.min) > ($1.lastSeen ?? Int64.min) }
            return $0.id < $1.id
        }.prefix(150))
        // TOP1: the topics a recap may reuse. The owner's own topics (made, renamed or merged) always; others seen in the
        // last year. Broad topics many conversations share come before one-offs, then the most recent, so a lasting
        // subject stays on offer however long since it last came up.
        let threads = Array(context.threads.filter {
            if $0.ownerNamed { return true }
            guard let seen = $0.lastSeen else { return false }
            // Compare in Double milliseconds to avoid Int64 overflow for arbitrary caller timestamps.
            return Double(seen) >= Double(context.startTime) - Self.topicWindowDays * 86_400_000
        }.sorted {
            if $0.ownerNamed != $1.ownerNamed { return $0.ownerNamed }
            if $0.conversations != $1.conversations { return $0.conversations > $1.conversations }
            if $0.lastSeen != $1.lastSeen { return ($0.lastSeen ?? Int64.min) > ($1.lastSeen ?? Int64.min) }
            return $0.id < $1.id
        }.prefix(Self.topicLimit))
        guard let spanned = Self.spanned(context.lines) else { throw BuildError.invalidSource }
        let lines = spanned.sorted {
            if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
            if $0.endTime != $1.endTime { return $0.endTime < $1.endTime }
            if $0.segmentUID != $1.segmentUID { return $0.segmentUID < $1.segmentUID }
            return $0.text < $1.text
        }

        let clock = Clock.formatter(context.timeZone)
        func date(_ ms: Int64, format: String) -> String {
            clock.dateFormat = format
            return clock.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
        }
        // Escape embedded line breaks and quotes so each context entry remains one line.
        func field(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        var header = ["CONVERSATION \(date(context.startTime, format: "\(Clock.date) \(Clock.minute)"))-\(date(context.endTime, format: Clock.minute))"]
        // An import has no place and no PREVIOUS line (C8); it has a SOURCE line instead.
        if let source = context.source {
            // DZ1: a diarized import has voice-recognized speaker names on its lines.
            let voiced = context.lines.contains { Self.label($0) != nil }
            var line = source.kind == .audio
                ? "SOURCE: imported audio, not from the owner's pendant." + (voiced ? " Speaker names come from voice recognition." : " " + Self.noSpeakerLabels)
                : "SOURCE: imported text transcript, not from the owner's pendant. Speaker labels were written by another app or person."
                    + (source.ownerIsMe ? " \"Me\" is the owner." : " No label is known to be the owner.")
            if !source.timed { line += " Line times are not known." }
            if !source.timeKnown { line += " When it was recorded is not known; the date above is when it was added." }
            header.append(line)
        }
        // ULB1: a pendant conversation in which no voice was recognized says so, as an unrecognized
        // import does, so its bare lines are not read as the owner's own words.
        if context.source == nil, Self.hasNoSpeakerLabels(lines) { header.append(Self.unlabelledLine) }
        if context.source == nil, let place = context.placeName, !place.isEmpty { header[0] += " at \(field(place))" }
        if context.source == nil, let event = context.calendar {
            var line = "CALENDAR: \"\(field(event.title))\" \(date(event.start, format: Clock.minute))-\(date(event.end, format: Clock.minute))"
            if let place = event.location, !place.isEmpty { line += " at \"\(field(place))\"" }
            if !event.attendees.isEmpty { line += "; with " + event.attendees.map(field).joined(separator: "; ") }
            header.append(line)
        }
        if context.source == nil, !context.allDay.isEmpty {
            header.append("ALL-DAY: " + context.allDay.map { "\"\(field($0))\"" }.joined(separator: "; "))
        }
        if context.source == nil, let previous = context.previous {
            header.append("PREVIOUS: \(date(previous.startTime, format: Clock.minute))-\(date(previous.endTime, format: Clock.minute)) \"\(field(previous.title))\" | \(field(previous.gist))")
        }
        if context.source == nil, let pause = context.pauseBefore {
            let place = pause.placeChanged.map { $0 ? "changed" : "unchanged" } ?? "unknown"
            header.append("PAUSE BEFORE: \(Self.duration(pause.gap)); mic asleep \(Self.duration(pause.slept)) of it; place \(place)")
            if !pause.ending.isEmpty {
                header.append("BEFORE THE PAUSE:")
                for line in pause.ending {
                    let words = line.nonPersonReason.map { "[non-person \($0.rawValue)] \(field(line.text))" } ?? Self.label(line).map { "\(field($0)): \(field(line.text))" } ?? field(line.text)
                    header.append("[before \(date(line.startTime, format: Clock.second))] \(words)")
                }
            }
        }
        // CTXI1: a linked contact's names follow the stored aliases and the relationship goes in a
        // bracket. Without a link both are empty and the line is byte-for-byte as before.
        header.append("PEOPLE: " + people.map { person in
            let aliases = person.aliases + person.contactAliases
            var entry = "p\(person.id) \(field(person.name))"
            if !aliases.isEmpty { entry += " (\(aliases.map(field).joined(separator: "; ")))" }
            if let relation = person.relation { entry += " [\(field(relation))]" }
            return entry
        }.joined(separator: " | "))
        if !context.speakers.isEmpty {
            header.append("SPEAKERS: " + context.speakers.map {
                "Speaker \($0.number) = \(field($0.name))" + ($0.ownerNamed ? " (owner-named)" : "") + ", p\($0.personID)"
            }.joined(separator: " | "))
        }
        header.append("THREADS: " + threads.map { "t\($0.id) \(field($0.title))" }.joined(separator: " | "))
        for item in context.keep.sorted(by: { $0.id < $1.id }) {
            header.append("KEEP (owner-confirmed; do not re-emit; set same_as if found again): i\(item.id) \(field(item.kind)) \"\(field(item.text))\"")
        }
        for item in context.dropped.sorted(by: { $0.id < $1.id }) {
            header.append("DROPPED (owner rejected; never re-emit): i\(item.id) \(field(item.kind)) \"\(field(item.text))\"")
        }
        if context.source == nil, let labels = context.ownerLabels, let features = context.classificationFeatures {
            header.append("CURRENT CLASSIFICATION FEATURES: " + features.summary)
            header.append(labels)
        }
        if context.source == nil, let marks = ConversationImportance.block(context.ownerMarks, field: field) { header.append(marks) }
        // TPL-A: the TEMPLATE line goes last before the transcript, below the invariant rules.
        // The budget counts the largest possible line, never this one, so the split (and the
        // number of calls) is the same for every outline length.
        var allowance = 0
        if context.template != nil || context.note != nil {
            allowance = estimateTokens("\n" + RecapTemplates.allowanceLine)
        }
        if let template = context.template { header.append(RecapTemplates.promptLine(template)) }
        if let note = context.note { header.append(RecapTemplates.contextLine(note)) }
        header.append("TRANSCRIPT:")
        let prefix = header.joined(separator: "\n")
        let staticPrefix = separatesRequestFraming ? "" : ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n"
        let budgeted = context.template == nil && context.note == nil ? prefix
            : header.filter { !$0.hasPrefix(RecapTemplates.promptLabel) && !$0.hasPrefix(RecapTemplates.contextLabel) }.joined(separator: "\n")
        let baseTokens = estimateTokens(staticPrefix + budgeted) + allowance + framingTokens
        guard baseTokens < tokenLimit else { throw BuildError.contextTooLarge }

        // Cache escaped text, clocks and estimates once. Global c-id widths bound the
        // shorter ids assigned when a later part starts again at c1. Per-line rounded
        // estimates are additive, conservatively including each separating newline.
        // Each rendered line is what follows its ref: " 2:02:10 PM] text", or "] text" when the
        // import's line times are not known, so a timed line's bytes are as they were.
        let untimed = context.source.map { !$0.timed } ?? false
        var renderedLines: [String] = []
        var pauses = [String](repeating: "", count: lines.count)
        var tokenSums = [0]
        var gaps = [Double](repeating: 0, count: lines.count)
        var latestEnd = lines.first?.endTime ?? 0
        for (index, line) in lines.enumerated() {
            // DZ1: "Dana: " before the words when the line's voice is known; the bytes are unchanged otherwise.
            let words = line.nonPersonReason.map { "[non-person \($0.rawValue)] \(field(line.text))" } ?? Self.label(line).map { "\(field($0)): \(field(line.text))" } ?? field(line.text)
            let rendered = untimed ? "] \(words)" : " \(date(line.startTime, format: Clock.second))] \(words)"
            renderedLines.append(rendered)
            // R173: a silence of 2 minutes or more inside the request, for looks_like_two.
            if index > 0, context.source == nil, Int64(line.startTime) - latestEnd >= ConversationRules.softGap {
                let slept = ConversationRules.slept(context.sleeps, from: latestEnd, to: line.startTime)
                pauses[index] = "[pause \(Self.duration(line.startTime - latestEnd))" + (slept > 0 ? "; mic asleep \(Self.duration(slept))" : "") + "]\n"
            }
            let tokens = estimateTokens("\n" + pauses[index] + "[c\(index + 1)\(rendered)")
            guard tokens < tokenLimit - baseTokens else { throw BuildError.unsplittableLine }
            tokenSums.append(tokenSums.last! + tokens)
            if index > 0 { gaps[index] = Double(line.startTime) - Double(latestEnd) }
            latestEnd = max(latestEnd, line.endTime)
        }
        func size(_ range: Range<Int>) -> Int {
            baseTokens + tokenSums[range.upperBound] - tokenSums[range.lowerBound]
        }
        func render(_ range: Range<Int>) -> (String, [String: ExtractionSource]) {
            var entries = [prefix]
            var map: [String: ExtractionSource] = [:]
            for (localIndex, index) in range.enumerated() {
                let ref = "c\(localIndex + 1)"
                entries.append(pauses[index] + "[\(ref)\(renderedLines[index])")
                let line = lines[index]
                map[ref] = .init(segmentID: line.segmentID, startTime: line.startTime, endTime: line.endTime, quote: line.text)
            }
            return (entries.joined(separator: "\n"), map)
        }

        var ranges: [Range<Int>] = []
        if lines.isEmpty { ranges.append(0..<0) }
        // Import amendment (scope-import, Chunks): an import has no gaps to cut at, so an over-limit
        // import is cut at the speaker turn nearest an even division, falling back to R112's split.
        if context.source != nil, !lines.isEmpty, size(0..<lines.count) >= tokenLimit,
           let turnRanges = Self.turnSplit(lines: lines, tokenSums: tokenSums, size: size, limit: tokenLimit) {
            ranges = turnRanges
        }
        var lower = ranges.isEmpty ? 0 : lines.count
        var upper = 0
        var nextCut = 1
        var cuts: [Int] = []
        var head = 0
        // R112: a sliding budget window and a monotonic gap queue. Each endpoint
        // advances once, so even equal gaps take linear work, with later ties winning.
        while lower < lines.count {
            while upper < lines.count && size(lower..<(upper + 1)) < tokenLimit { upper += 1 }
            guard upper > lower else { throw BuildError.unsplittableLine }
            if upper == lines.count {
                ranges.append(lower..<upper)
                break
            }
            while nextCut <= upper {
                while cuts.count > head, gaps[cuts.last!] <= gaps[nextCut] { cuts.removeLast() }
                cuts.append(nextCut)
                nextCut += 1
            }
            while head < cuts.count && cuts[head] <= lower { head += 1 }
            let split = cuts[head]
            ranges.append(lower..<split)
            lower = split
        }
        func hash(_ fields: [String]) -> String {
            SHA256.hash(data: Data(fields.joined(separator: "|").utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let leading = ["k2", "extract", identity.target]
        let trailing = [String(identity.inputRevision), String(ExtractionContract.promptVersion), String(ExtractionContract.schemaVersion),
                        identity.provider, identity.model, identity.effort]
        let generation = hash(leading + trailing)
        return ranges.enumerated().map { offset, range in
            let (input, map) = render(range)
            return Part(part: offset + 1, parts: ranges.count, key: hash(leading + [String(offset + 1)] + trailing),
                        generation: generation, input: input, sourceMap: map, people: people, threads: threads,
                        estimatedTokens: size(range))
        }
    }

    /// The import split. Candidates follow `Chunker.evenSplitPoints`: a turn starts at line i > 0
    /// when its label (`SpeakerLabels.splitLabel`; no label is a label of its own) differs from line
    /// i−1's, and with no turn every line boundary is a candidate. From n = ceil(total / limit)
    /// parts upward, cut k goes at the candidate whose token prefix is nearest k·total/n (ties to
    /// the earlier), strictly after the previous cut; the first n whose parts all fit wins. nil
    /// when none does.
    private static func turnSplit(lines: [ProcessingStore.TranscriptLine], tokenSums: [Int], size: (Range<Int>) -> Int, limit: Int) -> [Range<Int>]? {
        let count = lines.count
        guard count > 1 else { return nil }
        let labels = lines.map { SpeakerLabels.splitLabel($0.text)?.name }
        let turns = (1..<count).filter { labels[$0] != labels[$0 - 1] }
        let candidates = turns.isEmpty ? Array(1..<count) : turns
        // No n can fit when a run between two neighbouring candidates (or an edge) is too big alone.
        let bounds = [0] + candidates + [count]
        guard zip(bounds, bounds.dropFirst()).allSatisfy({ size($0..<$1) < limit }) else { return nil }
        let total = tokenSums[count]
        var n = max(2, (total + limit - 1) / limit)
        while n <= candidates.count + 1 {
            var cuts: [Int] = []
            for k in 1..<n {
                let floor = (cuts.last ?? 0) + 1
                // First candidate at or after the floor, then the nearest to the target among the rest.
                var low = 0, high = candidates.count
                while low < high { let mid = (low + high) / 2; if candidates[mid] < floor { low = mid + 1 } else { high = mid } }
                let first = low
                guard first < candidates.count else { break }
                let target = total * k   // compared against prefix · n, so the division is exact
                high = candidates.count
                while low < high { let mid = (low + high) / 2; if tokenSums[candidates[mid]] * n < target { low = mid + 1 } else { high = mid } }
                var best = min(low, candidates.count - 1)
                if low > first {
                    let before = low - 1
                    if low == candidates.count || abs(tokenSums[candidates[before]] * n - target) <= abs(tokenSums[candidates[low]] * n - target) { best = before }
                }
                cuts.append(candidates[best])
            }
            if cuts.count == n - 1 {
                let edges = [0] + cuts + [count]
                let ranges = zip(edges, edges.dropFirst()).map { $0..<$1 }
                if ranges.allSatisfy({ size($0) < limit }) { return ranges }
            }
            n += 1
        }
        return nil
    }
}

import Foundation

// Slice IM1: text transcript parsers. Pure functions from bytes (or pasted text) to `ParsedTranscript`.
// No database, no UI, no file or network access, no clock. Spec: docs/scope-import.md, Part 2.

// MARK: - Public types

/// The values of `outside_import.format` that a text import can have (`docx` belongs to IM10).
enum ImportTextFormat: String, CaseIterable, Sendable {
    case paste, text, markdown, webvtt, subrip
    case timedText = "timed-text"
}

/// The values of `outside_import.timing`.
enum ImportTextTiming: String, Sendable {
    case given, estimated
}

enum ImportTextLimits {
    /// 5 MB a file, decimal, counted on the bytes before any decoding.
    static let fileBytes = 5_000_000
    static let pastedCharacters = 1_000_000
    /// After parsing, labels excluded.
    static let words = 200_000
    /// Characters in any one cue, entry or paragraph (before chunking).
    static let cueCharacters = 20_000
}

/// A refusal. Each over-limit case carries the number it was refused at; nothing is ever truncated.
enum ImportTextError: Error, Equatable, Sendable {
    case notReadableText
    case nothingToImport
    case fileTooLarge(bytes: Int, limit: Int)
    case pasteTooLong(characters: Int, limit: Int)
    case tooManyWords(words: Int, limit: Int)
    case cueTooLong(characters: Int, limit: Int)

    /// The line the owner reads (docs/scope-import.md, "Failure").
    var message: String {
        switch self {
        case .notReadableText: return "This file isn't text Recap can read."
        case .nothingToImport: return "Nothing to import."
        case let .fileTooLarge(bytes, limit):
            return "This file is \(Self.grouped(bytes)) bytes. Recap reads text files up to \(Self.grouped(limit)) bytes."
        case let .pasteTooLong(characters, limit):
            return "This text is \(Self.grouped(characters)) characters. Recap reads up to \(Self.grouped(limit)) pasted characters."
        case let .tooManyWords(words, limit):
            return "This text has \(Self.grouped(words)) words. Recap reads up to \(Self.grouped(limit)) words."
        case let .cueTooLong(characters, limit):
            return "One passage is \(Self.grouped(characters)) characters long. Recap reads passages up to \(Self.grouped(limit)) characters."
        }
    }

    private static func grouped(_ n: Int) -> String {
        let digits = Array(String(n))
        var out = ""
        for (offset, digit) in digits.enumerated() {
            if offset > 0, (digits.count - offset) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return out
    }
}

/// A date read from Markdown front matter. A date with no time prefills the day and leaves the time to the owner.
enum FrontMatterDate: Equatable, Sendable {
    /// A moment, in milliseconds since 1970. `hadOffset` is false when it was read in the supplied time zone.
    case instant(ms: Int64, hadOffset: Bool)
    case day(year: Int, month: Int, day: Int)
}

/// A chunk placed in wall-clock time.
struct PlacedChunk: Equatable, Sendable {
    var speaker: String?
    var text: String
    var startMs: Int64
    var endMs: Int64
    var storedText: String {
        guard let speaker else { return text }
        return text.isEmpty ? "\(speaker):" : "\(speaker): \(text)"
    }
}

struct ParsedTranscript: Equatable, Sendable {
    var format: ImportTextFormat
    var timing: ImportTextTiming
    var chunks: [ParsedChunk]
    /// Distinct speaker labels in order of first appearance. Empty when the file names no speakers.
    var speakers: [String]
    var frontMatterDate: FrontMatterDate?
    var wordCount: Int
    /// A shape that should carry times (WebVTT, SubRip, timed text) ended up untimed: the screen says "No times found".
    var noTimesFound: Bool
    var parserVersion: Int

    /// Length of the transcript in ms: the last end for timed text, the estimated total for untimed text.
    var spanMs: Int64 { chunks.map(\.endOffsetMs).max() ?? 0 }
    /// `outside_import.duration_ms`: nil for estimated text.
    var durationMs: Int64? { timing == .given ? spanMs : nil }

    /// Places the chunks in wall-clock time. For timed text `confirmedMs` is the start. For untimed text it is
    /// the moment the text ended: the last chunk ends exactly there and the others are laid back from it.
    func place(at confirmedMs: Int64) -> [PlacedChunk] {
        let base = timing == .given ? confirmedMs : confirmedMs - spanMs
        return chunks.map {
            PlacedChunk(speaker: $0.speaker, text: $0.text, startMs: base + $0.startOffsetMs, endMs: base + $0.endOffsetMs)
        }
    }

    /// "Which one is you?": the chosen label becomes "Me" in the stored text.
    func renamingSpeaker(_ label: String, to replacement: String = "Me") -> ParsedTranscript {
        var copy = self
        for index in copy.chunks.indices where copy.chunks[index].speaker == label { copy.chunks[index].speaker = replacement }
        copy.speakers = SpeakerLabels.distinct(in: copy.chunks)
        return copy
    }

    /// A sender called "Me" is only the owner if selected. Clear that label before using
    /// it for the selected speaker. Recap readers also recognize "Me:" in unlabelled chunks.
    func attributingOwner(_ selected: String?) -> ParsedTranscript {
        var copy = self
        let prefixes = chunks.map { $0.speaker == nil ? SpeakerLabels.splitLabel($0.text) : nil }
        let other = SpeakerLabels.unusedOtherSpeaker(among: speakers + prefixes.compactMap { $0?.name })
        for index in copy.chunks.indices {
            let prefix = prefixes[index]
            guard let label = copy.chunks[index].speaker ?? prefix?.name, SpeakerLabels.isOwnerAlias(label) else { continue }
            if let prefix { copy.chunks[index].text = prefix.rest }
            copy.chunks[index].speaker = label == selected ? label : other
        }
        if let selected { return copy.renamingSpeaker(selected) }
        copy.speakers = SpeakerLabels.distinct(in: copy.chunks)
        return copy
    }
}

// MARK: - Entry points

enum TranscriptParser {
    /// Bumped whenever a rule changes what the same bytes parse to; stored as `outside_import.parser_version`.
    static let parserVersion = 1

    enum Source: Equatable, Sendable {
        case file(fileExtension: String?)
        case paste
    }

    /// A file's bytes. The 5 MB limit is checked first, before any decoding.
    static func parse(fileData: Data, fileExtension: String? = nil, timeZone: TimeZone = .current) throws -> ParsedTranscript {
        guard fileData.count <= ImportTextLimits.fileBytes else {
            throw ImportTextError.fileTooLarge(bytes: fileData.count, limit: ImportTextLimits.fileBytes)
        }
        let text = try TextDecoding.decode(fileData)
        return try parse(decoded: text, source: .file(fileExtension: fileExtension), timeZone: timeZone)
    }

    /// Pasted text. The 1,000,000-character limit is checked first.
    static func parse(pastedText: String, timeZone: TimeZone = .current) throws -> ParsedTranscript {
        let characters = pastedText.unicodeScalars.count
        guard characters <= ImportTextLimits.pastedCharacters else {
            throw ImportTextError.pasteTooLong(characters: characters, limit: ImportTextLimits.pastedCharacters)
        }
        return try parse(decoded: pastedText, source: .paste, timeZone: timeZone)
    }

    /// Text that is already decoded: hygiene, shape recognition, units, speakers, timing, chunks, limits.
    static func parse(decoded: String, source: Source, timeZone: TimeZone = .current) throws -> ParsedTranscript {
        let cleaned = TextDecoding.clean(decoded)
        var lines = cleaned.isEmpty ? [] : cleaned.components(separatedBy: "\n")

        var frontDate: FrontMatterDate?
        var hasFrontMatter = false
        if let front = FrontMatter.extract(lines: lines, timeZone: timeZone) {
            hasFrontMatter = true
            frontDate = front.date
            lines = front.body
        }
        while lines.first == "" { lines.removeFirst() }
        guard !lines.isEmpty else { throw ImportTextError.nothingToImport }

        let isMarkdownExtension: Bool = {
            guard case let .file(ext) = source, let ext else { return false }
            return ["md", "markdown", "mdown"].contains(ext.lowercased())
        }()

        // First matching shape wins (docs/scope-import.md, Part 2).
        let format: ImportTextFormat
        var units: [ImportTextUnit]
        var labelsApplied = false
        if let cues = WebVTTShape.parse(lines) {
            format = .webvtt; units = cues
        } else if let cues = SubRipShape.parse(lines) {
            format = .subrip; units = cues
        } else if let entries = TimedTextShape.parse(lines) {
            format = .timedText; units = entries
        } else if hasFrontMatter || isMarkdownExtension {
            format = .markdown
            units = ParagraphShape.units(lines: lines, markdown: true)
            labelsApplied = true
        } else {
            format = source == .paste ? .paste : .text
            units = ParagraphShape.units(lines: lines, markdown: false)
            labelsApplied = true
        }
        if !labelsApplied { units = SpeakerLabels.applyPrefixRule(to: units).units }

        for index in units.indices { units[index].text = normalizeSpaces(units[index].text) }
        // The limit is on the whole cue, labels excluded: speaker labels have been recognised by now, and the units a
        // WebVTT cue was cut into (one per voice) are added back together.
        var cueTotals: [Int: Int] = [:]
        for unit in units { if let cue = unit.cue { cueTotals[cue, default: 0] += unit.text.unicodeScalars.count } }
        for unit in units {
            let characters = unit.cue.flatMap { cueTotals[$0] } ?? unit.text.unicodeScalars.count
            if characters > ImportTextLimits.cueCharacters {
                throw ImportTextError.cueTooLong(characters: characters, limit: ImportTextLimits.cueCharacters)
            }
        }
        units.removeAll { $0.text.isEmpty }
        guard !units.isEmpty else { throw ImportTextError.nothingToImport }
        let words = units.reduce(0) { $0 + Chunker.wordCount($1.text) }
        guard words <= ImportTextLimits.words else {
            throw ImportTextError.tooManyWords(words: words, limit: ImportTextLimits.words)
        }

        let timing: ImportTextTiming
        let chunks: [ParsedChunk]
        switch Chunker.decideTiming(units) {
        case let .timed(timedUnits):
            timing = .given
            chunks = Chunker.chunkTimed(timedUnits)
        case let .untimed(untimedUnits):
            timing = .estimated
            chunks = Chunker.chunkUntimed(untimedUnits)
        }
        let expectsTimes = format == .webvtt || format == .subrip || format == .timedText
        return ParsedTranscript(format: format, timing: timing, chunks: chunks, speakers: SpeakerLabels.distinct(in: chunks),
                                frontMatterDate: frontDate, wordCount: words,
                                noTimesFound: expectsTimes && timing == .estimated, parserVersion: parserVersion)
    }

    static func normalizeSpaces(_ s: String) -> String {
        s.split(whereSeparator: { $0 == " " || $0 == "\n" }).joined(separator: " ")
    }
}

// MARK: - Scanning helpers

enum TextScan {
    static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    static func trim(_ s: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var slice = s
        while let f = slice.first, f == 0x20 { slice = slice.dropFirst() }
        while let l = slice.last, l == 0x20 { slice = slice.dropLast() }
        return slice
    }

    static func allDigits(_ s: ArraySlice<UInt8>, count: ClosedRange<Int>) -> Int64? {
        guard count.contains(s.count) else { return nil }
        var value: Int64 = 0
        for b in s {
            guard isDigit(b) else { return nil }
            value = value * 10 + Int64(b - 0x30)
        }
        return value
    }

    /// `[H+:]M:SS` or `[H+:]MM:SS`, with an optional `.mmm` or `,mmm` when `allowFraction`. Milliseconds, or nil.
    /// Seconds are exactly two digits and at most 59; with an hours part, minutes are at most 59. Digit counts are
    /// bounded, so the arithmetic cannot overflow.
    static func parseClock(_ b: ArraySlice<UInt8>, allowFraction: Bool) -> Int64? {
        var parts: [ArraySlice<UInt8>] = []
        var start = b.startIndex
        for index in b.indices where b[index] == 0x3A {
            parts.append(b[start..<index]); start = index + 1
            if parts.count > 2 { return nil }
        }
        parts.append(b[start..<b.endIndex])
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var secondsPart = parts.removeLast()
        var fraction: Int64 = 0
        if let dot = secondsPart.firstIndex(where: { $0 == 0x2E || $0 == 0x2C }) {
            guard allowFraction else { return nil }
            let digits = secondsPart[(dot + 1)...]
            guard (1...9).contains(digits.count), allDigits(digits, count: 1...9) != nil else { return nil }
            var padded = Array(digits.prefix(3))
            while padded.count < 3 { padded.append(0x30) }
            fraction = allDigits(padded[...], count: 3...3) ?? 0
            secondsPart = secondsPart[secondsPart.startIndex..<dot]
        }
        guard let seconds = allDigits(secondsPart, count: 2...2), seconds <= 59 else { return nil }
        let minutesPart = parts.removeLast()
        var hours: Int64 = 0
        let minutes: Int64
        if let hoursPart = parts.first {
            guard let h = allDigits(hoursPart, count: 1...9), let m = allDigits(minutesPart, count: 1...2), m <= 59 else { return nil }
            hours = h; minutes = m
        } else {
            guard let m = allDigits(minutesPart, count: 1...4) else { return nil }
            minutes = m
        }
        return ((hours * 60 + minutes) * 60 + seconds) * 1000 + fraction
    }

    /// `start --> end [settings]`. Both stamps use the clock grammar above with fractions.
    static func parseCueTiming(_ line: String) -> (start: Int64, end: Int64)? {
        let b = Array(line.utf8)
        guard let arrow = arrowIndex(b) else { return nil }
        let left = trim(b[0..<arrow])
        let right = trim(b[(arrow + 3)...])
        let endToken = right.prefix(while: { $0 != 0x20 })
        guard let start = parseClock(left, allowFraction: true), let end = parseClock(endToken, allowFraction: true) else { return nil }
        return (start, max(end, start))
    }

    static func containsArrow(_ line: String) -> Bool { arrowIndex(Array(line.utf8)) != nil }

    static func arrowIndex(_ b: [UInt8]) -> Int? {
        guard b.count >= 3 else { return nil }
        for i in 0...(b.count - 3) where b[i] == 0x2D && b[i + 1] == 0x2D && b[i + 2] == 0x3E { return i }
        return nil
    }

    static func isAllDigits(_ line: String) -> Bool {
        !line.isEmpty && line.utf8.allSatisfy(isDigit)
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&lrm;", with: "")
            .replacingOccurrences(of: "&rlm;", with: "").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Removes `{\...}` override blocks and `<tag>` spans whose first character is a letter or "/" (or, for
    /// WebVTT timestamps, a digit when `allowDigit`). A bare "<" in prose, as in "a < b", is left alone.
    static func stripTags(_ s: String, allowDigit: Bool = false) -> String {
        guard s.contains("<") || s.contains("{") else { return s }
        let scalars = Array(s.unicodeScalars)
        var braces = ScalarFinder(scalars, target: "}")
        var angles = ScalarFinder(scalars, target: ">")
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == "{", i + 1 < scalars.count, scalars[i + 1] == "\\", let close = braces.next(from: i + 2, limit: 200) {
                i = close + 1; continue
            }
            if c == "<", i + 1 < scalars.count {
                let n = scalars[i + 1]
                let tagStart = n == "/" || CharacterSet.letters.contains(n) || (allowDigit && n.properties.numericType != nil)
                if tagStart, let close = angles.next(from: i + 2, limit: 400) { i = close + 1; continue }
            }
            out.append(c); i += 1
        }
        return String(out)
    }
}

/// Finds the next occurrence of one scalar within a bounded distance, remembering where the next occurrence is so a
/// run of misses costs one scan in total instead of one scan per miss. Callers move forward through the text, so the
/// whole pass over a line is linear however hostile the line is (`[](` or `<a` repeated millions of times).
struct ScalarFinder {
    private let scalars: [Unicode.Scalar]
    private let target: Unicode.Scalar
    private var scanStart = 0
    /// Index of the first `target` at or after `scanStart` (`scalars.count` when there is none); -1 before any scan.
    private var found = -1

    init(_ scalars: [Unicode.Scalar], target: Unicode.Scalar) {
        self.scalars = scalars
        self.target = target
    }

    /// Index of `target` in `scalars[from...]` when it lies within `limit` scalars of `from`; nil otherwise.
    mutating func next(from: Int, limit: Int) -> Int? {
        guard from >= 0, from < scalars.count else { return nil }
        if found < 0 || from < scanStart || from > found {
            var i = from
            while i < scalars.count, scalars[i] != target { i += 1 }
            scanStart = from
            found = i
        }
        return found < scalars.count && found - from < limit ? found : nil
    }
}

// MARK: - WebVTT

private enum WebVTTShape {
    static func parse(_ lines: [String]) -> [ImportTextUnit]? {
        guard let first = lines.first, first == "WEBVTT" || first.hasPrefix("WEBVTT ") else { return nil }
        var blocks = split(lines)
        // The header block runs from "WEBVTT" to the first blank line. A timing line inside it starts a cue.
        if var header = blocks.first, let arrow = header.indices.dropFirst().first(where: { TextScan.containsArrow(header[$0]) }) {
            let cue = Array(header[arrow...])
            header = Array(header[..<arrow])
            blocks[0] = header
            blocks.insert(cue, at: 1)
        }
        var units: [ImportTextUnit] = []
        for (cueNumber, block) in blocks.enumerated().dropFirst() {
            guard let head = block.first else { continue }
            if isKeyword(head, "NOTE") || isKeyword(head, "STYLE") || isKeyword(head, "REGION") { continue }
            let arrow = block.firstIndex(where: TextScan.containsArrow)
            let payloadLines = arrow.map { Array(block[($0 + 1)...]) } ?? block
            let timing = arrow.flatMap { TextScan.parseCueTiming(block[$0]) }
            let payload = payloadLines.joined(separator: " ")
            // Pieces of one cue (one per voice) share `cue`; the limit is applied to the whole cue in `parse(decoded:)`.
            for piece in pieces(payload) {
                units.append(ImportTextUnit(speaker: piece.speaker, text: piece.text, start: timing?.start, end: timing?.end, cue: cueNumber))
            }
        }
        return units
    }

    private static func split(_ lines: [String]) -> [[String]] {
        var blocks: [[String]] = []
        var current: [String] = []
        for line in lines {
            if line.isEmpty { if !current.isEmpty { blocks.append(current); current = [] } } else { current.append(line) }
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks
    }

    private static func isKeyword(_ line: String, _ word: String) -> Bool { line == word || line.hasPrefix(word + " ") }

    /// The first scalar after "<" for every tag this reader consumes: "v", "/v" and any other tag name, closing
    /// tag or timestamp tag.
    private static func opensTag(_ n: Unicode.Scalar) -> Bool {
        n == "/" || CharacterSet.letters.contains(n) || n.properties.numericType != nil
    }

    /// Cue text to (speaker, text) pieces. `<v Name>` opens a speaker, `</v>` closes it, every other tag is dropped.
    static func pieces(_ payload: String) -> [(speaker: String?, text: String)] {
        let scalars = Array(payload.unicodeScalars)
        var out: [(speaker: String?, text: String)] = []
        var speaker: String?
        var buffer = String.UnicodeScalarView()
        func flush() {
            let text = TranscriptParser.normalizeSpaces(TextScan.decodeEntities(String(buffer)))
            if !text.isEmpty { out.append((speaker, text)) }
            buffer = String.UnicodeScalarView()
        }
        var angles = ScalarFinder(scalars, target: ">")
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            // `inner` is built only for a tag that is going to be consumed, so a run of "<" costs nothing extra.
            if c == "<", i + 1 < scalars.count, Self.opensTag(scalars[i + 1]), let close = angles.next(from: i + 1, limit: 400) {
                let inner = String(String.UnicodeScalarView(scalars[(i + 1)..<close]))
                if inner == "v" || inner.hasPrefix("v ") || inner.hasPrefix("v.") {
                    flush()
                    let name = inner.drop(while: { $0 != " " })
                    let decoded = TranscriptParser.normalizeSpaces(TextScan.decodeEntities(String(name)))
                    speaker = decoded.isEmpty ? nil : decoded
                    i = close + 1; continue
                }
                if inner == "/v" { flush(); speaker = nil; i = close + 1; continue }
                if let n = inner.unicodeScalars.first, n == "/" || CharacterSet.letters.contains(n) || n.properties.numericType != nil {
                    i = close + 1; continue
                }
            }
            buffer.append(c); i += 1
        }
        flush()
        return out
    }
}

// MARK: - SubRip

/// SubRip cue grammar (IM1 fix3). Lines are already trimmed by hygiene.
///
///     field       = 1*9 (DIGIT / ALPHA)          ; a letter is a damaged digit ("OO", "xx")
///     stamp       = field ":" field [":" field] [("," / ".") field]
///     timing      = stamp *SP "-->" *SP stamp [SP settings]   ; at least one DIGIT in the two stamps
///     clean       = a timing whose fields are all DIGIT
///     number      = 1*DIGIT
///     opens(i)    = i is the first line, or line i-1 is blank
///     boundary(i) = timing(i) and ( clean(i) or opens(i) or (number(i-1) and opens(i-1)) )
///     file        = boundary(0) or (number(0) and boundary(1))
///
/// A boundary starts a cue whether or not its times are valid; validity is decided separately by
/// `TextScan.parseCueTiming` (the clock grammar with its ranges). A cue whose times are invalid becomes an untimed
/// unit, so it counts in the 90% rule and never joins the cue above. Prose that merely holds "-->" is not a timing
/// line, because the text around the arrow is not a stamp ("2026 roadmap --> Q4 delivery").
enum SubRipShape {
    enum TimingShape: Equatable { case clean, damaged }

    static func parse(_ lines: [String]) -> [ImportTextUnit]? {
        guard let first = lines.first else { return nil }
        guard isBoundary(lines, at: 0) || (TextScan.isAllDigits(first) && lines.count > 1 && isBoundary(lines, at: 1)) else {
            return nil
        }
        struct Cue { var timing: (start: Int64, end: Int64)?; var lines: [String] }
        var cues: [Cue] = []
        var current: Cue?
        func finish() { if let c = current { cues.append(c) }; current = nil }
        for (index, line) in lines.enumerated() {
            if isBoundary(lines, at: index) {
                // A number line directly above the timing line is the new cue's index only when it opens a block
                // (`number(i-1) and opens(i-1)` in the grammar). Digits inside a tightly packed cue ("The PIN is" /
                // "1234") are that cue's words and stay. `current`'s last line is always `lines[index - 1]`.
                if index > 1, TextScan.isAllDigits(lines[index - 1]), lines[index - 2].isEmpty,
                   var c = current, c.lines.last == lines[index - 1] {
                    c.lines.removeLast(); current = c
                }
                finish()
                current = Cue(timing: TextScan.parseCueTiming(line), lines: [])
            } else if current != nil {
                current?.lines.append(line)
            }
        }
        finish()
        return cues.map { cue in
            let joined = cue.lines.filter { !$0.isEmpty }.joined(separator: " ")
            let text = TextScan.decodeEntities(TextScan.stripTags(joined))
            return ImportTextUnit(speaker: nil, text: text, start: cue.timing?.start, end: cue.timing?.end)
        }
    }

    /// `boundary(i)` in the grammar above.
    static func isBoundary(_ lines: [String], at index: Int) -> Bool {
        guard let shape = timingShape(lines[index]) else { return false }
        func opens(_ i: Int) -> Bool { i == 0 || lines[i - 1].isEmpty }
        if shape == .clean || opens(index) { return true }
        return index > 0 && TextScan.isAllDigits(lines[index - 1]) && opens(index - 1)
    }

    /// `timing` in the grammar above: `.clean` when every field is digits, `.damaged` when some field holds a
    /// letter, nil when the line is not a timing line at all.
    static func timingShape(_ line: String) -> TimingShape? {
        let b = Array(line.utf8)
        guard let arrow = TextScan.arrowIndex(b) else { return nil }
        let left = TextScan.trim(b[0..<arrow])
        let endToken = TextScan.trim(b[(arrow + 3)...]).prefix(while: { $0 != 0x20 })
        guard let l = stamp(left), let r = stamp(endToken), l.hasDigit || r.hasDigit else { return nil }
        return l.clean && r.clean ? .clean : .damaged
    }

    /// `stamp` in the grammar above.
    private static func stamp(_ s: ArraySlice<UInt8>) -> (clean: Bool, hasDigit: Bool)? {
        var clean = true, hasDigit = false
        func field(_ f: ArraySlice<UInt8>) -> Bool {
            guard (1...9).contains(f.count) else { return false }
            for c in f {
                if TextScan.isDigit(c) {
                    hasDigit = true
                } else if (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) {
                    clean = false
                } else {
                    return false
                }
            }
            return true
        }
        var main = s
        if let sep = s.firstIndex(where: { $0 == 0x2C || $0 == 0x2E }) {
            guard field(s[(sep + 1)...]) else { return nil }
            main = s[s.startIndex..<sep]
        }
        let parts = main.split(separator: 0x3A, omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        for part in parts where !field(part) { return nil }
        return (clean, hasDigit)
    }
}

// MARK: - Timed text (name-plus-time headers, or "[M:SS] text")

private enum TimedTextShape {
    static let minStarters = 3

    struct Starter { var name: String?; var ms: Int64; var rest: String }

    static func starter(_ line: String) -> Starter? { bracket(line) ?? header(line) }

    /// `[M:SS] text` or `[H:MM:SS] text`.
    static func bracket(_ line: String) -> Starter? {
        let b = Array(line.utf8)
        guard b.first == 0x5B, let close = b.firstIndex(of: 0x5D),
              let ms = TextScan.parseClock(b[1..<close], allowFraction: false) else { return nil }
        let rest = String(decoding: TextScan.trim(b[(close + 1)...]), as: UTF8.self)
        return Starter(name: nil, ms: ms, rest: rest)
    }

    /// `Name  M:SS`, `Name (M:SS)` or `Name [M:SS]`: a label of 1 to 5 words and 40 characters or fewer, then a time.
    static func header(_ line: String) -> Starter? {
        let b = TextScan.trim(Array(line.utf8)[...])
        guard let space = b.lastIndex(of: 0x20) else { return nil }
        var token = b[(space + 1)...]
        if let f = token.first, let l = token.last, (f == 0x28 && l == 0x29) || (f == 0x5B && l == 0x5D), token.count >= 2 {
            token = token.dropFirst().dropLast()
        }
        guard let ms = TextScan.parseClock(token, allowFraction: false) else { return nil }
        var name = TextScan.trim(b[b.startIndex..<space])
        while let l = name.last, l == 0x2D || l == 0x7C { name = TextScan.trim(name.dropLast()) } // "Name - 0:05", "Name | 0:05"
        let nameText = String(decoding: name, as: UTF8.self)
        guard !nameText.contains(":"), let valid = SpeakerLabels.validName(nameText) else { return nil }
        return Starter(name: valid, ms: ms, rest: "")
    }

    static func parse(_ lines: [String]) -> [ImportTextUnit]? {
        struct Piece { var starter: Starter?; var lines: [String]; var raw: String? }
        var pieces: [Piece] = []
        var current: Piece?
        for line in lines {
            if line.isEmpty {
                if let c = current { pieces.append(c); current = nil }
            } else if let s = starter(line) {
                if let c = current { pieces.append(c) }
                current = Piece(starter: s, lines: s.rest.isEmpty ? [] : [s.rest], raw: line)
            } else if current == nil {
                current = Piece(starter: nil, lines: [line], raw: nil)
            } else {
                current?.lines.append(line)
            }
        }
        if let c = current { pieces.append(c) }
        // Only a header with words under it counts toward the shape. "We meet at 2:05" on a line of its own looks
        // like a header but has no body, so it is prose and is kept as an untimed unit, never discarded.
        let starters = pieces.filter { $0.starter != nil && !$0.lines.isEmpty }.count
        guard starters >= minStarters, starters * 10 >= pieces.count * 8 else { return nil }

        var units: [ImportTextUnit] = []
        for piece in pieces {
            if piece.starter != nil, piece.lines.isEmpty, let raw = piece.raw {
                units.append(ImportTextUnit(speaker: nil, text: raw, start: nil, end: nil))
                continue
            }
            let text = piece.lines.joined(separator: " ")
            guard !TranscriptParser.normalizeSpaces(text).isEmpty else { continue }
            units.append(ImportTextUnit(speaker: piece.starter?.name, text: text, start: piece.starter?.ms, end: nil))
        }
        // An entry lasts until the next timed entry starts; the last one lasts its estimated length.
        var nextStart: Int64?
        for index in units.indices.reversed() {
            guard let start = units[index].start else { continue }
            if let next = nextStart, next >= start {
                units[index].end = next
            } else {
                units[index].end = start + Chunker.estimatedLength(words: Chunker.wordCount(TranscriptParser.normalizeSpaces(units[index].text)))
            }
            nextStart = start
        }
        return units
    }
}

// MARK: - Plain and Markdown paragraphs

private enum ParagraphShape {
    /// Paragraphs are runs of lines between blank lines, joined with a space. Units are split further at lines
    /// that start with a `Name: ` label when the prefix rule accepts the split; otherwise each paragraph is one unit.
    static func units(lines: [String], markdown: Bool) -> [ImportTextUnit] {
        var blocks: [[String]] = []
        var current: [String] = []
        func flush() { if !current.isEmpty { blocks.append(current); current = [] } }
        for raw in lines {
            if raw.isEmpty { flush(); continue }
            if markdown {
                if MarkdownText.isRule(raw) { flush(); continue }
                let isHeading = MarkdownText.isHeading(raw)
                let line = MarkdownText.cleanLine(raw)
                if line.isEmpty { flush(); continue }
                if isHeading { flush(); blocks.append([line]); continue }
                current.append(line)
            } else {
                current.append(raw)
            }
        }
        flush()

        var split: [ImportTextUnit] = []
        var whole: [ImportTextUnit] = []
        for block in blocks {
            whole.append(ImportTextUnit(speaker: nil, text: block.joined(separator: " "), start: nil, end: nil))
            var sub: ImportTextUnit?
            for line in block {
                if SpeakerLabels.splitLabel(line) != nil {
                    if let s = sub { split.append(s) }
                    sub = ImportTextUnit(speaker: nil, text: line, start: nil, end: nil)
                } else if sub != nil {
                    sub?.text += " " + line
                } else {
                    sub = ImportTextUnit(speaker: nil, text: line, start: nil, end: nil)
                }
            }
            if let s = sub { split.append(s) }
        }
        let splitResult = SpeakerLabels.applyPrefixRule(to: split)
        if splitResult.accepted { return splitResult.units }
        return SpeakerLabels.applyPrefixRule(to: whole).units
    }
}

private enum MarkdownText {
    static func isRule(_ line: String) -> Bool {
        let chars = line.filter { $0 != " " }
        guard chars.count >= 3, let f = chars.first, "-*_".contains(f) else { return false }
        return chars.allSatisfy { $0 == f }
    }

    static func isHeading(_ line: String) -> Bool { headingPrefix(Array(line.unicodeScalars)) > 0 }

    /// Heading marks, blockquote marks, emphasis around a leading label, and link syntax.
    static func cleanLine(_ line: String) -> String {
        var s = Array(line.unicodeScalars)
        // Blockquote marks: found with an index and removed with one slice (removeFirst in a loop is quadratic).
        var quote = 0
        while quote < s.count, s[quote] == ">" {
            quote += 1
            while quote < s.count, s[quote] == " " { quote += 1 }
        }
        if quote > 0 { s = Array(s[quote...]) }
        let heading = headingPrefix(s)
        if heading > 0 {
            s.removeFirst(heading)
            // A closing run of "#" is a closing sequence only when whitespace comes before it (CommonMark), so
            // "# We use C#" keeps its hash; "## Title ##" loses its closing marks.
            var hashes = s.count
            while hashes > 0, s[hashes - 1] == "#" { hashes -= 1 }
            if hashes < s.count, hashes == 0 || s[hashes - 1] == " " { s.removeLast(s.count - hashes) }
            while s.last == " " { s.removeLast() }
        }
        s = stripLabelEmphasis(s)
        s = stripLinks(s)
        return TranscriptParser.normalizeSpaces(String(String.UnicodeScalarView(s)))
    }

    /// Length of "#{1,6} " at the start, or 0.
    private static func headingPrefix(_ s: [Unicode.Scalar]) -> Int {
        var n = 0
        while n < s.count, n < 7, s[n] == "#" { n += 1 }
        guard (1...6).contains(n), n < s.count, s[n] == " " else { return 0 }
        var end = n
        while end < s.count, s[end] == " " { end += 1 }
        return end
    }

    /// `**Alice:** hi`, `**Alice**: hi`, `_Alice_: hi` become `Alice: hi`.
    private static func stripLabelEmphasis(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        guard let mark = s.first, mark == "*" || mark == "_" else { return s }
        var run = 0
        while run < s.count, run < 3, s[run] == mark { run += 1 }
        guard run < s.count else { return s }
        let limit = min(s.count - run, 60)
        var k = run
        while k < run + limit {
            if k + run <= s.count, (0..<run).allSatisfy({ s[k + $0] == mark }) {
                let inner = Array(s[run..<k])
                let after = Array(s[(k + run)...])
                if inner.last == ":" || after.first == ":" { return inner + after }
                return s
            }
            k += 1
        }
        return s
    }

    /// `[text](url)` becomes `text`, `![alt](url)` becomes `alt`. The scan is bounded so hostile input stays linear.
    private static func stripLinks(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        guard s.contains("[") else { return s }
        var out: [Unicode.Scalar] = []
        var brackets = ScalarFinder(s, target: "]")
        var parens = ScalarFinder(s, target: ")")
        var i = 0
        while i < s.count {
            var open = i
            if s[i] == "!", i + 1 < s.count, s[i + 1] == "[" { open = i + 1 }
            if s[open] == "[", let close = brackets.next(from: open + 1, limit: 500),
               close + 1 < s.count, s[close + 1] == "(", !s[(open + 1)..<close].contains("["),
               let end = parens.next(from: close + 2, limit: 2000) {
                out.append(contentsOf: s[(open + 1)..<close])
                i = end + 1
            } else {
                out.append(s[i]); i += 1
            }
        }
        return out
    }
}

// MARK: - Front matter

enum FrontMatter {
    /// Leading `---` ... `---` (or `...`) block. It counts only when it closes within 100 lines and every line in
    /// it looks like YAML, so a horizontal rule at the top of a document does not swallow the text below it.
    static func extract(lines: [String], timeZone: TimeZone) -> (body: [String], date: FrontMatterDate?)? {
        guard lines.first == "---" else { return nil }
        let limit = min(lines.count, 101)
        guard let close = (1..<limit).first(where: { lines[$0] == "---" || lines[$0] == "..." }) else { return nil }
        var date: FrontMatterDate?
        for line in lines[1..<close] {
            guard looksLikeYAML(line) else { return nil }
            if date == nil, line.lowercased().hasPrefix("date:") {
                date = parseDateValue(String(line.dropFirst(5)), timeZone: timeZone)
            }
        }
        return (Array(lines[(close + 1)...]), date)
    }

    private static func looksLikeYAML(_ line: String) -> Bool {
        guard let f = line.unicodeScalars.first else { return true }
        return f == " " || f == "-" || f == "#" || line.contains(": ") || line.hasSuffix(":")
    }

    private static func parseDateValue(_ raw: String, timeZone: TimeZone) -> FrontMatterDate? {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        if value.count >= 2, let f = value.first, let l = value.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") {
            value = String(value.dropFirst().dropLast())
        }
        return parseISO(value, timeZone: timeZone)
    }

    /// `YYYY-MM-DD`, then optionally `T` or a space and `HH:MM[:SS[.fff]]`, then optionally `Z`, `±HH`, `±HHMM`
    /// or `±HH:MM`. A date with no offset is read in `timeZone`; a date with no time is `.day`.
    static func parseISO(_ text: String, timeZone: TimeZone) -> FrontMatterDate? {
        let b = Array(text.utf8)
        var i = 0
        func digits(_ n: Int) -> Int? {
            guard i + n <= b.count else { return nil }
            var v = 0
            for k in 0..<n { guard TextScan.isDigit(b[i + k]) else { return nil }; v = v * 10 + Int(b[i + k] - 0x30) }
            i += n
            return v
        }
        func eat(_ byte: UInt8) -> Bool { if i < b.count, b[i] == byte { i += 1; return true }; return false }
        guard let year = digits(4), eat(0x2D), let month = digits(2), eat(0x2D), let day = digits(2),
              (1...12).contains(month), year >= 1, (1...daysInMonth(year, month)).contains(day) else { return nil }
        if i == b.count { return .day(year: year, month: month, day: day) }
        guard eat(0x54) || eat(0x74) || eat(0x20) else { return nil }
        guard let hour = digits(2), hour <= 23, eat(0x3A), let minute = digits(2), minute <= 59 else { return nil }
        var second = 0, millis = 0
        if eat(0x3A) {
            guard let s = digits(2), s <= 59 else { return nil }
            second = s
            if eat(0x2E) || eat(0x2C) {
                var n = 0, v = 0
                while i < b.count, TextScan.isDigit(b[i]) { if n < 3 { v = v * 10 + Int(b[i] - 0x30); n += 1 }; i += 1 }
                guard n > 0 else { return nil }
                while n < 3 { v *= 10; n += 1 }
                millis = v
            }
        }
        while eat(0x20) {}
        var offsetSeconds: Int?
        if i < b.count {
            if eat(0x5A) || eat(0x7A) {
                offsetSeconds = 0
            } else if i < b.count, b[i] == 0x2B || b[i] == 0x2D {
                let sign = b[i] == 0x2D ? -1 : 1
                i += 1
                guard let oh = digits(2), oh <= 23 else { return nil }
                _ = eat(0x3A)
                var om = 0
                if i < b.count { guard let m = digits(2), m <= 59 else { return nil }; om = m }
                offsetSeconds = sign * (oh * 3600 + om * 60)
            } else { return nil }
            while eat(0x20) {}
            guard i == b.count else { return nil }
        }
        if let offsetSeconds {
            let days = daysFromCivil(year, month, day)
            let seconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second) - Int64(offsetSeconds)
            return .instant(ms: seconds * 1000 + Int64(millis), hadOffset: true)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: parts) else { return nil }
        return .instant(ms: Int64((date.timeIntervalSince1970 * 1000).rounded()) + Int64(millis), hadOffset: false)
    }

    private static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar (Hinnant's algorithm).
    private static func daysFromCivil(_ y: Int, _ m: Int, _ d: Int) -> Int64 {
        let year = m <= 2 ? y - 1 : y
        let era = (year >= 0 ? year : year - 399) / 400
        let yoe = year - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return Int64(era * 146_097 + doe - 719_468)
    }
}

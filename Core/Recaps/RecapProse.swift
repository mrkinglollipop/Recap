import Foundation

/// FMT1: a recap section's prose. The writer returns paragraphs that cite the items they draw on ("Test the glaze [3].").
/// The app keeps the items as the record (search, Today, Key details, the connector) and draws the paragraphs in the
/// owner's Recap Style.
///
/// Markup is deliberately tiny: paragraphs split by a blank line, `*Run-in heading.*` at the start of a paragraph, a line
/// starting `> ` for a block quotation, lines starting `1. ` for a numbered list, `**bold**` for a key detail. Citations
/// change form on the way in: the model's `[3]` (1-based item position), the reply's `[[2]]` (0-based retained position,
/// shifted when windows merge), then the stored `[[uid]]`.
enum RecapProse {
    /// The longest body kept for one section.
    static let maxScalars = 4000

    enum Block: Hashable {
        /// A paragraph: an optional run-in heading, then text with `[[uid]]` citations.
        case paragraph(lead: String?, text: String)
        case quote(String)
        case list([String])
    }

    private static let wireCite = try! NSRegularExpression(pattern: #"\s*\[((?:[cC]\s*)?\d+(?:\s*[,;]\s*(?:[cC]\s*)?\d+)*)\]"#)
    /// FMT3: cite a transcript line directly for a detail no item holds. The citation is stored as `[[L:segment:start:end]]`
    /// (wall-clock ms). It outlives the request's c numbering and stays unchanged through windows, splits and uid changes.
    static let linePrefix = "L:"
    static func lineKey(segmentID: Int64, start: Int64, end: Int64) -> String { "\(linePrefix)\(segmentID):\(start):\(end)" }
    static func isLine(_ cite: String) -> Bool { cite.hasPrefix(linePrefix) }
    /// A stored line citation's segment and span; nil for an item's citation or a malformed one.
    static func line(_ cite: String) -> (segmentID: Int64, start: Int64, end: Int64)? {
        guard isLine(cite) else { return nil }
        let parts = cite.dropFirst(linePrefix.count).split(separator: ":").compactMap { Int64($0) }
        guard parts.count == 3, parts[0] > 0, parts[1] < parts[2] else { return nil }
        return (parts[0], parts[1], parts[2])
    }
    private static let storedCite = try! NSRegularExpression(pattern: #"\[\[([^\[\]\s]+)\]\]"#)

    /// The model's body with `[n]` turned into `[[k]]` (`retained` maps a 1-based wire position to a 0-based retained
    /// one), citations of dropped items removed, and the length capped. FMT3: `[cN]` turned into a stored line citation
    /// (`line` maps a request line number to its key), removed when it names no line of the request. nil when nothing
    /// is left or the body cites no item at all (then the section is drawn as a list).
    static func fromWire(_ body: String, retained: (Int) -> Int?, line: (Int) -> String? = { _ in nil }) -> String? {
        var text = body.replacingOccurrences(of: "[[", with: "[").replacingOccurrences(of: "]]", with: "]")
        text = replace(wireCite, in: text) { groups in
            let marks = groups[1].split(whereSeparator: { $0 == "," || $0 == ";" }).compactMap { part -> String? in
                let word = part.trimmingCharacters(in: .whitespaces)
                if let first = word.first, first == "c" || first == "C" {
                    return Int(word.dropFirst().trimmingCharacters(in: .whitespaces)).flatMap(line).map { "[[\($0)]]" }
                }
                return Int(word).flatMap(retained).map { "[[\($0)]]" }
            }
            return marks.joined()
        }
        text = String(text.unicodeScalars.prefix(maxScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, citations(in: text).contains(where: { !isLine($0) }) else { return nil }
        return text
    }

    /// `[[k]]` moved by `offset` (a later window's items follow the earlier windows').
    static func shifted(_ body: String, by offset: Int) -> String {
        guard offset != 0 else { return body }
        return replace(storedCite, in: body) { groups in
            if isLine(groups[1]) { return groups[0] }
            return Int(groups[1]).map { "[[\($0 + offset)]]" } ?? ""
        }
    }

    /// `[[k]]` turned into `[[uid]]`. nil when a citation names no kept item (the prose would speak for an item the recap
    /// does not hold) or when the body cites nothing.
    static func resolved(_ body: String, uids: [String?]) -> String? {
        var missing = false
        let text = replace(storedCite, in: body) { groups in
            if isLine(groups[1]) { return groups[0] }
            guard let index = Int(groups[1]), uids.indices.contains(index), let uid = uids[index] else { missing = true; return "" }
            return "[[\(uid)]]"
        }
        return missing || !citations(in: text).contains(where: { !isLine($0) }) ? nil : text
    }

    /// The citations in a body, in order (positions or uids, as stored).
    static func citations(in body: String) -> [String] {
        let ns = body as NSString
        return storedCite.matches(in: body, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    /// The body's blocks, in order.
    static func blocks(_ body: String) -> [Block] {
        var result: [Block] = []
        for chunk in body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
            let lines = chunk.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            var paragraph: [String] = [], quote: [String] = [], list: [String] = []
            func flush() {
                if !paragraph.isEmpty { result.append(Self.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
                if !quote.isEmpty { result.append(.quote(quote.joined(separator: " "))); quote = [] }
                if !list.isEmpty { result.append(.list(list)); list = [] }
            }
            for line in lines {
                if line.hasPrefix(">") {
                    if !paragraph.isEmpty || !list.isEmpty { flush() }
                    quote.append(line.dropFirst().trimmingCharacters(in: .whitespaces))
                } else if let item = listItem(line) {
                    if !paragraph.isEmpty || !quote.isEmpty { flush() }
                    list.append(item)
                } else {
                    if !quote.isEmpty || !list.isEmpty { flush() }
                    paragraph.append(line)
                }
            }
            flush()
        }
        return result
    }

    /// "1. Text" or "- Text" as a list entry.
    private static func listItem(_ line: String) -> String? {
        if line.hasPrefix("- ") || line.hasPrefix("• ") { return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        guard let dot = line.firstIndex(of: "."), dot > line.startIndex, line[..<dot].count <= 2,
              line[..<dot].allSatisfy(\.isNumber), line[line.index(after: dot)...].first == " " else { return nil }
        return String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
    }

    /// A paragraph, with a leading `*Run-in.*` taken off as its run-in heading.
    private static func paragraph(_ text: String) -> Block {
        guard text.hasPrefix("*"), !text.hasPrefix("**") else { return .paragraph(lead: nil, text: text) }
        let rest = text.dropFirst()
        guard let close = rest.firstIndex(of: "*") else { return .paragraph(lead: nil, text: String(rest)) }
        let lead = rest[..<close].trimmingCharacters(in: .whitespaces)
        let body = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard !lead.isEmpty, lead.count <= 60 else { return .paragraph(lead: nil, text: text) }
        return .paragraph(lead: lead, text: body)
    }

    private static let citeThenStop = try! NSRegularExpression(pattern: #"((?:\[\[[^\[\]\s]+\]\])+)([.,;:!?]+)"#)
    private static let stopThenCite = try! NSRegularExpression(pattern: #"([.,;:!?]+)((?:\[\[[^\[\]\s]+\]\])+)"#)
    /// Citations moved to their style's side of the punctuation beside them: after it (`before` true, a footnote mark
    /// follows the period) or before it (a parenthetical sits inside the sentence).
    static func placingPunctuation(_ text: String, before: Bool) -> String {
        replace(before ? citeThenStop : stopThenCite, in: text) { groups in groups[2] + groups[1] }
    }

    /// One piece of a paragraph: plain text or a citation.
    enum Run: Hashable { case text(String), cite(String) }
    /// Text and citations in order; stray single asterisks (unsupported emphasis) are dropped, `**bold**` is kept for
    /// `RecapEmphasis`.
    static func runs(_ text: String) -> [Run] {
        let ns = text as NSString
        var result: [Run] = []
        var cursor = 0
        func plain(_ range: NSRange) {
            guard range.length > 0 else { return }
            let piece = ns.substring(with: range).replacingOccurrences(of: "**", with: "\u{1}")
                .replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "\u{1}", with: "**")
            result.append(.text(piece))
        }
        for match in storedCite.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            plain(NSRange(location: cursor, length: match.range.location - cursor))
            result.append(.cite(ns.substring(with: match.range(at: 1))))
            cursor = match.range.location + match.range.length
        }
        plain(NSRange(location: cursor, length: ns.length - cursor))
        return result
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with transform: ([String]) -> String?) -> String {
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups = (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : ns.substring(with: match.range(at: $0)) }
            result += transform(groups) ?? groups[0]
            cursor = match.range.location + match.range.length
        }
        return result + ns.substring(from: cursor)
    }
}

/// FMT1: Turabian and APA use the same recap prose. Only headings and citations differ, so switching rewrites nothing.
enum RecapWritingStyle: String, CaseIterable, Identifiable {
    /// Plain sentence-case headings, run-in headings, and each moment as a small footnote-style time after its sentence.
    case turabian
    /// Centered Title Case headings, and each moment cited in parentheses, "(11:22)".
    case apa
    static let key = "recap.writingStyle"
    static let standard = RecapWritingStyle.turabian
    var id: String { rawValue }
    var title: String { self == .turabian ? "Turabian" : "APA" }
    init(stored: String) { self = RecapWritingStyle(rawValue: stored) ?? .standard }

    /// APA's heading case: major words capitalized, short function words lower case unless first.
    static func titleCase(_ heading: String) -> String {
        let minor: Set<String> = ["a", "an", "and", "as", "at", "but", "by", "for", "in", "nor", "of", "on", "or", "so", "the", "to", "up", "yet"]
        let words = heading.split(separator: " ", omittingEmptySubsequences: false)
        return words.enumerated().map { index, word in
            let text = String(word)
            guard let first = text.first, first.isLowercase else { return text }
            if index > 0, minor.contains(text) { return text }
            return first.uppercased() + text.dropFirst()
        }.joined(separator: " ")
    }
}

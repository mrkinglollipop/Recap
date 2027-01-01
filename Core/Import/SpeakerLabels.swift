import Foundation

/// Slice IM1. Speaker-label rules from docs/scope-import.md, Part 2, "Speakers". Pure functions.
///
/// - A WebVTT `<v Name>` span is always a label (handled by the WebVTT reader, which sets `speaker` directly).
/// - A `Name: ` prefix counts when it has 1 to 5 words and 40 characters or fewer, appears on at least 60% of the
///   cues or paragraphs, and there are 30 distinct names or fewer.
/// - A name-plus-time header counts under the timed-text rule (handled by the timed-text reader).
enum SpeakerLabels {
    static let maxWords = 5
    static let maxCharacters = 40
    /// At least 60% of the candidate units, as a share of ten: `labelled * 10 >= candidates * 6`.
    static let minShareTimesTen = 6
    static let maxDistinctNames = 30

    /// Splits `Name: rest` when the start of `line` is a valid label. The colon must be followed by a space or end
    /// the line. The first colon decides, so "Note: see 2:30" is the label "Note".
    static func splitLabel(_ line: String) -> (name: String, rest: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let after = line.index(after: colon)
        if after < line.endIndex, line[after] != " " { return nil }
        guard let name = validName(String(line[line.startIndex..<colon])) else { return nil }
        return (name, String(line[after...]).trimmingCharacters(in: .whitespaces))
    }

    /// A name that satisfies the word, length and shape limits, with whitespace collapsed; nil otherwise.
    static func validName(_ raw: String) -> String? {
        let words = raw.split(whereSeparator: { $0 == " " })
        guard (1...maxWords).contains(words.count) else { return nil }
        let name = words.joined(separator: " ")
        guard name.unicodeScalars.count <= maxCharacters,
              let first = name.unicodeScalars.first, CharacterSet.letters.contains(first),
              let last = name.unicodeScalars.last, !".,;!?".unicodeScalars.contains(last) else { return nil }
        return name
    }

    /// Applies the prefix rule to units that have no speaker yet. Returns the units (labelled ones have the label
    /// moved into `speaker`) and whether the rule accepted. When it does not accept, the units come back unchanged.
    static func applyPrefixRule(to units: [ImportTextUnit]) -> (units: [ImportTextUnit], accepted: Bool) {
        var candidates = 0
        var labelled = 0
        var names = Set<String>()
        for unit in units where unit.speaker == nil {
            candidates += 1
            if let (name, _) = splitLabel(unit.text) {
                labelled += 1
                names.insert(name)
            }
        }
        guard candidates > 0, labelled > 0, labelled * 10 >= candidates * minShareTimesTen,
              names.count <= maxDistinctNames else { return (units, false) }
        var result = units
        for index in result.indices where result[index].speaker == nil {
            if let (name, rest) = splitLabel(result[index].text) {
                result[index].speaker = name
                result[index].text = rest
            }
        }
        return (result, true)
    }

    /// One line of an imported transcript with its prefix read: the name on the heading, and the words left to show.
    struct ImportedLine: Equatable {
        let speaker: String?
        let text: String
    }

    /// Reads `Name: ` prefixes across an imported transcript under the same rule as the parser: at least 60% of
    /// non-empty lines labelled and 30 distinct names or fewer. Returns nil when the rule does not accept, so callers
    /// keep the lines as written. A line without a label keeps its text and has no speaker.
    static func importedLines(_ texts: [String]) -> [ImportedLine]? {
        let candidates = texts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let labels = candidates.compactMap(splitLabel)
        guard !candidates.isEmpty, !labels.isEmpty,
              labels.count * 10 >= candidates.count * minShareTimesTen,
              Set(labels.map(\.name)).count <= maxDistinctNames else { return nil }
        return texts.map { text in
            guard let label = splitLabel(text) else { return ImportedLine(speaker: nil, text: text) }
            return ImportedLine(speaker: label.name, text: label.rest)
        }
    }

    /// Distinct labels in order of first appearance.
    static func distinct(in chunks: [ParsedChunk]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for chunk in chunks {
            if let speaker = chunk.speaker, seen.insert(speaker).inserted { out.append(speaker) }
        }
        return out
    }

    /// Prefer an exact profile-name match (ignoring case, accents and surrounding space).
    /// Otherwise suggest the export's "Me" label. Don't guess between multiple matches.
    static func preselectedOwner(among speakers: [String], displayName: String?) -> String? {
        if let displayName {
            let wanted = fold(displayName)
            let matches = speakers.filter { fold($0) == wanted }
            if !matches.isEmpty { return matches.count == 1 ? matches[0] : nil }
        }
        let aliases = speakers.filter(isOwnerAlias)
        return aliases.count == 1 ? aliases[0] : nil
    }

    static func isOwnerAlias(_ label: String) -> Bool { fold(label) == "me" }

    private static let otherSpeaker = "Other speaker"

    static func unusedOtherSpeaker(among labels: [String]) -> String {
        let used = Set(labels.map(fold))
        var name = otherSpeaker
        var number = 1
        while used.contains(fold(name)) {
            number += 1
            name = "\(otherSpeaker) \(number)"
        }
        return name
    }

    static func isOtherSpeaker(_ label: String) -> Bool {
        let name = fold(label.trimmingCharacters(in: .whitespacesAndNewlines))
        let base = fold(otherSpeaker), prefix = base + " "
        return name == base || (name.hasPrefix(prefix) && Int(name.dropFirst(prefix.count)) != nil)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { $0 == " " }).joined(separator: " ")
    }
}

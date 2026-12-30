import Foundation

/// SUM1: names in summary text. A known person's name is tinted (and a link where it can be
/// tapped); an unnamed voice label ("Voice 3", "Speaker 2") reads "someone". No avatars or badges.
enum SummaryNames {
    struct Mention: Equatable {
        let range: Range<String.Index>
        let personID: Int64
        let displayName: String
    }
    static let scheme = "recap-person"

    private static let voiceLabel = try! NSRegularExpression(
        pattern: #"\b(?:unknown speaker|voice|speaker|spk|participant|guest)\s?#?[0-9]{1,3}\b"#, options: [.caseInsensitive])

    /// "Voice 3 will call" → "Someone will call"; "asked Speaker 2" → "asked someone".
    static func clean(_ text: String) -> String {
        let ns = text as NSString
        var result = text
        for match in voiceLabel.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let before = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespaces)
            let sentenceStart = before.isEmpty || [".", "!", "?", ":", "\n", "\""].contains(before.last.map(String.init) ?? "")
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: sentenceStart ? "Someone" : "someone")
        }
        return result
    }

    /// Whole-word, case-sensitive matches of each person's full name, and of a first name that no
    /// other person here shares. Longest first; matches never overlap.
    static func mentions(in text: String, people: [ProcessingStore.NamedPerson]) -> [Mention] {
        Matcher(people: people).mentions(in: text)
    }

    /// Reuse the compiled name patterns across all points in one summary snapshot.
    struct Matcher {
        private let patterns: [(NSRegularExpression, Int64, String)]

        init(people: [ProcessingStore.NamedPerson]) {
            var full: [String: Set<Int64>] = [:]
            var firsts: [String: Set<Int64>] = [:]
            for person in people {
                for raw in [person.name] + person.aliases {
                    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard name.count >= 2, !ExtractionValidator.isGenericLabel(name) else { continue }
                    full[name, default: []].insert(person.id)
                    let parts = name.split(separator: " ")
                    if parts.count > 1 { firsts[String(parts[0]), default: []].insert(person.id) }
                }
            }
            let currentNames = Dictionary(people.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            var candidates: [(String, Int64)] = []
            for (name, ids) in full where ids.count == 1 {
                if let id = ids.first { candidates.append((name, id)) }
            }
            for (first, ids) in firsts where first.count >= 2 {
                let owners = ids.union(full[first] ?? [])
                if owners.count == 1, let id = owners.first { candidates.append((first, id)) }
            }
            candidates.sort { $0.0.count > $1.0.count }
            patterns = candidates.compactMap { name, id in
                let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\p{L}\p{N}])"#
                return (try? NSRegularExpression(pattern: pattern)).flatMap { regex in
                    currentNames[id].map { (regex, id, $0) }
                }
            }
        }

        func mentions(in text: String) -> [Mention] {
            var found: [Mention] = []
            for (regex, id, currentName) in patterns {
                for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    guard let range = Range(match.range, in: text), !found.contains(where: { $0.range.overlaps(range) }) else { continue }
                    let said = String(text[range])
                    let display = !said.contains(" ") ? String(currentName.split(separator: " ").first ?? Substring(currentName)) : currentName
                    found.append(Mention(range: range, personID: id, displayName: display))
                }
            }
            return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
        }
    }


    /// The visible label is always the linked person's current name, including old aliases. A one-word
    /// mention stays one word ("Dana" of Dana Whitfield, "Ky" of a merged Ky Demarko → "Kai").
    static func displayName(_ mention: Mention, in text: String, people: [ProcessingStore.NamedPerson]) -> String {
        mention.displayName
    }

    /// Mentions shown with the current name; `only` limits which people's mentions are rewritten.
    static func canonical(_ text: String, people: [ProcessingStore.NamedPerson], only: Set<Int64>? = nil) -> String {
        var result = text
        for mention in mentions(in: text, people: people).reversed() where only?.contains(mention.personID) ?? true {
            result.replaceSubrange(mention.range, with: displayName(mention, in: text, people: people))
        }
        return result
    }

    static func url(_ personID: Int64) -> URL { URL(string: "\(scheme)://\(personID)")! }
    static func personID(_ url: URL) -> Int64? {
        guard url.scheme == scheme, let host = url.host() else { return nil }
        return Int64(host)
    }
}

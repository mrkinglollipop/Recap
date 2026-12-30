import Foundation

/// Resolves a model spelling, never merges stored people. First names must agree too:
/// a similar surname alone is not evidence that two people are the same person.
enum PersonNameMatcher {
    static func normalized(_ name: String) -> String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "['’ʼ]", with: "", options: .regularExpression)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func likelySame(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(lhs).split(separator: " ").map(String.init)
        let b = normalized(rhs).split(separator: " ").map(String.init)
        guard let first = a.first, let other = b.first else { return false }
        if a == b { return true }
        // Jon/John and Rai/Rye, but not Jan/Jon, Mary/Mark or Dan/Daniel.
        func firstKey(_ value: String) -> String {
            let spelled = value.replacingOccurrences(of: "ph", with: "f")
            // A silent h (Jon/John, Sara/Sarah), but a leading H is spoken: Hannah is not Anna, Hal is not Al.
            var key = (String(spelled.prefix(1)) + spelled.dropFirst().replacingOccurrences(of: "h", with: ""))
                .replacingOccurrences(of: "ck", with: "k")
                .replacingOccurrences(of: "c(?=[eiy])", with: "s", options: .regularExpression)
                .replacingOccurrences(of: "c", with: "k")
            key = key.replacingOccurrences(of: "ai", with: "y")
                .replacingOccurrences(of: "ay", with: "y")
            if key.hasSuffix("ye") { key.removeLast() }
            return key
        }
        guard max(first.count, other.count) <= 64, abs(first.count - other.count) <= 2 else { return false }
        let distance = editDistance(first, other)
        // Only a doubled letter (Alan/Allan, Philip/Phillip): any other added letter makes another name
        // (Paul/Paula, Eric/Erica, Ryan/Bryan, Dana/Diana, Carl/Carol).
        let insertion = abs(first.count - other.count) == 1 && distance == 1 && doubled(first, other)
        guard first == other || (firstKey(first) == firstKey(other) && distance <= 2)
            || (first.count >= 4 && other.count >= 4 && insertion) else { return false }
        guard (a.count == 1) == (b.count == 1) else { return false }
        if a.count == 1 { return true }
        let surname = a.dropFirst().joined(), otherSurname = b.dropFirst().joined()
        if surname == otherSurname { return true }
        guard min(surname.count, otherSurname.count) >= 4, max(surname.count, otherSurname.count) <= 128,
              abs(surname.count - otherSurname.count) <= 2 else { return false }
        let edits = editDistance(surname, otherSurname)
        return edits <= 1 || (edits <= 2 && soundex(surname) == soundex(otherSurname))
    }

    static func match(_ name: String, among people: [ExtractionPerson]) -> ExtractionPerson? {
        // An old extraction may have saved an import's neutral label. Never resolve it again.
        guard !SpeakerLabels.isOtherSpeaker(name) else { return nil }
        let wanted = normalized(name)
        func exact(_ person: ExtractionPerson) -> Bool {
            guard !SpeakerLabels.isOtherSpeaker(person.name) else { return false }
            return normalized(person.name) == wanted || person.aliases.contains { normalized($0) == wanted }
        }
        // Provider output is not authority to merge identities. Fuzzy matches are useful for
        // owner-facing duplicate suggestions, but extraction may only resolve a stored identity
        // by its exact normalized name or an exact owner-approved alias.
        let matches = people.filter(exact)
        let ranked = matches.sorted {
            if $0.ownerNamed != $1.ownerNamed { return $0.ownerNamed }
            if $0.voiceTagged != $1.voiceTagged { return $0.voiceTagged }
            if exact($0) != exact($1) { return exact($0) }
            return $0.id < $1.id
        }
        guard let best = ranked.first else { return nil }
        return best
    }

    /// Fuzzy identity advice for an owner to confirm; never use this for automatic extraction.
    static func suggestedMatch(_ name: String, among people: [ExtractionPerson]) -> ExtractionPerson? {
        let wanted = normalized(name)
        func exact(_ person: ExtractionPerson) -> Bool {
            normalized(person.name) == wanted || person.aliases.contains { normalized($0) == wanted }
        }
        let matches = people.filter { likelySame(name, $0.name) || $0.aliases.contains { likelySame(name, $0) } }
        let ranked = matches.sorted {
            if $0.ownerNamed != $1.ownerNamed { return $0.ownerNamed }
            if $0.voiceTagged != $1.voiceTagged { return $0.voiceTagged }
            if exact($0) != exact($1) { return exact($0) }
            return $0.id < $1.id
        }
        guard let best = ranked.first else { return nil }
        // Equally plausible fuzzy matches need an owner decision.
        if ranked.dropFirst().contains(where: {
            $0.ownerNamed == best.ownerNamed && $0.voiceTagged == best.voiceTagged
        }), !exact(best) { return nil }
        return best
    }

    /// The longer name is the shorter one with one letter repeated next to itself.
    private static func doubled(_ lhs: String, _ rhs: String) -> Bool {
        let (short, long) = lhs.count < rhs.count ? (Array(lhs), Array(rhs)) : (Array(rhs), Array(lhs))
        guard long.count == short.count + 1 else { return false }
        let i = short.indices.first { short[$0] != long[$0] } ?? short.count
        var rest = long; rest.remove(at: i)
        return rest == short && ((i > 0 && long[i - 1] == long[i]) || (i + 1 < long.count && long[i + 1] == long[i]))
    }

    static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var row = [i + 1]
            for (j, y) in b.enumerated() { row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (x == y ? 0 : 1))) }
            previous = row
        }
        return previous[b.count]
    }

    private static func soundex(_ name: String) -> String {
        func code(_ c: Character) -> String {
            if "bfpv".contains(c) { return "1" }
            if "cgjkqsxz".contains(c) { return "2" }
            if "dt".contains(c) { return "3" }
            if c == "l" { return "4" }
            if "mn".contains(c) { return "5" }
            if c == "r" { return "6" }
            return "0"
        }
        guard let first = name.first else { return "" }
        var result = String(first), previous = code(first)
        for c in name.dropFirst() {
            let next = code(c)
            if next != "0" && next != previous { result += next }
            previous = next
        }
        return String((result + "000").prefix(4))
    }
}

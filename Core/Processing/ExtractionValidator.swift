import Foundation

struct ExtractionValidator {
    // Strings intentionally decode before semantic validation: one bad enum/ref
    // must not discard otherwise usable sibling items.
    private struct Wire: Decodable {
        struct Person: Decodable { let ref: String; let name: String }
        struct Thread: Decodable { let ref: String; let title: String }
        struct Item: Decodable {
            let evidence: String
            let kind: String
            let text: String
            let direction: String
            let personRef: String
            let dueDate: String
            let threadRef: String
            let chunks: [String]
            let confidence: String
            let sameAs: String
            /// LAY1 (prompt 20); absent before it.
            let label: String?
            let subpoints: [String]?
            /// Key details (prompt 33); absent before it.
            let key: Bool?
            /// Prompt 34; absent before it.
            let detailType: String?
        }
        let title: String
        let gist: String
        /// Prompt 34 (schema 7); absent before it.
        let signal: String?
        let signalConfidence: String?
        /// Schema 2 and earlier; schema 3 sends `classification` instead (R173).
        let ambient: Bool?
        let classification: String?
        let continuesPrevious: Bool
        /// Schema 4 and earlier: one split flag and line. Schema 5 sends `parts` instead (SPL1).
        let looksLikeTwo: Bool?
        let splitAtLine: Int?
        let topicShift: Bool?
        /// SPL1 (schema 5). A malformed entry has no start line and is skipped below; a malformed
        /// list is read as no parts. Neither fails the recap. Decoding an entry never throws, so the
        /// list always advances past it.
        struct Part: Decodable {
            let startLine: Int?; let title: String; let gist: String; let classification: String
            /// SIG3 (schema 9): the part's own signal; absent before it.
            let signal: String?; let signalConfidence: String?
            private enum Keys: String, CodingKey { case startLine, title, gist, classification, signal, signalConfidence }
            init(from decoder: Decoder) throws {
                let container = try? decoder.container(keyedBy: Keys.self)
                startLine = try? container?.decode(Int.self, forKey: .startLine)
                title = (try? container?.decode(String.self, forKey: .title)) ?? ""
                gist = (try? container?.decode(String.self, forKey: .gist)) ?? ""
                classification = (try? container?.decode(String.self, forKey: .classification)) ?? ""
                signal = try? container?.decode(String.self, forKey: .signal)
                signalConfidence = try? container?.decode(String.self, forKey: .signalConfidence)
            }
        }
        struct Parts: Decodable {
            let values: [Part]
            init(from decoder: Decoder) throws {
                values = (try? decoder.singleValueContainer().decode([Part].self)) ?? []
            }
        }
        let parts: Parts?
        let people: [Person]
        let threads: [Thread]
        let items: [Item]
        /// Schema 4 (TPL-A); absent before it. Formatting only, so a malformed value is read as
        /// no sections rather than failing the recap.
        struct Section: Decodable {
            let heading: String; let items: [Int]
            /// FMT1 (schema 8): the section as prose citing items by position; absent before it.
            let body: String?
            private enum Keys: String, CodingKey { case heading, items, body }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: Keys.self)
                heading = (try? container.decode(String.self, forKey: .heading)) ?? ""
                items = (try? container.decode([Int].self, forKey: .items)) ?? []
                body = try? container.decodeIfPresent(String.self, forKey: .body)
            }
        }
        struct Sections: Decodable {
            let values: [Section]
            let valid: Bool
            init(from decoder: Decoder) throws {
                let decoded = try? decoder.singleValueContainer().decode([Section].self)
                values = decoded ?? []; valid = decoded != nil
            }
        }
        let sections: Sections?
    }
    enum ValidationError: Error { case unparseable }
    /// A whole normalized name that is a speaker placeholder, not a person (IM3): "Speaker 1",
    /// "Unknown", "SPK 3", "Participant #2", "Guest B", ...
    private static let genericLabel = "^(me|speaker|participant|unknown|unknown speaker|spk|voice|guest|caller|attendee)( ?#?[0-9]{1,3}| [a-z])?$"

    static func isGenericLabel(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeakerLabels.isOtherSpeaker(trimmed) || trimmed.range(of: genericLabel, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// TPL-A: at most `RecapLayout.maxSections` (LAY1: 8) sections with a nonempty heading of at most 40 characters; positions map to
    /// retained items only (an index out of range, or of an item dropped above, is pruned, not fatal).
    private static func sections(_ wire: [Wire.Section], retained: [Int: Int]) -> [(heading: String, items: [Int])] {
        valid(wire).map { section in
            var seen = Set<Int>()
            let items = section.items.prefix(120).compactMap { retained[$0] }.filter { seen.insert($0).inserted }
            return (VoiceFill.plain(section.heading).trimmingCharacters(in: .whitespacesAndNewlines), items)
        }
    }
    /// The sections `sections` keeps, in its order.
    private static func valid(_ wire: [Wire.Section]) -> [Wire.Section] {
        wire.prefix(RecapLayout.maxSections).filter { section in
            // VF1: a heading never holds a line token; one the model wrote anyway reads "someone".
            let heading = VoiceFill.plain(section.heading).trimmingCharacters(in: .whitespacesAndNewlines)
            return !heading.isEmpty && heading.unicodeScalars.count <= RecapTemplates.maxHeadingScalars
        }
    }
    /// FMT1: each kept section's prose, by its index in `sections`, citing retained items as `[[k]]`.
    /// FMT2: a `{cN}` naming a line of this request becomes a stored `{voice:…}` token, as in an item's text, so the prose
    /// fills in a name once the voice is known (`RecapLayout.make` stores it reading "someone", `VoiceFill.refresh`);
    /// any other token reads "someone". Tokens are converted after the length cap, so a cut one never survives.
    /// FMT3: a `[cN]` citation names a transcript line (`RecapProse.lineKey`).
    private static func sectionBodies(_ wire: [Wire.Section], retained: [Int: Int], sourceMap: [String: ExtractionSource]) -> [Int: String] {
        var result: [Int: String] = [:]
        for (index, section) in valid(wire).enumerated() {
            // FMT3: `[cN]` cites a line of this request, stored by its segment and span like a voice token.
            let line: (Int) -> String? = { number in
                guard let source = sourceMap["c\(number)"], source.segmentID > 0, source.startTime < source.endTime else { return nil }
                return RecapProse.lineKey(segmentID: source.segmentID, start: source.startTime, end: source.endTime)
            }
            guard let body = section.body, let prose = RecapProse.fromWire(body, retained: { retained[$0] }, line: line) else { continue }
            let split = VoiceFill.split(prose, sourceMap: sourceMap)
            result[index] = split.template ?? split.plain
        }
        return result
    }

    /// `people` and `threads` are the exact input lists, not the output declarations.
    /// P6 must pass all existing people separately for np name matching at apply time.
    /// The saved sourceMap is authoritative even if transcription has since changed.
    func validate(_ data: Data, sourceMap: [String: ExtractionSource], people: [ExtractionPerson],
                  threads: [ExtractionThread], existingPeople: [ExtractionPerson]) throws -> ExtractionResult {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let wire: Wire
        do { wire = try decoder.decode(Wire.self, from: data) }
        catch { throw ValidationError.unparseable } // Never carry provider text in an error/log.

        func matches(_ text: String, _ pattern: String) -> Bool {
            guard let range = text.range(of: pattern, options: .regularExpression) else { return false }
            return range == text.startIndex..<text.endIndex
        }
        func normalized(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(with: Locale(identifier: "en_US_POSIX"))
        }
        func validText(_ text: String) -> Bool { !normalized(text).isEmpty && text.unicodeScalars.count <= 2048 }
        let linkablePeople = people.filter { !SpeakerLabels.isOtherSpeaker($0.name) }
        let knownPeople = Dictionary(linkablePeople.map { ("p\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        let knownThreads = Dictionary(threads.map { ("t\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = existingPeople
        var personRefs: [String: String] = [:]
        var acceptedPeople: [ExtractionResult.Person] = []
        var seenPeople = Set<String>()
        var newNames: [String: String] = [:]
        for person in wire.people.prefix(40) {
            // VF1: a line token is never a name.
            guard personRefs[person.ref] == nil, validText(person.name), !VoiceFill.containsToken(person.name) else { continue }
            let resolved: String
            let name: String
            if let existing = knownPeople[person.ref] {
                let preferred = PersonNameMatcher.match(existing.name, among: candidates) ?? existing
                resolved = "p\(preferred.id)"; name = preferred.name
            } else if matches(person.ref, "^np[1-9][0-9]*$") {
                let key = normalized(person.name)
                if let existing = PersonNameMatcher.match(person.name, among: candidates) {
                    resolved = "p\(existing.id)"; name = existing.name
                } else if let earlier = newNames[key] {
                    resolved = earlier; name = person.name
                } else if Self.isGenericLabel(key) {
                    // IM3: a generic speaker label never becomes a person, in any lane. The item that
                    // named it keeps its place with an empty person_ref.
                    continue
                } else {
                    resolved = person.ref; name = person.name; newNames[key] = resolved
                }
            } else { continue }
            personRefs[person.ref] = resolved
            if seenPeople.insert(resolved).inserted { acceptedPeople.append(.init(ref: resolved, name: name)) }
        }
        // Canonicalize only identities the owner chose, and only for people in this conversation: declared,
        // named by an item, or voice-tagged here. Everyone else here (new people too) still makes a shared
        // first name ambiguous, so "Dana Lopez" never becomes another Dana. Evidence and quotes stay verbatim.
        var present: [Int64] = []
        func include(_ id: Int64) { if !present.contains(id) { present.append(id) } }
        for person in acceptedPeople where person.ref.hasPrefix("p") { if let id = Int64(person.ref.dropFirst()) { include(id) } }
        for item in wire.items where personRefs[item.personRef] == nil {
            if let known = knownPeople[item.personRef] { include((PersonNameMatcher.match(known.name, among: candidates) ?? known).id) }
        }
        for person in candidates where person.voiceTagged { include(person.id) }
        let owners = Set(present.filter { id in candidates.contains { $0.id == id && $0.ownerNamed } })
        var named = present.compactMap { id in candidates.first { $0.id == id } }.map {
            ProcessingStore.NamedPerson(id: $0.id, name: $0.name, aliases: $0.aliases)
        }
        for (offset, person) in acceptedPeople.enumerated() where person.ref.hasPrefix("np") {
            named.append(.init(id: -Int64(offset + 1), name: person.name))
        }
        for person in people {
            guard let preferred = PersonNameMatcher.match(person.name, among: candidates), owners.contains(preferred.id),
                  preferred.id != person.id, let index = named.firstIndex(where: { $0.id == preferred.id }) else { continue }
            named[index].aliases += [person.name] + person.aliases
        }
        for person in wire.people {
            guard let ref = personRefs[person.ref], ref.hasPrefix("p"), let id = Int64(ref.dropFirst()), owners.contains(id),
                  let index = named.firstIndex(where: { $0.id == id }) else { continue }
            named[index].aliases.append(person.name)
        }
        func ownerText(_ text: String) -> String { SummaryNames.canonical(text, people: named, only: owners) }
        var acceptedThreads: [ExtractionResult.Thread] = []
        var threadRefs = Set<String>()
        for thread in wire.threads.prefix(8) {
            guard validText(thread.title), !threadRefs.contains(thread.ref),
                  knownThreads[thread.ref] != nil || matches(thread.ref, "^nt[1-9][0-9]*$") else { continue }
            threadRefs.insert(thread.ref)
            acceptedThreads.append(.init(ref: thread.ref, title: knownThreads[thread.ref]?.title ?? VoiceFill.plain(thread.title)))
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyyy-MM-dd"
        date.isLenient = false
        func saidDate(_ text: String) -> String {
            guard matches(text, "^[0-9]{4}-[0-9]{2}-[0-9]{2}$"),
                  let parsed = date.date(from: text), date.string(from: parsed) == text else { return "" }
            return text
        }
        var items: [ExtractionResult.Item] = []
        // TPL-A: the wire position (1-based) of each retained item, for `sections`.
        var retained: [Int: Int] = [:]
        var keyCount = 0
        for (wireIndex, item) in wire.items.prefix(120).enumerated() {
            guard ["promise", "decision", "fact"].contains(item.kind),
                  ["i_owe", "owed_to_me", "none"].contains(item.direction),
                  ["high", "medium", "low"].contains(item.confidence),
                  validText(item.text), item.evidence.unicodeScalars.count <= 2048 else { continue }
            var seenChunks = Set<String>()
            let sources = item.chunks.compactMap { ref -> ExtractionSource? in
                guard matches(ref, "^c[1-9][0-9]*$"), let source = sourceMap[ref],
                      source.segmentID > 0, source.startTime < source.endTime,
                      seenChunks.insert(ref).inserted else { return nil }
                return source
            }.prefix(256)
            guard !sources.isEmpty else { continue }
            let personRef = personRefs[item.personRef] ?? knownPeople[item.personRef].map {
                "p\((PersonNameMatcher.match($0.name, among: candidates) ?? $0).id)"
            } ?? ""
            let threadRef = knownThreads[item.threadRef] != nil || threadRefs.contains(item.threadRef) ? item.threadRef : ""
            retained[wireIndex + 1] = items.count
            // VF1: "someone" in the stored text, the cited line's voice in the template.
            let text = VoiceFill.split(String(ownerText(item.text).unicodeScalars.prefix(2048)), sourceMap: sourceMap)
            // FUP1: a follow-up is the owner's to-do or what someone owes the owner. A promise that involves neither,
            // or one the model itself doubts, stays in the recap as a fact and off the follow-up list.
            let demoted = item.kind == "promise" && (item.direction == "none" || item.confidence == "low")
            items.append(.init(evidence: item.evidence, kind: demoted ? "fact" : item.kind, text: text.plain, direction: demoted ? "none" : item.direction,
                               personRef: personRef, dueDate: saidDate(item.dueDate), threadRef: threadRef,
                               confidence: item.confidence, sameAs: matches(item.sameAs, "^i[1-9][0-9]*$") ? item.sameAs : "",
                               sources: Array(sources),
                               label: Self.trimmed(VoiceFill.plain(ownerText(item.label ?? "")), limit: 40),
                               subpoints: (item.subpoints ?? []).prefix(3).map { Self.trimmed(VoiceFill.plain(ownerText($0)), limit: 200) }.filter { !$0.isEmpty },
                               key: item.key == true && !demoted && item.kind != "promise" && keyCount < Self.maxKeyDetails,
                               textTemplate: text.template,
                               ownerVoice: personRef.isEmpty ? VoiceFill.soleVoice(text.template) : nil))
            if items[items.count - 1].key {
                keyCount += 1
                // Prompt 34: a key item's kind; one outside the list is kept as other.
                let type = item.detailType ?? ""
                items[items.count - 1].detailType = RecapSignal.detailTypes.contains(type) ? type : (item.detailType == nil ? "" : "other")
            }
        }
        // An unknown classification is read as a conversation: hiding needs a clear judgment.
        let reasons = Set(ConversationRules.Reason.allCases.map(\.rawValue))
        let classification = wire.classification.flatMap { reasons.contains($0) ? $0 : nil }
            ?? (wire.classification == nil && wire.ambient == true ? ConversationRules.Reason.background.rawValue : ConversationRules.Reason.conversation)
        // VF1: the gist keeps its line tokens in a template; the stored gist and every title source read "someone".
        let gist = VoiceFill.split(Self.trimmed(ownerText(wire.gist), limit: 1000), sourceMap: sourceMap)
        // HOME1 fallback chain, with PPL2's owner-name canonicalization applied to each source.
        var title = RecapTitle.meaningful(VoiceFill.plain(ownerText(wire.title)))
        if title == nil { title = acceptedThreads.lazy.compactMap { RecapTitle.fromContent(ownerText($0.title)) }.first }
        if title == nil { title = RecapTitle.fromContent(RecapEmphasis.plain(gist.plain)) }
        if title == nil { title = acceptedPeople.first.map { "Conversation with " + $0.name } }
        if title == nil {
            title = sourceMap.values.sorted { $0.startTime < $1.startTime }.lazy.compactMap { RecapTitle.fromContent(ownerText($0.quote)) }.first
        }
        let wholeTitle = Self.trimmed(title ?? "Recap pending", limit: 80), wholeGist = gist.plain
        // SPL1: every part, in order. A part keeps its place only at a line this request has that is
        // later than the part before it. The first part starts at line 1; a reply that leaves it out
        // gets the recap's own fields for it. Fewer than two parts is no split.
        // VF1: a part's gist is a gist too: stored with "someone", its line tokens kept in its template.
        var parts: [ExtractionResult.Part] = []
        for part in (wire.parts?.values ?? []).prefix(20) {
            guard let line = part.startLine, let first = sourceMap["c\(line)"], line > (parts.last?.line ?? 0) else { continue }
            if parts.isEmpty, line > 1 {
                parts.append(.init(line: 1, title: wholeTitle, gist: wholeGist, classification: classification, gistTemplate: gist.template))
            }
            let partGist = VoiceFill.split(Self.trimmed(ownerText(part.gist), limit: 1000), sourceMap: sourceMap)
            let partTitle = RecapTitle.meaningful(VoiceFill.plain(ownerText(part.title)))
                ?? RecapTitle.fromContent(RecapEmphasis.plain(partGist.plain))
                ?? sourceMap.values.filter { $0.startTime >= first.startTime }.sorted { $0.startTime < $1.startTime }.lazy
                    .compactMap { RecapTitle.fromContent(ownerText($0.quote)) }.first
                ?? wholeTitle
            parts.append(.init(line: line, title: Self.trimmed(partTitle, limit: 80), gist: partGist.plain,
                               classification: reasons.contains(part.classification) ? part.classification : ConversationRules.Reason.conversation,
                               gistTemplate: partGist.template, signal: Self.partSignal(level: part.signal, confidence: part.signalConfidence)))
        }
        if parts.count < 2 { parts = [] }
        let hasParts = wire.parts != nil
        let firstSplit = parts.dropFirst().first?.line
        return ExtractionResult(title: wholeTitle, gist: wholeGist,
                                ambient: classification != ConversationRules.Reason.conversation, continuesPrevious: wire.continuesPrevious,
                                looksLikeTwo: hasParts ? firstSplit != nil : wire.looksLikeTwo ?? false,
                                splitAtLine: hasParts ? firstSplit : wire.splitAtLine.flatMap { $0 > 1 && sourceMap["c\($0)"] != nil ? $0 : nil },
                                topicShift: hasParts ? false : wire.topicShift ?? false,
                                parts: parts, hasParts: hasParts,
                                classification: classification, people: acceptedPeople, threads: acceptedThreads, items: items,
                                sections: Self.sections(wire.sections?.values ?? [], retained: retained),
                                sectionBodies: Self.sectionBodies(wire.sections?.values ?? [], retained: retained, sourceMap: sourceMap),
                                hasLayout: wire.sections?.valid ?? false, gistTemplate: gist.template,
                                signal: Self.guardedSignal(level: wire.signal, confidence: wire.signalConfidence, items: items))
    }

    /// Signal defaults to normal for an unknown level and low for an unknown confidence. A reply with no signal can
    /// be from an older contract. Prompt 35 kept low only when no retained item was a commitment; key details,
    /// dates and amounts did not lift it. Prompt 47 removes that floor (QN1).
    /// SIG3: a part's own signal as the reply gave it; nil when the level is missing or unknown, so the part falls back
    /// to the whole reply's signal rather than reading as normal.
    static func partSignal(level: String?, confidence: String?) -> RecapSignal? {
        guard let level, RecapSignal.levels.contains(level) else { return nil }
        return RecapSignal(level: level, confidence: confidence.flatMap { RecapSignal.confidences.contains($0) ? $0 : nil } ?? "low")
    }

    static func guardedSignal(level: String?, confidence: String?, items: [ExtractionResult.Item]) -> RecapSignal? {
        guard let level else { return nil }
        // Prompt 47 (QN1): a commitment no longer lifts a low. It stays in Commitments and is available in the opened quiet group.
        return RecapSignal(level: RecapSignal.levels.contains(level) ? level : "normal",
                           confidence: confidence.flatMap { RecapSignal.confidences.contains($0) ? $0 : nil } ?? "low")
    }

    /// Bounds model text without leaving a partial word on screen. Prefer the last complete
    /// sentence available inside the limit; otherwise reserve room for an ellipsis and step back
    /// to a word boundary. Unicode-scalar limits match the JSON validator above.
    /// Key details: at most this many items per recap are marked key.
    static let maxKeyDetails = 3

    static func trimmed(_ text: String, limit: Int) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.count > limit else { return text }
        let scalars = Array(text.unicodeScalars)
        let prefix = scalars.prefix(limit)
        if let end = prefix.indices.last(where: { index in
            guard ".!?".unicodeScalars.contains(prefix[index]) else { return false }
            let next = scalars.index(after: index)
            return next == scalars.endIndex || CharacterSet.whitespacesAndNewlines.contains(scalars[next])
        }), end + 1 >= limit / 2 {
            return String(String.UnicodeScalarView(prefix[...end])).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let room = scalars.prefix(max(0, limit - 1))
        if let boundary = room.lastIndex(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            let body = String(String.UnicodeScalarView(room[..<boundary])).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { return body + "…" }
        }
        return String(String.UnicodeScalarView(room)) + "…"
    }
}

import Foundation
import GRDB

/// NAME1: tap "someone" or a name in a recap to pick who it refers to. Only that word changes, with no model call or rewrite.
///
/// A reference is a person as the recap names one: "someone", or a person's name or a first name only they have
/// (`SummaryNames.Matcher`). Every reader counts them the same way, in reading order, so the recap screen can name one
/// by its place (the gist, a recap line, a section's prose) and its index there.
///
/// Where the word comes from a voice token (`VoiceFill`), the line it stands for is known, so naming that line's voice
/// fills it in, and every other place in the recap that follows the same voice, the way tagging the voice in the
/// transcript does. Otherwise a recap line's cited lines say whose words it was about. The text itself changes through
/// the owner edits the recap already has (`RecapLineEdit`), and a section's prose through `editProse` here.
enum RecapNameFix {
    enum Place: Hashable {
        /// A recap line, by its item uid.
        case point(String)
        /// The summary at the top.
        case gist
        /// A section drawn as prose, by its section id (`RecapSummaryContent`: "auto-N" or "template-N").
        case prose(String)
    }

    struct Reference: Equatable {
        let range: Range<String.Index>
        /// The person a name refers to; nil for "someone".
        let personID: Int64?
        /// What the recap shows there: the person's current name (`SummaryNames.Mention.displayName`), or the word.
        let display: String
    }

    // MARK: Links

    static let scheme = "recap-name"

    /// The word tapped: where it is, which reference it is there (in reading order), and the word itself, so a recap
    /// that changed under the screen is never edited in the wrong spot.
    struct Target: Hashable, Identifiable {
        let place: Place
        let index: Int
        let word: String
        var id: String { "\(place)|\(index)|\(word)" }
    }

    static func url(_ target: Target) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        var items = [URLQueryItem(name: "n", value: String(target.index)), URLQueryItem(name: "w", value: target.word)]
        switch target.place {
        case .point(let uid): components.host = "point"; items.append(URLQueryItem(name: "id", value: uid))
        case .gist: components.host = "gist"
        case .prose(let section): components.host = "prose"; items.append(URLQueryItem(name: "id", value: section))
        }
        components.queryItems = items
        return components.url
    }

    static func target(_ url: URL) -> Target? {
        guard url.scheme == scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let index = value("n").flatMap({ Int($0) }), index >= 0, let word = value("w"), !word.isEmpty else { return nil }
        let place: Place
        switch components.host {
        case "point": guard let id = value("id") else { return nil }; place = .point(id)
        case "gist": place = .gist
        case "prose": guard let id = value("id") else { return nil }; place = .prose(id)
        default: return nil
        }
        return Target(place: place, index: index, word: word)
    }

    // MARK: Text

    private static let someoneWord = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])[Ss]omeone(?![\p{L}\p{N}])"#)
    /// A section's run-in heading (`*Lead.*` opening a paragraph) and its citations (`[[uid]]`) are not read as words.
    private static let proseSkips = try? NSRegularExpression(pattern: #"(?m)^[ \t]*\*(?!\*)[^*\n]{1,60}\*|\[\[[^\]\n]*\]\]"#)

    /// The people a text names, and every "someone" in it, in reading order. Never two that overlap.
    static func references(in text: String, matcher: SummaryNames.Matcher) -> [Reference] {
        var found = matcher.mentions(in: text).map { Reference(range: $0.range, personID: $0.personID, display: $0.displayName) }
        if let someoneWord {
            for match in someoneWord.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text), !found.contains(where: { $0.range.overlaps(range) }) else { continue }
                found.append(Reference(range: range, personID: nil, display: String(text[range])))
            }
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// A section's prose: as `references(in:)`, leaving out run-in headings and citations, which the recap screen draws
    /// apart from the words (`RecapProseText`).
    static func references(inProse text: String, matcher: SummaryNames.Matcher) -> [Reference] {
        guard let proseSkips else { return references(in: text, matcher: matcher) }
        let skipped = proseSkips.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
        return references(in: text, matcher: matcher).filter { reference in !skipped.contains { $0.overlaps(reference.range) } }
    }

    static func references(_ place: Place, in text: String, matcher: SummaryNames.Matcher) -> [Reference] {
        if case .prose = place { return references(inProse: text, matcher: matcher) }
        return references(in: text, matcher: matcher)
    }

    /// Who the owner picked: a person's name, or the owner, who reads "you".
    struct Pick: Equatable {
        let name: String
        var owner = false
    }

    /// What goes in a reference's place: the person's name, or for the owner "you" ("You" opening a sentence, and
    /// "your" for "someone's").
    static func replacing(_ text: String, reference: Reference, with pick: Pick) -> String {
        var result = text
        var range = reference.range
        var word = pick.name
        if pick.owner {
            let rest = text[range.upperBound...]
            if let mark = ["'s", "’s"].first(where: { rest.hasPrefix($0) }), let end = text.index(range.upperBound, offsetBy: mark.count, limitedBy: text.endIndex) {
                range = range.lowerBound..<end
                word = VoiceFill.cased("your", after: String(text[..<range.lowerBound]))
            } else {
                word = VoiceFill.cased("you", after: String(text[..<range.lowerBound]))
            }
        }
        result.replaceSubrange(range, with: word)
        return result
    }

    /// The text of a place as the recap screen reads it (voice labels read "someone"); nil when it is gone.
    static func currentText(_ db: Database, conversationID: Int64, place: Place) throws -> String? {
        switch place {
        case .point(let uid): return try RecapLineEdit.line(db, uid: uid)?.text
        case .gist: return try RecapLineEdit.currentSummary(db, conversationID: conversationID)
        case .prose(let section):
            guard let index = groupIndex(section), let layout = try storedLayout(db, conversationID: conversationID),
                  layout.groups.indices.contains(index) else { return nil }
            return layout.groups[index].body.map(SummaryNames.clean)
        }
    }

    /// The layout group a prose section draws ("auto-2", "template-0"); nil for any other section.
    static func groupIndex(_ sectionID: String) -> Int? {
        for prefix in ["auto-", "template-"] where sectionID.hasPrefix(prefix) {
            return Int(sectionID.dropFirst(prefix.count))
        }
        return nil
    }

    private static func storedLayout(_ db: Database, conversationID: Int64) throws -> RecapLayout? {
        RecapLayout.decode(try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?",
                                               arguments: [String(conversationID)]))
    }

    // MARK: Whose words

    /// A template drawn with each token as `name` reads its line, keeping where each token and each stretch of plain
    /// text landed (UTF-16 offsets), so a word on screen can be traced back to its token or its place in the template.
    struct Drawn {
        struct Token { let drawn: NSRange; let template: NSRange; let line: VoiceFill.Line }
        struct Literal { let drawn: Int; let template: Int; let length: Int }
        var text = ""
        var tokens: [Token] = []
        var literals: [Literal] = []
    }

    private static let storedToken = try? NSRegularExpression(pattern: VoiceFill.storedPattern)

    /// The same text `VoiceFill.render` writes.
    static func draw(_ template: String, name: (VoiceFill.Line) -> VoiceFill.Name) -> Drawn {
        var result = Drawn()
        let ns = template as NSString
        var last = 0
        func literal(upTo end: Int) {
            guard end > last else { return }
            result.literals.append(.init(drawn: (result.text as NSString).length, template: last, length: end - last))
            result.text += ns.substring(with: NSRange(location: last, length: end - last))
        }
        for match in storedToken?.matches(in: template, range: NSRange(location: 0, length: ns.length)) ?? [] where match.numberOfRanges == 4 {
            literal(upTo: match.range.location)
            last = match.range.location + match.range.length
            guard let segment = Int64(ns.substring(with: match.range(at: 1))), let start = Int64(ns.substring(with: match.range(at: 2))),
                  let end = Int64(ns.substring(with: match.range(at: 3))) else {
                result.text += VoiceFill.cased(VoiceFill.someone, after: result.text)
                continue
            }
            let line = VoiceFill.Line(segmentID: segment, start: start, end: end)
            let word: String
            switch name(line) {
            case .someone: word = VoiceFill.cased(VoiceFill.someone, after: result.text)
            case .owner: word = VoiceFill.cased("you", after: result.text)
            case .person(_, let person): word = person
            }
            let at = (result.text as NSString).length
            result.text += word
            result.tokens.append(.init(drawn: NSRange(location: at, length: (word as NSString).length), template: match.range, line: line))
        }
        literal(upTo: ns.length)
        return result
    }

    /// The template a place follows the voices with, if any: a recap line's or the gist's `voice_fill` row, or a prose
    /// section's `bodyTemplate`.
    static func template(_ db: Database, conversationID: Int64, place: Place) throws -> String? {
        switch place {
        case .point(let uid):
            return try String.fetchOne(db, sql: """
                SELECT f.template FROM voice_fill f JOIN item i ON i.id=f.item_id WHERE i.uid=? AND i.owner_state='none'
                """, arguments: [uid])
        case .gist:
            // Only while the gist is still the one the table wrote (`VoiceFill.refresh`).
            return try String.fetchOne(db, sql: """
                SELECT f.template FROM voice_fill f JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(f.conversation_id AS TEXT)
                WHERE f.conversation_id=? AND f.item_id IS NULL AND s.gist_owner_edited=0
                """, arguments: [conversationID])
        case .prose(let section):
            guard let index = groupIndex(section), let layout = try storedLayout(db, conversationID: conversationID),
                  layout.groups.indices.contains(index) else { return nil }
            return layout.groups[index].bodyTemplate
        }
    }

    /// What the tapped word stands for, read before anything changes: the text of its place as the screen shows it, the
    /// reference, and whose words it is about, as wall-clock spans of transcript lines. `token` is true when the word is
    /// a voice token's (that exact line); otherwise the lines are those a recap line cites (none for the gist or prose).
    struct Found: Equatable {
        let text: String
        let reference: Reference
        var token = false
        var lines: [VoiceFill.Line] = []
    }

    /// nil when the place is gone or no longer has that word there.
    static func find(_ db: Database, database: RecapDatabase, conversationID: Int64, target: Target,
                     people: [ProcessingStore.NamedPerson]) throws -> Found? {
        guard let text = try currentText(db, conversationID: conversationID, place: target.place) else { return nil }
        let references = references(target.place, in: text, matcher: SummaryNames.Matcher(people: people))
        guard references.indices.contains(target.index) else { return nil }
        let reference = references[target.index]
        guard text[reference.range] == target.word else { return nil }
        if let template = try template(db, conversationID: conversationID, place: target.place) {
            let name = try VoiceFill.names(db, speakers: SpeakerStore(database: database), conversationID: conversationID,
                                           lines: VoiceFill.lines(in: template))
            let drawn = draw(template, name: name)
            if drawn.text == text, let token = drawn.tokens.first(where: { $0.drawn == NSRange(reference.range, in: text) }) {
                return Found(text: text, reference: reference, token: true, lines: [token.line])
            }
        }
        guard case .point(let uid) = target.place else { return Found(text: text, reference: reference) }
        let lines = try Row.fetchAll(db, sql: """
            SELECT s.segment_id,s.start_time,s.end_time FROM item_source s JOIN item i ON i.id=s.item_id WHERE i.uid=? ORDER BY s.start_time
            """, arguments: [uid]).map { VoiceFill.Line(segmentID: $0["segment_id"], start: $0["start_time"], end: $0["end_time"]) }
        return Found(text: text, reference: reference, lines: lines)
    }

    // MARK: The voice

    /// What naming the word does to the voices. Only the voice the word stands for is touched: one with no person for
    /// "someone", or the person a name names. A line the word's place cites but someone else spoke (the owner telling
    /// "someone" something) is left alone.
    enum VoiceChange: Equatable {
        /// Nothing to tag: the word changes in this recap only.
        case none
        /// A voice set aside as mixed: each of its lines here is named on its own and nothing is learned (LT1 `tagLine`).
        case lines(number: Int, lineIDs: [Int64])
        /// A clean voice: named as a whole, so the recap learns it (`assign`).
        case voice(number: Int)
    }

    /// `speakers` are the speakers of the transcript lines the word is about, one per line, by line id.
    static func voiceChange(for reference: Reference, lines: [(lineID: Int64, speaker: ConversationSpeaker?)], to personID: Int64?) -> VoiceChange {
        let held = lines.filter { $0.speaker.map { $0.personID == reference.personID && $0.nonPersonReason == nil } ?? false }
        let numbers = Set(held.compactMap { $0.speaker?.number })
        guard numbers.count == 1, let speaker = held.first?.speaker else { return .none }
        if let personID, speaker.personID == personID { return .none }
        if speaker.personID == nil, !speaker.hasCleanClip, !speaker.spansSeveralVoices {
            return .lines(number: speaker.number, lineIDs: held.map(\.lineID))
        }
        if speaker.offersNaming, speaker.hasCleanClip, !speaker.spansSeveralVoices, !speaker.isOwner { return .voice(number: speaker.number) }
        return .none
    }

    /// The transcript lines (`TranscriptChunk`, times in seconds) a span of wall-clock milliseconds falls on.
    static func overlaps(_ chunk: TranscriptChunk, _ line: VoiceFill.Line) -> Bool {
        chunk.segmentID == line.segmentID && Int64((chunk.start * 1000).rounded()) < line.end && Int64((chunk.end * 1000).rounded()) > line.start
    }

    // MARK: A new person

    /// NAME2: "Add New" in Who Is This? keeps the person even when there is no voice to tag, such as someone mentioned
    /// in the conversation, the owner, or a voice the sheet won't guess at. It keeps an existing person with that name or
    /// alias, or creates a new one. Returns the id only when it creates a person, for Undo.
    /// A person "Add New" made, and the block on their name it lifted (`addPerson` lifts it), so Undo can put it back.
    struct Kept: Equatable {
        let id: Int64
        let unblocked: String?
    }

    static func keepPerson(_ db: Database, database: RecapDatabase, named raw: String) throws -> Kept? {
        // Spaced the way `addPerson` stores it, so an existing person is always found here and never handed back as new
        // (Undo would then remove someone the owner already had).
        let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let existing = try PeopleTopicsStore.person(db, matching: name) {
            try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [existing])
            return nil
        }
        let key = PeopleTopicsStore.key(name)
        let blocked = try Bool.fetchOne(db, sql: "SELECT 1 FROM entity_block WHERE kind='person' AND key=?", arguments: [key]) ?? false
        let id = try PeopleTopicsStore(database: database).addPerson(db, name: name)
        return Kept(id: id, unblocked: blocked ? key : nil)
    }

    /// Undo of `keepPerson`: the person it made goes again, unless something has used them since, and a block it lifted
    /// comes back (release review R5, #1054), so the model cannot bring back someone the owner had removed.
    static func forgetKept(_ db: Database, _ kept: Kept) throws {
        let id = kept.id
        try db.execute(sql: """
            DELETE FROM person WHERE id=? AND is_self=0
              AND NOT EXISTS(SELECT 1 FROM conversation_person WHERE person_id=?)
              AND NOT EXISTS(SELECT 1 FROM speaker_turn WHERE person_id=?)
              AND NOT EXISTS(SELECT 1 FROM item WHERE person_id=?)
            """, arguments: [id, id, id, id])
        guard db.changesCount > 0, let key = kept.unblocked else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO entity_block(kind,key) VALUES('person',?)", arguments: [key])
    }

    // MARK: The words

    /// Undo of a word changed by hand.
    enum TextReceipt: Equatable {
        case line(RecapLineEdit.Receipt)
        case prose(ProseReceipt)
    }

    /// Names the word in its place, in the caller's transaction, unless the place no longer reads `found.text` (the voice
    /// just named filled it in, or anything else changed it). A recap line and the summary change as the owner's own
    /// edits do (`RecapLineEdit`), kept across a rewrite; a section's prose through `editProse`.
    static func name(_ db: Database, database: RecapDatabase, conversationID: Int64, target: Target, found: Found,
                     as pick: Pick, people: [ProcessingStore.NamedPerson],
                     at stamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> TextReceipt? {
        guard try currentText(db, conversationID: conversationID, place: target.place) == found.text else { return nil }
        let changed = replacing(found.text, reference: found.reference, with: pick)
        switch target.place {
        case .point(let uid):
            return try RecapLineEdit.edit(db, database: database, uid: uid, to: changed, at: stamp).map(TextReceipt.line)
        case .gist:
            return try RecapLineEdit.editSummary(db, database: database, conversationID: conversationID, to: changed, at: stamp).map(TextReceipt.line)
        case .prose:
            return try editProse(db, database: database, conversationID: conversationID, target: target, as: pick, people: people, at: stamp)
                .map(TextReceipt.prose)
        }
    }

    static func undo(_ db: Database, database: RecapDatabase, _ receipt: TextReceipt) throws {
        switch receipt {
        case .line(let receipt): try RecapLineEdit.undo(db, database: database, receipt)
        case .prose(let receipt): try undo(db, receipt)
        }
    }

    // MARK: Prose

    /// Undo of a prose edit: the layout as it was.
    struct ProseReceipt: Equatable {
        let conversationID: Int64
        let layout: String
    }

    enum EditError: Error, Equatable { case gone }

    /// The Versions entry a name fix in prose keeps: an owner's edit (`recap_version.source` allows a fixed set).
    static let versionSource = "Edit"

    /// Names one reference in a section's prose, in the caller's transaction. The recap as it was is kept in Versions.
    /// A section written with voice tokens keeps following the voices everywhere else: the change goes into its template
    /// too, at the same spot. Returns nil when nothing changed.
    static func editProse(_ db: Database, database: RecapDatabase, conversationID: Int64, target: Target, as pick: Pick,
                          people: [ProcessingStore.NamedPerson],
                          at stamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> ProseReceipt? {
        guard case .prose(let sectionID) = target.place, let group = groupIndex(sectionID),
              let raw = try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?",
                                            arguments: [String(conversationID)]),
              let layout = RecapLayout.decode(raw), layout.groups.indices.contains(group), let stored = layout.groups[group].body else {
            throw EditError.gone
        }
        let body = SummaryNames.clean(stored)
        let references = references(inProse: body, matcher: SummaryNames.Matcher(people: people))
        guard references.indices.contains(target.index), body[references[target.index].range] == target.word else { throw EditError.gone }
        let reference = references[target.index]
        let changed = replacing(body, reference: reference, with: pick)
        guard changed != body else { return nil }
        var edited = layout.groups[group]
        edited.body = changed
        if let template = edited.bodyTemplate {
            edited.bodyTemplate = try retemplate(db, database: database, conversationID: conversationID, template: template, body: body,
                                                 reference: reference, pick: pick)
        }
        var groups = layout.groups
        groups[group] = edited
        let updated = RecapLayout(groups: groups, auto: layout.auto, notes: layout.notes, signal: layout.signal)
        try RecapVersionStore.saveCurrent(db, conversationID: conversationID, source: versionSource, now: stamp)
        try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                       arguments: [updated.encoded(), String(conversationID)])
        return ProseReceipt(conversationID: conversationID, layout: raw)
    }

    /// The template with the same word named: the plain text there, or the token there (the owner's pick wins at that
    /// spot). nil, so the section stops following the voices, when the template no longer draws the text on screen.
    private static func retemplate(_ db: Database, database: RecapDatabase, conversationID: Int64, template: String, body: String,
                                   reference: Reference, pick: Pick) throws -> String? {
        let names = try VoiceFill.names(db, speakers: SpeakerStore(database: database), conversationID: conversationID,
                                        lines: VoiceFill.lines(in: template))
        let drawn = draw(template, name: names)
        guard drawn.text == body else { return nil }
        let target = NSRange(reference.range, in: body)
        let ns = template as NSString
        let spot: NSRange
        if let token = drawn.tokens.first(where: { $0.drawn == target }) {
            spot = token.template
        } else if let literal = drawn.literals.first(where: { $0.drawn <= target.location && target.location + target.length <= $0.drawn + $0.length }) {
            spot = NSRange(location: literal.template + target.location - literal.drawn, length: target.length)
        } else { return nil }
        // The template with the word as the body has it at that spot, then named the same way.
        let before = ns.substring(to: spot.location)
        let word = String(body[reference.range])
        let probe = before + word + ns.substring(from: spot.location + spot.length)
        let start = (before as NSString).length
        guard let range = Range(NSRange(location: start, length: (word as NSString).length), in: probe) else { return nil }
        return replacing(probe, reference: Reference(range: range, personID: reference.personID, display: reference.display), with: pick)
    }

    /// Undo in the caller's transaction.
    static func undo(_ db: Database, _ receipt: ProseReceipt) throws {
        try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                       arguments: [receipt.layout, String(receipt.conversationID)])
    }
}

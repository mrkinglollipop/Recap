import AppIntents
import Foundation
import GRDB

/// SIRI273-7: "Speaker 2 is Dana" while a recap is open. Siri only works out which voice and which person the
/// owner means; the change itself is Ask's own name_speaker (or correct_speaker / confirm_speaker) card, applied
/// through SiriEdit like every other Siri edit. Voice matching, carry-over to clear matches and Undo are Ask's and
/// the app's, unchanged and on this iPhone. Nothing here touches recap text.
enum SiriSpeakers {
    enum Match: Equatable {
        case found(ConversationSpeaker)
        case refused(String)
    }

    enum Plan: Equatable {
        /// The Ask action and its arguments, the voice's label as the app shows it, and the person's name.
        case ready(action: AskRecapAction, arguments: [String: String], speaker: String, person: String)
        case refused(String)
    }

    /// Lowercased, without accents, punctuation or the unsure "?", so "Dana?" and "dana" compare equal.
    static func key(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        let spaced = String(folded.map { (character: Character) -> Character in character.isLetter || character.isNumber ? character : " " })
        return spaced.split(separator: " ").joined(separator: " ")
    }

    private static let fillers: Set<String> = ["the", "this", "that", "number", "no"]
    private static let cardinals = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
    private static let ordinals = ["first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12]
    /// Words for "the voice that has no name yet", after the fillers are dropped.
    private static let unnamedWords: Set<String> = ["speaker", "voice", "person", "them", "unknown", "unknown speaker", "unknown voice", "unknown person",
                                                    "unnamed speaker", "unnamed voice", "new speaker", "new voice", "other speaker", "other voice", "other person"]

    static func cardinal(_ word: String) -> Int? { Int(word) ?? cardinals[word] }
    static func ordinal(_ word: String) -> Int? {
        if let value = ordinals[word] { return value }
        for suffix in ["st", "nd", "rd", "th"] where word.hasSuffix(suffix) {
            if let value = Int(word.dropLast(2)) { return value }
        }
        return nil
    }
    private static func words(_ wanted: String) -> [String] {
        wanted.split(separator: " ").map(String.init).filter { !fillers.contains($0) }
    }

    /// The speaker's place in the conversation (`ConversationSpeaker.number`, 1-based in order of first appearance):
    /// "Speaker 2", "speaker number two", "the second speaker", "the 2nd voice" or just "2".
    static func number(_ wanted: String) -> Int? {
        let tokens = words(wanted)
        if tokens.count == 1 { return cardinal(tokens[0]) ?? ordinal(tokens[0]) }
        guard tokens.count == 2 else { return nil }
        if tokens[0] == "speaker" { return cardinal(tokens[1]) }
        if ["speaker", "voice", "person", "one"].contains(tokens[1]) { return ordinal(tokens[0]) }
        return nil
    }

    /// A voice with no name and not the owner's: the only kind a position ("Speaker 2") can pick.
    private static func isUnnamed(_ speaker: ConversationSpeaker) -> Bool { speaker.personID == nil && !speaker.isOwner }

    private static func labels(_ speakers: [ConversationSpeaker]) -> String {
        let shown = speakers.prefix(5).map(\.displayLabel)
        return shown.joined(separator: ", ") + (speakers.count > shown.count ? " and others" : "")
    }

    /// The one voice the owner means, among the voices the app offers for naming in this conversation.
    /// Several fits, or none, is a refusal: Siri never guesses which voice to name.
    static func match(_ said: String, among all: [ConversationSpeaker]) -> Match {
        // The app never names a voice marked TV or background, or several voices shown as one (TranscriptTurnHeader).
        let speakers = all.filter { $0.nonPersonReason == nil && !$0.spansSeveralVoices }
        guard !speakers.isEmpty else { return .refused("Recap hasn't found a voice to name in this conversation yet. Nothing changed.") }
        let wanted = key(said)
        guard !wanted.isEmpty else {
            return .refused("Which speaker? Say it the way Recap shows it, like “\(speakers[0].displayLabel)” or “the second speaker”. Nothing changed.")
        }
        func pick(_ found: [ConversationSpeaker]) -> Match? {
            if found.count == 1 { return .found(found[0]) }
            guard found.count > 1 else { return nil }
            return .refused("More than one speaker fits “\(SiriEdit.short(said, 40))”: \(labels(found)). Say which one, like “\(found[0].displayLabel)”. Nothing changed.")
        }
        // 1. The label the app shows: a name, "Me", "Voice 3" or "Speaker 2" (an unsure "Dana?" without its "?").
        if let found = pick(speakers.filter { key($0.displayLabel) == wanted }) { return found }
        // 2. The voice's place in the conversation ("Speaker 2"). The app never shows these numbers on a voice that has
        //    a name, so a place only ever means a voice with no name: a named voice (or the owner's own) is never
        //    re-assigned by position. It must be named by the label the app shows.
        if let place = number(wanted) {
            if let found = pick(speakers.filter { $0.number == place && isUnnamed($0) }) { return found }
            if let named = speakers.first(where: { $0.number == place }) {
                let unnamed = speakers.filter(isUnnamed)
                let hint = unnamed.isEmpty ? "" : " The voices without a name are \(labels(unnamed))."
                return .refused("“\(SiriEdit.short(said, 40))” isn't a voice without a name: it's \(named.displayLabel). Say the name Recap shows on screen for the voice you mean.\(hint) Nothing changed.")
            }
        }
        // 3. The first name of the person a voice is tagged or matched as.
        let first = speakers.filter { speaker in
            guard let name = speaker.personName else { return false }
            return key(name).split(separator: " ").first.map(String.init) == wanted
        }
        if let found = pick(first) { return found }
        // 4. "The speaker" or "the unknown voice": the one voice without a name.
        if unnamedWords.contains(words(wanted).joined(separator: " ")) {
            if let found = pick(speakers.filter(isUnnamed)) { return found }
            return .refused("Every speaker in this conversation already has a name: \(labels(speakers)). Say which one. Nothing changed.")
        }
        return .refused("“\(SiriEdit.short(said, 40))” isn't one of the speakers in this conversation. They're \(labels(speakers)). Nothing changed.")
    }

    /// Read-only: which voice, which person, and which of Ask's speaker actions does what the app would do.
    /// A person already in Recap (chosen, or said by name, or "me") gets correct_speaker, or confirm_speaker when the
    /// voice is that person's automatic match; a new name gets name_speaker, which adds the person.
    static func plan(database: RecapDatabase, conversationID: Int64, speaker said: String,
                     personID: String?, personName: String?, newName: String?) -> Plan {
        do {
            return try database.queue.read { db -> Plan in
                let voices = SpeakerStore(database: database)
                let all = try voices.speakers(db, turns: voices.turns(db, conversationID: conversationID))
                let found: ConversationSpeaker
                switch match(said, among: all) {
                case .refused(let reason): return .refused(reason)
                case .found(let speaker): found = speaker
                }
                guard let turn = found.turnIDs.first else { return .refused(SiriEdit.unavailable) }
                let label = found.displayLabel
                var arguments = ["conversation_id": String(conversationID), "turn_id": String(turn)]
                var existingID: Int64?
                var existingName = ""
                var created: String?
                if let personID {
                    guard let id = Int64(personID) else { return .refused("That person isn't in Recap any more. Nothing changed.") }
                    existingID = id
                    existingName = personName ?? ""
                } else {
                    let name = (newName ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    guard !name.isEmpty else { return .refused("Who is \(label)? Say a name, like “\(label) is Dana”. Nothing changed.") }
                    if ["me", "myself"].contains(key(name)), let me = try Row.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1 LIMIT 1") {
                        let id: Int64 = me["id"]
                        existingID = id
                        existingName = "you"
                    } else if let id = try PeopleTopicsStore.person(db, matching: name) {
                        // Ask's name_speaker refuses a name that is already someone's: that person is meant.
                        existingID = id
                        existingName = try String.fetchOne(db, sql: "SELECT name FROM person WHERE id=?", arguments: [id]) ?? name
                    } else {
                        created = name
                    }
                }
                if let id = existingID {
                    if found.personID == id {
                        // An automatic match ("Dana?") is confirmed, as the app's Yes does; the owner's own tag stays as it is.
                        guard found.assignment == .auto else { return .refused("\(label) is already \(existingName), so nothing changed.") }
                        return .ready(action: .confirmSpeaker, arguments: arguments, speaker: label, person: existingName)
                    }
                    arguments["person_id"] = String(id)
                    return .ready(action: .correctSpeaker, arguments: arguments, speaker: label, person: existingName)
                }
                guard found.personID == nil, let name = created else {
                    return .refused("\(label) already has a name. Say someone who's already in Recap, or rename \(label) in Recap. Nothing changed.")
                }
                arguments["name"] = name
                return .ready(action: .nameSpeaker, arguments: arguments, speaker: label, person: name)
            }
        } catch {
            return .refused(SiriEdit.unavailable)
        }
    }
}

struct NameSpeakerIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Name a Speaker"
    static var description = IntentDescription("Say who a speaker in a conversation is, for example “Speaker 2 is Dana” while its recap is open. Recap tags the voice on this device exactly as tagging it in the app does, including clear matches of that voice elsewhere, and “Undo that” takes the name off again.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Conversation", description: "The conversation the speaker is in: the one on screen when a recap is open.") var conversation: ConversationEntity
    @Parameter(title: "Speaker", description: "The speaker as Recap shows them in this conversation, such as “Voice 3”, “Speaker 2”, “the second speaker”, or the name the voice has now.", requestValueDialog: "Which speaker?") var speaker: String
    @Parameter(title: "Person", description: "Who the speaker is, when they are already in Recap.") var person: PersonEntity?
    @Parameter(title: "New person's name", description: "Who the speaker is, when they aren't in Recap yet. Recap adds a person with this name. Leave it empty when Person is set.") var newName: String?
    let database: RecapDatabase?
    init() { database = nil }
    init(conversation: ConversationEntity, speaker: String, person: PersonEntity? = nil, newName: String? = nil, database: RecapDatabase? = nil) {
        self.database = database; self.conversation = conversation; self.speaker = speaker; self.person = person; self.newName = newName
    }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let query: ConversationEntityQuery = database.map { ConversationEntityQuery(database: $0) } ?? ConversationEntityQuery()
            let live = try await query.entities(for: [conversation.id])
            guard let target = live.first, let conversationID = Int64(target.id) else { return .refused("That conversation isn't in Recap any more.") }
            let said = speaker, personID = person?.id, personName = person?.name, typed = newName
            let planned = await Task.detached { () -> SiriSpeakers.Plan in
                SiriSpeakers.plan(database: store, conversationID: conversationID, speaker: said,
                                  personID: personID, personName: personName, newName: typed)
            }.value
            switch planned {
            case .refused(let reason):
                return .refused(reason)
            case let .ready(action, arguments, label, name):
                let title = SiriEdit.short(target.title)
                return await SiriEdit(database: store).recap(
                    action, arguments: arguments,
                    question: "Siri: " + SiriEdit.short(said) + " is " + SiriEdit.short(name) + " in " + title,
                    summary: "\(label) in “\(title)” is now \(SiriEdit.short(name)).")
            }
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await edit()
        if outcome.isDone, database == nil { await SiriEdit.refresh() }
        return .result(dialog: IntentDialog(stringLiteral: outcome.spoken))
    }
}

import Foundation
import GRDB
import CryptoKit

/// Slice 4 entries in ASK-R. Every argument is local; no provider, export or device calls.
enum AskPeopleAction: String, CaseIterable {
    case add = "add_person", rename = "rename_person", alias = "alias_person", merge = "merge_people"
    case name = "name_speaker", correct = "correct_speaker", confirm = "confirm_speaker", notThem = "reject_speaker"
    case removeClip = "remove_voice_clip", forget = "forget_voice"
    var button: String {
        switch self {
        case .add: return "Add person"
        case .rename: return "Rename"
        case .alias: return "Add alias"
        case .merge: return "Merge people"
        case .name: return "Name speaker"
        case .correct: return "Correct speaker"
        case .confirm: return "Confirm speaker"
        case .notThem: return "Not them"
        case .removeClip: return "Remove clip"
        case .forget: return "Forget voice"
        }
    }
    var fields: [String] {
        switch self {
        case .add: return ["name"]
        case .rename: return ["person_id", "name"]
        case .alias: return ["person_id", "alias"]
        case .merge: return ["keep_id", "remove_id"]
        case .name: return ["conversation_id", "turn_id", "name"]
        case .correct: return ["conversation_id", "turn_id", "person_id"]
        case .confirm, .notThem: return ["conversation_id", "turn_id"]
        case .removeClip: return ["person_id", "turn_id"]
        case .forget: return ["person_id"]
        }
    }
    var definition: ProviderToolDefinition {
        let purpose: String
        switch self {
        case .name: purpose = "Name an unnamed speaker with a new person name."
        case .correct: purpose = "Assign or correct a speaker to an existing person_id (including Me)."
        case .confirm: purpose = "Confirm the speaker's current person match."
        case .notThem: purpose = "Reject a speaker's current match: not me / not them."
        case .alias: purpose = "Append one alias, preserving existing aliases."
        case .merge: purpose = "Merge remove_id into keep_id, including links and learned voices."
        case .removeClip: purpose = "Remove one learned voice sample clip, retaining a counter-example."
        case .forget: purpose = "Forget the learned voice; keep the person and owner labels. Undo retains learned samples locally."
        default: purpose = button + "."
        }
        return .init(name: rawValue, description: purpose + " Read the target first. turn_id is a speaker_turn id in conversation_id, not a displayed speaker number. Propose only; nothing changes until the person taps the card. Local and undoable.", parameters: .object([
            "type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, .object(["type": .string("string")])) })),
            "required": .array(fields.map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
    }
}

struct AskPeoplePlan: Codable {
    var fingerprint: Data
    var changes: [PeopleVoiceActionState.Change] = []
    var tag: SpeakerTagChange?
}

extension AskRecapActions {
    private var people: PeopleTopicsStore { PeopleTopicsStore(database: database, now: now) }
    private var voices: SpeakerStore {
        let store = SpeakerStore(database: database, now: now)
        // A local Ask edit must never enqueue a cloud refresh as a hidden side effect.
        store.processingEnabled = { false }
        return store
    }
    private func person(_ db: Database, _ value: String?) throws -> Row {
        guard let id = value.flatMap(Int64.init), let row = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id=?", arguments: [id]) else {
            throw AskRecapError.reason("This person is no longer available. Ask again with an existing person.")
        }
        return row
    }
    private func speaker(_ db: Database, _ args: [String: String]) throws -> ConversationSpeaker {
        guard let cid = args["conversation_id"].flatMap(Int64.init), let tid = args["turn_id"].flatMap(Int64.init),
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND state!='merged')", arguments: [cid]) == true,
              let found = try voices.speakers(db, turns: voices.turns(db, conversationID: cid)).first(where: { $0.turnIDs.contains(tid) }),
              found.nonPersonReason == nil else {
            throw AskRecapError.reason("This speaker is no longer available. Read the conversation and ask again.")
        }
        return found
    }
    private func cleanName(_ value: String?) throws -> String {
        let name = (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !PeopleTopicsStore.key(name).isEmpty else { throw AskActionError.badArguments }
        return name
    }
    func peoplePlan(_ db: Database, action: AskPeopleAction, arguments a: [String: String]) throws -> (String, AskRecapPlan) {
        guard Set(a.keys) == Set(action.fields) else { throw AskActionError.badArguments }
        var relevant: Set<Int64> = [], targetTurns: Set<Int64> = [], title: String, before: String, after: String
        var voiceAction = false
        switch action {
        case .add:
            let name = try cleanName(a["name"])
            guard try PeopleTopicsStore.person(db, matching: name) == nil else { throw AskRecapError.reason("That name or alias already belongs to a person.") }
            title = name; before = "No person named \(name)"; after = "Add \(name)"
        case .rename, .alias:
            let p = try person(db, a["person_id"]), id: Int64 = p["id"], name: String = p["name"]
            let value = try cleanName(a[action == .rename ? "name" : "alias"])
            if action == .rename, p["is_self"] as Bool { throw PeopleTopicsStore.EditError.isSelf }
            if let other = try PeopleTopicsStore.person(db, matching: value), other != id { throw PeopleTopicsStore.EditError.nameTaken(other) }
            relevant.insert(id); title = "\(name) · person \(id)"
            let aliases = (try? JSONDecoder().decode([String].self, from: Data((p["aliases"] as String).utf8))) ?? []
            before = name + (aliases.isEmpty ? " · no aliases" : " · aliases: " + aliases.joined(separator: ", "))
            after = action == .rename ? "Name: \(value); keep \(name) as an alias" : "Aliases: " + (aliases + [value]).joined(separator: ", ")
        case .merge:
            let kept = try person(db, a["keep_id"]), gone = try person(db, a["remove_id"])
            let keep: Int64 = kept["id"], remove: Int64 = gone["id"]
            guard keep != remove else { throw PeopleTopicsStore.EditError.sameEntity }
            guard !(gone["is_self"] as Bool) else { throw PeopleTopicsStore.EditError.isSelf }
            // A person and a pet cannot be merged: refuse now, so no confirmation is offered for a merge that would fail.
            try ProfileStore.requireSameKind(db, keep, remove)
            relevant.formUnion([keep, remove]); voiceAction = true
            title = "\(gone["name"] as String) → \(kept["name"] as String)"
            before = "Two people · \(remove) and \(keep)"
            after = "Keep \(kept["name"] as String) (\(keep)); move aliases, conversations, follow-ups and learned voices from \(gone["name"] as String) (\(remove))"
        case .name, .correct, .confirm, .notThem:
            let s = try speaker(db, a); voiceAction = true
            if let id = s.personID { relevant.insert(id) }
            targetTurns.formUnion(s.turnIDs)
            title = "Conversation \(a["conversation_id"]!) · voice \(a["turn_id"]!)"
            before = s.displayLabel
            if action == .name {
                guard s.personID == nil else { throw AskRecapError.reason("This speaker already has a name. Use correct_speaker instead.") }
                let name = try cleanName(a["name"])
                guard try PeopleTopicsStore.person(db, matching: name) == nil else { throw AskRecapError.reason("Use correct_speaker with the existing person's id.") }
                after = "Name this voice \(name) across conversations"
            } else if action == .correct {
                let p = try person(db, a["person_id"]); relevant.insert(p["id"])
                // PRF1: a pet has no voice, so no speaker is ever assigned to one.
                guard try !ProfileStore.isPet(db, p["id"]) else { throw AskRecapError.reason("\(p["name"] as String) is a pet, and a pet has no voice.") }
                after = "Assign this voice to \(p["name"] as String) across conversations"
            } else {
                guard s.personID != nil else { throw AskRecapError.reason("This voice has no person match to confirm or reject.") }
                after = action == .confirm ? "Confirm \(s.displayLabel) and learn this voice" : "Not \(s.displayLabel); remove this match and learn the rejection"
            }
        case .removeClip, .forget:
            let p = try person(db, a["person_id"]), id: Int64 = p["id"]
            relevant.insert(id); voiceAction = true; title = "\(p["name"] as String) · person \(id)"
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM voice_sample WHERE profile_id IN (SELECT id FROM voice_profile WHERE person_id=?)", arguments: [id]) ?? 0
            guard count > 0 else { throw AskRecapError.reason("This person has no learned voice samples.") }
            before = "Learned samples: \(count)"
            if action == .removeClip {
                guard let tid = a["turn_id"].flatMap(Int64.init), try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_sample s JOIN voice_profile p ON p.id=s.profile_id JOIN speaker_turn t ON t.id=s.turn_id WHERE p.person_id=? AND t.id=? AND s.kind!='negative' AND t.person_id=? AND t.mixed_clip=0 AND t.suppressed_profile_id IS NULL)", arguments: [id, tid, id]) == true else { throw AskRecapError.reason("This learned clip is no longer available for this person.") }
                targetTurns.insert(tid); title += " · clip \(tid)"; after = "Remove this clip from the voice and learn it is not them"
            } else { after = "Forget all learned voice samples; keep the person and owner labels" }
            after += ". Undo restores the prior samples"
        }
        // Watch only what the card describes: the people it names and the voice turns it targets.
        // Foreground catch-up keeps diarizing other voices and refreshing recaps while the card is
        // on screen; those writes must not refuse the plan. Name/alias collisions are re-validated above.
        typealias S = PeopleVoiceActionState
        let ids = relevant.sorted(), turns = targetTurns.sorted()
        func marks(_ n: Int) -> String { Array(repeating: "?", count: n).joined(separator: ",") }
        var watched = try S.records(db, "person", columns: "id,name,aliases,is_self", keys: ["id"], where: "id IN (\(marks(ids.count)))", ids)
        if voiceAction {
            watched += try S.records(db, "speaker_turn", columns: "*", keys: ["id"], where: "id IN (\(marks(turns.count)))", turns)
            watched += try S.records(db, "voice_rejection", columns: "*", keys: ["turn_id", "person_id"], where: "turn_id IN (\(marks(turns.count)))", turns)
            watched += try S.records(db, "setting", columns: "*", keys: ["key"], where: "key=?", [SpeakerStore.ownerLearningKey])
        } else {
            watched += try S.records(db, "entity_block", columns: "*", keys: ["kind", "key"], where: "kind='person' AND key=?", [PeopleTopicsStore.key(a["name"] ?? a["alias"] ?? "")])
        }
        let change = "Before: \(before)\nAfter: \(after)"
        var plan = AskRecapPlan(arguments: a, conversations: [], settings: [], account: "", estimate: nil, change: change)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        plan.people = AskPeoplePlan(fingerprint: Data(SHA256.hash(data: try encoder.encode(PeopleVoiceActionState(rows: watched)))))
        return (title, plan)
    }
    func applyPeople(_ db: Database, action: AskPeopleAction, plan: inout AskRecapPlan) throws {
        let a = plan.arguments, store = voices
        let before = try PeopleVoiceActionState.capture(db)
        switch action {
        case .add: _ = try people.addPerson(db, name: a["name"]!)
        case .rename: try people.renamePersonForAsk(db, id: Int64(a["person_id"]!)!, to: a["name"]!, speakers: store)
        case .alias:
            let p = try person(db, a["person_id"])
            let aliases = try JSONDecoder().decode([String].self, from: Data((p["aliases"] as String).utf8))
            try people.setPerson(db, id: p["id"], name: nil, aliases: aliases + [a["alias"]!])
        case .merge: try people.mergePeoplePreservingVoices(db, keep: Int64(a["keep_id"]!)!, remove: Int64(a["remove_id"]!)!, speakers: store)
        case .name, .correct, .confirm, .notThem:
            let s = try speaker(db, a)
            plan.people?.tag = try store.assignForAsk(db, s, personID: a["person_id"].flatMap(Int64.init), name: a["name"], reject: action == .notThem)
        case .removeClip:
            let s = ConversationSpeaker(number: 0, turnIDs: [Int64(a["turn_id"]!)!], personID: Int64(a["person_id"]!)!, personName: nil, isOwner: false, assignment: .owner, confidence: 1, seconds: 0, firstStart: 0)
            try store.correct(db, s, to: nil)
        case .forget:
            try store.forgetVoice(db, personID: Int64(a["person_id"]!)!)
            RecapDatabase.checkpointAfterCommit(db)
        }
        plan.people?.changes = before.changes(to: try PeopleVoiceActionState.capture(db))
    }
    func undoPeople(_ db: Database, plan: AskRecapPlan) throws {
        guard let receipt = plan.people else { throw AskActionError.badArguments }
        try people.undoPeopleVoiceAction(db, changes: receipt.changes, speakers: voices)
    }
}

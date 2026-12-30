import Foundation
import GRDB

/// Entries in Ask's action registry. Tools plan; only a card tap applies.
/// New app actions add an entry with a schema, plan, apply and undo here.
enum AskRecapAction: String, CaseIterable, Codable {
    case editRecap = "update_recap", addNote = "add_note", editItem = "update_item", removeItem = "delete_item"
    case addFollowUp = "create_follow_up", editFollowUp = "update_follow_up", removeFollowUp = "delete_follow_up"
    case fixTranscript = "fix_transcript", editPerson = "update_person", editTopics = "set_topics"
    case saveTemplate = "save_recap_template"
    case redo = "redo_recap", separate = "separate_conversation", combine = "combine_conversations"
    case addPerson = "add_person", renamePerson = "rename_person", aliasPerson = "alias_person", mergePeople = "merge_people"
    case nameSpeaker = "name_speaker", correctSpeaker = "correct_speaker", confirmSpeaker = "confirm_speaker", rejectSpeaker = "reject_speaker"
    case removeVoiceClip = "remove_voice_clip", forgetVoice = "forget_voice"
    case createTopic = "create_topic", renameTopic = "rename_topic"
    case pinTopic = "pin_topic", unpinTopic = "unpin_topic", hideTopic = "hide_topic", showTopic = "show_topic"
    case mergeTopics = "merge_topics", deleteTopic = "delete_topic"
    case addTopic = "add_conversation_topic", removeTopic = "remove_conversation_topic", setTopics = "set_conversation_topics"
    case deletePerson = "delete_person"
    // MRGM2: ASKA8 owns delete_file (a confirm card with Undo); ASKA9 keeps the recording and import routes.
    case deleteRecording = "delete_recording", deleteImport = "delete_import"
    var peopleAction: AskPeopleAction? { AskPeopleAction(rawValue: rawValue) }
    var isImmediateEdit: Bool { ClaudeEdits.kinds.contains(rawValue) && !["create_reminder", "create_event", "delete_conversation"].contains(rawValue) }
    var isImmediateOwnerAction: Bool { isImmediateEdit || self == .saveTemplate || self == .separate || self == .combine }
    var editFields: [String]? {
        switch self {
        case .editRecap: return ["conversation_id", "field", "value"]
        case .addNote: return ["conversation_id", "text"]
        case .editItem: return ["item_id", "text"]
        case .removeItem, .removeFollowUp: return ["item_id"]
        case .addFollowUp: return ["conversation_id", "text", "owner", "person_id", "due", "status"]
        case .editFollowUp: return ["item_id", "field", "value"]
        case .fixTranscript: return ["conversation_id", "line", "text"]
        case .editPerson: return ["person_id", "field", "value"]
        case .editTopics: return ["conversation_id", "topic_ids"]
        default: return nil
        }
    }
    /// PRF1: update_person's profile operations (no extra tool: Ask keeps its tool count). The value is a JSON object of strings.
    static let profileFields = ["add_detail", "edit_detail", "remove_detail", "move_detail", "stop_learning"]
    static let profileDescription = " update_person also corrects a person's or pet's profile (read person returns profile details with fact_id): field add_detail with value {\"field\":\"food\",\"value\":\"Salmon kibble\"}; edit_detail {\"fact_id\":\"12\",\"value\":\"Black\"}; remove_detail {\"fact_id\":\"12\"}; move_detail {\"fact_id\":\"12\",\"to_person_id\":\"7\"} when a detail is about someone else; stop_learning {\"field\":\"coffee\"} only when the owner says never to learn that field again. If two people or two details fit, ask which one first."
    var isTopic: Bool { topicFields != nil }
    var topicFields: [String]? {
        switch self {
        case .createTopic: return ["title"]
        case .renameTopic: return ["topic_id", "title"]
        case .pinTopic, .unpinTopic, .hideTopic, .showTopic, .deleteTopic: return ["topic_id"]
        case .mergeTopics: return ["keep_id", "remove_id"]
        case .addTopic, .removeTopic: return ["conversation_id", "topic_id"]
        case .setTopics: return ["conversation_id", "topic_ids"]
        default: return nil
        }
    }
    var deletionRoute: String? {
        switch self {
        case .deleteRecording: return "Recordings"
        case .deleteImport: return "Imports"
        default: return nil
        }
    }
    var button: String { if let peopleAction { return peopleAction.button }; if let route = deletionRoute { return "Open " + route }; if self == .deletePerson { return "Delete person" }; if self == .saveTemplate { return "Save Template" }; return isTopic ? "Confirm" : self == .redo ? "Redo" : self == .separate ? "Split here" : "Combine" }
    var icon: String { if peopleAction != nil { return "person.wave.2" }; if deletionRoute != nil { return "arrow.up.forward.app" }; if self == .deletePerson { return "person.crop.circle.badge.minus" }; if self == .saveTemplate { return "doc.text" }; return isTopic ? "tag" : self == .redo ? "arrow.clockwise" : self == .separate ? "scissors" : "arrow.triangle.merge" }
    var definition: ProviderToolDefinition {
        if let peopleAction { return peopleAction.definition }
        if let fields = editFields {
            return .init(name: rawValue, description: "Apply this owner-requested edit immediately, locally, through Recap's guarded edit path. The result appears as done with Undo; it never queues AI work. Read the current record first. field is title, gist, or summary_sections for update_recap; text for item/follow-up; name or aliases for update_person. summary_sections and aliases values are JSON arrays; topic_ids is comma-separated numeric ids." + (self == .editPerson ? Self.profileDescription : ""), parameters: .object([
                "type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, .object(["type": .string("string")])) })),
                "required": .array(fields.map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
        }
        let fields: [String]
        let description: String
        if let fields = topicFields {
            return .init(name: rawValue, description: "Propose \(rawValue.replacingOccurrences(of: "_", with: " ")). Local only; nothing changes until Confirm is tapped. Read topics first; use numeric topic and conversation ids. topic_ids is a comma-separated list of numeric ids, empty to clear all. Create includes matching past conversations. Hide also unpins. Delete keeps conversations. Undo restores prior topic state and memberships.", parameters: .object([
                "type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, .object(["type": .string("string")])) })),
                "required": .array(fields.map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
        }
        switch self {
        case .deletePerson:
            fields = ["person_id"]
            description = "Propose deleting one person by id. Before confirmation show their name, aliases and affected links. Conversations remain; labels and learned voice are removed. Nothing changes until Delete person is tapped; retained local state supports undo. Never delete Me."
        case .deleteRecording, .deleteImport:
            fields = [self == .deleteRecording ? "conversation_id" : self == .deleteImport ? "import_id" : "file_id"]
            description = "Open the owner's \(deletionRoute!) screen to review deletion. Never delete through Ask, never claim it is deleted, and never offer undo: retained-byte undo is unavailable. Use the target id or uid."
        case .saveTemplate:
            fields = ["uid", "name", "outline"]
            description = "Save a recap template immediately through the owner's guarded action path, with Undo. For create use empty uid; for edit use the stable uid from recap_template (SQL can read it). Defaults are default-conversation and default-day; keep their names. Supply owner-authored formatting only, never fill from transcript excerpts automatically. Name: 40 Unicode scalars. Outline: nonempty, 400 scalars, 512 UTF-8 bytes, up to five headings of 40 scalars separated by newlines or ·. Read the current value first. This changes future recaps only; it never regenerates recaps, changes a default when creating, or attaches a rule."
        case .redo:
            fields = ["conversation_id"]
            description = "Propose redoing one recap, even if current. conversation_id is its id; for all of a local day use day:YYYY-MM-DD. Never use everything. Paid Claude work; nothing queues until the owner taps Redo."
        case .separate:
            fields = ["conversation_id", "line"]
            description = "Separate a conversation immediately before the one-based transcript line through the owner's guarded action path, with Undo. Read the transcript first. If unsure ask one question. After it is done, explain the time, words, gap, speakers and place."
        case .combine:
            fields = ["a", "b"]
            description = "Combine two conversation ids immediately using the owner's guarded Combine action, with Undo, including intervening conversations. Read both first. After it is done, explain that intervening conversations were joined."
        default: preconditionFailure("People and topic schemas are handled above")
        }
        return .init(name: rawValue, description: description, parameters: .object([
            "type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, .object(["type": .string("string")])) })),
            "required": .array(fields.map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
    }
}

struct AskRecapPlan: Codable {
    struct Conversation: Codable, Equatable {
        let id: Int64
        let revision: Int64
        let start: Int64
        let end: Int64
    }
    var arguments: [String: String]
    var conversations: [Conversation]
    var settings: [String]
    var account: String
    var estimate: Int64?
    var change: String
    var generations: [String] = []
    var operation: Int64?
    var results: [Int64] = []
    var undo: [ClaudeEditUndo] = []
    var runIDs: [Int64] = []
    var people: AskPeoplePlan?
    var personDeletion: PeopleTopicsStore.PersonDeletion?
    /// PRF1: the exact Undo of a profile correction made through update_person.
    var profile: ProfileStore.Receipt?
    static func cost(_ estimate: Int64?) -> String {
        estimate.map { "about " + String(format: $0 > 0 && $0 < 10_000 ? "$%.4f" : "$%.2f", Double($0) / 1_000_000) } ?? "cost estimate unavailable"
    }
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }
}

enum AskRecapError: LocalizedError {
    case reason(String)
    var errorDescription: String? { if case .reason(let text) = self { return text }; return nil }
}

struct AskRecapActions {
    let database: RecapDatabase
    var defaults: AccountSettings = .standard
    var keys: any ProviderKeyStoring = KeyStore()
    var onDeviceOnly: () -> Bool = { AccountSettings.standard.bool(forKey: "processing.onDeviceOnly") }
    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    var settings: ConversationBuilder.JobSettings { .current(defaults: defaults) }
    /// The account list recaps are sent with now: Claude, or OpenAI when a ChatGPT model is chosen (GPT1).
    private var accounts: ClaudeAccounts { ClaudeAccounts(defaults: defaults, keys: keys, vendor: AIPreferences.vendor(defaults, keys: keys)) }
    var context: ImproveContext { .init(settings: settings, threshold: SpendThreshold(defaults: defaults).microUSD, timeZone: .autoupdatingCurrent, batchUsable: false) }
    private func available() throws {
        guard !onDeviceOnly() else { throw AskRecapError.reason("Redo needs cloud processing; On-device only is on.") }
        let accounts = self.accounts
        guard try keys.containsAccountKey(account: accounts.active, vendor: accounts.vendor) else {
            throw AskRecapError.reason("Add \(accounts.vendor == .openai ? "an OpenAI" : accounts.vendor == .google ? "a Gemini" : "a Claude") key for the active account to redo this recap.")
        }
    }
    private func scope(_ arguments: [String: String]) throws -> ImproveScope {
        let value = arguments["conversation_id"] ?? ""
        if value.hasPrefix("day:") {
            let key = String(value.dropFirst(4))
            guard AskActionStore.date(key + "T12:00") != nil else { throw AskRecapError.reason("Choose a local day in YYYY-MM-DD form.") }
            return .day(key)
        }
        guard let id = Int64(value) else { throw AskRecapError.reason("Choose one conversation or one local day.") }
        return .conversation(id)
    }
    private func conversation(_ db: Database, _ id: Int64) throws -> AskRecapPlan.Conversation {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM conversation c WHERE id=? AND state='closed' AND \(ConversationOperations.shownSQL)", arguments: [id]) else { throw AskRecapError.reason("This conversation is unavailable or still recording.") }
        return .init(id: id, revision: row["transcript_rev"], start: row["start_time"], end: row["end_time"])
    }
    private func title(_ db: Database, _ id: Int64) throws -> String {
        try String.fetchOne(db, sql: "SELECT json_extract(body,'$.title') FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]) ?? "Conversation \(id)"
    }
    func plan(_ db: Database, action: AskRecapAction, arguments: [String: String]) throws -> (String, AskRecapPlan) {
        if let peopleAction = action.peopleAction { return try peoplePlan(db, action: peopleAction, arguments: arguments) }
        if action == .deletePerson {
            guard let id = arguments["person_id"].flatMap(Int64.init) else { throw AskActionError.badArguments }
            guard try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM ask_action
                  WHERE kind='delete_person' AND state='proposed'
                    AND json_extract(target,'$.arguments.person_id')=?)
                """, arguments: [String(id)]) == true else {
                throw AskRecapError.reason("Deletion is already waiting for confirmation for this person.")
            }
            let deletion = try PeopleTopicsStore.planPersonDeletion(db, id: id)
            let row = try Row.fetchOne(db, sql: "SELECT aliases FROM person WHERE id=?", arguments: [id])!
            let links = deletion.records.filter { $0.table == "conversation_person" }.count
            let change = "Before: \(deletion.name) · aliases \(row["aliases"] as String) · \(links) conversation links. After: person, links and learned voice removed; conversations and recordings stay. Undo restores the prior local state. No cost."
            var plan = AskRecapPlan(arguments: arguments, conversations: [], settings: [], account: "", estimate: nil, change: change)
            plan.personDeletion = deletion
            guard try JSONEncoder().encode(plan).count <= 1_048_576 else {
                throw AskRecapError.reason("This deletion has too much data for a safe undo receipt. Delete this person from People instead.")
            }
            return (deletion.name, plan)
        }
        if let route = action.deletionRoute {
            let target = arguments.values.first ?? ""
            guard !target.isEmpty else { throw AskActionError.badArguments }
            return (route + " · " + target, .init(arguments: arguments, conversations: [], settings: [], account: "", estimate: nil,
                change: "Before: content remains on this iPhone. After: open \(route) to review deletion. Ask deletes nothing; undo is unavailable for purges."))
        }
        var ids: [Int64] = [], estimate: Int64?, change: String, title: String
        if action == .redo {
            try available()
            let scope = try scope(arguments)
            // Keep Improve's estimate and scope semantics. Explicit asks also include current recaps.
            let improve = try Improve.plan(db, scope: scope, context: context, now: now(), force: true)
            switch scope {
            case .conversation(let id): ids = [id]
            case .conversations(let list): ids = list
            case .day(let day): ids = try Int64.fetchAll(db, sql: "SELECT id FROM conversation c WHERE day=? AND state='closed' AND \(ConversationOperations.shownSQL) ORDER BY id", arguments: [day])
            case .everything: throw AskRecapError.reason("Choose one conversation or one local day.")
            }
            guard !ids.isEmpty else { throw AskRecapError.reason("There are no finished recaps on that day.") }
            let perJob = try SpendEstimate.perJob(db, provider: settings.provider, model: settings.model, batch: false, price: context.price)
            estimate = improve.route == "live" && improve.conversations == ids ? improve.estimateMicroUSD : perJob.map { $0 * Int64(ids.count) }
            title = ids.count == 1 ? try self.title(db, ids[0]) : "Recaps for " + String((arguments["conversation_id"] ?? "").dropFirst(4))
            change = ids.count == 1 ? "Redo this recap" : "Redo \(ids.count) recaps"
            change += " · " + AskRecapPlan.cost(estimate)
            change += " · Claude"
        } else if action == .separate {
            guard let id = arguments["conversation_id"].flatMap(Int64.init), let line = arguments["line"].flatMap(Int.init) else { throw AskActionError.badArguments }
            _ = try ConversationOperations.conversation(db, id)
            let lines = try ConversationTranscript.read(db, conversationID: id, store: ProcessingStore(database: database))?.lines ?? []
            guard line > 1, line <= lines.count else { throw AskRecapError.reason("Choose a line after the first transcript line.") }
            let source = lines[line - 1]
            guard lines.prefix(line - 1).allSatisfy({ $0.endTime <= source.startTime && $0.startTime < source.startTime }) else { throw ConversationOperations.OperationError.overlappingLines }
            ids = [id]; title = try self.title(db, id)
            let time = Date(timeIntervalSince1970: Double(source.startTime) / 1000).formatted(date: .omitted, time: .shortened)
            let gap = max(0, source.startTime - lines[line - 2].endTime) / 1000
            change = "Split at \(time), before “\(source.text)” · \(gap) s gap" + (source.speaker.map { " · " + $0 } ?? "") + ". Redo both recaps."
        } else {
            guard let a = arguments["a"].flatMap(Int64.init), let b = arguments["b"].flatMap(Int64.init), a != b else { throw AskActionError.badArguments }
            let left = try ConversationOperations.conversation(db, a), right = try ConversationOperations.conversation(db, b)
            let start = min(left["start_time"] as Int64, right["start_time"] as Int64), end = max(left["end_time"] as Int64, right["end_time"] as Int64)
            ids = try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE import_id IS NULL AND state!='merged' AND start_time>=? AND end_time<=? ORDER BY start_time", arguments: [start, end])
            title = try self.title(db, a) + " + " + self.title(db, b)
            change = "Combine \(ids.count) conversations, including any talks between them. Redo the combined recap."
        }
        if action != .redo {
            // Combine and Separate write with the first-recap model.
            let processing = ConversationBuilder.JobSettings.current(defaults: defaults).firstRecapSettings
            estimate = try SpendEstimate.perJob(db, provider: processing.provider, model: processing.model, batch: false, price: context.price).map { $0 * (action == .separate ? 2 : 1) }
            change += " · " + AskRecapPlan.cost(estimate)
        }
        let conversations = try ids.map { try conversation(db, $0) }
        if action == .redo {
            for id in ids {
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job WHERE kind='extract' AND target=? AND desired=1 AND state IN ('queued','held','sending','batched','received'))", arguments: [String(id)]) != true else { throw AskRecapError.reason("This recap is already processing. Wait for it to finish, then ask again.") }
            }
        }
        let s = settings
        return (title, .init(arguments: arguments, conversations: conversations, settings: [s.provider,s.model,s.effort,String(s.promptVersion),String(s.schemaVersion)], account: accounts.active, estimate: estimate, change: change))
    }
    func propose(_ action: AskRecapAction, arguments: [String: String], exchangeID: Int64, exchangeUID: String) throws -> String {
        let uid = try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
            if action.isImmediateEdit { return try applyEdit(db, action: action, arguments: arguments, exchangeID: exchangeID) }
            if action.isTopic { return try AskTopicActions(database: database).propose(db, action: action, arguments: arguments, exchangeID: exchangeID) }
            if action == .saveTemplate { return try proposeTemplate(db, arguments: arguments, exchangeID: exchangeID) }
            let (title, plan) = try plan(db, action: action, arguments: arguments)
            let uid = UUID().uuidString
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)", arguments: [uid, exchangeID, action.rawValue, title, try plan.encoded, plan.change])
            return uid
        }
        if action.isImmediateOwnerAction && !action.isImmediateEdit {
            do { try apply(uid: uid) }
            catch {
                let reason = error.localizedDescription.components(separatedBy: .newlines).first ?? "This action could not be completed."
                try database.queue.write { try $0.execute(sql: "UPDATE ask_action SET state='cancelled',detail=?,target='{}' WHERE uid=? AND state='proposed'", arguments: [reason, uid]) }
                throw AskRecapError.reason(reason)
            }
        }
        return uid
    }
    private func applyEdit(_ db: Database, action: AskRecapAction, arguments: [String:String], exchangeID: Int64) throws -> String {
        // A commitment records what was said, with no open or done state.
        if action == .editFollowUp, arguments["field"] == "status" {
            throw AskRecapError.reason("Recap keeps no open or done state for commitments. To track one, make it a reminder.")
        }
        if action == .editPerson, let field = arguments["field"], AskRecapAction.profileFields.contains(field) {
            return try applyProfileEdit(db, field: field, arguments: arguments, exchangeID: exchangeID)
        }
        func json(_ value: String) throws -> ClaudeJSON {
            guard let data = value.data(using:.utf8), let decoded = try? JSONDecoder().decode(ClaudeJSON.self,from:data) else { throw AskRecapError.reason("Use valid JSON for this value.") }
            return decoded
        }
        var payload = ClaudeFeedPayload(), changes: [String:ClaudeJSON] = [:]
        payload.conversation_id = arguments["conversation_id"]
        payload.id = arguments["item_id"] ?? arguments["person_id"]
        payload.text = arguments["text"]
        if action == .editItem, let text = arguments["text"] { changes["text"] = .string(text) }
        if let field = arguments["field"], let value = arguments["value"] {
            let structured = ["summary_sections","aliases"].contains(field)
            changes[field] = structured ? try json(value) : .string(value)
        }
        if action == .addFollowUp {
            payload.owner=arguments["owner"]?.isEmpty == false ? arguments["owner"] : nil
            payload.person=arguments["person_id"]?.isEmpty == false ? arguments["person_id"] : nil
            payload.due=arguments["due"]?.isEmpty == false ? arguments["due"] : nil
        }
        if action == .editFollowUp, arguments["field"] == "owner", arguments["value"]?.isEmpty == true { changes["owner"] = .null }
        if action == .fixTranscript {
            payload.idx = arguments["line"].flatMap(Int.init).map { $0 - 1 }
            if let cid = arguments["conversation_id"].flatMap(Int64.init), let idx = payload.idx,
               let conversation = try Row.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [cid]),
               let lines = try ConversationTranscript.read(db, conversationID: cid, store: ProcessingStore(database: database))?.lines,
               lines.indices.contains(idx) {
                let line = lines[idx], start: Int64 = conversation["start_time"]
                payload.anchor = .init(start_ms: max(0, line.startTime - start), text: SpeakerLabels.splitLabel(line.text)?.rest ?? line.text)
            }
        }
        if action == .editTopics { payload.topic_ids = (arguments["topic_ids"] ?? "").split(separator:",").map { $0.trimmingCharacters(in:.whitespaces) } }
        if !changes.isEmpty { payload.changes = changes }
        let uid=UUID().uuidString, item=ClaudeFeedItem(id:0,kind:action.rawValue,payload:payload)
        let stamp = Int64(Date().timeIntervalSince1970*1000)
        let undo = try ClaudeEdits.apply(item,key:uid,db:db,database:database,at:stamp)
        try ClaudeEdits.journal(db,key:uid,item:item,at:stamp)
        var plan=AskRecapPlan(arguments:arguments,conversations:[],settings:[],account:"",estimate:nil,change:"Applied locally · No AI call")
        plan.undo=[undo]; if let id=undo.conversationID { plan.results=[id] }
        try db.execute(sql:"INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail,state) VALUES(?,?,?,?,?,?,'added')",arguments:[uid,exchangeID,action.rawValue,action.rawValue.replacingOccurrences(of:"_",with:" ").capitalized,try plan.encoded,"Done · Undo available"])
        return uid
    }
    /// PRF1: apply the same store operations as the person page at once with Undo.
    /// The detail must already belong to the named person.
    private func applyProfileEdit(_ db: Database, field: String, arguments: [String: String], exchangeID: Int64) throws -> String {
        guard let personID = arguments["person_id"].flatMap(Int64.init),
              let name = try String.fetchOne(db, sql: "SELECT name FROM person WHERE id=?", arguments: [personID]) else {
            throw AskRecapError.reason("This person is no longer available. Ask again with an existing person.")
        }
        guard let data = arguments["value"]?.data(using: .utf8), let value = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw AskRecapError.reason("For \(field), value is a JSON object of strings, like {\"fact_id\":\"12\"}.")
        }
        let profiles = ProfileStore(database: database, now: now)
        func detail() throws -> ProfileStore.Fact {
            guard let id = value["fact_id"].flatMap(Int64.init),
                  let found = try ProfileStore.facts(db, person: personID).first(where: { $0.id == id }) else {
                throw AskRecapError.reason("\(name) has no such detail now. Read the person and ask again.")
            }
            return found
        }
        let receipt: ProfileStore.Receipt, done: String
        do {
            switch field {
            case "add_detail":
                receipt = try profiles.addOwnerFact(db, person: personID, field: value["field"] ?? "", value: value["value"] ?? "")
                done = "Added to \(name)"
            case "edit_detail":
                let fact = try detail()
                receipt = try profiles.editFact(db, id: fact.id, value: value["value"] ?? "")
                done = "\(ProfileStore.label(fact.field)) updated"
            case "remove_detail":
                let fact = try detail()
                receipt = try profiles.removeFact(db, id: fact.id)
                done = "\(ProfileStore.label(fact.field)) removed"
            case "move_detail":
                let fact = try detail()
                guard let target = value["to_person_id"].flatMap(Int64.init),
                      let targetName = try String.fetchOne(db, sql: "SELECT name FROM person WHERE id=?", arguments: [target]) else {
                    throw AskRecapError.reason("Choose an existing person to move this detail to.")
                }
                receipt = try profiles.moveFact(db, id: fact.id, to: target)
                done = "Moved to \(targetName)"
            default:
                let key = ProfileStore.fieldKey(value["field"] ?? "")
                receipt = try profiles.stopLearning(db, person: personID, field: key)
                done = "Won’t learn \(ProfileStore.label(key)) again"
            }
        } catch let error as ProfileStore.ProfileError {
            switch error {
            case .emptyValue: throw AskRecapError.reason("Give the detail a field and a value.")
            case .sameEntity: throw AskRecapError.reason("That detail is already on this person.")
            default: throw AskRecapError.reason("This detail changed. Read the person and ask again.")
            }
        }
        var plan = AskRecapPlan(arguments: arguments, conversations: [], settings: [], account: "", estimate: nil, change: done + " · Applied locally · No AI call")
        plan.profile = receipt
        let uid = UUID().uuidString
        try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail,state) VALUES(?,?,?,?,?,?,'added')",
                       arguments: [uid, exchangeID, AskRecapAction.editPerson.rawValue, done, try plan.encoded, "Done · Undo available"])
        return uid
    }
    private func decode(_ action: AskAction) throws -> AskRecapPlan { try JSONDecoder().decode(AskRecapPlan.self, from: Data(action.target.utf8)) }
    private func save(_ db: Database, _ action: AskAction, plan: AskRecapPlan, state: String, detail: String) throws {
        try db.execute(sql: "UPDATE ask_action SET target=?,state=?,detail=? WHERE uid=?", arguments: [try plan.encoded, state, detail, action.uid])
    }
    private var operations: ConversationOperations { ConversationOperations(store: ProcessingStore(database: database), settings: { .current(defaults: defaults) }, now: now) }
    private func peopleVoiceTransaction<T>(uid: String, _ edit: (Database) throws -> T) throws -> T {
        let isPeople = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT kind FROM ask_action WHERE uid=?", arguments: [uid])
                .flatMap(AskRecapAction.init(rawValue:))?.peopleAction != nil
        }
        if isPeople { return try VoiceEditTransaction.run(database: database, edit) }
        return try database.queue.write(edit)
    }
    func apply(uid: String) throws {
        // Cloud stage 1: Forget voice and Delete person remove enrollment recordings, which queues their forgets. The
        // engine is woken once the transaction has returned, so on the voice-edit snapshot path it sees the live write.
        var removesRecordings = false
        try peopleVoiceTransaction(uid: uid) { db in
            removesRecordings = false
            guard let current = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=? AND state='proposed'", arguments: [uid]), let action = AskRecapAction(rawValue: current.kind) else { return }
            if action.isTopic { try AskTopicActions(database: database).apply(db, current); return }
            guard action.deletionRoute == nil else { return }
            if action == .saveTemplate { try applyTemplate(db, current); return }
            var shown = try decode(current)
            if let peopleAction = action.peopleAction {
                let (_, fresh) = try peoplePlan(db, action: peopleAction, arguments: shown.arguments)
                guard fresh.people?.fingerprint == shown.people?.fingerprint, fresh.change == shown.change else {
                    throw AskRecapError.reason("This person or voice changed since the plan. Nothing changed. Ask again to review a fresh plan.")
                }
                try applyPeople(db, action: peopleAction, plan: &shown)
                try save(db, current, plan: shown, state: "added", detail: shown.change + "\nApplied · Undo available")
                removesRecordings = peopleAction == .forget
                return
            }
            if action == .deletePerson {
                guard var receipt = shown.personDeletion else { throw AskActionError.badArguments }
                try PeopleTopicsStore(database: database).applyPersonDeletion(db, plan: &receipt)
                shown.personDeletion = receipt
                try save(db, current, plan: shown, state: "added", detail: "Deleted person. Conversations and recordings kept.")
                removesRecordings = true
                return
            }
            let (title, fresh) = try plan(db, action: action, arguments: shown.arguments)
            // `change` carries the shown cost; a rolling-average drift the card cannot show is not a new plan.
            guard fresh.conversations == shown.conversations, fresh.change == shown.change, action != .redo || (fresh.settings == shown.settings && fresh.account == shown.account) else {
                try save(db, current, plan: fresh, state: "proposed", detail: "Plan changed. Review and confirm again. " + fresh.change)
                try db.execute(sql: "UPDATE ask_action SET title=? WHERE uid=?", arguments: [title, uid]); return
            }
            if action == .redo {
                for conversation in shown.conversations {
                    shown.undo.append(try snapshot(db, conversation: conversation))
                    let id = conversation.id
                    let key = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: conversation.revision, settings: settings)
                    // Preserve completed receipts and run.job_id; free the canonical keys for this explicit run.
                    if let generation = try String.fetchOne(db, sql: "SELECT generation FROM job WHERE job_key=?", arguments: [key.key]) {
                        let suffix = ":before-ask:" + uid
                        try db.execute(sql: "UPDATE job SET job_key=job_key || ?,generation=generation || ?,desired=0 WHERE generation=?", arguments: [suffix, suffix, generation])
                        try db.execute(sql: "UPDATE improve_member SET generation=generation || ? WHERE generation=?", arguments: [suffix, generation])
                        for previous in try AskAction.fetchAll(db, sql: "SELECT * FROM ask_action WHERE kind='redo_recap' AND state!='cancelled' AND uid!=?", arguments: [uid]) {
                            var value = try decode(previous)
                            if value.generations.contains(generation) {
                                value.generations = value.generations.map { $0 == generation ? $0 + suffix : $0 }
                                try save(db, previous, plan: value, state: previous.state, detail: previous.detail)
                            }
                        }
                    }
                    // Explicit redo: forced past SO-F's "already current" filter (the canonical key was freed above).
                    let plan = try Improve.plan(db, scope: .conversation(id), context: context, now: now(), force: true)
                    try Improve.queue(db, plan: plan, confirmations: [.count], context: context, now: now(), force: true)
                    try db.execute(sql: "UPDATE job SET reason='ask',route='live' WHERE generation=?", arguments: [key.generation])
                    shown.generations.append(key.generation)
                    if let run = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM improve_run") { shown.runIDs.append(run) }
                }
                if case .day = try scope(shown.arguments) {
                    let rollup = try Improve.plan(db, scope: scope(shown.arguments), context: context, now: now(), force: true)
                    try Improve.queue(db, plan: rollup, confirmations: [.count], context: context, now: now(), force: true)
                    if let run = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM improve_run") { shown.runIDs.append(run) }
                }
                shown.results = shown.conversations.map(\.id)
                try save(db, current, plan: shown, state: "running", detail: "Queued for redo")
            } else {
                let token: ConversationOperations.UndoToken
                // Same owner operations, sharing the card receipt transaction.
                token = try action == .separate ? operations.separate(db, Int64(shown.arguments["conversation_id"]!)!, at: Int(shown.arguments["line"]!)!) : operations.combineAny(db, Int64(shown.arguments["a"]!)!, Int64(shown.arguments["b"]!)!)
                shown.operation = token.id
                let start = shown.conversations.map(\.start).min()!, end = shown.conversations.map(\.end).max()!
                shown.results = try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE import_id IS NULL AND state!='merged' AND end_time>=? AND start_time<=? ORDER BY start_time", arguments: [start, end])
                try save(db, current, plan: shown, state: "added", detail: action == .separate ? "Separated" : "Combined")
            }
        }
        if removesRecordings { ServerProcessingEngine.current?.forgetQueued() }
    }
    func undo(uid: String) throws {
        try peopleVoiceTransaction(uid: uid) { db in
            guard let current = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=? AND state IN ('running','added','failed')", arguments: [uid]), let action = AskRecapAction(rawValue: current.kind) else { return }
            if action.isTopic { try AskTopicActions(database: database).undo(db, current); return }
            if action == .saveTemplate { try undoTemplate(db, current); return }
            let plan = try decode(current)
            if action.isImmediateEdit, let receipt = plan.profile {
                do {
                    try ProfileStore(database: database, now: now).undo(db, receipt)
                    try save(db, current, plan: plan, state: "undone", detail: "Undone")
                } catch ProfileStore.ProfileError.changed {
                    try save(db, current, plan: plan, state: "added", detail: "You changed this after Claude did, so Recap left it as you made it.")
                }
                return
            }
            if action.isImmediateEdit {
                guard let receipt=plan.undo.first else { return }
                do {
                    _ = try ClaudeEdits.undo(receipt,kind:action.rawValue,key:current.uid,db:db,database:database)
                    try save(db,current,plan:plan,state:"undone",detail:"Undone")
                } catch let rejection as ClaudeFeedRejection {
                    try save(db,current,plan:plan,state:"added",detail:rejection.reason)
                }
                return
            }
            if action == .deletePerson {
                guard let receipt = plan.personDeletion else { return }
                try PeopleTopicsStore(database: database).undoPersonDeletion(db, plan: receipt)
                try save(db, current, plan: plan, state: "undone", detail: "Person restored")
                return
            }
            if action.peopleAction != nil { try undoPeople(db, plan: plan) }
            else if action == .redo {
                for run in plan.runIDs { _ = try Improve.cancel(db, run: run, now: now()) }
                for generation in plan.generations {
                    try db.execute(sql: "UPDATE job SET desired=0 WHERE generation=?", arguments: [generation])
                    try ExtractionJobs.supersedeUnsent(db, where: "generation=?", arguments: [generation], now: now())
                }
                for snapshot in plan.undo { for statement in snapshot.statements { try statement.run(db) }; if let day = snapshot.day { try ProcessingStore(database: database).bumpScopes(db, day: day) } }
            } else if let id = plan.operation { try operations.undo(db, .init(id: id)) }
            else { return }
            try save(db, current, plan: plan, state: "undone", detail: "Undone" + (action == .redo ? ". Calls already sent may still be charged." : ""))
        }
    }
    func refresh() throws {
        // VT1: Ask's reload runs this on the main actor. Look first, so it never waits for the writer
        // (a voice edit holds it for its whole run) when no redo is running.
        guard try database.queue.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM ask_action WHERE kind='redo_recap' AND state='running')") }) == true else { return }
        try database.queue.write { db in
            for current in try AskAction.fetchAll(db, sql: "SELECT * FROM ask_action WHERE kind='redo_recap' AND state='running'") {
                let plan = try decode(current)
                var done = 0, failed = false
                for generation in plan.generations {
                    let rows = try String.fetchAll(db, sql: "SELECT state FROM job WHERE generation=? AND part<=parts", arguments: [generation])
                    if !rows.isEmpty && rows.allSatisfy({ $0 == "done" }) { done += 1 }
                    if rows.isEmpty || rows.contains(where: { ["failed", "superseded"].contains($0) }) { failed = true }
                }
                let state = failed ? "failed" : done == plan.generations.count ? "added" : "running"
                let detail = failed ? "Redo could not finish. Undo or ask to try again." : "\(done)/\(plan.generations.count) recaps redone"
                if current.state != state || current.detail != detail { try save(db, current, plan: plan, state: state, detail: detail) }
            }
        }
    }
    func results(_ action: AskAction) -> [Int64] { (try? decode(action).results) ?? [] }
    private func snapshot(_ db: Database, conversation: AskRecapPlan.Conversation) throws -> ClaudeEditUndo {
        let id = conversation.id, value: [ClaudeJSON] = [.number(Double(conversation.id))]
        var undo = ClaudeEditUndo(conversationID: id, day: try String.fetchOne(db, sql: "SELECT day FROM conversation WHERE id=?", arguments: [id]))
        // Restore generated content with the same local snapshot primitive as existing app undo.
        for (table, filter, values, clear) in [
            ("person", "id IN (SELECT person_id FROM conversation_person WHERE conversation_id=? UNION SELECT person_id FROM item WHERE conversation_id=?)", value + value, false),
            ("thread", "id IN (SELECT thread_id FROM conversation_thread WHERE conversation_id=? UNION SELECT thread_id FROM item WHERE conversation_id=?)", value + value, false),
            ("item", "conversation_id=?", value, true),
            ("item_source", "item_id IN (SELECT id FROM item WHERE conversation_id=?)", value, true),
            ("conversation_person", "conversation_id=?", value, true),
            ("conversation_thread", "conversation_id=?", value, true),
            ("summary", "scope='conversation' AND scope_key=?", [.string(String(id))], true)
        ] { try undo.save(db, table: table, filter: filter, values: values, clear: clear) }
        // Empty baseline entity sets do not mean delete newly linked shared entities.
        undo.statements.removeAll { $0.sql.hasPrefix("DELETE FROM person ") || $0.sql.hasPrefix("DELETE FROM thread ") }
        for row in try Row.fetchAll(db, sql: "SELECT i.* FROM item_input i JOIN item t ON t.id=i.item_id WHERE t.conversation_id=?", arguments: [id]) {
            undo.statements.append(.init(sql: "INSERT INTO item_input(item_id,start_time,end_time,unknown) VALUES(?,?,?,?)", values: try ["item_id", "start_time", "end_time", "unknown"].map { try ClaudeJSON(row[$0] as DatabaseValue) }))
        }
        let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM conversation WHERE id=?", arguments: [id])
        undo.statements.append(.init(sql: "UPDATE conversation SET run_id=? WHERE id=?", values: [run.map { .number(Double($0)) } ?? .null, value[0]]))
        return undo
    }
}

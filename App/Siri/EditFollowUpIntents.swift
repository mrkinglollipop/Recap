import AppIntents

struct CreateFollowUpIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Add Follow-up"
    static var description = IntentDescription("Add a follow-up you promised in a recorded conversation, in your own words. Recap has no done state for follow-ups, and “Undo that” removes it.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Conversation", description: "The conversation the promise belongs to.") var conversation: ConversationEntity
    @Parameter(title: "Follow-up", description: "What you promised, in your own words.", requestValueDialog: "What did you promise?") var text: String
    @Parameter(title: "Person", description: "The person you promised it to, if there is one.") var person: PersonEntity?
    let database: RecapDatabase?
    init() { database = nil }
    init(conversation: ConversationEntity, text: String, person: PersonEntity? = nil, database: RecapDatabase? = nil) {
        self.database = database; self.conversation = conversation; self.text = text; self.person = person
    }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return .refused("The follow-up was empty, so nothing changed.") }
            let query: ConversationEntityQuery = database.map { ConversationEntityQuery(database: $0) } ?? ConversationEntityQuery()
            let live = try await query.entities(for: [conversation.id])
            guard let target = live.first else { return .refused("That conversation isn't in Recap any more.") }
            // The fields Ask's create_follow_up takes: a promise the owner made ("Me"), open, with no due date.
            let arguments: [String: String] = ["conversation_id": target.id, "text": words, "owner": "Me", "person_id": person?.id ?? "", "due": "", "status": "open"]
            return await SiriEdit(database: store).recap(
                .addFollowUp, arguments: arguments,
                question: "Siri: add a follow-up " + SiriEdit.short(words),
                summary: "Added the follow-up “\(SiriEdit.short(words))”.")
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

struct DropFollowUpIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Drop Follow-up"
    static var description = IntentDescription("Drop a follow-up that is wrong, so it no longer appears in Recap's lists. Recap has no done state, and “Undo that” brings the follow-up back.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Follow-up", description: "The follow-up that is wrong or no longer applies.") var followUp: FollowUpEntity
    let database: RecapDatabase?
    init() { database = nil }
    init(followUp: FollowUpEntity, database: RecapDatabase? = nil) { self.database = database; self.followUp = followUp }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let words = SiriEdit.short(followUp.words)
            // Ask's delete_follow_up marks the follow-up dropped; its item id is the entity's uid.
            return await SiriEdit(database: store).recap(
                .removeFollowUp, arguments: ["item_id": followUp.id],
                question: "Siri: drop the follow-up " + words,
                summary: "Dropped the follow-up “\(words)”.")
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

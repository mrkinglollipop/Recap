import AppIntents

struct AddNoteIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Add Note to Conversation"
    static var description = IntentDescription("Add a note to a recorded conversation. The note is kept as you say it, the recap's own text is never rewritten, and “Undo that” removes the note.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Conversation", description: "The conversation to add the note to.") var conversation: ConversationEntity
    @Parameter(title: "Note", description: "What the note should say, in your own words.", requestValueDialog: "What should the note say?") var text: String
    let database: RecapDatabase?
    init() { database = nil }
    init(conversation: ConversationEntity, text: String, database: RecapDatabase? = nil) {
        self.database = database; self.conversation = conversation; self.text = text
    }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !note.isEmpty else { return .refused("The note was empty, so nothing changed.") }
            let query: ConversationEntityQuery = database.map { ConversationEntityQuery(database: $0) } ?? ConversationEntityQuery()
            let live = try await query.entities(for: [conversation.id])
            guard let target = live.first else { return .refused("That conversation isn't in Recap any more.") }
            return await SiriEdit(database: store).recap(
                .addNote, arguments: ["conversation_id": target.id, "text": note],
                question: "Siri: add a note to " + SiriEdit.short(target.title),
                summary: "Added your note to “\(SiriEdit.short(target.title))”.")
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

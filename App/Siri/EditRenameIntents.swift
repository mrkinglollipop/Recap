import AppIntents

struct RenamePersonIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Rename Person"
    static var description = IntentDescription("Rename a person in Recap, for example to fix a misheard name. Their conversations and follow-ups stay with them, and “Undo that” puts the old name back.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Person", description: "The person to rename.") var person: PersonEntity
    @Parameter(title: "New name", description: "The name to use from now on.", requestValueDialog: "What should their name be?") var newName: String
    let database: RecapDatabase?
    init() { database = nil }
    init(person: PersonEntity, newName: String, database: RecapDatabase? = nil) {
        self.database = database; self.person = person; self.newName = newName
    }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return .refused("I need a name for that.") }
            return await SiriEdit(database: store).recap(
                .renamePerson, arguments: ["person_id": person.id, "name": name],
                question: "Siri: rename " + SiriEdit.short(person.name) + " to " + SiriEdit.short(name),
                summary: "Renamed \(SiriEdit.short(person.name)) to \(SiriEdit.short(name)).")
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

struct RenameTopicIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Rename Topic"
    static var description = IntentDescription("Rename a topic in Recap. Its conversations stay in it, and “Undo that” puts the old title back.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Topic", description: "The topic to rename.") var topic: TopicEntity
    @Parameter(title: "New title", description: "The title to use from now on.", requestValueDialog: "What should the topic be called?") var newTitle: String
    let database: RecapDatabase?
    init() { database = nil }
    init(topic: TopicEntity, newTitle: String, database: RecapDatabase? = nil) {
        self.database = database; self.topic = topic; self.newTitle = newTitle
    }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return .refused("I need a title for that.") }
            return await SiriEdit(database: store).recap(
                .renameTopic, arguments: ["topic_id": topic.id, "title": title],
                question: "Siri: rename the topic " + SiriEdit.short(topic.title) + " to " + SiriEdit.short(title),
                summary: "Renamed the topic “\(SiriEdit.short(topic.title))” to “\(SiriEdit.short(title))”.")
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

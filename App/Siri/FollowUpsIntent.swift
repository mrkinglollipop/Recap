import AppIntents

struct FollowUpsIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Follow-ups for Person"
    static var description = IntentDescription("Read up to five things you promised this person, newest conversation first, in the stored words.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Person", description: "The person you made promises to.") var person: PersonEntity
    let database: RecapDatabase?
    init() { database = nil }
    init(person: PersonEntity, database: RecapDatabase? = nil) { self.database = database; self.person = person }
    func content() async throws -> SiriPromised {
        let person = person, database = database
        return try await Task.detached {
            try SiriRecapContent(database: database ?? RecapStorage.shared.get().database).followUps(person: person)
        }.value
    }
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let answer = try await content()
        return .result(dialog: IntentDialog(stringLiteral: answer.dialogText), view: PromisedSnippet(answer: answer))
    }
}

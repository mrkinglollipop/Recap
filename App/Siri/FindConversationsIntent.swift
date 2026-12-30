import AppIntents

struct FindConversationsIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Find Conversations"
    static var description = IntentDescription("Find recorded conversations matching your words in Recap.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Query", description: "Words to look for in your conversations, such as a name, a topic or a phrase that was said.") var query: String
    // Tests inject a database instead of opening the process database.
    let database: RecapDatabase?
    init() { database = nil }
    init(query: String, database: RecapDatabase? = nil) { self.database = database; self.query = query }
    func perform() async throws -> some IntentResult & ReturnsValue<[ConversationEntity]> {
        let input = query
        let database = database
        let entities = try await Task.detached {
            try SiriEntityStore(database: database ?? RecapStorage.shared.get().database).findConversations(input)
        }.value
        return .result(value: entities)
    }
}

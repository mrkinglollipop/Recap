import AppIntents

struct OpenConversationIntent: OpenIntent {
    static var title: LocalizedStringResource = "Open Conversation"
    static var description = IntentDescription("Open a recorded conversation in Recap.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var openAppWhenRun: Bool = true
    @Parameter(title: "Conversation", description: "The recorded conversation to open.") var target: ConversationEntity
    init() {}
    init(target: ConversationEntity) { self.target = target }
    @MainActor
    func perform() async throws -> some IntentResult {
        let live = try await ConversationEntityQuery().entities(for: [target.id])
        if let entity = live.first { SiriOpening.shared.open(.conversation(entity)) }
        return .result()
    }
}

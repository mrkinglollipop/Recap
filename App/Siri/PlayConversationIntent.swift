import AppIntents

struct PlayConversationIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Play Conversation"
    static var description = IntentDescription("Open a conversation and play it from the start.")
    static var supportedModes: IntentModes = .foreground
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    @Parameter(title: "Conversation", description: "The conversation to play from the start.") var conversation: ConversationEntity
    private let cards: [RecapConversation]?
    private let database: RecapDatabase?
    private let router: SiriOpening?
    init() { cards = nil; database = nil; router = nil }
    init(conversation: ConversationEntity, cards: [RecapConversation]? = nil, database: RecapDatabase? = nil, router: SiriOpening? = nil) {
        self.cards = cards; self.database = database; self.router = router; self.conversation = conversation
    }
    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Re-resolve a saved/onscreen identity exactly as OpenConversationIntent does, following merged_into.
        let query = database.map { ConversationEntityQuery(database: $0) } ?? ConversationEntityQuery()
        let live = try await query.entities(for: [conversation.id])
        let homeCards: [RecapConversation]
        if let cards { homeCards = cards }
        else { homeCards = try await TranscriptsModel.shared.recapsForOpening() }
        guard let entity = live.first, SiriOpening.playback(entity, in: homeCards) != nil else {
            return .result(dialog: "That conversation isn't in Recap any more.")
        }
        (router ?? .shared).open(.playConversation(entity))
        return .result(dialog: "Playing.")
    }
}

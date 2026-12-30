import AppIntents

struct PlayMomentIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Play Moment"
    static var description = IntentDescription("Open a recap and play from the selected line.")
    static var supportedModes: IntentModes = .foreground
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    @Parameter(title: "Moment", description: "The line of a conversation to start playing from.") var moment: MomentEntity
    // Tests use Home cards and a local router; production uses the app's existing repository and router.
    private let cards: [RecapConversation]?
    private let router: SiriOpening?
    init() { cards = nil; router = nil }
    init(moment: MomentEntity, cards: [RecapConversation]? = nil, router: SiriOpening? = nil) {
        self.cards = cards; self.router = router; self.moment = moment
    }
    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let homeCards: [RecapConversation]
        if let cards { homeCards = cards }
        else { homeCards = try await TranscriptsModel.shared.recapsForOpening() }
        guard let start = moment.startMilliseconds, SiriOpening.moment(start: start, in: homeCards) != nil else {
            return .result(dialog: "That moment isn't in Recap any more.")
        }
        (router ?? .shared).open(.playMoment(start))
        return .result(dialog: "Playing.")
    }
}

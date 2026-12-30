import AppIntents

struct OpenTopicIntent: OpenIntent {
    static var title: LocalizedStringResource = "Open Topic"
    static var description = IntentDescription("Open a topic's page in Recap, with the conversations about it.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var openAppWhenRun: Bool = true
    @Parameter(title: "Topic", description: "The topic whose page to open.") var target: TopicEntity
    init() {}
    init(target: TopicEntity) { self.target = target }
    @MainActor
    func perform() async throws -> some IntentResult {
        try await Self.open(target, query: TopicEntityQuery(), router: .shared)
        return .result()
    }
    /// Re-reads the topic so a deleted one brings Recap forward without opening an empty page.
    @MainActor
    static func open(_ target: TopicEntity, query: TopicEntityQuery, router: SiriOpening) async throws {
        let live = try await query.entities(for: [target.id])
        if let id = live.first.flatMap({ Int64($0.id) }) { router.open(.topic(id)) }
    }
}

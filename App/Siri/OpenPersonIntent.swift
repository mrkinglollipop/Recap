import AppIntents

struct OpenPersonIntent: OpenIntent {
    static var title: LocalizedStringResource = "Open Person"
    static var description = IntentDescription("Open a person's page in Recap, with their conversations and follow-ups.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var openAppWhenRun: Bool = true
    @Parameter(title: "Person", description: "The person whose page to open.") var target: PersonEntity
    init() {}
    init(target: PersonEntity) { self.target = target }
    @MainActor
    func perform() async throws -> some IntentResult {
        try await Self.open(target, query: PersonEntityQuery(), router: .shared)
        return .result()
    }
    /// Re-reads the person so a deleted one brings Recap forward without opening an empty page.
    @MainActor
    static func open(_ target: PersonEntity, query: PersonEntityQuery, router: SiriOpening) async throws {
        let live = try await query.entities(for: [target.id])
        if let id = live.first.flatMap({ Int64($0.id) }) { router.open(.person(id)) }
    }
}

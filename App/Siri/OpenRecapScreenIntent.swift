import AppIntents

struct OpenRecapScreenIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Recap Screen"
    static var description = IntentDescription("Open a screen in Recap, such as Today, People, Topics, Unknown Voices or a Settings page. Opening a screen never changes anything: Delete Account only shows its screen, and you confirm there.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var openAppWhenRun: Bool = true
    @Parameter(title: "Screen", description: "The screen to open in Recap.") var screen: RecapScreen
    init() {}
    init(screen: RecapScreen) { self.screen = screen }
    @MainActor
    func perform() async throws -> some IntentResult {
        SiriOpening.shared.open(.screen(screen))
        return .result()
    }
}

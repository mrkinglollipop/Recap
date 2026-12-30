import AppIntents

struct AskRecapIntent: AppIntent {
    static var title: LocalizedStringResource = "Question"
    static var description = IntentDescription("Answer a question using everything in Recap.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    // Placeholder: set from Siri timing measured on a real phone, not a guessed deadline.
    static let handoffSeconds: TimeInterval = 8
    #if RECAP_SIRI_AI
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    #else
    static let supportedModes: IntentModes = .foreground
    #endif

    @Parameter(title: "Question", description: "The question to answer from your recorded conversations, in your own words.", requestValueDialog: "What's your question?") var question: String

    init() {}
    init(question: String) { self.question = question }

    #if RECAP_SIRI_AI
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        if #available(iOS 27.3, *) {
            let answer = try await answerInBackground()
            return .result(value: answer, dialog: IntentDialog(stringLiteral: answer))
        }
        try await continueInForeground("Continuing your question in Recap.", alwaysConfirm: false)
        SiriAsking.shared.ask(question)
        return .result(value: "Question is running in Recap.", dialog: "Question is running in Recap.")
    }
    #else
    @MainActor
    func perform() async throws -> some IntentResult {
        SiriAsking.shared.ask(question)
        return .result()
    }
    #endif
}

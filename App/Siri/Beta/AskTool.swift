#if RECAP_SIRI_AI
import AppIntents

@available(iOS 27.3, *)
extension AskRecapIntent: ToolIntent {
    @MainActor
    func answerInBackground() async throws -> String {
        let storage = try RecapStorage.shared.get()
        let service = AskCoordinator.liveService(storage: storage)
        return try await SiriQuestionRun.respond(question: question, service: service, choices: .shared, inbox: .shared) {
            if systemContext.currentMode == .background {
                try await continueInForeground("Continuing your question in Recap.", alwaysConfirm: false)
            }
        }
    }
}
#endif

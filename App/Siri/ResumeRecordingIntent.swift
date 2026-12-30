import AppIntents

struct ResumeRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Resume Recording"
    static var description = IntentDescription("End the pendant recording pause in Recap.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let session = RecordingIntentCapture.resolve() else {
            return .result(dialog: "Resume unavailable.")
        }
        session.clearPauseOutcome()
        // The sheet's resume is also allowed while disconnected, and is a no-op when already recording.
        session.resume(source: .control)
        return .result(dialog: IntentDialog(stringLiteral: session.pauseOutcome?.text ?? "Recording."))
    }
}

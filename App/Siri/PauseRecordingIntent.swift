import AppIntents

struct PauseRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Pause Recording"
    static var description = IntentDescription("Pause pendant recording for a chosen length, or the length last picked in Recap.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var supportedModes: IntentModes = .background

    @Parameter(title: "Length", description: "How long to pause. Uses your last pause length when omitted.")
    var length: CapturePauseLength?

    init() {}
    init(length: CapturePauseLength?) { self.length = length }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let session = RecordingIntentCapture.resolve() else {
            return .result(dialog: "Pause unavailable.")
        }
        session.clearPauseOutcome()
        let chosen = length ?? session.pauseLength
        if session.pause(source: .control, length: chosen) {
            return .result(dialog: chosen.pausedDialog)
        }
        return .result(dialog: IntentDialog(stringLiteral: session.pauseOutcome?.text ?? "Already paused."))
    }
}

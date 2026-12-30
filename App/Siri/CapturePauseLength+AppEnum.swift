import AppIntents

extension CapturePauseLength: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Pause Length"
    static var caseDisplayRepresentations: [CapturePauseLength: DisplayRepresentation] = [
        .fifteenMinutes: "15 minutes",
        .oneHour: "1 hour",
        .fourHours: "4 hours",
        .untilResume: "Until I resume"
    ]

    var pausedDialog: IntentDialog {
        switch self {
        case .fifteenMinutes: return "Paused for 15 minutes."
        case .oneHour: return "Paused for 1 hour."
        case .fourHours: return "Paused for 4 hours."
        case .untilResume: return "Paused until you resume."
        }
    }
}

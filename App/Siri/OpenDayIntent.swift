import AppIntents

struct OpenDayIntent: OpenIntent {
    static var title: LocalizedStringResource = "Open Day"
    static var description = IntentDescription("Open a day in Recap, with that day's conversations and summary.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    static var openAppWhenRun: Bool = true
    @Parameter(title: "Day", description: "The day to open.") var target: DayEntity
    init() {}
    init(target: DayEntity) { self.target = target }
    @MainActor
    func perform() async throws -> some IntentResult {
        SiriOpening.shared.open(.day(target.id))
        return .result()
    }
}

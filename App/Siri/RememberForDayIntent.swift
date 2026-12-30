import AppIntents

struct RememberForDayIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Things to Remember for Day"
    static var description = IntentDescription("Read a stored day's Things to Remember. Uses today when no day is chosen.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Day", description: "The day to read. Defaults to today in your current time zone.") var day: DayEntity?
    let database: RecapDatabase?
    init() { database = nil }
    init(day: DayEntity? = nil, database: RecapDatabase?) { self.database = database; self.day = day }
    func content() async throws -> SiriRemembered {
        let key = day?.id, database = database
        return try await Task.detached {
            try SiriRecapContent(database: database ?? RecapStorage.shared.get().database).remembered(key)
        }.value
    }
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let answer = try await content()
        return .result(dialog: IntentDialog(stringLiteral: answer.dialogText), view: RememberedSnippet(answer: answer))
    }
}

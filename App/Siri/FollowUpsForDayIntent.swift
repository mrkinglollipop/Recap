import AppIntents

struct FollowUpsForDayIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Follow-ups for Day"
    static var description = IntentDescription("Read up to five promises whose said date is this day. Defaults to today; Recap does not track completion.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Day", description: "The said date to match. Defaults to today in your current time zone.") var day: DayEntity?
    let database: RecapDatabase?
    init() { database = nil }
    init(day: DayEntity? = nil, database: RecapDatabase?) { self.database = database; self.day = day }
    func content() async throws -> SiriPromised {
        let key = day?.id, database = database
        return try await Task.detached {
            try SiriRecapContent(database: database ?? RecapStorage.shared.get().database).followUps(day: key)
        }.value
    }
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let answer = try await content()
        return .result(dialog: IntentDialog(stringLiteral: answer.dialogText), view: PromisedSnippet(answer: answer))
    }
}

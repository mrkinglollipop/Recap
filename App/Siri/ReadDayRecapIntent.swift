import AppIntents

struct ReadDayRecapIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Read Day Recap"
    static var description = IntentDescription("Everything Recap holds for one day: its summary, Things to Remember, and each conversation with its time, place, people and gist. Use it for \"what happened today\", \"what were the key points yesterday\" or any other day. Uses today when no day or date is chosen.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Day", description: "The day to read. Defaults to today in your current time zone.") var day: DayEntity?
    @Parameter(title: "Date", description: "The calendar date to read, such as yesterday or last Tuesday. Used when no day is chosen.") var date: Date?
    let database: RecapDatabase?
    init() { database = nil }
    init(day: DayEntity? = nil, date: Date? = nil, database: RecapDatabase?) { self.database = database; self.day = day; self.date = date }
    func content() async throws -> SiriDayRecap {
        let key = day?.id ?? date.map { DayLine.dayKey(for: $0, timeZone: .current) }, database = database
        return try await Task.detached {
            try SiriRecapContent(database: database ?? RecapStorage.shared.get().database).day(key)
        }.value
    }
    /// The value is the whole day for Siri's model; the dialog stays short enough to speak.
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog & ShowsSnippetView {
        let answer = try await content()
        return .result(value: answer.toolText, dialog: IntentDialog(stringLiteral: answer.dialogText), view: DayRecapSnippet(answer: answer))
    }
}

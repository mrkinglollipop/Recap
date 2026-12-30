import AppIntents

/// "What were the key details today" reads the details a day's recaps marked worth finding again
/// (dates, amounts, names, places, instructions). Read only; it never queues processing.
struct KeyDetailsForDayIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Key Details for Day"
    static var description = IntentDescription("Read the key details from a day's conversations: the dates, amounts, names, places and instructions worth finding again. Defaults to today.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Day", description: "The day whose conversations to read. Defaults to today in your current time zone.") var day: DayEntity?
    let database: RecapDatabase?
    init() { database = nil }
    init(day: DayEntity? = nil, database: RecapDatabase?) { self.database = database; self.day = day }
    func content() async throws -> SiriKeyDetails {
        let key = day?.id, database = database
        return try await Task.detached {
            try SiriRecapContent(database: database ?? RecapStorage.shared.get().database).keyDetails(day: key)
        }.value
    }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let answer = try await content()
        return .result(dialog: IntentDialog(stringLiteral: answer.dialogText))
    }
}

import AppIntents

struct BookmarkIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Bookmark This Moment"
    static var description = IntentDescription("Add a bookmark at this moment, the same mark a tap on the pendant makes. It never touches the pendant, and “Undo that” removes it.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase?) { self.database = database }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            // Ask's add_pendant_bookmark takes the time in milliseconds, or "now".
            return await SiriEdit(database: store).capture(
                .bookmark, arguments: ["time": "now"],
                question: "Siri: bookmark this moment",
                summary: "Bookmarked this moment.")
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await edit()
        if outcome.isDone, database == nil { await SiriEdit.refresh() }
        return .result(dialog: IntentDialog(stringLiteral: outcome.spoken))
    }
}

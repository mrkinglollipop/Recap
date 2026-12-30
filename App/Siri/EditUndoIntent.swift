import AppIntents

struct UndoLastChangeIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Undo Last Change"
    static var description = IntentDescription("Undo the last change Recap made for you by voice or Ask, such as a note, a follow-up, a rename, a merge, a combine, a split, a bookmark or a speaker’s name. It uses the same Undo as Recap's Ask screen. A recap redo is undone in Recap.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase?) { self.database = database }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            return await SiriEdit(database: store).undoLast()
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await edit()
        if outcome.isDone, database == nil { await SiriEdit.refresh() }
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

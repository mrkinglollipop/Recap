import AppIntents

struct MergePeopleIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Merge People"
    static var description = IntentDescription("Merge two people in Recap who are the same person, for example “Dan” into “Daniel”. Recap asks you to confirm first. Conversations, follow-ups and learned voice move to the person you keep, and “Undo that” separates them again.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Person to merge", description: "The duplicate person, who is merged into the other and no longer listed.") var source: PersonEntity
    @Parameter(title: "Person to keep", description: "The person who stays, and who receives the other's conversations and follow-ups.") var target: PersonEntity
    let database: RecapDatabase?
    init() { database = nil }
    init(source: PersonEntity, target: PersonEntity, database: RecapDatabase? = nil) {
        self.database = database; self.source = source; self.target = target
    }
    /// Ask's merge_people takes keep_id and remove_id; the person said first is the one removed.
    func mergeArguments() -> [String: String] { ["keep_id": target.id, "remove_id": source.id] }
    func validate() async -> SiriEdit.Outcome? {
        do {
            let store = try SiriEdit.resolve(database)
            if let reason = await SiriEdit(database: store).refusal(.mergePeople, arguments: mergeArguments()) { return SiriEdit.Outcome.refused(reason) }
            return nil
        } catch {
            return SiriEdit.Outcome.refused(SiriEdit.reason(error))
        }
    }
    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let from = SiriEdit.short(source.name), into = SiriEdit.short(target.name)
            return await SiriEdit(database: store).recap(
                .mergePeople, arguments: mergeArguments(),
                question: "Siri: merge " + from + " into " + into,
                summary: "Merged \(from) into \(into).")
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // A refusal (the same person, or you) comes before the question, so nothing is asked in vain.
        if let refused = await validate() { return .result(dialog: IntentDialog(stringLiteral: refused.text)) }
        let from = SiriEdit.short(source.name), into = SiriEdit.short(target.name)
        // Merging moves a lot of history, and a voice request has no visible Undo toast, so ask first.
        let question = "Merge \(from) into \(into)? Their conversations, follow-ups and voice move to \(into). You can say “undo that” afterwards."
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: question))
        let outcome = await edit()
        if outcome.isDone, database == nil { await SiriEdit.refresh() }
        return .result(dialog: IntentDialog(stringLiteral: outcome.spoken))
    }
}

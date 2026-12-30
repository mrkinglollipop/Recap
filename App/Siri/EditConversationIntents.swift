import AppIntents
import Foundation
import GRDB

/// SIRI273-8: Redo, Combine and Separate by voice. These are the Recap AI's only ways to change a
/// recap, so each one runs Ask's own action (`redo_recap`, `combine_conversations`,
/// `separate_conversation`) through `SiriEdit`, leaves the same Ask card with its Undo, and asks
/// first. Nothing here writes recap text, plans a split or queues AI work itself: the registry's
/// planner checks the request, and its apply path does the work and keeps every version (#124).
/// Redo All stays in Settings › AI: Redo here takes one conversation id, never a day or everything.
struct SiriConversationChange {
    /// What the registry's planner says before anything is asked or written.
    enum Preview: Equatable {
        /// The card's title, the cost line ("about $0.01") when there is an estimate, and how many
        /// conversations the change covers (a Combine also joins any between the two).
        case ready(title: String, cost: String?, conversations: Int)
        case refused(String)
    }

    let database: RecapDatabase
    let registry: AskRecapActions

    init(database: RecapDatabase, registry: AskRecapActions? = nil) {
        self.database = database
        self.registry = registry ?? AskRecapActions(database: database)
    }

    /// The conversation id Ask's actions take, or nil for anything that isn't one finished conversation.
    static func rowID(_ conversation: ConversationEntity) -> Int64? { Int64(conversation.id) }

    /// A refusal in words Siri can say. Combine and Separate refuse with the owner operation's own
    /// error, which has no text of its own, so it is named here.
    static func reason(_ error: Error) -> String {
        switch error {
        case let error as ConversationOperations.OperationError:
            switch error {
            case .missingConversation: return "That conversation isn't in Recap any more."
            case .importedConversation: return "Recap can't split or combine an imported conversation. Nothing changed."
            case .invalidLine, .overlappingLines: return "Recap can't split the conversation at that line. Nothing changed."
            case .notAdjacent, .hardGap: return "Recap can't combine those conversations. Nothing changed."
            default: return SiriEdit.unavailable
            }
        case is AskActionError:
            return SiriEdit.unavailable
        default:
            return spoken(SiriEdit.reason(error))
        }
    }

    /// The registry passes on an apply error's `localizedDescription`. An error without its own text
    /// reads "The operation couldn't be completed. (…)", which Siri shouldn't say aloud.
    static func spoken(_ text: String) -> String {
        text.hasPrefix("The operation couldn") || text.isEmpty ? SiriEdit.unavailable : text
    }

    // MARK: - Before asking

    /// Read-only, with the registry's own planner, so a refusal comes before the confirmation.
    func preview(_ action: AskRecapAction, arguments: [String: String]) async -> Preview {
        await Task.detached { [self] () -> Preview in
            plan(action, arguments: arguments)
        }.value
    }

    func plan(_ action: AskRecapAction, arguments: [String: String]) -> Preview {
        do {
            let planned = try database.queue.read { db in
                try registry.plan(db, action: action, arguments: arguments)
            }
            return .ready(title: planned.0, cost: planned.1.estimate.map { AskRecapPlan.cost($0) }, conversations: planned.1.conversations.count)
        } catch {
            return .refused(Self.reason(error))
        }
    }

    /// The one-based transcript line Ask's `separate_conversation` takes for a moment on screen.
    /// The moment's id is its start and end in milliseconds; the line that starts there is the one.
    func line(of moment: MomentEntity, in conversationID: Int64) async -> Int? {
        await Task.detached { [self] () -> Int? in
            lineNumber(of: moment, in: conversationID)
        }.value
    }

    func lineNumber(of moment: MomentEntity, in conversationID: Int64) -> Int? {
        guard let start = moment.startMilliseconds else { return nil }
        let end = moment.id.split(separator: "-").last.flatMap { Int64($0) } ?? start
        let lines: [ProcessingStore.TranscriptLine]
        do {
            lines = try database.queue.read { db in
                try ConversationTranscript.read(db, conversationID: conversationID, store: ProcessingStore(database: database))?.lines ?? []
            }
        } catch {
            return nil
        }
        if let exact = lines.firstIndex(where: { $0.startTime == start }) { return exact + 1 }
        // A speaker piece of a longer line starts inside the moment's span.
        return lines.firstIndex(where: { $0.startTime >= start && $0.startTime < max(end, start + 1) }).map { $0 + 1 }
    }

    // MARK: - Making the change

    /// Opens a "Siri: …" Ask exchange, proposes the registry's action and applies it the way a card
    /// tap does. Combine and Separate apply when proposed (`isImmediateOwnerAction`); Redo applies on
    /// the tap, which queues it, so its card is `running` until the app finishes the recap.
    func change(_ action: AskRecapAction, arguments: [String: String], question: String, summary: String) async -> SiriEdit.Outcome {
        await Task.detached { [self] () -> SiriEdit.Outcome in
            run(action, arguments: arguments, question: question, summary: summary)
        }.value
    }

    func run(_ action: AskRecapAction, arguments: [String: String], question: String, summary: String) -> SiriEdit.Outcome {
        let actions = registry
        let apply: ((String) throws -> Void)? = action.isImmediateOwnerAction ? nil : { try actions.apply(uid: $0) }
        let outcome = SiriEdit(database: database).execute(
            question: question, summary: summary,
            propose: { id, uid in
                do {
                    return try actions.propose(action, arguments: arguments, exchangeID: id, exchangeUID: uid)
                } catch let error as ConversationOperations.OperationError {
                    // The planner's own refusal, in words (SiriEdit would only say that nothing changed).
                    throw AskRecapError.reason(Self.reason(error))
                }
            },
            apply: apply,
            finished: action == .redo ? ["running", "added"] : ["added"])
        if case .refused(let text) = outcome { return .refused(Self.spoken(text)) }
        return outcome
    }

    /// The app redraws and its queue runs, as after the owner's own Combine, Separate or Redo.
    @MainActor
    static func wake() {
        SiriEdit.refresh()
    }

    static func costSentence(_ cost: String?) -> String {
        guard let cost, cost.hasPrefix("about ") else { return "" }
        return " It costs " + cost + "."
    }
}

// MARK: - Redo

struct RedoRecapIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Redo Recap"
    static var description = IntentDescription("Write one conversation's recap again with your AI account. Recap asks first and says the cost. The old recap stays in Versions, and Recap shows the progress. Redo every recap in Settings › AI.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Conversation", description: "The conversation whose recap is written again, usually the one on screen.") var conversation: ConversationEntity
    // Tests inject a database and a registry with stub keys; nil means the process database and Ask's own registry.
    let database: RecapDatabase?
    let registry: AskRecapActions?
    init() { database = nil; registry = nil }
    init(conversation: ConversationEntity, database: RecapDatabase? = nil, registry: AskRecapActions? = nil) {
        self.database = database; self.registry = registry; self.conversation = conversation
    }

    /// One conversation only. A day or "everything" would be Redo All, which Siri never offers.
    func changeArguments() -> [String: String]? {
        SiriConversationChange.rowID(conversation).map { ["conversation_id": String($0)] }
    }

    func validate() async -> SiriConversationChange.Preview {
        guard let arguments = changeArguments() else { return .refused("That conversation can't be redone from Siri.") }
        do {
            let store = try SiriEdit.resolve(database)
            return await SiriConversationChange(database: store, registry: registry).preview(.redo, arguments: arguments)
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }

    static func confirmation(title: String, cost: String?) -> String {
        "Redo the recap of “\(SiriEdit.short(title))”? Recap writes it again with your AI account." + SiriConversationChange.costSentence(cost) + " The old version is kept in the recap's Versions."
    }

    static func started(_ title: String) -> String {
        "Redoing the recap of “\(SiriEdit.short(title))” now. It'll be ready in Recap, and the old version stays in its Versions."
    }

    static let costChanged = "The estimated cost of this redo changed since I asked, so I didn't redo it. Nothing changed. Ask again to hear the new cost."

    /// `confirmed` is the cost the owner heard in the question. When the estimate is different by the time of the yes
    /// (the rolling average, or a model change in Settings), nothing is queued: the owner never pays an unheard price.
    func edit(confirmed: SiriConversationChange.Preview? = nil) async -> SiriEdit.Outcome {
        guard let arguments = changeArguments() else { return .refused("That conversation can't be redone from Siri.") }
        do {
            let store = try SiriEdit.resolve(database)
            let title = SiriEdit.short(conversation.title)
            if case .ready(_, let heard, _)? = confirmed {
                switch await SiriConversationChange(database: store, registry: registry).preview(.redo, arguments: arguments) {
                case .refused(let reason): return .refused(reason)
                case .ready(_, let now, _): if now != heard { return .refused(Self.costChanged) }
                }
            }
            return await SiriConversationChange(database: store, registry: registry).change(
                .redo, arguments: arguments,
                question: "Siri: redo the recap of " + title,
                summary: Self.started(conversation.title))
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // A refusal (on-device only, no key, already processing) comes before the question.
        let title: String, cost: String?
        let preview = await validate()
        switch preview {
        case .refused(let reason): return .result(dialog: IntentDialog(stringLiteral: reason))
        case .ready(let planned, let estimate, _): title = planned; cost = estimate
        }
        // Redo is paid AI work that replaces the recap the owner reads, so it always asks first.
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: Self.confirmation(title: title, cost: cost)))
        // Redo is queued, not awaited: Siri answers at once and the app's own progress shows the rest.
        let outcome = await edit(confirmed: preview)
        if outcome.isDone, database == nil { await SiriConversationChange.wake() }
        // Ask's Redo can't be reversed by "undo that", so no Undo hint is spoken.
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

// MARK: - Combine

struct CombineConversationsIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Combine Conversations"
    static var description = IntentDescription("Combine two conversations, and any between them, into one with a new recap. Recap asks first. The earlier recaps stay in Versions, and “Undo that” separates them again.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Conversation", description: "One of the two conversations to combine, usually the one on screen.") var conversation: ConversationEntity
    @Parameter(title: "Other conversation", description: "The other conversation to combine it with, earlier or later.") var other: ConversationEntity
    let database: RecapDatabase?
    let registry: AskRecapActions?
    init() { database = nil; registry = nil }
    init(conversation: ConversationEntity, other: ConversationEntity, database: RecapDatabase? = nil, registry: AskRecapActions? = nil) {
        self.database = database; self.registry = registry; self.conversation = conversation; self.other = other
    }

    func changeArguments() -> [String: String]? {
        guard let a = SiriConversationChange.rowID(conversation), let b = SiriConversationChange.rowID(other) else { return nil }
        return ["a": String(a), "b": String(b)]
    }

    func validate() async -> SiriConversationChange.Preview {
        guard let arguments = changeArguments() else { return .refused("Recap can't combine those conversations. Nothing changed.") }
        guard arguments["a"] != arguments["b"] else { return .refused("That's the same conversation, so nothing changed.") }
        do {
            let store = try SiriEdit.resolve(database)
            return await SiriConversationChange(database: store, registry: registry).preview(.combine, arguments: arguments)
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }

    static func confirmation(first: String, second: String, conversations: Int, cost: String?) -> String {
        let between = conversations - 2
        let joined = between <= 0 ? "" : between == 1 ? " The conversation between them joins too." : " The \(between) conversations between them join too."
        return "Combine “\(SiriEdit.short(first))” with “\(SiriEdit.short(second))”?" + joined + " Recap writes one new recap." + SiriConversationChange.costSentence(cost) + " You can say “undo that” afterwards."
    }

    func edit() async -> SiriEdit.Outcome {
        guard let arguments = changeArguments() else { return .refused("Recap can't combine those conversations. Nothing changed.") }
        guard arguments["a"] != arguments["b"] else { return .refused("That's the same conversation, so nothing changed.") }
        do {
            let store = try SiriEdit.resolve(database)
            let first = SiriEdit.short(conversation.title), second = SiriEdit.short(other.title)
            return await SiriConversationChange(database: store, registry: registry).change(
                .combine, arguments: arguments,
                question: "Siri: combine " + first + " with " + second,
                summary: "Combined “\(first)” and “\(second)”. Recap is writing the new recap.")
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let conversations: Int, cost: String?
        let preview = await validate()
        switch preview {
        case .refused(let reason): return .result(dialog: IntentDialog(stringLiteral: reason))
        case .ready(_, let estimate, let count): conversations = count; cost = estimate
        }
        // A voice request has no visible Undo toast, and combining rewrites the recap, so ask first.
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: Self.confirmation(first: conversation.title, second: other.title, conversations: conversations, cost: cost)))
        let outcome = await edit()
        if outcome.isDone, database == nil { await SiriConversationChange.wake() }
        return .result(dialog: IntentDialog(stringLiteral: outcome.spoken))
    }
}

// MARK: - Separate

struct SeparateConversationIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Split Conversation Here"
    static var description = IntentDescription("Split a conversation in two at a line of its transcript, with a recap for each part. Recap asks first. The earlier recap stays in Versions, and “Undo that” joins the parts again.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Conversation", description: "The conversation to split, usually the one on screen.") var conversation: ConversationEntity
    @Parameter(title: "Moment", description: "The line on screen where the second conversation starts.") var moment: MomentEntity
    let database: RecapDatabase?
    let registry: AskRecapActions?
    init() { database = nil; registry = nil }
    init(conversation: ConversationEntity, moment: MomentEntity, database: RecapDatabase? = nil, registry: AskRecapActions? = nil) {
        self.database = database; self.registry = registry; self.conversation = conversation; self.moment = moment
    }

    /// Ask's arguments for this moment, or the reason there are none.
    func lineArguments(_ change: SiriConversationChange) async -> Result<[String: String], SiriRefusal> {
        guard let id = SiriConversationChange.rowID(conversation) else { return .failure(.init("Recap can't split that conversation. Nothing changed.")) }
        guard let line = await change.line(of: moment, in: id) else {
            return .failure(.init("I couldn't find that line in “\(SiriEdit.short(conversation.title))”. Nothing changed."))
        }
        guard line > 1 else { return .failure(.init("That's where the conversation starts, so there's nothing to split there.")) }
        return .success(["conversation_id": String(id), "line": String(line)])
    }

    func validate() async -> SiriConversationChange.Preview {
        do {
            let store = try SiriEdit.resolve(database)
            let change = SiriConversationChange(database: store, registry: registry)
            let found = await lineArguments(change)
            switch found {
            case .failure(let refusal): return .refused(refusal.text)
            case .success(let arguments): return await change.preview(.separate, arguments: arguments)
            }
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }

    static func confirmation(title: String, line: String, cost: String?) -> String {
        "Split “\(SiriEdit.short(title))” before “\(SiriEdit.short(line, 40))”? Recap writes a recap for each part." + SiriConversationChange.costSentence(cost) + " You can say “undo that” afterwards."
    }

    func edit() async -> SiriEdit.Outcome {
        do {
            let store = try SiriEdit.resolve(database)
            let change = SiriConversationChange(database: store, registry: registry)
            let found = await lineArguments(change)
            switch found {
            case .failure(let refusal): return .refused(refusal.text)
            case .success(let arguments):
                let title = SiriEdit.short(conversation.title)
                // A refusal from the owner operation comes back as the action's own reason.
                return await change.change(
                    .separate, arguments: arguments,
                    question: "Siri: split " + title + " before " + SiriEdit.short(moment.text, 40),
                    summary: "Split “\(title)” into two conversations. Recap is writing their recaps.")
            }
        } catch {
            return .refused(SiriEdit.reason(error))
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let cost: String?
        let preview = await validate()
        switch preview {
        case .refused(let reason): return .result(dialog: IntentDialog(stringLiteral: reason))
        case .ready(_, let estimate, _): cost = estimate
        }
        // A voice request has no visible Undo toast, and splitting rewrites the recap, so ask first.
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: Self.confirmation(title: conversation.title, line: moment.text, cost: cost)))
        let outcome = await edit()
        if outcome.isDone, database == nil { await SiriConversationChange.wake() }
        return .result(dialog: IntentDialog(stringLiteral: outcome.spoken))
    }
}

/// A spoken refusal that can travel in a `Result`.
struct SiriRefusal: Error, Equatable {
    let text: String
    init(_ text: String) { self.text = text }
}

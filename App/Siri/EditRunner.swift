import Foundation
import GRDB

/// SIRI273-6: every Siri edit goes through Ask's own action registry and Undo stack, so there is no
/// second write path. Each edit opens a short Ask exchange ("Siri: ..."), proposes the same
/// registry action Ask's tools propose, applies it the way a card tap does, and keeps the card with
/// its Undo in that thread. "Undo that" then reverses the newest applied card, whoever made it.
/// Nothing here writes a table or touches recap text.
struct SiriEdit {
    enum Outcome: Equatable {
        case done(String)
        case refused(String)
        var text: String {
            switch self {
            case .done(let text), .refused(let text): return text
            }
        }
        var isDone: Bool {
            if case .done = self { return true }
            return false
        }
        /// What Siri says: an applied edit always tells the owner that Undo is available.
        var spoken: String { isDone ? text + SiriEdit.undoHint : text }
    }

    static let undoHint = " Say “undo that” to reverse it."
    static let unavailable = "Recap couldn't make that change. Nothing changed."

    let database: RecapDatabase
    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// "Undo that" only reaches changes made in the last 15 minutes.
    static let undoWindowMs: Int64 = 15 * 60 * 1000

    static func resolve(_ database: RecapDatabase?) throws -> RecapDatabase {
        try database ?? RecapStorage.shared.get().database
    }

    /// A few words of the owner's text for a spoken line.
    static func short(_ text: String, _ limit: Int = 60) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    static func reason(_ error: Error) -> String {
        switch error {
        case let error as AskRecapError:
            let text = error.errorDescription ?? unavailable
            return text.components(separatedBy: .newlines).first ?? text
        case let error as ClaudeFeedRejection:
            return error.reason
        case let error as PeopleTopicsStore.EditError:
            switch error {
            case .emptyName: return "I need a name for that."
            case .isSelf: return "That's you, and Recap can't rename or merge you this way."
            case .notFound: return "That isn't in Recap any more."
            case .sameEntity: return "Those are the same one, so nothing changed."
            case .nameTaken: return "That name already belongs to someone else in Recap."
            }
        case let error as ProfileStore.ProfileError:
            switch error {
            case .kindsDiffer: return "One is a pet and one is a person, so Recap can't merge them. Nothing changed."
            case .petHasNoVoice: return "A pet has no voice, so Recap can't give it one. Nothing changed."
            case .isSelf: return "That's you, and Recap can't do that to you. Nothing changed."
            case .sameEntity: return "Those are the same one, so nothing changed."
            case .notFound: return "That isn't in Recap any more."
            case .emptyValue, .changed: return unavailable
            }
        default:
            return unavailable
        }
    }

    /// The Ask screens redraw after an edit; Siri does the same so a visible app is never stale.
    @MainActor
    static func refresh() {
        TranscriptsModel.shared.reloadRecaps()
        NotificationCenter.default.post(name: TranscriptsModel.didDrain, object: nil)
        // As Ask's card tap and Undo do: a Combine, Separate or Redo (or its Undo) queues recap work.
        ProcessingRuntime.shared()?.kick()
    }

    // MARK: - Running an action

    /// A people, topic or follow-up action from Ask's registry (`AskRecapAction`).
    func recap(_ action: AskRecapAction, arguments: [String: String], question: String, summary: String) async -> Outcome {
        await Task.detached { [self] () -> Outcome in
            let registry = AskRecapActions(database: database)
            var apply: ((String) throws -> Void)?
            // Immediate edits (notes, follow-ups) are applied by propose; the rest wait for a card tap, which is apply.
            if !action.isImmediateEdit { apply = { try registry.apply(uid: $0) } }
            return execute(question: question, summary: summary,
                           propose: { id, uid in try registry.propose(action, arguments: arguments, exchangeID: id, exchangeUID: uid) },
                           apply: apply)
        }.value
    }

    /// A capture action from Ask's registry (`AskCaptureAction`), such as the pendant bookmark.
    /// AskCaptureActions.propose calls DispatchQueue.main.sync when it is off the main thread. This runs in a
    /// detached task (never the main thread) while the intent's perform() only awaits, so the main queue is free.
    func capture(_ action: AskCaptureAction, arguments: [String: String], question: String, summary: String) async -> Outcome {
        await Task.detached { [self] () -> Outcome in
            let captured = AskCaptureActions(database: database)
            return execute(question: question, summary: summary,
                           propose: { id, uid in try captured.propose(action, arguments: arguments, exchangeID: id, exchangeUID: uid) },
                           apply: { try captured.apply(uid: $0) })
        }.value
    }

    /// Synchronous on purpose (GRDB's async overloads would be chosen from an async function).
    /// `finished` is the card states that count as made: a Redo card is `running` once it is queued.
    func execute(question: String, summary: String,
                 propose: (_ exchangeID: Int64, _ exchangeUID: String) throws -> String,
                 apply: ((String) throws -> Void)?, finished: Set<String> = ["added"]) -> Outcome {
        let asks = AskStore(database: database)
        let begun: (threadID: Int64, exchangeID: Int64, exchangeUID: String)
        do {
            begun = try database.queue.write { db in
                try asks.beginExchange(db, threadID: nil, question: question, scope: .everything, scopeLabel: "", engine: "device")
            }
        } catch {
            return .refused(Self.unavailable)
        }
        var card: String?
        do {
            let uid = try propose(begun.exchangeID, begun.exchangeUID)
            card = uid
            try apply?(uid)
            let state = try AskActionStore(database: database).action(uid: uid)?.state
            guard let state, finished.contains(state) else {
                throw AskRecapError.reason("That changed while I was making the edit, so nothing changed.")
            }
        } catch {
            // A card that was proposed but never applied must not stay tappable in Ask.
            if let card { _ = try? AskActionStore(database: database).finish(uid: card, state: "cancelled") }
            _ = try? database.queue.write { db in
                try asks.failExchange(db, exchangeID: begun.exchangeID, exchangeUID: begun.exchangeUID)
            }
            return .refused(Self.reason(error))
        }
        // The edit is applied; closing the exchange is bookkeeping and never turns it into a refusal.
        _ = try? database.queue.write { db in
            try asks.finishExchange(db, exchangeID: begun.exchangeID, exchangeUID: begun.exchangeUID, answer: summary, sources: [], engine: "device")
        }
        return .done(summary)
    }

    /// Read-only validation with the registry's own planner, so a refusal comes before any confirmation.
    func refusal(_ action: AskRecapAction, arguments: [String: String]) async -> String? {
        await Task.detached { [self] () -> String? in
            check(action, arguments: arguments)
        }.value
    }

    func check(_ action: AskRecapAction, arguments: [String: String]) -> String? {
        do {
            _ = try database.queue.read { db in
                try AskRecapActions(database: database).plan(db, action: action, arguments: arguments)
            }
            return nil
        } catch {
            return Self.reason(error)
        }
    }

    // MARK: - Undo that

    /// What the newest applied card was, in words.
    static func label(_ kind: String) -> String {
        switch kind {
        case "add_note": return "the note"
        case "create_follow_up": return "the new follow-up"
        case "delete_follow_up": return "dropping that follow-up"
        case "rename_person": return "the rename"
        case "merge_people": return "the merge"
        case "combine_conversations": return "combining those conversations"
        case "separate_conversation": return "the split"
        case "redo_recap": return "the recap redo"
        case "rename_topic": return "the topic rename"
        case "add_pendant_bookmark": return "the bookmark"
        case "name_speaker", "correct_speaker": return "naming that speaker"
        case "confirm_speaker": return "confirming that speaker"
        default: return kind.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// Reverses the newest applied Ask card with the same `undo(uid:)` the Ask screen's Undo button calls.
    func undoLast() async -> Outcome {
        await Task.detached { [self] () -> Outcome in
            undoNewest()
        }.value
    }

    /// The newest card is the one applied last (`applied_at`), not the one proposed last: an older Ask
    /// card can be confirmed after a newer one, and only its application time says it was the last change.
    func undoNewest() -> Outcome {
        let latest: AskAction?
        do {
            let cutoff = now() - Self.undoWindowMs
            latest = try database.queue.read { db in
                try AskAction.fetchOne(db, sql: """
                    SELECT * FROM ask_action
                    WHERE state IN ('added','running','failed','undone') AND applied_at>=?
                    ORDER BY applied_at DESC, rowid DESC LIMIT 1
                    """, arguments: [cutoff])
            }
        } catch {
            return .refused(Self.unavailable)
        }
        guard let last = latest else { return .refused("Nothing recent to undo.") }
        if last.state == "undone" { return .refused("Your last change is already undone.") }
        let what = Self.label(last.kind)
        guard last.state == "added" else {
            return .refused("Your last change, \(what), is still running or didn't finish. Open Recap to undo it.")
        }
        let notByVoice = Outcome.refused("Your last change was \(what), and Siri can't undo that one. Open Recap to undo it.")
        do {
            if let capture = AskCaptureAction(rawValue: last.kind) {
                guard capture == .bookmark || capture == .unbookmark else { return notByVoice }
                try AskCaptureActions(database: database).undo(uid: last.uid)
            } else if let action = AskRecapAction(rawValue: last.kind) {
                guard action != .redo, action.deletionRoute == nil else { return notByVoice }
                try AskRecapActions(database: database).undo(uid: last.uid)
            } else {
                return notByVoice
            }
            let after = try AskActionStore(database: database).action(uid: last.uid)
            guard after?.state == "undone" else {
                let detail = after?.detail.components(separatedBy: .newlines).first ?? ""
                return .refused(detail.isEmpty ? "You changed this after it was made, so Recap left it as it is." : detail)
            }
            return .done("Undid \(what).")
        } catch {
            return .refused(Self.reason(error))
        }
    }
}

import AppIntents
import Foundation
import GRDB

/// The commitments a hand-off would copy, read from stored rows only. Recap keeps no open or done state.
struct SiriHandOffFollowUps {
    /// The owner's own commitments with no Reminders copy yet (or one that failed), oldest conversation first.
    let uids: [String]
    /// Commitments already copied to Reminders. They are never sent again.
    let alreadyCopied: Int
    /// Commitments whose send never finished (`sending`). They are never sent again automatically: the owner checks Reminders.
    let uncertain: Int
}

extension SiriRecapContent {
    /// The same follow-ups a spoken read covers (what I promised), without the read's five-row cap.
    func handOffFollowUps(personID: String? = nil, conversationID: String? = nil) throws -> SiriHandOffFollowUps {
        try database.queue.read { db in
            var filter = ""
            var arguments = StatementArguments()
            if let personID { filter += " AND i.person_id=?"; arguments += [personID] }
            if let conversationID { filter += " AND i.conversation_id=?"; arguments += [conversationID] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT i.uid AS uid,h.state AS state FROM item i JOIN conversation c ON c.id=i.conversation_id
                LEFT JOIN handoff h ON h.item_uid=i.uid AND h.destination='reminders'
                WHERE i.kind='promise' AND i.direction='i_owe' AND i.dup_of IS NULL AND i.owner_state!='dropped'
                  AND \(DayLine.countedConversation) \(filter)
                ORDER BY c.start_time ASC,i.id ASC
                """, arguments: arguments)
            var uids: [String] = []
            var copied = 0, uncertain = 0
            for row in rows {
                let state: String? = row["state"]
                if state == nil || state == "failed" { uids.append(row["uid"] as String) }
                else if state == "sending" { uncertain += 1 }
                else { copied += 1 }
            }
            return SiriHandOffFollowUps(uids: uids, alreadyCopied: copied, uncertain: uncertain)
        }
    }
}

/// SIRI273-9: "Put Dana's follow-ups in Reminders". The only exit for follow-ups (R44), so it always asks
/// first, and it sends through `RemindersHandoff`, the code behind the recap page's "Send to Reminders":
/// the same list setting, the same existing-reminder match, the same `handoff` row and journal entry.
/// Nothing is created without the owner's yes.
struct HandOffFollowUpsIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Send Commitments to Reminders"
    static var description = IntentDescription("Copy what you said you would do for a person, or in one conversation, into the Reminders list chosen in Recap's settings. It asks before it sends, and Recap keeps a record of each copy.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Person", description: "The person you made commitments to. Those not yet in Reminders are sent.") var person: PersonEntity?
    @Parameter(title: "Conversation", description: "A conversation whose commitments are sent, if not yet in Reminders.") var conversation: ConversationEntity?
    // Tests inject a database and a Reminders store instead of the process database and EventKit.
    let database: RecapDatabase?
    let phone: (any RemindersDestinationStore)?
    init() { database = nil; phone = nil }
    init(person: PersonEntity? = nil, conversation: ConversationEntity? = nil, database: RecapDatabase? = nil, phone: (any RemindersDestinationStore)? = nil) {
        self.database = database; self.phone = phone
        self.person = person; self.conversation = conversation
    }

    static func confirmation(count: Int, who: String, list: String) -> String {
        let what = count == 1 ? "1 commitment" : "\(count) commitments"
        let from = who.isEmpty ? "" : " for \(who)"
        return "Send \(what)\(from) to \(list) in Reminders? Recap keeps a record of each copy."
    }

    static func outcome(sent: Int, linked: Int, already: Int, uncertain: Int, failed: Int, list: String, problem: String?) -> String {
        var parts: [String] = []
        if sent > 0 { parts.append(sent == 1 ? "Sent 1 commitment to \(list)." : "Sent \(sent) commitments to \(list).") }
        if linked > 0 { parts.append(linked == 1 ? "1 was already in Reminders." : "\(linked) were already in Reminders.") }
        if already > 0 { parts.append(already == 1 ? "1 had already been sent." : "\(already) had already been sent.") }
        if uncertain > 0 { parts.append("Check Reminders before sending again.") }
        if failed > 0 { parts.append((problem ?? "Some couldn't be sent.")) }
        return parts.isEmpty ? "Nothing was sent." : parts.joined(separator: " ")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let personID = person?.id, conversationID = conversation?.id
        guard personID != nil || conversationID != nil else {
            return .result(dialog: "Tell me whose commitments to send, or which conversation they came from.")
        }
        let who = person?.name ?? conversation?.title ?? ""
        let listID = AccountSettings.standard.string(forKey: RemindersPreferences.listID) ?? ""
        guard !listID.isEmpty else {
            return .result(dialog: "Choose a Reminders list in Recap's Reminders settings first.")
        }
        let savedTitle = AccountSettings.standard.string(forKey: RemindersPreferences.listTitle) ?? ""
        let list = savedTitle.isEmpty || savedTitle == "None" ? "your Reminders list" : "your \(savedTitle) list"
        let db = try self.database ?? RecapStorage.shared.get().database
        let found = try await Task.detached { () throws -> SiriHandOffFollowUps in
            try SiriRecapContent(database: db).handOffFollowUps(personID: personID, conversationID: conversationID)
        }.value
        guard !found.uids.isEmpty else {
            let scope = who.isEmpty ? "" : " for \(who)"
            let text: String
            if found.uncertain > 0 { text = "Check Reminders before sending again. Some commitments\(scope) may already be there." }
            else if found.alreadyCopied > 0 { text = "Everything\(scope) is already in Reminders." }
            else { text = "No commitments\(scope) to send." }
            return .result(dialog: IntentDialog(stringLiteral: text))
        }
        // The owner's yes comes before any reminder exists. Declining ends the intent with nothing written.
        try await requestConfirmation(actionName: .send, dialog: IntentDialog(stringLiteral: Self.confirmation(count: found.uids.count, who: who, list: list)))
        let store: any RemindersDestinationStore
        if let phone = self.phone { store = phone } else { store = EventKitPhoneActionStore() }
        let handoff = RemindersHandoff(database: db, phone: store)
        var sent = 0, linked = 0, already = 0, uncertain = 0, failed = 0
        var problem: String?
        sending: for uid in found.uids {
            do {
                switch try await handoff.send(itemUID: uid, listID: listID) {
                case .sent: sent += 1
                case .linked: linked += 1
                case .alreadySent: already += 1
                case .uncertain: uncertain += 1
                }
            } catch is CancellationError {
                break sending
            } catch AskActionError.denied {
                failed += 1
                problem = "Allow Recap to use Reminders in Settings, then try again."
                break sending
            } catch {
                failed += 1
                if problem == nil { problem = error.localizedDescription }
            }
        }
        let text = Self.outcome(sent: sent, linked: linked, already: already, uncertain: uncertain + found.uncertain, failed: failed, list: list, problem: problem)
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

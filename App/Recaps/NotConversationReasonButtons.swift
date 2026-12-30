import SwiftUI

/// The same one-tap choices in the row swipe, context menu and recap detail dialogs.
struct NotConversationReasonButtons: View {
    let choose: (ConversationLearning.Reason) -> Void
    var body: some View {
        ForEach(ConversationLearning.Reason.allCases) { reason in
            Button(reason.title) { choose(reason) }
                .accessibilityIdentifier("conversation.reason.\(reason.rawValue)")
        }
    }
}

struct NotConversationReasonPicker: ViewModifier {
    @Binding var target: RecapConversation?
    let fixer: ConversationFixer?
    func body(content: Content) -> some View {
        content.confirmationDialog("Why isn’t this a conversation?", isPresented: Binding(
            get: { target != nil }, set: { if !$0 { target = nil } }), titleVisibility: .visible, presenting: target) { conversation in
                NotConversationReasonButtons { reason in
                    if let fixer { Task { await fixer.markNotConversation(conversation, reason: reason) } }
                    target = nil
                }
                Button("Cancel", role: .cancel) { target = nil }
            } message: { _ in Text("Hidden rows stay in Show hidden. Audio stays.") }
    }
}

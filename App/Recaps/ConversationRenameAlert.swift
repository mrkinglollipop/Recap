import SwiftUI

/// Small additions A: "Rename Conversation", one alert for the recap's ⋯ menu and Home's hold menu, as Rename
/// does on a person, a topic and a collection. The field starts with the current title; Rename stays off while
/// it is empty (the recap's own title cannot be brought back by clearing it, see `ConversationRename`).
struct ConversationRenameAlert: ViewModifier {
    @Binding var target: RecapConversation?
    let fixer: ConversationFixer?
    @State private var title = ""

    func body(content: Content) -> some View {
        content
            .alert("Rename Conversation", isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }), presenting: target) { conversation in
                TextField("Title", text: $title)
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .accessibilityIdentifier("conversation.rename.field")
                Button("Cancel", role: .cancel) { target = nil }
                Button("Rename") {
                    let chosen = title
                    target = nil
                    if let fixer { Task { await fixer.rename(conversation, to: chosen) } }
                }
                .disabled(ConversationRename.cleaned(title) == nil)
                .accessibilityIdentifier("conversation.rename.save")
            } message: { _ in
                Text("Recap keeps this title when it rewrites the recap.")
            }
            .onChange(of: target?.id) { _, _ in title = target?.title ?? "" }
    }
}

/// The ⋯ and hold menu item. Title Case, with the alert's ellipsis on Home where the other items that ask first carry one.
struct ConversationRenameButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Label(title, systemImage: "pencil") }
            .accessibilityIdentifier("conversation.rename")
    }
}

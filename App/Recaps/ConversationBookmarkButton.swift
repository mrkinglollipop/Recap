import SwiftUI

struct ConversationBookmarkButton: View {
    let conversation: RecapConversation
    @ObservedObject var fixer: ConversationFixer
    var inHeader = false
    var body: some View {
        Button { Task { await fixer.bookmark(conversation) } } label: {
            Label(conversation.bookmarked ? "Remove Bookmark" : "Bookmark",
                  systemImage: conversation.bookmarked ? (inHeader ? "bookmark.fill" : "bookmark.slash") : "bookmark")
                .frame(minWidth: inHeader ? RecapStyle.minimumTapTarget : nil,
                       minHeight: inHeader ? RecapStyle.minimumTapTarget : nil)
                .contentShape(.rect)
        }.foregroundStyle(inHeader ? Color.accentColor : Color.primary)
            .accessibilityValue(conversation.bookmarked ? (conversation.markedOnPendant ? "Marked on pendant" : "Bookmarked") : "")
            .disabled(fixer.working).accessibilityIdentifier("conversation.bookmark")
            // F8: a light tap when the bookmark turns on or off.
            .sensoryFeedback(.impact(weight: .light), trigger: conversation.bookmarked)
    }
}

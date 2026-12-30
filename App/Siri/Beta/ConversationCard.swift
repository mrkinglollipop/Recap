#if RECAP_SIRI_AI
import AppIntents
import SwiftUI

// The `conversation` card (docs/design/siri.md, `siri-mocks.html?s=conversation`): Siri shows it
// whenever it finds or names a conversation. It is Home's card (RecapCard), so it reads the same as
// in the app: time, length and place, then the title, the gist and the people.
//
// The card draws its own background and padding. Xcode Cloud's Xcode 27.3 (27C5020n) has no
// `contentMarginsDisabled()` on CardSnippet, so the system's content margins stay on. The grouped
// surface is white in light mode and #1C1C1E in dark, as drawn. Title and gist stop at two lines each, which keeps the folded Duo's card short.

@available(iOS 27.3, *)
extension ConversationEntity: SnippetRepresentableEntity {
    static var snippet: some EntitySnippetContent<Self> {
        CardSnippet(supportedFamilies: [.standard]) { conversation, _ in
            ConversationSnippetCard(meta: conversation.subtitle, title: conversation.title,
                                    gist: conversation.gist, people: conversation.people)
        }
    }
}

/// Plain values only: the system renders the card ahead of time into a static archive.
struct ConversationSnippetCard: View {
    let meta: String
    let title: String
    let gist: String
    let people: [String]

    var body: some View {
        RecapCard(meta: meta, title: title, gist: gist, surface: .grouped) {
            if !people.isEmpty {
                Text(people.joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(.recapQuiet)
                    .lineLimit(1)
            }
        }
    }
}
#endif

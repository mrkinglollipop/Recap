import SwiftUI

/// Approved CNT1-3 copy. Details use the same stored failure lines as transcription progress.
struct DraftRecapNotice: View {
    let conversation: RecapConversation
    var retrying = false
    var retry: () -> Void
    @State private var showsDetails = false
    private var failureDetails: [String] {
        var seen: Set<String> = []
        return conversation.draftSpans.flatMap(\.failureDetails).filter { seen.insert($0).inserted }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            Label("Draft recap", systemImage: conversation.draftSymbol)
                .font(.footnote.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if !conversation.stoppedDraftSpans.isEmpty {
                Text("Transcription couldn't finish for \(RecapConversation.draftTimes(conversation.stoppedDraftSpans)), so that part uses the quick draft transcript.")
                    .font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
            }
            if !conversation.retryingDraftSpans.isEmpty {
                let body = "\(RecapConversation.draftTimes(conversation.retryingDraftSpans)) is still the quick draft transcript. This recap updates when transcription finishes."
                if failureDetails.isEmpty {
                    Text(body).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                } else {
                    Button { showsDetails.toggle() } label: {
                        (Text(body).foregroundStyle(Color.recapQuiet) + Text(showsDetails ? " Hide details" : " Why?").foregroundStyle(Color.accentColor))
                            .font(.footnote).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("recap.draft.why")
                        .accessibilityHint(showsDetails ? "Double-tap to hide why it is waiting." : "Double-tap to show why it is waiting.")
                    if showsDetails {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(failureDetails, id: \.self) { Text($0) }
                        }.font(.caption).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("recap.draft.details")
                    }
                }
            }
            if !conversation.stoppedDraftSpans.isEmpty {
                Button(action: retry) {
                    Label("Retry transcription", systemImage: "arrow.clockwise")
                        .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.disabled(retrying).accessibilityIdentifier("transcription.retry")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("recap.draft")
    }
}

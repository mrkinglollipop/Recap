import SwiftUI

/// How a recap opens from the hold menu: Tag people shows the transcript with its speaker labels;
/// Separate… opens pt07's Separate mode.
enum RecapOpenMode: Equatable { case transcript, separate }

struct SpeakerSheetItem: Identifiable {
    let speaker: ConversationSpeaker
    var id: Int { speaker.number }
}

enum CombineCandidates {
    /// Any other pendant conversation Recaps lists can be combined (owner default: any two, as drawn). Hidden
    /// recordings (background audio, brief clips) stay out, as they do on Home; they have Show in Recaps.
    static func list(for conversation: RecapConversation, in all: [RecapConversation]) -> [RecapConversation] {
        all.filter { $0.id != conversation.id && $0.conversationID != nil && $0.importID == nil && !$0.isText && !$0.isAmbient }
            .sorted { $0.start > $1.start }
    }
}

/// Select's Combine: the prompt's words. The combine runs over the span from the first checked conversation to the
/// last, so a listed conversation between them that was not checked joins too, and the prompt says so.
enum CombineSelection {
    /// Listed conversations inside the span that were not checked.
    static func between(_ cards: [RecapConversation], listed: [RecapConversation]) -> [RecapConversation] {
        guard let first = cards.map(\.startMilliseconds).min(), let last = cards.map(\.startMilliseconds).max() else { return [] }
        let checked = Set(cards.map(\.id))
        // Only pendant conversations join; imports and notes between them stay apart (`CombineCandidates`).
        return listed.filter { !checked.contains($0.id) && $0.conversationID != nil && $0.importID == nil && !$0.isText && !$0.isAmbient
            && $0.startMilliseconds > first && $0.startMilliseconds < last }
            .sorted { $0.startMilliseconds < $1.startMilliseconds }
    }
    static func message(_ cards: [RecapConversation], listed: [RecapConversation]) -> String {
        let between = between(cards, listed: listed)
        let joins: String
        switch between.count {
        case 0: joins = ""
        case 1: joins = " “\(between[0].homeTitle)” is between them and joins too."
        default: joins = " \(between.count) conversations between them join too."
        }
        return "They become one conversation with one recap.\(joins) You can undo."
    }
}

/// pt08: Combine with… lists conversations by day; tapping one combines right away (Undo covers it).
struct CombineWithSheet: View {
    let conversation: RecapConversation
    let candidates: [RecapConversation]
    let onCombine: (RecapConversation) -> Void
    @Environment(\.dismiss) private var dismiss
    private var options: [RecapConversation] { CombineCandidates.list(for: conversation, in: candidates) }
    private var days: [Date] { Array(Set(options.map { Calendar.current.startOfDay(for: $0.start) })).sorted(by: >) }
    var body: some View {
        NavigationStack {
            List { RecapRows {
                ForEach(days, id: \.self) { day in
                    Section(ConversationGrouping.dayHeading(day)) {
                        ForEach(options.filter { Calendar.current.isDate($0.start, inSameDayAs: day) }) { other in
                            Button { dismiss(); onCombine(other) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(other.timeLabel) · \(DayLine.length(duration: other.length))").font(.footnote).foregroundStyle(.recapQuiet)
                                    Text(other.isUpdating ? "Updating" : other.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel(other.accessibilityLabel)
                                .accessibilityHint("Combines it with this conversation")
                        }
                    }
                }
            } }.recapGroupedList()
            .overlay { if options.isEmpty { ContentUnavailableView("Nothing to combine with", systemImage: "arrow.triangle.merge") } }
            .navigationTitle("Combine with…").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
        }
    }
}

/// The hold menu's preview: the card lifts showing its title and first two lines.
struct ConversationHoldPreview: View {
    let conversation: RecapConversation
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "waveform").accessibilityHidden(true)
                Text("\(conversation.timeLabel) · \(DayLine.length(duration: conversation.length))")
            }.font(.footnote).foregroundStyle(.recapQuiet)
            Text(conversation.presentedTitle).font(.title3.bold()).lineLimit(2)
            ForEach(conversation.lines.prefix(2)) { line in
                HStack(alignment: .top, spacing: 12) {
                    if let timestamp = TranscriptTimestamp.label(for: line, in: conversation) {
                        Text(timestamp).font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet)
                    }
                    Text(line.text).font(.callout).foregroundStyle(.recapQuiet).lineLimit(2)
                }
            }
        }.padding(18).frame(width: 340, alignment: .leading)
            // The card's own color, so the held card lifts without changing tone.
            .background(Color(uiColor: .recapGroupedCard))
    }
}

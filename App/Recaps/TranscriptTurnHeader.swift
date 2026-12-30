import SwiftUI

/// The speaker stays editable without adding a capsule or another text gutter.
struct TranscriptTurnHeader: View {
    let speaker: ConversationSpeaker?
    let time: String?
    var justNamed = false
    var updating = false
    var canEdit = false
    /// The run's first line: an automatic match shows "Name?" only on its unsure stretches.
    var line: Int64? = nil
    let action: () -> Void
    private func style(_ speaker: ConversationSpeaker) -> SpeakerLabelStyle {
        line.map { VoiceLabels.style(speaker, line: $0) } ?? VoiceLabels.style(speaker)
    }

    private var title: String {
        if updating { return "Updating" }
        guard let speaker else { return "Unknown" }
        if let reason = speaker.nonPersonReason { return reason.tag }
        return speaker.namingDismissed || style(speaker) != .unsure ? speaker.displayLabel : speaker.displayLabel + "?"
    }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
                speakerLabel.fixedSize()
                timestamp
            }
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                speakerLabel
                timestamp
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var speakerLabel: some View {
        // Mixed and dismissed voices stay greyed, but can still be named: the owner may know who it is.
        // A voice marked TV or background is named from Voices in this conversation (NP1). Several voices shown
        // as one greyed speaker are never named as one person.
        if canEdit, let speaker, speaker.nonPersonReason == nil, !speaker.spansSeveralVoices {
            Button(action: action) { name }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityText(speaker))
                .accessibilityHint(speaker.offersNaming && style(speaker) == .named ? "Correct who this is" : "Tag who this is")
                .accessibilityIdentifier("speaker.label")
        } else {
            name.accessibilityElement(children: .combine)
                .accessibilityLabel(speaker?.nonPersonReason.map { $0.tag + ", not a person" } ?? title)
        }
    }
    @ViewBuilder private var timestamp: some View {
        if let time {
            Text(time).font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet)
                .fixedSize().accessibilityIdentifier("recap.turn.time")
        }
    }
    private var name: some View {
        HStack(spacing: RecapSpacing.small) {
            Circle().fill(speakerColor(personID: speaker?.personID, isMe: speaker?.isOwner ?? false))
                .frame(width: RecapStyle.speakerDot, height: RecapStyle.speakerDot).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold))
                .foregroundStyle(speaker?.nonPersonReason != nil || speaker?.namingDismissed == true ? Color.recapQuiet : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            if updating { ProgressView().controlSize(.mini) }
        }.frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
            .overlay(alignment: .bottomLeading) {
                if justNamed { Rectangle().fill(Color.accentColor).frame(height: 2).accessibilityHidden(true) }
            }
    }
    private func accessibilityText(_ speaker: ConversationSpeaker) -> String {
        if updating { return "Updating" }
        if speaker.namingDismissed { return "\(title), not named" }
        switch style(speaker) {
        case .named: return "Speaker, \(title)"
        case .unnamed: return "\(title), not named"
        case .unsure: return "Speaker, \(title.dropLast()), not sure"
        }
    }
}

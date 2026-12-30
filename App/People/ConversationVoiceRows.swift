import SwiftUI

/// VCE1 rows for "Voices in this conversation". At accessibility sizes each row stacks: avatar row, then name, then detail.

/// The round letter for a voice in this sheet. Unlike `Avatar`, it stays at AX5 (the approved mock keeps it on its own line).
struct ConversationVoiceAvatar: View {
    let speaker: ConversationSpeaker
    @ScaledMetric(relativeTo: .title3) private var size = 40.0
    @ObservedObject private var photos = PersonPhotoLibrary.shared
    var body: some View {
        if let image = photos.image(for: speaker.personID) {
            // PPH1: a named speaker's photo takes the letter's place.
            PersonPhotoCircle(image: image, size: min(size, 84))
        } else {
            letter
        }
    }

    private var letter: some View {
        let color = speakerColor(personID: speaker.personID, isMe: speaker.isOwner)
        let text = speaker.isOwner ? "Me" : speaker.personName?.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() }
        return Group {
            if let text { Text(text).font(speaker.isOwner ? .caption.weight(.semibold) : .headline) }
            else { Image(systemName: "waveform").font(.subheadline.weight(.semibold)) }
        }
        .foregroundStyle(text == nil ? Color.recapQuiet : color)
        .frame(width: min(size, 84), height: min(size, 84))
        .background((text == nil ? Color.gray : color).opacity(RecapStyle.avatarOpacity), in: Circle())
        .accessibilityHidden(true)
    }
}

struct ConversationPersonRow<MenuContent: View>: View {
    let speaker: ConversationSpeaker
    let justNamed: Bool
    let open: () -> Void
    @ViewBuilder let menu: () -> MenuContent
    @Environment(\.dynamicTypeSize) private var type
    private var detail: String {
        let spoken = ConversationVoiceSections.spoken(speaker.seconds)
        return justNamed ? "✓ Now recognizing · \(spoken)" : "\(spoken) · \(ConversationVoiceSections.status(speaker))"
    }
    var body: some View {
        let stacked = type.isAccessibilitySize
        HStack(alignment: stacked ? .top : .center, spacing: RecapSpacing.medium) {
            Button(action: open) {
                let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.small)) : AnyLayout(HStackLayout(spacing: RecapSpacing.medium))
                layout {
                    ConversationVoiceAvatar(speaker: speaker)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(speaker.displayLabel).foregroundStyle(.primary)
                        Text(detail).font(.subheadline).foregroundStyle(justNamed ? Color.green : Color.recapQuiet)
                    }.fixedSize(horizontal: false, vertical: true)
                    if speaker.personID == nil && !speaker.isOwner && !stacked {
                        Spacer(minLength: 0)
                        Text("Name").font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 12).frame(minHeight: 32).background(.fill.tertiary, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(speaker.displayLabel).accessibilityValue(detail)
            Menu { menu() } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(Color.accentColor)
                    .frame(width: RecapStyle.minimumTapTarget, height: RecapStyle.minimumTapTarget).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("More for \(speaker.displayLabel)")
        }
        .listRowBackground(justNamed ? Color.green.opacity(0.12) : nil)
    }
}

/// The one "Not people (N)" row, or SHV1's "Short voices (N)"; folded when the sheet opens.
struct ConversationFoldRow: View {
    let count: Int
    let open: Bool
    var title = "Not people"
    var symbol = "tv"
    var body: some View {
        HStack(spacing: RecapSpacing.medium) {
            Image(systemName: symbol).font(.subheadline).foregroundStyle(Color.recapQuiet)
                .frame(width: 40, height: 40).background(Color.gray.opacity(RecapStyle.avatarOpacity), in: Circle())
                .accessibilityHidden(true)
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: RecapSpacing.small)
            Text("\(count)").foregroundStyle(Color.recapQuiet)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget).contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isButton)
    }
}

/// A reason holding 2 or more voices: ×N, unfolding to one clip row per voice. It has no single "Mark as Person".
struct ConversationGroupRow: View {
    let group: ConversationVoiceSections.Group
    let open: Bool
    var body: some View {
        HStack(spacing: RecapSpacing.medium) {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title).foregroundStyle(.primary)
                Text("\(group.voices.count) voices · \(ConversationVoiceSections.clock(group.seconds))").font(.subheadline).foregroundStyle(Color.recapQuiet)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: RecapSpacing.small)
            Text("×\(group.voices.count)").foregroundStyle(Color.recapQuiet)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget).contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(group.title), \(group.voices.count) voices")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isButton)
    }
}

/// One non-person or dismissed voice: play, length and start, and a trailing "Mark as Person" or "Restore".
struct ConversationClipRow: View {
    let title: String?
    let detail: String
    let action: String
    let clip: SpeakerClip?
    @ObservedObject var player: VoiceReviewPlayback
    let canPlay: Bool
    let indented: Bool
    let play: () -> Void
    let open: () -> Void
    let restore: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    private var playing: Bool { clip != nil && player.clip == clip }
    var body: some View {
        let stacked = type.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.small)) : AnyLayout(HStackLayout(spacing: RecapSpacing.medium))
        layout {
            HStack(spacing: RecapSpacing.medium) {
                ClipPlayButton(isPlaying: playing, action: play).disabled(!canPlay)
                    .accessibilityLabel(playing ? "Pause \(title ?? detail)" : "Play \(title ?? detail)")
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let title { Text(title).foregroundStyle(.primary) }
                        Text(detail).font(title == nil ? .body : .subheadline).foregroundStyle(title == nil ? Color.primary : Color.recapQuiet)
                            .lineLimit(stacked ? nil : 1).minimumScaleFactor(stacked ? 1 : 0.8)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Button(action: restore) {
                Text(action).font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 12).frame(maxWidth: stacked ? .infinity : nil, minHeight: 32)
                    .background(.fill.tertiary, in: Capsule()).contentShape(Capsule())
                    .frame(minHeight: RecapStyle.minimumTapTarget)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(title.map { "\(action), \($0)" } ?? "\(action), \(detail)")
        }
        .padding(.leading, indented && !stacked ? RecapSpacing.small : 0)
    }
}

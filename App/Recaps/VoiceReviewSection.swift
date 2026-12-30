import SwiftUI

/// Shared by the person and voice pages. NP1's actions and six-second Undo toast remain the only
/// disposition/edit paths; the review simply supplies the person for an unnamed suggestion.
struct VoiceReviewSection: View {
    let name: String
    @ObservedObject var model: PersonVoiceModel
    let playback: SpeakerClipPlayback?
    var now: Date = .now
    @State private var playing: SpeakerClip?
    @State private var busy = false
    /// Select mode: tap rows to pick, then confirm only those.
    @State private var selecting = false
    @State private var picked: Set<VoiceCheck.ID> = []
    @Environment(\.dynamicTypeSize) private var typeSize
    private var checks: [VoiceCheck] { model.checks }
    private var pending: [VoiceCheck] { selecting ? checks.filter { picked.contains($0.id) } : checks }
    var body: some View {
        if !checks.isEmpty {
            Section {
                ForEach(checks) { check in
                    row(check)
                        .accessibilityActions {
                            if model.speakers.canEditDisposition {
                                ForEach(NonPersonReason.allCases, id: \.self) { reason in
                                    Button(reason.voiceMenuTitle) { act { await model.speakers.suppress(check.speaker, reason: reason) } }
                                }
                                Button("Dismiss") { act { await model.speakers.suppress(check.speaker, reason: nil) } }
                                Button("Mixed Voices") { act { playback?.stop(); await model.speakers.mixed(check.clip, speaker: check.speaker) } }
                            }
                        }
                        .contextMenu {
                            if model.speakers.canEditDisposition {
                                NonPersonMenu(inMenu: true) { reason in act { await model.speakers.suppress(check.speaker, reason: reason) } }
                                Button("Dismiss") { act { await model.speakers.suppress(check.speaker, reason: nil) } }
                                Button("Mixed Voices") { act { playback?.stop(); await model.speakers.mixed(check.clip, speaker: check.speaker) } }
                            }
                        }
                }
            } header: {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.xSmall)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: RecapSpacing.small))
                layout {
                    Text(model.isSelf ? "Are These You?" : "Are These \(name)?").font(.headline).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                    HStack(spacing: RecapSpacing.large) {
                        if checks.count > 1 {
                            Button(selecting ? "Cancel" : "Select") { selecting.toggle(); picked = [] }
                                .font(.body).frame(minHeight: 44).contentShape(Rectangle())
                                .buttonStyle(.plain).foregroundStyle(Color.accentColor).disabled(busy)
                                .accessibilityIdentifier("voices.review.select")
                        }
                        Button { let chosen = pending; act { await model.confirm(chosen); selecting = false; picked = [] } } label: {
                            Text(selecting ? "Confirm \(pending.count)" : "Confirm All \(checks.count)")
                                .font(.body.weight(.semibold)).frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(Color.accentColor).disabled(busy || !model.canCheck || pending.isEmpty)
                    }
                }.textCase(nil)
            }
            .onDisappear { playback?.stop(); playing = nil }
            .onChange(of: checks.map(\.id)) { _, ids in picked.formIntersection(ids) }
        }
    }
    private func row(_ check: VoiceCheck) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.medium)) : AnyLayout(HStackLayout(spacing: RecapSpacing.medium))
        return layout {
            HStack(alignment: .top, spacing: RecapSpacing.medium) {
                if selecting {
                    Button { if !picked.insert(check.id).inserted { picked.remove(check.id) } } label: {
                        Image(systemName: picked.contains(check.id) ? "checkmark.circle.fill" : "circle").font(.title2)
                            .foregroundStyle(picked.contains(check.id) ? Color.accentColor : Color.recapQuiet)
                            .frame(width: RecapStyle.minimumTapTarget, height: RecapStyle.minimumTapTarget).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(check.text.isEmpty ? "Clip" : check.text)
                        .accessibilityAddTraits(picked.contains(check.id) ? .isSelected : [])
                }
                playButton(check.clip)
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    Text(check.text.isEmpty ? "Clip" : "“\(check.text)”")
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(context(check)).font(.subheadline).foregroundStyle(.recapQuiet)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !selecting { HStack(spacing: RecapSpacing.small) {
                if typeSize.isAccessibilitySize { Spacer() }
                Button { act { await model.reject(check) } } label: {
                    Image(systemName: "xmark").dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: RecapStyle.minimumTapTarget, height: RecapStyle.minimumTapTarget)
                        .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                }.foregroundStyle(.primary).accessibilityLabel(model.isSelf ? "Not Me" : "Not \(name)")
                Button { act { await model.confirm(check) } } label: {
                    Image(systemName: "checkmark").dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: RecapStyle.minimumTapTarget, height: RecapStyle.minimumTapTarget)
                        .background(Color.accentColor, in: Circle())
                }.foregroundStyle(.white).accessibilityLabel(model.isSelf ? "That’s Me" : "That’s \(name)")
            }.buttonStyle(.plain).font(.body.weight(.semibold)).disabled(busy || !model.canCheck) }
        }.frame(minHeight: 56).accessibilityElement(children: .contain)
    }
    private func context(_ check: VoiceCheck) -> String {
        let day = ConversationGrouping.dayHeading(Date(timeIntervalSince1970: Double(check.at) / 1000), now: now)
        return check.conversationTitle.isEmpty ? day : "\(day) · \(check.conversationTitle)"
    }
    private func playButton(_ clip: SpeakerClip) -> some View {
        ClipPlayButton(isPlaying: playing == clip) {
            if playing == clip { playback?.stop(); playing = nil }
            else {
                playback?.stop(); playing = clip
                Task {
                    try? await playback?.playClip(clip)
                    try? await Task.sleep(for: .milliseconds(Int(clip.end - clip.start)))
                    if playing == clip { playing = nil }
                }
            }
        }.disabled(playback == nil)
    }
    private func act(_ action: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        busy = true
        playback?.stop(); playing = nil
        Task { await action(); busy = false }
    }
}

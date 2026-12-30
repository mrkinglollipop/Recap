import SwiftUI

/// Plays up to 8 s of one voice, with a step to the speaker's next clip.
struct SpeakerClipPlayer: View {
    let clips: [SpeakerClip]
    @Binding var index: Int
    let playback: SpeakerClipPlayback?
    let quote: (SpeakerClip) -> String
    @State private var playing = false
    @State private var elapsed: Double = 0
    @State private var job: Task<Void, Never>?
    @Environment(\.dynamicTypeSize) private var typeSize
    private var clip: SpeakerClip? { clips.indices.contains(index) ? clips[index] : clips.first }
    private var length: Double { clip.map { Double($0.end - $0.start) / 1000 } ?? 0 }
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            HStack(alignment: .top, spacing: RecapSpacing.medium) {
                ClipPlayButton(isPlaying: playing, large: true) { playing ? stop() : play() }
                    .disabled(clip == nil || playback == nil)
                    .accessibilityValue("\(recapClock(elapsed)) of \(recapClock(length))")
                    .accessibilityIdentifier("clip.play")
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    if let clip {
                        let words = quote(clip)
                        if !words.isEmpty {
                            // A quote can be a whole 30-second transcript line. AX5 lines are especially
                            // tall, so use a tighter cap there to keep the first person on the first screen.
                            Text("“\(words)”").font(.body)
                                .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("clip.quote")
                        }
                        Text(recapClock(playing ? elapsed : length)).font(.footnote).monospacedDigit()
                            .foregroundStyle(.recapQuiet).accessibilityHidden(true)
                    } else {
                        Text("No clip to play").font(.body).foregroundStyle(.recapQuiet)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button { next() } label: {
                    Image(systemName: "forward.end").font(.body)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(width: RecapStyle.minimumTapTarget, height: RecapStyle.minimumTapTarget)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(clips.count < 2)
                    .accessibilityLabel("Next Clip")
                    .accessibilityValue(clips.isEmpty ? "" : "\(index + 1) of \(clips.count)")
            }
        }
        .padding(RecapSpacing.large).background(RecapSurface.grouped.color, in: .rect(cornerRadius: RecapStyle.cornerRadius))
        .onDisappear { stop() }
    }
    private func play() {
        guard let clip, let playback else { return }
        stop()
        playing = true; elapsed = 0
        job = Task { @MainActor in
            do { try await playback.playClip(clip) } catch { playing = false; return }
            let started = Date()
            while !Task.isCancelled, elapsed < length {
                try? await Task.sleep(for: .milliseconds(100))
                elapsed = min(length, Date().timeIntervalSince(started))
            }
            if !Task.isCancelled { playing = false }
        }
    }
    private func stop() {
        job?.cancel(); job = nil
        if playing { playback?.stop() }
        playing = false; elapsed = 0
    }
    private func next() {
        guard clips.count > 1 else { return }
        let wasPlaying = playing
        stop()
        index = (index + 1) % clips.count
        if wasPlaying { play() }
    }
}

/// pt03/pt04: "Who Is This?" for an unknown voice, "Check a match" for a named or unsure one.
struct WhoIsThisSheet: View {
    let speaker: ConversationSpeaker
    @ObservedObject var model: RecapSpeakers
    let playback: SpeakerClipPlayback?
    /// SPK1 "Not Me" / "Not Dan" from the voice page: the current match is wrong, so it is left out of the list
    /// and "Someone Else" says so without naming anyone.
    var correcting = false
    /// Library review uses this same picker for one or several groups, with one owner action.
    var choosePerson: ((SpeakerPerson) async -> Void)? = nil
    var chooseNewPerson: ((String) async -> Void)? = nil
    var allowsDisposition = true
    var initialClips: [SpeakerClip] = []
    /// Library review: "Mixed Voices" answers for the whole voice cluster instead of the one clip.
    var chooseMixed: (() async -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var clips: [SpeakerClip] = []
    @State private var index = 0
    @State private var naming = false
    @State private var newName = ""
    @State private var search = ""
    @State private var choosingSomeoneElse = false
    @State private var confirmForget = false
    private var style: SpeakerLabelStyle { VoiceLabels.style(speaker) }
    private var suggestedPerson: SpeakerPerson? {
        correcting ? nil : RecapSpeakers.pendingConfirmation(speaker)
    }
    private var showsPeoplePicker: Bool { suggestedPerson == nil || choosingSomeoneElse }
    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    SpeakerClipPlayer(clips: clips, index: $index, playback: playback, quote: model.quote(for:))
                        .id(clips)
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                } header: {
                    Text("Listen First")
                }
                if let suggestedPerson {
                    Section {
                        Button {
                            dismiss()
                            Task { await model.confirm(speaker) }
                        } label: {
                            Text(suggestedPerson.isSelf ? "Yes, That’s Me" : "Yes, that’s \(suggestedPerson.name)")
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("speaker.confirm")

                        Button {
                            withAnimation(.snappy) { choosingSomeoneElse = true }
                        } label: {
                            Text("Someone Else").frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityIdentifier("speaker.someoneElse")
                    }
                }
                if showsPeoplePicker {
                    Section("Recent People") {
                        ForEach(filteredPeople) { person in
                            Button { choose(person) } label: {
                                HStack(spacing: 14) {
                                    PersonInitial(person: person)
                                    Text(person.name).foregroundStyle(.primary)
                                    Spacer()
                                    if person.id == speaker.personID {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                                    }
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityAddTraits(person.id == speaker.personID ? .isSelected : [])
                        }
                        Button { newName = ""; naming = true } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "plus").font(.headline).foregroundStyle(Color.accentColor)
                                    .frame(width: 36, height: 36).overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                                Text("Add New").foregroundStyle(.primary)
                            }.frame(minHeight: 44)
                        }.buttonStyle(.plain)
                    }
                }
                if style == .unsure, !correcting, let name = speaker.personName {
                    Section {
                        Label(speaker.isOwner ? "Sounds like you. Not sure." : "Sounds like \(name). Not sure.", systemImage: "waveform.badge.checkmark")
                            .font(.subheadline).foregroundStyle(.recapQuiet)
                            .listRowBackground(Color.clear)
                    }
                }
                if showsPeoplePicker && !model.inviteAttendees.isEmpty {
                    Section("On the Invite") {
                        ForEach(model.inviteAttendees, id: \.self) { name in
                            Button {
                                dismiss()
                                Task { await model.chooseInviteAttendee(name, for: speaker) }
                            } label: {
                                Text(name).foregroundStyle(.primary).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }.buttonStyle(.plain).accessibilityHint("Name this voice only if you recognize it")
                        }
                    }
                }
            } }.recapGroupedList()
            .modifier(PeopleSearch(search: $search, enabled: showsPeoplePicker))
            .navigationTitle(suggestedPerson?.isSelf == true ? "Is This You?" : "Who Is This?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                if speaker.personID != nil || (allowsDisposition && model.canEditDisposition) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            if allowsDisposition && model.canEditDisposition {
                                NonPersonMenu(inMenu: true) { reason in dismiss(); Task { await model.suppress(speaker, reason: reason) } }
                                if clips.indices.contains(index) {
                                    Button("Mixed Voices") {
                                        let clip = clips[index]; playback?.stop(); dismiss()
                                        // MX1: on an unnamed voice the answer covers every stretch that sounds like this clip; a named person's clip only itself.
                                        Task {
                                            if let chooseMixed { await chooseMixed() }
                                            else if speaker.personID == nil { await model.mixed(speaker: speaker, clip: clip) }
                                            else { await model.mixed(clip, speaker: speaker) }
                                        }
                                    }
                                }
                                Button("Dismiss") { dismiss(); Task { await model.suppress(speaker, reason: nil) } }
                            }
                            if speaker.personID != nil { Button("Forget Voice…", role: .destructive) { confirmForget = true } }
                        } label: { Label("More", systemImage: "ellipsis") }
                    }
                }
            }
            .alert("New Person", isPresented: $naming) {
                TextField("Name", text: $newName).textInputAutocapitalization(.words)
                Button("Add") {
                    let name = newName
                    dismiss()
                    Task { if let chooseNewPerson { await chooseNewPerson(name) } else { await model.assign(speaker, toNewPersonNamed: name) } }
                }.disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .alert(speaker.personName.map { "Forget \($0)’s Voice?" } ?? "Forget This Voice?", isPresented: $confirmForget) {
                Button("Forget Voice", role: .destructive) {
                    dismiss()
                    Task { await model.forgetVoice(of: speaker) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Recap stops recognizing it. Names already shown stay.") }
        }
        .modifier(FixToastHost(toasts: model.toasts, bottomPadding: 12))
        .presentationDetents([.medium, .large])
        .task {
            let clean = await model.clips(for: speaker)
            clips = initialClips.isEmpty ? clean : initialClips.filter(clean.contains)
            if clips.isEmpty { clips = clean }
            index = min(model.clipIndex[speaker.number] ?? 0, max(0, clips.count - 1))
        }
        .onChange(of: index) { _, value in model.clipIndex[speaker.number] = value }
    }
    /// The current match first, so confirming it is one tap.
    private var orderedPeople: [SpeakerPerson] {
        guard let current = speaker.personID else { return model.people }
        if correcting { return model.people.filter { $0.id != current } }
        return model.people.filter { $0.id == current } + model.people.filter { $0.id != current }
    }
    /// The current/likely match remains first; search only narrows that established ordering.
    private var filteredPeople: [SpeakerPerson] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return orderedPeople }
        return orderedPeople.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    private func choose(_ person: SpeakerPerson) {
        dismiss()
        Task { if let choosePerson { await choosePerson(person) } else { await model.assign(speaker, to: person) } }
    }
}

struct PersonInitial: View {
    let person: SpeakerPerson
    var size: CGFloat = 36
    var body: some View {
        Text(person.initial).font(person.isSelf ? .caption.weight(.semibold) : .headline)
            .foregroundStyle(speakerColor(personID: person.id, isMe: person.isSelf))
            .frame(width: size, height: size)
            .background(speakerColor(personID: person.id, isMe: person.isSelf).opacity(RecapStyle.avatarOpacity), in: Circle())
            .accessibilityHidden(true)
    }
}

/// Search belongs to the person-picking step, rather than the initial listen/confirm decision.
private struct PeopleSearch: ViewModifier {
    @Binding var search: String
    let enabled: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people")
        } else {
            content
        }
    }
}

/// The same reason picker wherever a suggested voice appears; choosing a reason applies it immediately.
struct NonPersonMenu: View {
    var fillsWidth = false
    /// Inside another menu (⋯, long-press): the reasons are listed in place. A Menu nested in a menu closed itself as it
    /// opened, so TV, Background and Other could not be picked.
    var inMenu = false
    let choose: (NonPersonReason) -> Void
    var body: some View {
        if inMenu {
            Section("Not a Person") { ForEach(NonPersonReason.allCases, id: \.self) { reason in Button(reason.voiceMenuTitle) { choose(reason) } } }
        } else { menu }
    }
    private var menu: some View {
        Menu {
            ForEach(NonPersonReason.allCases, id: \.self) { reason in Button(reason.voiceMenuTitle) { choose(reason) } }
        } label: { Text("Not a Person").frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: fillsWidth ? 34 : RecapStyle.minimumTapTarget).contentShape(Rectangle()) }
    }
}

extension NonPersonReason {
    var voiceMenuTitle: String {
        switch self {
        case .media: return "TV or Media"
        case .background: return "Background Noise"
        case .voiceAssistant: return "Voice Assistant"
        case .other: return "Other"
        }
    }
}

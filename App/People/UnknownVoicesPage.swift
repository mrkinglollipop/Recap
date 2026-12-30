import SwiftUI

struct UnknownVoicesPage: View {
    @StateObject var model: UnknownVoicesModel
    let playback: SpeakerClipPlayback?
    var onClose: (() -> Void)?
    var closeLabel = "Cancel"
    private let initialSplitting: Bool
    private let initialSplitSelection: Set<Int64>
    @State private var conversationPick: ConversationVoicePick?
    @State private var detailID: Int64?
    @State private var selecting: Bool
    @State private var picked: Set<Int64>
    @State private var showAll = false
    @State private var reviewing: VoiceGroup?
    @State private var naming: VoiceGroupsPick?
    @State private var compactColumn: NavigationSplitViewColumn
    @State private var notPeopleOpen: Bool
    @State private var shortOpen = false
    @State private var openGroups: Set<String>
    @State private var clips: [Int: SpeakerClip?] = [:]
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    init(model: UnknownVoicesModel, playback: SpeakerClipPlayback?, onClose: (() -> Void)? = nil, closeLabel: String = "Cancel",
         initialSelection: Int64? = nil, selecting: Bool = false, picked: Set<Int64> = [],
         initialSplitting: Bool = false, initialSplitSelection: Set<Int64> = [],
         notPeopleOpen: Bool = false, openGroups: Set<String> = []) {
        _notPeopleOpen = State(initialValue: notPeopleOpen); _openGroups = State(initialValue: openGroups)
        self.initialSplitting = initialSplitting; self.initialSplitSelection = initialSplitSelection
        _model = StateObject(wrappedValue: model); self.playback = playback; self.onClose = onClose; self.closeLabel = closeLabel
        _detailID = State(initialValue: initialSelection); _selecting = State(initialValue: selecting); _picked = State(initialValue: picked)
        _compactColumn = State(initialValue: initialSelection == nil ? .sidebar : .detail)
    }
    private var eligible: [VoiceGroup] { model.groups.filter { !$0.isShort && $0.conversations.contains { $0.clip != nil } } }
    /// VOICE3: the TV group, then plain rows (similar voices joined into one) split into several and once.
    private var mediaGroups: [VoiceGroup] { eligible.filter { model.backlog.media.contains($0.id) } }
    private var backlogRows: [[VoiceGroup]] {
        let elsewhere = model.reviewedElsewhere
        let open = eligible.filter { !elsewhere.contains($0.id) }
        let byID = Dictionary(uniqueKeysWithValues: open.map { ($0.id, $0) })
        // Each similar set, cut to the voices still open here: when its leader is shown in another group, the next
        // remaining voice leads, so no member drops out of the list.
        var setOf: [Int64: [VoiceGroup]] = [:]
        for members in model.backlog.similar.values {
            let set = members.compactMap { byID[$0] }
            for group in set { setOf[group.id] = set }
        }
        return open.compactMap { group in
            guard let set = setOf[group.id] else { return [group] }
            return set.first?.id == group.id ? set : nil
        }
    }
    private static func conversations(_ set: [VoiceGroup]) -> Int { Set(set.flatMap { $0.conversations.map(\.id) }).count }
    private var selectedGroups: [VoiceGroup] { model.groups.filter { picked.contains($0.id) } }
    var body: some View {
        Group {
            if model.conversationID != nil { conversationList }
            else { library }
        }
    }
    private var conversationList: some View {
        let sections = ConversationVoiceSections(model.conversationSpeakers)
        return NavigationStack {
            List { RecapRows {
                if !sections.people.isEmpty {
                    Section {
                        ForEach(sections.people, id: \.number) { speaker in
                            ConversationPersonRow(speaker: speaker, justNamed: model.speakers.justNamed == speaker.number,
                                                  open: { conversationPick = ConversationVoicePick(speaker: speaker) }) { personMenu(speaker) }
                                .contextMenu { personMenu(speaker) }
                        }
                    } header: { Text("People") }
                }
                if !sections.short.isEmpty {
                    Section {
                        Button { withAnimation(.snappy) { shortOpen.toggle() } } label: {
                            ConversationFoldRow(count: sections.short.count, open: shortOpen, title: "Short voices", symbol: "waveform")
                        }.buttonStyle(.plain).accessibilityIdentifier("voices.conversation.short")
                        if shortOpen {
                            ForEach(sections.short, id: \.number) { speaker in
                                ConversationPersonRow(speaker: speaker, justNamed: model.speakers.justNamed == speaker.number,
                                                      open: { conversationPick = ConversationVoicePick(speaker: speaker) }) { personMenu(speaker) }
                                    .contextMenu { personMenu(speaker) }
                            }
                        }
                    } footer: {
                        if !shortOpen { Text("Brief or distant voices, a few seconds each: too little to recognize. Open to name one.") }
                    }
                }
                if !sections.notPeople.isEmpty {
                    Section {
                        Button { withAnimation(.snappy) { notPeopleOpen.toggle() } } label: {
                            ConversationFoldRow(count: sections.notPeopleCount, open: notPeopleOpen)
                        }.buttonStyle(.plain).accessibilityIdentifier("voices.conversation.notPeople")
                        if notPeopleOpen {
                            ForEach(sections.notPeople) { group in
                                if group.isMerged {
                                    Button { withAnimation(.snappy) { openGroups.formSymmetricDifference([group.id]) } } label: {
                                        ConversationGroupRow(group: group, open: openGroups.contains(group.id))
                                    }.buttonStyle(.plain)
                                    if openGroups.contains(group.id) {
                                        ForEach(group.voices, id: \.number) { voice in clipRow(voice, title: nil, sections: sections) }
                                    }
                                } else if let voice = group.voices.first {
                                    clipRow(voice, title: group.title, sections: sections)
                                }
                            }
                        }
                    } footer: {
                        if !notPeopleOpen { Text("Background noise, TV and dismissed voices. Recap won’t ask to name them.") }
                    }
                }
            } }.recapGroupedList()
            .navigationTitle("Voices in This Conversation").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onClose { ToolbarItem(placement: .cancellationAction) { Button(closeLabel, action: onClose) } }
            }
            .modifier(FixToastInset(toasts: model.toasts))
        }
        .sheet(item: $conversationPick) { pick in
            WhoIsThisSheet(speaker: pick.speaker, model: model.speakers, playback: playback,
                           allowsDisposition: pick.speaker.suppressedProfileID == nil)
        }
        .task { await model.reload() }
        .onDisappear { model.player.stop() }
    }
    /// Long-press and ⋯ on a person row: the same actions as before VCE1.
    @ViewBuilder private func personMenu(_ speaker: ConversationSpeaker) -> some View {
        Button("Name…") { conversationPick = ConversationVoicePick(speaker: speaker) }
        NonPersonMenu(inMenu: true) { reason in Task { await model.speakers.suppress(speaker, reason: reason) } }
        Button("Dismiss") { Task { await model.speakers.suppress(speaker, reason: nil) } }
    }
    private func clipRow(_ voice: ConversationSpeaker, title: String?, sections: ConversationVoiceSections) -> some View {
        let detail = voice.namingDismissed && voice.nonPersonReason == nil
            ? "Dismissed · \(ConversationVoiceSections.clock(voice.seconds))" : sections.clipDetail(voice)
        let action = voice.namingDismissed && voice.nonPersonReason == nil ? "Restore" : "Mark as Person"
        return ConversationClipRow(title: title, detail: detail, action: action, clip: clips[voice.number] ?? nil, player: model.player,
            canPlay: playback != nil, indented: title == nil,
            play: { Task { await play(voice) } },
            open: { openNonPerson(voice) },
            restore: { Task { await model.restore(voice) } })
            .swipeActions(edge: .trailing) {
                Button(action) { Task { await model.restore(voice) } }.tint(.accentColor)
            }
    }
    /// Tapping a not-people row restores it and opens Who is this?, as before VCE1.
    private func openNonPerson(_ speaker: ConversationSpeaker) {
        guard speaker.suppressedProfileID != nil else { conversationPick = ConversationVoicePick(speaker: speaker); return }
        Task {
            await model.restore(speaker)
            if let restored = model.restoredSpeaker(for: speaker) { conversationPick = ConversationVoicePick(speaker: restored) }
        }
    }
    /// The clip Who is this? would load first for this voice, fetched on the first tap.
    private func play(_ speaker: ConversationSpeaker) async {
        if clips[speaker.number] == nil { clips[speaker.number] = await model.speakers.clips(for: speaker).first }
        if let clip = clips[speaker.number] ?? nil { model.player.toggle(clip, playback: playback) }
    }
    private var library: some View {
        NavigationStack {
            List { RecapRows {
                if selecting {
                    // The same voices the page lists, in the same groups: not a separate list of every pending voice.
                    // Voices under "Sounds Like Someone You Know" are answered with that person's Confirm instead.
                    let media = mediaGroups, open = backlogRows.flatMap { $0 }
                    if !media.isEmpty { Section("Sounds Like TV or Background") { ForEach(media) { group in groupRow(group) } } }
                    if !open.isEmpty { Section("Unnamed Voices") { ForEach(open) { group in groupRow(group) } } }
                } else {
                    backlogSections
                }
                if !selecting {
                    Section {
                        NavigationLink { NotPeopleVoicesPage(model: model, playback: playback) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "tv").foregroundStyle(.recapQuiet).frame(width: 40).accessibilityHidden(true)
                                Text("Not People"); Spacer(); Text("\(model.suppressed.count)").foregroundStyle(.recapQuiet)
                            }.frame(minHeight: 44)
                        }.accessibilityIdentifier("voices.notPeople")
                    }
                }
            } }.recapGroupedList()
            .navigationTitle(selecting ? "\(picked.count) Selected" : "Unknown Voices").navigationBarTitleDisplayMode(.inline)
            .toolbar { listToolbar }
            .hidesTabBarWhileSelecting(selecting)
            .overlay {
                if let error = model.error {
                    ContentUnavailableView { Label(error, systemImage: "waveform") } actions: { Button("Try Again") { Task { await model.reload() } } }
                } else if model.loaded && !model.hasContent {
                    ContentUnavailableView("No Unknown Voices", systemImage: "waveform", description: Text("Voices you haven’t named will appear here."))
                }
            }
        }
        .disabled(model.busy)
        .modifier(FixToastHost(toasts: model.toasts, bottomPadding: selecting ? 64 : 12))
        .sheet(item: $reviewing) { group in
            WhoIsThisSheet(speaker: group.speaker, model: model.speakers, playback: playback,
                           initialClips: group.conversations.compactMap(\.clip).sorted { ($0.end - $0.start) > ($1.end - $1.start) },
                           chooseMixed: { await model.mixed(group) })
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $naming) { pick in voiceNamingSheet(pick.groups, model: model, playback: playback) }
        .task { await model.reload() }
        .onDisappear { model.player.stop() }
        .onChange(of: model.groups) { _, groups in
            picked.formIntersection(Set(groups.map(\.id)))
            if selecting && picked.isEmpty { selecting = false }
        }
    }
    @ViewBuilder private var backlogSections: some View {
        let left = eligible.count, sorted = model.backlog.sorted
        if left + sorted > 0 {
            Section {
                VStack(alignment: .leading, spacing: RecapSpacing.small) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(left == 1 ? "1 voice left" : "\(left) voices left").font(.headline)
                        Spacer(minLength: 8)
                        Text("\(sorted) sorted").font(.subheadline).foregroundStyle(.recapQuiet).monospacedDigit()
                    }
                    ProgressView(value: Double(sorted), total: Double(max(1, left + sorted)))
                }.padding(.vertical, RecapSpacing.xSmall).accessibilityElement(children: .combine)
                    .accessibilityIdentifier("voices.progress")
            }
        }
        let media = mediaGroups
        if !media.isEmpty {
            Section {
                NavigationLink { MediaVoicesReview(groups: media, model: model, playback: playback) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "tv").font(.body.weight(.semibold)).foregroundStyle(.orange)
                            .frame(width: 40, height: 40).background(Color.orange.opacity(RecapStyle.avatarOpacity), in: Circle()).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                            Text(media.count == 1 ? "1 voice" : "\(media.count) voices")
                            Text(conversationCount(Self.conversations(media))).font(.subheadline).foregroundStyle(.recapQuiet)
                        }
                        Spacer(minLength: 8)
                        Button("Mark All") { Task { await model.markMedia(media) } }
                            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small)
                            .accessibilityIdentifier("voices.media.markAll")
                    }.frame(minHeight: 52)
                }.accessibilityIdentifier("voices.media")
            } header: { Text("Sounds Like TV or Background") } footer: {
                Text("Distant or background audio, or close to voices you marked TV.")
            }
        }
        if !model.known.isEmpty {
            Section("Sounds Like Someone You Know") {
                ForEach(model.known, id: \.personID) { person in knownRow(person) }
            }
        }
        let rows = backlogRows
        let several = rows.filter { Self.conversations($0) >= 2 }, once = rows.filter { Self.conversations($0) < 2 }
        if !several.isEmpty {
            Section {
                ForEach(several, id: \.first!.id) { set in backlogRow(set) }
            } header: { Text("Heard in Several Conversations") }
        }
        if !once.isEmpty {
            Section("Heard Once") {
                ForEach(showAll ? once : Array(once.prefix(3)), id: \.first!.id) { set in backlogRow(set) }
                if !showAll && once.count > 3 {
                    Button("Show \(once.count - 3) More") { showAll = true }
                        .frame(minHeight: 44).accessibilityIdentifier("voices.showMore")
                }
            }
        }
    }
    private func knownRow(_ person: PersonVoiceModel) -> some View {
        NavigationLink { KnownVoicesReview(person: person, playback: playback) } label: {
            HStack(spacing: 12) {
                Avatar(name: person.name, personID: person.personID, isSelf: person.isSelf)
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    Text(person.isSelf ? "Are These You?" : "Are These \(person.name)?")
                    Text(person.checks.count == 1 ? "1 voice" : "\(person.checks.count) voices").font(.subheadline).foregroundStyle(.recapQuiet)
                }
                Spacer(minLength: 8)
                Button("Confirm All") { let checks = person.checks; Task { await person.confirm(checks) } }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).disabled(!person.canCheck)
            }.frame(minHeight: 52)
        }.accessibilityIdentifier("voices.known.\(person.personID)")
    }
    /// One row per voice, or per set of similar voices: naming it names each of them.
    private func backlogRow(_ set: [VoiceGroup]) -> some View {
        let lead = set[0]
        let title = set.count == 1 ? lead.name : "\(lead.name) + \(set.count - 1) similar"
        let seconds = set.reduce(0) { $0 + $1.seconds }
        let length = seconds >= 60 ? "\(Int(seconds / 60)) min" : "\(Int(seconds.rounded())) sec"
        let count = Self.conversations(set)
        let detail = count >= 2 ? "\(conversationCount(count)) · \(length)" : length
        return VoiceGroupRow(group: lead, title: title, detail: detail,
                             clip: lead.conversations.compactMap(\.clip).max { ($0.end - $0.start) < ($1.end - $1.start) },
                             player: model.player, playback: playback)
            .contentShape(Rectangle())
            .onTapGesture { if set.count == 1 { reviewing = lead } else { naming = VoiceGroupsPick(groups: set) } }
            .accessibilityAction(named: "Review Voice") { if set.count == 1 { reviewing = lead } else { naming = VoiceGroupsPick(groups: set) } }
            .swipeActions(edge: .leading) {
                Button { Task { await model.markMedia(set) } } label: { Label("TV", systemImage: "tv") }.tint(.orange)
            }
            .swipeActions(edge: .trailing) { Button("Not Important") { Task { await model.suppress(set, reason: nil) } }.tint(.secondary) }
    }
    @ViewBuilder private func groupRow(_ group: VoiceGroup) -> some View {
        if selecting {
            Button {
                if !picked.insert(group.id).inserted { picked.remove(group.id) }
            } label: { VoiceGroupRow(group: group, selecting: true, selected: picked.contains(group.id)) }
                .buttonStyle(.plain).accessibilityAddTraits(picked.contains(group.id) ? .isSelected : [])
        } else {
            VoiceGroupRow(group: group, clip: group.conversations.compactMap(\.clip).max { ($0.end - $0.start) < ($1.end - $1.start) },
                          player: model.player, playback: playback)
                .contentShape(Rectangle()).onTapGesture { reviewing = group }
                // The combined row activates its Play button, so VoiceOver opens the review here.
                .accessibilityAction(named: "Review Voice") { reviewing = group }
                .swipeActions { Button("Not important") { Task { await model.suppress([group], reason: nil) } }.tint(.secondary) }
        }
    }
    @ToolbarContentBuilder private var listToolbar: some ToolbarContent {
        if let onClose {
            ToolbarItem(placement: .cancellationAction) { Button(closeLabel, action: onClose) }
        }
        ToolbarItem(placement: .primaryAction) {
            Button(selecting ? "Done" : "Select") { selecting.toggle(); picked = [] }
                .disabled(!selecting && model.groups.isEmpty)
        }
        if selecting {
            ToolbarItemGroup(placement: .bottomBar) {
                NonPersonMenu { reason in
                    let groups = selectedGroups
                    Task { await model.suppress(groups, reason: reason); picked = []; selecting = false }
                }.disabled(selectedGroups.isEmpty)
                Spacer()
                Button("Name \(picked.count)") { naming = VoiceGroupsPick(groups: selectedGroups) }
                    .buttonStyle(.borderedProminent).disabled(selectedGroups.isEmpty)
            }
        }
    }
}

struct VoiceGroupRow: View {
    let group: VoiceGroup
    var title: String? = nil
    var detail: String? = nil
    var selecting = false
    var selected = false
    var clip: SpeakerClip? = nil
    var player: VoiceReviewPlayback? = nil
    var playback: SpeakerClipPlayback? = nil
    var body: some View {
        HStack(spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : .secondary).accessibilityHidden(true)
            }
            VoiceGroupBadge()
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Text(title ?? group.name).foregroundStyle(.primary)
                Text(detail ?? group.detail).font(.subheadline).foregroundStyle(.recapQuiet)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let clip {
                Button { player?.toggle(clip, playback: playback) } label: {
                    Image(systemName: player?.clip == clip ? "stop.fill" : "play.fill").frame(width: 44, height: 44)
                }.buttonStyle(.borderless).accessibilityLabel(player?.clip == clip ? "Stop Clip" : "Play Clip")
            }
        }.frame(minHeight: 52).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

struct VoiceGroupBadge: View {
    var large = false
    var body: some View {
        Image(systemName: "waveform").font(large ? .largeTitle.weight(.semibold) : .body.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge).foregroundStyle(speakerColor(personID: nil))
            .frame(width: large ? 84 : 40, height: large ? 84 : 40)
            .background(speakerColor(personID: nil).opacity(RecapStyle.avatarOpacity), in: Circle()).accessibilityHidden(true)
    }
}

private struct VoiceGroupsPick: Identifiable {
    let id = UUID()
    let groups: [VoiceGroup]
}

@MainActor @ViewBuilder private func voiceNamingSheet(_ groups: [VoiceGroup], model: UnknownVoicesModel, playback: SpeakerClipPlayback?) -> some View {
    if let first = groups.first {
        WhoIsThisSheet(speaker: first.speaker, model: model.speakers, playback: playback,
            choosePerson: { await model.name(groups, person: $0) }, chooseNewPerson: { await model.name(groups, newName: $0) }, allowsDisposition: false)
            .onAppear { model.player.stop() }
    }
}

struct UnknownVoiceCard: View {
    let group: VoiceGroup
    @ObservedObject var model: UnknownVoicesModel
    let playback: SpeakerClipPlayback?
    @State var splitting = false
    @State var picked: Set<Int64> = []
    @State private var naming = false
    @State private var editingConversation: VoiceGroupConversation?
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        List { RecapRows {
            Section {
                VStack(spacing: 12) {
                    VoiceGroupBadge(large: true)
                    Text(group.conversations.count == 1 ? "Heard in one conversation" : "Same voice in \(group.conversations.count) conversations")
                        .font(.title2.bold()).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    if splitting {
                        Text("Pick the clips that are a different voice.").foregroundStyle(.recapQuiet)
                        Button("Cancel") { splitting = false; picked = [] }.frame(minHeight: 44)
                    } else {
                        Button { naming = true } label: { Text("Name Them").frame(maxWidth: .infinity, minHeight: 34) }.buttonStyle(.borderedProminent)
                        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                        layout {
                            Button { splitting = true } label: { Text("Not the Same").frame(maxWidth: .infinity, minHeight: 34) }
                                .disabled(group.conversations.count < 2)
                            NonPersonMenu(fillsWidth: true) { reason in Task { await model.suppress([group], reason: reason) } }
                        }.buttonStyle(.bordered)
                    }
                }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
            }
            Section("One Clip per Conversation") {
                ForEach(group.conversations) { conversation in
                    HStack(spacing: 12) {
                        if splitting {
                            Button {
                                if !picked.insert(conversation.id).inserted { picked.remove(conversation.id) }
                            } label: {
                                Image(systemName: picked.contains(conversation.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).frame(width: 44, height: 44)
                            }.buttonStyle(.plain).accessibilityLabel("Split Off \(conversation.title)")
                                .accessibilityAddTraits(picked.contains(conversation.id) ? .isSelected : [])
                        }
                        VStack(alignment: .leading) {
                            VoiceGroupClipRow(clip: conversation.clip, text: conversation.text,
                                subtitle: "\(dayLabel(conversation.at)) · \(conversation.title)", playback: playback, player: model.player)
                            Button("This is…") { editingConversation = conversation }.frame(minHeight: 44)
                        }
                    }
                    .contextMenu {
                        if conversation.clip != nil {
                            Button("Mixed Voices") { Task { await model.mixed(group) } }
                        }
                    }
                }
            }
        } }.recapGroupedList()
        .navigationTitle(group.name).navigationBarTitleDisplayMode(.inline)
        .hidesTabBarWhileSelecting(splitting)
        .toolbar {
            if splitting {
                ToolbarItem(placement: .bottomBar) {
                    Button("Split Off \(picked.count)") {
                        let ids = picked
                        Task { await model.split(group, conversations: ids); splitting = false; picked = [] }
                    }.buttonStyle(.borderedProminent).disabled(picked.isEmpty || model.busy)
                }
            }
        }
        .sheet(item: $editingConversation) { conversation in
            WhoIsThisSheet(speaker: group.speakerFor(conversation), model: model.speakers, playback: playback,
                initialClips: conversation.clip.map { [$0] } ?? [])
        }
        .sheet(isPresented: $naming) { voiceNamingSheet([group], model: model, playback: playback) }
        .disabled(model.busy)
        .onDisappear { model.player.stop() }
    }
}

private extension VoiceGroup {
    func speakerFor(_ conversation: VoiceGroupConversation) -> ConversationSpeaker {
        ConversationSpeaker(number: speaker.number, turnIDs: conversation.turnIDs, personID: nil, personName: nil, isOwner: false,
                            assignment: .none, confidence: nil, seconds: 0, firstStart: conversation.at, clusters: [id])
    }
}

struct VoiceGroupClipRow: View {
    let clip: SpeakerClip?
    let text: String
    let subtitle: String
    let playback: SpeakerClipPlayback?
    @ObservedObject var player: VoiceReviewPlayback
    private var playing: Bool { clip != nil && player.clip == clip }
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        HStack(alignment: .top, spacing: RecapSpacing.medium) {
            ClipPlayButton(isPlaying: playing) { if let clip { player.toggle(clip, playback: playback) } }
                .disabled(clip == nil || playback == nil)
                .accessibilityHint(subtitle)
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                if !text.isEmpty { Text("“\(text)”").lineLimit(type.isAccessibilitySize ? nil : 3) }
                Text(subtitle).font(.subheadline).foregroundStyle(.recapQuiet)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: RecapSpacing.xSmall)
        }.frame(minHeight: 56)
    }
}

/// NP1's saved dispositions, using its restore action, samples and the same toast host.
struct NotPeopleVoicesPage: View {
    @State private var editing: SuppressedVoice?
    @ObservedObject var model: UnknownVoicesModel
    let playback: SpeakerClipPlayback?
    var body: some View {
        List { RecapRows {
            ForEach(["non_person", "dismissed"], id: \.self) { kind in
                let voices = model.suppressed.filter { $0.kind == kind }
                if !voices.isEmpty {
                    Section(kind == "non_person" ? "Not People" : "Dismissed Voices") {
                        ForEach(voices) { voice in
                            VStack(alignment: .leading, spacing: 8) {
                                VoiceGroupClipRow(clip: voice.clip, text: voice.text, subtitle: voice.title, playback: playback, player: model.player)
                                Button("This is…") { editing = voice }.frame(minHeight: 44)
                                Button("Undo \(voice.title)") { Task { await model.speakers.undoVoice(.profile(voice.id)) } }.frame(minHeight: 44)
                            }
                        }
                    }
                }
            }
        } }.recapGroupedList().navigationTitle("Not People").navigationBarTitleDisplayMode(.inline)
            .sheet(item: $editing) { voice in
                WhoIsThisSheet(speaker: ConversationSpeaker(number: 0, turnIDs: voice.turnIDs, personID: nil, personName: nil, isOwner: false,
                    assignment: .none, confidence: nil, seconds: 0, firstStart: voice.clip?.start ?? 0), model: model.speakers,
                    playback: playback, initialClips: voice.clip.map { [$0] } ?? [])
            }
            .onDisappear { model.player.stop() }
    }
}

private struct ConversationVoicePick: Identifiable {
    let id = UUID()
    let speaker: ConversationSpeaker
}

/// VOICE3: the TV group opened. Every voice is marked unless the owner keeps it with ✕.
struct MediaVoicesReview: View {
    let groups: [VoiceGroup]
    @ObservedObject var model: UnknownVoicesModel
    let playback: SpeakerClipPlayback?
    @ObservedObject private var player: VoiceReviewPlayback
    @State private var kept: Set<Int64> = []
    @State private var touched = false
    @State private var naming: VoiceGroup?
    init(groups: [VoiceGroup], model: UnknownVoicesModel, playback: SpeakerClipPlayback?) {
        self.groups = groups; self.model = model; self.playback = playback; player = model.player
    }
    @Environment(\.dismiss) private var dismiss
    private var marked: [VoiceGroup] { groups.filter { !kept.contains($0.id) } }
    var body: some View {
        List { RecapRows {
            Section {
                ForEach(groups) { group in
                    let clip = group.conversations.compactMap(\.clip).max { ($0.end - $0.start) < ($1.end - $1.start) }
                    let words = group.conversations.first { $0.clip == clip }
                    HStack(alignment: .top, spacing: RecapSpacing.medium) {
                        ClipPlayButton(isPlaying: clip != nil && player.clip == clip) {
                            if let clip { player.toggle(clip, playback: playback) }
                        }.disabled(clip == nil || playback == nil)
                        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                            Text(words.map { $0.text.isEmpty ? group.name : "“\($0.text)”" } ?? group.name).lineLimit(3)
                                .foregroundStyle(kept.contains(group.id) ? .secondary : .primary)
                            Text(words.map { "\(ConversationGrouping.dayHeading(Date(timeIntervalSince1970: Double($0.at) / 1000), now: .now)) · \($0.title)" } ?? group.detail)
                                .font(.subheadline).foregroundStyle(.recapQuiet)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if kept.contains(group.id) {
                            Button("Name…") { naming = group }
                                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                                .accessibilityIdentifier("voices.media.name")
                        }
                        Button {
                            let keep = kept.insert(group.id).inserted
                            if !keep { kept.remove(group.id) }
                            touched = true
                            Task { await model.keep(group, asPerson: keep) }
                        } label: {
                            Image(systemName: kept.contains(group.id) ? "arrow.uturn.backward" : "xmark")
                                .frame(width: RecapStyle.minimumTapTarget, height: RecapStyle.minimumTapTarget)
                                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                        }.buttonStyle(.plain).accessibilityLabel(kept.contains(group.id) ? "Mark \(group.name) Too" : "Keep \(group.name)")
                    }.frame(minHeight: 56)
                }
            } footer: {
                Text("Voices left marked move to Not People, where you can restore them.")
            }
            Section {
                Button {
                    let groups = marked
                    Task { await model.markMedia(groups); dismiss() }
                } label: {
                    Text(marked.count == 1 ? "Mark 1 as TV or Background" : "Mark \(marked.count) as TV or Background")
                        .font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                }.disabled(marked.isEmpty || model.busy).accessibilityIdentifier("voices.media.mark")
            }
        } }.recapGroupedList()
        .navigationTitle("TV or Background").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $naming) { group in
            WhoIsThisSheet(speaker: group.speaker, model: model.speakers, playback: playback,
                           initialClips: group.conversations.compactMap(\.clip).sorted { ($0.end - $0.start) > ($1.end - $1.start) })
                .presentationDetents([.medium, .large])
        }
        .onDisappear {
            player.stop()
            // ✕ saved without a reload so the rows stayed here; the page catches up once this screen closes.
            if touched { Task { await model.reload() } }
        }
    }
}

/// VOICE3: "Are these you?" opened from Unknown Voices: the person page's own review.
struct KnownVoicesReview: View {
    @ObservedObject var person: PersonVoiceModel
    let playback: SpeakerClipPlayback?
    var body: some View {
        List { RecapRows { VoiceReviewSection(name: person.name, model: person, playback: playback) } }.recapGroupedList()
            .navigationTitle(person.isSelf ? "Your Voice" : person.name).navigationBarTitleDisplayMode(.inline)
            .overlay {
                if person.loaded && person.checks.isEmpty {
                    ContentUnavailableView("All Done", systemImage: "checkmark.circle", description: Text("No more voices to check."))
                }
            }
            .modifier(FixToastHost(toasts: person.toasts, bottomPadding: 12))
    }
}

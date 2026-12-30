import SwiftUI
import os

/// What the voice page needs from DZ1. `SpeakerStore` is the real one.
protocol VoiceProfileReading: AnyObject {
    func profile(personID: Int64) throws -> VoiceProfileSummary?
    func voiceClips(personID: Int64, limit: Int) throws -> [VoiceClip]
    func removeClip(turnID: Int64, personID: Int64) throws
    func forgetVoice(personID: Int64) throws
    /// SPK1: the auto matches worth confirming ("Check these").
    func suggestions(personID: Int64, limit: Int) throws -> [VoiceCheck]
    func voiceChecks(personID: Int64, limit: Int) throws -> [VoiceCheck]
    /// SPK1: "Recognized in N conversations".
    func recognizedConversations(personID: Int64) throws -> Int
    /// NA1: off, the person is named only where the owner tags them (`SpeakerStore.setNamesAutomatically`).
    func namesAutomatically(personID: Int64) throws -> Bool
    func setNamesAutomatically(_ on: Bool, personID: Int64) throws
}
extension VoiceProfileReading {
    func suggestions(personID: Int64, limit: Int) throws -> [VoiceCheck] { try voiceChecks(personID: personID, limit: limit) }
    func voiceChecks(personID: Int64, limit: Int) throws -> [VoiceCheck] { [] }
    func recognizedConversations(personID: Int64) throws -> Int { 0 }
    func namesAutomatically(personID: Int64) throws -> Bool { true }
    func setNamesAutomatically(_ on: Bool, personID: Int64) throws {}
}
extension SpeakerStore: VoiceProfileReading {}

/// SPK1: the clips a voice was learned from, one group per day, newest day first; inside a day the longest clips
/// come first, so the folded list shows the best three.
struct VoiceDay: Identifiable, Equatable {
    var id: Date { day }
    let day: Date
    let clips: [VoiceClip]
    static let folded = 3
    static func group(_ clips: [VoiceClip], calendar: Calendar = .current) -> [VoiceDay] {
        let byDay = Dictionary(grouping: clips) { (clip: VoiceClip) -> Date in
            calendar.startOfDay(for: Date(timeIntervalSince1970: Double(clip.clip.start) / 1000))
        }
        let days: [VoiceDay] = byDay.map { (day: Date, clips: [VoiceClip]) -> VoiceDay in
            VoiceDay(day: day, clips: clips.sorted { (a: VoiceClip, b: VoiceClip) -> Bool in (a.seconds, a.clip.start) > (b.seconds, b.clip.start) })
        }
        return days.sorted { $0.day > $1.day }
    }
}

@MainActor
final class PersonVoiceModel: ObservableObject {
    @Published private(set) var summary: VoiceProfileSummary?
    @Published private(set) var clips: [VoiceClip] = []
    @Published private(set) var checks: [VoiceCheck] = []
    @Published private(set) var conversations = 0
    @Published private(set) var namesAutomatically = true
    @Published private(set) var loaded = false
    @Published private(set) var suppressed: [SuppressedVoice] = []
    @Published private(set) var mixedClips: [VoiceClip] = []
    /// A failed read is said, and the last values stay: it must never look like a forgotten voice.
    @Published private(set) var loadError: String?
    /// Called after an edit here changes who was recognized, so the person page reloads its list.
    var onEdited: (@MainActor () async -> Void)?
    let personID: Int64
    let store: VoiceProfileReading?
    @Published var name: String
    let isSelf: Bool
    /// The voice page's own toasts: it is not under the Recaps home, which hosts the shared ones.
    let toasts: FixToasts
    /// Confirm and "Not me" go through PT1b's tag, correct and Undo, the same as a recap's labels.
    let speakers: RecapSpeakers
    /// `toasts`: a host page's own toasts, so Confirm All from Unknown Voices shows its Undo there (VOICE3).
    init(personID: Int64, store: VoiceProfileReading?, name: String = "", isSelf: Bool = false, toasts: FixToasts? = nil) {
        self.personID = personID; self.store = store; self.name = name; self.isSelf = isSelf; self.toasts = toasts ?? FixToasts()
        speakers = RecapSpeakers(toasts: self.toasts)
        speakers.configure(store: store as? SpeakerTagging)
        speakers.onChange = { [weak self] in await self?.edited() }
    }
    var learned: Bool { (summary?.samples ?? 0) > 0 }
    var status: String {
        if loadError != nil && summary == nil { return "Couldn’t load voice" }
        guard learned else { return "Not learned yet" }
        return summary?.recognizesAutomatically == true ? "Recognizes automatically" : "Learning"
    }
    func speaker(for clip: VoiceClip) -> ConversationSpeaker {
        ConversationSpeaker(number: 0, turnIDs: [clip.turnID], personID: personID, personName: name,
            isOwner: isSelf, assignment: clip.recognized ? .auto : .owner, confidence: 1,
            seconds: clip.seconds, firstStart: clip.clip.start)
    }
    var days: [VoiceDay] { VoiceDay.group(clips) }
    var canCheck: Bool { speakers.store != nil }
    var profileSpeaker: ConversationSpeaker? {
        guard !clips.isEmpty else { return nil }
        return ConversationSpeaker(number: 0, turnIDs: clips.map(\.turnID), personID: personID, personName: name,
                                   isOwner: isSelf, assignment: .owner, confidence: 1, seconds: 0, firstStart: clips[0].clip.start,
                                   clusters: Array(Set(clips.compactMap(\.cluster))).sorted())
    }
    private struct Snapshot: Sendable {
        var summary: VoiceProfileSummary?
        var clips: [VoiceClip]
        var checks: [VoiceCheck]
        var conversations: Int
        var namesAutomatically: Bool
    }
    /// High enough to be "all": a person's backlog of unsure voices, not a page size.
    static let allSuggestions = 500
    private var reloadRequest = 0
    func reload() async {
        guard let store else { loaded = true; return }
        let id = personID
        reloadRequest += 1
        let request = reloadRequest
        let result: Result<Snapshot, Error>
        do {
            result = .success(try await RecapSpeakers.background {
                // "Are these you?": unsure matches and unnamed voices that sound most like this person (VOICE2).
                // Show all suggestions at once so a single Confirm All or selection can handle a backlog.
                // Answered rows leave; clear matches name themselves.
                try Snapshot(summary: store.profile(personID: id),
                             clips: store.voiceClips(personID: id, limit: 64),
                             checks: store.suggestions(personID: id, limit: Self.allSuggestions),
                             conversations: store.recognizedConversations(personID: id),
                             namesAutomatically: store.namesAutomatically(personID: id))
            })
        } catch { result = .failure(error) }
        guard request == reloadRequest else { return }
        switch result {
        case .success(let value):
            summary = value.summary; clips = value.clips; checks = value.checks; conversations = value.conversations
            namesAutomatically = value.namesAutomatically
            loadError = nil
        case .failure(let error):
            Self.log.error("voice page read failed: \(String(describing: error), privacy: .public)")
            loadError = "Recap couldn’t read this voice. Its samples and tags are still saved."
        }
        suppressed = []; mixedClips = []
        for clip in clips { speakers.quotes[clip.clip] = clip.text }
        for check in checks { speakers.quotes[check.clip] = check.text }
        await speakers.reload()
        loaded = true
    }
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Voice")
    private func edited() async {
        await reload()
        await onEdited?()
    }
    /// NA1: "Name Automatically". Shown at once; a failed write puts the switch back and says so.
    func setNamesAutomatically(_ on: Bool) async {
        guard let store, on != namesAutomatically else { return }
        namesAutomatically = on
        let id = personID
        do {
            try await RecapSpeakers.background { try store.setNamesAutomatically(on, personID: id) }
        } catch {
            Self.log.error("name automatically failed: \(String(describing: error), privacy: .public)")
            namesAutomatically = !on
            loadError = "Recap couldn’t change this setting. Try again."
            return
        }
        await edited()
    }
    /// "That's me" / "That's Dan": the match becomes the owner's tag (and teaches the profile).
    func confirm(_ check: VoiceCheck) async {
        await speakers.assign(check.speaker, to: SpeakerPerson(id: personID, name: isSelf ? "Me" : name, isSelf: isSelf))
    }
    var reviewPerson: SpeakerPerson { SpeakerPerson(id: personID, name: isSelf ? "Me" : name, isSelf: isSelf) }
    func reject(_ check: VoiceCheck) async { await speakers.notThem(check.speaker, person: reviewPerson) }
    func confirm(_ checks: [VoiceCheck]) async { await speakers.assign(checks.map(\.speaker), to: reviewPerson) }
    func mixed(_ clip: VoiceClip) async {
        let sample = ConversationSpeaker(number: 0, turnIDs: [clip.turnID], personID: personID, personName: name,
                                         isOwner: isSelf, assignment: .owner, confidence: 1, seconds: clip.seconds, firstStart: clip.clip.start)
        await speakers.mixed(clip.clip, speaker: sample)
    }
    func remove(_ clip: VoiceClip) async {
        guard let store else { return }
        let id = personID
        do { try await RecapSpeakers.background { try store.removeClip(turnID: clip.turnID, personID: id) } }
        catch { failed("Couldn’t remove the clip", error); return }
        await edited()
    }
    func forget() async {
        guard let store else { return }
        let id = personID
        do {
            try await RecapSpeakers.background {
                try store.forgetVoice(personID: id)
                (store as? SpeakerStore)?.database.checkpoint()
            }
        } catch { failed("Couldn’t unlink the voice", error); return }
        await edited()
    }
    /// Said on the page, never swallowed: nothing changed, so the voice is shown as it was.
    private func failed(_ title: String, _ error: Error) {
        Self.log.error("\(title, privacy: .public): \(String(describing: error), privacy: .public)")
        toasts.show(FixToast(title: title, detail: "Nothing was changed. Please try again."))
    }
}

/// pt02: the Voice row on a person page. PT1a's person page takes this view as its Voice row.
struct PersonVoiceSection: View {
    let name: String
    @StateObject private var model: PersonVoiceModel
    private let playback: SpeakerClipPlayback?
    private let showsChevron: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    init(personID: Int64, name: String, store: VoiceProfileReading?, playback: SpeakerClipPlayback?, showsChevron: Bool = true, isSelf: Bool = false) {
        self.name = name; self.playback = playback; self.showsChevron = showsChevron
        _model = StateObject(wrappedValue: PersonVoiceModel(personID: personID, store: store, name: name, isSelf: isSelf))
    }
    init(name: String, model: PersonVoiceModel, playback: SpeakerClipPlayback?, showsChevron: Bool = true) {
        self.name = name; self.playback = playback; self.showsChevron = showsChevron
        _model = StateObject(wrappedValue: model)
    }
    var body: some View {
        NavigationLink { VoicePage(name: name, model: model, playback: playback) } label: {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                // Person profile refinement: the neutral tile of the Settings redo, so colour keeps its meaning.
                Image(systemName: model.learned ? "waveform.badge.checkmark" : "waveform").font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.primary)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 30, height: 30)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Voice").font(.body).foregroundStyle(.primary)
                    Text(PersonVoiceRows.status(model.status, samples: model.summary?.samples ?? 0)).font(.footnote).foregroundStyle(.recapQuiet)
                }
                if !typeSize.isAccessibilitySize { Spacer() }
                if showsChevron { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.recapQuiet).accessibilityHidden(true) }
            }.frame(minHeight: RecapStyle.minimumTapTarget)
        }.buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens the voice Recap learned")
            .task { await model.reload() }
    }
}

/// The voice page shares the person page’s "Are these NAME?" review; then the clips it learned from, by day, three
/// per day until "Show all"; Forget voice last.
struct VoicePage: View {
    let name: String
    @ObservedObject var model: PersonVoiceModel
    let playback: SpeakerClipPlayback?
    @State private var enrolling = false
    @State private var enrollmentRevision = 0
    @State private var confirmForget = false
    @State private var playing: SpeakerClip?
    @State private var editingClip: VoiceClip?
    @State private var openDays: Set<Date>
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The clock for "Today" and "3 hours ago"; nil is the live clock (screenshots pin it).
    private let fixedNow: Date?
    private var now: Date { fixedNow ?? .now }
    /// Person profile refinement: opened from "4 clips might be Theo · Review", the page scrolls to the review once.
    private let focusReview: Bool
    @State private var focused = false
    init(name: String, model: PersonVoiceModel, playback: SpeakerClipPlayback?, openDays: Set<Date> = [], now: Date? = nil,
         focusReview: Bool = false) {
        self.name = name; self.model = model; self.playback = playback; fixedNow = now; self.focusReview = focusReview
        _openDays = State(initialValue: openDays)
    }
    var body: some View {
        ScrollViewReader { proxy in
            page.onChange(of: model.checks.first?.id) { _, first in
                guard focusReview, !focused, let first else { return }
                focused = true
                withAnimation { proxy.scrollTo(first, anchor: .center) }
            }
            .onAppear {
                guard focusReview, !focused, let first = model.checks.first?.id else { return }
                focused = true
                proxy.scrollTo(first, anchor: .center)
            }
        }
    }
    private var page: some View {
        List { RecapRows {
            Section {
                VStack(spacing: 10) {
                    Text(model.isSelf ? "Me" : String(name.first.map { String($0) } ?? "?").uppercased())
                        .font(model.isSelf ? .title.bold() : .largeTitle.bold())
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(speakerColor(personID: model.personID, isMe: model.isSelf))
                        .frame(width: 84, height: 84)
                        .background(speakerColor(personID: model.personID, isMe: model.isSelf).opacity(RecapStyle.avatarOpacity), in: Circle()).accessibilityHidden(true)
                    Text(model.isSelf ? "Your voice" : name).font(.title.bold()).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(model.status).font(.headline).multilineTextAlignment(.center)
                    if !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.recapQuiet).multilineTextAlignment(.center) }
                    if let error = model.loadError {
                        Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Try Again") { Task { await model.reload() } }.frame(minHeight: 44)
                    }
                }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
            }
            // NA1: put the action above the review list, which can hold hundreds of rows.
            if !model.isSelf && model.store != nil {
                Section {
                    Toggle("Name Automatically", isOn: Binding(get: { model.namesAutomatically },
                                                               set: { on in Task { await model.setNamesAutomatically(on) } }))
                        .frame(minHeight: 44)
                } footer: {
                    Text("When this is off, Recap names \(name) only where you tag them. The saved voice stays.")
                }
            }
            VoiceReviewSection(name: name, model: model, playback: playback, now: now)
            Section { Button("Record a Voice Sample", systemImage: "mic.badge.plus") { enrolling = true }.frame(minHeight: 44) }
            VoiceSamplesSection(personID: model.personID, name: name, store: model.store as? SpeakerStore, revision: enrollmentRevision + (model.summary?.samples ?? 0), onChange: { await model.reload() })
            let days = model.days
            ForEach(days) { day in
                Section {
                    let open = openDays.contains(day.day)
                    ForEach(open ? day.clips : Array(day.clips.prefix(VoiceDay.folded))) { clip in clipRow(clip) }
                    if day.clips.count > VoiceDay.folded {
                        Button(open ? "Show Fewer" : "Show All \(day.clips.count)") {
                            if open { openDays.remove(day.day) } else { openDays.insert(day.day) }
                        }.frame(minHeight: 44)
                    }
                } header: {
                    Text("\(ConversationGrouping.dayHeading(day.day, now: now)) · \(day.clips.count) \(day.clips.count == 1 ? "clip" : "clips")")
                } footer: {
                    if day.id == days.last?.id { Text("Corrections improve recognition automatically. Tap This is… to change a clip.") }
                }
            }

        } }.recapGroupedList()
        .navigationTitle("Voice").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu { Button("Forget Voice…", role: .destructive) { confirmForget = true } }
                label: { Label("More", systemImage: "ellipsis") }
            }
        }
        .sheet(isPresented: $enrolling, onDismiss: { enrollmentRevision += 1; Task { await model.reload() } }) {
            VoiceEnrollmentView(model: VoiceEnrollmentModel(personID: model.personID, name: name, store: model.store as? SpeakerStore))
        }
        .sheet(item: $editingClip) { clip in
            WhoIsThisSheet(speaker: model.speaker(for: clip), model: model.speakers, playback: playback,
                initialClips: [clip.clip])
        }
        .alert("Forget \(model.isSelf ? "Your" : name + "’s") Voice?", isPresented: $confirmForget) {
            Button("Forget Voice", role: .destructive) { Task { await model.forget() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Recap stops recognizing \(model.isSelf ? "you" : name). Names already shown stay.") }
        .modifier(FixToastHost(toasts: model.toasts, bottomPadding: 12))
        .task { await model.reload() }
        .onDisappear { playback?.stop(); playing = nil }
    }
    private var subtitle: String {
        if model.loadError != nil && model.summary == nil { return "" }
        guard model.learned else { return model.isSelf ? "Tag yourself on a transcript line." : "Tag \(name) on a transcript line." }
        if model.conversations > 0 { return "Recognized in \(model.conversations) \(model.conversations == 1 ? "conversation" : "conversations")" }
        let samples = model.clips.count
        return samples == 0 ? "Recognition improves automatically." : "\(samples) \(samples == 1 ? "clip" : "clips")"
    }
    private func ago(_ milliseconds: Int64) -> String {
        let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .full
        return formatter.localizedString(for: Date(timeIntervalSince1970: Double(milliseconds) / 1000), relativeTo: now)
    }
    private func playButton(_ clip: SpeakerClip) -> some View {
        ClipPlayButton(isPlaying: playing == clip) { toggle(clip) }
            .disabled(playback == nil)
    }
    private func words(_ text: String) -> some View {
        Text(text.isEmpty ? "Clip" : "“\(text)”").lineLimit(typeSize.isAccessibilitySize ? nil : 2).fixedSize(horizontal: false, vertical: true)
    }
    private func clipRow(_ clip: VoiceClip) -> some View {
        VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .top, spacing: RecapSpacing.medium) {
            playButton(clip.clip)
            VStack(alignment: .leading, spacing: 2) {
                words(clip.text)
                Text((clip.recognized ? "Recognized · " : "Confirmed · ") + ago(clip.clip.start)).font(.footnote).foregroundStyle(.recapQuiet)
            }.frame(maxWidth: .infinity, alignment: .leading)

        }.accessibilityElement(children: .contain)
        HStack {
            Button("This is…") { playback?.stop(); editingClip = clip }.frame(minHeight: 44)
            Spacer()
            Button("Not them") { Task { await model.speakers.notThem(model.speaker(for: clip)) } }.frame(minHeight: 44)

        }
        }
    }
    private func toggle(_ clip: SpeakerClip) {
        guard let playback else { return }
        if playing == clip { playback.stop(); playing = nil; return }
        playing = clip
        Task {
            try? await playback.playClip(clip)
            try? await Task.sleep(for: .milliseconds(Int(clip.end - clip.start)))
            if playing == clip { playing = nil }
        }
    }
}

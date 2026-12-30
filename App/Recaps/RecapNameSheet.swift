import SwiftUI

/// NAME1: what a recap needs to let the owner identify an unnamed or named person.
struct RecapNameContext {
    let conversation: RecapConversation
    let speakers: RecapSpeakers
    /// The recap's own player, so the sheet can show it loading, playing, or why it could not play.
    var player: RecapPlayer?
}

/// NAME1: "Who Is This?" on a tapped "someone" or name in a recap. Picking a person changes only that word: no model call,
/// no rewrite. When the word stands for a voice, that voice is named too, the way the transcript names it: a clean voice
/// is learned, a mixed voice's lines are named on their own and teach nothing (LT1).
struct RecapNameSheet: View {
    let target: RecapNameFix.Target
    let conversationID: Int64
    let context: RecapNameContext
    let database: RecapDatabase
    let people: [ProcessingStore.NamedPerson]
    let play: (RecapSummaryContent.Moment) -> Void
    /// Opens the person a name names, once the sheet is gone; nil where people can't be opened.
    let show: ((Int64) -> Void)?
    @ObservedObject private var speakers: RecapSpeakers
    @Environment(\.dismiss) private var dismiss
    @State private var found: RecapNameFix.Found?
    @State private var loaded = false
    @State private var search = ""
    @State private var adding = false
    @State private var newName = ""

    init(target: RecapNameFix.Target, conversationID: Int64, context: RecapNameContext, database: RecapDatabase,
         people: [ProcessingStore.NamedPerson], play: @escaping (RecapSummaryContent.Moment) -> Void, show: ((Int64) -> Void)?) {
        self.target = target; self.conversationID = conversationID; self.context = context; self.database = database
        self.people = people; self.play = play; self.show = show
        _speakers = ObservedObject(wrappedValue: context.speakers)
    }

    /// The transcript lines the word is about.
    private var lines: [TranscriptChunk] {
        guard let found else { return [] }
        return context.conversation.lines.filter { chunk in found.lines.contains { RecapNameFix.overlaps(chunk, $0) } }
    }
    private var moment: RecapSummaryContent.Moment? {
        let sources = (found?.lines ?? []).map {
            ProcessingStore.Source(segmentID: $0.segmentID, segmentUID: "", startTime: $0.start, endTime: $0.end, quote: "")
        }
        return RecapSummaryContent.moment(sources: sources, conversation: context.conversation)
    }
    /// Where the cited lines end, as an offset into the recording: the clip stops there instead of playing on through the recap.
    private var clipEnd: TimeInterval? {
        guard let end = found?.lines.map(\.end).max() else { return nil }
        return Double(end - context.conversation.startMilliseconds) / 1000
    }
    /// Who speaks in this conversation, the voices of the word's lines first; never the person the word already names.
    private var suggested: [SpeakerPerson] {
        let own = lines.compactMap { speakers.speaker(for: $0)?.personID }
        let rest = speakers.speakers.sorted { $0.firstStart < $1.firstStart }.compactMap(\.personID)
        var seen = Set<Int64>(found?.reference.personID.map { [$0] } ?? [])
        return (own + rest).compactMap { id in seen.insert(id).inserted ? speakers.people.first { $0.id == id } : nil }
    }
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var everyone: [SpeakerPerson] {
        let skip = Set(suggested.map(\.id) + (found?.reference.personID.map { [$0] } ?? []))
        return speakers.people.filter { !skip.contains($0.id) }
    }
    private func matching(_ list: [SpeakerPerson]) -> [SpeakerPerson] {
        query.isEmpty ? list : list.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List { RecapRows {
                if let found {
                    Section {
                        let quote = lines.map(\.text).joined(separator: " ")
                        if !quote.isEmpty {
                            Text(quote).font(.body).foregroundStyle(.primary).lineLimit(6)
                        }
                        if let moment {
                            if let player = context.player {
                                RecapNamePlayButton(moment: moment, stopAt: clipEnd, player: player, play: play)
                            } else {
                                Button("Play From \(RecapSummary.chipTime(moment))", systemImage: "play.fill") { play(moment) }
                                    .accessibilityIdentifier("recap.name.play")
                            }
                        }
                    } footer: {
                        Text(found.reference.personID == nil ? "Names this “\(target.word)” in the recap. Nothing is rewritten."
                                                             : "Changes this name in the recap. Nothing is rewritten.")
                    }
                    if !matching(suggested).isEmpty {
                        Section("In This Conversation") { ForEach(matching(suggested)) { row($0) } }
                    }
                    Section("People") {
                        ForEach(matching(everyone)) { row($0) }
                        Button { newName = query; adding = true } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "plus").font(.headline).foregroundStyle(Color.accentColor)
                                    .frame(width: 36, height: 36).overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                                Text("Add New").foregroundStyle(.primary)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if let id = found.reference.personID, let show {
                        Section {
                            Button("Show \(found.reference.display)", systemImage: "person") { show(id); dismiss() }
                        }
                    }
                }
            } }.recapGroupedList()
            .overlay {
                if !loaded { ProgressView() }
                else if found == nil {
                    ContentUnavailableView("This Part Changed", systemImage: "text.badge.xmark",
                                           description: Text("The recap changed since it was shown. Close and tap the word again."))
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people")
            .navigationTitle("Who Is This?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
            .alert("New Person", isPresented: $adding) {
                TextField("Name", text: $newName).textInputAutocapitalization(.words)
                Button("Add") { choose(nil, newName: newName) }
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .task {
                let target = target, id = conversationID, database = database, people = people
                found = try? await RecapSpeakers.background { () throws -> RecapNameFix.Found? in
                    try database.queue.read { db in try RecapNameFix.find(db, database: database, conversationID: id, target: target, people: people) }
                }
                loaded = true
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ person: SpeakerPerson) -> some View {
        Button { choose(person) } label: {
            HStack(spacing: 14) {
                PersonInitial(person: person)
                Text(person.name).foregroundStyle(.primary)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func choose(_ person: SpeakerPerson?, newName: String? = nil) {
        guard let found else { return }
        let lines = lines
        dismiss()
        let job = RecapNameFixing.Job(target: target, found: found, lines: lines, conversationID: conversationID,
                                      speakers: context.speakers, database: database, people: people)
        Task { await RecapNameFixing.apply(job, person: person, newName: newName) }
    }
}

/// The sheet's play button. It always answers a tap: a spinner while the audio is fetched or started, Pause while it plays,
/// and the player's own message when it can't play (the page's error line sits behind the sheet, where nobody sees it).
private struct RecapNamePlayButton: View {
    let moment: RecapSummaryContent.Moment
    /// The offset where the cited lines end; nil plays on like any other chip.
    let stopAt: TimeInterval?
    @ObservedObject var player: RecapPlayer
    let play: (RecapSummaryContent.Moment) -> Void
    /// True once this button started the sound, so it only ever stops sound it started.
    @State private var started = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if player.isPlaying { player.pause() } else { started = true; play(moment) }
            } label: {
                if player.isPlaying && player.loading {
                    Label { Text("Loading Audio…") } icon: { ProgressView() }
                } else if player.isPlaying {
                    Label("Pause", systemImage: "pause.fill")
                } else {
                    Label("Play From \(RecapSummary.chipTime(moment))", systemImage: "play.fill")
                }
            }
            .accessibilityIdentifier("recap.name.play")
            if let error = player.error {
                Text(error).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("recap.name.playError")
            }
        }
        // The clip ends with its lines: back to Play, not Pause over the rest of the recording.
        .onChange(of: player.elapsed) { _, now in
            if started, player.isPlaying, !player.loading, let stopAt, now >= stopAt { player.pause(); started = false }
        }
        .onChange(of: player.isPlaying) { _, playing in if !playing { started = false } }
        .onDisappear { if started, player.isPlaying { player.pause() } }
    }
}

/// NAME1: one pick, one toast, one Undo: the voice named (when the word stands for one), the recap's voice-following text
/// filled in from it, and the word itself changed only when that did not already change it.
@MainActor
enum RecapNameFixing {
    /// The tapped word, as the sheet found it, and where to name it.
    struct Job {
        let target: RecapNameFix.Target
        let found: RecapNameFix.Found
        /// The transcript lines the word is about.
        let lines: [TranscriptChunk]
        let conversationID: Int64
        let speakers: RecapSpeakers
        let database: RecapDatabase
        let people: [ProcessingStore.NamedPerson]
    }

    static func apply(_ job: Job, person: SpeakerPerson?, newName: String?) async {
        let target = job.target, found = job.found, lines = job.lines, conversationID = job.conversationID
        let speakers = job.speakers, database = job.database, people = job.people
        let toasts = speakers.toasts
        let name = person?.name ?? newName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return }
        let owner = person?.isSelf == true
        let pick = RecapNameFix.Pick(name: name, owner: owner)
        let change = RecapNameFix.voiceChange(for: found.reference, lines: lines.map { (lineID: $0.id, speaker: speakers.speaker(for: $0)) }, to: person?.id)
        let store = speakers.store
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var voice: [SpeakerTagChange] = []
        if let store {
            do {
                switch change {
                case .none: break
                case .lines(_, let ids):
                    var personID = person?.id
                    for line in lines where ids.contains(line.id) {
                        let chosen = personID
                        let made = try await RecapSpeakers.background {
                            try store.tagLine(line, conversationID: conversationID, as: chosen, newPersonNamed: chosen == nil ? name : nil, now: now)
                        }
                        voice.append(made)
                        personID = made.personID
                    }
                case .voice(let number):
                    if let speaker = speakers.speakers.first(where: { $0.number == number }) {
                        let chosen = person?.id
                        voice.append(try await RecapSpeakers.background { () throws -> SpeakerTagChange in
                            if let chosen { return try store.assign(speaker, to: chosen, now: now) }
                            return try store.assign(speaker, toNewPersonNamed: name, now: now)
                        })
                    }
                }
            } catch {
                // The voice could not be named: the word still changes, in this recap only.
                let made = voice
                voice = []
                try? await RecapSpeakers.background { try store.undo(made) }
            }
        }
        let tagged = voice
        let fixed: RecapNameFix.TextReceipt?
        // NAME2: "Add New" keeps the person even when no voice was named (someone talked about, not heard).
        let keepsPerson = person == nil && newName != nil && tagged.isEmpty
        let kept: RecapNameFix.Kept?
        do {
            (fixed, kept) = try await RecapSpeakers.background { () throws -> (RecapNameFix.TextReceipt?, RecapNameFix.Kept?) in
                // The fill runs in a write of its own, as every voice edit's does (`VoiceFill.refreshRecent`).
                try database.queue.write { db in try VoiceFill.refresh(db, speakers: SpeakerStore(database: database), conversationID: conversationID) }
                return try database.queue.write { db in
                    let kept = try keepsPerson ? RecapNameFix.keepPerson(db, database: database, named: name) : nil
                    let fixed = try RecapNameFix.name(db, database: database, conversationID: conversationID, target: target, found: found,
                                                      as: pick, people: people)
                    return (fixed, kept)
                }
            }
        } catch {
            if let store { try? await RecapSpeakers.background { try store.undo(tagged) } }
            await speakers.reload()
            ConversationFixer.Actions.refreshAfterEdit()
            toasts.show(FixToast(title: "Couldn’t change this name"))
            return
        }
        await speakers.reload(); await speakers.onChange?()
        ConversationFixer.Actions.refreshAfterEdit()
        if keepsPerson { NotificationCenter.default.post(name: AskCoordinator.peopleTopicsChanged, object: nil) }
        guard fixed != nil || !tagged.isEmpty || kept != nil else { return }
        var detail: String?
        if !tagged.isEmpty {
            switch change {
            case .voice: detail = "Recap learns this voice"
            case .lines: detail = "This line only"
            case .none: detail = nil
            }
        }
        if kept != nil { detail = "Added to People" }
        toasts.show(FixToast(title: owner ? "Named as you" : "Named \(name)", detail: detail,
                             symbol: tagged.isEmpty ? "text.cursor" : "waveform.badge.checkmark", undo: { [weak speakers] in
            do {
                try await RecapSpeakers.background {
                    if let fixed { try database.queue.write { db in try RecapNameFix.undo(db, database: database, fixed) } }
                    if let kept { try database.queue.write { db in try RecapNameFix.forgetKept(db, kept) } }
                    if let store, !tagged.isEmpty { try store.undo(tagged) }
                    try database.queue.write { db in try VoiceFill.refresh(db, speakers: SpeakerStore(database: database), conversationID: conversationID) }
                }
            } catch { toasts.show(FixToast(title: "Couldn’t undo")) }
            await speakers?.reload(); await speakers?.onChange?()
            ConversationFixer.Actions.refreshAfterEdit()
            if kept != nil { NotificationCenter.default.post(name: AskCoordinator.peopleTopicsChanged, object: nil) }
        }), seconds: 8)
    }
}

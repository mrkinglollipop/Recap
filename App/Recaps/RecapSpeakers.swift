import SwiftUI
import UIKit

/// What PT1b's speaker UI needs from DZ1. `SpeakerStore` is the real one; tests and screenshots can stand in.
protocol SpeakerTagging: AnyObject {
    func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int])
    func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip]
    func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange
    func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange
    func undo(_ change: SpeakerTagChange) throws
    func undo(_ changes: [SpeakerTagChange]) throws
    func assign(_ speakers: [ConversationSpeaker], to personID: Int64, now: Int64) throws -> [SpeakerTagChange]
    func notThem(_ speaker: ConversationSpeaker, personID: Int64, now: Int64) throws -> SpeakerTagChange
    func forgetVoice(personID: Int64) throws
    /// LT1: name one line of a mixed voice; trains nothing.
    func tagLine(_ line: TranscriptChunk, conversationID: Int64, as personID: Int64?, newPersonNamed: String?, now: Int64) throws -> SpeakerTagChange
    func people() throws -> [SpeakerPerson]
    /// SPK1: "Not me" / "Not Dan" without naming anyone else.
    func notThem(_ speaker: ConversationSpeaker, now: Int64) throws -> SpeakerTagChange
}
extension SpeakerTagging {
    func undo(_ changes: [SpeakerTagChange]) throws { for change in changes.reversed() { try undo(change) } }
    func assign(_ speakers: [ConversationSpeaker], to personID: Int64, now: Int64) throws -> [SpeakerTagChange] {
        try speakers.map { try assign($0, to: personID, now: now) }
    }
    func notThem(_ speaker: ConversationSpeaker, personID: Int64, now: Int64) throws -> SpeakerTagChange {
        try notThem(speaker, now: now)
    }

    func tagLine(_ line: TranscriptChunk, conversationID: Int64, as personID: Int64?, newPersonNamed: String?, now: Int64) throws -> SpeakerTagChange {
        throw SpeakerStore.StoreError.emptySpeaker
    }

    func notThem(_ speaker: ConversationSpeaker, now: Int64) throws -> SpeakerTagChange {
        SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: speaker.personID, createdPersonID: nil, personID: speaker.personID ?? 0, since: now, sampleTurnIDs: [])
    }
}
struct SpeakerPerson: Identifiable, Equatable {
    let id: Int64
    let name: String
    let isSelf: Bool
    var initial: String { isSelf ? "Me" : String(name.trimmingCharacters(in: .whitespaces).first.map { String($0) } ?? "?").uppercased() }
}
extension SpeakerStore: SpeakerTagging {
    /// Everyone a voice can be named as. PRF1: pets have no voice, so no speaker picker lists them.
    func people() throws -> [SpeakerPerson] {
        let pets = try database.queue.read { db in Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE kind='pet'")) }
        return try ProcessingStore(database: database).people()
            .filter { !pets.contains($0.id) }
            .map { SpeakerPerson(id: $0.id, name: $0.isSelf ? "Me" : $0.name, isSelf: $0.isSelf) }
    }
}

/// Plays one clip of a voice through the existing transcript playback.
@MainActor protocol SpeakerClipPlayback: AnyObject {
    func playClip(_ clip: SpeakerClip) async throws
    func stop()
}
extension TranscriptPlayback: SpeakerClipPlayback {
    func playClip(_ clip: SpeakerClip) async throws { try await play(segment: clip.segmentID, start: clip.start, end: clip.end) }
}

/// The open recap's speakers: labels on the transcript and the owner's tag, correct and forget actions.
@MainActor
final class RecapSpeakers: ObservableObject {
    @Published private(set) var speakers: [ConversationSpeaker] = []
    @Published private(set) var numbers: [Int64: Int] = [:]
    @Published private(set) var people: [SpeakerPerson] = []
    @Published var inviteAttendees: [String] = []
    /// The speaker just named or changed: drawn with a blue ring until the next change.
    @Published private(set) var justNamed: Int?
    /// The speaker whose tag is re-matching every conversation (DZ1 backfill): shown as Updating.
    @Published private(set) var updating: Int?
    /// Clip position per speaker, so reopening Who is this? keeps it (R150).
    var clipIndex: [Int: Int] = [:]
    private(set) var store: SpeakerTagging?
    private var conversationID: Int64?
    private var lines: [TranscriptChunk] = []
    let toasts: FixToasts
    init(toasts: FixToasts? = nil) { self.toasts = toasts ?? .shared }

    /// SPK1: quotes for clips that are not in this conversation's lines (the voice page's checks).
    var quotes: [SpeakerClip: String] = [:]
    /// SPK1: run after a tag, a correction or an Undo lands (the voice page reloads its checks).
    var onChange: (@MainActor () async -> Void)?
    func configure(store: SpeakerTagging?, conversation: RecapConversation) {
        self.store = store; conversationID = conversation.conversationID; lines = conversation.lines
        runStarts = VoiceLabels.runStarts(lines: lines, numbers: numbers)
    }
    /// SPK1: the voice page's model: just the tag, correct and Undo actions. VCE1: scoped to a
    /// conversation, it also loads that conversation's speakers so `justNamed` finds the named row.
    func configure(store: SpeakerTagging?, conversationID: Int64? = nil) {
        self.store = store; self.conversationID = conversationID; lines = []; runStarts = []
    }
    /// Header policy only; transcript labels and clustering keep their existing behavior.
    var peopleSummary: ConversationPeopleSummary { ConversationPeopleSummary(speakers) }
    var chips: [ConversationSpeaker] { peopleSummary.chips }
    static func pendingConfirmation(_ speaker: ConversationSpeaker) -> SpeakerPerson? {
        guard VoiceLabels.style(speaker) == .unsure, let id = speaker.personID,
              let name = speaker.personName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return SpeakerPerson(id: id, name: speaker.isOwner ? "Me" : name, isSelf: speaker.isOwner)
    }
    func confirm(_ speaker: ConversationSpeaker) async {
        guard let person = Self.pendingConfirmation(speaker) else { return }
        await assign(speaker, to: person)
    }
    private(set) var runStarts: Set<Int64> = []
    private var speakersByNumber: [Int: ConversationSpeaker] = [:]
    func speaker(for line: TranscriptChunk) -> ConversationSpeaker? {
        numbers[line.id].flatMap { speakersByNumber[$0] }
    }
    func reload() async {
        #if DEBUG
        if CTX2Sample.active, store == nil {
            speakers = CTX2Sample.speakers
            speakersByNumber = Dictionary(speakers.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
            return
        }
        if let demo = DemoLibrary.speakers(for: conversationID) {
            speakers = demo.speakers; numbers = demo.numbers
            speakersByNumber = Dictionary(speakers.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
            runStarts = VoiceLabels.runStarts(lines: lines, numbers: numbers)
            return
        }
        #endif
        guard let store, let conversationID else {
            speakers = []; numbers = [:]; runStarts = []; speakersByNumber = [:]
            if let store { people = (try? await Self.background { try store.people() }) ?? people }
            return
        }
        let lines = self.lines
        let result = try? await Self.background { try store.lineSpeakers(conversationID: conversationID, lines: lines) }
        speakers = result?.speakers ?? []; numbers = result?.numbers ?? [:]
        speakersByNumber = Dictionary(speakers.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        // Per stretch: a run also starts where one voice goes from a sure to an unsure stretch,
        // so the "Name?" label sits only above the unsure lines.
        let unsureLines = speakers.reduce(into: Set<Int64>()) { $0.formUnion($1.unsureLineIDs) }
        runStarts = VoiceLabels.runStarts(lines: lines, numbers: numbers.mapValues { $0 * 2 }.merging(
            numbers.filter { unsureLines.contains($0.key) }.mapValues { $0 * 2 + 1 }, uniquingKeysWith: { _, unsure in unsure }))
        people = (try? await Self.background { try store.people() }) ?? people
    }
    func clips(for speaker: ConversationSpeaker) async -> [SpeakerClip] {
        guard let store else { return [] }
        return (try? await Self.background { try store.clips(for: speaker, maxMilliseconds: 8_000) }) ?? []
    }
    /// The words of the lines a clip covers, for the quote under the player.
    func quote(for clip: SpeakerClip) -> String {
        if let quote = quotes[clip] { return quote }
        return lines.filter { $0.segmentID == clip.segmentID && Int64(($0.end * 1000).rounded()) > clip.start && Int64(($0.start * 1000).rounded()) < clip.end }
            .map(\.text).joined(separator: " ")
    }

    func chooseInviteAttendee(_ name: String, for speaker: ConversationSpeaker) async {
        if let person = people.first(where: { !$0.isSelf && $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) {
            await assign(speaker, to: person)
        } else { await assign(speaker, toNewPersonNamed: name) }
    }
    func assign(_ speaker: ConversationSpeaker, to person: SpeakerPerson) async {
        await apply(speaker, name: person.name, person: person) { store, now in try store.assign(speaker, to: person.id, now: now) }
    }
    func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await apply(speaker, name: trimmed) { store, now in try store.assign(speaker, toNewPersonNamed: trimmed, now: now) }
    }
    /// SPK1: "Not me" / "Not Dan": the match is wrong and the owner does not say who it is.
    func notThem(_ speaker: ConversationSpeaker, person: SpeakerPerson? = nil) async {
        guard let store, let name = person?.name ?? speaker.personName, let personID = person?.id ?? speaker.personID else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let result = try await Self.background { try store.notThem(speaker, personID: personID, now: now) }
            await reload(); await onChange?()
            toasts.show(FixToast(title: (person?.isSelf ?? speaker.isOwner) ? "Not me" : "Not \(name)", detail: "Recap learns from this", symbol: "waveform", undo: { [weak self] in
                guard let self, let store = self.store else { return }
                try? await Self.background { try store.undo(result) }
                await self.reload(); await self.onChange?()
            }), seconds: 6)
        } catch { toasts.show(FixToast(title: "Couldn’t change this voice")) }
    }
    /// LT1: a line of a voice set aside as mixed has no voice to name, so the owner names the line. Only its turn changes,
    /// nothing is learned, and no model call is made: the transcript shows the name at once, and the recap's own text
    /// changes only if the owner taps Redo (write-once recaps, `changingLabels`).
    func tagLine(_ line: TranscriptChunk, as person: SpeakerPerson?, newPersonNamed name: String? = nil) async {
        guard let store, let conversationID else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard person != nil || !(trimmed ?? "").isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let result = try await Self.background {
                try store.tagLine(line, conversationID: conversationID, as: person?.id, newPersonNamed: trimmed, now: now)
            }
            await reload(); await onChange?()
            toasts.show(FixToast(title: person?.isSelf == true ? "Marked as you" : "Marked as \(person?.name ?? trimmed ?? "")",
                                 detail: "This line only", symbol: "text.bubble", undo: { [weak self] in
                guard let self, let store = self.store else { return }
                try? await Self.background { try store.undo(result) }
                await self.reload(); await self.onChange?()
            }), seconds: 6)
        } catch { toasts.show(FixToast(title: "Couldn’t name this line")) }
    }
    func forgetVoice(of speaker: ConversationSpeaker) async {
        guard let store, let personID = speaker.personID else { return }
        do {
            try await Self.background {
                try store.forgetVoice(personID: personID)
                (store as? SpeakerStore)?.database.checkpoint()
            }
            toasts.show(FixToast(title: "Voice forgotten", symbol: "waveform"))
        } catch { toasts.show(FixToast(title: "Couldn’t forget the voice")) }
        await reload()
    }
    /// Shows the owner's answer on the voice right away. The save and the re-match of every other conversation
    /// take a couple of seconds; the label must not wait for them (the owner tapped the next voice, found the one just
    /// named). `reload()` replaces this with what the store says, and a failed save puts the old rows back.
    private func showNamed(_ speaker: ConversationSpeaker, name: String, person: SpeakerPerson?) {
        speakers = speakers.map { row in
            guard row.number == speaker.number else { return row }
            return ConversationSpeaker(number: row.number, turnIDs: row.turnIDs, personID: person?.id ?? -1, personName: name,
                                       isOwner: person?.isSelf ?? false, assignment: .owner, confidence: 1, seconds: row.seconds,
                                       firstStart: row.firstStart, clusters: row.clusters, nonPersonReason: nil,
                                       namingDismissed: row.namingDismissed, suppressedProfileID: row.suppressedProfileID,
                                       hasCleanClip: row.hasCleanClip, spansSeveralVoices: row.spansSeveralVoices, alsoNames: row.alsoNames)
        }
        justNamed = speaker.number
    }
    private func apply(_ speaker: ConversationSpeaker, name: String, person: SpeakerPerson? = nil, _ change: @escaping (SpeakerTagging, Int64) throws -> SpeakerTagChange) async {
        guard let store else { return }
        let wasNamed = speaker.personID != nil, same = speaker.personName == name
        showNamed(speaker, name: name, person: person)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let result = try await Self.background { try change(store, now) }
            updating = nil
            await reload(); await onChange?()
            justNamed = speakers.first { $0.turnIDs.contains(where: speaker.turnIDs.contains) }?.number
            let title = !wasNamed ? "Now recognizing \(name)" : same ? "Confirmed \(name)" : "Changed to \(name)"
            let detail = !wasNamed ? "Earlier conversations too" : "Recap learns from this"
            toasts.show(FixToast(title: title, detail: detail, symbol: "waveform.badge.checkmark", undo: { [weak self] in
                guard let self, let store = self.store else { return }
                try? await Self.background { try store.undo(result) }
                self.justNamed = nil
                await self.reload(); await self.onChange?()
            }), seconds: 6)
        } catch {
            updating = nil
            justNamed = nil
            await reload()
            toasts.show(FixToast(title: "Couldn’t name this voice"))
        }
    }
    func assign(_ voices: [ConversationSpeaker], to person: SpeakerPerson) async {
        guard let store, !voices.isEmpty, updating == nil else { return }
        updating = 0
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let changes = try await Self.background { try store.assign(voices, to: person.id, now: now) }
            await reload(); await onChange?()
            toasts.show(FixToast(title: "Confirmed \(changes.count) voices as \(person.name)", symbol: "waveform.badge.checkmark", undo: { [weak self] in
                do { try await Self.background { try store.undo(changes) } }
                catch { self?.toasts.show(FixToast(title: "Couldn’t undo this voice change")) }
                await self?.reload(); await self?.onChange?()
            }), seconds: 6)
        } catch { toasts.show(FixToast(title: "Couldn’t name these voices")) }
        updating = nil
    }
    var canEditDisposition: Bool { store is VoiceDispositionEditing }
    func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) async {
        guard let editor = store as? VoiceDispositionEditing else { return }
        await editVoices(title: reason?.title ?? "Voice dismissed") { [try editor.suppress(speaker, reason: reason)] }
    }
    func mixed(_ clip: SpeakerClip, speaker: ConversationSpeaker? = nil) async {
        guard let editor = store as? VoiceDispositionEditing else { return }
        await editVoices(title: "Mixed clip removed") { [try editor.mixedVoices(clip, speaker: speaker)] }
    }
    /// Who Is This on an unnamed voice: "Mixed voices" covers the clip's voice wherever it recurs in that speaker (MX1).
    func mixed(speaker: ConversationSpeaker, clip: SpeakerClip) async {
        guard let editor = store as? VoiceDispositionEditing else { return }
        await editVoices(title: "Mixed voices removed") { [try editor.mixedVoices(speaker: speaker, clip: clip)] }
    }
    /// The library review's answer for a whole "Voice N": it leaves review and never trains.
    func mixed(cluster: Int64) async {
        guard let editor = store as? VoiceDispositionEditing else { return }
        await editVoices(title: "Mixed voices removed") { [try editor.mixedVoices(cluster: cluster)] }
    }
    func undoVoice(_ edit: VoiceEdit) async {
        guard let editor = store as? VoiceDispositionEditing else { return }
        do {
            try await Self.background { try editor.undoVoiceEdit(edit) }
            await reload(); await onChange?()
        } catch { toasts.show(FixToast(title: "Couldn’t undo this voice change")) }
    }
    func suppress(_ speakers: [ConversationSpeaker], reason: NonPersonReason?) async {
        guard let editor = store as? VoiceDispositionEditing else { return }
        await editVoices(title: speakers.count == 1 ? (reason?.title ?? "Voice dismissed") : "\(speakers.count) voices · \(reason?.title ?? "Dismissed")") {
            try editor.suppress(speakers, reason: reason)
        }
    }
    private func editVoices(title: String, _ change: @escaping @Sendable () throws -> [VoiceEdit]) async {
        do {
            let edit = try await Self.background(change)
            await reload(); await onChange?()
            toasts.show(FixToast(title: title, symbol: "waveform", undo: { [self] in
                guard let editor = self.store as? VoiceDispositionEditing else { return }
                do {
                    try await Self.background { try editor.undoVoiceEdits(edit) }
                    await self.reload(); await self.onChange?()
                } catch { self.toasts.show(FixToast(title: "Couldn’t undo this voice change")) }
            }), seconds: 6)
        } catch { toasts.show(FixToast(title: "Couldn’t change this voice")) }
    }
    /// Blocking database work runs on its own dispatch queue, not Swift's cooperative pool. That pool has
    /// one thread per core; a few long synchronous voice reads (Unknown voices, rematch) filled it, and
    /// every later read on a person page waited behind them, so the page never finished loading.
    nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            blockingReads.async { continuation.resume(with: Result { try work() }) }
        }
    }
    private nonisolated static let blockingReads = DispatchQueue(label: RecapIdentity.id("blocking-reads"), qos: .userInitiated, attributes: .concurrent)
}

/// A small capsule above a speaker's first line in a run: solid when named, dashed for an unknown voice,
/// dashed with "?" when the match is unsure, a blue ring for a person just named.
struct SpeakerLabelView: View {
    let text: String
    let style: SpeakerLabelStyle
    var justNamed = false
    var updating = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if updating { ProgressView().controlSize(.mini) }
                Text(updating ? "Updating" : text).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                // SPK1: reads as a button (HIG pop-up button): it opens who this is.
                if !updating {
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                        .foregroundStyle(style == .named ? Color.recapQuiet : Color.accentColor).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(style == .named ? Color(uiColor: .tertiarySystemFill) : .clear, in: Capsule())
            .overlay {
                if justNamed { Capsule().strokeBorder(Color.accentColor, lineWidth: 2) }
                else if style != .named { Capsule().strokeBorder(Color.recapQuiet, style: StrokeStyle(lineWidth: 1.2, dash: [3, 3])) }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(style == .named ? "Correct who this is" : "Tag who this is")
            .accessibilityIdentifier("speaker.label")
    }
    private var accessibilityText: String {
        if updating { return "Updating" }
        switch style {
        case .named: return "Speaker, \(text)"
        case .unnamed: return "\(text), not named"
        case .unsure: return "Speaker, \(text.dropLast()), not sure"
        }
    }
}

extension ConversationSpeaker {
    /// A turn removed with "Mixed voices" stands alone with no disposition profile: a clip, not a voice.
    /// (A dismissed or non-person voice always carries its profile.)
    var isMixedClipOnly: Bool { !hasCleanClip }
}

/// The header shows people and actionable guesses; all remaining voices share one review chip.
struct ConversationPeopleSummary {
    let chips: [ConversationSpeaker]
    let otherVoiceCount: Int
    let unknownVoices: [ConversationSpeaker]
    let hasVoices: Bool
    var reviewTitle: String {
        if otherVoiceCount == 0 { return "Voices" }
        let noun = otherVoiceCount == unknownVoices.count ? "unknown" : "other"
        return "\(otherVoiceCount) \(noun) \(otherVoiceCount == 1 ? "voice" : "voices")"
    }
    init(_ speakers: [ConversationSpeaker]) {
        let speakers = speakers.filter { $0.hasCleanClip && !$0.isMixedClipOnly }
        chips = speakers.filter { $0.offersNaming && $0.personID != nil }.sorted {
            ($0.isOwner ? 0 : 1, -$0.seconds, $0.number) < ($1.isOwner ? 0 : 1, -$1.seconds, $1.number)
        }
        unknownVoices = speakers.filter { $0.offersNaming && $0.personID == nil }
        otherVoiceCount = speakers.count - chips.count
        hasVoices = !speakers.isEmpty
    }
}

/// The compact People row reuses the transcript's voice review and tagging actions.
struct SpeakerChipRow: View {
    let chips: [ConversationSpeaker]
    var justNamed: Int?
    var updating: Int?
    var disabled = false
    var otherVoiceCount = 0
    var reviewTitle: String? = nil
    var hasVoices = false
    var unknownVoices: [ConversationSpeaker] = []
    var openOthers: () -> Void = {}
    let open: (ConversationSpeaker) -> Void
    var suppress: ((ConversationSpeaker, NonPersonReason?) -> Void)? = nil
    var suppressUnknowns: ((NonPersonReason?) -> Void)? = nil
    var isHeader = false
    var collections: [CollectionsStore.Collection] = []
    var openCollection: (CollectionsStore.Collection) -> Void = { _ in }
    /// VF1: the person glyph and a plain status while the phone works out who spoke.
    var voices: VoiceFill.Status? = nil
    var body: some View {
        if !chips.isEmpty || otherVoiceCount > 0 || hasVoices || !collections.isEmpty || voices != nil {
            VStack(alignment: .leading, spacing: 8) {
                if !isHeader { Text("People").font(.footnote.weight(.semibold)).foregroundStyle(.recapQuiet).accessibilityHidden(true) }
                VoiceProgressMark(status: voices, words: true, size: 13)
                    .font(.footnote).foregroundStyle(.recapQuiet)
                ChipFlow(spacing: RecapSpacing.small) {
                    ForEach(chips, id: \.number) { speaker in
                        SpeakerChip(speaker: speaker, justNamed: justNamed == speaker.number, updating: updating == speaker.number, usesSharedStyle: isHeader) { open(speaker) }
                            .contextMenu {
                                if VoiceLabels.style(speaker) != .named {
                                    Button("Name…") { open(speaker) }
                                    if let suppress {
                                        NonPersonMenu(inMenu: true) { suppress(speaker, $0) }
                                        Button("Dismiss") { suppress(speaker, nil) }
                                    }
                                }
                            }
                            .accessibilityActions {
                                if VoiceLabels.style(speaker) != .named {
                                    Button("Name…") { open(speaker) }
                                    if let suppress {
                                        ForEach(NonPersonReason.allCases, id: \.self) { reason in
                                            Button(reason.title) { suppress(speaker, reason) }
                                        }
                                        Button("Dismiss") { suppress(speaker, nil) }
                                    }
                                }
                            }.disabled(disabled)
                    }
                    if otherVoiceCount > 0 || hasVoices {
                        Button(action: openOthers) {
                            Chip(reviewTitle ?? "\(otherVoiceCount) unknown voices", systemImage: "waveform")
                        }.buttonStyle(.plain).disabled(disabled)
                            .contextMenu {
                                Button("Name…", action: openOthers)
                                if let suppressUnknowns, !unknownVoices.isEmpty {
                                    NonPersonMenu(inMenu: true) { reason in suppressUnknowns(reason) }
                                    Button("Dismiss") { suppressUnknowns(nil) }
                                }
                            }
                            .accessibilityActions {
                                Button("Name…", action: openOthers)
                                if let suppressUnknowns, !unknownVoices.isEmpty {
                                    ForEach(NonPersonReason.allCases, id: \.self) { reason in
                                        Button(reason.title) { suppressUnknowns(reason) }
                                    }
                                    Button("Dismiss") { suppressUnknowns(nil) }
                                }
                            }
                            .accessibilityHint("Review voices in this conversation")
                            .accessibilityIdentifier("recap.people.others")
                    }
                    ForEach(collections) { collection in
                        Button { openCollection(collection) } label: { Chip(collection.name, systemImage: "folder") }
                            .buttonStyle(.plain).accessibilityIdentifier("recap.collection.\(collection.id)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(isHeader ? "People" : "People in this conversation")
                .accessibilityIdentifier("recap.people")
        }
    }
}

struct SpeakerChip: View {
    let speaker: ConversationSpeaker
    var justNamed = false
    var updating = false
    var usesSharedStyle = false
    let action: () -> Void
    private var style: SpeakerLabelStyle { VoiceLabels.style(speaker) == .unsure && RecapSpeakers.pendingConfirmation(speaker) == nil ? .named : VoiceLabels.style(speaker) }
    var title: String { style == .unsure ? speaker.displayLabel + "?" : speaker.displayLabel }
    var body: some View {
        Button(action: action) {
            if usesSharedStyle && style == .named {
                Chip(updating ? "Updating" : title,
                     speakerColor: speakerColor(personID: speaker.personID, isMe: speaker.isOwner), isSelected: justNamed)
            } else {
                HStack(spacing: 8) {
                    if updating { ProgressView().controlSize(.mini) }
                    else if style == .unnamed {
                        Image(systemName: "person.crop.circle.badge.questionmark").font(.title3).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(updating ? "Updating" : title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(style == .named ? Color(uiColor: .tertiarySystemFill) : Color.accentColor.opacity(style == .unnamed ? 0.10 : 0), in: Capsule())
                .overlay {
                    if justNamed { Capsule().strokeBorder(Color.accentColor, lineWidth: 2) }
                    else if style != .named { Capsule().strokeBorder(style == .unnamed ? Color.accentColor : Color.recapQuiet, style: StrokeStyle(lineWidth: 1.2, dash: [3, 3])) }
                }
                .contentShape(Capsule())
            }
        }.buttonStyle(.plain)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(style == .unnamed ? "Name this voice in every conversation" : "Check who this is")
            .accessibilityIdentifier("recap.person.chip")
    }
    private var accessibilityText: String {
        if updating { return "Updating" }
        switch style {
        case .named: return speaker.displayLabel
        case .unnamed: return speaker.displayLabel
        case .unsure: return "\(speaker.displayLabel), not sure"
        }
    }
}

/// Lays chips out left to right and wraps them, so the largest text sizes stack instead of scrolling sideways.
struct ChipFlow: Layout {
    var spacing: CGFloat = 8
    private struct Item {
        let size: CGSize
        let proposal: ProposedViewSize
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { row in row.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(max(0, row.count - 1)) }.max() ?? 0
        let height = rows.map { $0.map(\.size.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY, index = 0
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            let height = row.map(\.size.height).max() ?? 0
            for item in row {
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: item.proposal)
                x += item.size.width + spacing; index += 1
            }
            y += height + spacing
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> [[Item]] {
        var rows: [[Item]] = [[]], used: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            // Width changes the height of a long name. Measure the same constrained proposal we place.
            let proposal = ProposedViewSize(width: min(ideal.width, width), height: nil)
            let size = subview.sizeThatFits(proposal)
            if !rows[rows.count - 1].isEmpty, used + spacing + size.width > width { rows.append([]); used = 0 }
            used += (rows[rows.count - 1].isEmpty ? 0 : spacing) + size.width
            rows[rows.count - 1].append(Item(size: size, proposal: proposal))
        }
        return rows
    }
}

import SwiftUI

protocol VoiceGroupEditing: SpeakerTagging, VoiceDispositionEditing {
    func voiceGroups(conversationID: Int64?) throws -> [VoiceGroup]
    func split(cluster: Int64, conversations: Set<Int64>) throws -> VoiceClusterChange
    func undo(_ change: VoiceClusterChange) throws
    func assign(_ speakers: [ConversationSpeaker], to personID: Int64) throws -> [SpeakerTagChange]
    func assign(_ speakers: [ConversationSpeaker], toNewPersonNamed name: String) throws -> [SpeakerTagChange]
    func undo(_ changes: [SpeakerTagChange]) throws
    /// VOICE3: how the library page sorts these groups (TV, similar voices, progress).
    func voiceBacklog(groups: [VoiceGroup]) throws -> VoiceBacklog
    /// ✕ in the TV group: the voice is a real person, so it leaves that group for good and stays unnamed.
    func keepAsPerson(clusters: Set<Int64>, kept: Bool) throws
}
extension VoiceGroupEditing {
    func voiceBacklog(groups: [VoiceGroup]) throws -> VoiceBacklog { VoiceBacklog() }
    func keepAsPerson(clusters: Set<Int64>, kept: Bool) throws {}
}
extension SpeakerStore: VoiceGroupEditing {}

@MainActor final class UnknownVoicesModel: ObservableObject {
    @Published private(set) var groups: [VoiceGroup] = []
    @Published private(set) var conversationSpeakers: [ConversationSpeaker] = []
    @Published private(set) var suppressed: [SuppressedVoice] = []
    @Published private(set) var busy = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String?
    /// VOICE3: the library page's sorting, and the people with voices to confirm ("Are these you?").
    @Published private(set) var backlog = VoiceBacklog()
    @Published private(set) var known: [PersonVoiceModel] = []
    /// The library has something to open: unknown voices to name, people with voices to confirm, or dismissed voices
    /// under Not People (where a wrong dismissal is undone). The People list's entry and the page's own empty state
    /// both follow this, so the entry never hides while anything is reachable only through it.
    nonisolated static func hasContent(groups: Int, known: Int, suppressed: Int) -> Bool { groups + known + suppressed > 0 }
    var hasContent: Bool { Self.hasContent(groups: groups.count, known: known.count, suppressed: suppressed.count) }
    let store: VoiceGroupEditing?
    let conversationID: Int64?
    let speakers: RecapSpeakers
    let player = VoiceReviewPlayback()
    var toasts: FixToasts { speakers.toasts }
    var onChange: (() async -> Void)?
    init(store: VoiceGroupEditing?, conversationID: Int64? = nil, toasts: FixToasts? = nil) {
        self.store = store; self.conversationID = conversationID
        speakers = RecapSpeakers(toasts: toasts ?? FixToasts())
        speakers.configure(store: store, conversationID: conversationID)
        speakers.onChange = { [weak self] in await self?.reload(); await self?.onChange?() }
    }
    func reload() async {
        guard let store else { loaded = true; return }
        do {
            let scope = conversationID
            let result = try await RecapSpeakers.background { (try store.voiceGroups(conversationID: scope), try store.suppressedVoices()) }
            groups = result.0; suppressed = result.1; error = nil
            if scope == nil { await reloadBacklog(store) }
            if let scope {
                conversationSpeakers = try await RecapSpeakers.background { try store.lineSpeakers(conversationID: scope, lines: []).speakers.filter { !$0.isMixedClipOnly } }
            }
            for group in groups { for item in group.conversations { if let clip = item.clip { speakers.quotes[clip] = item.text } } }
            await speakers.reload()
        } catch { self.error = "Couldn’t load voices" }
        loaded = true
    }
    private func reloadBacklog(_ store: VoiceGroupEditing) async {
        let shown = groups
        backlog = (try? await RecapSpeakers.background { try store.voiceBacklog(groups: shown) }) ?? VoiceBacklog()
        guard let reader = store as? VoiceProfileReading else { known = []; return }
        let people = (try? await RecapSpeakers.background { try store.people() }) ?? []
        var models: [PersonVoiceModel] = []
        // You first, then everyone else in name order.
        for person in people.sorted(by: { ($0.isSelf ? 0 : 1, $0.name) < ($1.isSelf ? 0 : 1, $1.name) }) {
            let id = person.id
            guard let first = try? await RecapSpeakers.background({ try reader.suggestions(personID: id, limit: 1) }), !first.isEmpty else { continue }
            let model = known.first { $0.personID == id } ?? PersonVoiceModel(personID: id, store: reader, name: person.name, isSelf: person.isSelf, toasts: toasts)
            model.speakers.onChange = { [weak self, weak model] in await model?.reload(); await self?.reload(); await self?.onChange?() }
            await model.reload()
            if !model.checks.isEmpty { models.append(model) }
        }
        known = models
    }
    /// Voices the page shows in its own groups (TV, a known person) are left out of the plain lists.
    var reviewedElsewhere: Set<Int64> {
        backlog.media.union(known.flatMap { $0.checks.flatMap(\.speaker.clusters) })
    }
    /// ✕ on a TV-group voice saves it as a person right away.
    /// The save does not reload: the open TV review keeps the row, with its Undo and "Name…", until the person
    /// leaves the screen, which then calls `reload()`.
    func keep(_ group: VoiceGroup, asPerson kept: Bool) async {
        guard let store else { return }
        let id = group.id
        do {
            try await RecapSpeakers.background { try store.keepAsPerson(clusters: [id], kept: kept) }
        } catch { toasts.show(FixToast(title: "Couldn’t keep this voice", symbol: "exclamationmark.triangle")) }
    }
    /// "Mark All" on the TV group, and the swipe on a single voice.
    func markMedia(_ groups: [VoiceGroup]) async { await suppress(groups, reason: .media) }

    /// Restoring can merge this voice into a named person's row. Keep the selected voice's
    /// turns and clusters so its next edit never captures that person's unrelated voices.
    func restoredSpeaker(for original: ConversationSpeaker) -> ConversationSpeaker? {
        guard let current = conversationSpeakers.first(where: { !$0.turnIDs.filter(original.turnIDs.contains).isEmpty }) else { return nil }
        return ConversationSpeaker(number: current.number, turnIDs: original.turnIDs, personID: current.personID,
            personName: current.personName, isOwner: current.isOwner, assignment: current.assignment,
            confidence: current.confidence, seconds: original.seconds, firstStart: original.firstStart, clusters: original.clusters)
    }
    func restore(_ speaker: ConversationSpeaker) async {
        guard let profile = speaker.suppressedProfileID else { return }
        await speakers.undoVoice(.profile(profile))
        toasts.show(FixToast(title: "Voice restored", symbol: "waveform", undo: { [self] in
            guard let restored = restoredSpeaker(for: speaker) else { return }
            await speakers.suppress(restored, reason: speaker.nonPersonReason)
        }), seconds: 6)
    }
    func name(_ groups: [VoiceGroup], person: SpeakerPerson) async {
        await name(groups, name: person.name) { store in try store.assign(groups.map(\.speaker), to: person.id) }
    }
    func name(_ groups: [VoiceGroup], newName: String) async {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await self.name(groups, name: name) { store in try store.assign(groups.map(\.speaker), toNewPersonNamed: name) }
    }
    private func name(_ groups: [VoiceGroup], name: String, action: @escaping @Sendable (VoiceGroupEditing) throws -> [SpeakerTagChange]) async {
        guard let store, !groups.isEmpty, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let changes = try await RecapSpeakers.background { try action(store) }
            await reload(); await onChange?()
            let title = groups.count == 1 ? "\(groups[0].name) is now \(name)" : "\(groups.count) voices are now \(name)"
            toasts.show(FixToast(title: title, symbol: "waveform", undo: { [self] in
                do { try await RecapSpeakers.background { try store.undo(changes) }; await reload(); await onChange?() }
                catch { toasts.show(FixToast(title: "Couldn’t undo this voice change")) }
            }), seconds: 6)
        } catch { toasts.show(FixToast(title: "Couldn’t name these voices")) }
    }
    func suppress(_ groups: [VoiceGroup], reason: NonPersonReason?) async {
        guard !busy, !groups.isEmpty else { return }
        busy = true
        await speakers.suppress(groups.map(\.speaker), reason: reason)
        busy = false
    }
    /// "Mixed voices" on a review row answers for the whole cluster, so no other clip of it is asked next.
    func mixed(_ group: VoiceGroup) async {
        guard !busy else { return }
        busy = true
        await speakers.mixed(cluster: group.id)
        busy = false
    }
    func split(_ group: VoiceGroup, conversations: Set<Int64>) async {
        guard let store, !conversations.isEmpty, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let change = try await RecapSpeakers.background { try store.split(cluster: group.id, conversations: conversations) }
            await reload(); await onChange?()
            toasts.show(FixToast(title: "Split off \(conversations.count)", symbol: "waveform", undo: { [self] in
                do { try await RecapSpeakers.background { try store.undo(change) }; await reload(); await onChange?() }
                catch { toasts.show(FixToast(title: "Couldn’t undo this voice change")) }
            }), seconds: 6)
        } catch { toasts.show(FixToast(title: "Couldn’t split this voice")) }
    }
}

/// One shared player for the review: switching samples updates every row and cancels the old timer.
@MainActor final class VoiceReviewPlayback: ObservableObject {
    @Published private(set) var clip: SpeakerClip?
    private var playback: SpeakerClipPlayback?
    private var task: Task<Void, Never>?

    func toggle(_ clip: SpeakerClip, playback: SpeakerClipPlayback?) {
        if self.clip == clip { stop(); return }
        stop()
        guard let playback else { return }
        self.playback = playback; self.clip = clip
        task = Task { @MainActor [weak self] in
            do {
                try await playback.playClip(clip)
                try await Task.sleep(for: .milliseconds(clip.end - clip.start))
            } catch {}
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
    func stop() {
        task?.cancel(); task = nil
        if clip != nil { playback?.stop() }
        clip = nil; playback = nil
    }
}

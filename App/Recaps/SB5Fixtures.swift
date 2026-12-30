#if DEBUG
import Foundation

/// Fictional native fixtures exercise the same recap and tag actions as production.
final class SB5Fixtures: VoiceGroupEditing {
    static var requested: SB5Fixtures? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-SB5Speakers"), args.indices.contains(index + 1), let count = Int(args[index + 1]) else { return nil }
        return SB5Fixtures(count: count, guesses: args.contains("-SB5Guesses"), peopleRow: args.contains("-PPL1People"))
    }
    private let lock = NSLock()
    private var edits: [Int64: ConversationSpeaker] = [:]
    private var nextEdit: Int64 = 1000
    private var voices: [ConversationSpeaker]
    let conversation: RecapConversation
    init(count: Int, guesses: Bool = false, peopleRow: Bool = false) {
        let count = max(1, min(count, 13))
        let start: Double = 1_794_573_000
        let lines = (0..<count).map { index in
            TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: start + Double(index * 60), end: start + Double(index * 60 + 50), text: "We will bring the garden plans on Saturday.", audioPath: "")
        }
        conversation = RecapConversation(id: "sb5-speakers", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 900) * 1000), lines: lines, conversationID: 1, aiTitle: "Plans for the garden", aiGist: "Bring the garden plans on Saturday.")
        voices = lines.enumerated().map { index, line in
            ConversationSpeaker(number: index + 1, turnIDs: [line.id], personID: index < 2 ? Int64(index + 1) : nil,
                                personName: index == 0 ? "Me" : index == 1 ? "Dan" : nil, isOwner: index == 0,
                                assignment: index < 2 ? (guesses ? .auto : .owner) : .none,
                                confidence: index < 2 ? (guesses ? 0.65 : 1) : nil,
                                seconds: index < 2 ? Double(100 - index * 10) : index < 7 ? Double(50 - (index - 2) * 8) : 1,
                                firstStart: Int64(line.start * 1000), clusters: [Int64(index + 46)])
        }
        if peopleRow {
            voices = (0..<11).map { index in
                let names = ["Dan", "Kai DeMarco", "Me", "Dana Whitfield", "Ivy"]
                return ConversationSpeaker(number: index + 1, turnIDs: [Int64(index + 1)], personID: index < 5 ? Int64(index + 1) : nil,
                    personName: index < 5 ? names[index] : nil, isOwner: index == 2,
                    assignment: index < 2 ? .owner : index < 5 ? .auto : .none, confidence: index < 2 ? 1 : index < 5 ? 0.65 : nil,
                    seconds: 50, firstStart: 0, clusters: [Int64(index + 64)])
            }
        }
    }
    func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) {
        lock.lock(); defer { lock.unlock() }
        return (voices, Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($0.element.id, $0.offset + 1) }))
    }
    func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] { [] }
    func people() throws -> [SpeakerPerson] { voices.compactMap { voice in voice.personID.map { SpeakerPerson(id: $0, name: voice.personName ?? "", isSelf: voice.isOwner) } } }
    private func replace(_ speaker: ConversationSpeaker, person: SpeakerPerson?) {
        if let index = voices.firstIndex(where: { $0.number == speaker.number }) {
            voices[index] = ConversationSpeaker(number: speaker.number, turnIDs: speaker.turnIDs, personID: person?.id, personName: person?.name,
                                                isOwner: person?.isSelf ?? false, assignment: person == nil ? .none : .owner,
                                                confidence: person == nil ? nil : 1, seconds: speaker.seconds, firstStart: speaker.firstStart, clusters: speaker.clusters)
        }
    }
    func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange {
        lock.lock(); defer { lock.unlock() }
        replace(speaker, person: try people().first { $0.id == personID })
        return SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: speaker.personID, createdPersonID: nil, personID: personID, since: now)
    }
    func notThem(_ speaker: ConversationSpeaker, now: Int64) throws -> SpeakerTagChange {
        lock.lock(); defer { lock.unlock() }
        replace(speaker, person: nil)
        return SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: speaker.personID, createdPersonID: nil, personID: speaker.personID ?? 0, since: now, sampleTurnIDs: [])
    }
    func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange { try assign(speaker, to: 2, now: now) }
    func undo(_ change: SpeakerTagChange) throws {}
    func voiceGroups(conversationID: Int64?) throws -> [VoiceGroup] { [] }
    func split(cluster: Int64, conversations: Set<Int64>) throws -> VoiceClusterChange { fatalError("Unused fixture action") }
    func undo(_ change: VoiceClusterChange) throws {}
    func assign(_ speakers: [ConversationSpeaker], to personID: Int64) throws -> [SpeakerTagChange] {
        try speakers.map { try assign($0, to: personID, now: 0) }
    }
    func assign(_ speakers: [ConversationSpeaker], toNewPersonNamed name: String) throws -> [SpeakerTagChange] {
        try speakers.map { try assign($0, toNewPersonNamed: name, now: 0) }
    }
    func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit {
        lock.lock(); defer { lock.unlock() }
        guard let index = voices.firstIndex(where: { $0.turnIDs == speaker.turnIDs }) else { throw NSError(domain: "PPL1Fixture", code: 1) }
        nextEdit += 1; edits[nextEdit] = voices[index]
        voices[index].nonPersonReason = reason; voices[index].namingDismissed = reason == nil
        voices[index].suppressedProfileID = nextEdit
        return .profile(nextEdit)
    }
    func undoVoiceEdit(_ edit: VoiceEdit) throws {
        lock.lock(); defer { lock.unlock() }
        if case .profile(let id) = edit, let original = edits.removeValue(forKey: id), let index = voices.firstIndex(where: { $0.turnIDs == original.turnIDs }) { voices[index] = original }
    }
    func mixedVoices(_ clip: SpeakerClip, speaker: ConversationSpeaker?) throws -> VoiceEdit { .mixed([]) }
    func suppressedVoices() throws -> [SuppressedVoice] { [] }
    func mixedClips() throws -> [VoiceClip] { [] }
    func forgetVoice(personID: Int64) throws {}
}
#endif

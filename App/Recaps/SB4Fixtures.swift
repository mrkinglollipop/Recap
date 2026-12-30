#if DEBUG
import Foundation

/// Opt-in fictional data for native Duo tests; uses Home and RecapView without a hosted viewport.
final class SB4Fixtures: SpeakerTagging {
    static var requested: SB4Fixtures? {
        guard let value = argument("-SB4Speakers"), let count = Int(value) else { return nil }
        return SB4Fixtures(count: count, longNames: argument("-SB4LongNames") == "YES")
    }
    private static func argument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
    let speakers: [ConversationSpeaker]
    let conversation: RecapConversation
    init(count: Int, longNames: Bool) {
        let short = ["Me", "Dan", "Ana", "Ray", "Lee", "Jen", "Jo", "Sam"]
        let long = ["Me", "Alexandria Montgomery-Wellington", "Christopher Alexander Richardson", "Dan", "Anastasia Elizabeth Robertson", "Ray", "Jean-Luc Beaumont", "Voice 128"]
        let names = longNames ? long : short
        let start: Double = 1_794_573_000
        let lines = (0..<max(1, min(count, 8))).map { index in
            TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: start + Double(index * 20), end: start + Double(index * 20 + 18), text: "We will bring the garden plans on Saturday.", audioPath: "")
        }
        conversation = RecapConversation(id: "sb4-speakers", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 300) * 1000), lines: lines, conversationID: 1, aiTitle: "Plans for the garden", aiGist: "Bring the garden plans on Saturday.")
        // LT1: `-SB4Mixed YES` marks the last voice as mixed (owner speech and TV) so the tour can hold its line
        // and show "Who Said This?".
        let mixed = Self.argument("-SB4Mixed") == "YES" && lines.count > 1
        speakers = lines.enumerated().map { index, line in
            if mixed && index == lines.count - 1 {
                return ConversationSpeaker(number: index + 1, turnIDs: [line.id], personID: nil, personName: nil, isOwner: false, assignment: .none,
                                           confidence: nil, seconds: Double(100 - index), firstStart: 0, clusters: [12], namingDismissed: true, hasCleanClip: false)
            }
            return ConversationSpeaker(number: index + 1, turnIDs: [line.id], personID: Int64(index + 1), personName: names[index], isOwner: index == 0, assignment: .owner, confidence: 1, seconds: Double(100 - index), firstStart: 0)
        }
        fixturePeople = speakers.compactMap { speaker in speaker.personID.map { SpeakerPerson(id: $0, name: speaker.isOwner ? "Me" : speaker.personName ?? "", isSelf: speaker.isOwner) } }
    }
    private let fixturePeople: [SpeakerPerson]
    func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) {
        (speakers, Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($0.element.id, $0.offset + 1) }))
    }
    func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] { [] }
    func people() throws -> [SpeakerPerson] { fixturePeople }
    func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange {
        SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: speaker.personID, createdPersonID: nil, personID: personID, since: now)
    }
    func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange { try assign(speaker, to: 100, now: now) }
    func undo(_ change: SpeakerTagChange) throws {}
    func forgetVoice(personID: Int64) throws {}
    func tagLine(_ line: TranscriptChunk, conversationID: Int64, as personID: Int64?, newPersonNamed: String?, now: Int64) throws -> SpeakerTagChange {
        SpeakerTagChange(turnIDs: [line.id], previousPersonID: nil, createdPersonID: nil, personID: personID ?? 100, since: now)
    }
}
#endif

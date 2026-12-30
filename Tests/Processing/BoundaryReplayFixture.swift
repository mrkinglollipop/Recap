import Foundation
@testable import Recap

/// Synthetic, prospective replay only. These are labelled observations, not claims about
/// classifier quality or the owner's recording. Slice 6 can reuse the same line anchors.
enum BoundaryReplayFixture {
    typealias Evidence = ConversationBoundaryEvidence
    struct Line {
        let text: String
        let start: Int64
        let end: Int64
    }
    enum Signal: Equatable {
        case automotive
        case reliableDeparture
        case meetingSpeakers(Set<String>)
        case ownerAssistantDictation
        case speechOverMusic
    }
    static let meetingEnd = t0 + 60_000
    static let dictationStart = t0 + 120_000
    static let end = t0 + 240_000
    static let lines: [Line] = [
        .init(text: "Owner: Let's review the project timeline and decide what we can finish this week.", start: t0, end: t0 + 20_000),
        .init(text: "Colleague: We can finish the drawings tomorrow and send the estimate on Friday.", start: t0 + 20_000, end: t0 + 40_000),
        .init(text: "Owner: Agreed. Thanks everyone, that wraps up our planning meeting for today.", start: t0 + 40_000, end: meetingEnd),
        .init(text: "Radio: synthetic song lyrics while driving away", start: meetingEnd, end: t0 + 90_000),
        .init(text: "Radio: more synthetic song lyrics", start: t0 + 90_000, end: dictationStart),
        .init(text: "Owner: Claude, help me draft a note about an unrelated idea for my garden.", start: dictationStart, end: t0 + 150_000),
        .init(text: "Owner: Put the herb beds beside the fence and leave space for a path.", start: t0 + 150_000, end: t0 + 180_000),
        .init(text: "Owner: Add a reminder to measure the sunny corner before buying the plants.", start: t0 + 180_000, end: t0 + 210_000),
        .init(text: "Owner: Then turn these thoughts into a short checklist for the weekend.", start: t0 + 210_000, end: end)
    ]
    static func window(_ start: Int64, _ end: Int64) -> Evidence.Window {
        // Fixed valid fixture constants; no wall-clock or arrival fallback.
        Evidence.Window(start: start, end: end)!
    }
    static let observations: [Evidence.Observation<Signal>] = [
        .init(id: "meeting", time: .recording(window(t0, meetingEnd)), receivedAt: end + 40_000,
              value: .meetingSpeakers(["owner-cluster", "colleague-cluster"])),
        .init(id: "motion", time: .recording(window(meetingEnd, end)), receivedAt: end + 10_000, value: .automotive),
        .init(id: "departure", time: .recording(window(meetingEnd, meetingEnd)), receivedAt: end + 60_000, value: .reliableDeparture),
        .init(id: "interaction", time: .recording(window(dictationStart, end)), receivedAt: end + 50_000, value: .ownerAssistantDictation),
        .init(id: "sound", time: .recording(window(dictationStart, end)), receivedAt: end + 20_000, value: .speechOverMusic)
    ]
    /// Loud music and speech both exceed CS1's RMS threshold. No claim of sound recognition.
    static let activity: [ConversationBoundarySignals.Activity] = [
        .init(start: t0, end: end, speech: ConversationBoundarySignals.isSpeech(Array(repeating: 300, count: 320)))
    ]
}

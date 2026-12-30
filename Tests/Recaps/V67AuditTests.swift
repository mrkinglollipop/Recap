import XCTest
import SwiftUI
@testable import Recap

@MainActor final class V67AuditTests: XCTestCase {
    func testCompletedTranscriptDisplaysImproveFailure() async throws {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 100, end: 105,
                                   text: "Completed on-device transcript", audioPath: "")
        let card = RecapConversation(id: "improve-failed", startMilliseconds: 100_000,
                                     endMilliseconds: 105_000, lines: [line])
        let message = "OpenRouter is out of credit"
        let root = NavigationStack {
            RecapView(conversation: card, playback: nil, openMode: .transcript,
                      initialTranscriptionError: message)
        }

        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            // SwiftUI's accessibility nodes do not carry `accessibilityIdentifier` here (every identifier reads nil), so
            // the line is found by its words, as the other render tests do.
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertEqual(nodes.filter { $0.identifier == "transcript.improve.failure" || $0.label == message }.count, 1,
                           "the failure shows once on the completed transcript: \(nodes.map(\.label))")
        }
    }

    func testSearchHitStaysVisibleAfterSpeakerLabelsLoad() async throws {
        let start = 1_794_573_000.0
        let lines: [TranscriptChunk] = (1...40).map { i in
            let at = start + Double(i) * 10
            return TranscriptChunk(id: Int64(i), segmentID: 1, start: at,
                                   end: at + 9, text: "Transcript sentence \(i).", audioPath: "")
        }
        let card = RecapConversation(id: "delayed-speakers", startMilliseconds: Int64(start * 1000),
            endMilliseconds: Int64((start + 420) * 1000), lines: lines, conversationID: 1)
        let speakers = RecapSpeakers()
        let root = NavigationStack {
            RecapView(conversation: card, playback: nil,
                focus: .init(segmentID: 1, startMilliseconds: Int64(lines[19].start * 1000)),
                speakerStore: DelayedSpeakers(), initialSpeakers: speakers)
        }
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            for _ in 0..<40 where speakers.numbers.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(speakers.numbers.count, 40)
            try await Task.sleep(for: .milliseconds(300))
            let nodes = LiveAccessibility.elements(in: view)
            let hit = try XCTUnwrap(nodes.first { $0.isButton && $0.label.hasSuffix(lines[19].text) })
            XCTAssertTrue(hit.isSelected)
            XCTAssertTrue(view.window!.bounds.contains(hit.object.accessibilityFrame),
                          "The selected search result must stay on screen after speaker turns regroup: \(hit.object.accessibilityFrame)")
            XCTAssertTrue(nodes.contains { $0.label == "Play audio" }, "Opening search must not play audio")
        }
    }

    private final class DelayedSpeakers: SpeakerTagging {
        private let base = PT1BRenderTests.FakeSpeakers(third: PT1BRenderTests.unknown)
        func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) {
            Thread.sleep(forTimeInterval: 0.5)
            return ([PT1BRenderTests.dan], Dictionary(uniqueKeysWithValues: lines.map { ($0.id, 1) }))
        }
        func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] { [] }
        func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange { try base.assign(speaker, to: personID, now: now) }
        func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange { try base.assign(speaker, toNewPersonNamed: name, now: now) }
        func undo(_ change: SpeakerTagChange) throws { try base.undo(change) }
        func forgetVoice(personID: Int64) throws { try base.forgetVoice(personID: personID) }
        func people() throws -> [SpeakerPerson] { try base.people() }
    }
}

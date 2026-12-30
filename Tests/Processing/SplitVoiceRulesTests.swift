import XCTest
@testable import Recap

/// SPLT1: a brief call among the same people does not split the surrounding talk. An event the wearer
/// listens to ends when they start talking again.
final class SplitVoiceRulesTests: XCTestCase {
    private typealias Turn = ConversationHints.Voices.Turn
    private func minute(_ value: Double) -> Int64 { Int64(value * 60_000) }

    /// Lines of 8 s every 10 s from `from` to `to` minutes, skipping the given pauses (start, length in minutes).
    private func lines(_ from: Double, _ to: Double, pauses: [(Double, Double)] = []) -> [ConversationBuilder.Chunk] {
        var list: [ConversationBuilder.Chunk] = []
        var start = minute(from)
        var id: Int64 = 1
        while start + 8_000 <= minute(to) {
            if let pause = pauses.first(where: { minute($0.0) <= start && start < minute($0.0 + $0.1) }) {
                start = minute(pause.0 + pause.1)
                continue
            }
            list.append(.init(id: id, segmentID: 1, segmentUID: "s", start: start, end: start + 8_000))
            id += 1
            start += 10_000
        }
        return list
    }
    /// Every line spoken by `key` from `from` to `to` minutes.
    private func turns(_ chunks: [ConversationBuilder.Chunk], _ key: String, owner: Bool = false, from: Double, to: Double) -> [Turn] {
        chunks.filter { $0.start >= minute(from) && $0.start < minute(to) }.map { Turn(start: $0.start, end: $0.end, key: key, owner: owner) }
    }
    private func voices(_ parts: [Turn]...) -> ConversationHints.Voices {
        ConversationHints.Voices(turns: parts.flatMap { $0 }.sorted { $0.start < $1.start })
    }

    // MARK: Calls

    func testACallOfAFewSecondsNeverSplits() {
        let chunks = lines(0, 40)
        let call = ConversationHints.Call(start: minute(20), end: minute(20) + 4_000)
        XCTAssertTrue(ConversationHints.plan(chunks: chunks, events: [], calls: [call]).calls.isEmpty)
    }

    func testABriefCallAmongTheSamePeopleDoesNotSplit() {
        let chunks = lines(0, 40)
        let call = ConversationHints.Call(start: minute(20), end: minute(20.7))
        let same = voices(turns(chunks, "p1", owner: true, from: 0, to: 40).enumerated().filter { $0.offset % 2 == 0 }.map { $0.element },
                          turns(chunks, "p7", from: 0, to: 40).enumerated().filter { $0.offset % 2 == 1 }.map { $0.element })
        XCTAssertTrue(ConversationHints.plan(chunks: chunks, events: [], calls: [call], voices: same).calls.isEmpty)
    }

    func testABriefCallBetweenDifferentPeopleSplits() {
        let chunks = lines(0, 40)
        let call = ConversationHints.Call(start: minute(20), end: minute(20.7))
        let changed = voices(turns(chunks, "p7", from: 0, to: 20), turns(chunks, "p9", from: 20.7, to: 40))
        XCTAssertFalse(ConversationHints.plan(chunks: chunks, events: [], calls: [call], voices: changed).calls.isEmpty)
    }

    func testABriefCallWithNoVoiceLabelsStillSplits() {
        let chunks = lines(0, 40)
        let call = ConversationHints.Call(start: minute(20), end: minute(20.7))
        XCTAssertFalse(ConversationHints.plan(chunks: chunks, events: [], calls: [call]).calls.isEmpty)
    }

    func testALongerCallAlwaysSplits() {
        let chunks = lines(0, 40)
        let call = ConversationHints.Call(start: minute(20), end: minute(24))
        let same = voices(turns(chunks, "p7", from: 0, to: 40))
        XCTAssertFalse(ConversationHints.plan(chunks: chunks, events: [], calls: [call], voices: same).calls.isEmpty)
    }

    // MARK: Listening

    /// A talk booked from 0 to 40 min: the speaker runs to 42, then an interlude lasts until 44 with a 30 s pause at 43.
    /// The wearer speaks from 44. A 4 min pause at 60 is the strongest pause after the booked end.
    private func workshop() -> (chunks: [ConversationBuilder.Chunk], event: ConversationHints.Event, speaker: [Turn], after: [Turn]) {
        let chunks = lines(-6, 75, pauses: [(18, 0.5), (43, 0.5), (60, 4)])
        return (chunks, .init(id: 1, start: 0, end: minute(40)), turns(chunks, "lecturer", from: -6, to: 42) + turns(chunks, "interlude", from: 42, to: 44),
                turns(chunks, "wearer", owner: true, from: 44, to: 75))
    }

    func testAWorkshopEndsWhenTheListenerStartsTalking() {
        let s = workshop()
        let plan = ConversationHints.plan(chunks: s.chunks, events: [s.event], calls: [], voices: voices(s.speaker, s.after))
        let cuts = plan.calendar.map { s.chunks[$0].start }
        XCTAssertTrue(cuts.contains(minute(44)), "cut where the wearer first speaks, not at the long pause at 60")
        XCTAssertFalse(cuts.contains(minute(64)))
    }

    func testWithoutVoiceLabelsTheWorkshopEndKeepsThePauseRule() {
        let s = workshop()
        let cuts = ConversationHints.plan(chunks: s.chunks, events: [s.event], calls: []).calendar.map { s.chunks[$0].start }
        XCTAssertTrue(cuts.contains(minute(64)))
    }

    func testAMeetingWithWearerSpeechKeepsThePauseRule() {
        let s = workshop()
        let talking = voices(turns(s.chunks, "wearer", owner: true, from: -6, to: 75).enumerated().filter { $0.offset % 3 == 0 }.map { $0.element },
                             s.speaker.enumerated().filter { $0.offset % 3 != 0 }.map { $0.element })
        let cuts = ConversationHints.plan(chunks: s.chunks, events: [s.event], calls: [], voices: talking).calendar.map { s.chunks[$0].start }
        XCTAssertFalse(cuts.contains(minute(44)))
    }
}

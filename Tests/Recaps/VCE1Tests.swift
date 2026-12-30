import XCTest
@testable import Recap

/// VCE1: grouping and merge logic for "Voices in this conversation".
final class VCE1Tests: XCTestCase {
    static let t0: Int64 = 1_800_000_000_000
    static func voice(_ number: Int, _ seconds: Double, at offset: Int64, person: (Int64, String)? = nil, owner: Bool = false,
                      assignment: ConversationSpeaker.Assignment = .none, reason: NonPersonReason? = nil, dismissed: Bool = false,
                      cluster: Int64? = nil) -> ConversationSpeaker {
        ConversationSpeaker(number: number, turnIDs: [Int64(number * 10)], personID: person?.0, personName: person?.1, isOwner: owner,
            assignment: assignment, confidence: nil, seconds: seconds, firstStart: t0 + offset * 1000, clusters: [cluster ?? Int64(number + 100)],
            nonPersonReason: reason, namingDismissed: dismissed,
            suppressedProfileID: reason != nil || dismissed ? Int64(number + 1000) : nil)
    }
    /// The mock's conversation: 3 people and 8 non-person or dismissed voices, in order of first speech.
    static var sample: [ConversationSpeaker] {
        [voice(1, 31, at: 134, reason: .background),
         voice(2, 540, at: 5, person: (2, "Dan"), assignment: .auto),
         voice(3, 840, at: 0, person: (1, "Me"), owner: true, assignment: .owner),
         voice(4, 25, at: 300, reason: .other),
         voice(5, 26, at: 460, reason: .background),
         voice(6, 180, at: 40, person: (3, "Dana Whitfield"), assignment: .owner),
         voice(7, 52, at: 543, reason: .media),
         voice(8, 9, at: 600, dismissed: true, cluster: 69),
         voice(9, 15, at: 723, reason: .background),
         voice(10, 15, at: 800, reason: .other),
         voice(11, 6, at: 900, dismissed: true, cluster: 70)]
    }

    func testPeopleComeFirstByTimeSpokenAndEverythingElseIsNotPeople() {
        let sections = ConversationVoiceSections(Self.sample)
        XCTAssertEqual(sections.people.map(\.displayLabel), ["Me", "Dan", "Dana Whitfield"])
        XCTAssertEqual(sections.notPeopleCount, 8)
        XCTAssertEqual(sections.start, Self.t0)
    }

    func testNotPeopleGroupByReasonTitleAndDismissedStayOneRowEach() {
        let groups = ConversationVoiceSections(Self.sample).notPeople
        XCTAssertEqual(groups.map(\.title), ["Background noise", "Other", "TV or media", "Voice 69", "Voice 70"])
        XCTAssertEqual(groups.map(\.voices.count), [3, 2, 1, 1, 1])
        XCTAssertEqual(groups[0].voices.map(\.number), [1, 5, 9], "clips in order of first speech")
        XCTAssertEqual(groups.map(\.isMerged), [true, true, false, false, false])
        XCTAssertEqual(groups[0].seconds, 72)
        XCTAssertEqual(Set(groups.map(\.id)).count, groups.count)
    }

    func testUnnamedVoicesStayInPeopleAfterNamedOnes() {
        let speakers = Self.sample + [Self.voice(12, 900, at: 50)]
        let sections = ConversationVoiceSections(speakers)
        XCTAssertEqual(sections.people.map(\.displayLabel), ["Me", "Dan", "Dana Whitfield", "Voice 112"])
        XCTAssertEqual(ConversationVoiceSections.status(sections.people[3]), "Not named yet")
    }

    func testDetailsAndStatuses() {
        let sections = ConversationVoiceSections(Self.sample)
        let background = sections.notPeople[0].voices
        XCTAssertEqual(background.map(sections.clipDetail), ["0:31 · at 2:14", "0:26 · at 7:40", "0:15 · at 12:03"])
        XCTAssertEqual(sections.people.map(ConversationVoiceSections.status), ["You", "Recognized automatically", "Named by you"])
        XCTAssertEqual(sections.people.map { ConversationVoiceSections.spoken($0.seconds) }, ["14 min", "9 min", "3 min"])
        XCTAssertEqual(ConversationVoiceSections.spoken(40), "40 sec")
        XCTAssertEqual(ConversationVoiceSections.clock(3725), "1:02:05")
    }

    func testEmptyAndPeopleOnly() {
        XCTAssertTrue(ConversationVoiceSections([]).notPeople.isEmpty)
        let only = ConversationVoiceSections(Self.sample.filter(ConversationVoiceSections.isPerson))
        XCTAssertEqual(only.notPeopleCount, 0)
        XCTAssertEqual(only.people.count, 3)
    }

    /// SHV1: unnamed voices too short to recognize fold into one "Short voices" row; named ones and real voices stay.
    func testShortUnnamedVoicesFoldTogether() {
        let pieces = (0..<20).map { Self.voice(20 + $0, Double(1 + $0 % 14), at: Int64(1000 + $0 * 60)) }
        let speakers = Self.sample + pieces + [Self.voice(50, 45, at: 2000), Self.voice(51, 4, at: 2100, person: (4, "Ivy"), assignment: .auto)]
        let sections = ConversationVoiceSections(speakers)
        XCTAssertEqual(sections.people.map(\.displayLabel), ["Me", "Dan", "Dana Whitfield", "Ivy", "Voice 150"])
        XCTAssertEqual(sections.short.count, 20)
        XCTAssertEqual(sections.short.first?.seconds, 14, "longest first")
        XCTAssertEqual(sections.notPeopleCount, 8, "not-people grouping is unchanged")
    }

    /// SHV1: in a short conversation a voice holding a real share of it is a voice, not a short piece.
    func testShareOfAShortConversationKeepsAVoice() {
        let sections = ConversationVoiceSections([Self.voice(1, 60, at: 0, person: (1, "Me"), owner: true, assignment: .owner), Self.voice(2, 8, at: 30)])
        XCTAssertEqual(sections.people.count, 2)
        XCTAssertTrue(sections.short.isEmpty)
    }
}

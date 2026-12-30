import XCTest
import GRDB
@testable import Recap

@MainActor final class SB5Tests: XCTestCase {
    private func voice(_ number: Int, _ seconds: Double, name: String? = nil, owner: Bool = false) -> ConversationSpeaker {
        ConversationSpeaker(number: number, turnIDs: [Int64(number)], personID: name == nil ? nil : Int64(number), personName: name,
                            isOwner: owner, assignment: name == nil ? .none : .owner, confidence: name == nil ? nil : 1,
                            seconds: seconds, firstStart: 0, clusters: [Int64(number + 45)])
    }
    func testPeopleOnlyAndAllUnknownsCounted() {
        let voices = [voice(1, 300, name: "Dan"), voice(2, 10, name: "Me", owner: true), voice(3, 19), voice(4, 20), voice(5, 21), voice(6, 22), voice(7, 23), voice(8, 0.1)]
        let summary = ConversationPeopleSummary(voices)
        XCTAssertEqual(summary.chips.map(\.number), [2, 1])
        XCTAssertEqual(summary.otherVoiceCount, 6, "Every unnamed voice stays in review")
        XCTAssertEqual(summary.chips.last?.displayLabel, "Dan")
    }
    func testAllUnknownsCollapseRegardlessOfDuration() {
        let twenty = ConversationPeopleSummary([voice(1, 979, name: "Dan"), voice(2, 20), voice(3, 1)])
        XCTAssertEqual(twenty.chips.map(\.number), [1]); XCTAssertEqual(twenty.otherVoiceCount, 2)
        let fivePercent = ConversationPeopleSummary([voice(1, 94, name: "Dan"), voice(2, 5), voice(3, 1)])
        XCTAssertEqual(fivePercent.chips.map(\.number), [1]); XCTAssertEqual(fivePercent.otherVoiceCount, 2)
        XCTAssertTrue(ConversationPeopleSummary([voice(1, 100)]).chips.isEmpty)
    }
    func testReviewRemainsReachableAfterEveryVoiceIsHandled() {
        let named = voice(1, 90, name: "Dan")
        var dismissed = voice(2, 1); dismissed.namingDismissed = true; dismissed.suppressedProfileID = 7
        var other = voice(3, 20); other.nonPersonReason = .other
        let summary = ConversationPeopleSummary([named, dismissed, other])
        XCTAssertEqual(summary.chips.map(\.number), [1])
        XCTAssertEqual(summary.reviewTitle, "2 other voices")
        XCTAssertTrue(summary.hasVoices)
        XCTAssertEqual(ConversationPeopleSummary([named]).reviewTitle, "Voices")
        XCTAssertTrue(ConversationPeopleSummary([named]).hasVoices)
        XCTAssertFalse(ConversationPeopleSummary([]).hasVoices)
    }
    func testTaggedPeopleRemainPeopleRegardlessOfTheirNames() {
        let grok = voice(1, 30, name: "Grok")
        let siri = voice(2, 20, name: "Siri")
        let owner = voice(3, 10, name: "Me", owner: true)
        let summary = ConversationPeopleSummary([grok, siri, owner])
        XCTAssertEqual(summary.chips.map(\.number), [3, 1, 2])
        XCTAssertEqual(summary.otherVoiceCount, 0)
        XCTAssertEqual(summary.unknownVoices.count, 0)
    }
    func testQuestionMarkAlwaysHasActionablePendingPerson() throws {
        let fixture = SB5Fixtures(count: 3, guesses: true)
        let speakers = try fixture.lineSpeakers(conversationID: 1, lines: []).speakers
        for speaker in speakers.prefix(2) {
            XCTAssertNotNil(RecapSpeakers.pendingConfirmation(speaker))
            XCTAssertTrue(SpeakerChip(speaker: speaker, action: {}).title.hasSuffix("?"))
        }
        XCTAssertEqual(SpeakerChip(speaker: speakers[2], action: {}).title, "Voice 48")
        let missing = ConversationSpeaker(number: 1, turnIDs: [1], personID: 99, personName: nil, isOwner: false, assignment: .auto, confidence: 0.6, seconds: 20, firstStart: 0)
        XCTAssertNil(RecapSpeakers.pendingConfirmation(missing))
        XCTAssertFalse(SpeakerChip(speaker: missing, action: {}).title.contains("?"))
    }

    /// Actual store writes prove the header's yes/no actions teach/reject and reach SPK2's existing refresh queue.
    func testOwnerAndPersonConfirmationAndRejectionTrainAndRefresh() async throws {
        for owner in [false, true] {
            for yes in [false, true] {
                let f = try QueueFixture()
                let cid = try f.conversation([("Bring the plans", t0, t0 + 30_000)])
                let segment = try XCTUnwrap(try f.rows("SELECT segment_id FROM transcript_chunk LIMIT 1").first?["segment_id"] as Int64?)
                let person = try await f.database.queue.write { db -> Int64 in
                    try db.execute(sql: "INSERT INTO person(name,is_self,owner_named) VALUES(?,?,1)", arguments: [owner ? "Mark" : "Dan", owner])
                    return db.lastInsertedRowID
                }
                var vector = [Float](repeating: 0, count: 256); vector[0] = 1
                let store = SpeakerStore(database: f.database, now: { f.now })
                store.processingEnabled = { true }; store.extractionSettings = { f.settings }
                let turns = try store.commit(segmentID: segment, batchStart: t0, turns: [.init(start: t0, end: t0 + 30_000, label: "S1", embedding: vector, loudness: -20)], through: t0 + 30_000, expectedForgetRevision: 0)
                try f.write { db in
                    try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='auto',confidence=0.65 WHERE id=?", arguments: [person, turns[0]])
                    try db.execute(sql: "UPDATE job SET state='done'")
                }
                let model = RecapSpeakers(toasts: FixToasts())
                model.configure(store: store, conversation: RecapConversation(id: "test", startMilliseconds: t0, endMilliseconds: t0 + 30_000, lines: [], conversationID: cid))
                await model.reload()
                let speaker = try XCTUnwrap(model.speakers.first)
                XCTAssertNotNil(RecapSpeakers.pendingConfirmation(speaker))
                if yes { await model.confirm(speaker) } else { await model.notThem(speaker) }
                let updated = try XCTUnwrap(model.speakers.first)
                XCTAssertEqual(updated.personID, yes ? person : nil)
                XCTAssertEqual(updated.assignment, yes ? .owner : .none)
                let samples = try f.rows("SELECT COUNT(*) AS n FROM voice_sample WHERE kind='tagged'").first?["n"] as Int?
                XCTAssertEqual(samples, yes ? 1 : 0)
                if !yes {
                    XCTAssertEqual(try f.rows("SELECT COUNT(*) AS n FROM voice_rejection WHERE person_id=?", [person]).first?["n"] as Int?, 1)
                    XCTAssertEqual(try f.desired(cid).count, 0, "v2 step 9: speaker rejection queues nothing")
                }
                XCTAssertNotNil(model.toasts.current?.undo)
            }
        }
    }
}

import XCTest
import GRDB
@testable import Recap

/// A handover appears in Today's Commitments with a moment to play. A detail from the same moment appears once,
/// under the commitment. Real storage, builder and extraction apply; no provider.
@MainActor
final class TodayCommitmentsTests: ForgetTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let day = "2026-11-11"
    private let en = Locale(identifier: "en_US")

    private func page(_ f: ForgetFixture) throws -> DayPageContent {
        try DayModel.loadPage(store: f.store, day: day, now: Date(timeIntervalSince1970: Double(t0) / 1000), locale: en, timeZone: utc)
    }

    /// The handover, with its detail marked key (the recap's own pick) and a separate aside later on: 90 s on, past the
    /// 30 s same-moment window and inside the 120 s conversation gap, so both lines are one conversation.
    private func handover(_ f: ForgetFixture) throws -> Int64 {
        let id = try f.conversation([("Set out the paper about 45 minutes before I arrive, it's in the blue cabinet.", at(0), at(6)),
                                     ("By the way, the gallery said the posters arrive Tuesday.", at(90), at(96))])
        try f.extract(id, extraction(people: [("np1", "Felix")],
                                     items: [XItem(kind: "promise", text: "Set out the paper about 45 minutes before Felix arrives.", chunks: ["c1"], person: "np1"),
                                             XItem(text: "The paper is in the blue cabinet.", chunks: ["c1"], person: "np1"),
                                             XItem(text: "The gallery's posters arrive Tuesday.", chunks: ["c2"], person: "np1")]))
        try f.write { db in
            try db.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL")
            try db.execute(sql: "UPDATE item SET direction='i_owe' WHERE kind='promise'")
        }
        let uids = try f.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? AND kind='fact' ORDER BY id", arguments: [id])
        }
        let notes = Dictionary(uniqueKeysWithValues: uids.map { ($0, RecapLayout.Note(key: true, type: "instruction")) })
        let layout = RecapLayout(groups: [], auto: true, notes: notes, signal: nil)
        try f.write { try $0.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                                     arguments: [layout.encoded(), String(id)]) }
        return id
    }

    func testAHandoverShowsUnderCommitmentsAndItsTwinDetailShowsOnce() throws {
        let f = try ForgetFixture()
        let id = try handover(f)
        let content = try page(f)
        let commitment = try XCTUnwrap(content.commitments.first)
        XCTAssertEqual(content.commitments.map(\.line.text), ["Set out the paper about 45 minutes before Felix arrives."])
        XCTAssertEqual(commitment.person, "Felix asked you")
        let shown = (content.remember + content.alsoNoted).map(\.line.text)
        XCTAssertFalse(shown.contains("The paper is in the blue cabinet."), "said in the same breath: once, under the commitment")
        XCTAssertTrue(shown.contains("The gallery's posters arrive Tuesday."), "a detail said at another moment still shows")
        // The play chip plays the moment it was said, proved again on tap.
        let cited = try XCTUnwrap(commitment.line.cited)
        XCTAssertEqual(cited.proof, .commitment(conversationID: id))
        XCTAssertTrue(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(commitment.line.moment), timeZone: utc))
        try f.write { try DayRemember.remove(cited.uid, db: $0) }
        XCTAssertFalse(try DayModel.prove(store: f.store, cited: cited, anchor: try XCTUnwrap(commitment.line.moment), timeZone: utc),
                       "a line marked Done never plays from a stale page")
        XCTAssertEqual(try page(f).commitments, [])
    }

    /// Done sync: the owner's Done sets the commitment status to done and the mirror reports it handled.
    /// When an agent calls mark_handled through the Claude feed, the line is hidden the same way.
    func testDoneSetsTheStatusAgentsReadAndAnAgentsDoneHidesTheLine() throws {
        let f = try ForgetFixture()
        _ = try handover(f)
        let cited = try XCTUnwrap(try page(f).commitments.first?.line.cited)
        try f.write { try DayCommitments.markDone($0, uid: cited.uid) }
        let status = try f.database.queue.read { try String.fetchOne($0, sql: "SELECT follow_up_status FROM item WHERE uid=?", arguments: [cited.uid]) }
        XCTAssertEqual(status, "done")
        XCTAssertEqual(try page(f).commitments, [], "a commitment whose status is done, set by the owner or by an agent, leaves Today")
        XCTAssertEqual(try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item WHERE kind='fact' AND follow_up_status='done'") }, 0,
                       "only the commitment changes")
    }

    /// Release review #821: the same-moment rule thins Also noted only. An important detail said in the same breath as a
    /// commitment stays in Things to Remember.
    func testAnImportantDetailSaidWithACommitmentStaysInThingsToRemember() throws {
        let f = try ForgetFixture()
        let id = try handover(f)
        let uids = try f.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? AND kind='fact' ORDER BY id", arguments: [id])
        }
        var notes = Dictionary(uniqueKeysWithValues: uids.map { ($0, RecapLayout.Note(key: true, type: "instruction")) })
        notes[try XCTUnwrap(uids.first)] = RecapLayout.Note(key: true, type: "change")
        let layout = RecapLayout(groups: [], auto: true, notes: notes, signal: nil)
        try f.write { try $0.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                                     arguments: [layout.encoded(), String(id)]) }
        let content = try page(f)
        XCTAssertEqual(content.commitments.map(\.line.text), ["Set out the paper about 45 minutes before Felix arrives."])
        XCTAssertTrue(content.remember.map(\.line.text).contains("The paper is in the blue cabinet."))
        XCTAssertFalse(content.alsoNoted.map(\.line.text).contains("The paper is in the blue cabinet."))
    }

    func testTheWindow() {
        func shows(_ due: String, said: String) -> Bool {
            DayCommitments.current(due: due, saidDay: said, today: "2026-12-01", yesterday: "2026-11-30", tomorrow: "2026-12-02")
        }
        XCTAssertTrue(shows("", said: "2026-12-01"))
        XCTAssertTrue(shows("", said: "2026-11-30"), "undated: through the day after it was said")
        XCTAssertFalse(shows("", said: "2026-11-29"))
        XCTAssertTrue(shows("2026-12-01", said: "2026-11-20"), "due today, said long ago")
        XCTAssertTrue(shows("2026-12-02", said: "2026-11-20"), "due tomorrow")
        XCTAssertFalse(shows("2026-12-05", said: "2026-11-20"), "a later date said long ago waits")
        XCTAssertTrue(shows("2026-12-05", said: "2026-11-30"), "a later date said yesterday shows")
        XCTAssertFalse(shows("2026-11-30", said: "2026-11-30"), "its day has passed")
    }
}

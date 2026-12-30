import XCTest
import GRDB
@testable import Recap

/// Invented timestamped transcript scenarios exercise regrouping. No provider/network.
/// The repository supplies no recorded day audio (only known-speech.frames); do not call these
/// live VAD accuracy evidence. Actual decoder/VAD bridging is tested separately below.
final class ConversationOperationsTests: XCTestCase {
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }
    private func reply(ambient: Bool = false, continues: Bool = false, two: Bool = false, line: Int = 0, topic: Bool = false) throws -> String {
        var object = try JSONSerialization.jsonObject(with: Data(extraction(items: []).utf8)) as! [String: Any]
        object["ambient"] = ambient; object["continues_previous"] = continues; object["looks_like_two"] = two
        object["split_at_line"] = line; object["topic_shift"] = topic
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func spans(_ f: QueueFixture) throws -> [[Int64]] {
        try f.store.conversations().map { [$0.startTime, $0.endTime] }
    }
    func testDayBackToBack60SecondGapModelSplitPersistsAndQueuesBothThenUndo() throws {
        let f = try QueueFixture(onDisk: true)
        let id = try f.conversation([("Me: deck delivery?", t0, t0+10_000), ("Me: hello, ready for lunch?", t0+70_000, t0+80_000)])
        try f.extract(id, reply(two: true, line: 2))
        XCTAssertEqual(try spans(f), [[t0,t0+10_000],[t0+70_000,t0+80_000]])
        let split = try XCTUnwrap(operations(f).history().first)
        XCTAssertEqual(split["origin"] as String, "model")
        let right = try XCTUnwrap(f.store.conversations().last)
        XCTAssertEqual(try f.desired(id).count, 1)
        XCTAssertEqual(try f.desired(right.id).count, 1)
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(id)))
        try f.reopen()
        try f.builder.rebuildAll()
        XCTAssertEqual(try spans(f).count, 2)
        try operations(f).undo(.init(id: split["id"]))
        XCTAssertEqual(try spans(f), [[t0,t0+80_000]])
        try f.extract(id, reply(two: true, line: 2))
        XCTAssertEqual(try spans(f).count, 1, "Undo prevents repeating the automatic split")
    }
    func testDayTVIsRetainedExcludedAndUndoRestoresClassification() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("TV: tonight's show",t0,t0+10_000)])
        try f.extract(id, reply(ambient: true))
        XCTAssertTrue(try XCTUnwrap(f.store.conversations().first).ambient)
        XCTAssertEqual(try RollupStore(store: f.store).conversations(scope: "2026-11-11").count, 0)
        let token = try XCTUnwrap(operations(f).history().first)
        try operations(f).undo(.init(id: token["id"]))
        XCTAssertFalse(try XCTUnwrap(f.store.conversations().first).ambient)
        let manual = try operations(f).markNotConversation(id)
        XCTAssertTrue(try XCTUnwrap(f.store.conversations().first).ambient)
        try operations(f).undo(manual)
        XCTAssertFalse(try XCTUnwrap(f.store.conversations().first).ambient)
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_chunk"), 1)
    }
    /// R173 supersedes R34 for pendant audio: a three-minute pause is soft, so the model's
    /// continuation joins it; over 10 min it cannot, while the owner's Combine always can.
    func testDayThreeMinutePauseContinuationJoinsUnderR173() throws {
        let f = try QueueFixture()
        let opening = try f.conversation([("Me: let's pause for a moment", t0,t0+10_000)])
        try f.extract(opening, reply())
        let second = try f.conversation([("Me: picking up our discussion",t0+190_000,t0+200_000)])
        try f.extract(second, reply(continues: true))
        XCTAssertEqual(try spans(f), [[t0,t0+10_000],[t0+190_000,t0+200_000]], "v2 step 8: a published continuation is never regrouped automatically")
        let g = try QueueFixture()
        let first = try g.conversation([("Me: let's pause for a moment", t0,t0+10_000)])
        let late = try g.conversation([("Me: picking up our discussion",t0+700_000,t0+710_000)])
        try g.extract(late, reply(continues: true))
        XCTAssertEqual(try spans(g).count, 2)
        XCTAssertNoThrow(try operations(g).combine(first, late))
        XCTAssertEqual(try spans(g).count, 1)
    }
    func testSeparateCombineAndUndoKeepRightIdentityAndOwnerItems() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("a",t0,t0+10_000),("b",t0+70_000,t0+80_000)])
        try f.extract(id, extraction(items: [XItem(text: "kept left", chunks: ["c1"]), XItem(text: "kept right", chunks: ["c2"])]))
        try f.write { try $0.execute(sql: "UPDATE item SET owner_state='confirmed'") }
        let held = try XCTUnwrap(f.items(id).first { $0.text == "kept right" }).uid
        let op = operations(f)
        let split = try op.separate(id, at: 2)
        let right = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertEqual(try f.store.item(uid: held)?.conversationID, right)
        let joined = try op.combine(id, right)
        XCTAssertEqual(try spans(f).count, 1)
        XCTAssertEqual(try f.desired(right).count, 0)
        XCTAssertEqual(try f.store.item(uid: held)?.conversationID, id)
        try op.undo(joined)
        XCTAssertEqual(try f.store.item(uid: held)?.conversationID, right)
        XCTAssertEqual(try f.store.item(uid: held)?.ownerState, "confirmed")
        XCTAssertEqual(try f.store.conversations().map(\.id), [id,right])
        XCTAssertEqual(try f.desired(right).count, 1)
        try op.undo(split)
        XCTAssertEqual(try spans(f).count, 1)
        XCTAssertThrowsError(try op.undo(split))
        XCTAssertThrowsError(try op.separate(id, at: 1))
        XCTAssertThrowsError(try op.separate(id, at: 3))
    }
    func testUndoCombineRestoresItsOwnRightRowAfterEarlierSplitHistory() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("a",t0,t0+10_000),("b",t0+70_000,t0+80_000)])
        let op = operations(f)
        let first = try op.separate(id,at:2)
        let oldRight = try XCTUnwrap(f.store.conversations().last).id
        try op.undo(first)
        _ = try op.separate(id,at:2)
        let newRight = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertNotEqual(oldRight,newRight,"Ordinary regrouping preserves R59 historical identities")
        let merge = try op.combine(id,newRight)
        try op.undo(merge)
        XCTAssertEqual(try f.store.conversations().map(\.id),[id,newRight])
    }
    func testTopicShiftUsesSavedPartLineIndexAndInvalidSplitIsIgnored() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("a",t0,t0+10_000),("b",t0+20_000,t0+30_000)])
        try f.extract(id, reply(two: true, line: 500))
        XCTAssertEqual(try spans(f).count, 1)
        // RV3 (#233): a Redo applies no model split, so the valid topic shift is checked on a first recap.
        try f.reextract(id, model: "fixture-2")
        try f.extract(id, reply(line: 2, topic: true))
        XCTAssertEqual(try spans(f).count, 1, "Redo never moves a boundary")
        let g = try QueueFixture()
        let first = try g.conversation([("a",t0,t0+10_000),("b",t0+20_000,t0+30_000)])
        try g.extract(first, reply(line: 2, topic: true))
        XCTAssertEqual(try spans(g), [[t0,t0+10_000],[t0+20_000,t0+30_000]])
    }
    /// BND7: packing, a print-shop pickup and unpacking with no pause. The first recap splits at arrival,
    /// the right part's own first recap splits at departure, and a later "continues" never rejoins a model split.
    func testNoPauseArrivalAndDepartureSplitOneAtATime() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Me: the poster tubes are packed", t0, t0+20_000),
                                     ("Welcome to the print shop. Your posters are ready.", t0+30_000, t0+50_000),
                                     ("Me: the colors look great. Thank you.", t0+60_000, t0+80_000),
                                     ("Me: which shelf holds the poster tubes?", t0+90_000, t0+110_000)])
        try f.extract(id, reply(line: 2, topic: true))
        XCTAssertEqual(try spans(f), [[t0,t0+20_000],[t0+30_000,t0+110_000]])
        let visit = try XCTUnwrap(f.store.conversations().last)
        try f.extract(visit.id, reply(line: 3, topic: true))
        XCTAssertEqual(try spans(f), [[t0,t0+20_000],[t0+30_000,t0+80_000],[t0+90_000,t0+110_000]])
        let home = try XCTUnwrap(f.store.conversations().last)
        try f.extract(home.id, reply(continues: true))
        XCTAssertEqual(try spans(f).count, 3, "a model split is never rejoined by a later continues_previous")
    }
    /// Redo replaces the recap in place and keeps the previous one in Versions, even if the reply asks for a split.
    func testRedoNeverMovesABoundaryAndKeepsTheOldRecap() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Me: the poster tubes are packed", t0, t0+20_000),
                                     ("Welcome to the print shop. Your posters are ready.", t0+30_000, t0+50_000)])
        try f.extract(id, reply())
        XCTAssertEqual(try spans(f).count, 1)
        try f.reextract(id, model: "grok-4.7-b")
        try f.extract(id, reply(line: 2, topic: true))
        XCTAssertEqual(try spans(f), [[t0, t0+50_000]], "Redo replaces the recap, never the boundaries")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE kind='split'"), 0)
        XCTAssertEqual(try RecapVersionStore(database: f.database).versions(conversationID: id).map(\.source), ["Redo"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]), 1)
    }
    /// Audit 2: a Redo that comes back "ambient" must not hide the recap the owner asked to rewrite.
    func testRedoNeverHidesTheRecapItRewrote() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Me: the printer arrives Wednesday", t0, t0+20_000)])
        try f.extract(id, reply())
        XCTAssertFalse(try XCTUnwrap(f.store.conversations().first).ambient)
        try f.reextract(id, model: "grok-4.7-b")
        try f.extract(id, reply(ambient: true))
        XCTAssertFalse(try XCTUnwrap(f.store.conversations().first).ambient, "Redo keeps the card's classification")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE kind='ambient'"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]), 1)
    }
    /// A Combine retires the right card into the left; its recap is kept as a "Regroup" version,
    /// listed and restorable from the conversation that now holds its words.
    func testCombineKeepsTheRetiredRecapInTheSurvivorsVersions() throws {
        let f = try QueueFixture()
        let left = try f.conversation([("Me: left talk", t0, t0+10_000)])
        try f.extract(left, extraction(title: "Left", items: []))
        let right = try f.conversation([("Me: right talk", t0+190_000, t0+200_000)])
        try f.extract(right, extraction(title: "Right", items: []))
        XCTAssertEqual(try spans(f).count, 2)
        try operations(f).combine(left, right)
        XCTAssertEqual(try spans(f).count, 1)
        let survivor = try XCTUnwrap(f.store.conversations().first).id
        let versions = try RecapVersionStore(database: f.database).versions(conversationID: survivor)
        let kept = try XCTUnwrap(versions.first { $0.body.contains("\"Right\"") }, "the retired card's recap is never dropped")
        XCTAssertEqual(kept.source, "Regroup")
        try RecapVersionStore(database: f.database).restore(kept.id, conversationID: survivor)
        let body = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(survivor)]).first)["body"] as String
        XCTAssertTrue(body.contains("\"Right\""))
    }
    func testShortContinuationMergesAudioSplitAndUndo() throws {
        let f = try QueueFixture()
        try f.chunk("first",t0,t0+10_000)
        try f.chunk("resumed",t0+70_000,t0+80_000)
        let builder = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings }, audioSignals: { _,_ in [.init(start:t0+10_000,end:t0+70_000,speech:false)] })
        try builder.drain()
        XCTAssertEqual(try spans(f).count, 2)
        // The earlier card is already published, as it is in the app by the time its neighbour's
        // first recap lands. A first recap may only reshape its own card (v2 step 8).
        let earlier = try XCTUnwrap(f.store.conversations().first).id
        try f.extract(earlier, reply())
        let right = try XCTUnwrap(f.store.conversations().last).id
        try f.extract(right, reply(continues: true))
        XCTAssertEqual(try spans(f).count, 2, "v2 step 8: a published short continuation stays split until the owner combines it")
        XCTAssertEqual(try f.store.conversations().last?.id, right)
    }
    func testAmbientUndoOutOfOrderReturnsOriginalBaselineAndNoOpDrainsDoNotDirtySnapshots() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("TV",t0,t0+10_000)])
        let op = operations(f)
        let first = try op.markNotConversation(id)
        let second = try op.markNotConversation(id,false)
        try op.undo(first)
        try op.undo(second)
        XCTAssertFalse(try XCTUnwrap(f.store.conversations().first).ambient)
        _ = try op.markNotConversation(id)
        let sequence = try f.count("SELECT value FROM change_seq")
        try f.builder.drain()
        XCTAssertEqual(try f.count("SELECT value FROM change_seq"),sequence)
        XCTAssertTrue(try XCTUnwrap(f.store.conversations().first).ambient)
    }
    func testVisibilityDefaultsHiddenAndOptInShowsRetainedTV() {
        let tv = RecapConversation(id:"tv",startMilliseconds:0,endMilliseconds:1,lines:[],isAmbient:true)
        let real = RecapConversation(id:"real",startMilliseconds:2,endMilliseconds:3,lines:[])
        XCTAssertEqual(ConversationGrouping.visible([tv,real]).map(\.id), ["real"])
        XCTAssertEqual(ConversationGrouping.visible([tv,real],showNotConversations:true).map(\.id), ["tv","real"])
    }
}

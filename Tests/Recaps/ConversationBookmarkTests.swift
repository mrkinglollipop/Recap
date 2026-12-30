import XCTest
import GRDB
@testable import Recap

final class ConversationBookmarkTests: XCTestCase {
    private func cards(_ f: QueueFixture) throws -> [RecapConversation] {
        try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false).recapConversations()
    }
    private func set(_ f: QueueFixture, _ id: Int64, _ value: Bool) throws {
        try ConversationBookmarks.set(value, conversation: id, database: f.database)
    }
    func testSetClearReopenReprocessAndSnapshotSequence() throws {
        let f = try QueueFixture(onDisk: true)
        let id = try f.conversation([("first",t0,t0+10_000)])
        let seq = try f.count("SELECT value FROM change_seq")
        try set(f,id,true)
        XCTAssertEqual(try f.count("SELECT value FROM change_seq"), seq+1)
        XCTAssertTrue(try XCTUnwrap(cards(f).first).bookmarked)
        try f.reopen(); try f.builder.rebuildAll()
        try f.reextract(id, model: "bookmark-reprocess")
        try f.extract(id, extraction(items: []))
        XCTAssertTrue(try XCTUnwrap(cards(f).first).bookmarked)
        let doc = try f.database.queue.read { try MirrorDocument.readAll($0, store: f.store) }.documents[String(id)]
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(doc)) as? [String: Any] != nil, true)
        let payload = try JSONSerialization.jsonObject(with: XCTUnwrap(doc)) as! [String: Any]
        XCTAssertEqual(payload["bookmarked"] as? Bool, true)
        try set(f,id,false); try f.builder.rebuildAll()
        XCTAssertFalse(try XCTUnwrap(cards(f).first).bookmarked)
        XCTAssertThrowsError(try set(f,Int64.max,true))
    }
    func testPendantInferenceOwnerRemovalWinsAcrossRebuildAndReopen() throws {
        let f = try QueueFixture(onDisk: true)
        let id = try f.conversation([("a",t0,t0+10_000)])
        try f.write { try $0.execute(sql: "INSERT INTO bookmark(time,label) VALUES(?,'Pendant tap')", arguments: [Double(t0+5_000)/1000]) }
        var card = try XCTUnwrap(cards(f).first)
        XCTAssertTrue(card.bookmarked); XCTAssertTrue(card.markedOnPendant)
        XCTAssertTrue(card.accessibilityLabel.contains("Marked on pendant"))
        try set(f,id,false)
        try f.reopen(); try f.builder.rebuildAll()
        card = try XCTUnwrap(cards(f).first)
        XCTAssertFalse(card.bookmarked); XCTAssertFalse(card.markedOnPendant)
        XCTAssertEqual(try f.count("SELECT count(*) FROM bookmark"),1,"Removing the conversation flag must not erase audio marks")
        try set(f,id,true)
        XCTAssertTrue(try XCTUnwrap(cards(f).first).bookmarked)
        XCTAssertFalse(try XCTUnwrap(cards(f).first).markedOnPendant)
    }
    func testPendantBoundsAndSegmentScope() throws {
        let f = try QueueFixture()
        _ = try f.conversation([("a",t0,t0+10_000)])
        try f.write { try $0.execute(sql: "INSERT INTO bookmark(time) VALUES(?)", arguments: [Double(t0-1)/1000]) }
        XCTAssertFalse(try XCTUnwrap(cards(f).first).bookmarked)
        try f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time) VALUES(99,?,?)", arguments: [Double(t0+100_000)/1000, Double(t0+110_000)/1000])
            try db.execute(sql: "INSERT INTO bookmark(segment_id,time) VALUES(99,?)", arguments: [Double(t0+5_000)/1000])
        }
        XCTAssertFalse(try XCTUnwrap(cards(f).first).bookmarked,"A mark scoped to another segment cannot bookmark this conversation")
        try f.write { try $0.execute(sql: "INSERT INTO bookmark(time) VALUES(?)", arguments: [Double(t0+10_000)/1000]) }
        XCTAssertTrue(try XCTUnwrap(cards(f).first).bookmarked)
    }
    func testSeparateKeepsOwnerOrPendantBookmarkOnBothThenCombineKeepsEither() throws {
        for pendant in [false,true] {
            let f = try QueueFixture()
            let id = try f.conversation([("a",t0,t0+10_000),("b",t0+70_000,t0+80_000)])
            if pendant {
                try f.write { try $0.execute(sql: "INSERT INTO bookmark(time) VALUES(?)", arguments: [Double(t0+75_000)/1000]) }
            } else { try set(f,id,true) }
            let op = ConversationOperations(store:f.store, settings:{ f.settings }, now:{ f.now })
            try op.separate(id,at:2)
            var values = try cards(f)
            XCTAssertEqual(values.count,2); XCTAssertTrue(values.allSatisfy(\.bookmarked))
            try set(f,id,false)
            try op.combineAny(id,try XCTUnwrap(values.last?.conversationID))
            values = try cards(f)
            XCTAssertEqual(values.count,1); XCTAssertTrue(try XCTUnwrap(values.first).bookmarked)
            let join = try XCTUnwrap(op.joins(start:t0,end:t0+80_000).last)
            try op.separateAgain(join)
            XCTAssertTrue(try cards(f).allSatisfy(\.bookmarked))
        }
    }
    func testOwnerRemovalSurvivesSeparateAndFilterComposesWithHidden() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("a",t0,t0+10_000),("b",t0+70_000,t0+80_000)])
        try f.write { try $0.execute(sql: "INSERT INTO bookmark(time) VALUES(?)", arguments: [Double(t0+5_000)/1000]) }
        try set(f,id,false)
        let op = ConversationOperations(store:f.store, settings:{ f.settings }, now:{ f.now })
        try op.separate(id,at:2)
        var values = try cards(f)
        XCTAssertFalse(values.contains(where: \.bookmarked))
        try set(f,id,true); try op.markNotConversation(id)
        values = try cards(f)
        XCTAssertTrue(ConversationGrouping.visible(values,bookmarkedOnly:true).isEmpty)
        XCTAssertEqual(ConversationGrouping.visible(values,showNotConversations:true,bookmarkedOnly:true).map(\.conversationID),[id])
        XCTAssertEqual(ConversationGrouping.visible(values).count,1)
    }
}

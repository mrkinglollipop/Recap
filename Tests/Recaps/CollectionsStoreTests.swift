import XCTest
import GRDB
@testable import Recap

final class CollectionsStoreTests: XCTestCase {
    func testNamesOrderingMembershipAndCascades() throws {
        let f = try QueueFixture(), store = CollectionsStore(database: f.database, now: { 123 })
        let a = try f.conversation([("a", t0, t0+10_000)])
        let b = try f.conversation([("b", t0+3_600_000, t0+3_610_000)])
        let first = try store.create(name: " Kitchen remodel ")
        let second = try store.create(name: "Book club")
        XCTAssertEqual(try store.list().map(\.id), [second, first])
        XCTAssertThrowsError(try store.create(name: "kItChEn ReMoDeL"))
        XCTAssertThrowsError(try store.rename(second, to: "KITCHEN REMODEL"))
        XCTAssertThrowsError(try store.create(name: "  \n"))
        let unicode = try store.create(name: "Été")
        XCTAssertThrowsError(try store.create(name: "ÉTÉ"))
        try store.rename(unicode, to: "été")
        try store.add(conversation: a, to: first); try store.add(conversation: a, to: first)
        try store.add(conversation: b, to: first); try store.add(conversation: b, to: second)
        XCTAssertEqual(try store.members(collection: first), [a,b])
        let at = try XCTUnwrap(store.remove(conversation: a, from: first))
        XCTAssertEqual(try store.members(collection: first), [b])
        try store.restore(conversation: a, to: first, addedAt: at)
        XCTAssertEqual(try store.collections(conversation: a).map(\.id), [first])
        try store.delete(first)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state!='merged'"), 2)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM collection_item"), 1)
        try f.write { try $0.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [b]) }
        XCTAssertEqual(try store.members(collection: second), [])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM collection_item"), 0)
    }
    func testAllEditsAdvanceSnapshotSequenceAndUpgradePreservesContent() throws {
        let f = try QueueFixture(onDisk: true), store = CollectionsStore(database: f.database)
        let c = try f.conversation([("a", t0, t0+10_000)])
        var before = try f.count("SELECT value FROM change_seq")
        let id = try store.create(name: "Trip")
        XCTAssertGreaterThan(try f.count("SELECT value FROM change_seq"), before)
        for edit in [
            { try store.rename(id, to: "Lisbon") },
            { try store.add(conversation: c, to: id) },
            { _ = try store.remove(conversation: c, from: id) },
            { try store.add(conversation: c, to: id) },
            { try store.delete(id) }
        ] {
            before = try f.count("SELECT value FROM change_seq"); try edit()
            XCTAssertGreaterThan(try f.count("SELECT value FROM change_seq"), before)
        }
        XCTAssertTrue(RecapDatabase.accountSnapshotTables.isSuperset(of: ["collection", "collection_item"]))
        let kept = try store.create(name: "Kept", adding: c)
        try f.reopen()
        XCTAssertEqual(try CollectionsStore(database: f.database).members(collection: kept), [c])
    }
    func testCombineUnionSeparateCopyReprocessAndHiddenMembership() throws {
        let f = try QueueFixture(onDisk: true), store = CollectionsStore(database: f.database)
        let a = try f.conversation([("a",t0,t0+10_000),("b",t0+70_000,t0+80_000)])
        let left = try store.create(name: "Kitchen", adding: a)
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try op.separate(a, at: 2)
        var ids = try f.database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time") }
        XCTAssertEqual(ids.count, 2); XCTAssertEqual(try store.members(collection: left), ids.sorted())
        let right = try store.create(name: "Book club", adding: ids[1])
        try store.add(conversation: ids[0], to: right)
        try op.combineAny(ids[0], ids[1])
        XCTAssertEqual(try store.members(collection: left), [a]); XCTAssertEqual(try store.members(collection: right), [a])
        let join = try XCTUnwrap(op.joins(start:t0,end:t0+80_000).last)
        try op.separateAgain(join)
        ids = try f.database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time") }
        XCTAssertEqual(try store.members(collection: left), ids.sorted()); XCTAssertEqual(try store.members(collection: right), ids.sorted())
        try f.builder.rebuildAll()
        try f.reextract(a, model: "collections-reprocess"); try f.extract(a, extraction(items: []))
        XCTAssertEqual(try store.members(collection: left), ids.sorted())
        try op.markNotConversation(a)
        XCTAssertEqual(try store.members(collection: left), ids.sorted(), "Hidden membership stays")
        XCTAssertEqual(try store.list().first { $0.id == left }?.conversations, 1)
        try op.markNotConversation(a, false)
        XCTAssertEqual(try store.list().first { $0.id == left }?.conversations, 2)
    }
    func testCombineUnionsDisjointCollections() throws {
        let f = try QueueFixture(), store = CollectionsStore(database: f.database)
        let a = try f.conversation([("a", t0, t0+10_000)])
        let b = try f.conversation([("b", t0+3_600_000, t0+3_610_000)])
        let x = try store.create(name: "A", adding: a), y = try store.create(name: "B", adding: b)
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try op.combineAny(a,b)
        XCTAssertEqual(try store.members(collection: x), [a]); XCTAssertEqual(try store.members(collection: y), [a])
    }
    func testAskListsCollectionsAndFiltersVisibleConversations() throws {
        let f = try AskToolFixture(), store = CollectionsStore(database: f.database)
        let id = try store.create(name: "Kitchen", adding: 1)
        var state = AskTools.State()
        var args: [String: Any] = ["what":"collections", "query":"", "from":"", "to":"", "person_id":"", "topic_id":"", "collection_id":"", "place_id":"", "page":""]
        let result = try f.call("list", args, state: &state)
        let rows = try XCTUnwrap(result["collections"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows.first?["name"] as? String, "Kitchen")
        args["what"] = "conversations"; args["collection_id"] = String(id)
        XCTAssertEqual((try f.call("list", args, state: &state)["conversations"] as? [[String: Any]])?.count, 1)
        try f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=1") }
        // TRV1: Ask still lists a hidden recording, marked hidden; the collection's count leaves it out.
        let listed = try XCTUnwrap(try f.call("list", args, state: &state)["conversations"] as? [[String: Any]])
        XCTAssertEqual(listed.count, 1); XCTAssertEqual(listed.first?["hidden"] as? Int, 1)
        args["what"] = "collections"; args["collection_id"] = ""
        let hidden = try XCTUnwrap(try f.call("list", args, state: &state)["collections"] as? [[String: Any]])
        XCTAssertEqual(hidden.first?["conversations"] as? Int, 0)
    }
    func testAskListsColourMembersInFolderAndFiltersByFolder() throws {
        let f = try AskToolFixture(), store = CollectionsStore(database: f.database)
        let folder = try store.create(name: "Red work")
        try store.setColor(.red, collection: folder)
        _ = try store.setTag(.red, true, conversations: [1])
        var state = AskTools.State()
        var args: [String: Any] = ["what":"collections", "query":"", "from":"", "to":"", "person_id":"", "topic_id":"", "collection_id":"", "place_id":"", "page":""]
        let folders = try XCTUnwrap(try f.call("list", args, state: &state)["collections"] as? [[String: Any]])
        XCTAssertEqual(folders.first?["conversations"] as? Int, 1)
        args["what"] = "conversations"; args["collection_id"] = String(folder)
        let conversations = try XCTUnwrap(try f.call("list", args, state: &state)["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.map { $0["id"] as? Int64 }, [1])
    }
}

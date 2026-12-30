import XCTest
import GRDB
@testable import Recap

final class RecapVersionsTests: XCTestCase {
    private func fixture() throws -> (RecapDatabase, RecapVersionStore) {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'2026-11-16','closed')")
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1',?,0,1)", arguments: ["{\"title\":\"First\",\"gist\":\"Original\"}"])
        }
        return (database, RecapVersionStore(database: database))
    }

    func testChangeSavesPriorVersionAndRestorePreservesCurrent() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            try RecapVersionStore.saveCurrent(db, conversationID: 1, source: "Edit", now: 10)
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key='1'", arguments: ["{\"title\":\"Second\",\"gist\":\"Changed\"}"])
        }
        let original = try XCTUnwrap(store.versions(conversationID: 1).first)
        XCTAssertTrue(original.body.contains("Original"))

        try store.restore(original.id, conversationID: 1)

        XCTAssertTrue(try XCTUnwrap(ProcessingStore(database: database).summary(scope: "conversation", key: "1")).body.contains("Original"))
        let versions = try store.versions(conversationID: 1)
        XCTAssertEqual(versions.count, 2)
        XCTAssertEqual(versions.first?.source, "Restore")
        XCTAssertTrue(try XCTUnwrap(versions.first).body.contains("Changed"))
    }

    func testDeletingConversationDeletesVersions() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            try RecapVersionStore.saveCurrent(db, conversationID: 1, source: "Redo")
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key='1'; DELETE FROM conversation WHERE id=1")
        }
        XCTAssertTrue(try store.versions(conversationID: 1).isEmpty)
    }

    func testAVersionChangeAloneMarksTheSnapshotDue() throws {
        let (database, _) = try fixture()
        try database.queue.write { db in
            let start = try XCTUnwrap(Int.fetchOne(db, sql: "SELECT value FROM change_seq"))
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(1,1,'Edit','{}')")
            try db.execute(sql: "UPDATE recap_version SET created_at=2")
            try db.execute(sql: "DELETE FROM recap_version")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), start + 3, "versions are backed-up content")
        }
    }

    func testRetentionKeepsNewestFifty() throws {
        let (database, store) = try fixture()
        try database.queue.write { db in
            for stamp in 1...55 { try RecapVersionStore.saveCurrent(db, conversationID: 1, source: "Edit", now: Int64(stamp)) }
        }
        let versions = try store.versions(conversationID: 1)
        XCTAssertEqual(versions.count, 50)
        XCTAssertEqual(versions.first?.createdAt, 55)
        XCTAssertEqual(versions.last?.createdAt, 6)
    }
}

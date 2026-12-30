import XCTest
import GRDB
@testable import Recap

final class AccountKeyProofMigrationTests: XCTestCase {
    func testAdditiveProofMigrationPreservesProfileAndRejectsMalformedChecksWithoutTickingContent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let old = try RecapDatabase(path:path,stopAfter:"accounts-and-stores")
        try old.queue.write { db in
            try db.execute(sql:"INSERT INTO profile(id,uid,display_name,color,created_at,account_id,account_key_id) VALUES(1,'kept-profile','Mark','Cyan',123,'fixture-account','kept-key')")
        }
        let before = try old.queue.read { try Row.fetchAll($0,sql:"SELECT uid,display_name,color,created_at,account_id,account_key_id,key_id FROM profile") }
        try old.queue.close()
        let current = try RecapDatabase(path:path)
        try current.queue.write { db in
            XCTAssertEqual(try Row.fetchAll(db,sql:"SELECT uid,display_name,color,created_at,account_id,account_key_id,key_id FROM profile"),before)
            XCTAssertNil(try Data.fetchOne(db,sql:"SELECT account_key_check FROM profile"))
            let seq = try Int.fetchOne(db,sql:"SELECT value FROM change_seq")
            for length in [0,15,17,32] {
                XCTAssertThrowsError(try db.execute(sql:"UPDATE profile SET account_key_check=?",arguments:[Data(repeating:9,count:length)]))
            }
            try db.execute(sql:"UPDATE profile SET account_key_check=?",arguments:[Data(repeating:9,count:16)])
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT value FROM change_seq"),seq)
        }
        try current.queue.close()
        let reopened = try RecapDatabase(path:path)
        XCTAssertEqual(try reopened.queue.read { try Data.fetchOne($0,sql:"SELECT account_key_check FROM profile")?.count },16)
        try MigrationTestOrder.assertTail(reopened.queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") }, from: "accounts-and-stores")
    }
}

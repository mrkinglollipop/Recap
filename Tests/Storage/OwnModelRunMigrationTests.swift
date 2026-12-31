import GRDB
import XCTest
@testable import Recap

final class OwnModelRunMigrationTests: XCTestCase {
    func testUpgradeKeepsExistingRunAndRecapAndCanRecordOwnModelRuns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        do {
            let old = try RecapDatabase(path: path, stopAfter: "pendant-rest-tail")
            try old.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                    VALUES(1,'extract','1',1,'anthropic','fixture',1,1,'cloud',1);
                    INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{}',1,1);
                    """)
            }
        }
        let current = try RecapDatabase(path: path)
        try current.queue.write { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT provider FROM summary JOIN run ON run.id=summary.run_id"), "anthropic")
            try db.execute(sql: """
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES(2,'extract','2',1,'own_model','own-model:fixture',1,1,'cloud',2);
                """)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM run WHERE provider='own_model'"), 1)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }
}
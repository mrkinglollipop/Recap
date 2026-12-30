import XCTest
import GRDB
@testable import Recap

/// PERF1: `job_input(job_id)` had no index, so SQLite built an automatic one on every per-job lookup.
final class JobInputIndexMigrationTests: XCTestCase {
    /// Catches: the upgrade losing or changing a job's inputs, or per-job lookups still scanning the table.
    func testUpgradeAddsTheJobIndexAndKeepsEveryInput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("perf1.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "org2-color-tags")
        try old.queue.write { db in
            XCTAssertFalse(try Self.indexes(db).contains("job_input_job"))
            try db.execute(sql: """
                INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                  VALUES(1,'perf1-key','perf1-generation','extract','1',0,'new','live','done','anthropic','claude-opus-5-5','medium',8,3,1,2);
                INSERT INTO job_input(job_id,start_time,end_time) VALUES(1,100,200),(1,300,400);
                """)
        }
        let before = try old.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job_input ORDER BY start_time") }
        try old.queue.close()

        let upgraded = try RecapDatabase(path: path)
        defer { try? upgraded.queue.close() }
        try upgraded.queue.read { db in
            XCTAssertTrue(try Self.indexes(db).contains("job_input_job"))
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM job_input ORDER BY start_time"), before)
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT start_time FROM job_input WHERE job_id=?", arguments: [1])
                .compactMap { $0["detail"] as String? }.joined(separator: " | ")
            XCTAssertTrue(plan.contains("job_input_job"), plan)
            XCTAssertFalse(plan.contains("AUTOMATIC"), plan)
        }
    }

    private static func indexes(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='job_input'")
    }
}

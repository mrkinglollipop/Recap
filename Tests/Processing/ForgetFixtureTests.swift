import XCTest
import GRDB
@testable import Recap

/// T2's fixture hygiene only; this does not extend Forget behavior.
final class ForgetFixtureTests: ForgetTestCase {
    func testTeardownClosesTheConnectionBeforeRemovingItsFolderTwice() throws {
        for iteration in 1...2 {
            let f = try ForgetFixture()
            let database = f.database
            let folder = f.root.deletingLastPathComponent()
            XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT 1") }, 1)
            try ForgetFixture.tearDownAll()
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            // Keep the original pointer-level assertion for the writer. A closed pool
            // no longer lends reader connections, and must report closure rather than I/O.
            try database.queue.writeWithoutTransaction { db in
                XCTAssertNil(db.sqliteConnection, "iteration \(iteration): writer must be closed before unlink")
            }
            XCTAssertThrowsError(try database.queue.unsafeRead { _ in () }) { error in
                XCTAssertEqual((error as? DatabaseError)?.resultCode, .SQLITE_MISUSE)
                XCTAssertEqual((error as? DatabaseError)?.message, "Connection is closed")
            }
            try f.close()
        }
    }

    func testFixtureRetainsFilesUntilTeardownAfterItsLastLocalUse() throws {
        func makeFile() throws -> URL {
            let f = try ForgetFixture()
            let file = f.tmp.appendingPathComponent("fixture-lifetime-sentinel")
            try Data("kept".utf8).write(to: file)
            return file
        }
        let file = try makeFile()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try ForgetFixture.tearDownAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

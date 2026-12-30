import XCTest
import GRDB
@testable import Recap

/// The `srv1-server-processing` migration: its tables, the library id and the forget outbox triggers (contract 6.1).
final class ServerProcessingSchemaTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)

    func testTheMigrationMakesItsTablesAndOneLibraryID() throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let tables = try f.strings("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'server_%' ORDER BY name")
        let firstRecapTables = ["server_first_recap_batch", "server_first_recap_cancellation", "server_first_recap_handoff"]
        XCTAssertEqual(tables, (ServerProcessingSchema.tables + firstRecapTables).sorted())
        let library = try XCTUnwrap(try f.string("SELECT library_id FROM server_library WHERE id=1"))
        XCTAssertNotNil(UUID(uuidString: library))
        XCTAssertEqual(library, library.lowercased())
        XCTAssertThrowsError(try f.execute("INSERT INTO server_library(id,library_id) VALUES(2,'x')"), "one row only")
        let segment = try f.segmentID()
        XCTAssertThrowsError(try f.execute("INSERT INTO server_processing(segment_id,state,updated_at) VALUES(?,'thinking',0)", [segment]))
        for state in ServerProcessingState.allCases {
            try f.execute("INSERT OR REPLACE INTO server_processing(segment_id,state,updated_at) VALUES(?,?,0)", [segment, state.rawValue])
        }
        XCTAssertEqual(try f.int("SELECT rejections FROM server_processing"), 0)
    }

    func testEveryForgottenRangeAndEveryHullChangeGoesIntoTheOutbox() throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let uid = try f.uid()
        try f.forget(start + 100, start + 300)
        XCTAssertEqual(try f.strings("SELECT segment_uid FROM server_forget_outbox"), [uid])
        XCTAssertEqual(try f.strings("SELECT sent_state FROM server_forget_outbox"), ["new"])
        XCTAssertEqual(try f.int("SELECT start_ms FROM server_forget_outbox"), start + 100)
        XCTAssertEqual(try f.int("SELECT end_ms FROM server_forget_outbox"), start + 300)

        // A widened hull (the rewriter at close) is a new forget for the server; an unchanged update is not.
        try f.execute("UPDATE forgotten_range SET end_time=?", [start + 400])
        try f.execute("UPDATE forgotten_range SET local_audio='removed'")
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_forget_outbox"), 2)
        XCTAssertEqual(try f.int("SELECT MAX(end_ms) FROM server_forget_outbox"), start + 400)
        let unconfirmed = try f.engine.outbox.unconfirmed()
        XCTAssertEqual(unconfirmed.map(\.segmentUid), [uid, uid])
    }

    func testAnImportsForgottenRangeNeverGoesToTheServer() throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverFallback)
        try f.makeImport()
        try f.forget(start + 100, start + 300)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM server_forget_outbox"), 0)
    }

    func testTheMirrorLeavesTheBookkeepingOut() throws {
        for table in ServerProcessingSchema.tables {
            XCTAssertTrue(MirrorDocument.unreadTables.contains(table), table)
        }
    }
}

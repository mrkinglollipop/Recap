import XCTest
import GRDB
@testable import Recap

/// Fix 4: the conversation is chosen first, in the source's own lane, and its summary read after (R118).
final class SourceLabelerTests: XCTestCase {
    private let t: Int64 = 1_793_955_600_000   // 2026-11-06 09:00:00 UTC

    /// An import (lane conversation 10, earliest) and a pendant conversation (11) overlap; a second import (12) has
    /// a conversation with no summary; a third (13) has a summary whose title is empty; an earlier pendant
    /// conversation with no summary (14) and a later one with a summary (15) overlap, two hours on.
    private func fixture() throws -> MadeFixture {
        let fixture = try MadeFixture()
        let t = self.t, later = t + 7_200_000
        try fixture.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at) VALUES
                  (2,'import-two','audio','picker',\(t - 600_000),'metadata',1,'ready',\(t)),
                  (3,'import-three','audio','picker',\(t - 300_000),'metadata',1,'ready',\(t)),
                  (4,'import-four','text','paste',\(t - 300_000),'now',1,'ready',\(t));
                INSERT INTO segment(id,start_time,uid,import_id) VALUES(20,\(Double(t) / 1000),'seg-pendant',NULL),
                  (21,\(Double(t) / 1000),'seg-import-two',2),(22,\(Double(t) / 1000),'seg-import-three',3),
                  (23,\(Double(t) / 1000),'seg-import-four',4),(24,\(Double(later) / 1000),'seg-later',NULL);
                INSERT INTO conversation(id,start_time,end_time,day,state,import_id) VALUES
                  (10,\(t - 600_000),\(t + 3_600_000),'2026-11-06','closed',2),
                  (11,\(t - 300_000),\(t + 3_600_000),'2026-11-06','closed',NULL),
                  (12,\(t - 300_000),\(t + 600_000),'2026-11-06','closed',3),
                  (13,\(t - 300_000),\(t + 600_000),'2026-11-06','closed',4),
                  (14,\(later - 600_000),\(later + 600_000),'2026-11-06','closed',NULL),
                  (15,\(later - 300_000),\(later + 600_000),'2026-11-06','closed',NULL);
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES
                  ('conversation','10','{"title":"Imported memo"}',1,1),
                  ('conversation','11','{"title":"Pendant meeting"}',1,1),
                  ('conversation','13','{"title":"   "}',1,1),
                  ('conversation','15','{"title":"Later summary"}',1,1);
                """)
        }
        return fixture
    }
    private func label(_ fixture: MadeFixture, segment: Int64, at time: Int64? = nil) throws -> String {
        let start = time ?? t
        let source = AskStore.Source(ref: "a1", segmentID: segment, segmentUID: "x", startTime: start, endTime: start + 1_000, quote: "QUOTE")
        return try XCTUnwrap(fixture.labeler.labels(for: [source])["a1"])
    }

    func testPendantSourceNeverTakesAnOverlappingImportsTitle() throws {
        XCTAssertEqual(try label(try fixture(), segment: 20), "Nov 6, 2026 · 9:00\u{202F}AM · Pendant meeting")
    }

    func testImportSourceTakesItsOwnLane() throws {
        XCTAssertTrue(try label(try fixture(), segment: 21).hasSuffix(" · Imported memo"))
    }

    func testImportWhoseConversationHasNoSummaryIsConversationNotAnotherLanesTitle() throws {
        XCTAssertTrue(try label(try fixture(), segment: 22).hasSuffix(" · Conversation"))
    }

    func testEmptyTitleIsConversation() throws {
        XCTAssertTrue(try label(try fixture(), segment: 23).hasSuffix(" · Conversation"))
    }

    /// The earliest conversation holding the start is chosen before its summary is read: no summary there means
    /// "Conversation", never a later conversation's title.
    func testConversationIsChosenBeforeItsSummary() throws {
        XCTAssertTrue(try label(try fixture(), segment: 24, at: t + 7_200_000).hasSuffix(" · Conversation"))
    }

    func testNoConversationIsConversation() throws {
        XCTAssertTrue(try label(try fixture(), segment: 20, at: t + 86_400_000).hasSuffix(" · Conversation"))
    }
}

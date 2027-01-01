import XCTest
import GRDB
@testable import Recap

final class AccountsMigrationTests: XCTestCase {
    func testUpgradePreservesLegacyRowsAndAssignsEachStoreAndIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "ask-actions")
        try old.queue.write { db in
            try db.execute(sql: """
                INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(1,'kept-profile','Mark','Cyan',123);
                INSERT INTO segment(id,start_time) VALUES(7,1);
                INSERT INTO archive_object(kind,segment_id,object_key,created_at) VALUES('audio',7,'audio/fixture',123);
                INSERT INTO archive_object(kind,object_key,created_at) VALUES('db','db/fixture',123);
                INSERT INTO archive_object(kind,first_action_id,last_action_id,object_key,created_at) VALUES('journal',1,2,'journal/fixture',123);
                INSERT INTO archive_delete(object_key,requested_at) VALUES('db/old',123);
                """)
        }
        let before = try old.queue.read { try Row.fetchAll($0, sql: "SELECT id,kind,object_key,created_at FROM archive_object ORDER BY id") }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT id,kind,object_key,created_at FROM archive_object ORDER BY id"), before)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT store FROM archive_object ORDER BY id"), ["r2","linode","linode"])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT store FROM archive_delete"), "linode")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT uid FROM profile"), "kept-profile")
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT account_id FROM profile"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT snapshot_seq FROM profile"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), 1)
        }
        try migrated.queue.close()
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.queue.read { try Int.fetchOne($0, sql: "SELECT value FROM change_seq") }, 1)
    }
    func testContentUpdateTicksButProfileAndArchiveBookkeepingDoNot() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(1,'fixture','Mark','Cyan',123)")
            let start = try Int.fetchOne(db, sql: "SELECT value FROM change_seq")!
            try db.execute(sql: "UPDATE profile SET snapshot_seq=5, server_epoch='epoch', writer_lost_at=4, events_seen=9")
            try db.execute(sql: "INSERT INTO archive_delete(object_key,requested_at) VALUES('db/fixture',1)")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), start)
            try db.execute(sql: "UPDATE profile SET display_name='Marcus'")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), start+1)
            try db.execute(sql: "UPDATE profile SET display_name='Marcus'")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), start+1)
            try db.execute(sql: "INSERT INTO setting VALUES('fixture','one'); UPDATE setting SET value='two'; DELETE FROM setting")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq"), start+4)
        }
    }
    func testEveryContentTableHasAllThreeTriggersAndAllOtherTablesHaveAnExplicitReason() throws {
        let database = try RecapDatabase(path: ":memory:")
        // Mic sleep spans are local diagnostics; ASR requests/checkpoints are resumable worker bookkeeping, not published content; receipt ledgers are local bookkeeping.
        let bookkeeping: Set<String> = ["grdb_migrations","sqlite_sequence","stt_engine","transcript_run","transcription_progress","transcript_change",
            "transcription_skip_file","transcription_upgrade_request","pendant_backlog","transcription_checkpoint","capture_pause","rule_processing_interval","mic1_sleep_span","connection_event","forget_clock","change_seq",
            "snapshot_a7","archive_object","archive_delete","job_attempt","topic_summary_attempt","transcription_attempt","batch_submission","batch_member","batch_duplicate","batch_duplicate_line","ask_attempt","made_purge","improve_run","improve_member",
            // Boundary observations are phone-local sensor context; only later conversation decisions change content.
            "boundary_place_observation",
            // ROUT5: which filing routine ran on which conversation, for once-only and Undo; the filing itself is content.
            "routine_filed",
            // Conversation ending, stage 0: phone-local minute labels for the shadow log; no content.
            "boundary_observation",
            // SPK4: when a held first recap's speaker labels could first run; no content.
            "speaker_hold",
            // SPK5: the span each first-recap job was queued with; cascades with its job, no content.
            "speaker_hold_job_span",
            // Cloud stage 1 (srv1): Recap server states, the forget outbox and the library id; ids, hashes and times only.
            "server_processing","server_forget_outbox","server_library",
            // SRV3: device-local receipts of hosted audio copies and pending hosted audio forgets; ids and times only.
            "hosted_audio_copy","hosted_audio_forget",
            // First-recap transport reservations, pending cancellations and the routine scan clock.
            "server_first_recap_batch","server_first_recap_cancellation","server_first_recap_handoff","routine_server_recap_commit",
            // AUDKEEP1: where a recording that left this iPhone was, and its hash; cascades with its segment, no content.
            "audio_offload",
            // LCL2: which offline audio still goes to Cloud, with counts; cascades with its segment, no content.
            "cloud_offline_retry",
            // RUL3: whether legacy defaults were copied into the backed-up rule table.
            "rule_store_state",
            // MCP7 delivery receipts/cursor are bookkeeping; imported content and owner actions tick their own tables.
            "claude_feed_application","claude_feed_cursor","diarization_progress",
            // CALB1: a local copy of the device calendar, re-read from EventKit on every refresh.
            "calendar_event",
            // CALU2: the day's all-day calendar entries, recap context only; also re-read from EventKit on refresh.
            "calendar_all_day",
            // TPL2: derived Claude-written template results (not in snapshots) and their spend ledger.
            "template_result","template_result_attempt",
            // CTX2: link cards searched for a recap and their search bookkeeping; both cascade with their conversation.
            // Not in the account snapshot today. `recap_link.dismissed` is owner input, so a "Not Relevant" dismissal
            // is lost on Restore: a known gap awaiting the owner's decision, listed here so the gap stays visible.
            "recap_link","recap_link_state",
            // PRF1 slice 4: the profile learning job queue; the learned rows themselves are in ProfileStore.tables.
            "profile_learning_job",
            // VF1: recap text templates derived from the recap, so its names fill in on this phone. No change_seq triggers
            // (a change to them alone needs no new snapshot), but the snapshot is a copy of the whole database file, so a
            // restored recap keeps its rows and goes on filling in.
            "voice_fill",
            // PRF3: pet names a profile job heard (cascade with their conversation, re-learned) and the names the owner said
            // are not pets. No change_seq triggers; the snapshot is a copy of the whole database file, so both come back.
            "pet_mention","pet_dismissed",
            // SCAN1: which days and weeks changed since the rollup scan last looked; rebuilt by a full scan.
            "rollup_touch"]
        try database.queue.read { db in
            let tables = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'transcript_fts%'"))
            XCTAssertEqual(tables, RecapDatabase.accountSnapshotTables.union(RecapDatabase.speakerSnapshotTables).union(RecapDatabase.peopleTopicsTables).union(RecapTemplates.tables).union(ProfileStore.tables).union(PersonPhotos.tables).union(FootnotePeople.tables).union(bookkeeping))
            for table in RecapDatabase.accountSnapshotTables.union(RecapDatabase.speakerSnapshotTables).union(RecapDatabase.peopleTopicsTables).union(RecapTemplates.tables).union(ProfileStore.tables).union(PersonPhotos.tables).union(FootnotePeople.tables) {
                let triggers = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name=? AND name LIKE '%_seq_%'", arguments: [table]))
                XCTAssertEqual(triggers, Set(["i","u","d"].map { table + "_seq_" + $0 }), table)
            }
        }
    }
}

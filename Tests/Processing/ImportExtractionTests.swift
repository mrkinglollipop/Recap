import XCTest
import GRDB
@testable import Recap

/// IM3: the `imports-lanes` migration, and the processing half of the import lane (flows 2 to 5 for an
/// import conversation). Real `RecapDatabase`, `ConversationBuilder`, `ProcessingQueue`,
/// `ExtractionInputBuilder` and `ExtractionValidator`; only the provider response is faked (by
/// `QueueFixture.respond`, which never reaches the network).
final class ImportExtractionTests: XCTestCase {
    private let start: Int64 = 1_794_405_720_000 // 2026-11-11 14:02 UTC
    private var utc: TimeZone { TimeZone(secondsFromGMT: 0)! }

    // MARK: - Helpers

    /// A `ready` import with one segment and its chunks, written the way registration and the draft
    /// would leave them. `sealed` marks the segment's progress row.
    @discardableResult
    private func addImport(_ f: QueueFixture, id: Int64, kind: String = "audio", recordedAt: Int64, duration: Int64,
                           timing: String? = nil, timeKnown: Bool = true, segment: Int64,
                           lines: [(String, Int64, Int64)], sealed: Bool = true) throws -> Int64 {
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,timing,duration_ms,state,created_at)
                VALUES(?,?,?,?,?,'owner',?,?,?,'ready',0)
                """, arguments: [id, "imp-\(id)", kind, kind == "text" ? "paste" : "picker", recordedAt, timeKnown ? 1 : 0, timing, duration])
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,kind,import_id) VALUES(?,?,?,?,?,?)",
                           arguments: [segment, Double(recordedAt) / 1000, Double(recordedAt + duration) / 1000,
                                       String(format: "10000000-0000-0000-0000-%012ld", Int(segment)), kind, id])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(?,?)", arguments: [segment, sealed ? 1 : 0])
            for (text, from, to) in lines {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                               arguments: [segment, Double(from) / 1000, Double(to) / 1000, text])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)",
                               arguments: [segment, from, to])
            }
        }
        return id
    }
    private func laneConversation(_ f: QueueFixture, _ importID: Int64) throws -> Int64 {
        try XCTUnwrap(try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE import_id=?", arguments: [importID]) })
    }
    /// A provider result with the three flags set as given.
    private func flagged(title: String, ambient: Bool, continues: Bool, two: Bool) -> String {
        let object: [String: Any] = ["title": title, "gist": "Gist", "ambient": ambient, "continues_previous": continues, "looks_like_two": two,
                                     "people": [], "threads": [],
                                     "items": [["evidence": "quoted", "kind": "fact", "text": "\(title) fact", "direction": "none", "person_ref": "",
                                                "due_date": "", "thread_ref": "", "chunks": ["c1"], "confidence": "high", "same_as": ""]]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func line(_ segment: Int64, _ offset: Int64, _ text: String, length: Int64 = 2_345) -> ProcessingStore.TranscriptLine {
        .init(segmentID: segment, segmentUID: "segment-\(segment)", startTime: start + offset, endTime: start + offset + length, text: text)
    }
    /// An import context. A place and a PREVIOUS are passed on purpose: an import must show neither.
    private func importContext(_ source: ExtractionInputBuilder.ImportSource, lines: [ProcessingStore.TranscriptLine]) -> ExtractionInputBuilder.Context {
        .init(startTime: start, endTime: start + 1_740_000, timeZone: utc, placeName: "Home",
              previous: .init(startTime: start - 2_520_000, endTime: start - 840_000, title: "Deck footing plan", gist: "Checked footings."),
              people: [.init(id: 1, name: "Me", aliases: [], lastSeen: start)],
              threads: [.init(id: 4, title: "Deck rebuild", lastSeen: start)],
              keep: [], dropped: [], lines: lines, source: source)
    }
    private var identity: ExtractionInputBuilder.Identity { .init(target: "7", inputRevision: 9, provider: "xai", model: "grok-4.7", effort: "low") }
    private func rows(_ db: Database, _ table: String) throws -> [[String: DatabaseValue]] {
        try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY rowid").map { row in
            Dictionary(uniqueKeysWithValues: zip(row.columnNames, row.databaseValues))
        }
    }
    private func temporaryPath() -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("im3-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("recap.sqlite").path
    }

    // MARK: - Migration

    /// Catches a lossy `job` or `conversation` rebuild (R137), a changed index, or a dangling reference: a
    /// database stopped at `capture-pause` and filled with every job reason and state, bodies, inputs,
    /// attempts, runs, conversations (one merged), items, people and thread links and Ask inputs reads back
    /// identical after `imports-lanes` (new columns NULL; opened in full, so F2's `ask-provenance` job column `inputs_unknown` (0) and `item_input` and P9's `batch-members` are expected too), the `job` and `conversation` indexes and columns
    /// are kept (plus `conversation_import` and `import_id`), `conversation` has AUTOINCREMENT,
    /// `foreign_key_check` is empty, and a second open is a no-op.
    func testJobRebuildKeepsEveryRowIndexAndReference() throws {
        let path = temporaryPath()
        let reasons = ["new", "late_audio", "transcript_replaced", "fallback_redo", "stale", "improve", "combined"]
        let states = ["held", "queued", "sending", "batched", "received", "done", "failed", "superseded"]
        var tables: [String] = [], before: [String: [[String: DatabaseValue]]] = [:]
        var indexes: [Row] = [], columns: [Row] = [], conversationIndexes: [Row] = [], conversationColumns: [Row] = []
        do {
            let old = try RecapDatabase(path: path, stopAfter: "capture-pause")
            try old.queue.write { db in
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid").last, "capture-pause")
                XCTAssertFalse(try db.columns(in: "conversation").contains { $0.name == "import_id" })
                try db.execute(sql: """
                    INSERT INTO batch_submission(id,name,state,created_at) VALUES(1,'recap-fixture','open',5);
                    INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev,ambient) VALUES(1,1000,2000,'2026-11-11','closed',2,1),(2,3000,4000,'2026-11-11','open',0,0);
                    INSERT INTO thread(id,title) VALUES(3,'Deck');
                    INSERT INTO person(id,name) VALUES(2,'Dan');
                    """)
                for (index, state) in states.enumerated() {
                    try db.execute(sql: """
                        INSERT INTO job(id,job_key,generation,desired,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                          prompt_version,schema_version,attempts,next_attempt_at,submission_id,output_cap,request_body,source_map,response_body,error,
                          purge_files,created_at,updated_at)
                        VALUES(?,?,?,?,'extract','1',1,1,?,?,?,?,'xai','grok-4.7','low',1,1,?,?,?,?,?,?,?,?,?,?,?)
                        """, arguments: [index + 1, "key-\(index)", "gen-\(index)", index % 2, index, reasons[index % reasons.count], index % 3 == 0 ? "batch" : "live",
                                         state, index, index * 10, state == "batched" ? 1 : nil, 8000 + index, Data("body-\(index)".utf8),
                                         "{\"c1\":[1,1000,2000,\"q\"]}", index % 2 == 0 ? Data("response-\(index)".utf8) : nil,
                                         index == 6 ? "http_500" : nil, index % 2, 100 + index, 200 + index])
                }
                try db.execute(sql: """
                    INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                    VALUES(9,'day-key','day-gen','day','2026-11-11',1,'stale','live','xai','grok-4.7','low',1,1,0,0);
                    INSERT INTO job_input(job_id,start_time,end_time) VALUES(1,1000,2000),(2,3000,4000);
                    INSERT INTO job_input(job_id,person_id) VALUES(1,2);
                    INSERT INTO job_input(job_id,thread_id) VALUES(9,3);
                    INSERT INTO job_attempt(id,job_id,started_at,ended_at,outcome,input_tokens,output_tokens,cost_microusd,cost_source) VALUES(1,1,10,20,'ok',100,50,7,'provider'),(2,3,30,NULL,NULL,NULL,NULL,NULL,'unknown');
                    INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,6,'extract','1',5,'xai','grok-4.7',1,1,'cloud',40);
                    INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(2,'journal_replay','journal',0,'journal','journal',1,1,'journal',41);
                    INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Deck?',1,1);
                    INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at) VALUES(1,'ex-1',1,'everything','What about the deck?',1);
                    INSERT INTO ask_exchange_input(exchange_id,start_time,end_time) VALUES(1,1000,2000);
                    INSERT INTO ask_exchange_input(exchange_id,person_id) VALUES(1,2);
                    INSERT INTO made_item(id,uid,kind,title,spec,spec_version,exchange_id,created_at) VALUES(1,'made-1','document','Deck','{}',1,1,1);
                    INSERT INTO made_item_input(made_item_id,start_time,end_time) VALUES(1,1000,2000);
                    INSERT INTO made_item_input(made_item_id,topic_id) VALUES(1,3);
                    INSERT INTO conversation(id,start_time,end_time,day,state,merged_into,transcript_rev,ambient,place_id,hint_dismissed_at,run_id)
                      VALUES(3,1500,1800,'2026-11-11','merged',1,4,0,NULL,77,NULL);
                    UPDATE conversation SET run_id=1, hint_dismissed_at=55 WHERE id=1;
                    INSERT INTO item(id,uid,conversation_id,run_id,kind,text,confidence) VALUES(1,'item-1',1,1,'fact','deck','high');
                    INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,2,1);
                    INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(1,3,1);
                    """)
                tables = try String.fetchAll(db, sql: """
                    SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'transcript_fts%' AND name!='grdb_migrations' ORDER BY name
                    """)
                for table in tables { before[table] = try rows(db, table) }
                indexes = try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='index' AND tbl_name='job' ORDER BY name")
                columns = try Row.fetchAll(db, sql: "PRAGMA table_info(job)")
                conversationIndexes = try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='index' AND tbl_name='conversation' ORDER BY name")
                conversationColumns = try Row.fetchAll(db, sql: "PRAGMA table_info(conversation)")
                XCTAssertEqual(conversationIndexes.map { $0["name"] as String }, ["conversation_day", "conversation_span"])
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('trigger','view') AND sql LIKE '%conversation%'"), [],
                               "no trigger or view names conversation")
                XCTAssertEqual(indexes.map { $0["name"] as String }, ["job_pending", "job_target", "sqlite_autoindex_job_1"])
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('trigger','view') AND sql LIKE '%job%'"), [],
                               "no trigger or view names job")
            }
            try old.queue.close()
        }
        // P9's `batch-members` lands after `imports-lanes`: `batch_submission.missed_at` and `.creates` (NULL on old rows) and
        // the new `batch_member`, `batch_duplicate` and `batch_duplicate_line` tables.
        let added: [String: [String]] = ["job_attempt": ["account_id", "paid_provider", "paid_model", "cache_write_tokens", "server_purchase"], "conversation": ["import_id", "bookmark_override", "hidden_reason", "calendar_event_id", "template_name", "template_outline", "owner_signal"], "summary": ["layout"], "rollup_input": ["template_name", "template_outline"], "job_input": ["segment_id"], "ask_exchange_input": ["segment_id"],
                                         "made_item_input": ["segment_id"], "batch_submission": ["missed_at", "creates", "last_create_at", "reconcile_until",
                                                                                                  "reconciled_at", "gone_at", "xai_expires_at", "xai_done_at", "server_context"]]
        let addedZeroes = ["job_attempt": "server_refused", "batch_submission": "server_created"]
        let firstRecapTables = ["server_first_recap_handoff", "server_first_recap_cancellation", "server_first_recap_batch", "routine_server_recap_commit"]
        func compare(_ database: RecapDatabase) throws {
            try database.queue.read { db in
                // K1 and MCP7 add bookkeeping tables; their initial values are explicit, not ignored.
                for table in ["claude_feed_application","claude_feed_cursor"] {
                    XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"),0,table)
                }
                XCTAssertEqual(try db.columns(in: "claude_feed_application").map(\.name),
                               ["account_id", "change_id", "kind", "title", "import_id", "state", "reason", "undone",
                                "acknowledged", "undo_json", "undo_reason", "import_title_supplied"])
                XCTAssertEqual(try db.columns(in:"claude_feed_cursor").map(\.name),["account_id","after_id"])
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM setting"), 0)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation_adjustment"), 0)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1"), 1)
                XCTAssertEqual(try String.fetchAll(db, sql: """
                    SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'transcript_fts%' AND name!='grdb_migrations' ORDER BY name
                    """).filter { !["ask_attachment", "batch_member", "batch_duplicate", "batch_duplicate_line", "item_input", "ask_action", "change_seq", "setting", "claude_feed_application", "claude_feed_cursor",
                                 "speaker_turn", "diarization_progress", "voice_profile", "voice_sample", "voice_rejection", "conversation_adjustment", "improve_run", "improve_member", "entity_block", "topic_membership", "recap_template", "snapshot_a7", "transcription_upgrade_request", "transcription_checkpoint", "topic_summary_attempt", "template_result", "template_result_attempt", "transcription_attempt", "collection", "collection_item", "calendar_event", "pendant_backlog", "profile_fact", "profile_fact_evidence", "profile_owner_rule", "profile_learning_run", "profile_learning_job"].contains($0) }, (tables + ["mic1_sleep_span", "rule_processing_interval", "boundary_place_observation", "boundary_observation", "speaker_hold", "speaker_hold_job_span", "transcript_correction", "cloud_offline_retry", "recap_version", "recap_link", "recap_link_state", "server_processing", "server_forget_outbox", "server_library", "audio_offload", "voice_fill", "rule", "rule_store_state", "color_tag_name", "conversation_color", "collection_color", "person_photo", "footnote_link", "calendar_all_day", "routine_filed", "pet_mention", "pet_dismissed", "rollup_touch"] + firstRecapTables).sorted())
                for table in firstRecapTables {
                    XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), 0, "\(table) starts empty on migration")
                }
                // CTX2 (`rel1-related-links`): link cards and their search bookkeeping start empty.
                for table in ["recap_link", "recap_link_state"] {
                    XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), 0, "\(table) starts empty on migration")
                }
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM boundary_observation"), 0, "Minute labels start empty on migration")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM recap_version"), 0, "RV1 Recap Versions start empty on migration")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM boundary_place_observation"), 0, "Place context starts empty on migration")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM rule_processing_interval"), 0, "Processing intervals start empty on migration")
                XCTAssertEqual(try db.columns(in: "rule_processing_interval").map(\.name), ["id", "rule_id", "start_time", "end_time", "private_level", "transcriber", "priority", "until_conversation_end", "template_uid", "recap_model"])
                // PPH1 (#597) person photos and CALU2 (#623) all-day calendar entries start empty.
                for table in ["person_photo", "calendar_all_day"] {
                    XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), 0, "\(table) starts empty on migration")
                }
                for table in ["collection", "collection_item", "color_tag_name", "conversation_color", "collection_color"] {
                    XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)"), 0, "New collection tables start empty on migration")
                }
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM mic1_sleep_span"), 0, "New mic diagnostics table is empty on migration")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM snapshot_a7"), 0, "Snapshot bookkeeping starts empty")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM ask_action"), 0, "New proposal table is empty on migration")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM improve_run"), 0, "New Improve bookkeeping starts empty")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM improve_member"), 0, "New Improve membership starts empty")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcription_upgrade_request"), 0, "New local transcription queue is empty on migration")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcription_checkpoint"), 0, "New resumable output starts empty on migration")
                XCTAssertEqual(try db.columns(in: "transcription_checkpoint").map(\.name),["segment_id","identity","frames","body","engine"])
                for table in tables {
                    var after = try rows(db, table)
                    if table == "item" {
                        XCTAssertTrue(after.allSatisfy { $0["follow_up_status"] == "open".databaseValue }, "MCP4 status defaults to open")
                        XCTAssertTrue(after.allSatisfy { $0["follow_up_owner"] == .null }, "MCP4 owner defaults to NULL")
                        after = after.map { var row = $0; row["follow_up_status"] = nil; row["follow_up_owner"] = nil; return row }
                    }
                    if table == "job" {  // F2's `ask-provenance`: one column, 0 on old rows
                        XCTAssertTrue(after.allSatisfy { $0["inputs_unknown"] == 0.databaseValue }, "job.inputs_unknown is 0 on old rows")
                        XCTAssertTrue(after.allSatisfy { $0["contract_refresh"] == 0.databaseValue }, "historical jobs are not automatic contract refreshes")
                        after = after.map { var row = $0; row["inputs_unknown"] = nil; row["contract_refresh"] = nil; return row }
                    }
                    if table == "conversation" { // TPL3 makes migrated conversations ineligible for automatic templates.
                        XCTAssertTrue(after.allSatisfy { $0["automatic_template_eligible"] == 0.databaseValue }, "historical conversations are not automatically template eligible")
                        XCTAssertTrue(after.allSatisfy { $0["automatic_template_retry_rev"] == .null }, "historical conversations have no automatic template retry revision")
                        after = after.map { var row = $0; row["automatic_template_eligible"] = nil; row["automatic_template_retry_rev"] = nil; row["recap_speech_ms"] = nil; row["automatic_extractions"] = nil; row["update_hint"] = nil; return row }
                    }
                    if table == "conversation_person" { // PPL4 (#212): old links were made by an extraction
                        XCTAssertTrue(after.allSatisfy { $0["owner_added"] == 0.databaseValue }, "historical person links are not owner-added")
                        after = after.map { var row = $0; row["owner_added"] = nil; return row }
                    }
                    if table == "person" { // PRF1 adds kind ('person' on old rows); CTXI1 adds an empty contact link
                        XCTAssertTrue(after.allSatisfy { $0["kind"] == "person".databaseValue }, "historical people are people, not pets")
                        XCTAssertTrue(after.allSatisfy { $0["contact_id"] == .null && $0["contact_linked_by"] == .null }, "no contact link on old rows")
                        // #1094 (profile type): old people are not assistants.
                        XCTAssertTrue(after.allSatisfy { $0["assistant"] == 0.databaseValue }, "historical people are not assistants")
                        after = after.map { var row = $0; row["kind"] = nil; row["contact_id"] = nil; row["contact_linked_by"] = nil; row["assistant"] = nil; return row }
                    }
                    if table == "rollup_input" {
                        XCTAssertTrue(after.allSatisfy { $0["dirty_recap"] == 0.databaseValue })
                        after = after.map { var row = $0; row["dirty_recap"] = nil; return row }
                    }
                    if table == "thread" { // PT1a `people-topics-edit`: three columns with defaults on old rows
                        XCTAssertTrue(after.allSatisfy { $0["pinned"] == 0.databaseValue && $0["hidden"] == 0.databaseValue && $0["aliases"] == "[]".databaseValue }, "thread pins, hides and aliases default empty")
                        XCTAssertTrue(after.allSatisfy { $0["topic_summary"] == "".databaseValue && $0["summary_dirty"] == 0.databaseValue && $0["summary_revision"] == 0.databaseValue })
                        XCTAssertTrue(after.allSatisfy { $0["summary_attempted_at"] == .null && $0["summary_started_at"] == .null && $0["summary_claim"] == .null })
                        XCTAssertTrue(after.allSatisfy { $0["summary_fingerprint"] == .null && $0["summary_attempt_fingerprint"] == .null && $0["summary_attempts"] == 0.databaseValue })
                        after = after.map { var row = $0; for key in ["pinned", "hidden", "aliases", "topic_summary", "summary_dirty", "summary_revision", "summary_attempted_at", "summary_started_at", "summary_claim", "summary_fingerprint", "summary_attempt_fingerprint", "summary_attempts"] { row[key] = nil }; return row }
                        // TGRP1: old topics start ungrouped and not placed by the owner.
                        XCTAssertTrue(after.allSatisfy { $0["group_name"] == .null && $0["group_owner"] == 0.databaseValue })
                        after = after.map { var row = $0; row["group_name"] = nil; row["group_owner"] = nil; return row }
                    }
                    if table == "made_item" { // ask-agent: assert new defaults, then preserve every original column.
                        XCTAssertTrue(after.allSatisfy { $0["format"] == "".databaseValue }, "made_item.format defaults empty")
                        XCTAssertTrue(after.allSatisfy { $0["filename"] == "".databaseValue }, "made_item.filename defaults empty")
                        XCTAssertTrue(after.allSatisfy { $0["content"] == .null }, "made_item.content defaults NULL")
                        XCTAssertTrue(after.allSatisfy { $0["retained_until"] == .null }, "Existing files are not retained deletions")
                        after = after.map { var row = $0; row["format"] = nil; row["filename"] = nil; row["content"] = nil; row["retained_until"] = nil; return row }
                    }
                    for column in added[table] ?? [] {
                        XCTAssertTrue(after.allSatisfy { $0[column] == .null }, "\(table).\(column) is NULL on old rows")
                        after = after.map { var row = $0; row[column] = nil; return row }
                    }
                    if let column = addedZeroes[table] {
                        XCTAssertTrue(after.allSatisfy { $0[column] == 0.databaseValue }, "\(table).\(column) is zero on old rows")
                        after = after.map { var row = $0; row[column] = nil; return row }
                    }
                    XCTAssertEqual(after, before[table], table)
                }
                XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='index' AND tbl_name='job' ORDER BY name"), indexes)
                let newJobColumns = try Row.fetchAll(db, sql: "PRAGMA table_info(job)")
                XCTAssertEqual(Array(newJobColumns.dropLast(2)), columns)
                XCTAssertEqual(newJobColumns.suffix(3).map { $0["name"] as String }, ["updated_at", "inputs_unknown", "contract_refresh"])
                let newIndexes = try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='index' AND tbl_name='conversation' ORDER BY name")
                // MAP1 (#152) adds `conversation_place` on conversation(place_id), next to imports-lanes' `conversation_import`.
                XCTAssertEqual(newIndexes.filter { !["conversation_import", "conversation_place"].contains($0["name"] as String) }, conversationIndexes)
                XCTAssertEqual(newIndexes.map { $0["name"] as String }, ["conversation_day", "conversation_import", "conversation_place", "conversation_span"])
                XCTAssertEqual(newIndexes.first { ($0["name"] as String) == "conversation_place" }?["sql"] as String?, "CREATE INDEX conversation_place ON conversation(place_id)")
                let newColumns = try Row.fetchAll(db, sql: "PRAGMA table_info(conversation)")
                XCTAssertEqual(Array(newColumns.dropLast(12)), conversationColumns)
                XCTAssertEqual(newColumns.suffix(13).map { $0["name"] as String }, ["run_id", "import_id", "bookmark_override", "hidden_reason", "calendar_event_id", "template_name", "template_outline", "automatic_template_eligible", "automatic_template_retry_rev", "recap_speech_ms", "automatic_extractions", "update_hint", "owner_signal"])
                XCTAssertTrue(try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='conversation'")!.contains("AUTOINCREMENT"))
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name='conversation'"), 3)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_sequence WHERE name='conversation_new'"), 0)
                XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [])
                try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "capture-pause")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM job"), 9)
            }
        }
        let migrated = try RecapDatabase(path: path)
        try compare(migrated)
        try migrated.queue.close()
        let again = try RecapDatabase(path: path)
        try compare(again)
        XCTAssertEqual(try again.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier='imports-lanes'") }, 1)
        try again.queue.close()
    }

    /// Catches a migrated database reissuing the id of a conversation that is already gone (R137): with
    /// live conversations up to 2 and a retained extract job, run or summary naming a deleted conversation
    /// 7, 9 or 8, the next conversation after `imports-lanes` gets that id plus one, and never the target
    /// again after it too is deleted; day and week targets ('2026-11-11', '2026-W46') are not read as ids.
    func testMigrationSeedsConversationIdsAboveEveryRetainedTarget() throws {
        let retained: [(String, String, Int64)] = [
            ("job", "INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,desired,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES('old','old-g','extract','7',0,'new','live','superseded',0,'xai','grok-4.7','low',1,1,0,0)", 7),
            ("run", "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at) VALUES('extract','9',0,'xai','grok-4.7',1,1,'cloud',1,0)", 9),
            ("summary", "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(50,'journal_replay','journal',0,'journal','journal',1,1,'journal',0); INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','8','{}',0,50)", 8),
            ("none", "SELECT 1", 2)]
        for (name, sql, highest) in retained {
            let path = temporaryPath()
            do {
                let old = try RecapDatabase(path: path, stopAfter: "capture-pause")
                try old.queue.write { db in
                    try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day) VALUES(1,0,1,'2026-11-11'),(2,2,3,'2026-11-11')")
                    try db.execute(sql: """
                        INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                          VALUES('day','day-g','day','2026-11-11',0,'stale','live','xai','grok-4.7','low',1,1,0,0),('week','week-g','week','2026-W46',0,'stale','live','xai','grok-4.7','low',1,1,0,0)
                        """)
                    try db.execute(sql: sql)
                }
                try old.queue.close()
            }
            let migrated = try RecapDatabase(path: path)
            try migrated.queue.write { db in
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name='conversation'"), highest, name)
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day) VALUES(10,11,'2026-11-11')")
                let next = db.lastInsertedRowID
                XCTAssertEqual(next, highest + 1, name)
                try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [next])
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day) VALUES(12,13,'2026-11-11')")
                XCTAssertEqual(db.lastInsertedRowID, highest + 2, "\(name): a deleted id is never issued again")
                XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [], name)
            }
            try migrated.queue.close()
        }
    }

    /// Catches a CHECK or index that does not hold: `import` is a reason and an unknown one is refused;
    /// `segment_id` needs a span and an existing segment in all three input tables; a named segment cannot
    /// be deleted; one conversation per import; every new column is found through its own index.
    func testChecksReferencesAndIndexesHold() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(1,'imp-1','audio','picker',0,'owner','ready',0);
                INSERT INTO segment(id,start_time,uid,import_id) VALUES(5,0,'10000000-0000-0000-0000-000000000005',1);
                INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                  VALUES(1,'k1','g1','extract','1',0,'import','live','xai','m','low',2,1,0,0);
                INSERT INTO ask_thread(id,created_at,updated_at) VALUES(1,0,0);
                INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,asked_at) VALUES(1,'e1',1,'everything','q',0);
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at) VALUES(1,'m1','document','t','{}',1,0);
                INSERT INTO person(id,name) VALUES(2,'Dan');
                INSERT INTO conversation(id,start_time,end_time,day,import_id) VALUES(1,0,1000,'1970-01-01',1);
                """)
        }
        func refuses(_ sql: String, _ message: String) {
            XCTAssertThrowsError(try database.queue.write { try $0.execute(sql: sql) }, message)
        }
        refuses("INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES('k2','g2','extract','1',0,'imported','live','xai','m','low',2,1,0,0)", "an unknown reason")
        for (table, owner) in [("job_input", "job_id"), ("ask_exchange_input", "exchange_id"), ("made_item_input", "made_item_id")] {
            XCTAssertNoThrow(try database.queue.write { try $0.execute(sql: "INSERT INTO \(table)(\(owner),start_time,end_time,segment_id) VALUES(1,0,1000,5)") }, table)
            refuses("INSERT INTO \(table)(\(owner),person_id,segment_id) VALUES(1,2,5)", "\(table): a segment with no span")
            refuses("INSERT INTO \(table)(\(owner),start_time,end_time,segment_id) VALUES(1,0,1000,99)", "\(table): no such segment")
            let plan = try database.queue.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM \(table) WHERE segment_id=?", arguments: [5]).map { $0["detail"] as String }.joined(separator: " | ")
            }
            XCTAssertTrue(plan.contains("\(table)_segment"), "\(table): \(plan)")
        }
        refuses("DELETE FROM segment WHERE id=5", "a segment that an input row names")
        refuses("INSERT INTO conversation(start_time,end_time,day,import_id) VALUES(0,1000,'1970-01-01',1)", "a second conversation for one import")
        XCTAssertNoThrow(try database.queue.write { try $0.execute(sql: "INSERT INTO conversation(start_time,end_time,day) VALUES(0,1000,'1970-01-01'),(0,1000,'1970-01-01')") },
                         "pendant rows (NULL import_id) are not limited")
        let plan = try database.queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM conversation WHERE import_id=?", arguments: [1]).map { $0["detail"] as String }.joined(separator: " | ")
        }
        XCTAssertTrue(plan.contains("conversation_import"), plan)
    }

    // MARK: - Extraction input

    /// Catches a SOURCE line, a line render, a place or a PREVIOUS that differs from scope-import's words:
    /// exact input for timed audio, text with given and estimated times, with and without a `Me` label,
    /// and audio whose recording time is unknown.
    func testImportGoldens() throws {
        let plain = [line(1, 10_001, "Let's rebuild the deck."), line(1, 31_000, "I'll send the photos by Friday.")]
        let labelled = [line(1, 10_001, "Dana: Let's rebuild the deck."), line(1, 31_000, "Lee: I'll send the photos by Friday.")]
        let owned = [line(1, 10_001, "Me: Let's rebuild the deck."), line(1, 31_000, "Lee: I'll send the photos by Friday.")]
        let header = "CONVERSATION Wed 2026-11-11 2:02 PM-2:31 PM\n"
        let tail = "PEOPLE: p1 Me\nTHREADS: t4 Deck rebuild\nTRANSCRIPT:\n"
        let cases: [(ExtractionInputBuilder.ImportSource, [ProcessingStore.TranscriptLine], String)] = [
            (.init(kind: .audio, timed: true, timeKnown: true, ownerIsMe: false), plain,
             header + "SOURCE: imported audio, not from the owner's pendant. The transcript has no speaker labels.\n" + tail
             + "[c1 2:02:10 PM] Let's rebuild the deck.\n[c2 2:02:31 PM] I'll send the photos by Friday."),
            (.init(kind: .text, timed: true, timeKnown: true, ownerIsMe: false), labelled,
             header + "SOURCE: imported text transcript, not from the owner's pendant. Speaker labels were written by another app or person. No label is known to be the owner.\n" + tail
             + "[c1 2:02:10 PM] Dana: Let's rebuild the deck.\n[c2 2:02:31 PM] Lee: I'll send the photos by Friday."),
            (.init(kind: .text, timed: false, timeKnown: true, ownerIsMe: false), labelled,
             header + "SOURCE: imported text transcript, not from the owner's pendant. Speaker labels were written by another app or person. No label is known to be the owner. Line times are not known.\n" + tail
             + "[c1] Dana: Let's rebuild the deck.\n[c2] Lee: I'll send the photos by Friday."),
            (.init(kind: .text, timed: true, timeKnown: true, ownerIsMe: true), owned,
             header + "SOURCE: imported text transcript, not from the owner's pendant. Speaker labels were written by another app or person. \"Me\" is the owner.\n" + tail
             + "[c1 2:02:10 PM] Me: Let's rebuild the deck.\n[c2 2:02:31 PM] Lee: I'll send the photos by Friday."),
            (.init(kind: .audio, timed: false, timeKnown: false, ownerIsMe: false), plain,
             header + "SOURCE: imported audio, not from the owner's pendant. The transcript has no speaker labels. Line times are not known. When it was recorded is not known; the date above is when it was added.\n" + tail
             + "[c1] Let's rebuild the deck.\n[c2] I'll send the photos by Friday."),
        ]
        for (source, lines, expected) in cases {
            let part = try XCTUnwrap(ExtractionInputBuilder().build(importContext(source, lines: lines), identity: identity).first)
            XCTAssertEqual(part.input, expected, "\(source)")
            XCTAssertFalse(part.input.contains("PREVIOUS:")); XCTAssertFalse(part.input.contains(" at Home"))
        }
        // The pendant lane is untouched by the new property: same bytes and key with `source` nil.
        var pendant = importContext(.init(kind: .audio, timed: true, timeKnown: true, ownerIsMe: false), lines: plain)
        pendant.source = nil
        let part = try XCTUnwrap(ExtractionInputBuilder().build(pendant, identity: identity).first)
        // ULB1: these pendant lines have no voice labels, so the VOICES line follows the CONVERSATION line.
        XCTAssertTrue(part.input.hasPrefix("CONVERSATION Wed 2026-11-11 2:02 PM-2:31 PM at Home\nVOICES: The transcript has no speaker labels.\nPREVIOUS: 1:20 PM-1:48 PM \"Deck footing plan\""))
        XCTAssertTrue(part.input.hasSuffix("[c1 2:02:10 PM] Let's rebuild the deck.\n[c2 2:02:31 PM] I'll send the photos by Friday."))
    }

    /// Catches an import split mid-turn, a split that ignores the even division, unstable keys, or the
    /// pendant R112 split changing: over the limit, a labelled import is cut at the turn nearest half
    /// (line 72, not the turns at 30 or 110); an unlabelled one at the line boundary nearest half; the
    /// same lines as pendant input still split at their largest gap (line 40).
    func testImportSplitsAtTheTurnNearestAnEvenDivision() throws {
        let words = Array(repeating: "word", count: 1000).joined(separator: " ")
        func speaker(_ index: Int) -> String { index < 30 ? "Ann" : index < 72 ? "Bob" : index < 110 ? "Ann" : "Cid" }
        let labelled = (0..<150).map { index in
            line(1, Int64(index * 3_000 + (index >= 40 ? 90_000 : 0)), "\(speaker(index)): \(words)", length: 2_000)
        }
        let unlabelled = (0..<150).map { index in line(1, Int64(index * 3_000), words, length: 2_000) }
        let builder = ExtractionInputBuilder(estimateTokens: { $0.split(whereSeparator: { $0.isWhitespace }).count })
        let timed = ExtractionInputBuilder.ImportSource(kind: .text, timed: true, timeKnown: true, ownerIsMe: false)

        let parts = try builder.build(importContext(timed, lines: labelled), identity: identity)
        XCTAssertEqual(parts.map { $0.sourceMap.count }, [72, 78], "the turn at 72 is nearest half of 150 equal lines")
        XCTAssertTrue(parts.allSatisfy { $0.estimatedTokens < ExtractionInputBuilder.tokenLimit })
        XCTAssertTrue(parts[1].sourceMap["c1"]?.quote.hasPrefix("Ann:") ?? false, "the second part starts a turn")
        XCTAssertEqual(parts[1].sourceMap["c1"]?.startTime, labelled[72].startTime)
        XCTAssertEqual(Set(parts.map(\.key)).count, 2); XCTAssertEqual(Set(parts.map(\.generation)).count, 1)
        XCTAssertEqual(try builder.build(importContext(timed, lines: labelled), identity: identity).map(\.key), parts.map(\.key), "stable keys")
        XCTAssertEqual(try builder.build(importContext(timed, lines: labelled.reversed()), identity: identity).map { $0.sourceMap.count }, [72, 78])

        let even = try builder.build(importContext(timed, lines: unlabelled), identity: identity)
        XCTAssertEqual(even.map { $0.sourceMap.count }, [75, 75], "no label: every line boundary is a candidate")

        var pendant = importContext(timed, lines: labelled)
        pendant.source = nil; pendant.previous = nil; pendant.placeName = nil
        XCTAssertEqual(try builder.build(pendant, identity: identity).map { $0.sourceMap.count }, [40, 110], "R112 is unchanged for the pendant lane")
    }

    // MARK: - Validator

    /// Catches a generic speaker label becoming a person: "Speaker 1", "speaker 2", "Unknown", "SPK 3" and
    /// "Participant" create nobody and their items stay with an empty person ref; "Dana" is still created,
    /// an existing person still matches, and a new "Me" resolves to the owner's existing person.
    func testGenericLabelsMakeNoPeople() throws {
        let names = ["Speaker 1", "speaker 2", "Unknown", "SPK 3", "Participant", "Dana", "Lee", "Me", "Other speaker", "OTHER SPEAKER 2"]
        let refs = names.indices.map { "np\($0 + 1)" } + ["p8"]
        let object: [String: Any] = [
            "title": "T", "gist": "G", "ambient": false, "continues_previous": false, "looks_like_two": false,
            "people": names.enumerated().map { ["ref": "np\($0.offset + 1)", "name": $0.element] }, "threads": [],
            "items": refs.enumerated().map { ["evidence": "e", "kind": "fact", "text": "fact \($0.offset)", "direction": "none", "person_ref": $0.element,
                                          "due_date": "", "thread_ref": "", "chunks": ["c1"], "confidence": "high", "same_as": ""] }]
        let data = try JSONSerialization.data(withJSONObject: object)
        let me = ExtractionPerson(id: 1, name: "Me", aliases: [], lastSeen: nil), lee = ExtractionPerson(id: 5, name: "Lee", aliases: [], lastSeen: nil)
        let oldLabel = ExtractionPerson(id: 8, name: "Other speaker 2", aliases: [], lastSeen: nil)
        let result = try ExtractionValidator().validate(data, sourceMap: ["c1": .init(segmentID: 1, startTime: start, endTime: start + 1_000, quote: "q")],
                                                        people: [me, oldLabel], threads: [], existingPeople: [me, lee, oldLabel])
        XCTAssertEqual(result.people.map(\.ref), ["np6", "p5", "p1"])
        XCTAssertEqual(result.people.map(\.name), ["Dana", "Lee", "Me"])
        XCTAssertEqual(result.items.map(\.personRef), ["", "", "", "", "", "np6", "p5", "p1", "", "", ""], "every item keeps its place")
        for generic in ["guest", "Caller 12", "attendee #3", "voice b", "unknown speaker", "speaker#4"] {
            XCTAssertTrue(ExtractionValidator.isGenericLabel(generic), generic)
        }
        for real in ["Speakerman", "Guest Lecturer Ann", "Melissa"] {
            XCTAssertFalse(ExtractionValidator.isGenericLabel(real), real)
        }
    }

    // MARK: - Through the queue

    /// Catches stale prompts being sent: a queued version-1 `import` job is replaced by a version-2
    /// generation that keeps the reason, and the old generation is superseded.
    func testPromptVersionReKeysAQueuedImportJob() throws {
        let f = try QueueFixture()
        f.settings = .init(provider: "xai", model: "grok-4.7", effort: "low", promptVersion: 1)
        let importID = try addImport(f, id: 3, kind: "text", recordedAt: t0, duration: 60_000, timing: "given", segment: 30, lines: [("Dana: hello", t0, t0 + 2_000)])
        try f.builder.drain()
        let conversation = try laneConversation(f, importID)
        let old = try XCTUnwrap(f.jobs(conversation).first)
        XCTAssertEqual(old.reason, "import"); XCTAssertEqual(old.promptVersion, 1)
        XCTAssertEqual(try f.queue.replaceGenerations(settings: .init(provider: "xai", model: "grok-4.7", effort: "low")), 1)
        let jobs = try f.jobs(conversation)
        XCTAssertEqual(jobs.count, 2)
        XCTAssertEqual(jobs[0].state, "superseded"); XCTAssertFalse(jobs[0].desired)
        XCTAssertEqual(jobs[1].promptVersion, ExtractionContract.promptVersion); XCTAssertEqual(jobs[1].reason, "import"); XCTAssertEqual(jobs[1].route, "live")
        XCTAssertNotEqual(jobs[1].generation, old.generation)
    }

    /// Catches an import routed to batch or ranked below new work, a bare conversation span in its
    /// inputs, a segment id leaking into pendant rows, or a rollup that loses the segment rows: the
    /// `import` job is live and sorts with `new`; its `job_input` names each segment with its span (a
    /// segment with no chunk too) and no bare span; a pendant job's rows have no segment; a day rollup
    /// over the import's day carries the segment rows through `runInputs`.
    func testImportRoutingInputsAndRollupProvenance() throws {
        let f = try QueueFixture()
        let pendantA = try f.conversation([("pendant early", t0, t0 + 5_000)])
        let recorded = t0 + 3_600_000
        let importID = try addImport(f, id: 4, recordedAt: recorded, duration: 60_000, segment: 40, lines: [("imported words", recorded, recorded + 65_000)])
        try f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,import_id) VALUES(41,?,?,'10000000-0000-0000-0000-000000000041',?)",
                           arguments: [Double(recorded + 70_000) / 1000, Double(recorded + 80_000) / 1000, importID])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(41,1)")
        }
        let pendantB = try f.conversation([("pendant late", t0 + 7_200_000, t0 + 7_205_000)])
        let conversation = try laneConversation(f, importID)
        let job = try XCTUnwrap(f.jobs(conversation).first)
        XCTAssertEqual(job.reason, "import"); XCTAssertEqual(job.route, "live")
        try f.write { try $0.execute(sql: "UPDATE job SET reason='fallback_redo' WHERE target=?", arguments: [String(pendantB)]) }
        XCTAssertEqual(try f.queue.due().map(\.target), [String(conversation), String(pendantA), String(pendantB)],
                       "import ranks with new (newest first) and before fallback_redo")

        let prepared = try f.prepare(job)
        let rows = try f.rows("SELECT start_time,end_time,person_id,thread_id,segment_id FROM job_input WHERE job_id=? AND start_time IS NOT NULL ORDER BY segment_id", [prepared.jobID])
        XCTAssertEqual(rows.map { [$0["segment_id"] as Int64, $0["start_time"] as Int64, $0["end_time"] as Int64] },
                       [[40, recorded, recorded + 65_000], [41, recorded + 70_000, recorded + 80_000]])
        let pendantPrepared = try f.prepare(try XCTUnwrap(f.jobs(pendantA).first))
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_input WHERE job_id=? AND segment_id IS NOT NULL", [pendantPrepared.jobID]), 0)
        XCTAssertEqual(try f.inputs(pendantPrepared.jobID).spans, [[t0, t0 + 5_000]])

        XCTAssertEqual(try f.respond(prepared, extraction(items: [XItem(text: "imported fact")])), .received)
        try f.queue.applyReady()
        // RFR1: requested rollups also wait for extraction. Settle the pendant work so
        // this remains a provenance test rather than an extraction-wait bypass.
        _ = try f.respond(pendantPrepared, extraction(items: []))
        try f.queue.applyReady()
        try f.extract(pendantB, extraction(items: []))
        let day: String = try XCTUnwrap(f.rows("SELECT day FROM conversation WHERE id=?", [conversation]).first?["day"])
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [day]) ?? 0
            // Explicit refresh after the extraction wave; this test checks provenance.
            try ExtractionJobs.queue(db, kind: "day", target: day, rev: rev, reason: "improve", settings: f.settings.forKind("day"), now: f.now)
        }
        let rollup = try XCTUnwrap(f.rows("SELECT id FROM job WHERE kind='day' AND target=?", [day]).first?["id"] as Int64?)
        XCTAssertNotNil(try f.queue.prepare(jobID: rollup, gate: { true }))
        let copied = try f.rows("SELECT segment_id,start_time,end_time FROM job_input WHERE job_id=? AND segment_id IS NOT NULL ORDER BY segment_id", [rollup])
        XCTAssertEqual(copied.map { $0["segment_id"] as Int64 }, [40, 41], "the import's segment rows reach the rollup through runInputs")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_input WHERE job_id=? AND segment_id IS NULL AND start_time=? AND end_time=?",
                                   [rollup, recorded, recorded + 60_000]), 1, "the note's bare span stays (time-only, R127)")
    }

    /// Catches `ambient` hiding an import or the suggestion flags reaching one (C8): the same flagged result
    /// stores `ambient` on both, keeps only title and gist in an import's summary, and the rollup includes the
    /// import while it still excludes the ambient pendant conversation.
    func testAmbientAndSuggestionFlagsAreIgnoredForImports() throws {
        let f = try QueueFixture()
        let pendant = try f.conversation([("pendant tv noise", t0, t0 + 5_000)])
        let recorded = t0 + 3_600_000
        let importID = try addImport(f, id: 5, recordedAt: recorded, duration: 60_000, segment: 50, lines: [("a lecture", recorded, recorded + 5_000)])
        try f.builder.drain()
        let conversation = try laneConversation(f, importID)
        try f.extract(conversation, flagged(title: "Lecture", ambient: true, continues: true, two: true))
        try f.extract(pendant, flagged(title: "Television", ambient: true, continues: true, two: true))
        func body(_ id: Int64) throws -> [String: Any] {
            let text: String = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]).first?["body"])
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        XCTAssertEqual(try body(conversation).keys.sorted(), ["gist", "title"])
        XCTAssertEqual(try body(pendant).keys.sorted(), ["continues_previous", "gist", "looks_like_two", "title"])
        XCTAssertEqual(try f.count("SELECT ambient FROM conversation WHERE id=?", [conversation]), 1, "ambient is still stored")
        XCTAssertEqual(try f.count("SELECT ambient FROM conversation WHERE id=?", [pendant]), 1)
        let day: String = try XCTUnwrap(f.rows("SELECT day FROM conversation WHERE id=?", [conversation]).first?["day"])
        let material = try XCTUnwrap(try f.database.queue.read { try RollupInputBuilder.collect($0, key: day, timeZone: f.store.timeZone) })
        XCTAssertEqual(material.conversations.map(\.id), [conversation])
        XCTAssertEqual(Set(material.items.map(\.conversationID)), [conversation])
        XCTAssertEqual(try RollupStore(store: f.store).conversations(scope: day).map(\.id), [conversation])
        XCTAssertEqual(try f.store.conversations().first { $0.id == conversation }?.importID, importID)
    }

    /// Catches a place or a PREVIOUS reaching an import, or an import becoming a pendant conversation's
    /// PREVIOUS, and an import's marker leaking into a pendant reader: `place_id` stays NULL; the import's
    /// input has no place and no PREVIOUS although a summarized pendant conversation precedes it; the next
    /// pendant conversation's PREVIOUS is the earlier pendant one; the marker is in the import's request,
    /// in no pendant request, PREVIOUS or `job_input`, in no pendant search card, and is found as an import hit.
    func testPlacePreviousAndMarkerStayInTheirLane() throws {
        let f = try QueueFixture()
        let marker = "orchidimportmarker"
        try f.write { try $0.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(1,'Home',0,0,0)") }
        let first = try f.conversation([("pendant morning plans", t0, t0 + 5_000)])
        try f.write { try $0.execute(sql: "UPDATE conversation SET place_id=1 WHERE id=?", arguments: [first]) }
        try f.extract(first, extraction(title: "Morning plans", items: [XItem(text: "plans")]))
        let recorded = t0 + 600_000
        // The import overlaps the second pendant conversation's minutes.
        let importID = try addImport(f, id: 6, recordedAt: recorded, duration: 600_000, segment: 60, lines: [("\(marker) imported words", recorded + 1_000, recorded + 4_000)])
        // QueueFixture.conversation finds its row by time, which the import's span also covers: pick the pendant row by lane.
        try f.chunk("pendant overlapping talk", recorded + 2_000, recorded + 6_000)
        try f.builder.drain()
        let second = Int64(try f.count("SELECT id FROM conversation WHERE import_id IS NULL AND start_time=?", [recorded + 2_000]))
        let conversation = try laneConversation(f, importID)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE id=? AND place_id IS NULL", [conversation]), 1)

        let importPrepared = try f.prepare(try XCTUnwrap(f.jobs(conversation).first))
        let importInput = input(of: importPrepared.body)
        XCTAssertTrue(importInput.contains(marker))
        XCTAssertFalse(importInput.contains("PREVIOUS:")); XCTAssertFalse(importInput.contains(" at Home"))
        XCTAssertTrue(importInput.contains("SOURCE: imported audio"))
        XCTAssertEqual(try f.respond(importPrepared, extraction(title: "\(marker) title", items: [XItem(text: "imported")])), .received)
        try f.queue.applyReady()

        let pendantPrepared = try f.prepare(try XCTUnwrap(f.jobs(second).first))
        let pendantInput = input(of: pendantPrepared.body)
        XCTAssertFalse(String(decoding: pendantPrepared.body, as: UTF8.self).contains(marker))
        XCTAssertTrue(pendantInput.contains("PREVIOUS: 2:02 PM-2:02 PM \"Morning plans\""), pendantInput)
        XCTAssertTrue(pendantInput.contains("pendant overlapping talk"))
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_input WHERE job_id=? AND segment_id IS NOT NULL", [pendantPrepared.jobID]), 0)
        XCTAssertFalse(try f.inputs(pendantPrepared.jobID).spans.contains([recorded, recorded + 600_000]))

        let groups = try KeywordSearch(database: f.database).ownerSearch(marker).groups
        XCTAssertEqual(groups.map(\.kind), [.importFile])
        XCTAssertEqual(groups.first?.importUID, "imp-6"); XCTAssertNil(groups.first?.conversationID)
        let pendantCards = try KeywordSearch(database: f.database).ownerSearch("pendant").groups.filter { $0.kind == .conversation }
        XCTAssertEqual(pendantCards.count, 2)
        XCTAssertFalse(pendantCards.contains { $0.firstLineText.contains(marker) || ($0.summaryTitle ?? "").contains(marker) })
    }
}

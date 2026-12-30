import XCTest
import GRDB
@testable import Recap

/// C2 regression suite: `MirrorDocument.build` shares output-only recap content reads (`ProcessingStore.recapContent`)
/// with the recap screen (`ProcessingStore.recapDetail`) instead of loading the entire UI detail snapshot.
/// Verifies exact snapshot/byte parity, partial invalidation, and absence of redundant/UI-only SQL.
final class MirrorContentReadTests: XCTestCase {
    private struct SeededLibrary {
        let local: QueueFixture
        /// Standard processed recap with fallback sections, layout key details, multi-source items, follow-ups,
        /// dropped/duplicate items, and UI-only rows (`transcript_correction`, `job`, `run`, `recap_version`, `voice_fill`, `made_item`).
        let standardID: Int64
        /// Processed recap with Claude-overridden `summary_sections`, empty string title `""`, whitespace-only gist, and `owner_signal`.
        let overrideID: Int64
        /// Unprocessed recap (`run_id` NULL, no summary, not from Claude).
        let unprocessedID: Int64
        /// Recap processed solely by a non-empty `gist` (`run_id` NULL, no `title` in summary).
        let gistOnlyID: Int64
        /// Import-lane recap processed via acknowledged `claude_feed_application`.
        let claudeImportID: Int64
        let claudeOutsideImportID: Int64
        /// Conversation with summary title but no transcript lines (`processed` set, no document).
        let noTranscriptID: Int64
        /// Excluded private conversation (`noCloudAIOrClaude`).
        let privateID: Int64
        /// Excluded unacknowledged Claude feed import (`acknowledged=0`).
        let unacknowledgedImportID: Int64
    }

    private func jsonObject(_ data: Data?) throws -> [String: Any] {
        let raw = try XCTUnwrap(data)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
    }

    private func seedRichLibrary() throws -> SeededLibrary {
        let local = try QueueFixture()
        let s0 = t0
        let standardID = try local.conversation([
            ("Dana Whitfield: Let's finalize the deck boards before Friday.", s0, s0 + 2_000),
            ("Nora: I will order the cedar rails and confirm with Kai DeMarco.", s0 + 3_000, s0 + 5_000)
        ])
        let s1 = t0 + 10 * 600_000
        let overrideID = try local.conversation([("Ivy: Quick check-in on garden lights.", s1, s1 + 1_500)])
        let s2 = t0 + 20 * 600_000
        let unprocessedID = try local.conversation([("Nora: Testing the microphone.", s2, s2 + 1_000)])
        let s3 = t0 + 30 * 600_000
        let gistOnlyID = try local.conversation([("Kai DeMarco: Drop off the ladder tomorrow.", s3, s3 + 1_000)])
        let s6 = t0 + 60 * 600_000
        let privateID = try local.conversation([("Dana Whitfield: Private medical note.", s6, s6 + 1_000)])

        var claudeImportID: Int64 = 0
        var claudeOutsideImportID: Int64 = 0
        var noTranscriptID: Int64 = 0
        var unacknowledgedImportID: Int64 = 0

        try local.write { db in
            try seedStandardRecap(db, id: standardID, start: s0)
            let extras = try seedVariantRecaps(
                db, overrideID: overrideID, gistOnlyID: gistOnlyID, privateID: privateID, privateStart: s6
            )
            claudeImportID = extras.claudeImportID
            claudeOutsideImportID = extras.claudeOutsideImportID
            noTranscriptID = extras.noTranscriptID
            unacknowledgedImportID = extras.unacknowledgedImportID
        }

        return SeededLibrary(
            local: local, standardID: standardID, overrideID: overrideID, unprocessedID: unprocessedID,
            gistOnlyID: gistOnlyID, claudeImportID: claudeImportID, claudeOutsideImportID: claudeOutsideImportID,
            noTranscriptID: noTranscriptID, privateID: privateID, unacknowledgedImportID: unacknowledgedImportID
        )
    }

    private func seedStandardRecap(_ db: Database, id standardID: Int64, start s0: Int64) throws {
        let seg1 = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment ORDER BY id LIMIT 1"))
        try db.execute(sql: """
            INSERT INTO segment(id,start_time,uid) VALUES(9902,?,'00000000-0000-0000-0000-000000009902');
            INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
              VALUES(9001,'extract',?,0,'xai','fixture',1,1,'cloud',500);
            INSERT INTO person(id,name,aliases) VALUES(9101,'Dana Whitfield','["Dana"]'),(9102,'Kai DeMarco','[]');
            INSERT INTO thread(id,title,group_name) VALUES(9201,'Deck','Home'),(9202,'Key Points',NULL);
            UPDATE conversation SET run_id=9001, update_hint='{"added_speech_ms":120000,"regrouped":true}' WHERE id=?;
            """, arguments: [Double(s0) / 1000, String(standardID), standardID])

        let layout = RecapLayout(
            groups: [RecapLayout.Group(heading: "Deck", items: ["u-fact-1", "u-dec-1"])],
            auto: true,
            notes: [
                "u-fact-1": RecapLayout.Note(label: "Deck", subpoints: [], key: true),
                "u-dec-1": RecapLayout.Note(label: "Decision", subpoints: [], key: true),
                "u-prom-1": RecapLayout.Note(label: "Should not be key", subpoints: [], key: true)
            ]
        )
        try db.execute(sql: """
            INSERT INTO summary(scope,scope_key,body,layout,input_rev,run_id)
              VALUES('conversation',?,'{"title":"Deck Build","gist":"Finalized cedar rails and Friday order."}',?,0,9001);
            INSERT INTO item(id,uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,owner_state,dup_of,follow_up_status,follow_up_owner)
              VALUES
              (9301,'u-fact-1',?,9001,'fact','Cedar rails selected','finalize the deck boards','none',9101,9201,'','high','none',NULL,'open',NULL),
              (9302,'u-dec-1',?,9001,'decision','Finish deck before Friday','before Friday','none',9101,9201,'','high','confirmed',NULL,'open',NULL),
              (9303,'u-fact-2',?,9001,'fact','Confirm lumber delivery','cedar rails','none',NULL,NULL,'','medium','none',NULL,'open',NULL),
              (9304,'u-dec-2',?,9001,'decision','Use stainless fasteners','confirm with Kai','none',NULL,9202,'','high','none',NULL,'open',NULL),
              (9305,'u-prom-1',?,9001,'promise','Order cedar rails','I will order the cedar rails','i_owe',9101,9201,'2026-12-30','high','none',NULL,'open',NULL),
              (9306,'u-prom-2',?,9001,'promise','Send hardware invoice','confirm with Kai','owed_to_me',9101,9201,'','high','none',NULL,'done',NULL),
              (9307,'u-prom-3',?,9001,'promise','Bring extra clamps','confirm with Kai','none',9102,9201,'','medium','none',NULL,'open','Kai DeMarco'),
              (9308,'u-drop',?,9001,'fact','Dropped note','ignored','none',NULL,NULL,'','low','dropped',NULL,'open',NULL),
              (9309,'u-dup',?,9001,'fact','Duplicate note','ignored','none',NULL,NULL,'','low','none',9301,'open',NULL);
            -- Out-of-order sources on u-fact-1 and u-prom-1 to verify ORDER BY and min(start_time).
            INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
              VALUES
              (9301,9902,?,?,'later quote'),
              (9301,?,?,?,'earlier quote'),
              (9302,?,?,?,'decision quote'),
              (9305,9902,?,?,'second promise quote'),
              (9305,?,?,?,'first promise quote'),
              (9306,?,?,?,'invoice quote');
            INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,9101,9001);
            INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,9201,9001);
            """, arguments: [
                String(standardID), layout.encoded(),
                standardID, standardID, standardID, standardID, standardID, standardID, standardID, standardID, standardID,
                s0 + 4_000, s0 + 5_000,
                seg1, s0 + 1_000, s0 + 2_000,
                seg1, s0 + 2_000, s0 + 3_000,
                s0 + 3_500, s0 + 4_500,
                seg1, s0 + 2_500, s0 + 3_000,
                seg1, s0 + 3_000, s0 + 4_000,
                standardID, standardID
            ])

        // UI-only rows for standardID: never read or serialized by MirrorDocument.
        let chunkID = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM transcript_chunk ORDER BY id LIMIT 1"))
        try db.execute(sql: """
            INSERT INTO transcript_correction(conversation_id,chunk_id,original_text,corrected_text,original_owner_edited,old_words,new_words,range_start,range_length,scope,created_at)
              VALUES(?,?,'orig','corr',0,'orig','corr',0,4,'line',100);
            INSERT INTO recap_version(conversation_id,created_at,source,body,layout)
              VALUES(?,600,'Restore','{"title":"Old"}',NULL);
            INSERT INTO voice_fill(conversation_id,item_id,template,rendered,open,created_at)
              VALUES(?,NULL,'{voice:1:1:2} checked in','someone checked in',1,100);
            INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at)
              VALUES(9401,'ui-chart-1','chart','Deck Chart','{}',1,100);
            INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote)
              VALUES(9401,'c1',?,?,?,'chart source');
            """, arguments: [standardID, chunkID, standardID, standardID, seg1, s0, s0 + 2_000])
    }

    private struct ExtraIDs {
        let claudeImportID: Int64
        let claudeOutsideImportID: Int64
        let noTranscriptID: Int64
        let unacknowledgedImportID: Int64
    }

    private func seedVariantRecaps(_ db: Database, overrideID: Int64, gistOnlyID: Int64,
                                   privateID _: Int64, privateStart s6: Int64) throws -> ExtraIDs {
        // Recap B: Claude-overridden summary_sections, empty string title "", whitespace-only gist, owner_signal.
        let overrideBody = #"{"title":"","gist":"   \n ","summary_sections":[{"heading":"Garden","body":"Check path lights"}]}"#
        try db.execute(sql: """
            UPDATE conversation SET owner_signal='matters' WHERE id=?;
            INSERT INTO summary(scope,scope_key,body,input_rev,run_id)
              VALUES('conversation',?,?,0,9001);
            """, arguments: [overrideID, String(overrideID), overrideBody])

        // Recap D: gist-only processed (run_id NULL, no title).
        try db.execute(sql: """
            INSERT INTO summary(scope,scope_key,body,input_rev,run_id)
              VALUES('conversation',?,'{"gist":"Ladder drop-off tomorrow."}',0,9001);
            """, arguments: [String(gistOnlyID)])

        // Recap E: acknowledged Claude import lane.
        let s4 = t0 + 40 * 600_000
        try db.execute(sql: """
            INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,time_known,timing,state,created_at)
              VALUES('imp-ack','text','paste',?,'owner',1,'given','ready',100);
            """, arguments: [s4])
        let claudeOutsideImportID = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO segment(start_time,end_time,uid,kind,import_id)
              VALUES(?,?,'00000000-0000-0000-0000-000000009904','text',?);
            """, arguments: [Double(s4) / 1000, Double(s4 + 1_000) / 1000, claudeOutsideImportID])
        let ackSeg = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine)
              VALUES(?,?,?,'Nora: Notes imported from Claude.','text-import');
            INSERT INTO conversation(start_time,end_time,day,state,import_id)
              VALUES(?,?,'2026-11-11','closed',?);
            """, arguments: [ackSeg, Double(s4) / 1000, Double(s4 + 1_000) / 1000, s4, s4 + 1_000, claudeOutsideImportID])
        let claudeImportID = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO claude_feed_application(account_id,change_id,kind,title,import_id,state,undone,acknowledged)
              VALUES('acct',1,'import','Imported Note',?,'applied',0,1);
            INSERT INTO item(id,uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,owner_state)
              VALUES(9310,'u-imp-1',?,9001,'fact','Imported detail','Notes imported','none',NULL,NULL,'','high','none');
            INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
              VALUES(9310,?,?,?,'Notes imported');
            """, arguments: [claudeOutsideImportID, claudeImportID, ackSeg, s4, s4 + 1_000])

        // Recap F: processed by title, but no transcript lines.
        let s5 = t0 + 50 * 600_000
        try db.execute(sql: """
            INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-11','closed');
            """, arguments: [s5, s5 + 1_000])
        let noTranscriptID = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO summary(scope,scope_key,body,input_rev,run_id)
              VALUES('conversation',?,'{"title":"Silent Note","gist":""}',0,9001);
            """, arguments: [String(noTranscriptID)])

        // Recap G: private interval (noCloudAIOrClaude).
        try db.execute(sql: """
            INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
              VALUES('priv-rule',?,?,'noCloudAIOrClaude',1);
            """, arguments: [s6 - 1_000, s6 + 5_000])

        // Recap H: unacknowledged Claude feed import (acknowledged=0 -> excluded).
        let s7 = t0 + 70 * 600_000
        try db.execute(sql: """
            INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,time_known,timing,state,created_at)
              VALUES('imp-unack','text','paste',?,'owner',1,'given','ready',100);
            """, arguments: [s7])
        let unackOutside = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO segment(start_time,end_time,uid,kind,import_id)
              VALUES(?,?,'00000000-0000-0000-0000-000000009907','text',?);
            """, arguments: [Double(s7) / 1000, Double(s7 + 1_000) / 1000, unackOutside])
        let unackSeg = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine)
              VALUES(?,?,?,'Nora: Pending receipt.','text-import');
            INSERT INTO conversation(start_time,end_time,day,state,import_id)
              VALUES(?,?,'2026-11-11','closed',?);
            """, arguments: [unackSeg, Double(s7) / 1000, Double(s7 + 1_000) / 1000, s7, s7 + 1_000, unackOutside])
        let unacknowledgedImportID = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO claude_feed_application(account_id,change_id,kind,title,import_id,state,undone,acknowledged)
              VALUES('acct',2,'import','Pending Note',?,'applied',0,0);
            """, arguments: [unackOutside])

        return ExtraIDs(
            claudeImportID: claudeImportID, claudeOutsideImportID: claudeOutsideImportID,
            noTranscriptID: noTranscriptID, unacknowledgedImportID: unacknowledgedImportID
        )
    }

    private struct LegacyRecapFields {
        let title: String?
        let gist: String?
        let summarySections: ClaudeJSON?
        let layout: RecapLayout?
        let items: [ProcessingStore.Item]
    }

    /// Independent pre-C2 oracle: resolves the conversation and loads summary/layout/items directly via
    /// the pre-change queries (`SELECT body/layout FROM summary` and `SELECT uid FROM item` + `readItem`),
    /// without calling `recapContent` or `recapDetail`, so parity cannot be circular.
    private func legacyRecapFields(_ db: Database, store: ProcessingStore, conversationID: Int64,
                                   importID: Int64?) throws -> LegacyRecapFields {
        let resolved: Int64?
        if let importID {
            resolved = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE import_id=? AND state!='merged' ORDER BY id LIMIT 1", arguments: [importID])
        } else {
            resolved = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE id=? AND import_id IS NULL AND state!='merged'", arguments: [conversationID])
        }
        var gist: String?
        var summarySections: ClaudeJSON?
        var layout: RecapLayout?
        var items: [ProcessingStore.Item] = []
        if let resolvedID = resolved {
            if let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(resolvedID)]),
               let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
               let rawGist = object["gist"] as? String, !rawGist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                gist = rawGist
            }
            if let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(resolvedID)]),
               let decoded = try? JSONDecoder().decode([String: ClaudeJSON].self, from: Data(body.utf8)) {
                summarySections = decoded["summary_sections"]
            }
            let rawLayout = try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(resolvedID)])
            layout = RecapLayout.decode(rawLayout)
            items = try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? AND owner_state!='dropped' AND dup_of IS NULL ORDER BY id", arguments: [resolvedID])
                .compactMap { try store.readItem(db, uid: $0) }
        }
        let summary = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversationID)])
        let title = summary.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["title"] as? String
        return LegacyRecapFields(title: title, gist: gist, summarySections: summarySections, layout: layout, items: items)
    }

    /// Reference document bytes constructed from `legacyRecapFields`, mirroring the pre-C2 `MirrorDocument.build`
    /// contract independently of `recapContent` and `recapDetail`.
    private func legacyDocumentBytes(_ db: Database, store: ProcessingStore, row: Row, legacy: LegacyRecapFields,
                                     carriesAccountSets: Bool, folderCatalog: [[String: Any]],
                                     askFiles: [[String: Any]], intervals: [[String: Any]]) throws -> (processed: Bool, document: Data?) {
        let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let fromClaude = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM claude_feed_application WHERE import_id=?)", arguments: [row["import_id"] as Int64?]) == true
        let processed = (row["run_id"] as Int64?) != nil || legacy.title != nil || legacy.gist != nil || fromClaude
        guard let transcript = try ConversationTranscript.read(db, conversationID: id, store: store), !transcript.lines.isEmpty else {
            return (processed, nil)
        }
        let items = legacy.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }
        var sections: [[String: Any]] = []
        let keyItems = items.filter { $0.kind != "promise" && legacy.layout?.notes?[$0.uid]?.key == true }
        if !keyItems.isEmpty {
            sections.append([
                "heading": RecapSummaryContent.keyDetails,
                "body": keyItems.map(\.text).joined(separator: "\n"),
                "key_details": keyItems.map { item -> [String: Any] in
                    ["id": item.uid, "text": item.text, "kind": item.kind,
                     "person": item.personID.map { String($0) as Any } ?? NSNull(),
                     "person_name": item.personName.map { $0 as Any } ?? NSNull(),
                     "quote": item.evidence,
                     "start_ms": item.sources.map(\.startTime).min().map { max(0, $0 - start) as Any } ?? NSNull()]
                }
            ])
        }
        sections += MirrorDocument.topicSections(items.map { (kind: $0.kind, topic: $0.threadTitle, text: $0.text) })
        let people = try Row.fetchAll(db, sql: """
            SELECT DISTINCT p.id,p.name,p.aliases FROM person p WHERE p.id IN
            (SELECT person_id FROM conversation_person WHERE conversation_id=? UNION SELECT person_id FROM item WHERE conversation_id=? AND owner_state!='dropped' AND dup_of IS NULL) ORDER BY p.id
            """, arguments: [id, id]).map { p -> [String: Any] in
                let aliases = (p["aliases"] as String).data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String] ?? []
                return ["id": String(p["id"] as Int64), "name": p["name"] as String, "aliases": aliases]
            }
        let topics = try Row.fetchAll(db, sql: """
            SELECT DISTINCT t.id,t.title,t.group_name FROM thread t WHERE t.id IN
            (SELECT thread_id FROM conversation_thread WHERE conversation_id=? UNION SELECT thread_id FROM item WHERE conversation_id=? AND owner_state!='dropped' AND dup_of IS NULL) ORDER BY t.id
            """, arguments: [id, id]).map { row -> [String: Any] in
                var topic: [String: Any] = ["id": String(row["id"] as Int64), "name": row["title"] as String]
                if let group = row["group_name"] as String? { topic["group_name"] = group }
                return topic
            }
        let estimated: Bool
        if let importID = transcript.importID {
            estimated = try String.fetchOne(db, sql: "SELECT timing FROM outside_import WHERE id=?", arguments: [importID]) == "estimated"
        } else { estimated = false }
        let transcriptTiming = estimated ? "none" : transcript.source?.timeKnown == false ? "offset" : "clock"
        var semanticOptIn = (row["semantic_opt_in"] as Bool) && transcriptTiming != "none"
        if semanticOptIn {
            let firstLineStart = min(start, transcript.lines.lazy.map(\.startTime).min() ?? start)
            let lastLineEnd = max(end, transcript.lines.lazy.map(\.endTime).max() ?? end)
            if firstLineStart < start || lastLineEnd > end {
                semanticOptIn = try !RuleProcessingIntervals.policy(db, start: firstLineStart, end: lastLineEnd).isKeptPrivate
            }
        }
        let lines = transcript.lines.enumerated().map { index, line -> [String: Any] in
            let local = MirrorDocument.speakerAndText(line)
            let offsets = MirrorDocument.offsets(of: line, from: start)
            return ["idx": index, "start_ms": offsets.start, "end_ms": offsets.end,
                    "speaker": local.speaker.map { $0 as Any } ?? NSNull(), "text": local.text]
        }
        let followUps = items.filter { $0.kind == "promise" }.map { item -> [String: Any] in
            ["id": item.uid, "text": item.text,
             "owner": item.followUpOwner.map { $0 as Any } ?? (item.direction == "i_owe" ? "Me" as Any : (item.direction == "owed_to_me" ? item.personName as Any? ?? NSNull() : NSNull())),
             "person": item.personID.map { String($0) as Any } ?? NSNull(),
             "due": item.dueDate.isEmpty ? NSNull() : item.dueDate as Any,
             "status": item.followUpStatus,
             "quote": item.evidence, "direction": item.direction,
             "start_ms": item.sources.map(\.startTime).min().map { max(0, $0 - start) as Any } ?? NSNull()]
        }
        let legacySections: Any = try legacy.summarySections.map {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))
        } ?? sections
        var fields: [String: Any] = try [
            "started_at": start, "ended_at": end, "transcript_timing": transcriptTiming, "title": legacy.title ?? "Conversation",
            "gist": legacy.gist ?? "", MirrorDocument.semanticOptInKey: semanticOptIn,
            "bookmarked": row["bookmarked"] as Bool,
            "summary_sections": legacySections,
            "follow_ups": followUps, "people": people, "topics": topics, "lines": lines,
            "folders": try MirrorCollections.folders(db, conversationID: id),
            "place": try MirrorPlaces.place(db, conversationID: id) as Any,
            "account_projection": carriesAccountSets,
            "folder_catalog": carriesAccountSets ? folderCatalog : [],
            "ask_files": carriesAccountSets ? askFiles : [], "rules": [],
            "rule_intervals": carriesAccountSets ? intervals : [],
            "health": NSNull()
        ]
        if let mark = row["owner_signal"] as String?, try !RoutineFiling.markIsFromRoutine(db, conversation: id) {
            fields["owner_signal"] = mark
        }
        if let meeting = try MirrorCalendar.meeting(db, conversationID: id) { fields["calendar"] = meeting }
        return (processed, try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]))
    }

    func testMirrorDocumentMatchesRecapDetailByteForByteAcrossVariants() throws {
        let seeded = try seedRichLibrary()
        let store = seeded.local.store
        try seeded.local.database.queue.read { db in
            let snapshot = try MirrorDocument.readAll(db, store: store)
            let folders = try MirrorCollections.catalog(db)
            let askFiles = try MirrorAskFiles.files(db)
            let intervals = try MirrorRules.intervals(db, now: snapshot.projectionGeneration)
            let rows = try Row.fetchAll(db, sql: MirrorDocument.librarySQL)

            var expectedDocuments: [String: Data] = [:]
            var expectedProcessed: Set<String> = []
            var sentAccountProjection = false
            for row in rows {
                let id: Int64 = row["id"]
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
                let importID: Int64? = row["import_id"]
                let expectedFields = try legacyRecapFields(db, store: store, conversationID: id, importID: importID)
                let content = try store.recapContent(db, conversationID: id)
                let detail = try store.recapDetail(db, conversationID: id, importID: importID, startTime: start, endTime: end)
                XCTAssertEqual(content.title, expectedFields.title, "title parity for \(id)")
                XCTAssertEqual(content.gist, expectedFields.gist, "gist parity for \(id)")
                XCTAssertEqual(content.summarySections, expectedFields.summarySections, "summarySections parity for \(id)")
                XCTAssertEqual(content.layout, expectedFields.layout, "layout parity for \(id)")
                XCTAssertEqual(content.items, expectedFields.items, "items+sources+followups parity for \(id)")
                XCTAssertEqual(detail.gist, expectedFields.gist, "UI detail gist parity for \(id)")
                XCTAssertEqual(detail.summarySections, expectedFields.summarySections, "UI detail sections parity for \(id)")
                XCTAssertEqual(detail.layout, expectedFields.layout, "UI detail layout parity for \(id)")
                XCTAssertEqual(detail.items, expectedFields.items, "UI detail items parity for \(id)")

                let legacy = try legacyDocumentBytes(
                    db, store: store, row: row, legacy: expectedFields, carriesAccountSets: !sentAccountProjection,
                    folderCatalog: folders, askFiles: askFiles, intervals: intervals
                )
                if legacy.processed { expectedProcessed.insert(String(id)) }
                if let doc = legacy.document {
                    sentAccountProjection = true
                    expectedDocuments[String(id)] = doc
                }
            }

            // Exact byte-for-byte snapshot parity.
            XCTAssertEqual(snapshot.documents, expectedDocuments)
            XCTAssertEqual(snapshot.processed, expectedProcessed)

            // Explicit contract checks: exclusions, processed flags, fallback/order, key details, follow-ups, title/gist.
            XCTAssertNil(snapshot.documents[String(seeded.privateID)], "noCloudAIOrClaude excluded")
            XCTAssertFalse(snapshot.processed.contains(String(seeded.privateID)))
            XCTAssertNil(snapshot.documents[String(seeded.unacknowledgedImportID)], "unacknowledged Claude import excluded")
            XCTAssertNil(snapshot.documents[String(seeded.noTranscriptID)], "no transcript -> no document")
            XCTAssertTrue(snapshot.processed.contains(String(seeded.noTranscriptID)), "no transcript still records processed")
            XCTAssertFalse(snapshot.processed.contains(String(seeded.unprocessedID)))
            XCTAssertTrue(snapshot.processed.contains(String(seeded.standardID)))
            XCTAssertTrue(snapshot.processed.contains(String(seeded.overrideID)), "empty-string title still counts as processed")
            XCTAssertTrue(snapshot.processed.contains(String(seeded.gistOnlyID)), "non-empty gist counts as processed")
            XCTAssertTrue(snapshot.processed.contains(String(seeded.claudeImportID)), "fromClaude counts as processed")

            let standardJSON = try jsonObject(snapshot.documents[String(seeded.standardID)])
            XCTAssertEqual(standardJSON["title"] as? String, "Deck Build")
            XCTAssertEqual(standardJSON["gist"] as? String, "Finalized cedar rails and Friday order.")
            let sections = try XCTUnwrap(standardJSON["summary_sections"] as? [[String: Any]])
            XCTAssertEqual(sections.map { $0["heading"] as? String }, [RecapSummaryContent.keyDetails, "Deck", "Key points"])
            let keyDetails = try XCTUnwrap(sections[0]["key_details"] as? [[String: Any]])
            XCTAssertEqual(keyDetails.map { $0["id"] as? String }, ["u-fact-1", "u-dec-1"], "promises excluded from key_details, order preserved")
            XCTAssertEqual(keyDetails[0]["start_ms"] as? Int64, 1_000, "min source start_time offset")
            XCTAssertEqual(sections[1]["body"] as? String, "Cedar rails selected\nFinish deck before Friday", "facts before decisions in topic section")
            XCTAssertEqual(sections[2]["body"] as? String, "Confirm lumber delivery\nUse stainless fasteners", "normalized Key Points merges with Key points")

            let followUps = try XCTUnwrap(standardJSON["follow_ups"] as? [[String: Any]])
            XCTAssertEqual(followUps.map { $0["id"] as? String }, ["u-prom-1", "u-prom-2", "u-prom-3"])
            XCTAssertEqual(followUps[0]["owner"] as? String, "Me")
            XCTAssertEqual(followUps[0]["due"] as? String, "2026-12-30")
            XCTAssertEqual(followUps[0]["status"] as? String, "open")
            XCTAssertEqual(followUps[0]["start_ms"] as? Int64, 2_500)
            XCTAssertEqual(followUps[1]["owner"] as? String, "Dana Whitfield")
            XCTAssertEqual(followUps[1]["status"] as? String, "done")
            XCTAssertTrue(followUps[1]["due"] is NSNull)
            XCTAssertEqual(followUps[2]["owner"] as? String, "Kai DeMarco")
            XCTAssertTrue(followUps[2]["start_ms"] is NSNull)

            let overrideJSON = try jsonObject(snapshot.documents[String(seeded.overrideID)])
            XCTAssertEqual(overrideJSON["title"] as? String, "", "explicit empty title preserved")
            XCTAssertEqual(overrideJSON["gist"] as? String, "", "whitespace-only gist becomes empty string")
            XCTAssertEqual((overrideJSON["summary_sections"] as? [[String: Any]])?.first?["heading"] as? String, "Garden")
            XCTAssertEqual(overrideJSON["owner_signal"] as? String, "matters")

            let gistOnlyJSON = try jsonObject(snapshot.documents[String(seeded.gistOnlyID)])
            XCTAssertEqual(gistOnlyJSON["title"] as? String, "Conversation", "missing title falls back to Conversation")
            XCTAssertEqual(gistOnlyJSON["gist"] as? String, "Ladder drop-off tomorrow.")
        }
    }

    func testMirrorDocumentReadAvoidsRedundantAndUIOnlySQL() throws {
        let seeded = try seedRichLibrary()
        let store = seeded.local.store
        try seeded.local.database.queue.writeWithoutTransaction { db in
            var executed: [String] = []
            db.trace { event in
                guard case let .statement(statement) = event, !statement.sql.hasPrefix("--") else { return }
                executed.append(statement.sql)
            }
            defer { db.trace() }
            let snapshot = try MirrorDocument.readAll(db, store: store)
            XCTAssertEqual(snapshot.documents.count, 5)

            // 6 non-excluded conversations in librarySQL (standard, override, unprocessed, gistOnly, claudeImport, noTranscript).
            let summaryQueries = executed.filter { $0.contains("FROM summary") }
            XCTAssertEqual(summaryQueries.count, 6, "one summary read per non-excluded conversation, not 4-5")

            // No N+1 item or item_source queries.
            XCTAssertFalse(executed.contains { $0.contains("SELECT uid FROM item") }, "no uid pre-fetch")
            XCTAssertFalse(executed.contains { $0.contains("WHERE i.uid=?") }, "no per-item readItem")
            XCTAssertFalse(executed.contains { $0.contains("WHERE src.item_id=?") }, "no per-item item_source query")
            // Only standardID and claudeImportID have active items -> 2 item_source batch reads total (not 8+).
            let sourceQueries = executed.filter { $0.contains("item_source") }
            XCTAssertEqual(sourceQueries.count, 2, "one batched item_source read per conversation with items")

            // UI-only tables and queries from ProcessingStore.recapDetail must not execute.
            for forbidden in [
                "transcript_correction",
                "FROM job",
                "JOIN run",
                "recap_version",
                "batch_member",
                "batch_submission",
                "server_first_recap_batch",
                "server_first_recap_handoff",
                "voice_fill",
                "SELECT update_hint FROM conversation",
                "template_outline",
                "json_extract(undo_json",
                "SELECT id FROM conversation WHERE id=? AND import_id IS NULL",
                "SELECT id FROM conversation WHERE import_id=? AND state!='merged'",
                "WHERE src.made_item_id=m.id AND seg.import_id IS ?"
            ] {
                XCTAssertFalse(executed.contains { $0.contains(forbidden) }, "unexpected UI-only SQL executed: \(forbidden)")
            }

            // Recorded region excludes UI-only tables while retaining every real mirror dependency.
            let recorded = try MirrorDocument.readAllRecordingRegion(db, store: store)
            for excluded in ["job", "run", "recap_version", "transcript_correction", "voice_fill"] {
                XCTAssertFalse(recorded.region.isModified(byEventsOfKind: .insert(tableName: excluded)), "\(excluded) should not be in mirror region")
            }
            let requiredTables = [
                "conversation", "transcript_chunk", "segment", "speaker_turn", "summary", "item", "item_source",
                "person", "thread", "conversation_person", "conversation_thread", "rule_processing_interval",
                "claude_feed_application", "outside_import"
            ]
            for required in requiredTables {
                XCTAssertTrue(recorded.region.isModified(byEventsOfKind: .insert(tableName: required)), "\(required) must remain in mirror region")
            }
        }
    }

    func testPartialInvalidationRebuildsOnContentChangesAndIgnoresUIOnlyWrites() throws {
        let seeded = try seedRichLibrary()
        let store = seeded.local.store
        let tables = MirrorChangeTables()
        let (initialCache, region) = try seeded.local.database.queue.writeWithoutTransaction { db -> (MirrorDocument.Cache, DatabaseRegion) in
            db.add(transactionObserver: tables, extent: .observerLifetime)
            let recorded = try MirrorDocument.readAllRecordingRegion(db, store: store)
            return (recorded.cache, recorded.region)
        }
        var cache = initialCache
        tables.markInstalled()
        tables.adopt(region)
        _ = tables.takeDirty()
        _ = tables.takeRelevant()

        func verifyPartial(expectedRebuilt: Int, file: StaticString = #filePath, line: UInt = #line) throws -> MirrorDocument.Snapshot {
            let changed = tables.takeDirty()
            return try seeded.local.database.queue.read { db in
                let result = try MirrorDocument.read(db, store: store, previous: cache, changed: changed)
                cache = result.cache
                var part = result.snapshot
                var whole = try MirrorDocument.readAll(db, store: store)
                part.projectionGeneration = 0
                whole.projectionGeneration = 0
                XCTAssertEqual(result.rebuilt, expectedRebuilt, file: file, line: line)
                XCTAssertEqual(part, whole, file: file, line: line)
                return part
            }
        }

        // 1. Summary layout change (unmarking key detail on standardID) invalidates only standardID.
        try seeded.local.write { db in
            let updatedLayout = RecapLayout(
                groups: [RecapLayout.Group(heading: "Deck", items: ["u-fact-1", "u-dec-1"])],
                auto: true,
                notes: ["u-dec-1": RecapLayout.Note(label: "Decision", subpoints: [], key: true)]
            )
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                           arguments: [updatedLayout.encoded(), String(seeded.standardID)])
        }
        XCTAssertTrue(tables.takeRelevant())
        let afterLayout = try verifyPartial(expectedRebuilt: 1)
        let layoutJSON = try jsonObject(afterLayout.documents[String(seeded.standardID)])
        let layoutKeyDetails = try XCTUnwrap((layoutJSON["summary_sections"] as? [[String: Any]])?.first?["key_details"] as? [[String: Any]])
        XCTAssertEqual(layoutKeyDetails.map { $0["id"] as? String }, ["u-dec-1"])

        // 2. Item follow-up status and owner edit invalidates only standardID.
        try seeded.local.write { db in
            try db.execute(sql: "UPDATE item SET follow_up_status='done', follow_up_owner='Nora' WHERE uid='u-prom-1'")
        }
        XCTAssertTrue(tables.takeRelevant())
        let afterItem = try verifyPartial(expectedRebuilt: 1)
        let itemJSON = try jsonObject(afterItem.documents[String(seeded.standardID)])
        let firstFollowUp = try XCTUnwrap((itemJSON["follow_ups"] as? [[String: Any]])?.first)
        XCTAssertEqual(firstFollowUp["status"] as? String, "done")
        XCTAssertEqual(firstFollowUp["owner"] as? String, "Nora")

        // 3. item_source timestamp change invalidates only standardID.
        try seeded.local.write { db in
            try db.execute(sql: "UPDATE item_source SET start_time=? WHERE item_id=9305 AND quote='first promise quote'",
                           arguments: [t0 + 1_200])
        }
        XCTAssertTrue(tables.takeRelevant())
        let afterSource = try verifyPartial(expectedRebuilt: 1)
        let sourceJSON = try jsonObject(afterSource.documents[String(seeded.standardID)])
        XCTAssertEqual((sourceJSON["follow_ups"] as? [[String: Any]])?.first?["start_ms"] as? Int64, 1_200)

        // 4. Summary body edit on overrideID invalidates only overrideID.
        try seeded.local.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                           arguments: [#"{"title":"Garden Lights","gist":"Path lights checked."}"#, String(seeded.overrideID)])
        }
        XCTAssertTrue(tables.takeRelevant())
        let afterSummary = try verifyPartial(expectedRebuilt: 1)
        let summaryJSON = try jsonObject(afterSummary.documents[String(seeded.overrideID)])
        XCTAssertEqual(summaryJSON["title"] as? String, "Garden Lights")
        XCTAssertEqual(summaryJSON["gist"] as? String, "Path lights checked.")

        // 5. UI-only table writes (job, recap_version, transcript_correction, voice_fill) are outside the mirror region.
        let rawChunkID = try seeded.local.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM transcript_chunk ORDER BY id LIMIT 1") }
        let chunkID = try XCTUnwrap(rawChunkID)
        try seeded.local.write { db in
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at,desired)
                  VALUES('k-ui','g-ui','extract',?,0,'improve','live','queued','xai','fixture','low',1,1,1,1,1);
                INSERT INTO recap_version(conversation_id,created_at,source,body,layout) VALUES(?,700,'Edit','{"title":"Draft"}',NULL);
                INSERT INTO transcript_correction(conversation_id,chunk_id,original_text,corrected_text,original_owner_edited,old_words,new_words,range_start,range_length,scope,created_at)
                  VALUES(?,?,'a','b',0,'a','b',0,1,'line',200);
                UPDATE voice_fill SET open=0 WHERE conversation_id=?;
                """, arguments: [String(seeded.standardID), seeded.standardID, seeded.standardID, chunkID, seeded.standardID])
        }
        XCTAssertFalse(tables.takeRelevant(), "UI-only writes should not wake a mirror read")
        XCTAssertTrue(tables.takeDirty().isEmpty, "UI-only writes should not dirty any mirror entry")
        _ = try verifyPartial(expectedRebuilt: 0)
    }

    func testSpeakerOnlyRelabelWakesObserverRebuildsAffectedRecapAndMatchesFullRead() throws {
        let seeded = try seedRichLibrary()
        let store = seeded.local.store
        let rawSeg1 = try seeded.local.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM segment ORDER BY id LIMIT 1") }
        let seg1 = try XCTUnwrap(rawSeg1)
        var turnID: Int64 = 0
        try seeded.local.write { db in
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment)
                  VALUES(?,?,?,?,'S1',9101,'owner')
                """, arguments: [seg1, t0, t0 + 2_000, t0])
            turnID = db.lastInsertedRowID
        }

        let tables = MirrorChangeTables()
        let (initialCache, region, initialSnapshot) = try seeded.local.database.queue.writeWithoutTransaction { db -> (MirrorDocument.Cache, DatabaseRegion, MirrorDocument.Snapshot) in
            db.add(transactionObserver: tables, extent: .observerLifetime)
            let recorded = try MirrorDocument.readAllRecordingRegion(db, store: store)
            return (recorded.cache, recorded.region, recorded.snapshot)
        }
        var cache = initialCache
        tables.markInstalled()
        tables.adopt(region)
        _ = tables.takeDirty()
        _ = tables.takeRelevant()

        let beforeStandard = try jsonObject(initialSnapshot.documents[String(seeded.standardID)])
        let beforeLine = try XCTUnwrap((beforeStandard["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(beforeLine["speaker"] as? String, "Dana Whitfield")

        let beforeOverride = try jsonObject(initialSnapshot.documents[String(seeded.overrideID)])
        let beforeOverrideLine = try XCTUnwrap((beforeOverride["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(beforeOverrideLine["speaker"] as? String, "Ivy")

        // 1. Speaker-only relabel (UPDATE speaker_turn) wakes observer, rebuilds only standardID, and matches full read.
        try seeded.local.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET person_id=9102, assignment='owner' WHERE id=?", arguments: [turnID])
        }
        XCTAssertTrue(tables.takeRelevant(), "speaker_turn update must wake mirror observer")
        let relabelDirty = tables.takeDirty()
        XCTAssertFalse(relabelDirty.full, "speaker_turn maps by time span to the affected recap")
        let relabelResult = try seeded.local.database.queue.read { db -> (part: MirrorDocument.Snapshot, whole: MirrorDocument.Snapshot, rebuilt: Int) in
            let partial = try MirrorDocument.read(db, store: store, previous: cache, changed: relabelDirty)
            cache = partial.cache
            var part = partial.snapshot
            var whole = try MirrorDocument.readAll(db, store: store)
            part.projectionGeneration = 0
            whole.projectionGeneration = 0
            return (part, whole, partial.rebuilt)
        }
        XCTAssertEqual(relabelResult.rebuilt, 1)
        XCTAssertEqual(relabelResult.part, relabelResult.whole)
        let afterStandard = try jsonObject(relabelResult.part.documents[String(seeded.standardID)])
        let afterLine = try XCTUnwrap((afterStandard["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(afterLine["speaker"] as? String, "Kai DeMarco")

        // 2. First speaker_turn assigned to a recap that previously used prefix fallback wakes observer and updates speaker.
        let s1 = t0 + 10 * 600_000
        try seeded.local.write { db in
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment)
                  VALUES(?,?,?,?,'S2',9101,'owner')
                """, arguments: [seg1, s1, s1 + 1_500, s1])
        }
        XCTAssertTrue(tables.takeRelevant(), "speaker_turn insert must wake mirror observer")
        let insertDirty = tables.takeDirty()
        XCTAssertFalse(insertDirty.full)
        let insertResult = try seeded.local.database.queue.read { db -> (part: MirrorDocument.Snapshot, whole: MirrorDocument.Snapshot, rebuilt: Int) in
            let partial = try MirrorDocument.read(db, store: store, previous: cache, changed: insertDirty)
            cache = partial.cache
            var part = partial.snapshot
            var whole = try MirrorDocument.readAll(db, store: store)
            part.projectionGeneration = 0
            whole.projectionGeneration = 0
            return (part, whole, partial.rebuilt)
        }
        XCTAssertEqual(insertResult.rebuilt, 1)
        XCTAssertEqual(insertResult.part, insertResult.whole)
        let afterOverride = try jsonObject(insertResult.part.documents[String(seeded.overrideID)])
        let afterOverrideLine = try XCTUnwrap((afterOverride["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(afterOverrideLine["speaker"] as? String, "Dana Whitfield")
    }
}
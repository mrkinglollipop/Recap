import XCTest
import GRDB
@testable import Recap

/// Small additions A: the owner's title goes through the journaled owner-edit path, survives Redo, Improve and
/// a Combine's new recap, and Undo restores the recap's own title and its ownership.
final class ConversationRenameTests: XCTestCase {
    private func rename(_ f: QueueFixture, _ cid: Int64, _ title: String) throws -> ConversationRename.Receipt? {
        try f.database.queue.write { db in try ConversationRename.rename(db, database: f.database, conversationID: cid, to: title, at: f.now) }
    }
    private func title(_ f: QueueFixture, _ cid: Int64) throws -> String? {
        try f.database.queue.read { db in try ConversationRename.currentTitle(db, conversationID: cid) }
    }
    private func owned(_ f: QueueFixture, _ cid: Int64) throws -> Int {
        try f.count("SELECT title_owner_edited FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)])
    }

    func testRenameIsAJournaledOwnerEditThatRedoKeeps() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.extract(cid, extraction(title: "Model title", gist: "Model gist", items: []))
        let receipt = try XCTUnwrap(rename(f, cid, "  Kitchen plans\n with Priya "))
        XCTAssertEqual(receipt.previousTitle, "Model title")
        XCTAssertEqual(try title(f, cid), "Kitchen plans with Priya", "one line, trimmed")
        XCTAssertEqual(try owned(f, cid), 1)
        let journal = try XCTUnwrap(f.rows("SELECT kind,payload FROM owner_action WHERE uid=?", [receipt.key]).first)
        XCTAssertEqual(journal["kind"] as String, "edit")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((journal["payload"] as String).utf8)) as? [String: Any])
        XCTAssertEqual(payload["by"] as? String, ConversationRename.by, "journaled like Ask's and Claude's edits, so it replays and syncs")
        let versions = try RecapVersionStore(database: f.database).versions(conversationID: cid)
        XCTAssertEqual(versions.first?.source, ConversationRename.versionSource)
        XCTAssertTrue(versions.first?.body.contains("Model title") == true, "the recap's own title is one tap back in Versions")
        XCTAssertNil(try rename(f, cid, "Kitchen plans with Priya"), "the same title again changes nothing")

        // Redo Recap and Improve queue the same owner-requested re-extraction.
        try f.reextract(cid, model: "replacement-1")
        try f.extract(cid, extraction(title: "Rewritten title", gist: "Rewritten gist", items: []))
        XCTAssertEqual(try title(f, cid), "Kitchen plans with Priya", "a rewrite keeps the owner's title")
        let body = try XCTUnwrap(f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)]).first?["body"] as String?)
        XCTAssertTrue(body.contains("Rewritten gist"), "the fields the owner did not touch still refresh")
        XCTAssertEqual(try f.database.queue.read { db in try ConversationRename.ownerTitle(db, conversationID: cid) }, "Kitchen plans with Priya")
        XCTAssertEqual(RecapRedoWording.message(ownerTitle: "Kitchen plans with Priya"),
                       "Claude writes it again from the transcript. Your title “Kitchen plans with Priya” stays. The current recap stays in Versions.")
    }

    /// REDO2: the wand's "Rewrite with <model>" row names the model that wrote the recap, only when it can still send.
    func testSameModelRewriteNamesTheWriterOnlyWhenItCanSend() {
        let usable = ["gpt-6.2-sol", "claude-opus-5-5"]
        XCTAssertEqual(RecapRedoWording.sameModel(writer: "gpt-6.2-sol", usable: usable), "gpt-6.2-sol")
        XCTAssertNil(RecapRedoWording.sameModel(writer: "device", usable: usable), "a recap written on the iPhone")
        XCTAssertNil(RecapRedoWording.sameModel(writer: nil, usable: usable), "no recap, or a restored one")
        XCTAssertNil(RecapRedoWording.sameModel(writer: "claude-sonnet-5-5", usable: usable), "no account for its writer")
    }

    func testUndoRestoresTheRecapsOwnTitleAndReleasesIt() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.extract(cid, extraction(title: "Model title", gist: "Model gist", items: []))
        let receipt = try XCTUnwrap(rename(f, cid, "Kitchen plans"))
        try f.database.queue.write { db in try ConversationRename.undo(db, database: f.database, receipt) }
        XCTAssertEqual(try title(f, cid), "Model title")
        XCTAssertEqual(try owned(f, cid), 0, "Undo gives the title back to the recap")
        XCTAssertNil(try f.database.queue.read { db in try ConversationRename.ownerTitle(db, conversationID: cid) })
        XCTAssertEqual(RecapRedoWording.message(ownerTitle: nil),
                       "Claude writes it again from the transcript. The current recap stays in Versions.")
        try f.reextract(cid, model: "replacement-1")
        try f.extract(cid, extraction(title: "Rewritten title", gist: "Rewritten gist", items: []))
        XCTAssertEqual(try title(f, cid), "Rewritten title", "after Undo the next recap writes its own title")
    }

    /// RN1: stores at migration ce0 or spk5 (ad144144) upgrade with every Versions row, its photos, its index
    /// and its change_seq triggers intact, then record a rename as a 'Rename' version.
    func testUpgradeKeepsEveryVersionAndAllowsRenameVersions() throws {
        for last in ["ce0-boundary-observation", "spk5-speaker-hold-job-span"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("rn1-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            let path = root.appendingPathComponent("recap.sqlite").path
            let old = try RecapDatabase(path: path, stopAfter: last)
            try old.queue.write { db in
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'1970-01-01','closed')")
                try db.execute(sql: "INSERT INTO recap_version(id,conversation_id,created_at,source,body,layout,span_start,span_end,photo_ids) VALUES(4,1,10,'Ask','{\"title\":\"A\"}','L',1,2,'[\"p1\"]')")
                try db.execute(sql: "INSERT INTO recap_version(id,conversation_id,created_at,source,body) VALUES(9,1,11,'Regroup','{}')")
                XCTAssertThrowsError(try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(1,12,'Rename','{}')"), "\(last): the old CHECK refused it")
            }
            let migrated = try RecapDatabase(path: path)
            try migrated.queue.write { db in
                let rows = try Row.fetchAll(db, sql: "SELECT id,source,layout,span_start,span_end,photo_ids FROM recap_version ORDER BY id")
                XCTAssertEqual(rows.map { $0["id"] as Int64 }, [4, 9], last)
                XCTAssertEqual(rows.map { $0["source"] as String }, ["Ask", "Regroup"], last)
                XCTAssertEqual(rows.first?["photo_ids"] as String?, "[\"p1\"]", last)
                XCTAssertEqual(rows.first?["layout"] as String?, "L", last)
                XCTAssertEqual(rows.first?["span_end"] as Int64?, 2, last)
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE tbl_name='recap_version' AND type IN ('index','trigger') ORDER BY name"),
                               ["recap_version_conversation_time", "recap_version_seq_d", "recap_version_seq_i", "recap_version_seq_u"], last)
                let seq = try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0
                try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(1,12,?,'{}')", arguments: [ConversationRename.versionSource])
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1"), seq + 1, "\(last): a new version still reaches the Mirror")
                XCTAssertThrowsError(try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(1,13,'Other','{}')"), "\(last): the CHECK still guards the source")
            }
        }
    }

    /// RN1: a store whose `recap_version` CHECK already allows 'Rename' opens with every row kept; the migration
    /// does not rebuild it or refuse its shape.
    func testStoreThatAlreadyAllowsRenameOpensWithItsRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rn1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "cor1-transcript-corrections")
        try old.queue.write { db in
            try RecapDatabase.migrateRecapVersionRename(db)
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1,2,'1970-01-01','closed')")
            try db.execute(sql: "INSERT INTO recap_version(id,conversation_id,created_at,source,body,photo_ids) VALUES(4,1,10,'Ask','{}','[\"p1\"]')")
            try db.execute(sql: "INSERT INTO recap_version(id,conversation_id,created_at,source,body) VALUES(9,1,11,'Rename','{}')")
        }
        let opened = try RecapDatabase(path: path)
        try opened.queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations WHERE identifier='rn1-recap-version-rename'"), ["rn1-recap-version-rename"])
            let rows = try Row.fetchAll(db, sql: "SELECT id,source,photo_ids FROM recap_version ORDER BY id")
            XCTAssertEqual(rows.map { $0["id"] as Int64 }, [4, 9])
            XCTAssertEqual(rows.map { $0["source"] as String }, ["Ask", "Rename"])
            XCTAssertEqual(rows.first?["photo_ids"] as String?, "[\"p1\"]")
            let sql = try XCTUnwrap(String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='recap_version'"))
            XCTAssertEqual(sql.components(separatedBy: "'Rename'").count, 2, "the CHECK names 'Rename' once: \(sql)")
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE tbl_name='recap_version' AND type IN ('index','trigger') ORDER BY name"),
                           ["recap_version_conversation_time", "recap_version_seq_d", "recap_version_seq_i", "recap_version_seq_u"])
        }
    }

    func testEmptyTitleAndUnwrittenRecapAreRefused() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Still being written", t0, t0 + 4_000)])
        XCTAssertThrowsError(try rename(f, cid, "Kitchen")) { XCTAssertEqual($0 as? ConversationRename.RenameError, .noRecap) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary"), 0, "a title alone never stands in for a recap")
        try f.extract(cid, extraction(title: "Model title", gist: "Model gist", items: []))
        XCTAssertThrowsError(try rename(f, cid, " \n ")) { XCTAssertEqual($0 as? ConversationRename.RenameError, .empty) }
        XCTAssertEqual(try title(f, cid), "Model title")
    }

    func testRenameOverridesClaudeImportTitleInHomeSnapshot() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("Imported words", t0, t0 + 4_000)])
        try f.extract(cid, extraction(title: "Generated title", gist: "Model gist", items: []))
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(77,'claude-import','text','paste',?,'owner','ready',0)",
                           arguments: [t0])
            try db.execute(sql: "UPDATE conversation SET import_id=77 WHERE id=?", arguments: [cid])
            // An import's words come from its own segments; Home lists an import card only with its lines.
            try db.execute(sql: "UPDATE segment SET import_id=77 WHERE id IN (SELECT segment_id FROM transcript_chunk)")
            try db.execute(sql: "INSERT INTO claude_feed_application(account_id,change_id,kind,title,import_id,state) VALUES('mcp4',1,'import_text','Original Claude title',77,'applied')")
        }
        _ = try XCTUnwrap(rename(f, cid, "Owner title"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cards = try TranscriptRepository(database: f.database, root: root, isFileOpen: { _ in false }).recapConversations()
        XCTAssertEqual(cards.first { $0.id == "import-claude-import" }?.title, "Owner title")
    }

    /// The owner's Combine keeps the surviving card's owner title through the combined recap. The retired card's
    /// recap, with any title the owner gave it, is kept in Versions (`ConversationBuilder.retire`).
    func testCombineKeepsTheSurvivingCardsOwnerTitle() throws {
        let f = try QueueFixture()
        let a = try f.conversation([("one", t0, t0 + 10_000)])
        let b = try f.conversation([("two", t0 + 900_000, t0 + 910_000)])
        try f.extract(a, extraction(title: "Model A", gist: "Gist A", items: []))
        try f.extract(b, extraction(title: "Model B", gist: "Gist B", items: []))
        _ = try XCTUnwrap(rename(f, a, "Owner A"))
        _ = try XCTUnwrap(rename(f, b, "Owner B"))
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.combine(a, b)
        let survivors = try f.store.conversations().map(\.id)
        XCTAssertEqual(survivors.count, 1)
        let survivor = try XCTUnwrap(survivors.first)
        try f.extract(survivor, extraction(title: "Combined model title", gist: "Combined gist", items: []))
        XCTAssertEqual(try title(f, survivor), survivor == a ? "Owner A" : "Owner B", "the combined recap keeps the owner's title")
        let retired = survivor == a ? b : a
        XCTAssertTrue(try RecapVersionStore(database: f.database).versions(conversationID: survivor)
            .contains { $0.conversationID == retired && $0.body.contains(retired == a ? "Owner A" : "Owner B") })
    }
}

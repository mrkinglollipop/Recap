import XCTest
import GRDB
@testable import Recap

final class SupportDataExportTests: XCTestCase {
    func testExportIsReadableAndPreservesConversationsAndSettingsWithoutSecretsOrAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RecapDatabase(path: root.appendingPathComponent("source.sqlite").path)
        try database.queue.writeWithoutTransaction { db in
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode=WAL")
            _ = try Int.fetchOne(db, sql: "PRAGMA wal_autocheckpoint=0")
            try db.checkpoint(.truncate)
        }
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day) VALUES(1000,2000,'2026-11-13'),(3000,4000,'2026-11-13')")
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES('processing.model','test-model')")
        }
        try Data("audio must stay behind".utf8).write(to: root.appendingPathComponent("capture.opuslog"))
        // Prove the inserted rows exist only in WAL: a copy of the main file has none.
        let mainOnlyURL = root.appendingPathComponent("main-only.sqlite")
        try FileManager.default.copyItem(at: root.appendingPathComponent("source.sqlite"), to: mainOnlyURL)
        let mainOnly = try DatabaseQueue(path: mainOnlyURL.path)
        XCTAssertEqual(try mainOnly.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation") }, 0)
        try mainOnly.close()
        let export = try SupportDataExport.create(database: database, temporaryDirectory: root)
        XCTAssertNotNil(export.url.lastPathComponent.range(of: #"^Recap-data-\d{4}-\d{2}-\d{2}-\d{4}\.sqlite$"#, options: .regularExpression))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: export.url.deletingLastPathComponent().path), [export.url.lastPathComponent])
        let copy = try DatabaseQueue(path: export.url.path)
        try copy.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "delete")
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation"),
                           try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation") })
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key='processing.model'"), "test-model")
            let tablesWithCounts = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'")
            for table in tablesWithCounts {
                let quoted = "\"" + table.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM " + quoted),
                    try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM " + quoted) }, table)
            }
            // Current schema stores credentials only in Keychain. Fail if a credential
            // table is introduced so the export's exclusion must be revisited.
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'")
            XCTAssertTrue(tables.filter { name in
                ["secret", "credential", "api_key", "access_token", "refresh_token"].contains { name.lowercased().contains($0) }
                    || ["keys", "tokens"].contains(name.lowercased())
            }.isEmpty)
        }
        try copy.close()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: export.url.deletingLastPathComponent().path), [export.url.lastPathComponent])
        export.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.url.deletingLastPathComponent().path))
        export.remove() // Dismissal cleanup is safe if called again.
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation") }, 2)
    }
    /// Voice ID stays on the device: Share Data keeps who spoke but no voiceprint or voice recording.
    func testExportLeavesOutVoiceprints() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RecapDatabase(path: root.appendingPathComponent("source.sqlite").path)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,0)")
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(50,'Nora')")
            try db.execute(sql: "INSERT INTO speaker_turn(id,segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,confidence) VALUES(900,1,0,5000,0,'S1',X'0001FF',50,'owner',1)")
            try db.execute(sql: "INSERT INTO voice_profile(id,person_id,created_at,updated_at) VALUES(900,50,1,2)")
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(900,900,'tagged',X'0001FF',1,2)")
        }
        // An Ask "delete person" receipt keeps byte-exact voice rows for Undo.
        try database.queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys=OFF")
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,state,target) VALUES('receipt',1,'reminder','Delete Nora','added','{\"records\":[{\"table\":\"voice_sample\",\"before\":[\"X0001FF\"]}]}')")
            try db.execute(sql: "PRAGMA foreign_keys=ON")
        }
        let export = try SupportDataExport.create(database: database, temporaryDirectory: root)
        defer { export.remove() }
        let copy = try DatabaseQueue(path: export.url.path)
        defer { try? copy.close() }
        try copy.read { db in
            XCTAssertTrue(try VoicePrivacy.isStripped(db))
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT person_id FROM speaker_turn WHERE id=900"), 50, "who spoke stays")
        }
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM voice_sample") }, 1, "the phone keeps its voices")
    }
}

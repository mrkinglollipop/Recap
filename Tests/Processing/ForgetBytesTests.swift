import XCTest
import GRDB
@testable import Recap

/// R38 (deleted text is overwritten, not only unlinked) and the store-table walk (R62 d, e).
/// These run on the simulator's SQLite, which is the Mac's; P10-REPORT lists the device checks.
final class ForgetBytesTests: ForgetTestCase {

    // MARK: - R38 settings

    /// Catches an open that loses `secure_delete` or the FTS5 `secure-delete` option, or a search
    /// that changes with them: the connection reads back `secure_delete = 1`, `transcript_fts_config`
    /// holds the option, the open report says so, and search returns the same rows before and
    /// after a reopen.
    func testOpenSetsBothOverwriteOptionsAndSearchIsUnchanged() throws {
        let f = try ForgetFixture()
        try f.chunk("hello world", at(0), at(5)); try f.chunk("hello there", at(5), at(10)); try f.chunk("goodbye", at(10), at(15))
        let report = f.database.openReport
        XCTAssertTrue(RecapDatabase.versionAtLeast(report.sqliteVersion, RecapDatabase.ftsSecureDeleteMinimum), "stop condition: SQLite \(report.sqliteVersion)")
        XCTAssertTrue(report.ftsSecureDelete)
        XCTAssertEqual(try f.value("PRAGMA secure_delete") as Int?, 1)
        XCTAssertEqual(try f.value("SELECT v FROM transcript_fts_config WHERE k='secure-delete'") as Int?, 1)
        let before = try f.database.search("hello").sorted()
        XCTAssertEqual(before, ["hello there", "hello world"])
        try f.relaunch()
        XCTAssertEqual(try f.database.search("hello").sorted(), before)
        XCTAssertEqual(try f.database.search("goodbye"), ["goodbye"])
        XCTAssertEqual(try f.value("PRAGMA secure_delete") as Int?, 1, "per connection, on every open")
        XCTAssertTrue(RecapDatabase.versionAtLeast("3.42.0", [3, 42, 0]))
        XCTAssertTrue(RecapDatabase.versionAtLeast("3.50.4", [3, 42, 0]))
        XCTAssertFalse(RecapDatabase.versionAtLeast("3.41.9", [3, 42, 0]))
    }

    // MARK: - R38 bytes

    let word = "zqxmarker"

    /// A on disk with the marker in its chunks (and so the index and the item sources), an item,
    /// the summary, a confirmed item's journal row, and B's built request (A on PREVIOUS).
    func markedFixture() throws -> ForgetFixture {
        let f = try ForgetFixture()
        let a = try f.conversation([("\(word) spoken", at(0), at(5)), ("more \(word) words", at(5), at(10))])
        try f.extract(a, extraction(title: "\(word) title", gist: "\(word) gist", items: [XItem(text: "\(word) item")]))
        try f.store.confirm(uid: try XCTUnwrap(try f.items(a).first).uid)
        let b = try f.conversation([("bravo words", at(300), at(310))])
        let prepared = try f.prepare(try XCTUnwrap(try f.desired(b).first))
        XCTAssertTrue(input(of: prepared.body).contains(word))
        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM job WHERE CAST(request_body AS TEXT) LIKE ?", ["%\(word)%"]), 0)
        XCTAssertEqual(try f.database.search(word).count, 2)
        // Put the marker into the main file as well as subsequent WAL frames.
        XCTAssertEqual(f.database.checkpoint()?.busy, 0)
        try f.chunk("more " + word, at(0), at(5))
        XCTAssertTrue(fileContains(URL(fileURLWithPath: f.root.appendingPathComponent("recap.sqlite").path + "-wal"), word))
        // The probe sees the marker before the forget, so a clean read after it means something.
        XCTAssertTrue(fileContains(f.root.appendingPathComponent("recap.sqlite"), word), "precondition: the raw file holds the marker")
        return f
    }
    func assertNoMarkerOnDisk(_ f: ForgetFixture, file: StaticString = #filePath, line: UInt = #line) {
        let path = f.root.appendingPathComponent("recap.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), file: file, line: line)
        for suffix in ["", "-journal", "-wal"] {
            let url = URL(fileURLWithPath: path.path + suffix)
            XCTAssertFalse(fileContains(url, word), "marker in recap.sqlite\(suffix)", file: file, line: line)
            XCTAssertFalse(fileContains(url, word.uppercased()), file: file, line: line)
        }
    }

    /// Catches deleted text left in free pages, in the FTS index's segments, or in the log:
    /// after a forget and its checkpoint, the raw bytes of `recap.sqlite` and of its log (whichever
    /// exists) hold no marker.
    func testNoMarkerInTheRawDatabaseBytesAfterAForget() async throws {
        let f = try markedFixture()
        try await f.forget(at(0), at(10))
        XCTAssertEqual(try f.database.search(word), [])
        assertNoMarkerOnDisk(f)
    }

    /// The same after a kill after the cleanup and before the checkpoint, then a relaunch through
    /// `RecapStorage` (the open's checkpoint and the launch cleanup run).
    func testNoMarkerInTheRawBytesAfterAKillBeforeTheCheckpoint() async throws {
        let f = try markedFixture()
        f.afterCommit = { cleanup in if !cleanup { throw SimulatedKill() } }
        do { try await f.forget(at(0), at(10)); XCTFail("killed") } catch is SimulatedKill {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(ProcessingForget.markerName).path))
        try f.relaunch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(ProcessingForget.markerName).path))
        assertNoMarkerOnDisk(f)
    }

    /// DB2 audit: with WAL, a pool reader that is mid-read when Forget checkpoints (a commit-driven
    /// observation refetch, the archive backup, a screen reload) made the TRUNCATE checkpoint busy on
    /// every immediate retry, so the forgotten text stayed in `-wal` until a later launch.
    func testNoMarkerInTheRawBytesWhenAReaderIsMidReadAtTheCheckpoint() async throws {
        let f = try markedFixture()
        let database = f.database
        let entered = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        f.afterCommit = { cleanup in
            guard !cleanup else { return }
            DispatchQueue.global().async {
                try? database.queue.read { db in
                    _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transcript_chunk")
                    entered.signal()
                    Thread.sleep(forTimeInterval: 0.3)
                }
                finished.signal()
            }
            XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        }
        let result = try await f.forget(at(0), at(10))
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(result.checkpoint?.busy, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(ProcessingForget.markerName).path))
        assertNoMarkerOnDisk(f)
    }

    // MARK: - The store-table walk (R62 d, e)

    /// Catches any store this slice's dependencies build keeping the forgotten text: a marker in
    /// the chunks and index, a person, a topic, an item and its sources, the summary, job bodies,
    /// the journal, a hand-off, a place and the temporary files. Afterwards the marker is found
    /// only in `place.name`, which the table keeps (a place is not a conversation's text).
    func testMarkerSurvivesOnlyInPlaceName() async throws {
        let f = try ForgetFixture()
        let marker = "zqxwalk"
        let a = try f.conversation([("\(marker) line", at(0), at(10))])
        try f.extract(a, extraction(title: "\(marker) title", gist: "\(marker) gist", people: [("np1", "\(marker) person")], threads: [("nt1", "\(marker) topic")],
                                    items: [XItem(text: "\(marker) item", person: "np1", thread: "nt1")]))
        let item = try XCTUnwrap(try f.items(a).first)
        try f.store.confirm(uid: item.uid)
        try f.write { db in
            try db.execute(sql: "INSERT INTO place(name,lat,lon,created_at) VALUES(?,0,0,0)", arguments: ["\(marker) place"])
            try db.execute(sql: "UPDATE conversation SET place_id=? WHERE id=?", arguments: [db.lastInsertedRowID, a])
            try db.execute(sql: "INSERT INTO handoff(uid,item_id,item_uid,destination,target_id,state,sent_text,created_at) VALUES('h1',?,?,'notion','db','sent',?,0)",
                           arguments: [item.id, item.uid, "\(marker) sent"])
            try db.execute(sql: "INSERT INTO handoff_source(handoff_id,segment_id,start_time,end_time) VALUES(1,1,?,?)", arguments: [at(0), at(10)])
        }
        let b = try f.conversation([("bravo words", at(300), at(310))])
        let prepared = try f.prepare(try XCTUnwrap(try f.desired(b).first))
        let upload = try f.queue.writeUpload(prepared)
        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)
        try Data(marker.utf8).write(to: upload)
        let batch = f.tmp.appendingPathComponent("batch/recap-x.jsonl")
        try FileManager.default.createDirectory(at: batch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: batch)

        func hits() throws -> [String] {
            var found: [String] = []
            for table in try f.rows("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'").map({ $0["name"] as String }) {
                for column in try f.rows("SELECT name FROM pragma_table_info(?)", [table]).map({ $0["name"] as String }) {
                    if try f.count("SELECT COUNT(*) FROM \"\(table)\" WHERE CAST(\"\(column)\" AS TEXT) LIKE ?", ["%\(marker)%"]) > 0 { found.append("\(table).\(column)") }
                }
            }
            return found.sorted()
        }
        let before = try hits()
        for store in ["transcript_chunk.text", "person.name", "thread.title", "item.text", "item_source.quote", "summary.body", "job.request_body",
                      "owner_action.payload", "handoff.sent_text", "place.name"] {
            XCTAssertTrue(before.contains(store), "the fixture marks \(store)")
        }
        XCTAssertEqual(try f.database.search(marker).count, 1)

        try await f.forget(at(0), at(10))

        XCTAssertEqual(try hits(), ["place.name"])
        XCTAssertEqual(try f.database.search(marker), [], "the index")
        let enumerator = FileManager.default.enumerator(at: f.tmp, includingPropertiesForKeys: nil)
        let files = (enumerator?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
        XCTAssertTrue(files.allSatisfy { !fileContains($0, marker) }, "tmp/ files: \(files.map(\.lastPathComponent))")
        XCTAssertFalse(fileContains(URL(fileURLWithPath: f.root.appendingPathComponent("recap.sqlite").path + "-journal"), marker))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE aliases!='[]'"), 0)
    }
}

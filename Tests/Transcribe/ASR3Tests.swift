import XCTest
import GRDB
@testable import Recap

final class ASR3Tests: XCTestCase {
    @MainActor func testModelSwitchPersistsWithoutFetchingOrRequeueing() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = TranscriberSettings(defaults: defaults)
        var downloads = 0
        settings.configureDownloads(cached: { _ in false }, fetch: { _ in downloads += 1 }, remove: { _ in })
        XCTAssertEqual(settings.phoneModel, .standard)
        for model in ParakeetModel.allCases {
            settings.phoneModel = model
            XCTAssertEqual(TranscriberSettings(defaults: defaults).phoneModel, model)
            XCTAssertEqual(model.provenance.rank, STTProvenance.parakeet.rank)
        }
        XCTAssertEqual(downloads, 0)
    }
    @MainActor func testDownloadStatesWiFiSelectionAndRemoval() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
        var files: Set<ParakeetModel> = [.standard]
        var fetched: [ParakeetModel] = []
        settings.configureDownloads(cached: { files.contains($0) }, fetch: { model in
            XCTAssertEqual(settings.downloads[model], .downloading)
            fetched.append(model); files.insert(model)
        }, remove: { files.remove($0) })
        XCTAssertEqual(settings.downloads[.standard], .downloaded)
        settings.phoneModel = .ultra
        do { try await settings.ensureDownloaded(.ultra, wifi: false); XCTFail("needs Wi-Fi") } catch { }
        XCTAssertEqual(settings.downloads[.ultra], .waiting)
        XCTAssertTrue(fetched.isEmpty)
        do { try await settings.ensureDownloaded(.bark3Clean, wifi: true); XCTFail("not selected") } catch is CancellationError { }
        try await settings.ensureDownloaded(.ultra, wifi: true)
        XCTAssertEqual(settings.downloads[.ultra], .downloaded)
        XCTAssertEqual(fetched, [.ultra])
        settings.removeModel(.ultra); XCTAssertTrue(files.contains(.ultra))
        settings.removeModel(.standard); XCTAssertFalse(files.contains(.standard))
        XCTAssertEqual(settings.downloads[.standard], .notDownloaded)
    }
    @MainActor func testSwitchKeepsDownloadRunningUntilExplicitCancel() async throws {
        let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
        let started = expectation(description: "download started")
        settings.configureDownloads(cached: { _ in false }, fetch: { _ in
            started.fulfill(); try await Task.sleep(for: .seconds(60))
        }, remove: { _ in })
        let task = Task { try await settings.ensureDownloaded(.standard, wifi: true) }
        await fulfillment(of: [started], timeout: 2)
        settings.phoneModel = .bark3Clean
        XCTAssertEqual(settings.downloads[.standard], .downloading)
        settings.cancelDownload(.standard)
        do { try await task.value; XCTFail("cancelled") } catch is CancellationError { }
        XCTAssertEqual(settings.downloads[.standard], .notDownloaded)
        XCTAssertEqual(settings.phoneModel, .bark3Clean)
    }
    func testVocabularyRebuildsForPeopleAliasesTopicsAndDeletion() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,aliases) VALUES(10,'Siobhan','[\"Shiv\",\" siobhan \"]')")
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(10,'Kintsugi',1),(11,'Automatic topic',0)")
        }
        let before = try TranscriptionVocabulary.read(database)
        XCTAssertTrue(before.names.contains("Siobhan")); XCTAssertTrue(before.names.contains("Shiv"))
        XCTAssertTrue(before.names.contains("Kintsugi")); XCTAssertFalse(before.names.contains("Automatic topic"))
        XCTAssertEqual(before.names.filter { $0.lowercased() == "siobhan" }.count, 1)
        try database.queue.write { db in
            try db.execute(sql: "UPDATE person SET name='Saoirse',aliases='[\"Sersha\"]' WHERE id=10")
            try db.execute(sql: "UPDATE thread SET title='Quetzalcoatl' WHERE id=10")
        }
        let changed = try TranscriptionVocabulary.read(database)
        XCTAssertNotEqual(before, changed)
        XCTAssertFalse(changed.names.contains("Siobhan")); XCTAssertFalse(changed.names.contains("Shiv"))
        XCTAssertTrue(changed.names.contains("Saoirse")); XCTAssertTrue(changed.names.contains("Sersha"))
        XCTAssertTrue(changed.names.contains("Quetzalcoatl")); XCTAssertFalse(changed.names.contains("Kintsugi"))
        try database.queue.write { db in
            try db.execute(sql: "DELETE FROM person WHERE id=10")
            try db.execute(sql: "UPDATE thread SET owner_named=0 WHERE id=10")
        }
        let deleted = try TranscriptionVocabulary.read(database)
        XCTAssertFalse(deleted.names.contains("Saoirse")); XCTAssertFalse(deleted.names.contains("Sersha"))
        XCTAssertFalse(deleted.names.contains("Quetzalcoatl"))
    }
    func testBarkDropsUnknownQuotationTokensWithoutInventingQuotes() {
        XCTAssertEqual(ParakeetModel.bark3Clean.clean("She said <unk>hello<unk>  today."), "She said hello today.")
    }
}

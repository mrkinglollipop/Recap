import XCTest
import GRDB
@testable import Recap

// macOS applies the backup-exclusion flag asynchronously, so an immediate read can show the old value.
// The iOS suite runs these tests; the Mac logic tests (project.yml, RecapLogicTests) omit them.
final class S2BackupTests: XCTestCase {
    private func isExcludedFromBackup(_ url: URL) throws -> Bool? {
        var uncached = url
        uncached.removeAllCachedResourceValues()
        return try uncached.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    }

    func testRootIncludedAndAudioExcludedBeforeSQLiteOpensAndLaunchRepairsBothDirections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let folders = [root,root.appendingPathComponent("audio")] + ["live","ring","import","external"].map { root.appendingPathComponent("audio/" + $0) }
        var checkedBeforeDatabase = false
        let first = try RecapStorage(root: root, onStatement: { _ in
            if !checkedBeforeDatabase {
                checkedBeforeDatabase = true
                for folder in folders { XCTAssertEqual(try? self.isExcludedFromBackup(folder), folder != root) }
            }
        })
        XCTAssertTrue(checkedBeforeDatabase)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.root.appendingPathComponent("recap.sqlite").path))
        for var folder in folders {
            XCTAssertEqual(try isExcludedFromBackup(folder), folder != root)
            var values = URLResourceValues(); values.isExcludedFromBackup = folder == root
            try folder.setResourceValues(values)
        }
        try first.database.queue.close()
        checkedBeforeDatabase = false
        let second = try RecapStorage(root: root, onStatement: { _ in
            if !checkedBeforeDatabase {
                checkedBeforeDatabase = true
                for folder in folders { XCTAssertEqual(try? self.isExcludedFromBackup(folder), folder != root) }
            }
        })
        XCTAssertTrue(checkedBeforeDatabase)
        for folder in folders { XCTAssertEqual(try isExcludedFromBackup(folder), folder != root) }
        try second.database.queue.close()
    }

    func testLaunchRepairObservesFlagChangedThroughAnotherURLValue() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let first = try RecapStorage(root: root)
        let audio = root.appendingPathComponent("audio", isDirectory: true)
        XCTAssertEqual(try isExcludedFromBackup(audio), true)

        // Prime one URL's resource cache, then mutate the same item through another value.
        _ = try audio.resourceValues(forKeys: [.isExcludedFromBackupKey])
        var mutationURL = URL(fileURLWithPath: audio.path, isDirectory: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = false
        try mutationURL.setResourceValues(values)
        XCTAssertEqual(try isExcludedFromBackup(URL(fileURLWithPath: audio.path, isDirectory: true)), false)
        try first.database.queue.close()

        let repaired = try RecapStorage(root: root)
        let verificationURL = URL(fileURLWithPath: audio.path, isDirectory: true)
        XCTAssertEqual(try isExcludedFromBackup(verificationURL), true)
        try repaired.database.queue.close()
    }
}

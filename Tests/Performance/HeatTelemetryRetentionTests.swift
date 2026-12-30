import XCTest
@testable import Recap

final class HeatTelemetryRetentionTests: XCTestCase {
    private let files = FileManager.default
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private let sevenDays: TimeInterval = 7 * 86_400

    func testWritePruningUsesSevenDayCutoffAndSkipsRepeatedScans() throws {
        try withDirectory { directory in
            let expired = try entry(in: directory, modified: now.addingTimeInterval(-sevenDays - 1))
            let atCutoff = try entry(in: directory, modified: now.addingTimeInterval(-sevenDays))
            let fresh = try entry(in: directory, modified: now)
            var retention = HeatTelemetry.Retention()

            retention.prune(in: directory, files: files, at: now)
            XCTAssertFalse(files.fileExists(atPath: expired.path))
            XCTAssertTrue(files.fileExists(atPath: atCutoff.path))

            retention.prune(in: directory, files: files, at: now.addingTimeInterval(60))
            XCTAssertTrue(files.fileExists(atPath: atCutoff.path))

            retention.prune(in: directory, files: files, at: now.addingTimeInterval(15 * 60))
            XCTAssertFalse(files.fileExists(atPath: atCutoff.path))
            XCTAssertTrue(files.fileExists(atPath: fresh.path))
        }
    }

    func testForcedPruneRemovesExpiredEntriesWithinWriteScanInterval() throws {
        try withDirectory { directory in
            let expiring = try entry(in: directory, modified: now.addingTimeInterval(-sevenDays + 1))
            let fresh = try entry(in: directory, modified: now)
            var retention = HeatTelemetry.Retention()
            retention.prune(in: directory, files: files, at: now)

            retention.prune(in: directory, files: files, at: now.addingTimeInterval(2), force: true)
            XCTAssertFalse(files.fileExists(atPath: expiring.path))
            XCTAssertTrue(files.fileExists(atPath: fresh.path))
        }
    }

    func testFailedListingDoesNotDelayNextPrune() throws {
        try withDirectory { parent in
            let directory = parent.appendingPathComponent("pending", isDirectory: true)
            var retention = HeatTelemetry.Retention()
            retention.prune(in: directory, files: files, at: now)

            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let expired = try entry(in: directory, modified: now.addingTimeInterval(-sevenDays - 1))
            retention.prune(in: directory, files: files, at: now.addingTimeInterval(1))
            XCTAssertFalse(files.fileExists(atPath: expired.path))
        }
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        try body(directory)
    }

    private func entry(in directory: URL, modified: Date) throws -> URL {
        let file = directory.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{}".utf8).write(to: file)
        try files.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }
}

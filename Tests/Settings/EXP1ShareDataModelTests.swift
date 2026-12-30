import XCTest
import Combine
@testable import Recap

/// EXP1: the shared copy exists for as long as the share sheet is up, and is deleted once it goes.
@MainActor final class EXP1ShareDataModelTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func waitUntilPrepared(_ model: ShareDataExportModel) async {
        let done = expectation(description: "prepared")
        // $preparing replays its current value (true) first; the next false is the export finishing.
        let cancellable = model.$preparing.dropFirst().filter { !$0 }.sink { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 10)
        cancellable.cancel()
    }

    func testCopyStaysUntilTheSheetIsDismissedThenIsDeleted() async throws {
        let root = try makeRoot()
        let model = ShareDataExportModel {
            try SupportDataExport.create(database: RecapDatabase(path: ":memory:"), temporaryDirectory: root)
        }
        model.start()
        XCTAssertTrue(model.busy)
        await waitUntilPrepared(model)
        let copy = try XCTUnwrap(model.presented)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.url.path))
        // A second tap while the sheet is up does not start another export.
        model.start()
        XCTAssertFalse(model.preparing)
        XCTAssertEqual(model.presented?.url, copy.url)
        model.finishSharing()
        XCTAssertNil(model.presented)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.url.deletingLastPathComponent().path))
    }

    func testFailureShowsTheErrorAndLeavesNothingToShare() async {
        struct Failed: LocalizedError { var errorDescription: String? { "disk full" } }
        let model = ShareDataExportModel { throw Failed() }
        model.start()
        await waitUntilPrepared(model)
        XCTAssertNil(model.presented)
        XCTAssertEqual(model.failure, "disk full")
        XCTAssertFalse(model.busy)
    }

    func testLeavingSettingsWhileSharingDeletesTheCopy() async throws {
        let root = try makeRoot()
        var model: ShareDataExportModel? = ShareDataExportModel {
            try SupportDataExport.create(database: RecapDatabase(path: ":memory:"), temporaryDirectory: root)
        }
        model?.start()
        let folder: URL
        do {
            // Scoped so this is the only reference left once it ends.
            let started = try XCTUnwrap(model)
            await waitUntilPrepared(started)
            folder = try XCTUnwrap(started.presented).url.deletingLastPathComponent()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        model = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}

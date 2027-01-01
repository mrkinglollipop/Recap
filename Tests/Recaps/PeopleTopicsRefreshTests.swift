import XCTest
import Foundation
@testable import Recap

/// Item 61: People and Topics edits refresh the shared lists off main, without dropping edits or flashing empty rows.
@MainActor final class PeopleTopicsRefreshTests: XCTestCase {
    private func waitUntil(_ message: String, timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), message)
    }

    func testEditRefreshRunsOffMainAndDoesNotShowInitialLibraryAsEmpty() async throws {
        let library = try PerformanceLibrary.Library()
        let model = PeopleTopicsModel(database: library.database)
        let startRevision = model.revision
        XCTAssertFalse(model.loaded)
        XCTAssertTrue(model.people.isEmpty)

        _ = model.perform { try $0.renamePerson(id: 2, to: "Person 001 renamed") }

        XCTAssertEqual(model.revision, startRevision, "The open page reloads when the fresh rows are in place")
        XCTAssertFalse(model.loaded, "An edit refresh must not mark the unread library as loaded or empty")
        XCTAssertTrue(model.people.isEmpty)

        await waitUntil("the edit refresh loads the large library off main") {
            model.loaded && model.people.first { $0.id == 2 }?.name == "Person 001 renamed"
        }
        XCTAssertEqual(model.revision, startRevision + 1, "An edit refresh bumps revision for the open page")
        XCTAssertEqual(model.people.filter { !$0.isSelf }.count, 150)
        XCTAssertEqual(model.topics.count, 300)
        XCTAssertFalse(model.people.isEmpty)
    }

    func testRapidMergeAndUndoKeepOrderAndDoNotFlashEmptyRows() async throws {
        let library = try PerformanceLibrary.Library()
        let model = PeopleTopicsModel(database: library.database)
        await model.reloadForPresentation()
        let before = model.people
        XCTAssertEqual(before.filter { !$0.isSelf }.count, 150)
        let startRevision = model.revision

        let first = try XCTUnwrap(model.perform { try $0.mergePeople(keep: 2, remove: 3) })
        XCTAssertEqual(model.people, before, "Loaded rows stay on screen until the off-main read finishes")
        let second = try XCTUnwrap(model.perform { try $0.mergePeople(keep: 2, remove: 4) })
        XCTAssertEqual(model.people, before, "A second edit does not clear or partially replace the list")
        XCTAssertEqual(model.revision, startRevision)

        _ = model.perform { try $0.undo(second) }
        let afterSecondUndo = try XCTUnwrap(model.store).people()
        XCTAssertTrue(afterSecondUndo.contains { $0.id == 4 && $0.name == "Person 003" })
        XCTAssertFalse(afterSecondUndo.contains { $0.id == 3 })
        await waitUntil("undoing the newest merge leaves the earlier merge in place") {
            model.people == afterSecondUndo
        }
        XCTAssertEqual(model.revision, startRevision + 1)

        _ = model.perform { try $0.undo(first) }
        await waitUntil("undoing the first merge restores the original rows and order") {
            model.people == before
        }
        XCTAssertEqual(model.revision, startRevision + 2)
        XCTAssertEqual(model.people.map(\.id), before.map(\.id))
        XCTAssertFalse(model.people.isEmpty)
    }

    func testLosingEditSnapshotStillRefreshesPhotosWhenNewerSameVersionSnapshotWins() async throws {
        let library = try PerformanceLibrary.Library()
        let model = PeopleTopicsModel(database: library.database)
        var refreshes = 0
        model.photoRefresh = { refreshes += 1 }
        var release: CheckedContinuation<Void, Never>?
        var reads = 0
        model.snapshotReader = { store in
            reads += 1
            if reads == 1 {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    release = continuation
                }
            }
            return PeopleTopicsSnapshot(store: store)
        }
        let edit = Task {
            await model.reloadSnapshot(expectedVersion: 0, ignoringCancellation: true, refreshPhotos: true, bumpsRevision: true)
        }
        await waitUntil("edit snapshot read starts") { reads == 1 && release != nil }
        let placed = await model.reloadSnapshot(expectedVersion: 0, ignoringCancellation: true, refreshPhotos: false, bumpsRevision: true)
        XCTAssertTrue(placed)
        XCTAssertEqual(refreshes, 0, "The placement snapshot itself does not ask for a photo refresh")
        release?.resume()
        let editAccepted = await edit.value
        XCTAssertTrue(editAccepted)
        XCTAssertEqual(refreshes, 1, "A losing edit read still runs its pending photo refresh")
    }

    func testCancelledNewerPresentationReadsDoNotDropAnEditRefresh() async throws {
        let library = try PerformanceLibrary.Library()
        let model = PeopleTopicsModel(database: library.database)
        await model.reloadForPresentation()
        let startRevision = model.revision

        _ = model.perform { try $0.renamePerson(id: 2, to: "Fresh name after cancel") }
        let cancelled = (0..<4).map { _ -> Task<Void, Never> in
            let task = Task { await model.reloadForPresentation() }
            task.cancel()
            return task
        }
        for task in cancelled { await task.value }

        await waitUntil("the edit refresh still lands after newer presentation reads cancel") {
            model.people.first { $0.id == 2 }?.name == "Fresh name after cancel"
        }
        XCTAssertEqual(model.people.first { $0.id == 2 }?.name, "Fresh name after cancel")
        XCTAssertGreaterThan(model.revision, startRevision)
        XCTAssertEqual(model.people.filter { !$0.isSelf }.count, 150)
    }
}

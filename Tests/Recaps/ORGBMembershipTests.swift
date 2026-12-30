import XCTest
import GRDB
@testable import Recap

final class ORGBMembershipTests: XCTestCase {
    func testBulkUndoPreservesExistingAndUnrelatedMembershipAndOriginalTimestamps() throws {
        let f = try QueueFixture()
        let ids = try (0..<5).map { i in
            try f.conversation([("Card \(i)", t0 + Int64(i) * 3_600_000, t0 + Int64(i) * 3_600_000 + 10_000)])
        }
        var clock: Int64 = 10
        let store = CollectionsStore(database: f.database, now: { clock })
        let folder = try store.create(name: "Kitchen", adding: ids[0])
        let other = try store.create(name: "Book club", adding: ids[1])
        clock = 20
        let changed = try store.add(conversations: Set(ids.prefix(4)), to: folder)
        XCTAssertEqual(Set(changed.keys), Set(ids[1...3]))
        XCTAssertEqual(try store.members(collection: folder), Array(ids.prefix(4)))
        clock = 30
        try store.add(conversation: ids[4], to: folder)
        try store.undoMembership(changed, in: folder, added: true)
        XCTAssertEqual(try store.members(collection: folder), [ids[0], ids[4]])
        XCTAssertEqual(try store.members(collection: other), [ids[1]])
        let removed = try store.remove(conversations: Set(ids), from: folder)
        XCTAssertEqual(removed, [ids[0]: 10, ids[4]: 30])
        clock = 40
        try store.undoMembership(removed, in: folder, added: false)
        let original = try store.remove(conversations: Set(ids), from: folder)
        XCTAssertEqual(original, removed, "Remove Undo restores the original added_at values")
        // Duplicate adds have an empty undo payload and cannot erase an existing member.
        try store.add(conversation: ids[0], to: folder)
        let duplicate = try store.add(conversations: [ids[0]], to: folder)
        XCTAssertTrue(duplicate.isEmpty)
        try store.undoMembership(duplicate, in: folder, added: true)
        XCTAssertEqual(try store.members(collection: folder), [ids[0]])
    }
    func testBulkAddAndNewCollectionAreAtomicOnFailure() throws {
        let f = try QueueFixture(), store = CollectionsStore(database: f.database)
        let id = try f.conversation([("Card", t0, t0 + 10_000)])
        let folder = try store.create(name: "Kitchen")
        XCTAssertThrowsError(try store.add(conversations: [id, Int64.max], to: folder))
        XCTAssertEqual(try store.members(collection: folder), [])
        XCTAssertThrowsError(try store.create(name: "Roll back", adding: [id, Int64.max]))
        XCTAssertEqual(try store.list().map(\.name), ["Kitchen"])
        let (created, added) = try store.create(name: "New Collection", adding: [id])
        XCTAssertEqual(Set(added.keys), [id])
        try store.undoMembership(added, in: created, added: true)
        XCTAssertEqual(try store.members(collection: created), [])
        XCTAssertEqual(try store.list().count, 2, "Undo keeps the owner's new collection")
    }
    @MainActor func testModelReportsFailuresWithoutSuccessToastOrPartialMembership() throws {
        let f = try QueueFixture(), model = CollectionsModel(database: f.database, toasts: FixToasts())
        let id = try f.conversation([("Card", t0, t0 + 10_000)])
        let folderID = try model.store.create(name: "Kitchen"); model.reload()
        let folder = try XCTUnwrap(model.collections.first)
        XCTAssertFalse(model.add([id, Int64.max], to: folder))
        XCTAssertEqual(model.errorText, "Couldn’t save. Try again.")
        XCTAssertNil(model.toasts.current)
        XCTAssertEqual(try model.store.members(collection: folderID), [])
        XCTAssertFalse(model.create(name: " kitchen ", adding: [id]))
        XCTAssertEqual(model.errorText, "That name is already in use.")
        XCTAssertNil(model.toasts.current)
    }
}

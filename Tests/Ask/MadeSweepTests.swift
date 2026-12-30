import XCTest
import GRDB
@testable import Recap

/// R133 and the launch sweep (F3 step 5). Every removal here is the code that deletes a forgotten item's files.
final class MadeSweepTests: XCTestCase {
    private let fm = FileManager.default

    private func makeFolder(_ url: URL, files: [String] = ["file.bin"]) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        for name in files { try Data("x".utf8).write(to: url.appendingPathComponent(name)) }
    }
    private func rows(_ fixture: MadeFixture) throws -> [String] {
        try fixture.store.pendingPurges().map(\.path).sorted()
    }
    private func share(_ fixture: MadeFixture, _ uid: String) -> URL { fixture.temporary.appendingPathComponent("made-share/\(uid)", isDirectory: true) }

    func testPurgeRemovesBothFoldersAndClearsBothRows() throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        try makeFolder(fixture.folder(uid)); try makeFolder(share(fixture, uid))
        try fixture.store.delete(uid: uid)
        XCTAssertEqual(try rows(fixture).count, 2)
        XCTAssertTrue(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertFalse(fm.fileExists(atPath: fixture.folder(uid).path))
        XCTAssertFalse(fm.fileExists(atPath: share(fixture, uid).path))
        XCTAssertEqual(try rows(fixture), [])
    }

    func testPurgeLeavesTmpAndUnrowedShareCopiesAloneAndSweepRemovesThem() throws {
        let fixture = try MadeFixture()
        let other = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let gone = try fixture.add(.document, title: "Gone", spec: MadeFixture.simpleDocument)
        let name = try fixture.expectedName(other, .pdf)
        try makeFolder(fixture.folder(other), files: [name, name + ".tmp"])
        try makeFolder(share(fixture, "no-row"))
        try makeFolder(fixture.folder(gone))
        try fixture.store.delete(uid: gone)
        XCTAssertTrue(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertFalse(fm.fileExists(atPath: fixture.folder(gone).path))
        XCTAssertEqual(fixture.names(other), [name, name + ".tmp"], "purge touches no .tmp of another item")
        XCTAssertTrue(fm.fileExists(atPath: share(fixture, "no-row").path), "purge leaves a share copy that has no row")
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(fixture.names(other), [name], "sweep removes the .tmp and keeps the current file")
        XCTAssertFalse(fm.fileExists(atPath: share(fixture, "no-row").path))
    }

    /// Fix 2: the purge runs while the app runs, so it must not delete the purged item's own in-flight `.tmp`.
    /// The folder is deferred (row kept, result false); once the build has finished and launch cleanup has run,
    /// the purge completes.
    func testPurgeDefersTheDeletedItemsOwnInFlightTmp() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let name = try fixture.expectedName(uid, .pdf)
        let gate = MadeGate()
        var held = false
        let files = fixture.files(hook: { step in
            if step == .tempWritten, !held { held = true; await gate.hold() }
        })
        let build = Task { try await files.file(uid: uid, format: .pdf) }
        await gate.waitUntilReached()
        try fixture.store.delete(uid: uid)
        XCTAssertFalse(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertEqual(fixture.names(uid), [name + ".tmp"], "the held writer's .tmp survives the purge")
        XCTAssertTrue(try rows(fixture).contains("made/\(uid)/"), "the deferred folder keeps its row")
        await gate.release()
        do { _ = try await build.value; XCTFail("the build must notice its item is gone") }
        catch { XCTAssertEqual(error as? MadeFileError, .notFound) }
        // Launch cleanup, then the purge completes.
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(try rows(fixture), [])
        XCTAssertFalse(fm.fileExists(atPath: fixture.folder(uid).path))
    }

    /// An abandoned `.tmp` (a kill mid-write) in a purged folder waits for launch: purge defers, sweep clears it.
    func testAbandonedTmpInAPurgedFolderWaitsForLaunch() throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let name = try fixture.expectedName(uid, .pdf)
        try makeFolder(fixture.folder(uid), files: [name, name + ".tmp"])
        try fixture.store.delete(uid: uid)
        XCTAssertFalse(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertEqual(fixture.names(uid), [name, name + ".tmp"], "a deferred folder is left untouched")
        XCTAssertTrue(try rows(fixture).contains("made/\(uid)/"))
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(try rows(fixture), [])
        XCTAssertFalse(fm.fileExists(atPath: fixture.folder(uid).path))
    }

    func testRowForMissingFolderIsCleared() throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        try fixture.store.delete(uid: uid)
        XCTAssertTrue(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertEqual(try rows(fixture), [])
    }

    func testMalformedPathsAreLeftAloneAndFail() throws {
        let fixture = try MadeFixture()
        let outside = fixture.root.appendingPathComponent("x")
        try makeFolder(outside)
        let bad = ["made/../x/", "made/a/b/", "other/", "made/", "made//", "tmp/made-share/../x/", "made/a", "tmp/other/a/"]
        try fixture.database.queue.write { db in
            for path in bad { try db.execute(sql: "INSERT INTO made_purge(path,requested_at) VALUES(?,1)", arguments: [path]) }
        }
        XCTAssertFalse(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertEqual(try rows(fixture), bad.sorted(), "no malformed row is cleared")
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("file.bin").path))
    }

    func testEnumerationErrorKeepsRowAndFails() throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        try makeFolder(fixture.folder(uid))
        try fixture.store.delete(uid: uid)
        let original = ProcessingForget.listDirectory
        defer { ProcessingForget.listDirectory = original }
        ProcessingForget.listDirectory = { _ in throw POSIXError(.EIO) }
        XCTAssertFalse(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertTrue(try rows(fixture).contains("made/\(uid)/"), "the row stays")
        XCTAssertTrue(fm.fileExists(atPath: fixture.folder(uid).path))
        ProcessingForget.listDirectory = original
        XCTAssertTrue(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertEqual(try rows(fixture), [])
    }

    func testMadeThatIsASymlinkIsNeverListedOrRemovedThrough() throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString)
        defer { try? fm.removeItem(at: outside) }
        try makeFolder(outside.appendingPathComponent(uid))                   // would be made/<uid>
        try makeFolder(outside.appendingPathComponent("stranger"))           // would be swept as a no-row folder
        try fm.createSymbolicLink(at: fixture.root.appendingPathComponent("made"), withDestinationURL: outside)
        try fixture.store.delete(uid: uid)

        var listed: [URL] = []
        let original = ProcessingForget.listDirectory
        defer { ProcessingForget.listDirectory = original }
        ProcessingForget.listDirectory = { url in listed.append(url); return try original(url) }

        XCTAssertFalse(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertFalse(fixture.sweep())
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent(uid + "/file.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("stranger/file.bin").path))
        XCTAssertTrue(listed.allSatisfy { !$0.path.contains("/made") && !$0.path.contains(outside.lastPathComponent) }, "nothing under the link was listed: \(listed)")
        XCTAssertTrue(try rows(fixture).contains("made/\(uid)/"))
    }

    func testMadeShareThatIsASymlinkIsNeverFollowed() throws {
        let fixture = try MadeFixture()
        let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString)
        defer { try? fm.removeItem(at: outside) }
        try makeFolder(outside.appendingPathComponent("a"))
        try fm.createSymbolicLink(at: fixture.temporary.appendingPathComponent("made-share"), withDestinationURL: outside)
        XCTAssertFalse(fixture.sweep())
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("a/file.bin").path))
    }

    func testLinkInsideUIDFolderIsRemovedAsALinkAndItsTargetSurvives() throws {
        let fixture = try MadeFixture()
        let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString)
        defer { try? fm.removeItem(at: outside) }
        try makeFolder(outside)
        // A purged folder with a link inside it.
        let gone = try fixture.add(.document, title: "Gone", spec: MadeFixture.simpleDocument)
        try makeFolder(fixture.folder(gone))
        try fm.createSymbolicLink(at: fixture.folder(gone).appendingPathComponent("link"), withDestinationURL: outside)
        try fixture.store.delete(uid: gone)
        XCTAssertTrue(MadeSweep.purge(root: fixture.root, temporaryDirectory: fixture.temporary, database: fixture.database))
        XCTAssertFalse(fm.fileExists(atPath: fixture.folder(gone).path))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("file.bin").path), "the link's target survives")
        // A kept folder with a link and a link named like the current file.
        let kept = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let name = try fixture.expectedName(kept, .pdf)
        try makeFolder(fixture.folder(kept), files: [])
        try fm.createSymbolicLink(at: fixture.folder(kept).appendingPathComponent(name), withDestinationURL: outside)
        try fm.createSymbolicLink(at: fixture.folder(kept).appendingPathComponent("extra"), withDestinationURL: outside)
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(fixture.names(kept), [], "a link is never a current file")
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("file.bin").path))
        // A uid folder that is itself a link.
        let linked = try fixture.add(.document, title: "Linked", spec: MadeFixture.simpleDocument)
        try fm.createSymbolicLink(at: fixture.folder(linked), withDestinationURL: outside)
        XCTAssertTrue(fixture.sweep())
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: fixture.folder(linked).path))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("file.bin").path))
    }

    func testFailedDatabaseReadDeletesNothingInMade() throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let name = try fixture.expectedName(uid, .pdf)
        try makeFolder(fixture.folder(uid), files: [name])
        try makeFolder(fixture.folder("stranger"))
        try fixture.database.queue.write { try $0.execute(sql: "ALTER TABLE made_item RENAME TO made_item_unreadable") }
        XCTAssertFalse(fixture.sweep())
        XCTAssertEqual(fixture.names(uid), [name])
        XCTAssertEqual(fixture.names("stranger"), ["file.bin"], "a failed read must never look like no rows")
    }

    /// Directories with no row, unsafe names, strays, stale hashes and formats not offered (flow 4 step 4).
    func testSweepHandlesEveryKindOfLeftover() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let files = fixture.files()
        let current = try await files.file(uid: uid, format: .pdf)
        let folder = fixture.folder(uid)
        for name in ["pdf-0000000000000000-r1.pdf", "csv-1111111111111111-r1.csv", "pdf-\(current.lastPathComponent.split(separator: "-")[1])-r0.pdf", "notes.txt"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        try makeFolder(fixture.folder("ghost-uid"))                          // a uid with no row
        try makeFolder(fixture.root.appendingPathComponent("made/not a safe uid!"))
        try makeFolder(fixture.root.appendingPathComponent("made/.hidden"))
        try Data("x".utf8).write(to: fixture.root.appendingPathComponent("made/stray.txt"))
        try Data("x".utf8).write(to: fixture.root.appendingPathComponent("made/\(uid)x"))
        try makeFolder(share(fixture, "a")); try Data("x".utf8).write(to: fixture.temporary.appendingPathComponent("made-share/loose.pdf"))
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(fixture.names(uid), [current.lastPathComponent], "only the current file survives")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("made").path), [uid])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fixture.temporary.appendingPathComponent("made-share").path), [])
        XCTAssertEqual(try Data(contentsOf: current).prefix(4), Data("%PDF".utf8))
    }

    /// A renderer bump makes the old name stale at launch.
    func testSweepRemovesFilesOfAnOlderRendererVersion() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let old = try await fixture.files().file(uid: uid, format: .pdf)
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(fixture.names(uid), [old.lastPathComponent])
        XCTAssertTrue(fixture.sweep(versions: MadeRendererVersions.current.setting(2, .document, .pdf)))
        XCTAssertEqual(fixture.names(uid), [])
    }
}

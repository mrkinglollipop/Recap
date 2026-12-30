import XCTest
import GRDB
@testable import Recap

/// The after-commit cleanup (R31, R51 f, R62 a), the launch marker (decision 9), the transport's
/// re-read and purge (decision 11) and the rewriter after a forget (R17).
final class ForgetCleanupTests: ForgetTestCase {
    var marker: (ForgetFixture) -> URL = { $0.root.appendingPathComponent(ProcessingForget.markerName) }

    func aThenB(_ f: ForgetFixture) throws -> (a: Int64, b: Int64) {
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(title: "ALPHAMARK title", gist: "ALPHAMARK gist", items: [XItem(text: "alpha item")]))
        return (a, try f.conversation([("bravo words", at(300), at(310))]))
    }

    // MARK: - R31

    /// Catches a kill between commit and cleanup leaving a dependent job's upload file for good:
    /// the job stays marked and the marker stays; launch (`RecapStorage.init`) runs the cleanup,
    /// which keeps the mark of a job still `sending` (a stale row of the killed process), and
    /// `recover` then stops that job and deletes its file.
    func testKillAfterCommitLeavesTheJobMarkedAndLaunchAndRecoverFinishIt() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        let job = try XCTUnwrap(try f.desired(b).first)
        _ = try f.queue.writeUpload(try f.prepare(job))
        XCTAssertEqual(f.uploadFiles(), [job.key + ".json"])
        f.afterCommit = { cleanup in if cleanup { throw SimulatedKill() } }
        do { try await f.forget(at(0), at(10)); XCTFail("killed") } catch is SimulatedKill {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker(f).path))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1)
        XCTAssertEqual(f.uploadFiles(), [job.key + ".json"])

        try f.relaunch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker(f).path), "launch ran the cleanup")
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1, "a `sending` job keeps its mark")
        XCTAssertEqual(f.uploadFiles(), [job.key + ".json"])
        try f.queue.recover()
        XCTAssertEqual(try f.value("SELECT state FROM job WHERE id=?", [job.id]) as String?, "superseded")
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 0)
        XCTAssertEqual(f.uploadFiles(), [])
    }

    /// Decision 11's race. Catches an upload started for a job a forget made obsolete after
    /// `prepare`: the forget commits at the `.fileWritten` hook (the transaction called
    /// synchronously on the transport's actor), and no upload of that job is made; the next
    /// request holds no word of A.
    func testForgetAtTheFileWrittenHookStartsNoUpload() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        let original = try XCTUnwrap(try f.desired(b).first)
        let http = FakeProcessingHTTP { _, _ in (xai(extraction(title: "Bravo", items: [])), 200, [:]) }
        let transport = f.transport(http, maxLive: 1)
        let fired = Flag()
        await transport.setHook { step in
            if case .fileWritten(let id) = step, id == original.id, !fired.value {
                fired.value = true
                try f.commit(at(0), at(10))
            }
        }
        try await transport.run()
        XCTAssertTrue(fired.value)
        XCTAssertEqual(try f.value("SELECT state FROM job WHERE id=?", [original.id]) as String?, "superseded")
        XCTAssertEqual(try f.rows("SELECT outcome FROM job_attempt WHERE job_id=?", [original.id]).map { $0["outcome"] as String? }, ["unknown"])
        XCTAssertEqual(http.uploads.count, 1, "only B's new request was sent")
        XCTAssertFalse(input(of: http.uploads[0].body).contains("ALPHAMARK"))
        XCTAssertFalse(f.uploadFiles().contains(original.key + ".json"))
    }

    /// P6 gap 3 (decision 11). Catches a mark cleared while its job is still `sending` or its file
    /// still exists: `recover` (through `cleanupUploads`) purges a marked queued job's file and
    /// clears its mark; the static purge keeps a `sending` job's file and mark.
    func testPurgeMarkedRunsAtRecoverAndSparesSendingJobs() throws {
        let f = try ForgetFixture()
        let b = try f.conversation([("bravo words", at(300), at(310))])
        let job = try XCTUnwrap(try f.desired(b).first)
        let prepared = try f.prepare(job)
        _ = try f.queue.writeUpload(prepared)
        try f.write { try $0.execute(sql: "UPDATE job SET purge_files=1 WHERE id=?", arguments: [job.id]) }
        try ProcessingQueue.purgeMarked(database: f.database, uploads: f.uploads)
        XCTAssertEqual(f.uploadFiles(), [job.key + ".json"], "a sending job's file stays")
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1)

        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)
        try f.write { try $0.execute(sql: "UPDATE job SET purge_files=1 WHERE id=?", arguments: [job.id]) }
        try Data("{}".utf8).write(to: f.uploads.appendingPathComponent(job.key + ".json"))
        try f.makeQueue().recover()
        XCTAssertEqual(f.uploadFiles(), [])
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 0)
    }

    // MARK: - R51 f, R62 a

    func placeTemporaryFiles(_ f: ForgetFixture) throws -> [URL] {
        let files = [
            f.tmp.appendingPathComponent("batch/recap-one.jsonl"),
            f.root.appendingPathComponent("archive/outbox/snapshot.tmp.sqlite"),
            f.root.appendingPathComponent("archive/restore/previous/recap.sqlite"),
            f.root.appendingPathComponent("archive/restore/previous/recap.sqlite-wal"),
            f.root.appendingPathComponent("archive/restore/previous/recap.sqlite-shm"),
            f.root.appendingPathComponent("archive/restore/staged.sqlite"),
            f.root.appendingPathComponent("archive/restore/pending"),
        ]
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ALPHAMARK".utf8).write(to: file)
        }
        return files
    }

    /// Catches a temporary copy of forgotten text outliving the commit: the batch upload file, the
    /// outbox snapshot, the restore copies with their logs and a staged copy with its marker are
    /// gone after the forget, and after a kill before the cleanup they are gone at the next launch.
    func testTemporaryAndArchiveFilesAreDeletedAfterCommitAndAtLaunch() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        var files = try placeTemporaryFiles(f)
        try await f.forget(at(0), at(5))
        for file in files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.path) }

        files = try placeTemporaryFiles(f)
        f.afterCommit = { cleanup in if cleanup { throw SimulatedKill() } }
        do { try await f.forget(at(5), at(10)); XCTFail("killed") } catch is SimulatedKill {}
        for file in files { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.path) }
        try f.relaunch()
        for file in files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker(f).path))
    }

    /// Fix round 2. Catches an enumeration error read as an empty directory: the cleanup would
    /// report success and the checkpoint would remove the marker while `tmp/batch/` still held
    /// forgotten text. With the listing failing, the forget reports `cleanedUp == false`, the file
    /// and the marker stay; the next launch (listing working again) deletes both.
    func testAnEnumerationErrorKeepsTheMarkerAndLaunchFinishes() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        let files = try placeTemporaryFiles(f)
        let original = ProcessingForget.listDirectory
        defer { ProcessingForget.listDirectory = original }
        ProcessingForget.listDirectory = { url in
            if url.lastPathComponent == "batch" { throw CocoaError(.fileReadNoPermission) }
            return try original(url)
        }
        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path), "the batch file could not be listed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker(f).path), "the marker stays for launch")

        ProcessingForget.listDirectory = original
        try f.relaunch()
        for file in files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker(f).path))
    }

    /// Fix round 3. Catches `fileExists == false` read as "missing". Foundation answers false when
    /// the parent cannot be searched, so the cleanup would report success and drop the marker with
    /// the forgotten text still on disk. Here the folder exists but its parent is mode 000: the
    /// forget must report `cleanedUp == false` and keep the marker, and after access is restored a
    /// relaunch finishes the job. The precondition proves `fileExists` really is blind in this state.
    private func assertAnInaccessibleParentKeepsTheMarker(parent: (ForgetFixture) -> URL, probe: (ForgetFixture) -> URL) async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        _ = try placeTemporaryFiles(f)
        let manager = FileManager.default
        let parent = parent(f), probe = probe(f)
        XCTAssertTrue(manager.fileExists(atPath: probe.path), "precondition: the file is there")
        var restored = false
        // Fix 4: `restored` is set only once the permissions are back; a failure is reported and the deferred call retries.
        func restore() {
            guard !restored else { return }
            do { try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path); restored = true }
            catch { XCTFail("could not restore access to \(parent.path): \(error)") }
        }
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        defer { restore() }
        XCTAssertFalse(manager.fileExists(atPath: probe.path), "precondition: fileExists cannot see through the parent")

        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp, "the files could not be reached")
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path), "the marker stays")

        restore()
        XCTAssertTrue(manager.fileExists(atPath: probe.path), "still there until launch")
        try f.relaunch()
        XCTAssertFalse(manager.fileExists(atPath: probe.path), "launch finished the cleanup")
        XCTAssertFalse(manager.fileExists(atPath: marker(f).path))
    }
    func testAnInaccessibleParentOfTheBatchFolderKeepsTheMarker() async throws {
        try await assertAnInaccessibleParentKeepsTheMarker(parent: { $0.tmp }, probe: { $0.tmp.appendingPathComponent("batch/recap-one.jsonl") })
    }
    func testAnInaccessibleParentOfTheArchiveFilesKeepsTheMarker() async throws {
        try await assertAnInaccessibleParentKeepsTheMarker(parent: { $0.root.appendingPathComponent("archive") },
                                                           probe: { $0.root.appendingPathComponent("archive/restore/staged.sqlite") })
    }

    // MARK: - Fix 4 (R133)

    /// The folder outside the data root that a link points to. It holds `files`, and the test checks
    /// they survive.
    private func outsideFolder(_ f: ForgetFixture, files: [String]) throws -> (folder: URL, files: [URL]) {
        let folder = f.root.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        var urls: [URL] = []
        for name in files {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("OUTSIDEMARK".utf8).write(to: url)
            urls.append(url)
        }
        return (folder, urls)
    }
    /// Replaces `link` (a folder under `base`, made by `placeTemporaryFiles`) with a link to `target`.
    private func replaceWithLink(_ link: URL, to target: URL) throws {
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    }

    /// R133. Catches a cleanup that follows a link component. `component` (under `base`) is a link to
    /// a folder outside the root, which holds a file of the same name as one the cleanup deletes. The
    /// cleanup must fail, keep the marker and leave the outside file; a relaunch fails the same way;
    /// once the link is gone, the next launch finishes.
    private func assertALinkedComponentIsNotFollowed(base: (ForgetFixture) -> URL, component: String, outsideFile: String) async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        _ = try placeTemporaryFiles(f)
        let manager = FileManager.default
        // Foundation's URL listing may itself refuse a linked folder, which would hide a missing check.
        // This lister follows links the way a path-based listing does, so only the R133 check protects.
        let original = ProcessingForget.listDirectory
        defer { ProcessingForget.listDirectory = original }
        ProcessingForget.listDirectory = { url in try FileManager.default.contentsOfDirectory(atPath: url.path).map { url.appendingPathComponent($0) } }
        let outside = try outsideFolder(f, files: [outsideFile])
        let link = base(f).appendingPathComponent(component)
        try replaceWithLink(link, to: outside.folder)
        XCTAssertTrue(manager.fileExists(atPath: link.appendingPathComponent(outsideFile).path), "precondition: the link leads to the outside file")

        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp, "a path through a link is unsafe")
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path), "the marker stays")
        XCTAssertTrue(manager.fileExists(atPath: outside.files[0].path), "nothing outside the root is touched")

        try f.relaunch()
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path), "launch fails the same way")
        XCTAssertTrue(manager.fileExists(atPath: outside.files[0].path))

        try manager.removeItem(at: link)
        try f.relaunch()
        XCTAssertFalse(manager.fileExists(atPath: marker(f).path), "without the link, launch finishes")
        XCTAssertTrue(manager.fileExists(atPath: outside.files[0].path), "and the outside file is still there")
    }
    func testALinkedParentOfAnArchiveFileIsNotFollowed() async throws {
        try await assertALinkedComponentIsNotFollowed(base: { $0.root }, component: "archive/outbox", outsideFile: "snapshot.tmp.sqlite")
    }
    func testALinkedArchiveFolderIsNotFollowed() async throws {
        try await assertALinkedComponentIsNotFollowed(base: { $0.root }, component: "archive", outsideFile: "outbox/snapshot.tmp.sqlite")
    }
    func testALinkedBatchFolderIsNotFollowed() async throws {
        try await assertALinkedComponentIsNotFollowed(base: { $0.tmp }, component: "batch", outsideFile: "recap-one.jsonl")
    }

    // MARK: - Fix 5 (R133 covers the base folders too)

    /// Moves `folder` to a sibling of the fixture's folders and leaves a link to it where it was. The
    /// link's destination is outside the base folder, as an attacker's redirect would be.
    private func linkAway(_ f: ForgetFixture, _ folder: URL) throws -> URL {
        let moved = f.root.deletingLastPathComponent().appendingPathComponent("outside-" + folder.lastPathComponent, isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        return moved
    }
    /// Takes the link away and puts the folder back.
    private func restoreFolder(_ folder: URL, from moved: URL) throws {
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
    }

    /// Fix 5. Catches a base that is a link passing validation: `tmp` is a link to a folder holding its
    /// own `batch`. Nothing in it may be removed, the cleanup fails and the marker stays, at the forget
    /// and at launch; with the folder back, the next launch finishes.
    func testALinkedTemporaryFolderIsNotFollowedByTheBatchCleanup() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        _ = try placeTemporaryFiles(f)
        let manager = FileManager.default
        let moved = try linkAway(f, f.tmp)
        let outsideBatch = moved.appendingPathComponent("batch/recap-one.jsonl")
        XCTAssertTrue(manager.fileExists(atPath: f.tmp.appendingPathComponent("batch/recap-one.jsonl").path), "precondition: the link leads to the batch file")

        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp, "a linked base is unsafe")
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path), "the marker stays")
        XCTAssertTrue(manager.fileExists(atPath: outsideBatch.path), "nothing outside is touched")

        try f.relaunch()
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path), "launch fails the same way")
        XCTAssertTrue(manager.fileExists(atPath: outsideBatch.path))

        try restoreFolder(f.tmp, from: moved)
        try f.relaunch()
        XCTAssertFalse(manager.fileExists(atPath: marker(f).path), "with the folder back, launch finishes")
        XCTAssertFalse(manager.fileExists(atPath: f.tmp.appendingPathComponent("batch/recap-one.jsonl").path))
    }

    /// Fix 5. The same for a purge: the marked job's upload file is in `tmp/processing`, and `tmp` is
    /// a link. The file survives, the mark stays, the cleanup fails; with the folder back, launch
    /// removes the file and clears the mark.
    func testALinkedTemporaryFolderIsNotFollowedByThePurge() async throws {
        let f = try ForgetFixture()
        let b = try f.conversation([("bravo words", at(300), at(310))])
        let job = try XCTUnwrap(try f.desired(b).first)
        let prepared = try f.prepare(job)
        _ = try f.queue.writeUpload(prepared)
        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)   // queued again: not `sending`
        try f.write { try $0.execute(sql: "UPDATE job SET purge_files=1 WHERE id=?", arguments: [job.id]) }
        let manager = FileManager.default
        let name = job.key + ".json"
        XCTAssertTrue(manager.fileExists(atPath: f.uploads.appendingPathComponent(name).path), "precondition: the upload file is there")
        let moved = try linkAway(f, f.tmp)
        let outsideUpload = moved.appendingPathComponent("processing").appendingPathComponent(name)
        XCTAssertTrue(manager.fileExists(atPath: outsideUpload.path))

        XCTAssertThrowsError(try ProcessingQueue.purgeMarked(database: f.database, uploads: f.uploads, below: f.tmp))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1)
        XCTAssertTrue(manager.fileExists(atPath: outsideUpload.path), "the purge did not follow the link")
        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp)
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1)
        XCTAssertTrue(manager.fileExists(atPath: outsideUpload.path))

        try restoreFolder(f.tmp, from: moved)
        try f.relaunch()
        XCTAssertFalse(manager.fileExists(atPath: f.uploads.appendingPathComponent(name).path))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 0)
        XCTAssertFalse(manager.fileExists(atPath: marker(f).path))
    }

    /// Fix 5. The storage root is a link: its `archive` files are reached through it, so the cleanup
    /// must fail, keep the marker and leave them; with the folder back, launch finishes.
    func testALinkedStorageRootIsNotFollowedByTheArchiveCleanup() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        _ = try placeTemporaryFiles(f)
        let manager = FileManager.default
        let moved = try linkAway(f, f.root)
        let outside = ["archive/outbox/snapshot.tmp.sqlite", "archive/restore/staged.sqlite", "archive/restore/pending"].map { moved.appendingPathComponent($0) }
        let marker = moved.appendingPathComponent(ProcessingForget.markerName)

        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp, "a linked root is unsafe")
        XCTAssertTrue(manager.fileExists(atPath: marker.path), "the marker stays")
        for file in outside { XCTAssertTrue(manager.fileExists(atPath: file.path), file.lastPathComponent) }

        try f.relaunch()
        XCTAssertTrue(manager.fileExists(atPath: marker.path), "launch fails the same way")
        for file in outside { XCTAssertTrue(manager.fileExists(atPath: file.path), file.lastPathComponent) }

        try restoreFolder(f.root, from: moved)
        try f.relaunch()
        XCTAssertFalse(manager.fileExists(atPath: self.marker(f).path), "with the folder back, launch finishes")
        XCTAssertFalse(manager.fileExists(atPath: f.root.appendingPathComponent("archive/outbox/snapshot.tmp.sqlite").path))
        XCTAssertFalse(manager.fileExists(atPath: f.root.appendingPathComponent("archive/restore/staged.sqlite").path))
    }

    /// R133. A final item that is itself a link is removed as a link: the link goes, the file it
    /// pointed to stays, and the cleanup succeeds.
    func testAFinalLinkIsRemovedAsALink() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        _ = try placeTemporaryFiles(f)
        let manager = FileManager.default
        let outside = try outsideFolder(f, files: ["target.sqlite", "restore/kept.sqlite"])
        let snapshot = f.root.appendingPathComponent("archive/outbox/snapshot.tmp.sqlite")
        let restore = f.root.appendingPathComponent("archive/restore")
        try manager.removeItem(at: snapshot); try manager.createSymbolicLink(at: snapshot, withDestinationURL: outside.files[0])
        try replaceWithLink(restore, to: outside.folder.appendingPathComponent("restore"))

        let result = try await f.forget(at(0), at(10))
        XCTAssertTrue(result.cleanedUp)
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: snapshot.path), "the link is gone")
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: restore.path), "the folder link is gone")
        XCTAssertTrue(manager.fileExists(atPath: outside.files[0].path)); XCTAssertTrue(manager.fileExists(atPath: outside.files[1].path))
        XCTAssertFalse(manager.fileExists(atPath: marker(f).path))
    }

    /// Fix 4. Catches a `purge_files` mark cleared because `fileExists` was false. The job's upload
    /// file is in `tmp/processing`, whose parent is mode 000: the file cannot be reached, so the mark
    /// stays, the cleanup fails and the marker stays; after access is restored a relaunch removes the
    /// file and clears the mark.
    func testAPurgeThroughAnInaccessibleParentKeepsTheMark() async throws {
        let f = try ForgetFixture()
        let b = try f.conversation([("bravo words", at(300), at(310))])
        let job = try XCTUnwrap(try f.desired(b).first)
        let prepared = try f.prepare(job)
        _ = try f.queue.writeUpload(prepared)
        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)   // queued again: not `sending`
        try f.write { try $0.execute(sql: "UPDATE job SET purge_files=1 WHERE id=?", arguments: [job.id]) }
        let manager = FileManager.default
        let file = f.uploads.appendingPathComponent(job.key + ".json")
        XCTAssertTrue(manager.fileExists(atPath: file.path), "precondition: the upload file is there")
        var restored = false
        func restore() {
            guard !restored else { return }
            do { try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.tmp.path); restored = true }
            catch { XCTFail("could not restore access to \(f.tmp.path): \(error)") }
        }
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.tmp.path)
        defer { restore() }

        XCTAssertThrowsError(try ProcessingQueue.purgeMarked(database: f.database, uploads: f.uploads, below: f.tmp))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1, "the file could not be reached")
        let result = try await f.forget(at(0), at(10))
        XCTAssertFalse(result.cleanedUp)
        XCTAssertTrue(manager.fileExists(atPath: marker(f).path))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 1)

        restore()
        XCTAssertTrue(manager.fileExists(atPath: file.path), "still there until launch")
        try f.relaunch()
        XCTAssertFalse(manager.fileExists(atPath: file.path))
        XCTAssertEqual(try f.value("SELECT purge_files FROM job WHERE id=?", [job.id]) as Int?, 0)
        XCTAssertFalse(manager.fileExists(atPath: marker(f).path))
    }

    /// Fix round 2. Catches the opposite mistake: a missing directory is empty, not an error.
    func testMissingDirectoriesDoNotFailTheCleanup() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.tmp.appendingPathComponent("batch").path))
        let result = try await f.forget(at(0), at(10))
        XCTAssertTrue(result.cleanedUp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker(f).path))
    }

    /// Decision 10. Catches a tick that carries data or is never posted: one post per forget, no `userInfo`.
    func testDidCommitIsPostedWithNoUserInfo() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        let posted = Box<[Notification]>([])
        let token = NotificationCenter.default.addObserver(forName: ProcessingForget.didCommit, object: nil, queue: nil) { posted.value.append($0) }
        defer { NotificationCenter.default.removeObserver(token) }
        try await f.forget(at(0), at(10))
        XCTAssertEqual(posted.value.count, 1)
        XCTAssertNil(posted.value.first?.userInfo)
    }

    /// Decision 12. Catches a checkpoint inside a transaction (it would fail) or a missing result:
    /// the forget reports a completed, truncated WAL checkpoint.
    func testForgetReportsTheCheckpointRow() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        let result = try await f.forget(at(0), at(10))
        XCTAssertEqual(f.database.openReport.journalMode, "wal")
        XCTAssertEqual(result.checkpoint, RecapDatabase.Checkpoint(busy: 0, log: 0, checkpointed: 0))
        XCTAssertEqual(f.database.openReport.checkpoint, RecapDatabase.Checkpoint(busy: 0, log: 0, checkpointed: 0))
    }

    // MARK: - R17

    /// Catches a forget whose audio is never rewritten: after a forget on a closed local segment
    /// and a rewriter drain, the file's frames inside the range are silence (R63), with every
    /// physical frame and its time kept.
    func testForgetOnAClosedLocalSegmentSilencesItsFrames() async throws {
        let f = try ForgetFixture(rewriteAfterCommit: true)
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0), packet = data.subdata(in: 2..<(2 + Int(size)))
        let capture = try CaptureStore(directory: f.root)
        for i in 0..<5 { try capture.append(CapturedFrame(arrivalUnixMilliseconds: 100_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        try capture.close()
        let url = try XCTUnwrap(capture.segmentURLs().first)
        try f.repository.register(url: url)
        try f.repository.commit(segment: 1, frameCount: 5, results: [])
        try f.repository.finish(segment: 1, consumedFileSize: UInt64(try Data(contentsOf: url).count))

        try await f.forgetter().forget(ranges: [ForgetRange(segmentID: 1, start: 100_020, end: 100_060)])
        f.repository.rewriter.waitForIdle()
        try f.repository.rewriter.drain()

        let reader = try CaptureFileReader(url: url)
        var frames: [CapturedFrame] = []
        while let frame = try reader.next() { frames.append(frame) }
        XCTAssertEqual(frames.map(\.packetID), [0, 1, 2, 3, 4])
        XCTAssertEqual(frames.map(\.arrivalUnixMilliseconds), [100_000, 100_020, 100_040, 100_060, 100_080])
        XCTAssertEqual(frames[1].opus, CaptureSilence.packet); XCTAssertEqual(frames[2].opus, CaptureSilence.packet)
        XCTAssertEqual(frames[0].opus, packet); XCTAssertEqual(frames[4].opus, packet)
        XCTAssertEqual(try f.value("SELECT local_audio FROM forgotten_range") as String?, "removed")
    }

    /// Catches forgotten words living on in the audio a restore moved aside: the restored database
    /// has no path to the file, so the per-segment rewrite never reaches it. After a forget, the
    /// moved copy's frames inside the range are silence, every other frame keeps its sound, and a
    /// second cleanup leaves the file untouched.
    func testForgetSilencesTheRangeInAudioARestoreMovedAside() async throws {
        let f = try ForgetFixture(rewriteAfterCommit: true)
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0), packet = data.subdata(in: 2..<(2 + Int(size)))
        let capture = try CaptureStore(directory: f.root)
        for i in 0..<5 { try capture.append(CapturedFrame(arrivalUnixMilliseconds: 100_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        try capture.close()
        let url = try XCTUnwrap(capture.segmentURLs().first)
        try f.repository.register(url: url)
        try f.repository.commit(segment: 1, frameCount: 5, results: [])
        try f.repository.finish(segment: 1, consumedFileSize: UInt64(try Data(contentsOf: url).count))
        // What a restore cutover leaves: the file moved aside, the segment with no audio path.
        let folder = f.root.appendingPathComponent(ProcessingForget.quarantineFolder + "/0123456789abcdef/live", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let moved = folder.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: moved)
        try f.write { try $0.execute(sql: "UPDATE segment SET audio_path=NULL") }
        // An outside import's moved-aside copy at the same times: another lane, never silenced.
        let importFolder = f.root.appendingPathComponent(ProcessingForget.quarantineFolder + "/0123456789abcdef/external/import-1", isDirectory: true)
        try FileManager.default.createDirectory(at: importFolder, withIntermediateDirectories: true)
        let importCopy = importFolder.appendingPathComponent("clip.opuslog")
        try FileManager.default.copyItem(at: moved, to: importCopy)
        let importBytes = try Data(contentsOf: importCopy)

        let result = try await f.forgetter().forget(ranges: [ForgetRange(segmentID: 1, start: 100_020, end: 100_060)])
        f.repository.rewriter.waitForIdle()
        try f.repository.rewriter.drain()
        XCTAssertTrue(result.cleanedUp)

        let reader = try CaptureFileReader(url: moved)
        var frames: [CapturedFrame] = []
        while let frame = try reader.next() { frames.append(frame) }
        XCTAssertEqual(frames.map(\.packetID), [0, 1, 2, 3, 4])
        XCTAssertEqual(frames.map(\.arrivalUnixMilliseconds), [100_000, 100_020, 100_040, 100_060, 100_080])
        XCTAssertEqual(frames[1].opus, CaptureSilence.packet); XCTAssertEqual(frames[2].opus, CaptureSilence.packet)
        XCTAssertEqual(frames[0].opus, packet); XCTAssertEqual(frames[3].opus, packet); XCTAssertEqual(frames[4].opus, packet)
        func modified() throws -> Date? { try URL(fileURLWithPath: moved.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let before = try modified()
        let bytes = try Data(contentsOf: moved)
        XCTAssertTrue(ProcessingForget.cleanupFiles(root: f.root, database: f.database, temporaryDirectory: f.tmp))
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
        XCTAssertEqual(try modified(), before, "nothing left to silence")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [moved.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: importCopy), importBytes, "an import's copy is not in Forget's lane")
    }
}

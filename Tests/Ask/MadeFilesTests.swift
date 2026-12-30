import XCTest
import CryptoKit
import GRDB
import QuickLook
@testable import Recap

final class MadeFilesTests: XCTestCase {
    private let fm = FileManager.default

    // MARK: Names

    /// The name equals `fileName(...)`, and the hash equals an independent computation over decision 2's bytes.
    func testFileNameCarriesHashAndRendererVersion() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, title: "Deck plan", spec: MadeFixture.simpleDocument)
        let url = try await fixture.files().file(uid: uid, format: .pdf)
        XCTAssertEqual(url.lastPathComponent, MadeFiles.fileName(title: "Deck plan", spec: MadeFixture.simpleDocument, format: .pdf, version: 1))
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, uid)
        XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "made")

        func independentHash(_ title: String, _ spec: String) -> String {
            var bytes = Data()
            var length = UInt64(title.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: Array(title.utf8)); bytes.append(contentsOf: Array(spec.utf8))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined().prefix(16).description
        }
        XCTAssertEqual(url.lastPathComponent, "pdf-\(independentHash("Deck plan", MadeFixture.simpleDocument))-r1.pdf")
        // Pinned from a separate computation (Python hashlib), so a change of the rule shows up here.
        XCTAssertEqual(url.lastPathComponent, "pdf-21b8cb9de3ba24ee-r1.pdf")
        XCTAssertEqual(MadeFiles.fileName(title: "Plan é 日本", spec: MadeFixture.simpleDocument, format: .pdf, version: 3), "pdf-28d30e0a0b190cd4-r3.pdf")
        // The length prefix keeps two splits of the same bytes apart.
        XCTAssertNotEqual(MadeFiles.fileName(title: "ab", spec: "c", format: .pdf, version: 1), MadeFiles.fileName(title: "a", spec: "bc", format: .pdf, version: 1))
    }

    func testFormatsTable() {
        XCTAssertEqual(MadeFormat.formats(for: .document), [.pdf, .docx])
        XCTAssertEqual(MadeFormat.formats(for: .sheet), [.xlsx, .csv])
        XCTAssertEqual(MadeFormat.formats(for: .chart), [.png, .pdf])
        XCTAssertEqual(MadeFormat.formats(for: .diagram), [.png, .pdf, .mmd])
    }

    // MARK: Rebuilds

    func testRenameWritesNewNameAndDeletesOld() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let files = fixture.files()
        let first = try await files.file(uid: uid, format: .pdf)
        XCTAssertTrue(try fixture.store.rename(uid: uid, title: "Renamed plan"))
        let second = try await files.file(uid: uid, format: .pdf)
        XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertEqual(second.lastPathComponent, try fixture.expectedName(uid, .pdf))
        XCTAssertEqual(fixture.names(uid), [second.lastPathComponent])
    }

    func testRendererVersionBumpRebuildsToR2() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let first = try await fixture.files().file(uid: uid, format: .pdf)
        XCTAssertTrue(first.lastPathComponent.hasSuffix("-r1.pdf"))
        let bumped = MadeRendererVersions.current.setting(2, .document, .pdf)
        let second = try await fixture.files(versions: bumped).file(uid: uid, format: .pdf)
        XCTAssertTrue(second.lastPathComponent.hasSuffix("-r2.pdf"))
        XCTAssertEqual(fixture.names(uid), [second.lastPathComponent])
    }

    func testUnchangedItemReturnsSameURLWithNoWrite() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        var writes = 0
        let files = fixture.files(writer: { data, url in writes += 1; try MadeFiles.defaultWriter(data, url) })
        let first = try await files.file(uid: uid, format: .pdf)
        XCTAssertEqual(writes, 1)
        let second = try await files.file(uid: uid, format: .pdf)
        XCTAssertEqual(first, second)
        XCTAssertEqual(writes, 1, "the second call must not write")
    }

    // MARK: A kill mid-write

    func testKillMidWriteLeavesOnlyTmpAndSweepDeletesIt() async throws {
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
        XCTAssertEqual(fixture.names(uid), [name + ".tmp"], "while the build is held, only the .tmp exists")
        // A relaunch: the sweep over the same root and database.
        XCTAssertTrue(fixture.sweep())
        XCTAssertEqual(fixture.names(uid), [])
        await gate.release()
        do { _ = try await build.value; XCTFail("the held build lost its .tmp and cannot rename") } catch { XCTAssertEqual(error as? MadeFileError, .couldNotMake) }
        // The next call builds the file.
        let url = try await files.file(uid: uid, format: .pdf)
        XCTAssertEqual(fixture.names(uid), [name])
        XCTAssertEqual(url.lastPathComponent, name)
    }

    // MARK: Decisions 4 and 5

    func testDeleteWhileBuildHeldAtRenderedOrRenamedLeavesNothing() async throws {
        for step in [MadeFiles.Step.rendered, .renamed] {
            let fixture = try MadeFixture()
            let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
            var fired = false
            let files = fixture.files(hook: { current in
                if current == step, !fired { fired = true; try? fixture.store.delete(uid: uid) }
            })
            do { _ = try await files.file(uid: uid, format: .pdf); XCTFail("expected notFound at \(step)") }
            catch { XCTAssertEqual(error as? MadeFileError, .notFound, "\(step)") }
            XCTAssertFalse(fm.fileExists(atPath: fixture.folder(uid).path), "no folder remains after a delete at \(step)")
            XCTAssertTrue(fixture.names(uid).isEmpty)
        }
    }

    func testRenameWhileBuildHeldAtRenamedReturnsNewNameAndRemovesOld() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let oldName = try fixture.expectedName(uid, .pdf)
        var fired = false
        let files = fixture.files(hook: { step in
            if step == .renamed, !fired { fired = true; _ = try? fixture.store.rename(uid: uid, title: "Changed during build") }
        })
        let url = try await files.file(uid: uid, format: .pdf)
        XCTAssertNotEqual(url.lastPathComponent, oldName)
        XCTAssertEqual(url.lastPathComponent, try fixture.expectedName(uid, .pdf))
        XCTAssertEqual(fixture.names(uid), [url.lastPathComponent])
    }

    func testSecondChangeDuringRebuildThrowsCouldNotMake() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        var count = 0
        let files = fixture.files(hook: { step in
            if step == .renamed { count += 1; _ = try? fixture.store.rename(uid: uid, title: "Title \(count)") }
        })
        do { _ = try await files.file(uid: uid, format: .pdf); XCTFail("two changes in a row must fail") }
        catch { XCTAssertEqual(error as? MadeFileError, .couldNotMake) }
        XCTAssertEqual(fixture.names(uid), [], "the failed build leaves no file")
    }

    /// Fix 1 (R133): attempt one creates the uid folder and a retitle forces attempt two. Before attempt two
    /// prepares its folder, `made` becomes a link to an outside folder holding that uid. `prepareFolder` refuses
    /// it, and the cleanup in the catch must not list or remove anything through the link, whether the item is
    /// still there (an empty outside uid folder, which the old cleanup removed) or gone (a full one, which the
    /// old cleanup removed recursively).
    func testCleanupAfterARefusedRetryNeverTouchesALinkedOutsideFolder() async throws {
        for itemGone in [false, true] {
            let fixture = try MadeFixture()
            let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
            let made = fixture.root.appendingPathComponent("made", isDirectory: true)
            let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString, isDirectory: true)
            defer { try? fm.removeItem(at: outside) }
            try fm.createDirectory(at: outside.appendingPathComponent(uid), withIntermediateDirectories: true)
            if itemGone { try Data("victim".utf8).write(to: outside.appendingPathComponent("\(uid)/victim.txt")) }
            try Data("keep".utf8).write(to: outside.appendingPathComponent("keep.txt"))
            var retitled = false, swapped = false
            let files = fixture.files(hook: { step in
                if step == .renamed, !retitled {
                    retitled = true
                    _ = try? fixture.store.rename(uid: uid, title: "Retitled during attempt one")
                } else if step == .rendered, retitled, !swapped {
                    swapped = true
                    try? FileManager.default.moveItem(at: made, to: fixture.root.appendingPathComponent("made-real"))
                    try? FileManager.default.createSymbolicLink(at: made, withDestinationURL: outside)
                    if itemGone { try? fixture.store.delete(uid: uid) }
                }
            })
            do { _ = try await files.file(uid: uid, format: .pdf); XCTFail("attempt two must fail") }
            catch { XCTAssertEqual(error as? MadeFileError, itemGone ? .notFound : .couldNotMake, "gone: \(itemGone)") }
            XCTAssertTrue(swapped, "attempt two ran")
            XCTAssertEqual(ProcessingForget.pathSafety(base: fixture.root, components: ["made", uid], checkLast: false), .unsafe,
                           "the path the cleanup would use is refused")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path).sorted(), ["keep.txt", uid].sorted(), "gone: \(itemGone)")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.appendingPathComponent(uid).path), itemGone ? ["victim.txt"] : [],
                           "the outside uid folder and its contents survive (gone: \(itemGone))")
            XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("keep.txt"), encoding: .utf8), "keep")
        }
    }

    func testTwoConcurrentCallsMakeOneWriteAndTheSameURL() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let gate = MadeGate()
        var writes = 0
        var held = false
        let files = fixture.files(writer: { data, url in writes += 1; try MadeFiles.defaultWriter(data, url) }, hook: { step in
            if step == .rendered, !held { held = true; await gate.hold() }
        })
        let first = Task { try await files.file(uid: uid, format: .pdf) }
        await gate.waitUntilReached()
        let second = Task { try await files.file(uid: uid, format: .pdf) }
        try await Task.sleep(nanoseconds: 150_000_000)
        await gate.release()
        let (a, b) = try await (first.value, second.value)
        XCTAssertEqual(a, b)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(fixture.names(uid), [a.lastPathComponent])
    }

    // MARK: Errors

    func testErrors() async throws {
        let fixture = try MadeFixture()
        let files = fixture.files()
        let document = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        func expect(_ error: MadeFileError, _ uid: String, _ format: MadeFormat, line: UInt = #line) async {
            do { _ = try await files.file(uid: uid, format: format); XCTFail("expected \(error)", line: line) }
            catch let thrown { XCTAssertEqual(thrown as? MadeFileError, error, line: line) }
        }
        await expect(.formatNotOffered, document, .csv)
        await expect(.notFound, "no-such-item", .pdf)
        await expect(.notFound, "../etc", .pdf)

        let bad: [(AskStore.MadeKind, String, MadeFormat)] = [
            (.document, #"{"blocks":[{"style":"title","text":"x","sources":[]}]}"#, .pdf),
            (.document, #"{"blocks":"nope"}"#, .pdf),
            (.document, #"{"nothing":1}"#, .pdf),
            (.sheet, #"{"columns":[{"name":"A","type":"money"}],"rows":[]}"#, .csv),
            (.chart, #"{"type":"radar","series":[]}"#, .png),
            (.chart, #"{"type":"bar","series":[{"name":"s","points":[{"x":"a","y":"four"}]}]}"#, .pdf),
            (.diagram, #"{"lines":"flowchart"}"#, .mmd),
        ]
        for (kind, spec, format) in bad {
            let uid = try fixture.add(kind, spec: spec)
            await expect(.badSpec, uid, format)
            XCTAssertFalse(fm.fileExists(atPath: fixture.folder(uid).path), "no folder for a bad \(kind) spec")
        }
        // Malformed JSON cannot be stored through AskStore (it needs an object); damage a row directly.
        let malformed = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        try await fixture.database.queue.write { try $0.execute(sql: "UPDATE made_item SET spec='{not json' WHERE uid=?", arguments: [malformed]) }
        await expect(.badSpec, malformed, .pdf)
        // A spec version other than 1.
        let versioned = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        try await fixture.database.queue.write { try $0.execute(sql: "UPDATE made_item SET spec_version=99 WHERE uid=?", arguments: [versioned]) }
        await expect(.badSpec, versioned, .pdf)
        for uid in [malformed, versioned] { XCTAssertFalse(fm.fileExists(atPath: fixture.folder(uid).path)) }
    }

    func testOutOfSpaceGivesCouldNotMakeAndLeavesNothing() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let before = try fixture.item(uid)
        // The seam writes part of the file, then fails as a full disk does.
        let files = fixture.files(writer: { data, url in
            try data.prefix(10).write(to: url)
            throw POSIXError(.ENOSPC)
        })
        do { _ = try await files.file(uid: uid, format: .pdf); XCTFail("expected couldNotMake") }
        catch { XCTAssertEqual(error as? MadeFileError, .couldNotMake) }
        XCTAssertEqual(fixture.names(uid), [], "no file and no .tmp")
        XCTAssertEqual(try fixture.item(uid), before, "the spec row is unchanged")
        // And a later call, with the disk free again, builds.
        let url = try await fixture.files().file(uid: uid, format: .pdf)
        XCTAssertEqual(fixture.names(uid), [url.lastPathComponent])
    }

    // MARK: Storage attributes

    func testFoldersAreExcludedFromBackupAndProtected() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let url = try await fixture.files().file(uid: uid, format: .pdf)
        for directory in [fixture.root.appendingPathComponent("made"), fixture.folder(uid)] {
            XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, directory.path)
        }
        var reported = 0
        for target in [fixture.root.appendingPathComponent("made"), fixture.folder(uid), url] {
            if let protection = try fm.attributesOfItem(atPath: target.path)[.protectionKey] as? FileProtectionType {
                reported += 1
                XCTAssertEqual(protection, .completeUntilFirstUserAuthentication, target.path)
            }
        }
        print("F3 protection class reported by the simulator for made/, made/<uid>/ and the file: \(reported) of 3")
    }

    // MARK: Mermaid text

    func testMermaidTextIsTheLinesJoinedWithNewlines() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.diagram, spec: MadeFixture.simpleDiagram)
        let url = try await fixture.files().file(uid: uid, format: .mmd)
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(bytes, Data("flowchart LR\n  A[Deck] --> B[Footings]".utf8))
        XCTAssertFalse(bytes.starts(with: [0xEF, 0xBB, 0xBF]))
        XCTAssertNotEqual(bytes.last, 0x0A)
        XCTAssertEqual(url.pathExtension, "mmd")
    }

    // MARK: Quick Look

    @MainActor func testQuickLookCanPreviewPDFAndCSV() async throws {
        let fixture = try MadeFixture()
        let doc = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        let sheet = try fixture.add(.sheet, spec: MadeFixture.simpleSheet)
        let files = fixture.files()
        let pdf = try await files.file(uid: doc, format: .pdf), csv = try await files.file(uid: sheet, format: .csv)
        for url in [pdf, csv] { XCTAssertTrue(QLPreviewController.canPreview(url as NSURL), url.lastPathComponent) }
    }

    // MARK: RecapStorage runs the sweep

    func testRecapStorageSweepsAtLaunch() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("madestorage-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true), tmp = base.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("made/ghost-uid"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("made/ghost-uid/pdf-0000000000000000-r1.pdf"))
        try fm.createDirectory(at: tmp.appendingPathComponent("made-share/some-uid"), withIntermediateDirectories: true)
        let storage = try RecapStorage(root: root, temporaryDirectory: tmp)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("made/ghost-uid").path))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: tmp.appendingPathComponent("made-share").path).isEmpty)
        _ = storage
    }
}

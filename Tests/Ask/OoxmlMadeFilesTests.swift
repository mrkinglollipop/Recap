import XCTest
import GRDB
import QuickLook
import QuickLookThumbnailing
@testable import Recap

final class OoxmlMadeFilesTests: XCTestCase {
    func testProductionNamesCacheRenameVersionAndOtherFormatsSurvive() async throws {
        for (kind, format, other, spec) in [(AskStore.MadeKind.sheet, MadeFormat.xlsx, MadeFormat.csv, MadeFixture.simpleSheet)] {
            let fixture = try MadeFixture()
            let uid = try fixture.add(kind, spec: spec)
            var writes = 0
            let files = fixture.files(writer: { data, url in writes += 1; try MadeFiles.defaultWriter(data, url) })
            let first = try await files.file(uid: uid, format: format)
            XCTAssertEqual(first.lastPathComponent, try fixture.expectedName(uid, format))
            XCTAssertEqual(first.pathExtension, format.rawValue)
            XCTAssertEqual(first.deletingLastPathComponent(), fixture.folder(uid))
            XCTAssertEqual(try first.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, true)
            let cached = try await files.file(uid: uid, format: format)
            XCTAssertEqual(cached, first)
            XCTAssertEqual(writes, 1)
            let read = try OoxmlReader(Data(contentsOf: first))
            try read.checkPackage(expected: kind == .document ? OoxmlFixtures.wordParts : OoxmlFixtures.excelParts, roots: kind == .document ? OoxmlFixtures.wordRoots : OoxmlFixtures.excelRoots)
            let companion = try await files.file(uid: uid, format: other)
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
            XCTAssertTrue(try fixture.store.rename(uid: uid, title: "Renamed plan"))
            let renamed = try await files.file(uid: uid, format: format)
            XCTAssertNotEqual(renamed, first)
            XCTAssertEqual(renamed.lastPathComponent, try fixture.expectedName(uid, format))
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: companion.path))
            let bumped = MadeRendererVersions.current.setting(2, kind, format)
            let second = try await fixture.files(versions: bumped).file(uid: uid, format: format)
            XCTAssertTrue(second.lastPathComponent.hasSuffix("-r2.\(format.rawValue)"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: companion.path))
        }
    }

    func testSweepKeepsCurrentFilesAndRemovesStaleAndTemporary() async throws {
        let fixture = try MadeFixture()
        for (kind, format, spec) in [(AskStore.MadeKind.sheet, MadeFormat.xlsx, MadeFixture.simpleSheet)] {
            let uid = try fixture.add(kind, spec: spec)
            let current = try await fixture.files().file(uid: uid, format: format)
            let stale = "\(format.rawValue)-0000000000000000-r1.\(format.rawValue)"
            try Data("stale".utf8).write(to: fixture.folder(uid).appendingPathComponent(stale))
            try Data("temp".utf8).write(to: fixture.folder(uid).appendingPathComponent(current.lastPathComponent + ".tmp"))
            XCTAssertTrue(fixture.sweep())
            XCTAssertEqual(fixture.names(uid), [current.lastPathComponent])
        }
    }

    func testFormatErrorsSpecVersionAndOutOfSpace() async throws {
        let fixture = try MadeFixture()
        for (kind, format, wrong, spec) in [(AskStore.MadeKind.sheet, MadeFormat.xlsx, MadeFormat.docx, MadeFixture.simpleSheet)] {
            let uid = try fixture.add(kind, spec: spec)
            do { _ = try await fixture.files().file(uid: uid, format: wrong); XCTFail("wrong format") }
            catch { XCTAssertEqual(error as? MadeFileError, .formatNotOffered) }
            let files = fixture.files(writer: { data, url in try data.prefix(10).write(to: url); throw POSIXError(.ENOSPC) })
            do { _ = try await files.file(uid: uid, format: format); XCTFail("full disk") }
            catch { XCTAssertEqual(error as? MadeFileError, .couldNotMake) }
            XCTAssertEqual(fixture.names(uid), [])
            try await fixture.database.queue.write { try $0.execute(sql: "UPDATE made_item SET spec_version=99 WHERE uid=?", arguments: [uid]) }
            do { _ = try await fixture.files().file(uid: uid, format: format); XCTFail("bad spec version") }
            catch { XCTAssertEqual(error as? MadeFileError, .badSpec) }
            XCTAssertEqual(fixture.names(uid), [])
        }
    }

    func testWordIsOfferedBuildsRenamesVersionsAndSurvivesSweep() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.document, spec: MadeFixture.simpleDocument)
        XCTAssertEqual(MadeFormat.formats(for: .document), [.pdf, .docx])
        do { _ = try await fixture.files().file(uid: uid, format: .xlsx); XCTFail("xlsx is not offered for documents") }
        catch { XCTAssertEqual(error as? MadeFileError, .formatNotOffered) }
        XCTAssertEqual(fixture.names(uid), [])
        var writes = 0
        let files = fixture.files(writer: { data, url in writes += 1; try MadeFiles.defaultWriter(data, url) })
        let first = try await files.file(uid: uid, format: .docx)
        XCTAssertEqual(first.lastPathComponent, "docx-21b8cb9de3ba24ee-r1.docx")
        XCTAssertEqual(first.lastPathComponent, try fixture.expectedName(uid, .docx))
        XCTAssertEqual(first.deletingLastPathComponent(), fixture.folder(uid))
        XCTAssertEqual(try first.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, true)
        let cached = try await files.file(uid: uid, format: .docx)
        XCTAssertEqual(cached, first)
        XCTAssertEqual(writes, 1)
        try OoxmlReader(Data(contentsOf: first)).checkPackage(expected: OoxmlFixtures.wordParts, roots: OoxmlFixtures.wordRoots)
        let pdf = try await files.file(uid: uid, format: .pdf)
        XCTAssertTrue(try fixture.store.rename(uid: uid, title: "Renamed plan"))
        let renamed = try await files.file(uid: uid, format: .docx)
        XCTAssertNotEqual(renamed, first)
        XCTAssertEqual(renamed.lastPathComponent, try fixture.expectedName(uid, .docx))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdf.path))
        let bumped = MadeRendererVersions.current.setting(2, .document, .docx)
        let second = try await fixture.files(versions: bumped).file(uid: uid, format: .docx)
        XCTAssertEqual(second.lastPathComponent, try fixture.expectedName(uid, .docx, version: 2))
        XCTAssertTrue(second.lastPathComponent.hasSuffix("-r2.docx"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdf.path))
        try OoxmlReader(Data(contentsOf: second)).checkPackage(expected: OoxmlFixtures.wordParts, roots: OoxmlFixtures.wordRoots)
        XCTAssertTrue(fixture.sweep(versions: bumped))
        XCTAssertEqual(fixture.names(uid), [second.lastPathComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    @MainActor func testQuickLookCanPreviewAndRecordThumbnailResults() async throws {
        let fixture = try MadeFixture()
        for (kind, format, spec) in [(AskStore.MadeKind.document, MadeFormat.docx, MadeFixture.simpleDocument), (.sheet, .xlsx, MadeFixture.simpleSheet)] {
            let uid = try fixture.add(kind, spec: spec)
            let url = try await fixture.files().file(uid: uid, format: format)
            XCTAssertTrue(QLPreviewController.canPreview(url as NSURL), format.rawValue)
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 512, height: 512), scale: 1, representationTypes: .thumbnail)
            let done = expectation(description: "thumbnail \(format)")
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, error in
                print("F7 QLThumbnailGenerator \(format.rawValue): \(representation == nil ? "no thumbnail" : "thumbnail produced"); \(error.map { String(describing: $0) } ?? "no error")")
                done.fulfill()
            }
            let result = await XCTWaiter.fulfillment(of: [done], timeout: 30)
            print("F7 QLThumbnailGenerator \(format.rawValue) wait: \(result == .completed ? "completed" : "timed out")")
            QLThumbnailGenerator.shared.cancel(request)
        }
    }

    func testBundledMITLicense() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "LICENSE", withExtension: nil, subdirectory: "ZIPFoundation"))
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Permission is hereby granted"))
    }

    func testWriteSamplesForManualOpening() async throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var folder = repo.appendingPathComponent("F7-SAMPLES", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { throw XCTSkip("Create F7-SAMPLES to write manual fixtures") }
        if !FileManager.default.isWritableFile(atPath: folder.path) {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("F7-SAMPLES-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let fixture = try MadeFixture(), files = fixture.files()
        let docs: [(String, DocumentSpec)] = [
            ("doc-all-styles", OoxmlFixtures.document), ("doc-limits", OoxmlFixtures.documentLimits),
            ("doc-awkward-text", .init(blocks: [.init(style: .paragraph, text: OoxmlFixtures.awkward)]))]
        for (name, spec) in docs {
            let uid = try fixture.add(.document, title: OoxmlFixtures.title, spec: OoxmlFixtures.json(spec), anchors: name == "doc-all-styles" ? fixture.threeAnchors : [])
            let url = try await files.file(uid: uid, format: .docx)
            try Data(contentsOf: url).write(to: folder.appendingPathComponent(name + ".docx"))
        }
        let sheets: [(String, SheetSpec)] = [
            ("sheet-typed", OoxmlFixtures.sheet), ("sheet-limits", OoxmlFixtures.sheetLimits),
            ("sheet-awkward-text", .init(columns: [.init(name: "=Header", type: .text)], rows: [OoxmlFixtures.awkward, "=1+1", "+1", "-x", "@y", "\tstart", "\rstart", "a\r\nb"].map { .init(cells: [.init(text: $0)]) })),
            ("sheet-no-rows", .init(columns: OoxmlFixtures.sheet.columns, rows: []))]
        for (name, spec) in sheets {
            let uid = try fixture.add(.sheet, title: OoxmlFixtures.title, spec: OoxmlFixtures.json(spec), anchors: [])
            let url = try await files.file(uid: uid, format: .xlsx)
            try Data(contentsOf: url).write(to: folder.appendingPathComponent(name + ".xlsx"))
        }
        print("F7 manual samples: \(folder.path)")
    }
}

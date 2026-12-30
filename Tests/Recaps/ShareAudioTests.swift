import XCTest
import AVFoundation
import SwiftUI
import GRDB
@testable import Recap

final class ShareAudioTests: XCTestCase {
    @MainActor func testConversationAcrossCaptureSegmentsExportsOneM4AAtConversationDuration() async throws {
        let fixture = try MirrorAudioTests.Fixture(duration: 2_000)
        defer { fixture.close() }
        try await fixture.local.database.queue.write { db in
            try db.execute(sql: "UPDATE segment SET end_time=? WHERE id=1", arguments: [Double(t0 + 1_000) / 1_000])
        }
        let second = try CaptureStore(directory: fixture.root.appendingPathComponent("audio/second"),
                                      now: { Date(timeIntervalSince1970: Double(t0 + 1_000) / 1_000) })
        let encoder = try OpusFrameEncoder()
        for index in 0..<50 {
            let samples = (0..<320).map { Int16(7_000 * sin(Double(index * 320 + $0) * 2 * .pi * 220 / 16_000)) }
            try second.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(t0 + 1_000 + Int64(index * 20)),
                                            packetID: UInt16(index), source: .ring, opus: encoder.encode(samples)))
        }
        try second.close()
        let secondURL = try XCTUnwrap(second.segmentURLs().first)
        try await fixture.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,uid,kind,audio_path,start_time,end_time) VALUES(2,?,'audio',?,?,?)",
                           arguments: [UUID().uuidString, "audio/second/" + secondURL.lastPathComponent,
                                       Double(t0 + 1_000) / 1_000, Double(t0 + 2_000) / 1_000])
        }
        let conversation = RecapConversation(id: "share-audio", startMilliseconds: t0,
                                             endMilliseconds: t0 + 2_000, lines: [], aiTitle: "Two segments", aiGist: "A complete recap.")
        let source = RecapAudioExportSource(database: fixture.local.database, root: fixture.root)
        let share = try await source.export(conversation, progress: { _ in })
        defer { source.cleanUp(share) }
        XCTAssertEqual(share.url.pathExtension, "m4a")
        XCTAssertEqual(share.url.lastPathComponent, "two-segments.m4a")
        let file = try AVAudioFile(forReading: share.url)
        XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 2, accuracy: 0.5)
    }

    /// AUDKEEP1: audio that left this iPhone is refused with `onServer` (play brings it back), never read as missing.
    @MainActor func testFreedRecordingIsRefusedAsOnServer() async throws {
        let fixture = try MirrorAudioTests.Fixture(duration: 1_000)
        defer { fixture.close() }
        try await fixture.local.database.queue.write { db in
            let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=1")!
            try db.execute(sql: "INSERT INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(1,?,'x',0)", arguments: [path])
            try db.execute(sql: "UPDATE segment SET audio_path=NULL,local_state='archived' WHERE id=1")
        }
        let conversation = RecapConversation(id: "freed", startMilliseconds: t0, endMilliseconds: t0 + 1_000, lines: [],
                                             aiTitle: "Freed", aiGist: "Audio on the server.")
        let source = RecapAudioExportSource(database: fixture.local.database, root: fixture.root)
        do {
            _ = try await source.export(conversation, progress: { _ in })
            XCTFail("expected onServer")
        } catch MirrorAudio.ExportError.onServer {}
    }

    /// A fixture whose only recording left this iPhone; `putBack` is what a successful download does.
    @MainActor private func freedFixture() async throws -> (fixture: MirrorAudioTests.Fixture, conversation: RecapConversation, putBack: @Sendable () throws -> Void) {
        let fixture = try MirrorAudioTests.Fixture(duration: 2_000)
        let path = try await fixture.local.database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=1")! }
        let url = fixture.root.appendingPathComponent(path)
        let held = fixture.root.appendingPathComponent("held-copy")
        try FileManager.default.moveItem(at: url, to: held)
        try await fixture.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(1,?,'x',0)", arguments: [path])
            try db.execute(sql: "UPDATE segment SET audio_path=NULL,local_state='archived' WHERE id=1")
        }
        let queue = fixture.local.database.queue
        let conversation = RecapConversation(id: "freed", startMilliseconds: t0, endMilliseconds: t0 + 2_000, lines: [],
                                             aiTitle: "Freed", aiGist: "Audio on the server.")
        return (fixture, conversation, {
            try FileManager.default.moveItem(at: held, to: url)
            try queue.write { try $0.execute(sql: "UPDATE segment SET audio_path=?,local_state='local' WHERE id=1", arguments: [path]) }
        })
    }

    /// Share › Audio downloads what left this iPhone (the way play does), then exports it.
    @MainActor func testFreedRecordingIsDownloadedThenShared() async throws {
        let (fixture, conversation, putBack) = try await freedFixture()
        defer { fixture.close() }
        var source = RecapAudioExportSource(database: fixture.local.database, root: fixture.root)
        source.bringBack = { id in XCTAssertEqual(id, 1); try putBack(); return true }
        let share = try await source.export(conversation, progress: { _ in })
        XCTAssertNoThrow(try AVAudioFile(forReading: share.url))
        source.cleanUp(share)
    }

    /// A download that fails (offline, or the server has none) says so and leaves nothing behind.
    @MainActor func testFailedDownloadLeavesNoFile() async throws {
        let (fixture, conversation, _) = try await freedFixture()
        defer { fixture.close() }
        var source = RecapAudioExportSource(database: fixture.local.database, root: fixture.root)
        source.bringBack = { _ in throw PlaybackAudioError.offline }
        do { _ = try await source.export(conversation, progress: { _ in }); XCTFail("expected offline") }
        catch PlaybackAudioError.offline {}
        source.bringBack = { _ in false }
        do { _ = try await source.export(conversation, progress: { _ in }); XCTFail("expected onServer") }
        catch MirrorAudio.ExportError.onServer {}
        let audioPath = try await fixture.local.database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=1") }
        XCTAssertNil(audioPath, "the recording stays marked as off this iPhone")
    }

    /// Cancelling during the download ends as a cancellation, not an error toast.
    @MainActor func testCancelDuringDownloadIsACancellation() async throws {
        let (fixture, conversation, _) = try await freedFixture()
        defer { fixture.close() }
        var source = RecapAudioExportSource(database: fixture.local.database, root: fixture.root)
        source.bringBack = { _ in try await Task.sleep(for: .seconds(30)); return true }
        let task = Task { try await source.export(conversation, progress: { _ in }) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") }
        catch is CancellationError {}
    }

    @MainActor func testConversationWithoutStoredAudioDoesNotOfferShareAudio() async throws {
        let fixture = try QueueFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-none-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let conversation = RecapConversation(id: "transcript-only", startMilliseconds: t0,
                                             endMilliseconds: t0 + 1_000, lines: [], importID: 7,
                                             aiTitle: "Transcript", aiGist: "There is no stored audio.", isText: true)
        let source = RecapAudioExportSource(database: fixture.database, root: root)
        let hasAudio = await source.hasAudio(for: conversation)
        XCTAssertFalse(hasAudio)
    }

    func testConversationHasStoredAudioFromPendantLine() {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 1, end: 2,
                                   text: "Hello", audioPath: "audio/pendant.m4a")
        let conversation = RecapConversation(id: "pendant", startMilliseconds: 1_000,
                                             endMilliseconds: 2_000, lines: [line])
        XCTAssertTrue(conversation.hasStoredAudio)
    }

    func testTextImportDoesNotHaveStoredAudio() {
        let conversation = RecapConversation(id: "text-import", startMilliseconds: 1_000,
                                             endMilliseconds: 2_000, lines: [], importID: 7, isText: true)
        XCTAssertFalse(conversation.hasStoredAudio)
    }

    func testUnwrittenRecapUsesStartTimeForFileName() {
        let start = Int64(1_763_216_340_000) // Nov 15, 2025 at 2:19 PM UTC
        let conversation = RecapConversation(id: "writing", startMilliseconds: start,
                                             endMilliseconds: start + 60_000, lines: [])
        XCTAssertFalse(conversation.hasFinalRecap)
        XCTAssertEqual(RecapAudioExportSource.fileName(for: conversation, timeZone: TimeZone(secondsFromGMT: 0)!),
                       "Recap Nov 15 2.19 PM.m4a")
    }

    @MainActor func testMenuDismissDoesNotCancelControllerExport() async throws {
        let conversation = RecapConversation(id: "home-menu", startMilliseconds: t0,
                                             endMilliseconds: t0 + 1_000, lines: [])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("home-menu.m4a")
        let controller = AudioShareController { _, progress in
            progress(0.5)
            try await Task.sleep(for: .milliseconds(100))
            return RecapAudioShare(url: url)
        }

        controller.begin(conversation)
        // The context-menu action has returned and its view may now disappear. Nothing tied to that
        // view's lifecycle cancels this list-owned controller.
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(controller.isExporting)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(controller.prepared?.url, url)
        controller.cleanUp()
    }
}

@MainActor final class ShareAudioRenderTests: XCTestCase {
    func testShareMenuAtDuoFoldedAndUnfolded() async throws {
        let conversation = RecapConversation(id: "share-render", startMilliseconds: t0,
                                             endMilliseconds: t0 + 60_000, lines: [],
                                             aiTitle: "Garden planning", aiGist: "The recap is ready.")
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            let root = NavigationStack {
                ConversationShareMenu(conversation: conversation, detail: .init(), source: nil)
                    .padding().navigationTitle("Share menu")
            }.environment(\.horizontalSizeClass, sizeClass == .regular ? .regular : .compact)
            try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                try await Task.sleep(for: .milliseconds(200))
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().appendingPathComponent("build/share-audio")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("share-menu-\(pose).png"))
                // A SwiftUI Menu is drawn by a UIKit button that does not always carry the Menu's identifier.
                XCTAssertTrue(LiveAccessibility.elements(in: view).contains {
                    $0.identifier == "recap.share" || ($0.isButton && $0.label == "Share")
                })
            }
        }
    }
}

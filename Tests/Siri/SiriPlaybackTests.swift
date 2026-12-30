import XCTest
import AppIntents
import SwiftUI
import GRDB
@testable import Recap

@MainActor
final class SiriPlaybackTests: XCTestCase {
    private func card() -> RecapConversation {
        let lines = [TranscriptChunk(id: 41, segmentID: 7, start: 110, end: 120, text: "First line", audioPath: ""),
                     TranscriptChunk(id: 42, segmentID: 8, start: 130, end: 145, text: "She said that", audioPath: "")]
        return RecapConversation(id: "text-41", startMilliseconds: 100_000, endMilliseconds: 160_000, lines: lines)
    }
    func testMomentIntentSelectsHomeByTimeAndPlaysAtLineOffset() async throws {
        let card = card(), router = SiriOpening()
        let entity = MomentEntity(line: card.lines[1], conversationTitle: card.title)
        XCTAssertEqual(entity.id, "130000-145000")
        _ = try await PlayMomentIntent(moment: entity, cards: [card], router: router).perform()
        guard case .playMoment(let start) = router.destination else { return XCTFail("No play-moment route") }
        let target = try XCTUnwrap(SiriOpening.moment(start: start, in: [card]))
        XCTAssertEqual(target.conversation.id, card.id)
        XCTAssertNil(target.focus?.segmentID)
        XCTAssertEqual(SearchOpening.focusedLine(in: card.lines, focus: target.focus), 42)
        XCTAssertEqual(target.offset, 30)
        let player = RecapPlayer(conversation: card, playback: nil)
        defer { player.pause() }
        let request = RecapPlayRequest(offset: target.offset)
        XCTAssertFalse(player.playOnOpen(request, isActive: false), "Cold foreground launch waits for active")
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.playOnOpen(request, isActive: true))
        XCTAssertEqual(player.elapsed, 30)
        XCTAssertEqual(player.currentLine, 42)
        player.pause()
        XCTAssertFalse(player.playOnOpen(request, isActive: true), "Returning from background never replays a consumed request")
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.playOnOpen(RecapPlayRequest(offset: target.offset), isActive: true), "A repeated intent is a new play")
    }
    func testMomentInstantDoesNotUseSegmentOrEndOverlap() async throws {
        let held = card()
        let earlier = RecapConversation(id: "text-other", startMilliseconds: 0, endMilliseconds: 100_000, lines: held.lines)
        XCTAssertEqual(SiriOpening.moment(start: 130_000, in: [earlier, held])?.conversation.id, held.id)
        XCTAssertNil(SiriOpening.moment(start: 160_000, in: [held]), "Half-open Home span")
    }
    func testSearchHitOpenStillMarksWithoutRequestingPlay() {
        let card = card()
        let focus = RecapLineFocus(segmentID: 8, startMilliseconds: 130_000)
        XCTAssertEqual(SearchOpening.conversation(segmentID: 8, startMilliseconds: 130_000, importUID: nil, in: [card])?.id, card.id)
        XCTAssertEqual(SearchOpening.focusedLine(in: card.lines, focus: focus), 42)
        let player = RecapPlayer(conversation: card, playback: nil)
        XCTAssertFalse(player.playOnOpen(nil, isActive: true))
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.elapsed, 0)
    }
    func testMomentWithNoHomeRecapOpensNothing() async throws {
        let router = SiriOpening()
        let moment = MomentEntity(id: "900000-905000", text: "Gone", conversationTitle: "Gone")
        _ = try await PlayMomentIntent(moment: moment, cards: [card()], router: router).perform()
        XCTAssertNil(router.destination)
        XCTAssertEqual(router.request, 0)
    }
    func testMergedConversationIntentPlaysLiveRowFromStart() async throws {
        let f = try SearchFixture()
        try f.chunk("Live row", f.t(0)); try f.drain()
        let id = try XCTUnwrap(f.conversationIDs().first)
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(90,0,1,'2026-01-01','merged',?)", arguments: [id])
        }
        let live = try XCTUnwrap(SiriEntityStore(database: f.database).conversations(identifiers: [String(id)]).first)
        let old = ConversationEntity(id: "90", title: "Old", gist: "", day: "", place: "", people: [], startMs: 0, endMs: 1, subtitle: "")
        let card = RecapConversation(id: "text-live", startMilliseconds: live.startMs, endMilliseconds: live.endMs, lines: [])
        let router = SiriOpening()
        _ = try await PlayConversationIntent(conversation: old, cards: [card], database: f.database, router: router).perform()
        guard case .playConversation(let entity) = router.destination else { return XCTFail("No live conversation play route") }
        XCTAssertEqual(entity.id, String(id))
        let target = try XCTUnwrap(SiriOpening.playback(entity, in: [card]))
        XCTAssertEqual(target.conversation.id, card.id)
        XCTAssertEqual(target.offset, 0)
        XCTAssertNil(target.focus)
    }

    private final class Phase: ObservableObject { @Published var value = ScenePhase.inactive }
    private struct Host: View {
        @ObservedObject var phase: Phase
        let home: RecapsList
        var body: some View { home.environment(\.scenePhase, phase.value).environment(\.horizontalSizeClass, .compact) }
    }
    /// Real intent -> retained route -> mounted Home -> RecapView -> the app's existing audio transport.
    func testColdOpenWaitsForActiveThenStartsSoundAndLineTapStillPlays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("siri4-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        let repository = try TranscriptRepository(storage: storage)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(size)))
        let capture = try CaptureStore(directory: storage.liveDirectory)
        for i in 0..<400 {
            try capture.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet))
        }
        try capture.close()
        try repository.register(url: XCTUnwrap(capture.segmentURLs().first))
        let lines = [TranscriptChunk(id: 1, segmentID: 1, start: 100, end: 104, text: "First spoken line", audioPath: ""),
                     TranscriptChunk(id: 2, segmentID: 1, start: 104, end: 108, text: "Play this moment", audioPath: "")]
        let card = RecapConversation(id: "text-1", startMilliseconds: 100_000, endMilliseconds: 108_000, lines: lines)
        let playback = TranscriptPlayback(); playback.repository = repository
        // The player's own foreground check follows this test's scene, not the simulator host app's state
        // (the host app need not be .active on a cloned simulator), as the scene decides in the app.
        let phase = Phase()
        playback.isActive = { phase.value == .active }
        defer { playback.stop() }
        // The actual view's search focus remains a mark, with no sound or pause control.
        let searchFocus = RecapLineFocus(segmentID: 1, startMilliseconds: 104_000)
        try await LiveAccessibility.host(RecapView(conversation: card, playback: playback, focus: searchFocus)
            .environment(\.scenePhase, .active), size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(playback.soundStarts, 0)
            let marked = LiveAccessibility.elements(in: view).first { $0.isButton && $0.label.contains("Play this moment") }
            XCTAssertTrue(try XCTUnwrap(marked).isSelected)
            print("SIRI4 search focus: marked line, soundStarts=0")
        }
        let router = SiriOpening()
        _ = try await PlayMomentIntent(moment: MomentEntity(line: lines[1], conversationTitle: card.title), cards: [card], router: router).perform()
        let home = RecapsList(conversations: [], updatedAt: nil, playback: playback, sample: false, siriOpening: router)
        // First mount has no cards, just as a cold launch before the repository snapshot arrives.
        try await LiveAccessibility.host(Host(phase: phase, home: home), size: CGSize(width: 466, height: 678)) { _ in
            XCTAssertNotNil(router.destination)
            XCTAssertEqual(playback.soundStarts, 0)
        }
        let loaded = RecapsList(conversations: [card], updatedAt: .now, playback: playback, sample: false, siriOpening: router)
        try await LiveAccessibility.host(Host(phase: phase, home: loaded), size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertNil(router.destination, "Home consumed the retained cold-open request")
            XCTAssertEqual(playback.soundStarts, 0, "Inactive scene must stay silent")
            phase.value = .active
            for _ in 0..<100 where playback.soundStarts == 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(playback.soundStarts, 1, "Foreground intent reached the existing audio engine")
            XCTAssertTrue(playback.isPlaying)
            print("SIRI4 cold-open: retained before cards; inactive soundStarts=0; active soundStarts=\(playback.soundStarts), isPlaying=\(playback.isPlaying)")
            try await Task.sleep(for: .milliseconds(100))
            let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/siri4-shots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("moment-playing.png"))
            let first = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.label.contains("First spoken line") })
            XCTAssertTrue(first.object.accessibilityActivate())
            for _ in 0..<100 where playback.soundStarts < 2 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(playback.soundStarts, 2, "The existing line button still starts sound")
            print("SIRI4 line tap: soundStarts=\(playback.soundStarts)")
            phase.value = .inactive
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(playback.isPlaying)
            phase.value = .active
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(playback.soundStarts, 2, "Reactivation doesn't repeat the consumed play")
        }
    }
}

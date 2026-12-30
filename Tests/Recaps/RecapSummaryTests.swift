import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class RecapSummaryTests: XCTestCase {
    private func fixture() throws -> (SearchFixture, RecapConversation) {
        let f = try SearchFixture()
        try f.chunk("Cedar boards cost about $4,800.", f.t(0), f.t(5), announce: false)
        try f.chunk("I will send the photos Friday.", f.t(10), f.t(15), announce: false)
        try f.chunk("We chose five-foot stairs.", f.t(20), f.t(25), announce: false)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,?,?,'2026-05-28','closed')", arguments: [f.t(0), f.t(30)])
            try db.execute(sql: "INSERT INTO thread(id,title) VALUES(1,'Cedar boards')")
        }
        try f.summary(41, body: #"{"title":"Deck plans","gist":"Cedar boards, wider stairs, and footing photos by Friday."}"#)
        for (id, kind, text, direction, start, topic) in [
            (1, "fact", "Cedar boards cost about $4,800.", "none", 0.0, true),
            (2, "promise", "Send Dan the footing photos by Friday.", "i_owe", 10.0, false),
            (3, "decision", "Widen the stairs to five feet.", "none", 20.0, false)
        ] {
            try f.database.queue.write { db in
                try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,thread_id,confidence) VALUES(?,?,41,1,?,?,?,?, 'high')", arguments: [id, "rc2-\(id)", kind, text, direction, topic ? 1 : nil])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'fixture')", arguments: [id, f.t(start), f.t(start + 5)])
            }
        }
        let card = try XCTUnwrap(TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory,
                                                       rewriteAfterCommit: false).recapConversations().first)
        return (f, card)
    }
    private func read(_ f: SearchFixture, _ card: RecapConversation) throws -> ProcessingStore.RecapDetail {
        try f.database.queue.read { db in
            try f.store.recapDetail(db, conversationID: card.conversationID, importID: card.importID,
                                   startTime: card.startMilliseconds, endTime: card.endMilliseconds)
        }
    }
    @discardableResult private func file(_ f: SearchFixture, title: String, segment: Int64 = 1, start: Double, end: Double) throws -> String {
        let asks = AskStore(database: f.database)
        return try f.database.queue.write { db in
            let exchange = try asks.beginExchange(db, threadID: nil, question: "Make notes", scope: .everything, scopeLabel: "Everything")
            return try asks.addMadeItem(db, exchangeID: exchange.exchangeID, exchangeUID: exchange.exchangeUID,
                                       kind: .document, title: title, spec: #"{"blocks":[]}"#, specVersion: 1,
                                       sources: [.init(segmentID: segment, startTime: f.t(start), endTime: f.t(end), quote: "fixture")])
        }
    }

    func testStoredGistSectionsAttributionAndMomentOffsets() throws {
        let (f, card) = try fixture()
        let content = RecapSummaryContent(detail: try read(f, card), conversation: card)
        XCTAssertEqual(content.gist, "Cedar boards, wider stairs, and footing photos by Friday.")
        // SUM1: decisions lead, then what was learned, then follow-ups.
        XCTAssertEqual(content.sections.map(\.title), ["Decisions", "Cedar boards", "Commitments"])
        XCTAssertEqual(content.sections.flatMap(\.points).map { $0.moment?.offset }, [20, 0, 10])
        XCTAssertEqual(content.sections[2].points[0].attribution, "You said you would…")
        XCTAssertEqual(content.sections[2].points[0].text, "Send Dan the footing photos by Friday.")
    }

    /// SUM1: the recap carries the people its run or items name (never the owner), voice labels read
    /// "someone" in the gist and model text, and an owner's own wording is left alone.
    func testPeopleNamedInRecapAndVoiceLabelsReadSomeone() throws {
        let (f, card) = try fixture()
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,is_self) VALUES(7,'Dana Whitfield',0),(8,'Me',1),(9,'Unrelated Person',0)")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(41,7,1),(41,8,1)")
            try db.execute(sql: "UPDATE item SET person_id=7,text='Voice 3 said boards cost $4,800.' WHERE id=1")
            try db.execute(sql: "UPDATE item SET owner_state='edited',text='Voice 3 is my note' WHERE id=3")
            try db.execute(sql: "UPDATE summary SET body=?", arguments: [#"{"gist":"Dana chose cedar; Voice 3 will price stairs."}"#])
        }
        let detail = try read(f, card)
        XCTAssertEqual(detail.people, [.init(id: 7, name: "Dana Whitfield")])
        let content = RecapSummaryContent(detail: detail, conversation: card)
        XCTAssertEqual(content.gist, "Dana chose cedar; someone will price stairs.")
        let texts = content.sections.flatMap(\.points).map(\.text)
        XCTAssertTrue(texts.contains("Someone said boards cost $4,800."))
        XCTAssertTrue(texts.contains("Voice 3 is my note"))
        XCTAssertEqual(SummaryNames.mentions(in: content.gist!, people: content.people).map(\.personID), [7])
    }

    func testMissingMalformedAndPartialSummaryStillShowsStoredItems() throws {
        let (f, card) = try fixture()
        for body in ["not JSON", #"{"title":"Only a title"}"#, #"{"gist":"   "}"#] {
            try f.database.queue.write { db in try db.execute(sql: "UPDATE summary SET body=?", arguments: [body]) }
            let detail = try read(f, card)
            XCTAssertNil(detail.gist)
            XCTAssertEqual(detail.items.count, 3)
        }
        try f.database.queue.write { db in try db.execute(sql: "DELETE FROM summary") }
        XCTAssertEqual(try read(f, card).items.count, 3)
    }

    func testOwnerEditedTextRemainsAndDroppedAndDuplicateItemsStayOut() throws {
        let (f, card) = try fixture()
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE item SET owner_state='edited',text='Owner wording' WHERE id=1")
            try db.execute(sql: "UPDATE item SET owner_state='dropped' WHERE id=2")
            try db.execute(sql: "UPDATE item SET dup_of=1 WHERE id=3")
        }
        let detail = try read(f, card)
        XCTAssertEqual(detail.items.map(\.text), ["Owner wording"])
        XCTAssertEqual(RecapSummaryContent(detail: detail, conversation: card).sections.map(\.title), ["Cedar boards"])
    }

    func testFilesFollowHalfOpenAnchorsAcrossSplitAndExcludeOverlappingImport() throws {
        let (f, card) = try fixture()
        let here = try file(f, title: "Deck costs", start: 1, end: 4)
        let later = try file(f, title: "Later conversation", start: 30, end: 35)
        let lane = try f.importLane(uid: "rc2-import", recordedAt: f.t(0), duration: 30_000)
        try f.importChunk("An imported conversation", f.t(0), importID: lane, segment: 2)
        let imported = try file(f, title: "Imported notes", segment: 2, start: 1, end: 4)
        XCTAssertEqual(try read(f, card).files.map(\.uid), [here])
        var split = card
        split = RecapConversation(id: card.id, startMilliseconds: f.t(30), endMilliseconds: f.t(40), lines: [], conversationID: 41)
        XCTAssertEqual(try read(f, split).files.map(\.uid), [later])
        let importCard = RecapConversation(id: "import-rc2-import", startMilliseconds: f.t(0), endMilliseconds: f.t(30), lines: [], importID: lane)
        XCTAssertEqual(try read(f, importCard).files.map(\.uid), [imported])
    }

    func testImportSummaryResolvesLaneWithoutPendantID() throws {
        let (f, _) = try fixture()
        let lane = try f.importLane(uid: "rc2-import-summary", recordedAt: f.t(0), duration: 30_000)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,import_id) VALUES(42,?,?,'2026-05-28','closed',?)", arguments: [f.t(0), f.t(30), lane])
        }
        try f.summary(42, body: #"{"gist":"A separate import gist"}"#)
        let card = RecapConversation(id: "import-fixture", startMilliseconds: f.t(0), endMilliseconds: f.t(30), lines: [], importID: lane)
        XCTAssertEqual(try read(f, card).gist, "A separate import gist")
        XCTAssertTrue(try read(f, card).items.isEmpty)
    }

    func testMomentResolvesCurrentLineBySegmentAndOverlapAndSkipsGaps() throws {
        let (_, card) = try fixture()
        func source(_ segment: Int64, _ start: Double, _ end: Double) -> ProcessingStore.Source {
            .init(segmentID: segment, segmentUID: "fixture", startTime: SearchFixture.t(start), endTime: SearchFixture.t(end), quote: "q")
        }
        XCTAssertNil(RecapSummaryContent.moment(sources: [source(2, 0, 5), source(1, 5, 10)], conversation: card))
        XCTAssertEqual(RecapSummaryContent.moment(sources: [source(1, 12, 14)], conversation: card)?.offset, 12)
        XCTAssertEqual(RecapSummaryContent.moment(sources: [source(1, -2, 2)], conversation: card)?.offset, 0)
    }

    @MainActor private final class Playback: RecapAudioPlayback {
        var calls: [(Int64, TimeInterval)] = []
        func stop() {}
        func play(_ chunk: TranscriptChunk, offset: TimeInterval, rate: Float) async throws { calls.append((chunk.id, offset)) }
    }
    @MainActor private func model(_ f: SearchFixture) -> AskCoordinator {
        AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(keys: FakeKeys()))
    }
    @MainActor private func settle() async throws { try await Task.sleep(for: .milliseconds(450)) }
    @MainActor private func reveal(_ label: String, in view: UIView) async throws {
        let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label })
        if let window = view.window {
            let frame = window.convert(node.object.accessibilityFrame, from: window.screen.coordinateSpace)
            // In the unfolded layout the sidebar may also scroll. Reveal the target in
            // its own column, rather than changing the unrelated sidebar's position.
            guard let scroll = scrollViews(view).first(where: {
                let viewport = $0.convert($0.bounds, to: window)
                return $0.contentSize.height > $0.bounds.height && viewport.minX <= frame.midX && frame.midX <= viewport.maxX
            }) else { return }
            var target = scroll.convert(frame, from: window)
            target.size.height = min(target.height, scroll.bounds.height)
            scroll.scrollRectToVisible(target, animated: false)
            try await settle()
        }
    }
    @MainActor private func choose(_ label: String, in view: UIView) async throws {
        try await reveal(label, in: view)
        let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label && $0.isButton })
        XCTAssertTrue(node.object.accessibilityActivate(), label)
        try await settle()
    }

    @MainActor func testLivePageRefreshesSummaryAndFilesWithoutLosingTranscriptSelection() async throws {
        let (f, card) = try fixture()
        let root = NavigationStack { RecapView(conversation: card, playback: nil) }.environment(\.askCoordinator, model(f))
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await settle()
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Cedar boards, wider stairs, and footing photos by Friday." })
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Files" })
            try await choose("Transcript", in: view)
            try await f.database.queue.write { db in try db.execute(sql: "UPDATE summary SET body=?", arguments: [#"{"gist":"Updated gist"}"#]) }
            try file(f, title: "Fresh file", start: 1, end: 4)
            try await settle()
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Transcript" && $0.isSelected })
            try await choose("Summary", in: view)
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Updated gist" })
            try await choose("Files", in: view)
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("Open file: Fresh file") })
            try await f.database.queue.write { db in try db.execute(sql: "DELETE FROM made_item") }
            try await settle()
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Updated gist" })
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Files" })
        }
    }

    @MainActor func testSummaryTapPlaysCitedMomentAndSearchOpensTranscriptWithoutPlaying() async throws {
        let (f, card) = try fixture(), playback = Playback()
        let root = NavigationStack { RecapView(conversation: card, playback: playback) }.environment(\.askCoordinator, model(f))
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await settle()
            let point = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label.contains("Send Dan") && $0.isButton })
            XCTAssertTrue(point.object.accessibilityActivate())
            try await settle()
            XCTAssertEqual(playback.calls.first?.0, card.lines[1].id)
            XCTAssertEqual(playback.calls.first?.1, 0)
        }
        let searchPlayback = Playback()
        let focused = NavigationStack {
            RecapView(conversation: card, playback: searchPlayback,
                      focus: .init(segmentID: 1, startMilliseconds: f.t(10)))
        }.environment(\.askCoordinator, model(f))
        try await LiveAccessibility.host(focused, size: CGSize(width: 466, height: 678)) { view in
            try await settle()
            XCTAssertTrue(searchPlayback.calls.isEmpty)
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("I will send") && $0.isSelected })
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Transcript" && $0.isSelected })
        }
    }

    /// Actual SwiftUI + UIKit rendering at both Duo sizes, with the largest supported font.
    @MainActor func testRenderedPanelsInBothDuoPosesAndTextSizes() async throws {
        let (f, card) = try fixture()
        try file(f, title: "Deck costs", start: 1, end: 4)
        let previousOpen = UserDefaults.standard.object(forKey: "RecapSampleOpen")
        UserDefaults.standard.set(0, forKey: "RecapSampleOpen")
        defer {
            if let previousOpen { UserDefaults.standard.set(previousOpen, forKey: "RecapSampleOpen") }
            else { UserDefaults.standard.removeObject(forKey: "RecapSampleOpen") }
        }
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let coordinator = model(f)
                let root = RecapsList(conversations: [card], updatedAt: nil, playback: nil, sample: true)
                    .environment(\.askCoordinator, coordinator).environment(\.dynamicTypeSize, type)
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.locale, Locale(identifier: "en_US"))
                    .preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await settle()
                    let base = "\(pose)-\(font)"
                    try capture(view, name: "summary-" + base)
                    if type.isAccessibilitySize {
                        try await reveal("Cedar boards, wider stairs, and footing photos by Friday.", in: view)
                        try capture(view, name: "summary-content-" + base)
                    }
                    for text in ["Cedar boards", "Commitments", "Decisions", "AI may misstate. Check the transcript."] {
                        XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == text }, text)
                    }
                    for page in ["Transcript", "Files"] {
                        try await choose(page, in: view)
                        if type.isAccessibilitySize {
                            let label = page == "Files" ? "Open file: Deck costs, PDF" : TranscriptTimestamp.label(for: card.lines[0], in: card)! + ", Cedar boards cost about $4,800."
                            try await reveal(label, in: view)
                        }
                        try capture(view, name: page.lowercased() + "-" + base)
                        let nodes = LiveAccessibility.elements(in: view)
                        XCTAssertTrue(nodes.contains { $0.label == page && $0.isSelected })
                        if page == "Files" { XCTAssertTrue(nodes.contains { $0.label.contains("Open file: Deck costs") }) }
                    }
                    try await choose("Summary", in: view)
                    // The player is a safe-area inset over the scroll view, so the scroll range includes the adjusted
                    // insets: a summary shorter than the bounds can still need scrolling to clear the player.
                    for scroll in scrollViews(view) {
                        let bottom = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
                        guard bottom > -scroll.adjustedContentInset.top else { continue }
                        XCTAssertTrue(scroll.isScrollEnabled, "The summary can be scrolled clear of the player")
                        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                    }
                    try await settle()
                    try capture(view, name: "summary-bottom-" + base)
                    let footer = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "AI may misstate. Check the transcript." })
                    let transport = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Playback position" })
                    XCTAssertFalse(footer.object.accessibilityFrame.intersects(transport.object.accessibilityFrame))
                }
            }
        }
    }
    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
    }
    @MainActor private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("RC2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let nodes = LiveAccessibility.elements(in: view)
        try nodes.map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}

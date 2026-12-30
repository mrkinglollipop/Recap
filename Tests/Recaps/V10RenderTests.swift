import XCTest
import SwiftUI
@testable import Recap

@MainActor final class V10RenderTests: XCTestCase {
    private var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V10-shots")
    }
    private func save(_ view: UIView, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map {
            "\($0.label) | \($0.object.accessibilityFrame)"
        }.joined(separator: "\n").write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    private func node(_ label: String, in view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, label)
    }
    /// A transcript line. The recap page opens on Summary at every width (#707), so when the line is not there the
    /// Transcript tab is chosen first; the rows are lazy (SEP1), so a line below the screen is scrolled to.
    private func line(_ line: TranscriptChunk, in view: UIView) throws -> LiveAccessibility.Node {
        let isLine: (LiveAccessibility.Node) -> Bool = { $0.isButton && $0.label.hasSuffix(", " + line.text) }
        if let found = LiveAccessibility.revealed(in: view, where: isLine) { return found }
        if let tab = LiveAccessibility.elements(in: view).first(where: { $0.label == "Transcript" && $0.isButton }) {
            _ = tab.object.accessibilityActivate()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        return try XCTUnwrap(LiveAccessibility.revealed(in: view, where: isLine), line.text)
    }
    private func player(_ view: UIView) throws -> LiveAccessibility.Node {
        let players = LiveAccessibility.elements(in: view).filter { $0.isButton && ["Play audio", "Pause audio"].contains($0.label) }
        XCTAssertEqual(players.count, 1)
        return try XCTUnwrap(players.first)
    }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls)
    }

    func testReadingMatrixAndSharedPlayer() async throws {
        let (fixture, card, _) = try V5RenderTests.fixture()
        let asks = AskCoordinator(database: fixture.database, service: nil,
                                  choices: AskModelSettings(defaults: try AccountSettings(database: fixture.database)))
        for (pose, size, regular) in [("folded", CGSize(width: 466, height: 678), false),
                                      ("unfolded", CGSize(width: 951, height: 669), true),
                                      ("17-pro-max", CGSize(width: 440, height: 956), false)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let root = NavigationStack {
                        RecapView(conversation: card, playback: nil, speakerStore: SB5Fixtures(count: 2))
                    }.environment(\.askCoordinator, asks).environment(\.dynamicTypeSize, type)
                        .environment(\.horizontalSizeClass, regular ? .regular : .compact).preferredColorScheme(scheme)
                    try await LiveAccessibility.host(root, size: size, sizeClass: regular ? .regular : .compact) { view in
                        try await Task.sleep(for: .milliseconds(600))
                        let name = "reading-\(pose)-\(font)-\(mode)"
                        try save(view, name + "-top")
                        let transcript = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Transcript" && $0.isButton })
                        XCTAssertTrue(transcript.object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(250))
                        let line = try line(card.lines[0], in: view)
                        XCTAssertTrue(line.object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(250))
                        let play = try player(view).object.accessibilityFrame
                        let speed = try node("Playback speed", in: view).object.accessibilityFrame
                        XCTAssertEqual(play.midY, speed.midY, accuracy: 2)
                        XCTAssertTrue(view.window!.bounds.contains(play))
                        if let scroll = scrolls(view).first(where: { $0.contentSize.height > $0.bounds.height + 20 }) {
                            scroll.setContentOffset(CGPoint(x: 0, y: min(350, scroll.contentSize.height - scroll.bounds.height)), animated: false)
                        }
                        try await Task.sleep(for: .milliseconds(150))
                        XCTAssertEqual(try player(view).object.accessibilityFrame.minY, play.minY, accuracy: 1)
                        try save(view, name + "-reading")
                    }
                }
            }
        }
    }

    func testSidebarToggleKeepsPlaybackAndSelectedLineVisible() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let card = RecapSampleDay.conversations()[0]
        let root = RecapsList(conversations: [card], updatedAt: nil, playback: nil, sample: true,
                              onDelete: { _, _ in }, initialSelection: card.id)
            .environment(\.scenePhase, .active)
        try await LiveAccessibility.host(root, size: CGSize(width: 951, height: 669), sizeClass: .regular) { view in
            try await Task.sleep(for: .milliseconds(500))
            let hide = try node("Hide Sidebar", in: view)
            XCTAssertTrue(hide.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(700))

            // Tapping a line plays from it.
            let playingLine = try line(card.lines[0], in: view)
            XCTAssertTrue(playingLine.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(try player(view).label, "Pause audio")

            // Showing the sidebar keeps playback going.
            XCTAssertTrue(LiveAccessibility.activate(try node("Show Sidebar", in: view)))
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(try player(view).label, "Pause audio")

            // Selected lines stay selected and on screen across the toggle. Select Lines pauses on purpose (DL1:
            // selecting is for deleting part of a recording), so this half no longer expects audio to keep playing.
            XCTAssertTrue(LiveAccessibility.activate(try node("Hide Sidebar", in: view)))
            try await Task.sleep(for: .milliseconds(700))
            let selectedLine = try line(card.lines[0], in: view)
            let select = try XCTUnwrap(selectedLine.object.accessibilityCustomActions?.first { $0.name == "Select Lines" })
            _ = try XCTUnwrap(select.actionHandler)(select)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(try player(view).label, "Play audio")
            XCTAssertTrue(LiveAccessibility.activate(try node("Show Sidebar", in: view)))
            try await Task.sleep(for: .milliseconds(700))
            let retained = try line(card.lines[0], in: view)
            XCTAssertTrue(retained.isSelected)
            XCTAssertTrue(try XCTUnwrap(view.window).bounds.intersects(retained.object.accessibilityFrame))
        }
    }
}

import XCTest
import SwiftUI
@testable import Recap

@MainActor final class V67RenderTests: XCTestCase {
    private let texts = [
        "If we go cedar we’re looking at around forty-eight hundred for the boards. Composite was about five.",
        "Cedar’s fine. I’d rather it look like wood. Can we seal it this fall?",
        "Not this late. It needs to dry out first, so spring.",
        "And the stairs?",
        "If you go five foot wide they line up with the patio door.",
        "Work can start the week of the twenty-third, if the lumber shows up."
    ]
    private var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V67-shots")
    }
    private func capture(_ view: UIView, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map {
            "\($0.label) | \($0.object.accessibilityValue ?? "") | \($0.object.accessibilityHint ?? "") | \($0.object.accessibilityFrame)"
        }.joined(separator: "\n").write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    private func scrollViews(_ view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
    private func detailScrollView(_ view: UIView) -> UIScrollView? {
        scrollViews(view).filter { $0.contentSize.height > $0.bounds.height + 20 }
            .max { $0.convert($0.bounds, to: view).minX < $1.convert($1.bounds, to: view).minX }
    }
    private func node(_ label: String, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label == label }, "Missing \(label)")
    }
    private func line(_ id: Int64, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.isButton && $0.label.hasSuffix(texts[Int(id) - 1]) })
    }
    private func assertPlayer(_ view: UIView) throws -> CGRect {
        let play = try node("Pause audio", view).object.accessibilityFrame
        let slider = try node("Playback position", view).object.accessibilityFrame
        let speed = try node("Playback speed", view).object.accessibilityFrame
        for frame in [play, slider, speed] {
            XCTAssertTrue(view.window!.bounds.contains(frame), "Player remains on screen: \(frame)")
            XCTAssertGreaterThanOrEqual(frame.width, 43.5)
            XCTAssertEqual(frame.midY, play.midY, accuracy: 2, "One player row at every size")
        }
        // UIKit reports the native slider's 31-point thumb frame; its SwiftUI row is 44 points high.
        for frame in [play, speed] { XCTAssertGreaterThanOrEqual(frame.height, 43.5) }
        XCTAssertLessThan(play.maxX, slider.minX)
        XCTAssertLessThan(slider.maxX, speed.minX)
        return play
    }
    func testTranscriptAndPinnedPlayerMatrix() async throws {
        let start = 1_794_573_000.0
        let lines = texts.enumerated().map { index, text in
            TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: start + Double(index * 60),
                            end: start + Double(index * 60 + 59), text: text, audioPath: "")
        }
        let card = RecapConversation(id: "v67", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 840) * 1000),
                                     lines: lines, conversationID: 1, aiTitle: "Cedar or composite for the deck")
        for (pose, size, width) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                    ("unfolded", CGSize(width: 951, height: 669), .regular),
                                    ("17-pro-max", CGSize(width: 440, height: 956), .compact)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let fake = PT1BRenderTests.FakeSpeakers(third: PT1BRenderTests.unknown)
                    let detail = RecapView(conversation: card, playback: nil,
                        focus: .init(segmentID: 1, startMilliseconds: Int64(start * 1000)), speakerStore: fake)
                    let root: AnyView
                    if width == .regular {
                        root = AnyView(NavigationSplitView {
                            List { RecapCard(meta: "Today · 14 min", title: card.title, gist: "Cedar for the boards; sealing waits for spring.") }
                                .navigationTitle("Recaps")
                        } detail: { detail })
                    } else { root = AnyView(NavigationStack { detail }) }
                    let styled = root.environment(\.horizontalSizeClass, width).environment(\.dynamicTypeSize, type)
                        .preferredColorScheme(scheme)
                    try await LiveAccessibility.host(styled, size: size, sizeClass: width == .regular ? .regular : .compact) { view in
                        try await Task.sleep(for: .milliseconds(600))
                        XCTAssertTrue(try line(1, view).object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(500))
                        let initial = try assertPlayer(view)
                        for label in ["Speaker, Dan", "Speaker, Me"] {
                            let target = try node(label, view).object.accessibilityFrame
                            XCTAssertGreaterThanOrEqual(target.width, 43.5)
                            XCTAssertGreaterThanOrEqual(target.height, 43.5)
                        }
                        let body = try line(1, view).object.accessibilityFrame
                        let name = try node("Speaker, Dan", view).object.accessibilityFrame
                        XCTAssertEqual(body.minX, name.minX, accuracy: 1, "Header and body share one edge")
                        XCTAssertLessThan(name.minY, body.minY)
                        try capture(view, "transcript-\(pose)-\(font)-\(mode)")
                        XCTAssertTrue(try line(1, view).object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(100))
                        XCTAssertEqual(try line(1, view).object.accessibilityHint, "Resumes audio")
                        XCTAssertTrue(try line(6, view).object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(500))
                        let scrolled = try assertPlayer(view)
                        XCTAssertEqual(scrolled.minY, initial.minY, accuracy: 1, "Scrolling does not move the player")
                        XCTAssertEqual(try line(6, view).object.accessibilityHint, "Pauses audio")
                        try capture(view, "transcript-\(pose)-\(font)-\(mode)-last-turn")
                        XCTAssertTrue(try line(6, view).object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(100))
                        XCTAssertNotNil(try node("Play audio", view))
                        // The first chunk of the multi-chunk turn must target its body, not the whole group.
                        XCTAssertTrue(try line(5, view).object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(500))
                        XCTAssertTrue(view.window!.bounds.contains(try line(5, view).object.accessibilityFrame))
                        _ = try assertPlayer(view)
                        if let scroll = detailScrollView(view) {
                            let name = try node("Speaker 3, not named", view).object.accessibilityFrame
                            let delta = name.minY - scroll.convert(scroll.bounds, to: nil).minY - RecapSpacing.medium
                            scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y + delta), animated: false)
                            try await Task.sleep(for: .milliseconds(120))
                        }
                        try capture(view, "transcript-\(pose)-\(font)-\(mode)-turn-start")
                        XCTAssertTrue(try line(5, view).object.accessibilityActivate())
                        try await Task.sleep(for: .milliseconds(100))
                        XCTAssertNotNil(try node("Play audio", view))
                        if let scroll = detailScrollView(view) {
                            scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
                            try await Task.sleep(for: .milliseconds(120))
                        }
                        try capture(view, "transcript-\(pose)-\(font)-\(mode)-top")
                    }
                }
            }
        }
    }
}

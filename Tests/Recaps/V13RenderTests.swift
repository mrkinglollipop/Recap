import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// Real V13 views in the three approved viewports; all text and people are synthetic.
@MainActor final class V13RenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact),
        ("unfolded", .init(width: 951, height: 669), .regular),
        ("17-pro-max", .init(width: 440, height: 956), .compact)
    ]
    private let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V13-shots")

    func testVoicesAndPickerAcrossApprovedSizesTypeAndAppearance() async throws {
        for (pose, size, sizeClass) in poses {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (color, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let groups = UnknownVoicesModel(store: VRBRenderTests.Fake())
                    await groups.reload()
                    let learnedStore = SPK1RenderTests.Fake(); learnedStore.withChecks = false
                    let learned = PersonVoiceModel(personID: 1, store: learnedStore, name: "Me", isSelf: true)
                    await learned.reload()
                    let speaker = try XCTUnwrap(groups.groups.first?.speaker)
                    let playback = VRBRenderTests.Playback()
                    // int2: PPL3 removed the named page's review backlog and its global Not People/Dismissed
                    // sections, so V13's "review" and "suppressed" screens no longer exist to render.
                    let screens: [(String, AnyView)] = [
                        ("library", AnyView(UnknownVoicesPage(model: groups, playback: playback))),
                        // 02b10f04 replaced the opened voice card with the listen-first sheet ("picker" below),
                        // so the library no longer has an "opened" detail to render.
                        ("learned", AnyView(NavigationStack { VoicePage(name: "Me", model: learned, playback: playback) })),
                        ("picker", AnyView(WhoIsThisSheet(speaker: speaker, model: groups.speakers, playback: playback)))
                    ]
                    for (screen, content) in screens {
                        let name = "\(screen)-\(pose)-\(font)-\(color)"
                        try await host(content, size: size, sizeClass: sizeClass, type: type, scheme: scheme) { view in
                            if screen == "learned" {
                                try await reveal("Play Clip", in: view, quoteSpace: type.isAccessibilitySize ? 300 : 0)
                            }
                            let nodes = LiveAccessibility.elements(in: view)
                            XCTAssertFalse(nodes.isEmpty, name)
                            if screen != "library" || sizeClass == .regular {
                                // An unselected unfolded library intentionally has no clip in its detail pane.
                                if screen != "library" {
                                    let play = try self.node("Play Clip", view)
                                    self.assertTarget(play, name)
                                }
                            }
                            if screen == "picker" {
                                let play = try self.node("Play Clip", view)
                                let quote = try XCTUnwrap(nodes.first { $0.label == "“We can pour the footings Thursday if it stays dry.”" }, name)
                                XCTAssertGreaterThanOrEqual(quote.object.accessibilityFrame.minX, play.object.accessibilityFrame.maxX, name)
                                XCTAssertFalse(quote.object.accessibilityFrame.intersects(play.object.accessibilityFrame), name)
                                self.assertTarget(try self.node("Next Clip", view), name)
                            }
                            try self.capture(view, name)
                        }
                    }
                }
            }
        }
    }

    func testClipControlsPlayPauseAndAdvanceTheQuote() async throws {
        let playback = VRBRenderTests.Playback()
        let first = SpeakerClip(segmentID: 1, audioPath: "fixture", start: 0, end: 8_000)
        let second = SpeakerClip(segmentID: 2, audioPath: "fixture", start: 0, end: 6_000)
        let view = ClipHarness(clips: [first, second], playback: playback)
        try await LiveAccessibility.host(view, size: poses[0].1) { hosted in
            XCTAssertTrue(try self.node("Play Clip", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(playback.played, first)
            let pause = try self.node("Pause Clip", hosted)
            XCTAssertTrue(pause.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertGreaterThan(playback.stops, 0)
            XCTAssertTrue(try self.node("Next Clip", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(try self.node("Next Clip", hosted).object.accessibilityValue, "2 of 2")
            _ = try self.node("“Second quote”", hosted)
            XCTAssertTrue(try self.node("Play Clip", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(playback.played, second)
            try self.capture(hosted, "clip-playing-second")
        }
    }

    func testMissingClipAndUnavailablePlayback() async throws {
        for (pose, size, sizeClass) in poses {
            let view = AnyView(NavigationStack { List {
                SpeakerClipPlayer(clips: [], index: .constant(0), playback: nil, quote: { _ in "" })
            } })
            try await host(view, size: size, sizeClass: sizeClass, type: .accessibility5, scheme: .dark) { hosted in
                _ = try self.node("No clip to play", hosted)
                let play = try self.node("Play Clip", hosted)
                XCTAssertTrue(play.traits.contains(.notEnabled))
                XCTAssertTrue(try self.node("Next Clip", hosted).traits.contains(.notEnabled))
                try self.capture(hosted, "clip-empty-\(pose)-AX5-dark")
            }
        }
    }

    /// Audit: a clip's quote is every transcript line it overlaps, and a line can be a whole 30-second
    /// chunk. The "Who Is This?" sheet must still show the people to pick on its first screen at the
    /// default size, and within one scroll at AX5.
    func testLongQuoteLeavesThePeopleOnTheFirstScreen() async throws {
        let long = Array(repeating: "We can pour the footings Thursday if it stays dry, and then frame the deck on Monday.", count: 8)
            .joined(separator: " ")
        for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
            let groups = UnknownVoicesModel(store: VRBRenderTests.Fake())
            await groups.reload()
            for clip in groups.speakers.quotes.keys { groups.speakers.quotes[clip] = long }
            let speaker = try XCTUnwrap(groups.groups.first?.speaker)
            let sheet = AnyView(WhoIsThisSheet(speaker: speaker, model: groups.speakers, playback: VRBRenderTests.Playback()))
            try await host(sheet, size: poses[0].1, sizeClass: .compact, type: type, scheme: .light) { view in
                if let someoneElse = LiveAccessibility.elements(in: view).first(where: { $0.identifier == "speaker.someoneElse" }) {
                    XCTAssertTrue(someoneElse.object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(300))
                }
                let nodes = LiveAccessibility.elements(in: view)
                let screen = view.convert(view.bounds, to: nil)
                let quote = try XCTUnwrap(nodes.first { $0.label.hasPrefix("“We can pour") }, font)
                if type.isAccessibilitySize {
                    // Keep the quote below 80% of the folded screen at the largest text size.
                    XCTAssertLessThan(quote.object.accessibilityFrame.height, screen.height * 0.8, font)
                    // The listen-first sheet puts the clip first by design, so at AX5 the people start
                    // below it; they must still be one scroll away.
                    let revealed = try await LiveAccessibility.reveal("Me", in: view)
                    let me = try XCTUnwrap(revealed, "\(font): missing Me")
                    XCTAssertTrue(me.isButton, font)
                } else {
                    let me = try XCTUnwrap(nodes.first { $0.isButton && $0.label == "Me" }, "\(font): missing Me")
                    XCTAssertTrue(screen.contains(me.object.accessibilityFrame), "\(font): Me is pushed off the first screen by the quote")
                }
            }
        }
    }

    private struct ClipHarness: View {
        let clips: [SpeakerClip]
        let playback: SpeakerClipPlayback
        @State private var index = 0
        var body: some View {
            SpeakerClipPlayer(clips: clips, index: $index, playback: playback,
                              quote: { $0.segmentID == 1 ? "First quote" : "Second quote" })
        }
    }
    private func node(_ label: String, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, "Missing \(label)")
    }
    private func assertTarget(_ node: LiveAccessibility.Node, _ name: String) {
        XCTAssertTrue(node.isButton, name)
        XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.width, 43.5, name)
        XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height, 43.5, name)
    }
    private func reveal(_ label: String, in view: UIView, quoteSpace: CGFloat) async throws {
        func scrolls(_ root: UIView) -> [UIScrollView] { (root as? UIScrollView).map { [$0] } ?? root.subviews.flatMap(scrolls) }
        for _ in 0..<20 {
            // Leave room for the AX5 quote, rather than capturing the first sliver of its play control.
            let visible = view.convert(view.bounds, to: nil).inset(by: .init(top: 80, left: 0, bottom: quoteSpace, right: 0))
            if LiveAccessibility.elements(in: view).contains(where: { $0.label == label && visible.contains($0.object.accessibilityFrame) }) { return }
            let candidates = scrolls(view)
            guard !candidates.isEmpty else { break }
            // A split view has separate list scrollers; their traversal order does not identify the detail.
            for scroll in candidates {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(.init(x: 0, y: min(scroll.contentOffset.y + 150, bottom)), animated: false)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        // A short list may already be at its bottom with the whole clip visible. The extra quote
        // framing margin is a preference, not a requirement to invent more scrollable content.
        let bounds = view.convert(view.bounds, to: nil)
        if LiveAccessibility.elements(in: view).contains(where: { $0.label == label && bounds.contains($0.object.accessibilityFrame) }) { return }
        XCTFail("Could not reveal \(label)")
    }
    private func host(_ view: AnyView, size: CGSize, sizeClass: UserInterfaceSizeClass, type: DynamicTypeSize,
                      scheme: ColorScheme, body: (UIView) async throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = view.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
            .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
            .frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        host.view.layoutIfNeeded()
        try await body(host.view)
    }
    private func capture(_ view: UIView, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let nodes = LiveAccessibility.elements(in: view)
        try nodes.map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
        let elements = nodes.enumerated().map { index, node -> [String: Any] in
            let r = node.object.accessibilityFrame
            return ["id": "node-\(index)", "label": node.label, "role": node.isButton ? "button" : "text",
                    "interactive": node.isButton, "rect": ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height]]
        }
        let state: [String: Any] = ["name": name, "viewport": ["width": view.bounds.width, "height": view.bounds.height], "elements": elements]
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(state), options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appendingPathComponent(name + "-geometry.json"))
    }
}

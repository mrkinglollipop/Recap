import XCTest
import SwiftUI
@testable import Recap

/// CS2 (R173): the Show hidden list, as Home renders it with hidden conversations shown, folded and
/// unfolded at default and the largest Dynamic Type. Each hidden row says why it was hidden; the
/// owner's own hide reads "Not a conversation". Screens and accessibility trees land in CS2-shots/.
final class CS2RenderTests: XCTestCase {
    private func day(_ hour: Int, _ minute: Int) -> Int64 {
        var parts = DateComponents(); parts.year = 2026; parts.month = 11; parts.day = 12; parts.hour = hour; parts.minute = minute
        return Int64(Calendar.current.date(from: parts)!.timeIntervalSince1970 * 1000)
    }
    private func spoken(_ id: String, _ start: Int64, _ minutes: Int64, title: String, gist: String) -> RecapConversation {
        let line = TranscriptChunk(id: Int64(start / 1000), segmentID: 1, start: Double(start) / 1000, end: Double(start) / 1000 + 20,
                                   text: title, audioPath: "")
        return RecapConversation(id: id, startMilliseconds: start, endMilliseconds: start + minutes * 60_000, lines: [line],
                                 aiTitle: title, aiGist: gist)
    }
    private func hidden(_ id: String, _ start: Int64, seconds: Int64, reason: String?) -> RecapConversation {
        RecapConversation(id: id, startMilliseconds: start, endMilliseconds: start + seconds * 1000, lines: [],
                          isAmbient: true, hiddenReason: reason)
    }

    @MainActor func testShowHiddenListsEachReasonFoldedUnfoldedDefaultAndLargestText() async throws {
        let values = [
            spoken("a", day(17, 5), 24, title: "Planning the kitchen order", gist: "Settled on the boards and a Friday delivery."),
            hidden("tv", day(18, 40), seconds: 1_260, reason: "media"),
            hidden("hall", day(19, 2), seconds: 8, reason: "brief"),
            spoken("b", day(19, 30), 11, title: "Weekend plans with Sam", gist: "Saturday hike if the weather holds."),
            hidden("hum", day(20, 15), seconds: 300, reason: "background"),
            hidden("solo", day(20, 50), seconds: 95, reason: "alone"),
            hidden("mine", day(21, 20), seconds: 140, reason: nil),
        ]
        let rows = values.filter(\.isAmbient)
        let expected = ["TV or radio", "Brief exchange", "Background noise", "Talking alone or to an assistant"]
        XCTAssertEqual(rows.compactMap(\.hiddenReason).map { ConversationRules.Reason.label($0) }, expected)
        for (pose, size, widthClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                          ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                // HOM3: hidden conversations live in the Hidden list, pushed from Home's Library.
                let home = RecapsList(conversations: values, updatedAt: nil, playback: nil, sample: true, initialPage: .hidden)
                try await capture(home, name: "show-hidden-\(pose)-\(text)", size: size, widthClass: widthClass, type: type, rows: rows)
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                             type: DynamicTypeSize, rows: [RecapConversation]) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, widthClass)
            .environment(\.locale, Locale(identifier: "en_US")).environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .dark
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("CS2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scale = window.screen.scale
        var seen: [String: CGFloat] = [:], tree: [[String: Any]] = []
        func record(_ nodes: [LiveAccessibility.Node]) {
            for node in nodes {
                let rect = node.object.accessibilityFrame
                if node.isButton, rows.contains(where: { $0.accessibilityLabel == node.label }) { seen[node.label] = (rect.height * scale).rounded() / scale }
                if !tree.contains(where: { ($0["label"] as? String) == node.label }) {
                    tree.append(["label": node.label, "header": node.isHeader, "button": node.isButton,
                                 "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height])
                }
            }
        }
        record(LiveAccessibility.elements(in: host.view))
        try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + ".png"))
        if let scroll = scrollViews(host.view).first, scroll.contentSize.height > scroll.bounds.height {
            // A lazy List grows its content size as it scrolls, so the bottom is read again on each page.
            var bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
            var offset = min(bottom, scroll.bounds.height * 0.8), page = 1
            while offset > 0, page < 20 {
                scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try await Task.sleep(for: .milliseconds(200)); host.view.layoutIfNeeded()
                record(LiveAccessibility.elements(in: host.view))
                try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + "-scroll\(page).png"))
                bottom = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                if offset >= bottom { break }
                offset = min(bottom, offset + scroll.bounds.height * 0.8); page += 1
            }
        }
        for row in rows {
            let height = try XCTUnwrap(seen[row.accessibilityLabel], "\(name) must expose the hidden row \(row.accessibilityLabel): \(tree.map { $0["label"] ?? "" })")
            XCTAssertGreaterThanOrEqual(height, 44, "\(name): \(row.accessibilityLabel) is a 44 pt target")
        }
        XCTAssertTrue(seen.keys.contains { $0.hasPrefix("Not a conversation, TV or radio, ") }, name)
        XCTAssertTrue(seen.keys.contains { $0.hasPrefix("Not a conversation, Brief exchange, ") }, name)
        XCTAssertTrue(seen.keys.contains { $0.hasPrefix("Not a conversation, Background noise, ") }, name)
        XCTAssertTrue(seen.keys.contains { $0.hasPrefix("Not a conversation, Talking alone or to an assistant, ") }, name)
        XCTAssertTrue(seen.keys.contains { $0.hasPrefix("Not a conversation, ") && $0.split(separator: ",").count == 3 }, "\(name): the owner's own hide")
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(["viewport": ["width": size.width, "height": size.height], "type": "\(type)", "elements": tree]),
                                   options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
    }
    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
    }
    @MainActor private func snapshot(_ view: UIView, size: CGSize, url: URL) throws {
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: url)
    }
}

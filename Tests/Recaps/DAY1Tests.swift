import XCTest
import SwiftUI
@testable import Recap

final class DAY1Tests: XCTestCase {
    func testHumanDurations() {
        XCTAssertEqual(MicSleepPresentation.duration(0), "<1 min")
        XCTAssertEqual(MicSleepPresentation.duration(59), "<1 min")
        XCTAssertEqual(MicSleepPresentation.duration(60), "1 min")
        XCTAssertEqual(MicSleepPresentation.duration(3180), "53 min")
        XCTAssertEqual(MicSleepPresentation.duration(3600), "1 hr")
        XCTAssertEqual(MicSleepPresentation.duration(3900), "1 hr 5 min")
    }

    /// GAP1: the day page carries no mic-asleep list; Capture diagnostics keeps the day's total.
    @MainActor func testReturnControlAndNoCaptureGapsAllRenderVariants() async throws {
        let content = DayPageContent(title: "Today", meta: "Friday, Nov 13", paragraph: "A quiet morning at home.", sections: [])
        XCTAssertFalse(DayPageElement.elements(content).contains(.section("Capture gaps")))
        for (pose, size, widthClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                          ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (color, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let day = NavigationStack {
                        DayPage(content: content, playback: nil).modifier(DayPageReturnControl {})
                    }
                    try await capture(day, name: "day-\(pose)-\(text)-\(color)", size: size,
                                      widthClass: widthClass, type: type, scheme: scheme,
                                      required: ["Back to Recaps", "A quiet morning"])
                }
            }
        }
    }
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                             type: DynamicTypeSize, scheme: ColorScheme, required: [String]) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, widthClass)
            .environment(\.locale, Locale(identifier: "en_US")).environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        for word in required {
            XCTAssertTrue(nodes.contains { $0.label.contains(word) }, "\(name) must expose \(word): \(nodes)")
        }
        XCTAssertFalse(nodes.contains { $0.label.localizedCaseInsensitiveContains("capture gaps") || $0.label.hasPrefix("Mic asleep") })
        let back = try XCTUnwrap(nodes.first { $0.label == "Back to Recaps" && $0.isButton })
        let backFrame = back.object.accessibilityFrame
        XCTAssertGreaterThan(backFrame.width, 0)
        XCTAssertGreaterThan(backFrame.height, 0)
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("build/gap1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tree: [[String: Any]] = nodes.map {
            let rect = $0.object.accessibilityFrame
            return ["label": $0.label, "header": $0.isHeader, "button": $0.isButton,
                    "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(["viewport": ["width": size.width, "height": size.height], "elements": tree]),
                                   options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
        try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + ".png"))
        if let scroll = scrollViews(host.view).first, scroll.contentSize.height > scroll.bounds.height {
            let bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
            var offset = min(bottom, scroll.bounds.height * 0.8), page = 1
            while offset > 0 {
                scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try await Task.sleep(for: .milliseconds(150)); host.view.layoutIfNeeded()
                try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + "-scroll\(page).png"))
                if offset >= bottom { break }
                offset = min(bottom, offset + scroll.bounds.height * 0.8); page += 1
            }
        }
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

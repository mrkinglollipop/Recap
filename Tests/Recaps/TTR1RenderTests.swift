import XCTest
import SwiftUI
@testable import Recap

/// TTR1: "Things to Remember" on the real day page, folded and unfolded in light and dark mode.
final class TTR1RenderTests: XCTestCase {
    @MainActor func testThingsToRememberOnTheDayPage() async throws {
        let recaps = RecapSampleDay.conversations()
        let today = DayNavigation(conversations: recaps).today
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        for (color, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let day = NavigationStack {
                DayPageDetail(source: DaySample.source(recaps, remember: true), day: today, playback: nil, conversations: recaps, openRecap: { _ in })
            }
            try await capture(day, name: "folded-" + color, size: CGSize(width: 466, height: 678), width: .compact, scheme: scheme)
            try await capture(day, name: "folded-full-" + color, size: CGSize(width: 466, height: 1080), width: .compact, scheme: scheme)
            UserDefaults.standard.set(true, forKey: "RecapSampleOpenDay")
            let home = RecapsList(conversations: recaps, updatedAt: nil, playback: nil, sample: true,
                                  dayPage: DaySample.source(recaps, remember: true))
            do {
                try await capture(home, name: "unfolded-" + color, size: CGSize(width: 951, height: 669), width: .regular, scheme: scheme)
            } catch {
                UserDefaults.standard.removeObject(forKey: "RecapSampleOpenDay")
                throw error
            }
            UserDefaults.standard.removeObject(forKey: "RecapSampleOpenDay")
        }
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, width: UserInterfaceSizeClass, scheme: ColorScheme) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, .large).environment(\.horizontalSizeClass, width)
            .environment(\.locale, Locale(identifier: "en_US")).environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.traitOverrides.horizontalSizeClass = width == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        XCTAssertTrue(nodes.contains { $0.label == "Things to Remember" && $0.isHeader }, "\(name) has no section: \(nodes)")
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/TTR1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
}

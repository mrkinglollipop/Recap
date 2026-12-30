import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class EXP1SettingsRenderTests: XCTestCase {
    @MainActor func testSettingsDataRowLightDarkDefaultAndLargestText() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("EXP1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        for (mode, style, scheme) in [("light", UIUserInterfaceStyle.light, ColorScheme.light), ("dark", .dark, .dark)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let size = CGSize(width: 466, height: 900)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: size)
                window.traitOverrides.horizontalSizeClass = .compact
                window.overrideUserInterfaceStyle = style
                let view = List { ShareDataSettingsSection(model: ShareDataExportModel()) }
                    .environment(\.horizontalSizeClass, .compact).environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                let host = UIHostingController(rootView: view)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
                host.view.layoutIfNeeded()
                try await Task.sleep(nanoseconds: 500_000_000)
                func scrolls(_ view: UIView) -> [UIScrollView] {
                    (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
                }
                for _ in 0..<12 {
                    for scroll in scrolls(host.view) where scroll.contentSize.height > scroll.bounds.height {
                        let bottom = max(-scroll.adjustedContentInset.top,
                            scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                    }
                    host.view.layoutIfNeeded()
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                let nodes = LiveAccessibility.elements(in: host.view)
                XCTAssertTrue(nodes.contains { $0.label == "Share a Copy of My Data" && $0.isButton })
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    XCTAssertTrue(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("settings-\(mode)-\(typeName).png"))
                let geometry = nodes.map { ["label": $0.label, "frame": String(describing: $0.object.accessibilityFrame)] }
                try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: [.prettyPrinted, .sortedKeys])
                    .write(to: root.appendingPathComponent("settings-\(mode)-\(typeName).json"))
            }
        }
    }
}

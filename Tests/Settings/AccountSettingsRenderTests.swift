import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// Existing Settings screens, now backed by SQLite. No new account UI is introduced.
final class AccountSettingsRenderTests: XCTestCase {
    @MainActor func testDatabaseSettingsFoldedUnfoldedDefaultAndLargestType() async throws {
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        store.set(true, forKey: "processing.onDeviceOnly")
        let settings = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("A7S-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width:466,height:678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width:951,height:669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let view = ProviderSettingsView(settings: settings, importModel: ImportsModel(sample: true))
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
                try await capture(view, root: root, name: "settings-\(pose)-\(typeName)", size: size, sizeClass: sizeClass)
            }
        }
        XCTAssertTrue(store.bool(forKey: "processing.onDeviceOnly"))
    }
    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin:.zero,size:size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view.frame(width:size.width,height:size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; host.view.frame = CGRect(origin:.zero,size:size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds:500_000_000)
        var visited: [String] = []
        func save(_ suffix: String) throws {
            host.view.frame = CGRect(origin:.zero,size:size); host.view.layoutIfNeeded()
            let nodes = LiveAccessibility.elements(in: host.view)
            visited += nodes.map(\.label)
            var drawn = false
            let image = UIGraphicsImageRenderer(size:size).image { _ in
                drawn = host.view.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true)
            }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to:root.appendingPathComponent(name+suffix+".png"))
            let tree: [[String:Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel":node.label, "type":node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame":["x":frame.minX,"y":frame.minY,"width":frame.width,"height":frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent(name+suffix+".json"))
        }
        try save("")
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
        }
        // Integrated recording rules and ASR model rows extend the virtualized Form at AX5.
        for step in 1...40 {
            for scroll in scrollViews(host.view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x:0,y:min(bottom,scroll.contentOffset.y + scroll.bounds.height * 0.7)),animated:false)
            }
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds:150_000_000)
            try save("-scroll\(step)")
        }
        XCTAssertTrue(visited.contains { $0.contains("Privacy") }, "Missing Privacy destination: \(name): \(visited)")
        XCTAssertTrue(visited.contains { $0.contains("Reminders") }, "Missing Reminders destination: \(name): \(visited)")
    }
}

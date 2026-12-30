import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class A4StatusRenderTests: XCTestCase {
    @MainActor func testStatusRowsFoldedUnfoldedAndLargestText() async throws {
        LiveAccessibility.enable()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("A4-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (pose, size) in [("folded", CGSize(width: 466, height: 678)), ("unfolded", CGSize(width: 951, height: 669))] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for status in [StoreStatus.ready, .notWriter, .full, .signedOut, .unreachable, .keyUnavailable, .proofRequired, .verificationFailed] {
                    let previous = scene.windows.first { $0.isKeyWindow }
                    let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
                    let content = NavigationStack {
                        Form {
                            Section("Account") {
                                ArchiveStatusContent(status: status, protectedThrough: 1_800_000_000_000)
                            }
                        }.navigationTitle("Settings")
                    }.environment(\.dynamicTypeSize, type).environment(\.colorScheme, .dark)
                    let host = UIHostingController(rootView: content.frame(width: size.width, height: size.height))
                    host.safeAreaRegions = []; window.rootViewController = host; window.overrideUserInterfaceStyle = .dark
                    window.makeKeyAndVisible(); defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
                    host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(100))
                    let nodes = LiveAccessibility.elements(in: host.view)
                    XCTAssertTrue(nodes.contains { $0.label.contains(ArchiveRuntime.text(status: status)) })
                    let name = "\(status.rawValue)-\(pose)-\(typeName)"
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
                    }
                    try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + ".png"))
                    let tree = nodes.map { node -> [String: Any] in
                        let frame = node.object.accessibilityFrame
                        return ["label": node.label, "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
                    }
                    try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(name + ".json"))
                    func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
                    let scrollable = scrollViews(host.view).filter { $0.contentSize.height > $0.bounds.height + 1 }
                    if !scrollable.isEmpty {
                        for scroll in scrollable { scroll.setContentOffset(CGPoint(x: 0, y: max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false) }
                        try await Task.sleep(for: .milliseconds(100))
                        let bottom = UIGraphicsImageRenderer(size: size).image { _ in host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
                        try XCTUnwrap(bottom.pngData()).write(to: root.appendingPathComponent(name + "-bottom.png"))
                        let bottomTree: [[String: Any]] = LiveAccessibility.elements(in: host.view).map { node in
                            let frame = node.object.accessibilityFrame
                            return ["label": node.label, "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
                        }
                        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(bottomTree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(name + "-bottom.json"))
                    }
                }
            }
        }
    }
}

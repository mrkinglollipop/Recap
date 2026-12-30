import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class AccountDeletionRenderTests: XCTestCase {
    @MainActor func testDeletionScreensFoldedUnfoldedDefaultLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V15-shots/A10-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let cloud = AccountDeletionTests.Fixture()
        let r2 = AccountDeletionTests.Fixture(store: "r2")
        let offline = AccountDeletionTests.Fixture(); offline.model.setOnline(false)
        let unavailable = AccountDeletionTests.Fixture(); unavailable.zone.fail = true
        await unavailable.model.delete(anchor: UIWindow())
        let sample = AccountDeletionState(requestedAt: 1794502800000, scheduledFor: 1795107600000, reason: "requested")
        let complete = AccountDeletionTests.Fixture(); complete.server.requestReply = sample
        await complete.model.delete(anchor: UIWindow())
        let failed = AccountDeletionTests.Fixture(); failed.eraseFails = true; await failed.model.delete(anchor: UIWindow())
        let other = AccountDeletionTests.Fixture()
        other.server.state = sample
        await other.model.refresh()
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (screen, fixture, headline, action) in [
                    ("icloud", cloud, "Delete Account", "Delete Account"),
                    ("r2", r2, "Delete Account", "Delete Account"),
                    ("offline", offline, "Delete Account", "Delete Account"),
                    ("icloud-unavailable", unavailable, "Delete Account", "Continue Deleting Account"),
                    ("requested", complete, "Deletion requested", "Done"),
                    ("erase-failed", failed, "Finish erasing this iPhone", "Try Erasing Again")
                ] {
                    let view = AccountDeletionView(model: fixture.model).environment(\.dynamicTypeSize, type)
                        .environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, .dark).preferredColorScheme(.dark)
                    try await capture(view, root: root, name: "\(screen)-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, headline: headline, action: action)
                }
                try await capture(AccountDeletionGate(model: other.model) { Color.black }.environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, .dark).preferredColorScheme(.dark), root: root,
                    name: "pending-banner-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, headline: "Account deletion requested", action: "Cancel Deletion")
                try await capture(AccountDeletionCancelView(model: other.model).environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, .dark).preferredColorScheme(.dark), root: root,
                    name: "cancel-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, headline: "Cancel account deletion?", action: "Continue with Apple")
            }
        }
    }
    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, headline: String, action: String) async throws {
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
        host.view.frame = CGRect(origin:.zero,size:size); host.view.layoutIfNeeded()
        var nodes = LiveAccessibility.elements(in: host.view)
        XCTAssertTrue(nodes.contains { $0.label == headline && $0.isHeader }, "\(name): heading missing: \(nodes)")
        XCTAssertTrue(nodes.contains { $0.label.contains(action) && $0.isButton }, "\(name): action missing: \(nodes)")
        var visitedNodes = nodes

        func save(_ suffix: String) throws {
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
        // Save the bottom of long AX5 forms too: a screenshot of only the title is not proof of reachable controls.
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scrolls = scrollViews(host.view)
        var scrolled = false
        for scroll in scrolls {
            let bottom = max(-scroll.adjustedContentInset.top,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
            if bottom > scroll.contentOffset.y+1 { scroll.setContentOffset(CGPoint(x:0,y:bottom),animated:false); scrolled = true }
        }
        if scrolled {
            try await Task.sleep(nanoseconds:200_000_000)
            nodes = LiveAccessibility.elements(in:host.view)
            visitedNodes += nodes
            try save("-bottom")
        }
        XCTAssertTrue(visitedNodes.contains { node in
            guard node.isButton, node.label.contains(action) else { return false }
            let f = node.object.accessibilityFrame
            return f.width >= 44 && f.height >= 44 && f.minX >= -1 && f.minY >= -1 && f.maxX <= size.width + 1 && f.maxY <= size.height + 1
        }, "\(name): required action must be fully reachable at 44 points")
    }
}

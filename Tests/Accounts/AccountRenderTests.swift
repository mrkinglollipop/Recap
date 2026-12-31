import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class AccountRenderTests: XCTestCase {
    @MainActor func testAccountScreensFoldedAndUnfoldedDefaultAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("V15-shots/K1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let welcome = try AccountTests.Fixture()
        let unavailable = try AccountTests.Fixture(); unavailable.remote.error = URLError(.cannotConnectToHost)
        await unavailable.model.signIn(anchor: UIWindow())
        let profile = try AccountTests.Fixture(); await profile.model.signIn(anchor: UIWindow())
        let existing = try AccountTests.Fixture(); existing.remote.created = false; await existing.model.signIn(anchor: UIWindow())
        let adoption = try AccountTests.Fixture(); await adoption.model.signIn(anchor: UIWindow())
        try adoption.model.saveProfile(name: "Mark", color: "Cyan")
        for (pose, size, sizeClass) in [("folded", CGSize(width:466,height:678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width:951,height:669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                // Leaving the sign-in screen clears the refusal, so each render needs its own refused account.
                let closed = try AccountTests.Fixture()
                closed.remote.beforeReply = { closed.remote.error = AccountError.signupsClosed }
                await closed.model.signIn(anchor: UIWindow())
                for (screen, fixture, headline, action) in [
                    ("welcome", welcome, "Recap", "Use Without an Account"),
                    ("server-unavailable", unavailable, "Can’t Reach Recap", "Try Again"),
                    ("signups-closed", closed, "New accounts aren’t open here", "Use Without an Account"),
                    ("name-color", profile, "Who uses this iPhone?", "Next"),
                    ("existing-account", existing, "Recap found your account", "Set Up Later"),
                    ("key-handoff", adoption, "Finish setting up", "Set Up Later")
                ] {
                    let view = AccountSetupView(account: fixture.model)
                        .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                        .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
                    try await capture(view, root: root, name: "\(screen)-\(pose)-\(typeName)", size: size,
                        sizeClass: sizeClass, headline: headline, action: action)
                }
                // Settings now has its own Account & Backup destination. SOESettingsRenderTests
                // covers its complete scrollable surface, including Sign Out at AX5.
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
        if !name.hasPrefix("account-settings-") {
            XCTAssertTrue(nodes.contains { $0.label.contains(action) && $0.isButton }, "\(name): action missing: \(nodes)")
        }
        var visitedNodes = nodes
        if name.hasPrefix("welcome") {
            let labels = nodes.map(\.label)
            let primary = try XCTUnwrap(labels.firstIndex { $0.contains("Use Without an Account") }, "\(name): no account-free start")
            if let apple = labels.firstIndex(where: { $0.contains("Continue with Apple") }) { XCTAssertLessThan(primary, apple, "\(name): the no-account button leads") }
            XCTAssertTrue(nodes.contains { $0.label.contains("Use Without an Account") && $0.isButton }, "\(name): the no-account button is a button")
        }
        if name.hasPrefix("name-color") { XCTAssertTrue(nodes.contains { $0.label == "Name" }) }
        if name.hasPrefix("signups-closed") { XCTAssertFalse(nodes.contains { $0.label == "Try Again" }) }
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
        // Form rows are lazy at AX5; Sign out is reachable after the existing bottom scroll.
        if name.hasPrefix("account-settings-") {
            XCTAssertTrue(visitedNodes.contains { $0.label.contains(action) && $0.isButton }, "\(name): action unreachable: \(visitedNodes)")
        }
        if name.hasPrefix("welcome") {
            XCTAssertTrue(visitedNodes.contains { $0.label.contains("Continue with Apple") && $0.isButton }, "\(name): Apple sign-in stays reachable")
            XCTAssertTrue(visitedNodes.contains { $0.label.contains("Use Your Own Server") && $0.isButton }, "\(name): own server stays reachable")
        }
        if name.hasPrefix("name-color") {
            let colours = Set(visitedNodes.filter { ["Cyan","Blue","Purple","Pink","Orange","Green"].contains($0.label) && $0.isButton }.map(\.label))
            XCTAssertEqual(colours, ["Cyan","Blue","Purple","Pink","Orange","Green"], "All six colors must be reachable, including after scrolling at AX5")
        }
    }
}

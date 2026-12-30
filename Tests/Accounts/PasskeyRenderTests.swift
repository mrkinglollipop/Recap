import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class PasskeyRenderTests: XCTestCase {
    @MainActor func testPasskeyScreensAtDuoSizesAndAccessibilityType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("K5-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let list = try PasskeyTests.Fixture(); await list.model.add(anchor: UIWindow())
        let empty = try PasskeyTests.Fixture(); await empty.model.load()
        // The welcome screen as a new owner sees it: no passkey on this iPhone. With the fake's passkey, the screen's
        // automatic offer (#332) signs a returning owner in at once and moves on to "Recap found your account".
        let welcome = try PasskeyTests.Fixture(signedIn: false); welcome.authorization.failure = AccountError.missingCredential
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                func shot<V: View>(_ name: String, _ view: V, labels: [String], action: String) async throws {
                    try await capture(view.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type).environment(\.colorScheme, .dark).preferredColorScheme(.dark),
                                      root: root, name: "\(name)-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, labels: labels, action: action, also: [])
                }
                try await shot("list", NavigationStack { PasskeysView(model: list.model) }, labels: ["Passkeys", "iPhone", "Not used yet"], action: "Add another passkey")
                try await shot("empty", NavigationStack { PasskeysView(model: empty.model) }, labels: ["Passkeys", "public half"], action: "Add a passkey")
                try await shot("detail", NavigationStack { PasskeyDetailView(model: list.model, key: list.model.passkeys[0]) }, labels: ["Only you see this name."], action: "Remove this passkey")
                try await shot("prompt", PasskeyPromptView(model: empty.model), labels: ["Sign in faster next time", "Keychain"], action: "Not now")
                try await shot("proof", PasskeyAddProofView(model: empty.model), labels: ["Confirm it’s you"], action: "Use passkey")
                try await shot("welcome", AccountSetupView(account: welcome.account), labels: ["Recap"], action: "Sign In with a Passkey")
                XCTAssertEqual(welcome.account.step, .signIn, "no passkey here: the welcome screen stays")
                XCTAssertNil(welcome.account.message, "the automatic offer is silent when it finds no passkey")
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass,
                                             labels: [String], action: String, also: [String]) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 600_000_000)
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        var visited = LiveAccessibility.elements(in: host.view)
        func save(_ suffix: String, _ nodes: [LiveAccessibility.Node]) throws {
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + suffix + ".png"))
            let tree: [[String: Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel": node.label, "type": node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(name + suffix + ".json"))
        }
        try save("", visited)
        func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
        // Walk the whole scroll range a screenful at a time, so every control is read from the live tree, not assumed.
        var page = 0, lastNodes: [LiveAccessibility.Node]?, lastSize: CGFloat = -1
        while page < 40, let scroll = scrollViews(host.view).first(where: { $0.contentSize.height > $0.bounds.height + 1 }) {
            // Lazy rows grow the content as they appear, so stop only when the offset and content size both stop moving.
            let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            let next = min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.7)
            if next <= scroll.contentOffset.y + 1 && scroll.contentSize.height == lastSize { break }
            lastSize = scroll.contentSize.height
            scroll.setContentOffset(CGPoint(x: 0, y: max(next, scroll.contentOffset.y)), animated: false)
            try await Task.sleep(nanoseconds: 250_000_000)
            let nodes = LiveAccessibility.elements(in: host.view); visited += nodes; lastNodes = nodes; page += 1
        }
        if let lastNodes { try save("-bottom", lastNodes) }
        for label in labels {
            XCTAssertTrue(visited.contains { $0.label.contains(label) }, "\(name): \(label) missing in \(visited.map(\.label))")
        }
        for button in [action] + also {
            XCTAssertTrue(visited.contains { $0.label.contains(button) && $0.isButton }, "\(name): button \(button) missing in \(visited.map(\.label))")
        }
        // A control a finger cannot hit is a defect at any size.
        for node in visited where node.isButton {
            let frame = node.object.accessibilityFrame
            if frame.width > 0 { XCTAssertGreaterThanOrEqual(frame.height, 28, "\(name): \(node.label) is \(frame.height)pt tall") }
        }
    }
}

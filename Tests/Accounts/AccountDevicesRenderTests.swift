import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// K4 screens, native SwiftUI hosted at the Duo's folded (466×678) and unfolded (951×669) sizes, default and AX5.
/// Every shot has a JSON of the live UIKit accessibility elements next to it, and the assertions read those elements.
final class AccountDevicesRenderTests: XCTestCase {
    @MainActor func testSignedInIPhonesBannersAndClaimOfferFoldedUnfoldedDefaultAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("K4-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let list = try AccountDevicesTests.Fixture(); await list.model.load()
        let after = try AccountDevicesTests.Fixture(); await after.model.load(); after.server.proofFresh = true
        await after.model.request(.endSession(AccountDevicesTests.pro))
        let empty = try AccountDevicesTests.Fixture(); empty.server.connectionList = []; await empty.model.load()
        let proof = try AccountDevicesTests.Fixture(); await proof.model.load()
        await proof.model.request(.endSession(AccountDevicesTests.pro))
        let banners = try AccountDevicesTests.Fixture()
        banners.server.eventList = [AccountDevicesTests.event(5, "passkey-added"),
                                    AccountDevicesTests.event(6, "session-started", label: "iPhone 16", method: "passkey")]
        banners.server.deletion = AccountDeletionState(requestedAt: k4ms("2026-11-12T10:00:00Z"), scheduledFor: k4ms("2026-11-19T10:00:00Z"), reason: "requested")
        await banners.model.refreshEvents()
        let claim = try AccountDevicesTests.Fixture(); await claim.model.presentClaimOffer()
        XCTAssertTrue(claim.model.claimOfferVisible); XCTAssertNotNil(proof.model.proofFor)

        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                func shot<V: View>(_ name: String, _ view: V, labels: [String], action: String, also: [String] = []) async throws {
                    try await capture(view.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                        .environment(\.colorScheme, .dark).preferredColorScheme(.dark),
                        root: root, name: "\(name)-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, labels: labels, action: action, also: also)
                }
                try await shot("signed-in-iphones", NavigationStack { SignedInIPhonesView(model: list.model) },
                               labels: ["iPhone Duo", "This iPhone", "iPhone 17 Pro Max", "iPhone 16", "Claude"], action: "Sign out iPhone 17 Pro Max",
                               also: ["Sign out iPhone 16", "Revoke Claude"])
                try await shot("signed-in-iphones-signed-out", NavigationStack { SignedInIPhonesView(model: after.model) },
                               labels: ["iPhone 17 Pro Max is signed out. It no longer reads your backup.", "iPhone 16"], action: "Sign out iPhone 16")
                try await shot("signed-in-iphones-no-claude", NavigationStack { SignedInIPhonesView(model: empty.model) },
                               labels: ["No Claude connections"], action: "Sign out iPhone 17 Pro Max")
                try await shot("fresh-proof", ProofSheet(model: proof.model, action: .endSession(AccountDevicesTests.pro)),
                               labels: ["Confirm it’s you", "Signing out another iPhone needs a recent sign-in. Sign in again to go on. Nothing else changes."],
                               action: "Cancel")
                try await shot("event-banners", VStack { AccountEventBanners(model: banners.model) {}.padding(12); Spacer() }
                                    .background(Color(uiColor: .systemBackground)),
                               labels: ["Account deletion requested", "1 of 2", "A passkey was added"], action: "OK")
                try await shot("claim-offer", ClaimOfferView(model: claim.model),
                               labels: ["Recap backs up from this iPhone now", "iPhone 17 Pro Max", "iPhone 16"],
                               action: "Sign out your other iPhones", also: ["Not now"])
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

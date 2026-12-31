import SwiftUI
import UIKit
@testable import Recap
import XCTest

final class HostedCloudRenderTests: XCTestCase {
    @MainActor func testWelcomeShowsTheInvitationOnlyWhenSupplied() async throws {
        let fixture = try AccountTests.Fixture()
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Synthetic disclosure for the test.",
            "RecapSignInWithApple": true
        ]))
        let invitation = HostedInvitationView(configuration: configuration, eligible: true,
                                              redeem: { _, _ in XCTFail("Welcome must not redeem anything.") }, finished: {})
        for enabled in [false, true] {
            let screen = AccountSetupView(account: fixture.model, hostedInvitation: enabled ? invitation : nil)
            try await LiveAccessibility.host(screen, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
                let invitationLink = LiveAccessibility.revealed(in: view) { $0.label.contains("Have an invitation?") && $0.isButton }
                XCTAssertEqual(invitationLink != nil, enabled)
                XCTAssertNotNil(LiveAccessibility.revealed(in: view) { $0.label.contains("Use Your Own Server") && $0.isButton })
                XCTAssertNotNil(LiveAccessibility.revealed(in: view) { $0.label.contains("Use Without an Account") && $0.isButton })
            }
        }
    }

    @MainActor func testInvitationAndReviewReflowAtLargestText() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "This is test copy, not a statement about a live service.",
            "RecapSignInWithApple": true
        ]))
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let layout = scene.traitCollection.horizontalSizeClass == .regular ? "wide" : "compact"
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKey() }

        for (style, appearance) in [(UIUserInterfaceStyle.light, "light"), (.dark, "dark")] {
            for (size, type) in [(DynamicTypeSize.large, "default"), (.accessibility5, "AX5")] {
                for (name, invite, eligible, title, action) in [
                    ("entry", nil, true, "Enter your invitation", "Continue"),
                    ("review", "Test-invite", true, "Try Recap Cloud", "Join the Free Test"),
                    ("blocked", "Test-invite", false, "Keep using your server", "Done")
                ] {
                    window.overrideUserInterfaceStyle = style
                    let view = HostedInvitationView(configuration: configuration, initialCode: invite, eligible: eligible,
                                                    redeem: { _, _ in XCTFail("Rendering must not redeem an invitation.") },
                                                    finished: {})
                        .environment(\.dynamicTypeSize, size).modifier(RecapThemeRoot())
                    let host = UIHostingController(rootView: view)
                    window.rootViewController = host
                    window.makeKeyAndVisible()
                    host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(350))
                    let first = LiveAccessibility.elements(in: host.view)
                    XCTAssertTrue(first.contains { $0.label == title && $0.isHeader })
                    let label = "recap-cloud-\(layout)-\(name)-\(appearance)-\(type)"
                    attach(window, name: label)
                    if first.contains(where: { $0.label == action && $0.isButton }) { continue }
                    let reached = try await LiveAccessibility.reveal(action, in: host.view)
                    attach(window, name: label + "-bottom")
                    XCTAssertNotNil(reached, "\(label): primary action is not reachable")
                }
            }
        }
    }

    @MainActor private func attach(_ window: UIWindow, name: String) {
        let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let screenshot = XCTAttachment(image: image)
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
}

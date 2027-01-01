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

    @MainActor func testHostedAccountShowsSignOutAndNoOrdinaryBackupControls() async throws {
        let fixture = try AccountTests.Fixture()
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Synthetic disclosure for the test.",
            "RecapSignInWithApple": true
        ]))
        let account = AccountCoordinator(database: fixture.db, sessions: AccountSessionStore(items: fixture.items),
                                         profileKeys: KeychainStore(secItems: fixture.items), transport: fixture.remote,
                                         apple: fixture.apple, defaults: fixture.defaults, hostedTransport: { _ in fixture.remote })
        _ = try await account.joinHosted(code: "Fixture-Code", anchor: UIWindow(), configuration: configuration)
        try account.saveProfile(name: "Fixture", color: "Cyan")

        for (width, sizeClass, type) in [(440.0, UIUserInterfaceSizeClass.compact, DynamicTypeSize.large),
                                         (780.0, .regular, .accessibility5)] {
            let screen = NavigationStack { AccountBackupScreen(account: account) }.environment(\.dynamicTypeSize, type)
            try await LiveAccessibility.host(screen, size: CGSize(width: width, height: 900), sizeClass: sizeClass) { view in
                XCTAssertNotNil(LiveAccessibility.revealed(in: view) { $0.isButton && $0.label == "Sign Out" })
                let blocked = ["Back Up Now", "Recovery Code", "Signed-In iPhones", "Passkeys", "Delete Account"]
                for label in blocked {
                    XCTAssertNil(LiveAccessibility.revealed(in: view) { $0.label.contains(label) }, label)
                }
            }
        }
    }

    @MainActor func testInvitationAndReviewReflowAtLargestText() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Your recordings are sent to Recap's test server and transcribed on the developer's own computer or on that server. Only text, never audio, goes to an AI provider in the United States, which writes your recaps and answers your questions. Recordings stay on the test server until you delete them.",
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
                    for scroll in scrollViews(host.view) {
                        let bottom = max(-scroll.adjustedContentInset.top,
                                         scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottom), animated: false)
                    }
                    try await Task.sleep(for: .milliseconds(150))
                    attach(window, name: label + "-bottom")
                    XCTAssertNotNil(reached, "\(label): primary action is not reachable")
                }
            }
        }
    }

    @MainActor func testPresentedInvitationSurvivesLiveEnrollmentStateChanges() async throws {
        let fixture = try AccountTests.Fixture()
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Synthetic disclosure for the test.",
            "RecapSignInWithApple": true
        ]))
        let account = AccountCoordinator(database: fixture.db, sessions: AccountSessionStore(items: fixture.items),
                                         profileKeys: KeychainStore(secItems: fixture.items), transport: fixture.remote,
                                         apple: fixture.apple, defaults: fixture.defaults, hostedTransport: { _ in fixture.remote })
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: account)
        let screen = AccountSetupView(account: account).environment(\.hostedCloudSettings, cloud.context)
        try await LiveAccessibility.host(screen, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            let entry = try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label.contains("Have an invitation?") && $0.isButton })
            XCTAssertTrue(entry.object.accessibilityActivate())
            for _ in 0..<40 {
                if let shown = view.window?.rootViewController?.presentedViewController?.view,
                   LiveAccessibility.elements(in: shown).contains(where: { $0.label == "Enter your invitation" }) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let presenter = try XCTUnwrap(view.window?.rootViewController)
            let shown = try XCTUnwrap(presenter.presentedViewController?.view)
            XCTAssertTrue(LiveAccessibility.elements(in: shown).contains { $0.label == "Enter your invitation" })

            _ = try await account.joinHosted(code: "Fixture-Code", anchor: try XCTUnwrap(view.window), configuration: configuration)
            cloud.reload()
            XCTAssertNotNil(cloud.membership)
            try await Task.sleep(for: .milliseconds(350))

            let remaining = try XCTUnwrap(presenter.presentedViewController?.view)
            // The test drives the enrollment update independently so the open sheet should stay on
            // the same page; the live Join action advances that same view to its success page.
            XCTAssertTrue(LiveAccessibility.elements(in: remaining).contains { $0.label == "Enter your invitation" })
        }
    }

    @MainActor func testFreshHostedInstallShowsInvitationEntryThroughAccountGate() async throws {
        let fixture = try AccountTests.Fixture()
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Synthetic disclosure for the test.",
            "RecapSignInWithApple": true
        ]))
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: fixture.model)
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
        let host = UIHostingController(rootView: Text("Home")
            .frame(width: 440, height: 900)
            .modifier(HostedAccountGate(account: fixture.model, context: cloud.context)))
        let container = UIViewController()
        window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKey() }
        try await Task.sleep(for: .milliseconds(700))
        let presented = host.presentedViewController ?? container.presentedViewController
        let view = try XCTUnwrap(presented?.view ?? host.view)
        let nodes = LiveAccessibility.elements(in: view)
        XCTAssertTrue(nodes.contains { $0.label.contains("Have an invitation?") && $0.isButton },
                      "A fresh hosted build must show the invitation entry inside the account launch gate.")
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

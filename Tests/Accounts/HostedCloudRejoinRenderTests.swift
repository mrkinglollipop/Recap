import SwiftUI
import UIKit
@testable import Recap
import XCTest

final class HostedCloudRejoinRenderTests: XCTestCase {
    private let info: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Your recordings are sent to Recap's test server and transcribed on the developer's own computer or on that server. Only text, never audio, goes to an AI provider in the United States, which writes your recaps and answers your questions. Recordings stay on the test server until you delete them.",
        "RecapSignInWithApple": true
    ]

    @MainActor func testSettingsOffersTurningRecapCloudBackOnInBothThemes() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let store = HostedCloudMembershipStore(items: fixture.items)
        try store.save(HostedCloudMembership(origin: configuration.origin,
            session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: false),
            joinedAt: 1000, active: false))
        let cloud = HostedCloudModel(configuration: configuration, store: store, account: fixture.model)
        let model = try usageModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        let sizeClass = scene.traitCollection.horizontalSizeClass
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for type in [DynamicTypeSize.large, .accessibility5] {
                let screen = NavigationStack { HostedCloudUsageScreen(model: model, changeSetup: {}, refreshOnAppear: false) }
                    .environment(\.hostedCloudSettings, cloud.context)
                    .environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    .modifier(RecapThemeRoot())
                try await LiveAccessibility.host(screen, size: size, sizeClass: sizeClass) { view in
                    let reached = try await LiveAccessibility.reveal("Turn Recap Cloud Back On", in: view)
                    let button = try XCTUnwrap(reached, "Recap Cloud off must offer turning it back on in Settings.")
                    XCTAssertTrue(button.isButton)
                    for scroll in scrollViews(view) {
                        let bottom = max(-scroll.adjustedContentInset.top,
                                         scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottom), animated: false)
                    }
                    try await Task.sleep(for: .milliseconds(150))
                    attach(view, name: "rejoin-off-\(appearance)-\(type.isAccessibilitySize ? "AX5" : "default")")
                }
            }
        }
    }

    @MainActor func testTurnOnButtonPresentsTheSameApprovedReviewScreen() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let store = HostedCloudMembershipStore(items: fixture.items)
        try store.save(HostedCloudMembership(origin: configuration.origin,
            session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: false),
            joinedAt: 1000, active: false))
        let cloud = HostedCloudModel(configuration: configuration, store: store, account: fixture.model)
        let model = try usageModel()
        let screen = NavigationStack { HostedCloudUsageScreen(model: model, changeSetup: {}, refreshOnAppear: false) }
            .environment(\.hostedCloudSettings, cloud.context).modifier(RecapThemeRoot())
        try await LiveAccessibility.host(screen, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            let reached = try await LiveAccessibility.reveal("Turn Recap Cloud Back On", in: view)
            let button = try XCTUnwrap(reached)
            XCTAssertTrue(LiveAccessibility.activate(button))
            let presenter = try XCTUnwrap(view.window?.rootViewController)
            var shown: UIView?
            for _ in 0..<50 {
                if let presented = presenter.presentedViewController?.view,
                   LiveAccessibility.elements(in: presented).contains(where: { $0.label == "Turn Recap Cloud Back On" }) {
                    shown = presented; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let sheet = try XCTUnwrap(shown, "Turning back on must show the approved terms screen.")
            let nodes = LiveAccessibility.elements(in: sheet)
            XCTAssertTrue(nodes.contains { $0.label == "Turn Recap Cloud Back On" && $0.isHeader })
            XCTAssertTrue(nodes.contains { $0.label == "Close" && $0.isButton })
            XCTAssertFalse(nodes.contains { $0.label == "Back" && $0.isButton })
        }
    }

    @MainActor func testCompletedHostedDeletionSaysANewInvitationIsNeeded() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let store = HostedCloudMembershipStore(items: fixture.items)
        try store.save(HostedCloudMembership(origin: configuration.origin,
            session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: false),
            joinedAt: 1000, active: true))
        let receipts = HostedDeletionReceiptStore(items: fixture.items)
        try receipts.save(HostedDeletionReceipt(secret: String(repeating: "R", count: 43), origin: configuration.origin,
                                                accountID: "fixture-account", firstSubmittedAt: 1))
        let http = HostedDeletionHTTP()
        http.replies = [.response(200, "application/json", #"{"state":"deleted","finished_at_ms":1800000000000}"#)]
        let deletion = HostedDeletionModel(membershipStore: store, receipts: receipts, apple: fixture.apple, http: http)
        let cloud = HostedCloudModel(configuration: configuration, store: store, account: fixture.model, deletion: deletion)
        let model = try usageModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        let sizeClass = scene.traitCollection.horizontalSizeClass
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let screen = NavigationStack { HostedCloudUsageScreen(model: model, changeSetup: {}, refreshOnAppear: false) }
                .environment(\.hostedCloudSettings, cloud.context)
                .environment(\.colorScheme, scheme).preferredColorScheme(scheme).modifier(RecapThemeRoot())
            try await LiveAccessibility.host(screen, size: size, sizeClass: sizeClass) { view in
                var deleted: LiveAccessibility.Node?
                for _ in 0..<50 {
                    deleted = LiveAccessibility.revealed(in: view) { $0.label.contains("Hosted data deleted") }
                    if deleted != nil { break }
                    try await Task.sleep(for: .milliseconds(80))
                }
                let status = try XCTUnwrap(deleted, "Completed deletion must stay visible on the Recap Cloud screen.")
                XCTAssertTrue(status.label.contains("A new invitation is needed to use Recap Cloud again."), status.label)
                XCTAssertNil(LiveAccessibility.revealed(in: view) { $0.label == "Turn Recap Cloud Back On" && $0.isButton },
                             "A deleted hosted account needs a new invitation, not turning back on.")
                for scroll in scrollViews(view) {
                    let bottom = max(-scroll.adjustedContentInset.top,
                                     scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottom), animated: false)
                }
                try await Task.sleep(for: .milliseconds(150))
                attach(view, name: "rejoin-deleted-\(appearance)")
                let invite = try await LiveAccessibility.reveal("Have an invitation?", in: view)
                XCTAssertTrue(try XCTUnwrap(invite).isButton)
                XCTAssertNil(LiveAccessibility.revealed(in: view) { $0.label == "This Month" && $0.isHeader })
                XCTAssertNil(LiveAccessibility.revealed(in: view) { $0.label == "Change Setup" && $0.isButton })
            }
        }
    }

    @MainActor func testTurnOnReviewShowsTheSameTermsAndDisclosureInBothThemes() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        let sizeClass = scene.traitCollection.horizontalSizeClass
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for type in [DynamicTypeSize.large, .accessibility5] {
                let view = HostedInvitationView(configuration: configuration, purpose: .turnOn, eligible: true,
                                                redeem: { _, _ in XCTFail("Rendering must not turn on hosted processing.") },
                                                finished: {})
                    .environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    .modifier(RecapThemeRoot())
                try await LiveAccessibility.host(view, size: size, sizeClass: sizeClass) { root in
                    let top = LiveAccessibility.elements(in: root)
                    XCTAssertTrue(top.contains { $0.label == "Turn Recap Cloud Back On" && $0.isHeader })
                    XCTAssertTrue(top.contains { $0.label == "Close" && $0.isButton })
                    XCTAssertFalse(top.contains { $0.label == "Back" && $0.isButton })
                    let label = "rejoin-terms-\(appearance)-\(type.isAccessibilitySize ? "AX5" : "default")"
                    attach(root, name: label)
                    XCTAssertNotNil(LiveAccessibility.revealed(in: root) { $0.label.contains("About one month free") })
                    XCTAssertNotNil(LiveAccessibility.revealed(in: root) { $0.label.contains("While it was off") })
                    XCTAssertNotNil(LiveAccessibility.revealed(in: root) { $0.label.contains("Where recordings are processed") })
                    XCTAssertNotNil(LiveAccessibility.revealed(in: root) { $0.label.contains("Only text, never audio") },
                                    LiveAccessibility.elements(in: root).map(\.description).joined(separator: " | "))
                    XCTAssertNotNil(LiveAccessibility.revealed(in: root) { $0.label == "Turn Recap Cloud Back On" && $0.isButton },
                                    LiveAccessibility.elements(in: root).map(\.description).joined(separator: " | "))
                    attach(root, name: label + "-bottom")
                }
            }
        }
    }

    @MainActor private func usageModel() throws -> HostedCloudUsageModel {
        let json = """
        {"features":["audio","recap","ask","summary"],"stop_reason":null,"request_limits":{},
        "audio":{"used":0,"reserved":0,"limit":216000000,"reset_at_ms":1800000000000},
        "recap":{"used":0,"reserved":0,"limit":300,"reset_at_ms":1800000000000},
        "ask":{"used":0,"reserved":0,"limit":300,"reset_at_ms":1800000000000},
        "summary":{"used":0,"reserved":0,"limit":400,"reset_at_ms":null}}
        """
        let usage = try JSONDecoder().decode(HostedCloudUsage.self, from: Data(json.utf8))
        return HostedCloudUsageModel(state: .ready(usage)) {
            XCTFail("Rendering a captured usage snapshot must not read the network.")
            return usage
        }
    }

    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    @MainActor private func attach(_ view: UIView, name: String) {
        let screenshot = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

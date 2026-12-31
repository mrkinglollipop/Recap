import SwiftUI
import UIKit
@testable import Recap
import XCTest

final class HostedInvitationLinkTests: XCTestCase {
    private let info: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    func testInvitationLinkRoundTripsAndKeepsTheCode() throws {
        let code = "Test_code-123"
        let url = try XCTUnwrap(HostedInvitationLink.link(for: code))
        XCTAssertEqual(url.scheme, RecapIdentity.urlScheme)
        XCTAssertEqual(url.host, "cloud")
        XCTAssertEqual(url.path, "/invite")
        XCTAssertEqual(HostedInvitationLink.code(from: url), code)
        XCTAssertNil(HostedInvitationLink.link(for: "two words"))
    }

    func testInvitationLinkAcceptsOnlyTheAppsOwnInviteURLs() throws {
        let scheme = RecapIdentity.urlScheme
        let cases: [(String, String?)] = [
            ("\(scheme)://cloud/invite?code=Fixture-Code", "Fixture-Code"),
            ("\(scheme)://cloud/invite?code=%20Fixture-Code%20", "Fixture-Code"),
            ("https://cloud/invite?code=Fixture-Code", nil),
            ("\(scheme)://other/invite?code=Fixture-Code", nil),
            ("\(scheme)://cloud/invite", nil),
            ("\(scheme)://cloud/invite?code=", nil),
            ("\(scheme)://cloud/invite?code=two%20words", nil),
            ("\(scheme)://cloud/invite?code=a&code=b", nil),
            ("\(scheme)://conversation?id=1", nil)
        ]
        for (text, expected) in cases {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertEqual(HostedInvitationLink.code(from: url), expected, text)
        }
    }

    @MainActor func testALinkIsHarmlessWhenTheFeatureIsOffOrThePersonIsAlreadyIn() throws {
        let url = try XCTUnwrap(HostedInvitationLink.link(for: "Fixture-Code"))
        XCTAssertTrue(HostedInvitationLink.open(url, cloud: nil), "Without hosted configuration the app opens normally and changes nothing.")
        let other = try XCTUnwrap(URL(string: "\(RecapIdentity.urlScheme)://conversation?id=1"))
        XCTAssertFalse(HostedInvitationLink.open(other, cloud: nil), "Other links keep reaching their own handlers.")

        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let store = HostedCloudMembershipStore(items: fixture.items)
        try store.save(HostedCloudMembership(origin: configuration.origin,
            session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: false),
            joinedAt: 1000, active: true))
        let cloud = HostedCloudModel(configuration: configuration, store: store, account: fixture.model)
        XCTAssertTrue(HostedInvitationLink.open(url, cloud: cloud))
        XCTAssertNil(cloud.linkRequest)
        XCTAssertNil(cloud.invitation(initialCode: "Fixture-Code"), "An enrolled person stays in their setup.")
    }

    @MainActor func testALinkShowsTheExistingExplanationWhenThisIphoneAlreadyHasASetup() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let url = try XCTUnwrap(HostedInvitationLink.link(for: "Fixture-Code"))
        let fixture = try AccountTests.Fixture()
        try await fixture.db.queue.write { db in
            try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,upload_on_cellular) VALUES(1,'uid','Name','Cyan',1,'fixture-account',1)")
        }
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: fixture.model)
        XCTAssertTrue(HostedInvitationLink.open(url, cloud: cloud))
        XCTAssertEqual(cloud.linkRequest?.code, "Fixture-Code")
        let blocked = try XCTUnwrap(cloud.invitation(initialCode: "Fixture-Code"))
        try await LiveAccessibility.host(blocked, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label == "Keep using your server" && $0.isHeader })
            XCTAssertTrue(nodes.contains { $0.label == "Done" && $0.isButton })
        }
    }

    @MainActor func testALinkOpensTheReviewScreenWithTheCodeFilledIn() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: fixture.model)
        let url = try XCTUnwrap(HostedInvitationLink.link(for: "Fixture-Code"))
        XCTAssertTrue(HostedInvitationLink.open(url, cloud: cloud))
        let request = try XCTUnwrap(cloud.linkRequest)
        cloud.clearLinkRequest(request.id)
        let review = try XCTUnwrap(cloud.invitation(initialCode: request.code))
        try await LiveAccessibility.host(review, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label == "Try Recap Cloud" && $0.isHeader })
            XCTAssertTrue(nodes.contains { $0.label == "Join the Free Test" && $0.isButton })
            let back = try XCTUnwrap(nodes.first { $0.label == "Back" && $0.isButton })
            XCTAssertTrue(LiveAccessibility.activate(back))
            var field: UITextField?
            for _ in 0..<40 {
                field = textFields(in: view).first {
                    $0.accessibilityIdentifier == "hosted.invitation.code" || $0.placeholder == "Invitation code"
                }
                if field != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let codeField = try XCTUnwrap(field, LiveAccessibility.elements(in: view).map(\.description).joined(separator: " | "))
            XCTAssertEqual(codeField.text, "Fixture-Code")
        }
    }

    @MainActor func testALinkOpensOnTheAccountSetupScreen() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: fixture.model)
        let screen = AccountSetupView(account: fixture.model).environment(\.hostedCloudSettings, cloud.context)
        try await LiveAccessibility.host(screen, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            XCTAssertNotNil(LiveAccessibility.revealed(in: view) { $0.label.contains("Have an invitation?") && $0.isButton })
            let url = try XCTUnwrap(HostedInvitationLink.link(for: "Fixture-Code"))
            XCTAssertTrue(HostedInvitationLink.open(url, cloud: cloud))
            let presenter = try XCTUnwrap(view.window?.rootViewController)
            var shown: UIView?
            for _ in 0..<50 {
                if let presented = presenter.presentedViewController?.view,
                   LiveAccessibility.elements(in: presented).contains(where: { $0.label == "Try Recap Cloud" }) {
                    shown = presented; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let sheet = try XCTUnwrap(shown, "The invitation link must show the review screen.")
            XCTAssertNil(cloud.linkRequest, "The shown invitation link is consumed.")
            XCTAssertTrue(LiveAccessibility.elements(in: sheet).contains { $0.label == "Join the Free Test" && $0.isButton })
        }
    }

    @MainActor func testALinkOpensInTheMainAppWhenSetupIsNotShowing() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        fixture.model.recordNow()
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: fixture.model)
        let screen = Text("Home").frame(width: 440, height: 900)
            .modifier(HostedAccountGate(account: fixture.model, context: cloud.context))
        try await LiveAccessibility.host(screen, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            let url = try XCTUnwrap(HostedInvitationLink.link(for: "Fixture-Code"))
            XCTAssertTrue(HostedInvitationLink.open(url, cloud: cloud))
            var shown: UIView?
            for _ in 0..<50 {
                if let presented = view.window?.rootViewController?.presentedViewController?.view,
                   LiveAccessibility.elements(in: presented).contains(where: { $0.label == "Try Recap Cloud" }) {
                    shown = presented; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let sheet = try XCTUnwrap(shown, "A link must open the review screen in the main app.")
            XCTAssertNil(cloud.linkRequest, "The shown invitation link is consumed.")
            XCTAssertTrue(LiveAccessibility.elements(in: sheet).contains { $0.label == "Join the Free Test" && $0.isButton })
        }
    }

    @MainActor func testASecondLinkOpensAfterTheFirstInvitationIsDismissed() async throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let fixture = try AccountTests.Fixture()
        fixture.model.recordNow()
        let cloud = HostedCloudModel(configuration: configuration, store: HostedCloudMembershipStore(items: fixture.items),
                                     account: fixture.model)
        let screen = Text("Home").frame(width: 440, height: 900)
            .modifier(HostedAccountGate(account: fixture.model, context: cloud.context))
        try await LiveAccessibility.host(screen, size: CGSize(width: 440, height: 900), sizeClass: .compact) { view in
            let first = try XCTUnwrap(HostedInvitationLink.link(for: "First-Code"))
            let second = try XCTUnwrap(HostedInvitationLink.link(for: "Second-Code"))
            XCTAssertTrue(HostedInvitationLink.open(first, cloud: cloud))
            let presenter = try XCTUnwrap(view.window?.rootViewController)
            var firstSheet: UIViewController?
            for _ in 0..<60 {
                if let presented = presenter.presentedViewController,
                   LiveAccessibility.elements(in: presented.view).contains(where: { $0.label == "Try Recap Cloud" }) {
                    firstSheet = presented; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let sheet = try XCTUnwrap(firstSheet)
            XCTAssertTrue(HostedInvitationLink.open(second, cloud: cloud))
            XCTAssertEqual(cloud.linkRequest?.code, "Second-Code")
            sheet.dismiss(animated: false)
            var secondView: UIView?
            for _ in 0..<60 {
                if let presented = presenter.presentedViewController, presented !== sheet,
                   LiveAccessibility.elements(in: presented.view).contains(where: { $0.label == "Try Recap Cloud" }) {
                    secondView = presented.view; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let shown = try XCTUnwrap(secondView, "The pending invitation link must open after the first sheet closes.")
            let nodes = LiveAccessibility.elements(in: shown)
            XCTAssertTrue(nodes.contains { $0.label == "Join the Free Test" && $0.isButton })
            let back = try XCTUnwrap(nodes.first { $0.label == "Back" && $0.isButton })
            XCTAssertTrue(LiveAccessibility.activate(back))
            var field: UITextField?
            for _ in 0..<40 {
                field = textFields(in: shown).first {
                    $0.accessibilityIdentifier == "hosted.invitation.code" || $0.placeholder == "Invitation code"
                }
                if field != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let codeField = try XCTUnwrap(field, LiveAccessibility.elements(in: shown).map(\.description).joined(separator: " | "))
            XCTAssertEqual(codeField.text, "Second-Code")
        }
    }

    private func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(textFields)
    }
}

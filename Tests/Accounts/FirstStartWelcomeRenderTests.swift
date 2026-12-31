import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// First start for returning owners and strangers: the account-free start leads, Apple sign-in stays below, and a refused sign-in offers the same one-tap start.
@MainActor final class FirstStartWelcomeRenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("iphone", CGSize(width: 402, height: 874), .compact),
        ("duo-folded", CGSize(width: 466, height: 678), .compact),
        ("duo-unfolded", CGSize(width: 951, height: 669), .regular)
    ]

    func testWelcomeAndRefusedSignInLayoutsAndScreenshots() async throws {
        let (welcome, welcomeServer) = try makeAccount(closed: false)
        // Keep the quiet passkey offer from taking over the first-start screen in this fixture.
        welcomeServer.failure = AccountError.unavailable
        for (pose, size, widthClass) in Self.poses {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                for (typeName, type) in [("default", DynamicTypeSize.large), ("ax5", .accessibility5)] {
                    let suffix = "\(pose)-\(mode)-\(typeName)"
                    try await capture(AccountSetupView(account: welcome), name: "welcome-\(suffix)", size: size, widthClass: widthClass,
                                      type: type, scheme: scheme) { nodes in
                        let labels = nodes.map(\.label)
                        let primary = try XCTUnwrap(labels.firstIndex { $0.contains("Use Without an Account") }, "welcome \(suffix)")
                        let heading = try XCTUnwrap(labels.firstIndex { $0.contains("Already have an account?") }, "welcome \(suffix)")
                        let apple = try XCTUnwrap(labels.firstIndex { $0.contains("Continue with Apple") }, "welcome \(suffix)")
                        let passkey = try XCTUnwrap(labels.firstIndex { $0.contains("Sign In with a Passkey") }, "welcome \(suffix)")
                        let server = try XCTUnwrap(labels.firstIndex(where: { $0.contains("Use Your Own Server") }), "welcome \(suffix)")
                        XCTAssertLessThan(primary, heading, "welcome \(suffix)")
                        XCTAssertLessThan(heading, apple, "welcome \(suffix)")
                        XCTAssertLessThan(apple, passkey, "welcome \(suffix)")
                        XCTAssertLessThan(passkey, server, "welcome \(suffix)")
                        XCTAssertTrue(labels.contains { $0.contains("Recap doesn’t ask for your name or email from Apple.") }, "welcome \(suffix)")
                        let button = try XCTUnwrap(nodes.first { $0.isButton && $0.label.contains("Use Without an Account") }, "welcome \(suffix)")
                        XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 43.5, "welcome \(suffix)")
                    }
                    // Leaving the sign-in screen clears the refusal, so each refused render gets its own account.
                    let (refused, refusedServer) = try makeAccount(closed: true)
                    await refused.signIn(anchor: UIWindow())
                    XCTAssertEqual(refused.signInFailure, .signupsClosed)
                    refusedServer.failure = AccountError.unavailable
                    try await capture(AccountSetupView(account: refused), name: "refused-sign-in-\(suffix)", size: size, widthClass: widthClass,
                                      type: type, scheme: scheme) { nodes in
                        let labels = nodes.map(\.label)
                        XCTAssertTrue(nodes.contains { $0.isHeader && $0.label == "New accounts aren’t open here" }, "refused \(suffix)")
                        XCTAssertTrue(labels.contains { $0.contains("You can use Recap without an account.") }, "refused \(suffix)")
                        XCTAssertTrue(nodes.contains { $0.isButton && $0.label.contains("Use Without an Account") }, "refused \(suffix)")
                        XCTAssertFalse(labels.contains("Try Again"), "refused \(suffix)")
                        XCTAssertFalse(labels.contains { $0.contains("Set Up Later") }, "refused \(suffix)")
                    }
                }
            }
        }
    }

    func testUseWithoutAnAccountStartsRecordingWithoutSetup() async throws {
        let (welcome, welcomeServer) = try makeAccount(closed: false)
        welcomeServer.failure = AccountError.unavailable
        try await tapPrimary(account: welcome)
        XCTAssertTrue(welcome.recordingWithoutSetup)
        XCTAssertEqual(welcome.step, .signIn)

        let (refused, refusedServer) = try makeAccount(closed: true)
        await refused.signIn(anchor: UIWindow())
        XCTAssertEqual(refused.signInFailure, .signupsClosed)
        refusedServer.failure = AccountError.unavailable
        try await tapPrimary(account: refused)
        XCTAssertTrue(refused.recordingWithoutSetup)
    }

    func testUseWithoutAnAccountClosesSettingsSheetWhenAlreadyChosen() async throws {
        let (account, server) = try makeAccount(closed: false)
        server.failure = AccountError.unavailable
        account.recordNow()
        XCTAssertTrue(account.recordingWithoutSetup)
        try await LiveAccessibility.host(SettingsFirstStartSheetHost(account: account), size: CGSize(width: 402, height: 874)) { host in
            let sheet = try await waitForPresented(from: host)
            let button = try XCTUnwrap(LiveAccessibility.elements(in: sheet).first { $0.isButton && $0.label.contains("Use Without an Account") })
            XCTAssertTrue(button.object.accessibilityActivate())
            try await waitForDismissal(from: host)
            XCTAssertNil(host.window?.rootViewController?.presentedViewController, "Use Without an Account closes the Settings sheet")
        }
    }

    func testUseWithoutAnAccountStillDismissesFirstStartCover() async throws {
        let (account, server) = try makeAccount(closed: false)
        server.failure = AccountError.unavailable
        XCTAssertFalse(account.recordingWithoutSetup)
        try await LiveAccessibility.host(FirstStartCoverHost(account: account), size: CGSize(width: 402, height: 874)) { host in
            let cover = try await waitForPresented(from: host)
            let button = try XCTUnwrap(LiveAccessibility.elements(in: cover).first { $0.isButton && $0.label.contains("Use Without an Account") })
            XCTAssertTrue(button.object.accessibilityActivate())
            try await waitForDismissal(from: host)
            XCTAssertNil(host.window?.rootViewController?.presentedViewController, "First start dismisses after choosing no account")
        }
        XCTAssertTrue(account.recordingWithoutSetup)
    }

    private func waitForPresented(from host: UIView) async throws -> UIView {
        for _ in 0..<80 {
            if let shown = host.window?.rootViewController?.presentedViewController?.view,
               LiveAccessibility.elements(in: shown).contains(where: { $0.label.contains("Use Without an Account") }) {
                return shown
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Presented first-start view did not appear")
        return host
    }

    private func waitForDismissal(from host: UIView) async throws {
        for _ in 0..<80 {
            if host.window?.rootViewController?.presentedViewController == nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func tapPrimary(account: AccountCoordinator) async throws {
        try await LiveAccessibility.host(AccountSetupView(account: account), size: CGSize(width: 402, height: 874)) { host in
            let button = try XCTUnwrap(LiveAccessibility.elements(in: host).first { $0.isButton && $0.label.contains("Use Without an Account") })
            XCTAssertTrue(button.object.accessibilityActivate())
        }
    }

    private func makeAccount(closed: Bool) throws -> (AccountCoordinator, FakePasskeyServer) {
        let database = try RecapDatabase(path: ":memory:")
        let items = FakeArchiveSecItems()
        let server = FakePasskeyServer()
        if closed { server.appleSignInFailure = .signupsClosed }
        let account = AccountCoordinator(database: database, sessions: AccountSessionStore(items: items),
                                         profileKeys: KeychainStore(secItems: items), transport: server, apple: FakeAccountApple(),
                                         passkeyAuthorization: FakePasskeyAuthorization(),
                                         defaults: UserDefaults(suiteName: "first-start-" + UUID().uuidString)!)
        return (account, server)
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                  type: DynamicTypeSize, scheme: ColorScheme, check: ([LiveAccessibility.Node]) throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = view.environment(\.horizontalSizeClass, widthClass).environment(\.dynamicTypeSize, type)
            .environment(\.colorScheme, scheme).environment(\.locale, Locale(identifier: "en_US"))
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        var nodes = LiveAccessibility.elements(in: host.view)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/first-start-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try save(host.view, size: size, to: folder.appendingPathComponent(name + ".png"))
        if type == .accessibility5 {
            for scroll in scrollViews(host.view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                if bottom > scroll.contentOffset.y + 1 {
                    scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                }
            }
            try await Task.sleep(for: .milliseconds(200))
            try save(host.view, size: size, to: folder.appendingPathComponent(name + "-bottom.png"))
            nodes += LiveAccessibility.elements(in: host.view)
        }
        try check(nodes)
    }

    private func save(_ view: UIView, size: CGSize, to url: URL) throws {
        view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: url)
    }

    private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
}

private struct SettingsFirstStartSheetHost: View {
    @ObservedObject var account: AccountCoordinator
    @State private var open = true
    var body: some View {
        Color.clear
            .sheet(isPresented: $open) { AccountSetupView(account: account) }
    }
}

private struct FirstStartCoverHost: View {
    @ObservedObject var account: AccountCoordinator
    var body: some View {
        Text("Home content")
            .fullScreenCover(isPresented: Binding(get: { !account.recordingWithoutSetup && account.step != .ready }, set: { _ in })) {
                AccountSetupView(account: account)
            }
    }
}

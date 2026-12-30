import XCTest
import SwiftUI
@testable import Recap

/// GAP1: a key that checks out is logged in Settings, never shown as the app's top banner; real problems still are.
final class GAP1BannerTests: XCTestCase {
    @MainActor func testSuccessNoticeShowsNoBannerAndProblemStillDoes() async throws {
        let accounts = ClaudeAccounts(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: ClaudeFixtureKeys())
        let size = CGSize(width: 466, height: 678)
        let home = NavigationStack {
            List { Text("Today · 3 conversations · 42 min") }.navigationTitle("Recaps")
        }.modifier(ClaudeNoticeBanner())
        LiveAccessibility.enable()
        let host = UIHostingController(rootView: home.frame(width: size.width, height: size.height))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))

        let success = "Account 1: key checked, working."
        accounts.notice(success, banner: false)
        try await Task.sleep(for: .milliseconds(400)); host.view.layoutIfNeeded()
        XCTAssertFalse(LiveAccessibility.elements(in: host.view).contains { $0.label.contains("key checked") })

        let problem = "Account 1: out of credit."
        accounts.notice(problem)
        try await Task.sleep(for: .milliseconds(400)); host.view.layoutIfNeeded()
        XCTAssertTrue(LiveAccessibility.elements(in: host.view).contains { $0.label.contains(problem) })
        XCTAssertTrue(accounts.activity().contains { $0.text == success }, "the success stays in Settings' activity")
    }
}

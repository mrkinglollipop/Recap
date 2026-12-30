import XCTest
import SwiftUI
import UIKit
import UserNotifications
@testable import Recap

final class SOASettingsRenderTests: XCTestCase {
    @MainActor func testSmallScreensFoldedUnfoldedDefaultAX5() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let provider = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        let account = try AccountTests.Fixture()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("SOA-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, horizontal) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let suffix = "\(pose)-\(typeName)-\(theme)"
                    let pages: [(String, SettingsPage?, [String])] = [
                        ("settings", nil, ["Pendant", "Routines", "Sources", "AI", "Transcription", "Spending", "Recap in Claude", "Reminders", "Notifications", "Privacy", "About"]),
                        ("recording-rules", .recordingRules, ["New Routine"]),
                        ("sources", .sources, ["Use Calendar", "Recap reads only what you turn on"]),
                        ("pendant-placeholder", .pendant, ["Firmware", "Tap", "Microphone Gain"]), // SO-D screen; gain left Advanced in the redo
                        ("ai-placeholder", .ai, ["First Recap", "First Recap Effort", "Improve With", "Improve Effort", "Opus 5.5", "Medium", "Accounts", "Improve Recaps", "Advanced"]),
                        ("transcription-placeholder", .transcription, ["Parakeet", "Apple", "Cloud"]),
                        ("recap-in-claude-placeholder", .recapInClaude, ["Use Recap in Claude"]), // SO-E screen
                        ("privacy", .privacy, ["On-Device Only", "Where Your Data Goes", "Recaps and Questions", "Transcription", "Backup", "Recap in Claude", "Place Names",
                                                 "Sources", "Share a Copy of My Data"]),
                        ("notifications", .notifications, ["Evening Recap", "One notification around 9 PM, even if your recap is still being put together.",
                                                           "Lock Screen Card"]), // Speaker setup is here, not in Pendant.
                        ("follow-ups", .followUps, ["None", "Reminders"]),
                        ("about", .about, ["Version", "Diagnostics"])
                    ]
                    for (name, page, expected) in pages {
                        let screen = ProviderSettingsView(settings: provider, importModel: ImportsModel(sample: true), initialPage: page, account: account.model)
                            .environment(\.horizontalSizeClass, horizontal).environment(\.dynamicTypeSize, type)
                            .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                        try await capture(screen, name: "\(name)-\(suffix)", root: root, size: size, horizontal: horizontal,
                                          scheme: scheme, expected: expected)
                    }
                    let follow = NavigationStack { FollowUpsSettingsScreen(preferences: store) }
                        .environment(\.dynamicTypeSize, type).preferredColorScheme(scheme)
                    store.set("personal", forKey: RemindersPreferences.listID)
                    store.set("Personal", forKey: RemindersPreferences.listTitle)
                    try await capture(follow, name: "follow-ups-reminders-\(suffix)", root: root, size: size, horizontal: horizontal,
                                      scheme: scheme, expected: ["List", "Personal", "You choose what to send, one commitment at a time."])
                    store.set("", forKey: RemindersPreferences.listID)
                    let diagnostics = NavigationStack { SettingsDiagnosticsScreen() }
                        .environment(\.dynamicTypeSize, type).preferredColorScheme(scheme)
                    try await capture(diagnostics, name: "diagnostics-\(suffix)", root: root, size: size, horizontal: horizontal,
                                      scheme: scheme, expected: ["Capture", "Microphone", "Transcription", "Smoothness"])
                }
            }
        }
    }

    @MainActor func testSignedOutAccountCardOpensTodaysSetupSheet() async throws {
        let account = try AccountTests.Fixture()
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let provider = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        try await LiveAccessibility.host(ProviderSettingsView(settings: provider, importModel: ImportsModel(sample: true), account: account.model),
                                        size: CGSize(width: 466, height: 678)) { view in
            let card = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.label.contains("Sign In") && $0.label.contains("Account & Backup") })
            XCTAssertTrue(card.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(500))
            let labels = LiveAccessibility.elements(in: view.window ?? view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Continue with Apple") }, "The existing setup sheet should open: \(labels)")
            XCTAssertNil(account.model.session)
        }
    }

    @MainActor func testNotificationSettingsLinkAppearsOnlyWhenDenied() async throws {
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        for status in [UNAuthorizationStatus.notDetermined, .authorized, .denied] {
            let center = SOANotificationCenter(status: status)
            let model = EveningRecap(defaults: store, center: center)
            await model.refresh()
            try await LiveAccessibility.host(NavigationStack { NotificationsSettingsScreen(eveningRecap: model) }, size: CGSize(width: 466, height: 678)) { view in
                let labels = LiveAccessibility.elements(in: view).map(\.label)
                XCTAssertEqual(labels.contains { $0.contains("Allow Notifications in iOS Settings") }, status == .denied)
                XCTAssertTrue(labels.contains { $0.contains("Evening Recap") })
            }
            XCTAssertEqual(center.requests, 0, "Opening Notifications must never ask for permission")
        }
    }

    @MainActor func testPrivacyNamesOnlyTheProvidersThatHandleRecapsAndQuestions() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = OpenAIFixtureKeys()
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai).add(name: "Fixture", key: "fixture", status: .working)
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .google).add(name: "Fixture", key: "fixture", status: .working)
        let settings = ProviderSettings(defaults: defaults, keys: keys)
        AIPreferences.setFirstRecapModel("gpt-6.2-sol", defaults: defaults)
        AIPreferences.setAskModel("gemini-4-neon", defaults: defaults)
        try await LiveAccessibility.host(NavigationStack { PrivacySettingsScreen(settings: settings) }, size: CGSize(width: 466, height: 678)) { view in
            let row = try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label.contains("Recaps and Questions") })
            XCTAssertTrue(row.label.contains("ChatGPT"))
            XCTAssertTrue(row.label.contains("Gemini"))
            XCTAssertFalse(row.label.contains("Claude"))
        }
    }

    @MainActor func testPrivacyLinkOpensConfiguredPolicyAndIsAbsentWithoutOne() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = ProviderSettings(defaults: defaults, keys: FakeProviderKeys())
        let url = try XCTUnwrap(RecapIdentity.privacyPolicyURL(info: ["RecapPrivacyPolicyURL": "https://recap.example.com/v1/privacy"]))
        XCTAssertNil(RecapIdentity.privacyPolicyURL(info: [:]))
        XCTAssertNil(RecapIdentity.privacyPolicyURL(info: ["RecapPrivacyPolicyURL": ""]))
        XCTAssertNil(RecapIdentity.privacyPolicyURL(info: ["RecapPrivacyPolicyURL": "file:///v1/privacy"]))
        var opened: URL?
        for destination in [nil, url] as [URL?] {
            let screen = NavigationStack { PrivacySettingsScreen(settings: settings, policyURL: destination) }
                .environment(\.openURL, OpenURLAction { url in
                    opened = url
                    return .handled
                })
            try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
                let row = LiveAccessibility.revealed(in: view) { $0.label.contains("Privacy Policy") }
                if let destination {
                    let link = try XCTUnwrap(row)
                    XCTAssertTrue(LiveAccessibility.activate(link))
                    XCTAssertEqual(opened, destination)
                } else {
                    XCTAssertNil(row)
                    XCTAssertNil(opened)
                }
            }
        }
    }

    @MainActor func testPrivacyNamesOpenRouterWhenItIsTheClaudeBackup() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = ClaudeFixtureKeys()
        defaults.set(true, forKey: ClaudeAccounts.fallbackKey)
        let settings = ProviderSettings(defaults: defaults, keys: keys)
        try await LiveAccessibility.host(NavigationStack { PrivacySettingsScreen(settings: settings) }, size: CGSize(width: 466, height: 678)) { view in
            let row = try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label.contains("Recaps and Questions") })
            XCTAssertTrue(row.label.contains("Claude"))
            XCTAssertTrue(row.label.contains("OpenRouter"))
        }
    }

    @MainActor func testPrivacyReflectsOnDeviceOnlyAndFollowUpsNoneClearsDestination() async throws {
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        settings.onDeviceOnly = true
        try await LiveAccessibility.host(NavigationStack { PrivacySettingsScreen(settings: settings) }, size: CGSize(width: 466, height: 678)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label.contains("Recaps and Questions") && $0.label.contains("On iPhone") })
            XCTAssertTrue(nodes.contains { $0.label.contains("Place Names") && $0.label.contains("Off") })
            XCTAssertFalse(nodes.contains { $0.label.contains("nothing leaves") })
            XCTAssertTrue(nodes.contains { $0.label.contains("sharing") && $0.label.contains("Recap in Claude") })
            XCTAssertFalse(nodes.contains { $0.label.contains("AI provider") })
        }
        store.set("personal", forKey: RemindersPreferences.listID)
        store.set("Personal", forKey: RemindersPreferences.listTitle)
        try await LiveAccessibility.host(NavigationStack { FollowUpsSettingsScreen(preferences: store) }, size: CGSize(width: 466, height: 678)) { view in
            let none = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "None" && $0.isButton })
            XCTAssertTrue(none.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(store.string(forKey: RemindersPreferences.listID), "")
            XCTAssertEqual(store.string(forKey: RemindersPreferences.listTitle), "None")
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label.contains("List") && $0.isButton })
        }
    }

    @MainActor private func capture<V: View>(_ screen: V, name: String, root: URL, size: CGSize,
                                            horizontal: UserInterfaceSizeClass, scheme: ColorScheme, expected: [String]) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = horizontal == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let host = UIHostingController(rootView: screen.frame(width: size.width, height: size.height)); host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.frame = CGRect(origin: .zero, size: size); window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
        host.view.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(500))
        var labels: [String] = []
        for step in 0..<24 {
            host.view.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            let nodes = LiveAccessibility.elements(in: host.view); labels += nodes.map(\.label)
            let tree: [[String: Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel": node.label, "type": node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("\(name)-\(step).json"))
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("\(name)-\(step).png"))
            var moved = false
            for scroll in scrolls(host.view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                let target = min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.65)
                if target > scroll.contentOffset.y + 1 { moved = true; scroll.setContentOffset(CGPoint(x: 0, y: target), animated: false) }
            }
            if !moved {
                // Insets can leave content scrollable even when its estimated height fits the frame.
                // Let lazy footers publish their AX nodes after drawHierarchy completes its render.
                try await Task.sleep(for: .milliseconds(120))
                host.view.layoutIfNeeded()
                labels += LiveAccessibility.elements(in: host.view).map(\.label)
                if expected.allSatisfy({ expected in labels.contains { $0.contains(expected) } }) { break }
            }
        }
        for label in expected { XCTAssertTrue(labels.contains { $0.contains(label) }, "\(name) missing \(label): \(labels)") }
        // The picker's row would read "AI provider…". Sources' Photos footer (#344) says photos go "to your AI provider", which is not it.
        XCTAssertFalse(labels.contains { $0.hasPrefix("AI provider") || $0.hasPrefix("AI Provider") }, "Provider picker was removed: \(labels.filter { $0.contains("AI provider") })")
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(labels), options: .prettyPrinted).write(to: root.appendingPathComponent("\(name)-labels.json"))
    }
}

private final class SOANotificationCenter: EveningNotificationCenter {
    let status: UNAuthorizationStatus
    var requests = 0
    init(status: UNAuthorizationStatus) { self.status = status }
    func authorization() async -> UNAuthorizationStatus { status }
    func requestAuthorization() async throws -> Bool { requests += 1; return false }
    func add(_ request: UNNotificationRequest) async throws { XCTFail("Settings must not post a recap") }
    func pendingRequests() async -> [UNNotificationRequest] { [] }
    func removePending(_ identifiers: [String]) {}
}

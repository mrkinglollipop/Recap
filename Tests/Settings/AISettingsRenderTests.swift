import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// SO-B (R175): Settings › AI and its screens, folded (Duo) and unfolded, at default type and AX5.
/// Shots and their accessibility labels are saved in SOB-shots/.
final class AISettingsRenderTests: XCTestCase {
    struct Kit {
        let provider: ProviderSettings
        let claude: ClaudeSettings
        let spending: SpendingModel
        let balance: OpenRouterBalance
        let openAI: ClaudeSettings
        let google: ClaudeSettings
    }
    @MainActor private func kit() throws -> Kit {
        let fixture = try QueueFixture()
        let defaults = try AccountSettings(database: fixture.database)
        // One finished recap, so each model row shows its per-recap estimate.
        let conversation = try fixture.conversation([("Fixture plans", t0, t0 + 5000)])
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        try fixture.write { db in try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,output_tokens) VALUES(?,1,2,'ok',6000,1000)", arguments: [job.id]) }
        let keys = ClaudeFixtureKeys()
        keys.values = ["1": "sk-ant-api03-fixture-4f2A", "2": "sk-ant-api03-fixture-77c1", "3": "sk-ant-api03-fixture-0b9e"]
        keys.providers = [.openrouter: "sk-or-v1-fixture-a91c"]
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys)
        defaults.set(["1", "2", "3"], forKey: ClaudeAccounts.listKey)
        for (id, name, status) in [("1", "Personal", ClaudeAccountStatus.outOfCredit), ("2", "Work", .working), ("3", "Side Project", .keyRejected)] {
            accounts.setName(name, for: id); accounts.setStatus(status, for: id)
        }
        defaults.set(true, forKey: ClaudeAccounts.fallbackKey)
        accounts.notice("Personal is out of credit; switched to Work.")
        let provider = ProviderSettings(defaults: defaults, keys: keys)
        let claude = ClaudeSettings(defaults: defaults, keys: keys, http: AskFakeHTTP([]), database: { fixture.database })
        let spending = SpendingModel(settings: provider, defaults: defaults, database: { fixture.database }, kick: {}, cancelBatch: { _ in })
        let local = UserDefaults(suiteName: "sob-render-" + UUID().uuidString)!
        local.set(NSNumber(value: Int64(7_800_000)), forKey: "spending.balance.cached")
        let balance = OpenRouterBalance(defaults: local, settings: defaults, keys: keys, fetch: { _ in Data(#"{"data":{"limit_remaining":7.8}}"#.utf8) }, notify: { _ in })
        let openAI = ClaudeSettings(defaults: defaults, keys: keys, http: AskFakeHTTP([]), database: { fixture.database }, vendor: .openai)
        let google = ClaudeSettings(defaults: defaults, keys: keys, http: AskFakeHTTP([]), database: { fixture.database }, vendor: .google)
        return Kit(provider: provider, claude: claude, spending: spending, balance: balance, openAI: openAI, google: google)
    }

    @MainActor func testEmptyAccountsInviteAnyProviderKey() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database), keys = FakeProviderKeys()
        let model = { (vendor: ProcessingProvider) in ClaudeSettings(defaults: defaults, keys: keys, database: { database }, vendor: vendor) }
        let screen = NavigationStack { List { AIAccountsSection(claude: model(.anthropic), openAI: model(.openai), google: model(.google)) } }
        try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            let prompt = try XCTUnwrap(labels.first { $0.contains("key to write recaps") })
            XCTAssertFalse(prompt.contains("Claude"), prompt)
            XCTAssertTrue(labels.contains("Add Account"))
        }
    }

    @MainActor func testEmptyAccountsStaySilentAboutKeysWhileOnDeviceOnly() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let defaults = try AccountSettings(database: database), keys = FakeProviderKeys()
        let model = { (vendor: ProcessingProvider) in ClaudeSettings(defaults: defaults, keys: keys, database: { database }, vendor: vendor) }
        let screen = NavigationStack { List { AIAccountsSection(claude: model(.anthropic), openAI: model(.openai), google: model(.google),
                                                               onDeviceOnly: true) } }
        try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertFalse(labels.contains { $0.contains("key to write recaps") })
            XCTAssertTrue(labels.contains("Add Account"))
        }
    }

    @MainActor func testAIScreensFoldedUnfoldedDefaultAndAX5() async throws {
        let k = try kit()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SOB-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let screens: [(String, AnyView, [String])] = [
            // Settings redo, part 2: Claude and OpenAI accounts in one list, Effort inline, Redo All under Improve.
            ("5-ai", AnyView(AISettingsScreen(provider: k.provider, claude: k.claude, openAI: k.openAI, google: k.google, spending: k.spending, balance: k.balance)),
             ["First Recap", "First Recap Effort", "Improve With", "Improve Effort", "Opus 5.5", "Medium", "Personal", "Work", "In Use", "Side Project", "Add Account", "Switch Automatically",
              "Manage Accounts", "Improve Recaps", "Redo All Recaps", "Advanced"]),
            ("5a-model", AnyView(AIModelScreen(claude: k.claude, questions: false)),
             ["Opus 5.5", "Default · about 4¢ a recap", "Sonnet 5.5", "Haiku 5.5", "Fable 5.2", "Costs are from your own recent recaps."]),
            // First Recap's picker lists cloud models only.
            ("5a-first-recap", AnyView(AIModelScreen(claude: k.claude, questions: false, firstRecap: true)),
             ["Opus 5.5", "Most Thorough · about 4¢ a recap", "Sonnet 5.5", "Default", "Haiku 5.5", "Fable 5.2", "GPT-6.2 Sol", "Other AI steps have their own models in Other Uses."]),
            ("5c-accounts", AnyView(AIAccountsManageScreen(claude: k.claude, openAI: k.openAI, google: k.google)),
             ["Personal", "Out of credit", "Work", "Working", "In Use", "Side Project", "Key not accepted",
              "Recap uses the first account that works.", "Switch Automatically", "Recent Activity"]),
            ("5d-account", AnyView(ClaudeAccountScreen(model: k.claude, id: "1")),
             ["Name", "API Key", "sk-ant-…4f2A", "Status", "Out of credit", "Spent This Month", "Check Again", "Replace Key", "Delete Account", "Removes the key from this iPhone."]),
            ("5e-add-empty", AnyView(ClaudeKeySheet(model: k.claude, mode: .add)),
             ["Add Claude Account", "Name", "API Key", "Kept in the Keychain on this iPhone.", "Open Anthropic Console"]),
            ("5e-add-checking", AnyView(ClaudeKeySheet(model: k.claude, mode: .add, name: "Personal", key: "sk-ant-api03-fixture-4f2A", checking: true)),
             ["Add Claude Account", "Checking key…"]),
            ("5e-add-error", AnyView(ClaudeKeySheet(model: k.claude, mode: .add, name: "Personal", key: "sk-ant-api03-fixture-4f2A", problem: "Anthropic didn’t accept this key. Paste it again.")),
             ["Anthropic didn’t accept this key. Paste it again.", "Open Anthropic Console"]),
            ("5f-advanced", AnyView(AIAdvancedScreen(claude: k.claude, spending: k.spending, balance: k.balance)),
             ["OpenRouter", "On", "A backup for when every Claude account fails.", "Half-Price Catch-Up", "Big jobs take about a day, at half price."]),
            // Model choice: questions and every other AI step each have their own row.
            ("5h-other-uses", AnyView(AIOtherUsesScreen(claude: k.claude)),
             ["Questions", "Model", "Same as Recaps", "Effort", "High", "Day & Week Summaries", "People", "Related Links", "Topic Summaries",
              "Topic & Template Ideas", "Fable is used only where you pick it."]),
            ("5h-links-model", AnyView(AIUseModelScreen(claude: k.claude, use: .links)),
             ["Default", "Sonnet 5.5", "Opus 5.5", "Haiku 5.5", "GPT-6.2 Sol"]),
            ("5h-summaries-model", AnyView(AIUseModelScreen(claude: k.claude, use: .summaries)),
             ["Default", "Opus 5.5 · follows Improve With", "GPT-6.2 Sol"]),
            ("5f-questions-model", AnyView(AIModelScreen(claude: k.claude, questions: true)),
             ["Same as Recaps", "Opus 5.5", "Sonnet 5.5", "Haiku 5.5"]),
            ("5g-openrouter", AnyView(OpenRouterSettingsScreen(claude: k.claude, balance: k.balance)),
             ["Use if Claude Fails", "Runs the same Claude model through OpenRouter.", "API Key", "sk-or-…a91c", "Credit Left", "$7.80", "Also pays for cloud transcription.", "Remove Key"]),
            ("5-activity", AnyView(ClaudeActivityScreen(model: k.claude)),
             ["Personal is out of credit; switched to Work."]),
            ("5-cheaper-route", AnyView(CheaperRouteScreen(spending: k.spending)), ["Half-Price Catch-Up"]), // SO-F's switch
        ]
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (name, screen, expected) in screens {
                    k.claude.refresh(); k.claude.loadKeyHints()
                    let framed = Self.frame(screen, unfolded: sizeClass == .regular, sheet: name.hasPrefix("5e-"))
                        .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                    try await capture(framed, root: root, name: "\(name)-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, expected: expected)
                }
            }
        }
    }

    /// Retains CLA1/SO-A's on-device-only AI matrix, including dark mode.
    @MainActor func testOnDeviceAIScreenFoldedUnfoldedLightDarkDefaultAX5() async throws {
        let k = try kit()
        k.provider.onDeviceOnly = true
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SOB-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                    let screen = AnyView(AISettingsScreen(provider: k.provider, claude: k.claude, openAI: k.openAI, google: k.google, spending: k.spending, balance: k.balance))
                    let framed = Self.frame(screen, unfolded: sizeClass == .regular, sheet: false)
                        .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                        .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    try await capture(framed, root: root, name: "on-device-\(pose)-\(theme)-\(typeName)", size: size, sizeClass: sizeClass,
                                      expected: ["On-Device Only is on", "First Recap", "First Recap Effort", "Improve With", "Improve Effort", "Accounts", "Improve Recaps", "Advanced"], scheme: scheme)
                }
            }
        }
    }

    /// Unfolded, Settings is a split view (R154): the list on the left, this screen on the right.
    @MainActor @ViewBuilder static func frame(_ screen: AnyView, unfolded: Bool, sheet: Bool) -> some View {
        if unfolded {
            NavigationSplitView(columnVisibility: .constant(.all)) {
                List {
                    Section { Label("Sam", systemImage: "person.crop.circle") }
                    Section { Text("Pendant"); Text("Rules") }
                    Section { Text("AI").listRowBackground(Color(uiColor: .systemGray5)); Text("Transcription"); Text("Spending") }
                    Section { Text("Recap in Claude"); Text("Reminders"); Text("Imports") }
                    Section { Text("Notifications"); Text("Privacy"); Text("About") }
                }.navigationTitle("Settings").toolbar(removing: .sidebarToggle)
            } detail: { if sheet { screen } else { NavigationStack { screen } } }
                .navigationSplitViewStyle(.balanced)
        } else if sheet {
            screen
        } else {
            NavigationStack { screen }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass, expected: [String], scheme: ColorScheme = .light) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height)); host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.frame = CGRect(origin: .zero, size: size); window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        var labels: [String] = []
        func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
        var step = 0, atEnd = false
        while !atEnd && step < 24 {
            host.view.layoutIfNeeded(); try await Task.sleep(nanoseconds: 120_000_000)
            labels += LiveAccessibility.elements(in: host.view).map(\.label)
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
            XCTAssertTrue(drawn, name)
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("\(name)-\(step).png"))
            atEnd = true
            // The navigation bar insets the list, so content shorter than the bounds can still run past the visible
            // area (GPT1's OpenAI Accounts row put AI's Advanced there, folded at default type, with On-Device Only on).
            for scroll in scrolls(host.view)
            where scroll.contentSize.height + scroll.adjustedContentInset.top + scroll.adjustedContentInset.bottom > scroll.bounds.height {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                if scroll.contentOffset.y < bottom - 1 {
                    atEnd = false
                    // Step by the visible height (under the bar), not the bounds: at AX5 the large navigation bar covers
                    // so much that a bounds-sized step skipped whole rows (Improve Recaps), and List builds only visible rows.
                    let visible = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
                    scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + max(44, visible * 0.7))), animated: false)
                }
            }
            step += 1
        }
        for text in expected { XCTAssertTrue(labels.contains { $0.contains(text) }, "\(name) is missing \(text)") }
        for removed in ["xAI", "Grok", "grok", "AI provider", "Processing model", "Answer model", "Mythos", "mythos"] {
            // Dictation shows its service (xAI Grok by default); the old provider rows do not appear.
            XCTAssertFalse(labels.contains { $0.contains(removed) && !$0.hasPrefix("Dictation") }, "\(name) still shows \(removed)")
        }
        try JSONSerialization.data(withJSONObject: Array(Set(labels)).sorted(), options: [.prettyPrinted]).write(to: root.appendingPathComponent(name + "-labels.json"))
    }
}

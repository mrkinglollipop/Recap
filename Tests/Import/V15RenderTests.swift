import XCTest
import SwiftUI
import UIKit
@testable import Recap

@MainActor final class V15RenderTests: XCTestCase {
    private final class AdaptiveWidth: ObservableObject {
        @Published var value: UserInterfaceSizeClass = .compact
    }
    private struct AdaptiveContent<Content: View>: View {
        @ObservedObject var width: AdaptiveWidth
        @ViewBuilder var content: Content
        var body: some View { content.environment(\.horizontalSizeClass, width.value) }
    }
    func testDuoFoldKeepsPendingRecoveryAndTypedProfile() async throws {
        let world = try RecoveryWorld(withCode: false)
        let phone = try world.phone(holdingKey: true)
        let recovery = RecoveryCodeModel(purpose: .setUp, service: phone.service, server: world.server, account: world.account, apple: nil)
        await recovery.start()
        let code = try XCTUnwrap(recovery.pending).code.text
        let width = AdaptiveWidth()
        let recoveryView = AdaptiveContent(width: width) {
            AccountSetupLayout(step: .recoveryCode) { RecoveryCodeFlowView(model: recovery, onDone: {}) }
        }
        try await LiveAccessibility.host(recoveryView, size: CGSize(width: 951, height: 669)) { _ in
            for size in [UserInterfaceSizeClass.regular, .compact] {
                width.value = size
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertEqual(recovery.pending?.code.text, code, "Folding must not invoke the recovery flow’s leave handler")
            }
        }
        let profile = try AccountTests.Fixture(); await profile.model.signIn(anchor: UIWindow())
        let profileView = AdaptiveContent(width: width) { AccountSetupView(account: profile.model) }
        func fields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        try await LiveAccessibility.host(profileView, size: CGSize(width: 951, height: 669)) { view in
            let field = try XCTUnwrap(fields(view).first)
            field.becomeFirstResponder(); field.insertText("V15 Name"); field.resignFirstResponder()
            for size in [UserInterfaceSizeClass.regular, .compact] {
                width.value = size
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertEqual(fields(view).first?.text, "V15 Name", "The typed name survives a fold")
            }
        }
    }

    func testCheckShowsTheImportTranscriptionDestination() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = FakeProviderKeys()
        try keys.save("fixture", for: .openrouter)
        let provider = ProviderSettings(defaults: defaults, keys: keys)
        let transcriber = TranscriberSettings(defaults: defaults, keys: keys)
        transcriber.choice = .cloud
        let size = CGSize(width: 466, height: 678)

        try await LiveAccessibility.host(ImportCheckView(model: .fixture("check-found"), provider: provider, transcriber: transcriber), size: size) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("OpenRouter") })
            XCTAssertFalse(labels.contains { $0.contains("Transcribed on this iPhone") })
        }
        provider.onDeviceOnly = true
        try await LiveAccessibility.host(ImportCheckView(model: .fixture("check-found"), provider: provider, transcriber: transcriber), size: size) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("this iPhone") })
            XCTAssertFalse(labels.contains { $0.contains("OpenRouter") })
        }
        provider.onDeviceOnly = false
        let text = ImportsModel.fixture("check-found")
        text.text = try TranscriptParser.parse(pastedText: "The library opens on Saturday.")
        try await LiveAccessibility.host(ImportCheckView(model: text, provider: provider, transcriber: transcriber), size: size) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Added as one conversation") })
            XCTAssertFalse(labels.contains { $0.contains("OpenRouter") })
        }
    }

    func testDuoFoldKeepsTheImportBeingChecked() async throws {
        let width = AdaptiveWidth()
        let model = ImportsModel.fixture("check-found")
        let root = AdaptiveContent(width: width) { NavigationStack { ImportsView(model: model) } }
        try await LiveAccessibility.host(root, size: CGSize(width: 951, height: 669)) { _ in
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(model.screen, .check)
            for size in [UserInterfaceSizeClass.regular, .compact] {
                width.value = size
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(model.screen, .check, "A presentation-only fold must not close the import")
            }
        }
    }

    func testSettingsHostedFoldKeepsTheImportBeingChecked() async throws {
        let suite = "V15.Settings.Fold." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: FakeKeys())
        let width = AdaptiveWidth()
        let model = ImportsModel.fixture("check-found")
        let evidence = model.evidence?.start
        let root = AdaptiveContent(width: width) {
            ProviderSettingsView(settings: settings, importModel: model, showImports: true, account: nil)
        }
        try await LiveAccessibility.host(root, size: CGSize(width: 951, height: 669)) { view in
            try await Task.sleep(for: .milliseconds(700))
            for (transition, size) in [UserInterfaceSizeClass.regular, .compact, .regular].enumerated() {
                view.window?.traitOverrides.horizontalSizeClass = size == .regular ? .regular : .compact
                width.value = size
                for _ in 0..<30 {
                    try await Task.sleep(for: .milliseconds(100))
                    let sheet = view.window?.rootViewController?.presentedViewController
                    let labels = LiveAccessibility.elements(in: size == .regular ? view : sheet?.view ?? view).map(\.label)
                    if labels.contains("Add a Recording") && (size == .compact ? sheet != nil : labels.contains("Imports") && sheet == nil) { break }
                }
                XCTAssertEqual(model.screen, .check, "Settings must retain the check across presentation changes")
                XCTAssertEqual(model.evidence?.start, evidence)
                let sheet = view.window?.rootViewController?.presentedViewController
                let nodes = LiveAccessibility.elements(in: size == .regular ? view : try XCTUnwrap(sheet).view)
                XCTAssertTrue(nodes.contains { $0.label == "Add a Recording" }, "The active check stays visible after folding")
                if size == .regular {
                    XCTAssertTrue(nodes.contains { $0.label == "Imports" }, "Unfolding shows the import list beside the check")
                    XCTAssertNil(sheet, "The unfolded split is inline in the Settings host")
                } else {
                    XCTAssertNil(sheet?.presentedViewController, "Folding must leave exactly one presentation owner")
                }
                let window = try XCTUnwrap(view.window)
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V15-shots/settings-hosted-final")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let name = "transition-\(transition + 1)-\(size == .regular ? "unfolded" : "folded")"
                let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)) }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
            }
        }
    }

    func testSettingsHostedImportCheckFoldedAndUnfolded() async throws {
        let suite = "V15.Settings." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: FakeKeys())
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let model = ImportsModel.fixture("check-found")
                    let root = ProviderSettingsView(settings: settings, importModel: model, showImports: true, account: nil)
                        .environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                        view.window?.traitOverrides.preferredContentSizeCategory = type == .accessibility5 ? .accessibilityExtraExtraExtraLarge : .large
                        try await Task.sleep(for: .milliseconds(700))
                        let window = try XCTUnwrap(view.window)
                        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V15-shots/settings-hosted-final")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let name = "\(pose)-\(typeName)-\(mode)"
                        let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)) }
                        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                        let sheet = window.rootViewController?.presentedViewController
                        let visible: UIView = pose == "unfolded" ? view : try XCTUnwrap(sheet).view
                        XCTAssertEqual(visible.traitCollection.preferredContentSizeCategory, type == .accessibility5 ? .accessibilityExtraExtraExtraLarge : .large)
                        let nodes = LiveAccessibility.elements(in: visible)
                        try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
                        if pose == "unfolded" {
                            XCTAssertTrue(nodes.contains { $0.label == "Imports" }, "The actual Settings-owned presentation contains the import list")
                            XCTAssertNil(sheet, "The unfolded split is inline in the Settings host")
                        }
                        XCTAssertTrue(nodes.contains { $0.label == "Add a Recording" }, "The check is beside that list")
                        XCTAssertNil(sheet?.presentedViewController, "There is at most one presentation owner")
                        XCTAssertEqual(model.screen, .check)
                        if type.isAccessibilitySize {
                            func scrolls(_ v: UIView) -> [UIScrollView] { (v as? UIScrollView).map { [$0] } ?? v.subviews.flatMap(scrolls) }
                            for _ in 0..<3 {
                                for scroll in scrolls(visible) {
                                    let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                                    scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                                }
                                try await Task.sleep(for: .milliseconds(100))
                            }
                            let bottom = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)) }
                            try XCTUnwrap(bottom.pngData()).write(to: folder.appendingPathComponent(name + "-bottom.png"))
                            try LiveAccessibility.elements(in: visible).map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-bottom-tree.txt"), atomically: true, encoding: .utf8)
                        }
                    }
                }
            }
        }
    }

    func testSettingsCompactPresentationDismissalClosesTheImport() async throws {
        let suite = "V15.Settings.Dismiss." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: FakeKeys())
        let model = ImportsModel.fixture("check-found")
        let root = ProviderSettingsView(settings: settings, importModel: model, showImports: true, account: nil)
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(700))
            let sheet = try XCTUnwrap(view.window?.rootViewController?.presentedViewController)
            sheet.dismiss(animated: true)
            for _ in 0..<30 {
                if model.screen == nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertNil(model.screen, "Dismissing the compact presentation still leaves the import flow")
        }
    }

    func testImportsOnboardingRecoveryMatrix() async throws {
        let welcome = try AccountTests.Fixture()
        let profile = try AccountTests.Fixture(); await profile.model.signIn(anchor: UIWindow())
        let unavailable = try AccountTests.Fixture(); unavailable.remote.error = URLError(.cannotConnectToHost)
        await unavailable.model.signIn(anchor: UIWindow())
        let world = try RecoveryWorld(withCode: false)
        let phone = try world.phone(holdingKey: true)
        let restore = try ArchiveRestoreTests.Fixture()
        defer { restore.close() }
        let restoreAccount = try restore.coordinator(saved: restore.session, proof: A8ProofHTTP(restore.remote))
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular),
                                       ("17promax", CGSize(width: 440, height: 956), .compact)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let recovery = RecoveryCodeModel(purpose: .setUp, service: phone.service, server: world.server, account: world.account, apple: nil)
                    await recovery.start()
                    let check = ImportsModel.fixture("check-found")
                    check.text = try TranscriptParser.parse(pastedText: "Sam: We will bring the forms.\n\nTheo: Saturday works.")
                    check.ownerSpeaker = "Sam"
                    let textProgress = ImportsModel.fixture("progress")
                    textProgress.text = check.text
                    let acceptedWorld = try RecoveryWorld()
                    let acceptedPhone = try acceptedWorld.phone(holdingKey: false)
                    let accepted = RecoveryCodeModel(purpose: .enter, service: acceptedPhone.service, server: acceptedWorld.server, account: acceptedWorld.account, apple: nil)
                    await accepted.start()
                    accepted.typed = try XCTUnwrap(acceptedWorld.oldCode).text
                    await accepted.submit(anchor: nil)
                    XCTAssertNotNil(accepted.accepted)
                    let deletion = AccountDeletionTests.Fixture()
                    let adoption = AccountKeyAdoption(store: RecordingAccountKeys(), transport: MemoryAccountKeyServer())
                    let screens: [(String, AnyView)] = [
                        ("imports", AnyView(NavigationStack { ImportsView(model: .fixture("list")) })),
                        ("check", pose == "unfolded" ? AnyView(NavigationStack { ImportsView(model: check) }) : AnyView(ImportFlowView(model: check))),
                        ("progress", AnyView(ImportFlowView(model: .fixture("progress-background")))),
                        ("text-progress", AnyView(ImportFlowView(model: textProgress))),
                        ("restore", AnyView(AccountSetupLayout(step: .restoreRequired) { AccountRestoreView(account: restoreAccount, restore: restore.driver) })),
                        ("accepted", AnyView(RecoveryCodeEntryView(model: accepted, onDone: {}))),
                        ("failed", AnyView(ImportFlowView(model: .fixture("failed")))),
                        ("key", AnyView(AccountSetupLayout(step: .keyAdoption) { ScrollView { AccountKeySetupView(adoption: adoption, retry: {}).padding(24) } })),
                        ("delete", AnyView(AccountDeletionView(model: deletion.model))),
                        ("welcome", AnyView(AccountSetupView(account: welcome.model))),
                        ("profile", AnyView(AccountSetupView(account: profile.model))),
                        ("server", AnyView(AccountSetupView(account: unavailable.model))),
                        ("recovery", AnyView(AccountSetupLayout(step: .recoveryCode) {
                            RecoveryCodeFlowView(model: recovery, onDone: {}, onLater: {})
                        }))]
                    for (screen, view) in screens {
                        try await LiveAccessibility.host(view.environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme), size: size, sizeClass: sizeClass) { view in
                            try await Task.sleep(for: .milliseconds(350))
                            let nodes = LiveAccessibility.elements(in: view)
                            if screen == "progress" || screen == "text-progress" {
                                XCTAssertEqual(nodes.filter { $0.isButton }.reduce(0) { $0 + $1.label.components(separatedBy: "Cancel").count - 1 }, 1)
                                if screen == "progress" { XCTAssertTrue(nodes.contains { $0.label.contains("23 of 54 min") }) }
                            }
                            if screen == "check" && pose == "unfolded" && typeName == "default" {
                                XCTAssertTrue(nodes.contains { $0.label == "Imports" })
                                XCTAssertTrue(nodes.contains { $0.label == "Which one is you?" || $0.label.contains("Sam") })
                            }
                            if screen == "welcome" && pose != "unfolded" {
                                XCTAssertTrue(nodes.contains { $0.label == "Step 1 of 4: Sign in" })
                            }
                            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V15-shots")
                            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                            let name = "\(screen)-\(pose)-\(typeName)-\(mode)"
                            func save(_ suffix: String) throws {
                                let image = UIGraphicsImageRenderer(size: size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
                                try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + suffix + ".png"))
                            }
                            try save("")
                            try nodes.map(\.description).joined(separator: "\n").write(to: root.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
                            func scrolls(_ v: UIView) -> [UIScrollView] { (v as? UIScrollView).map { [$0] } ?? v.subviews.flatMap(scrolls) }
                            var scrolled = false
                            // List measures additional rows lazily after each scroll settles.
                            for _ in 0..<3 {
                                for scroll in scrolls(view) {
                                    let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                                    if bottom > scroll.contentOffset.y + 1 { scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false); scrolled = true }
                                }
                                if scrolled { try await Task.sleep(for: .milliseconds(100)) }
                            }
                            if scrolled {
                                try save("-bottom")
                                try LiveAccessibility.elements(in: view).map(\.description).joined(separator: "\n").write(to: root.appendingPathComponent(name + "-bottom-tree.txt"), atomically: true, encoding: .utf8)
                            }
                        }
                    }
                }
            }
        }
    }
}

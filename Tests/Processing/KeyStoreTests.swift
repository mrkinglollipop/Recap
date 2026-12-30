import XCTest
import Security
import SwiftUI
import UIKit
import Combine
@testable import Recap

final class KeyStoreTests: XCTestCase {
    func testIsolatedKeychainRoundTripAndAttributes() throws {
        let store = KeyStore(service: "recap.tests.\(UUID().uuidString)")
        defer { for provider in ProcessingProvider.allCases { try? store.delete(for: provider) } }
        do {
            let fixture = TestProviderSecrets.value
            for provider in ProcessingProvider.allCases {
                let initiallySaved = try store.contains(provider)
                XCTAssertFalse(initiallySaved)
                try store.save(fixture, for: provider)
                let saved = try store.contains(provider), read = try store.read(for: provider)
                XCTAssertTrue(saved); XCTAssertTrue(read == fixture)
                var query = store.query(for: provider)
                query[kSecReturnAttributes as String] = true
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                guard status == errSecSuccess else { throw KeyStoreError.status(status) }
                let attributes = try XCTUnwrap(result as? [String: Any])
                // Keys follow the owner to a new iPhone through iCloud Keychain.
                XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
                XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, true)
                try store.save(UUID().uuidString, for: provider)
                let replacement = try store.read(for: provider)
                XCTAssertTrue(replacement != fixture)
                try store.delete(for: provider); try store.delete(for: provider)
                let remains = try store.contains(provider), deleted = try store.read(for: provider)
                XCTAssertFalse(remains); XCTAssertTrue(deleted == nil)
            }
        } catch KeyStoreError.missingEntitlement {
            #if targetEnvironment(simulator)
            throw XCTSkip("Unsigned simulator test host has no Keychain entitlement (-34018). Real Keychain round-trip and attributes require the signed phone build.")
            #else
            throw KeyStoreError.missingEntitlement
            #endif
        }
    }
    func testFakeStoreRoundTripAndProviderIsolation() throws {
        let store = FakeProviderKeys(), fixture = TestProviderSecrets.value
        try store.save(fixture, for: .xai)
        XCTAssertTrue(try store.read(for: .xai) == fixture)
        XCTAssertTrue(try store.read(for: .openrouter) == nil)
        try store.delete(for: .xai)
        XCTAssertTrue(try store.read(for: .xai) == nil)
        XCTAssertEqual(KeyStoreError.status(errSecMissingEntitlement), .missingEntitlement)
        XCTAssertEqual(KeyStoreError.status(errSecAuthFailed), .unavailable(errSecAuthFailed))
    }
    @MainActor func testMissingEntitlementShownSafely() throws {
        let suite = "recap.settings.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: UnentitledKeys())
        XCTAssertEqual(settings.status, KeyStoreError.missingEntitlement.errorDescription)
        settings.keyDraft = UUID().uuidString; settings.saveKey()
        XCTAssertEqual(settings.status, KeyStoreError.missingEntitlement.errorDescription)
        XCTAssertTrue(settings.keyDraft.isEmpty)
        settings.removeKey()
        XCTAssertEqual(settings.status, KeyStoreError.missingEntitlement.errorDescription)
    }
    @MainActor func testRecapKeyStatusChecksFirstAndImproveVendors() throws {
        let suite = "recap.settings.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys()
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .anthropic)
            .add(name: "Claude", key: "sk-ant-fixture", status: .working)
        XCTAssertTrue(AIPreferences.setModel("claude-opus-5-5", defaults: defaults))
        XCTAssertTrue(AIPreferences.setFirstRecapModel("gpt-6.2-sol", defaults: defaults))
        let settings = ProviderSettings(defaults: defaults, keys: keys)
        XCTAssertFalse(settings.keySaved, "the missing First Recap vendor is not ready")
        XCTAssertTrue(settings.improveKeySaved, "Improve uses its own available vendor")
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai)
            .add(name: "ChatGPT", key: "sk-openai-fixture", status: .working)
        settings.refreshKeyStatus()
        XCTAssertTrue(settings.keySaved)
        XCTAssertTrue(settings.improveKeySaved)
    }
    @MainActor func testSettingsPersistsOnlyPreferencesAndClearsDrafts() async throws {
        let suite = "recap.settings.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(), settings = ProviderSettings(defaults: defaults, keys: keys, catalog: FakeModelCatalog())
        // R175: Claude is the only provider. The generic key path is still exercised through OpenRouter's key.
        XCTAssertEqual(settings.provider, .anthropic)
        settings.provider = .openrouter
        let fixture = TestProviderSecrets.value
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try RecapDatabase(path: directory.appendingPathComponent("recap.sqlite").path)
        // Exercise preferences with an open fixture database, then inspect its SQLite sidecars too.
        _ = database
        settings.keyDraft = fixture; settings.saveKey()
        XCTAssertTrue(settings.keySaved); XCTAssertTrue(settings.keyDraft.isEmpty)
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { String(describing: $0).contains(fixture) })
        settings.keyDraft = fixture; settings.provider = .xai
        XCTAssertTrue(settings.keyDraft.isEmpty); XCTAssertFalse(settings.keySaved)
        settings.provider = .openrouter
        try keys.save(fixture, for: .openrouter)
        await settings.loadModels()
        settings.selectModel("fixture/model"); settings.onDeviceOnly = true
        let reopened = ProviderSettings(defaults: defaults, keys: keys, catalog: FakeModelCatalog())
        XCTAssertEqual(reopened.provider, .anthropic, "the old picker's choice is never saved"); XCTAssertTrue(reopened.onDeviceOnly)
        XCTAssertEqual(defaults.string(forKey: "processing.model.openrouter"), "fixture/model")
        settings.provider = .xai; settings.removeKey(); XCTAssertFalse(settings.keySaved)
        settings.keyDraft = fixture; settings.clearDraft(); XCTAssertTrue(settings.keyDraft.isEmpty)
        XCTAssertEqual(keys.readCount, 1) // Only the explicit catalog request reads a key.
        XCTAssertEqual(ProviderModel.storedSnapshot(model: "fixture/model", defaults: defaults)?.price.prompt, "0.000002")
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { String(describing: $0).contains(fixture) })
        XCTAssertFalse(UserDefaults.standard.dictionaryRepresentation().values.contains { String(describing: $0).contains(fixture) })
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { $0.lastPathComponent == "recap.sqlite" })
        for file in files where file.lastPathComponent.hasPrefix("recap.sqlite") {
            XCTAssertFalse(try Data(contentsOf: file).range(of: Data(fixture.utf8)) != nil)
        }
    }
    @MainActor func testKeyTrimmingAndTypedWhitespaceControlRejection() throws {
        let suite = "recap.settings.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(), settings = ProviderSettings(defaults: defaults, keys: keys, catalog: FakeModelCatalog())
        // R175: Claude is the only provider. The generic key path is still exercised through OpenRouter's key.
        XCTAssertEqual(settings.provider, .anthropic)
        settings.provider = .openrouter
        let fixture = TestProviderSecrets.value
        settings.keyDraft = " \t\n" + fixture + "\r\n "; settings.saveKey()
        XCTAssertTrue(try keys.read(for: .openrouter) == fixture); XCTAssertTrue(settings.keyDraft.isEmpty)
        for bad in ["in side", "in\tside", "in\nside", "in\rside", "in\u{00a0}side", "in\u{0000}side", "in\u{007f}side"] {
            XCTAssertThrowsError(try ProviderKeyValidation.normalized(bad)) { XCTAssertEqual($0 as? KeyStoreError, .invalidKey) }
            // Real KeyStore must validate before it calls Security, even on the unsigned simulator.
            XCTAssertThrowsError(try KeyStore(service: "recap.tests.invalid").save(bad, for: .xai)) { XCTAssertEqual($0 as? KeyStoreError, .invalidKey) }
            settings.keyDraft = bad; settings.saveKey()
            XCTAssertTrue(try keys.read(for: .openrouter) == fixture)
            XCTAssertEqual(settings.status, "API keys cannot contain spaces or control characters.")
            XCTAssertTrue(settings.keyDraft.isEmpty)
        }
        XCTAssertThrowsError(try ProviderKeyValidation.normalized(" \t\n")) { XCTAssertEqual($0 as? KeyStoreError, .emptyKey) }
    }


    @MainActor func testEveryFailedSavePublishesEvenWhenStatusRepeats() throws {
        let suite = "recap.settings.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: FakeProviderKeys())
        settings.saveKey() // Leave a stale failure before the view subscribes.
        var announcements: [String] = []
        let listener = settings.newFailureAnnouncements.sink { announcements.append($0) }
        defer { listener.cancel() }
        XCTAssertTrue(announcements.isEmpty)
        for value in ["bad one", "bad two", "", ""] { settings.keyDraft = value; settings.saveKey() }
        XCTAssertEqual(announcements, ["API keys cannot contain spaces or control characters.", "API keys cannot contain spaces or control characters.", "Enter an API key.", "Enter an API key."])
        listener.cancel()
        announcements.removeAll()
        let reopened = settings.newFailureAnnouncements.sink { announcements.append($0) }
        defer { reopened.cancel() }
        settings.keyDraft = "typing"
        XCTAssertTrue(announcements.isEmpty)
        settings.keyDraft = ""; settings.saveKey()
        XCTAssertEqual(announcements, ["Enter an API key."])
    }

    @MainActor func testSecureAPIKeyFieldRetainsExplicitOneTimeCodeFallback() async throws {
        let suite = "recap.settings.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let claude = ClaudeSettings(defaults: defaults, keys: FakeProviderKeys(), database: { throw CancellationError() })
        let host = UIHostingController(rootView: VStack {
            ClaudeKeySheet(model: claude, mode: .add)
            NavigationStack { OpenRouterSettingsScreen(claude: claude, balance: OpenRouterBalance(defaults: UserDefaults(suiteName: suite)!, settings: defaults, keys: FakeProviderKeys(), fetch: { _ in Data() }, notify: { _ in })) }
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        // Pin iPhone width: on an unfolded Duo simulator the window inherits regular width and the
        // split shows only its detail column, so the key field (sidebar) is never drawn.
        window.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = host; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func secureFields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { $0.isSecureTextEntry ? [$0] : [] } ?? view.subviews.flatMap(secureFields)
        }
        var fields: [UITextField] = []
        for _ in 0..<500 {
            host.view.layoutIfNeeded()
            fields = secureFields(host.view)
            if !fields.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<200 where fields.count < 2 { host.view.layoutIfNeeded(); fields = secureFields(host.view); try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(fields.count, 2, "the Claude key sheet and the OpenRouter key field")
        for field in fields {
            XCTAssertEqual(field.textContentType, .oneTimeCode)
            XCTAssertTrue(field.isSecureTextEntry)
        }
        // Trait only: .oneTimeCode permits OTP suggestions. Actual password prompts and
        // OTP suggestions remain a physical-device check; this is the explicit fallback.
    }

    /// The shell keeps its destination list visible in a narrow regular-width sheet.
    @MainActor func testRegularWidthNarrowSheetKeepsSettingsFormVisible() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = ProviderSettings(defaults: defaults, keys: FakeProviderKeys(), catalog: FakeModelCatalog())
        try await LiveAccessibility.host(ProviderSettingsView(settings: settings), size: CGSize(width: 390, height: 620), sizeClass: .regular) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Pendant") }, "Settings sidebar must remain visible: \(labels)")
            XCTAssertTrue(labels.contains { $0 == "Settings" }, "Settings title remains visible")
        }
    }

}

final class FakeProviderKeys: ProviderKeyStoring {
    private var values: [ProcessingProvider: String] = [:]
    var readCount = 0
    var saveError: KeyStoreError?
    func save(_ key: String, for provider: ProcessingProvider) throws {
        if let saveError { throw saveError }
        values[provider] = key
    }
    func read(for provider: ProcessingProvider) throws -> String? { readCount += 1; return values[provider] }
    func contains(_ provider: ProcessingProvider) throws -> Bool { values[provider] != nil }
    func delete(for provider: ProcessingProvider) throws { values[provider] = nil }
}

private struct UnentitledKeys: ProviderKeyStoring {
    func save(_ key: String, for provider: ProcessingProvider) throws { throw KeyStoreError.missingEntitlement }
    func read(for provider: ProcessingProvider) throws -> String? { throw KeyStoreError.missingEntitlement }
    func contains(_ provider: ProcessingProvider) throws -> Bool { throw KeyStoreError.missingEntitlement }
    func delete(for provider: ProcessingProvider) throws { throw KeyStoreError.missingEntitlement }
}

/// Fake sentinel only, split so compiler diagnostics cannot print its whole value.
enum TestProviderSecrets {
    static let value = ["recap", "private", "test", "provider", "fixture"].joined(separator: "-")
}

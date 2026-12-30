import XCTest
import Security
import GRDB
@testable import Recap

/// Provider keys follow the owner to a new phone through iCloud Keychain. Older device-only items migrate on launch,
/// and a pause for a missing key lifts once the key is available. `FakeArchiveSecItems` keeps all values in memory.
final class ProviderKeySyncTests: XCTestCase {
    private let service = "recap.tests.provider-key"
    private func store(_ items: FakeArchiveSecItems) -> KeyStore { KeyStore(service: service, secItems: items) }
    private func item(_ items: FakeArchiveSecItems, service: String? = nil, account: String, synced: Bool) -> [String: Any]? {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service ?? self.service,
                                    kSecAttrAccount as String: account, kSecAttrSynchronizable as String: synced,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard items.copyMatching(query, result: &result) == errSecSuccess else { return nil }
        query[kSecReturnAttributes as String] = nil; query[kSecReturnData as String] = true
        var data: CFTypeRef?
        _ = items.copyMatching(query, result: &data)
        var attributes = result as? [String: Any] ?? [:]
        attributes[kSecValueData as String] = data
        return attributes
    }
    /// A legacy key is device-only: `AfterFirstUnlockThisDeviceOnly`.
    private func legacy(_ items: FakeArchiveSecItems, service: String? = nil, account: String, value: String) {
        XCTAssertEqual(items.add([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service ?? self.service,
                                  kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false,
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                  kSecValueData as String: Data(value.utf8)]), errSecSuccess)
    }

    func testSaveWritesASyncedAfterFirstUnlockItemAndDropsTheDeviceOnlyOne() throws {
        let items = FakeArchiveSecItems(), keys = store(items), fixture = TestProviderSecrets.value
        legacy(items, account: "openrouter", value: "older-fixture")
        try keys.save(fixture, for: .openrouter)
        let synced = try XCTUnwrap(item(items, account: "openrouter", synced: true))
        XCTAssertEqual(synced[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
        XCTAssertEqual(synced[kSecValueData as String] as? Data, Data(fixture.utf8))
        XCTAssertNil(item(items, account: "openrouter", synced: false))
        XCTAssertTrue(try keys.read(for: .openrouter) == fixture)
        XCTAssertTrue(try keys.contains(.openrouter))
    }

    func testANewPhoneReadsTheSyncedKeyAndDeleteRemovesBothCopies() throws {
        let items = FakeArchiveSecItems(), keys = store(items), fixture = TestProviderSecrets.value
        try keys.saveClaude(fixture, account: "1")  // arrives on the new phone through iCloud Keychain
        XCTAssertTrue(try keys.readClaude(account: "1") == fixture)
        XCTAssertTrue(try keys.containsClaude(account: "1"))
        legacy(items, service: service + ".claude.1", account: "anthropic", value: "device-fixture")
        XCTAssertTrue(try keys.readClaude(account: "1") == "device-fixture", "this iPhone's own newer save is read first")
        try keys.deleteClaude(account: "1")
        XCTAssertFalse(try keys.containsClaude(account: "1"))
        XCTAssertNil(try keys.readClaude(account: "1"))
    }

    func testLaunchMigrationMovesEveryDeviceOnlyKeyOnlyAfterReadBack() throws {
        let items = FakeArchiveSecItems(), keys = store(items)
        legacy(items, account: "openrouter", value: "router-fixture")
        legacy(items, service: service + ".claude.2", account: "anthropic", value: "claude-fixture")
        legacy(items, service: service + ".openai.a", account: "openai", value: "openai-fixture")
        legacy(items, service: "recap.tests.other", account: "openrouter", value: "not-ours")
        legacy(items, service: service, account: "not-a-provider", value: "not-ours")
        XCTAssertEqual(keys.migrateToICloudKeychain(), 3)
        for (itemService, account, value) in [(service, "openrouter", "router-fixture"), (service + ".claude.2", "anthropic", "claude-fixture"),
                                              (service + ".openai.a", "openai", "openai-fixture")] {
            XCTAssertNil(item(items, service: itemService, account: account, synced: false), itemService)
            let synced = try XCTUnwrap(item(items, service: itemService, account: account, synced: true), itemService)
            XCTAssertEqual(synced[kSecValueData as String] as? Data, Data(value.utf8))
            XCTAssertEqual(synced[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
        }
        XCTAssertNotNil(item(items, service: "recap.tests.other", account: "openrouter", synced: false), "another service is left alone")
        XCTAssertNotNil(item(items, account: "not-a-provider", synced: false))
        XCTAssertTrue(try keys.readClaude(account: "2") == "claude-fixture")
        XCTAssertEqual(keys.migrateToICloudKeychain(), 0, "a second launch has nothing left to move")
    }

    /// A synced key saved on another device after its update is never overwritten by this phone's older device-only key.
    func testMigrationNeverOverwritesAnExistingSyncedKey() throws {
        let items = FakeArchiveSecItems(), keys = store(items)
        XCTAssertEqual(items.add([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: "xai", kSecAttrSynchronizable as String: true,
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock, kSecValueData as String: Data("synced".utf8)]), errSecSuccess)
        legacy(items, account: "xai", value: "device")
        XCTAssertEqual(keys.migrateToICloudKeychain(), 0)
        XCTAssertEqual(item(items, account: "xai", synced: true)?[kSecValueData as String] as? Data, Data("synced".utf8))
        XCTAssertNotNil(item(items, account: "xai", synced: false), "both kept; this phone reads its own key as before")
        XCTAssertTrue(try keys.read(for: .xai) == "device")
        // The same bytes in both: the device-only copy goes.
        legacy(items, account: "openrouter", value: "same")
        XCTAssertEqual(items.add([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: "openrouter", kSecAttrSynchronizable as String: true,
                                  kSecValueData as String: Data("same".utf8)]), errSecSuccess)
        XCTAssertEqual(keys.migrateToICloudKeychain(), 1)
        XCTAssertNil(item(items, account: "openrouter", synced: false))
        // Saving a key resolves the conflict on every device.
        try keys.save("fresh", for: .xai)
        XCTAssertNil(item(items, account: "xai", synced: false))
        XCTAssertTrue(try keys.read(for: .xai) == "fresh")
    }

    func testAccountDeletionReportsAKeychainThatCannotBeListed() {
        let items = FakeArchiveSecItems(), keys = store(items)
        items.statuses["copyMatching"] = [errSecInteractionNotAllowed]
        XCTAssertThrowsError(try keys.deleteEveryKey()) { XCTAssertEqual($0 as? KeyStoreError, .unavailable(errSecInteractionNotAllowed)) }
        items.statuses["copyMatching"] = [errSecInteractionNotAllowed]
        XCTAssertEqual(keys.migrateToICloudKeychain(), 0)
    }

    /// iCloud Keychain off or refusing: the key stays on this iPhone and keeps working; nothing is deleted.
    func testRefusedSyncKeepsTheKeyOnThisPhone() throws {
        let items = FakeArchiveSecItems(), keys = store(items), fixture = TestProviderSecrets.value
        items.syncedAddStatus = errSecNotAvailable
        try keys.save(fixture, for: .openrouter)
        XCTAssertTrue(try keys.read(for: .openrouter) == fixture)
        let local = try XCTUnwrap(item(items, account: "openrouter", synced: false))
        XCTAssertEqual(local[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(keys.migrateToICloudKeychain(), 0)
        XCTAssertTrue(try keys.read(for: .openrouter) == fixture)
        // A failed read-back or delete also keeps the device-only item.
        items.syncedAddStatus = nil
        items.statuses["delete"] = [errSecInteractionNotAllowed]
        XCTAssertEqual(keys.migrateToICloudKeychain(), 0)
        XCTAssertTrue(try keys.read(for: .openrouter) == fixture)
        XCTAssertEqual(keys.migrateToICloudKeychain(), 1)
        XCTAssertTrue(try keys.read(for: .openrouter) == fixture)
    }

    func testAccountDeletionRemovesEveryProviderKeyBothKinds() throws {
        let items = FakeArchiveSecItems(), keys = store(items)
        try keys.save("a-fixture", for: .xai)
        try keys.saveClaude("b-fixture", account: "3")
        legacy(items, service: service + ".google.g", account: "google", value: "c-fixture")
        legacy(items, service: "recap.tests.other", account: "xai", value: "kept")
        try keys.deleteEveryKey()
        XCTAssertFalse(try keys.contains(.xai)); XCTAssertFalse(try keys.containsClaude(account: "3"))
        XCTAssertFalse(try keys.containsGoogle(account: "g"))
        XCTAssertNotNil(item(items, service: "recap.tests.other", account: "xai", synced: false))
    }

    // MARK: - A missing key is not a refused key

    func testMissingKeyPauseIsToldPlainlyAndOnlyLegacyAuthenticationIsConverted() throws {
        let suite = "pks-\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pauses = ProcessingPauseStore(defaults: defaults)
        pauses.pauseProviderForMissingKey(.anthropic)
        XCTAssertEqual(pauses.pause(provider: .anthropic, model: "any"), .authentication)
        XCTAssertTrue(pauses.pausedForMissingKey(.anthropic))
        XCTAssertEqual(HomeStatusWording.processing(defaults: defaults), "Recaps wait for your Claude key. Add it in Settings")
        pauses.pauseProvider(.anthropic, .authentication)
        XCTAssertFalse(pauses.pausedForMissingKey(.anthropic))
        XCTAssertEqual(HomeStatusWording.processing(defaults: defaults), "Recaps paused. Check your key in Settings")
        pauses.markMissingKey(.anthropic)
        XCTAssertTrue(pauses.pausedForMissingKey(.anthropic))
        pauses.pauseProvider(.anthropic, .credits)
        pauses.markMissingKey(.anthropic)
        XCTAssertEqual(pauses.pause(provider: .anthropic, model: "any"), .credits, "only a key pause is converted")
    }

    private func transport(_ fixture: QueueFixture, http: ProcessingHTTP, keys: ProviderKeyStoring, pauses: ProcessingPausing) -> ProcessingTransport {
        let settings = fixture.settings
        return ProcessingTransport(queue: fixture.queue, http: http, keys: keys, pauses: pauses, isOnDeviceOnly: { false },
                                   settings: { settings }, now: { fixture.now })
    }

    /// A new iPhone: no key, so the provider waits; the key then arrives (iCloud Keychain, not a save in Settings)
    /// and the next pass sends with no tap. A pause stored by an older build while no key was here lifts the same way.
    func testMissingKeyPauseLiftsByItselfWhenAKeyArrives() async throws {
        for legacyPause in [false, true] {
            let fixture = try QueueFixture()
            _ = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
            let suite = "pks-\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let pauses = ProcessingPauseStore(defaults: defaults), keys = FakeProviderKeys()
            let http = FakeProcessingHTTP { request, _ in (xai(extraction(title: "Cloud title", items: [XItem(text: "Cloud fact")])), 200, [:]) }
            if legacyPause { pauses.pauseProvider(.xai, .authentication) }
            try await transport(fixture, http: http, keys: keys, pauses: pauses).run()
            XCTAssertTrue(http.uploads.isEmpty)
            XCTAssertTrue(pauses.pausedForMissingKey(.xai), "legacy \(legacyPause)")
            try keys.save(TestProviderSecrets.value, for: .xai)
            try await transport(fixture, http: http, keys: keys, pauses: pauses).run()
            XCTAssertNil(pauses.pause(provider: .xai, model: "grok-4.7"), "legacy \(legacyPause)")
            XCTAssertEqual(http.uploads.count, 1, "legacy \(legacyPause)")
        }
    }

    /// A key the provider refused stays paused while that same key is still saved: no repeated refused sends.
    func testRefusedKeyPauseStaysWhileTheKeyIsUnchanged() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
        let suite = "pks-\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pauses = ProcessingPauseStore(defaults: defaults), keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .xai)
        pauses.pauseProvider(.xai, .authentication)
        let http = FakeProcessingHTTP { _, _ in (Data(), 401, [:]) }
        // A pause from before this rule is tried once with the key that is here; the 401 pauses it again.
        try await transport(fixture, http: http, keys: keys, pauses: pauses).run()
        let afterFirst = http.uploads.count
        XCTAssertEqual(pauses.pause(provider: .xai, model: "grok-4.7"), .authentication)
        XCTAssertFalse(pauses.pausedForMissingKey(.xai))
        try await transport(fixture, http: http, keys: keys, pauses: pauses).run()
        XCTAssertEqual(http.uploads.count, afterFirst, "no second try while the same key stays refused")
        XCTAssertEqual(pauses.pause(provider: .xai, model: "grok-4.7"), .authentication)
    }

    /// Bugbot (PR 1142): a pause left by an older build, with the key already delivered by iCloud Keychain before the
    /// first pass of the new build, lifts and sends with no tap.
    func testLegacyPauseWithKeyAlreadyPresentLifts() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
        let suite = "pks-\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pauses = ProcessingPauseStore(defaults: defaults), keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .xai)
        pauses.pauseProvider(.xai, .authentication)
        let http = FakeProcessingHTTP { _, _ in (xai(extraction(title: "Cloud title", items: [XItem(text: "Cloud fact")])), 200, [:]) }
        try await transport(fixture, http: http, keys: keys, pauses: pauses).run()
        XCTAssertNil(pauses.pause(provider: .xai, model: "grok-4.7"))
        XCTAssertEqual(http.uploads.count, 1)
    }
}

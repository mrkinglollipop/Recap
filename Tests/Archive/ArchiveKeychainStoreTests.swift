import XCTest
import Security
@testable import Recap

final class ArchiveKeychainStoreTests: XCTestCase {
    private func fixture(_ secItems: FakeArchiveSecItems = FakeArchiveSecItems()) -> (String, KeychainStore) {
        let service = "recap.tests.archive.\(UUID().uuidString)"
        return (service, KeychainStore(service: service, secItems: secItems))
    }
    private func query(_ service: String, account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }
    private func items(_ service: String, secItems: any ArchiveSecItemAccess) throws -> [[String: Any]] {
        var saved: [[String: Any]] = []
        for synced in [false, true] {
            var query = query(service)
            query[kSecAttrSynchronizable as String] = synced
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            var result: CFTypeRef?
            let status = secItems.copyMatching(query, result: &result)
            if status == errSecItemNotFound { continue }
            guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
            saved += try XCTUnwrap(result as? [[String: Any]])
        }
        return saved
    }

    func testIdentityAddTwiceFailsAcrossInstancesAndOnlyMasterSyncs() throws {
        let secItems = FakeArchiveSecItems()
        let (service, store) = fixture(secItems)
        // Synthetic fixtures only; boolean assertions never render their values.
        let master = Data(repeating: 0x5a, count: 32)
        let profile = String(repeating: "a", count: 32)
        let api: ArchiveKeyStoring = store
        XCTAssertTrue(try api.readMasterKey() == nil)
        XCTAssertTrue(try api.readProfileID() == nil)
        try api.addMasterKey(master)
        try api.addProfileID(profile.uppercased())
        let reopened = KeychainStore(service: service, secItems: secItems)
        XCTAssertThrowsError(try reopened.addMasterKey(Data(repeating: 0x6b, count: 32))) {
            XCTAssertEqual($0 as? ArchiveKeychainError, .duplicateItem)
        }
        XCTAssertThrowsError(try reopened.addProfileID(String(repeating: "b", count: 32))) {
            XCTAssertEqual($0 as? ArchiveKeychainError, .duplicateItem)
        }
        XCTAssertTrue(try reopened.readMasterKey() == master)
        XCTAssertTrue(try reopened.readProfileID() == profile)
        let saved = try items(service, secItems: secItems)
        XCTAssertEqual(saved.count, 2)
        for attributes in saved {
            let master = attributes[kSecAttrAccount as String] as? String == "master-key"
            XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                           (master ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) as String)
            XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, master)
        }
        // An independent installation namespace sees none of this profile or key.
        let (_, other) = fixture(secItems)
        XCTAssertTrue(try other.readMasterKey() == nil)
        XCTAssertTrue(try other.readProfileID() == nil)
    }

    func testR2ReplacementRemovesOldPairWithoutChangingIdentity() throws {
        let secItems = FakeArchiveSecItems()
        let (service, store) = fixture(secItems)
        let old = R2KeyPair(accessKeyID: "fixture-old-id", secretAccessKey: "fixture-old-secret")
        let new = R2KeyPair(accessKeyID: "fixture-new-id", secretAccessKey: "fixture-new-secret")
        let master = Data(repeating: 0x5a, count: 32), profile = String(repeating: "a", count: 32)
        try store.addMasterKey(master); try store.addProfileID(profile)
        XCTAssertTrue(try store.readR2KeyPair() == nil)
        try store.replaceR2KeyPair(old)
        XCTAssertTrue(try store.readR2KeyPair() == old)
        try store.replaceR2KeyPair(new)
        let reopened = KeychainStore(service: service, secItems: secItems)
        XCTAssertTrue(try reopened.readR2KeyPair() == new)
        XCTAssertTrue(try reopened.readMasterKey() == master)
        XCTAssertTrue(try reopened.readProfileID() == profile)
        let saved = try items(service, secItems: secItems)
        XCTAssertEqual(saved.count, 3) // exactly two identity items and one pair
        let pairs = saved.filter { ($0[kSecAttrAccount as String] as? String) == "r2-key-pair" }
        XCTAssertEqual(pairs.count, 1)
        let attributes = try XCTUnwrap(pairs.first)
        var dataQuery = query(service, account: "r2-key-pair")
        dataQuery[kSecReturnData as String] = true
        dataQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = secItems.copyMatching(dataQuery, result: &result)
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        let data = try XCTUnwrap(result as? Data)
        XCTAssertTrue((try? JSONDecoder().decode(R2KeyPair.self, from: data)) == new)
        XCTAssertFalse(data.range(of: Data(old.accessKeyID.utf8)) != nil)
        XCTAssertFalse(data.range(of: Data(old.secretAccessKey.utf8)) != nil)
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertThrowsError(try store.replaceR2KeyPair(R2KeyPair(accessKeyID: "fixture", secretAccessKey: "bad value")))
        XCTAssertTrue(try reopened.readR2KeyPair() == new)
    }

    func testInvalidIdentityInputIsRejectedBeforeSecurityAndStatusesAreTyped() throws {
        let secItems = FakeArchiveSecItems()
        let (_, store) = fixture(secItems)
        for count in [0, 31, 33] {
            XCTAssertThrowsError(try store.addMasterKey(Data(repeating: 0, count: count))) {
                XCTAssertEqual($0 as? ArchiveKeychainError, .invalidMasterKey)
            }
        }
        for id in ["", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
                   String(repeating: "g", count: 32), String(repeating: "é", count: 32)] {
            XCTAssertThrowsError(try store.addProfileID(id)) {
                XCTAssertEqual($0 as? ArchiveKeychainError, .invalidProfileID)
            }
        }
        for pair in [R2KeyPair(accessKeyID: "", secretAccessKey: "fixture"),
                     R2KeyPair(accessKeyID: "bad\nvalue", secretAccessKey: "fixture"),
                     R2KeyPair(accessKeyID: "fixture", secretAccessKey: "bad\u{0000}value")] {
            XCTAssertThrowsError(try store.replaceR2KeyPair(pair))
        }
        XCTAssertTrue(secItems.calls.isEmpty)
        XCTAssertEqual(ArchiveKeychainError.status(errSecDuplicateItem), .duplicateItem)
        XCTAssertEqual(ArchiveKeychainError.status(errSecMissingEntitlement), .missingEntitlement)
        XCTAssertEqual(ArchiveKeychainError.status(errSecAuthFailed), .unavailable(errSecAuthFailed))
    }

    func testMalformedStoredIdentityAndPairFailClosed() throws {
        let secItems = FakeArchiveSecItems()
        let (service, store) = fixture(secItems)
        let fixtures: [(String, Data)] = [("master-key", Data(repeating: 0, count: 31)),
            ("profile-id", Data([0xff])), ("r2-key-pair", Data("{}".utf8))]
        for (account, data) in fixtures {
            var attributes = query(service, account: account)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = secItems.add(attributes)
            guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        }
        XCTAssertThrowsError(try store.readMasterKey()) { XCTAssertEqual($0 as? ArchiveKeychainError, .invalidData) }
        XCTAssertThrowsError(try store.readProfileID()) { XCTAssertEqual($0 as? ArchiveKeychainError, .invalidData) }
        XCTAssertThrowsError(try store.readR2KeyPair()) { XCTAssertEqual($0 as? ArchiveKeychainError, .invalidData) }
    }

    func testR2DiagnosticsNeverDescribeCredentials() {
        let pair = R2KeyPair(accessKeyID: "fixture-id", secretAccessKey: "fixture-secret")
        XCTAssertEqual(String(describing: pair), "R2 credentials (redacted)")
        XCTAssertEqual(String(reflecting: pair), "R2 credentials (redacted)")
        XCTAssertTrue(Mirror(reflecting: pair).children.isEmpty)
    }

    func testSecurityErrorsCarryOnlyStatusAndNeverValues() throws {
        let secItems = FakeArchiveSecItems()
        let (_, store) = fixture(secItems)
        let master = Data(repeating: 0x5a, count: 32)
        let profile = String(repeating: "a", count: 32)
        let pair = R2KeyPair(accessKeyID: "fixture-error-id", secretAccessKey: "fixture-error-secret")
        let operations: [(String, () throws -> Void)] = [
            ("add", { try store.addMasterKey(master) }),
            ("add", { try store.addProfileID(profile) }),
            ("copyMatching", { _ = try store.readMasterKey() }),
            ("copyMatching", { _ = try store.readProfileID() }),
            ("copyMatching", { _ = try store.readR2KeyPair() }),
            ("update", { try store.replaceR2KeyPair(pair) })
        ]
        for status in [errSecDuplicateItem, errSecMissingEntitlement, errSecAuthFailed, errSecInteractionNotAllowed] {
            for (operation, call) in operations {
                secItems.statuses[operation] = [status]
                XCTAssertThrowsError(try call()) { error in
                    XCTAssertEqual(error as? ArchiveKeychainError, .status(status))
                    let diagnostics = [String(describing: error), String(reflecting: error),
                                       (error as NSError).localizedDescription,
                                       String(describing: (error as NSError).userInfo),
                                       String(reflecting: Mirror(reflecting: error).children.map { $0.value })]
                    for value in [profile, pair.accessKeyID, pair.secretAccessKey, master.base64EncodedString()] {
                        XCTAssertFalse(diagnostics.contains { $0.contains(value) })
                    }
                }
            }
        }
        // The first-save add failure is a separate path from an update failure.
        secItems.statuses["add"] = [errSecAuthFailed]
        XCTAssertThrowsError(try store.replaceR2KeyPair(pair)) {
            XCTAssertEqual($0 as? ArchiveKeychainError, .unavailable(errSecAuthFailed))
        }
    }

    func testR2FirstSaveDuplicateRaceRetriesWholePairUpdate() throws {
        let secItems = FakeArchiveSecItems()
        let (service, store) = fixture(secItems)
        let old = R2KeyPair(accessKeyID: "fixture-racing-id", secretAccessKey: "fixture-racing-secret")
        let new = R2KeyPair(accessKeyID: "fixture-winning-id", secretAccessKey: "fixture-winning-secret")
        var competitor = query(service, account: "r2-key-pair")
        competitor[kSecValueData as String] = try JSONEncoder().encode(old)
        competitor[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        secItems.beforeNextAdd = { [unowned secItems] in
            XCTAssertEqual(secItems.add(competitor), errSecSuccess)
        }
        try store.replaceR2KeyPair(new)
        XCTAssertTrue(try store.readR2KeyPair() == new)
        XCTAssertEqual(try items(service, secItems: secItems).count, 1)
        XCTAssertEqual(secItems.calls.filter { $0 == "update" }.count, 2)
        XCTAssertFalse(secItems.calls.contains("delete"))
    }

    func testFakeSecItemStatusAndQueryContract() throws {
        let secItems = FakeArchiveSecItems()
        let service = "recap.tests.fake.\(UUID().uuidString)"
        let itemQuery = query(service, account: "fixture")
        let payload = Data([0x01])
        var attributes = itemQuery
        attributes[kSecValueData as String] = payload
        var readQuery = itemQuery
        readQuery[kSecReturnData as String] = true
        var result: CFTypeRef?
        XCTAssertEqual(secItems.copyMatching(readQuery, result: &result), errSecItemNotFound)
        XCTAssertEqual(secItems.update(itemQuery, attributes: [:]), errSecItemNotFound)
        XCTAssertEqual(secItems.delete(itemQuery), errSecItemNotFound)
        XCTAssertEqual(secItems.add(attributes), errSecSuccess)
        XCTAssertEqual(secItems.add(attributes), errSecDuplicateItem)
        XCTAssertEqual(secItems.copyMatching(readQuery, result: &result), errSecSuccess)
        XCTAssertTrue(result as? Data == payload)
        XCTAssertEqual(secItems.delete(itemQuery), errSecSuccess)
        XCTAssertEqual(secItems.copyMatching(readQuery, result: &result), errSecItemNotFound)
        XCTAssertNil(result)
    }

    func testRealKeychainRoundTripAndAttributes() throws {
        let service = "recap.tests.archive.real.\(UUID().uuidString)"
        let secItems = SystemArchiveSecItems()
        let store = KeychainStore(service: service) // Exercise the production default wiring.
        defer {
            _ = secItems.delete(query(service))
            var synced = query(service); synced[kSecAttrSynchronizable as String] = true
            _ = secItems.delete(synced)
        }
        do {
            let master = Data(repeating: 0x5a, count: 32)
            let profile = String(repeating: "a", count: 32)
            let old = R2KeyPair(accessKeyID: "fixture-real-old-id", secretAccessKey: "fixture-real-old-secret")
            let new = R2KeyPair(accessKeyID: "fixture-real-new-id", secretAccessKey: "fixture-real-new-secret")
            try store.addMasterKey(master)
            try store.addProfileID(profile)
            try store.replaceR2KeyPair(old)
            try store.replaceR2KeyPair(new)
            XCTAssertTrue(try store.readMasterKey() == master)
            XCTAssertTrue(try store.readProfileID() == profile)
            XCTAssertTrue(try store.readR2KeyPair() == new)
            XCTAssertThrowsError(try store.addMasterKey(master)) {
                XCTAssertEqual($0 as? ArchiveKeychainError, .duplicateItem)
            }
            XCTAssertThrowsError(try store.addProfileID(profile)) {
                XCTAssertEqual($0 as? ArchiveKeychainError, .duplicateItem)
            }
            let saved = try items(service, secItems: secItems)
            XCTAssertEqual(saved.count, 3)
            for attributes in saved {
                let master = attributes[kSecAttrAccount as String] as? String == "master-key"
                XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                               (master ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) as String)
                XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, master)
            }
        } catch ArchiveKeychainError.missingEntitlement {
            #if targetEnvironment(simulator)
            throw XCTSkip("Unsigned simulator test host has no Keychain entitlement (-34018). Real Keychain round-trip and attributes require the signed phone build.")
            #else
            throw ArchiveKeychainError.missingEntitlement
            #endif
        }
    }

    func testIdentitySurfaceHasNoReplaceOrDeleteAndHelpersStayPrivate() throws {
        let source = try String(contentsOf: RepoFile.url("Core/Archive/KeychainStore.swift"), encoding: .utf8)
        let expected = ["addMasterKey", "readMasterKey", "addProfileID", "readProfileID",
                        "replaceR2KeyPair", "readR2KeyPair"]
        let protocolStart = try XCTUnwrap(source.range(of: "protocol ArchiveKeyStoring {"))
        let protocolEnd = try XCTUnwrap(source[protocolStart.upperBound...].firstIndex(of: "}"))
        let protocolSurface = String(source[protocolStart.upperBound..<protocolEnd])
        let storeStart = try XCTUnwrap(source.range(of: "struct KeychainStore: ArchiveKeyStoring {"))
        let storeSource = String(source[storeStart.upperBound...])
        func methods(_ text: String) -> [String] {
            text.components(separatedBy: .newlines).compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("private "), !trimmed.hasPrefix("fileprivate "),
                      let declaration = trimmed.range(of: "func ") else { return nil }
                return String(trimmed[declaration.upperBound...].prefix { $0 != "(" })
            }
        }
        XCTAssertEqual(methods(protocolSurface), expected)
        XCTAssertEqual(methods(storeSource), ["addMasterKey", "readMasterKey", "migrateMasterKeyToiCloud"] + Array(expected.dropFirst(2)))
        XCTAssertTrue(storeSource.contains("private let secItems:"))
        XCTAssertTrue(storeSource.contains("private func add("))
        XCTAssertTrue(storeSource.contains("private func read("))
        XCTAssertTrue(storeSource.contains("private func query("))
        XCTAssertEqual(storeSource.components(separatedBy: "secItems.delete(").count - 1, 1)
        XCTAssertTrue(storeSource.contains("secItems.delete(query(account: \"master-key\"))"))
        for function in ["SecItemAdd(", "SecItemCopyMatching(", "SecItemUpdate(", "SecItemDelete("] {
            XCTAssertFalse(storeSource.contains(function))
        }
        let addStart = try XCTUnwrap(storeSource.range(of: "private func add("))
        let addEnd = try XCTUnwrap(storeSource.range(of: "private func read(", range: addStart.upperBound..<storeSource.endIndex))
        let addSource = storeSource[addStart.lowerBound..<addEnd.lowerBound]
        XCTAssertTrue(addSource.contains("secItems.add("))
        XCTAssertFalse(addSource.contains("secItems.update("))
    }

    private func legacy(_ items: FakeArchiveSecItems) throws -> (String, KeychainStore, Data) {
        let (service, store) = fixture(items)
        let key = Data(repeating: 0x71, count: 32)
        var attributes = query(service, account: "master-key")
        attributes[kSecValueData as String] = key
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        XCTAssertEqual(items.add(attributes), errSecSuccess)
        return (service, store, key)
    }

    private func hasLegacy(_ service: String, _ items: FakeArchiveSecItems) -> Bool {
        var result: CFTypeRef?
        return items.copyMatching(query(service, account: "master-key"), result: &result) == errSecSuccess
    }

    func testMigrationReadsBackIdenticalSyncedKeyBeforeRemovingOriginal() throws {
        let items = FakeArchiveSecItems()
        let (service, store, key) = try legacy(items)
        items.beforeNextDelete = {
            // The original is still readable at the deletion boundary.
            XCTAssertTrue(try store.readMasterKey() == key)
            var q = self.query(service, account: "master-key")
            q[kSecAttrSynchronizable as String] = true
            q[kSecReturnData as String] = true
            var result: CFTypeRef?
            XCTAssertEqual(items.copyMatching(q, result: &result), errSecSuccess)
            XCTAssertTrue(result as? Data == key)
        }
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .syncRequested)
        XCTAssertFalse(hasLegacy(service, items))
        XCTAssertTrue(try KeychainStore(service: service, secItems: items).readMasterKey() == key)
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .syncRequested)
        XCTAssertEqual(items.calls.filter { $0 == "delete" }.count, 1)
    }

    func testFailedSyncedWriteKeepsOriginalAndRetryMigratesSameKey() throws {
        let items = FakeArchiveSecItems()
        let (service, store, key) = try legacy(items)
        items.syncedAddStatus = errSecNotAvailable
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .deviceOnly)
        XCTAssertTrue(hasLegacy(service, items))
        XCTAssertTrue(try store.readMasterKey() == key)
        XCTAssertFalse(items.calls.contains("delete"))
        items.syncedAddStatus = nil
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .syncRequested)
        XCTAssertTrue(try store.readMasterKey() == key)
    }

    func testFailedSyncedReadBackKeepsOriginal() throws {
        let items = FakeArchiveSecItems()
        let (service, store, key) = try legacy(items)
        items.syncedReadStatus = errSecInteractionNotAllowed
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .deviceOnly)
        XCTAssertTrue(hasLegacy(service, items))
        XCTAssertTrue(try store.readMasterKey() == key)
        XCTAssertFalse(items.calls.contains("delete"))
    }

    func testFailedDeletionKeepsBothCopiesReadableAndRetryIsSafe() throws {
        let items = FakeArchiveSecItems()
        let (service, store, key) = try legacy(items)
        items.statuses["delete"] = [errSecAuthFailed]
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .deviceOnly)
        XCTAssertTrue(hasLegacy(service, items))
        XCTAssertTrue(try store.readMasterKey() == key)
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .syncRequested)
        XCTAssertTrue(try store.readMasterKey() == key)
    }

    func testConflictingSyncedKeyNeverOverwritesOrRemovesEitherItem() throws {
        let items = FakeArchiveSecItems()
        let (service, store, key) = try legacy(items)
        var synced = query(service, account: "master-key")
        synced[kSecAttrSynchronizable as String] = true
        synced[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let other = Data(repeating: 0x72, count: 32)
        synced[kSecValueData as String] = other
        XCTAssertEqual(items.add(synced), errSecSuccess)
        XCTAssertEqual(store.migrateMasterKeyToiCloud(), .conflict)
        XCTAssertTrue(hasLegacy(service, items))
        XCTAssertTrue(try store.readMasterKey() == key)
        XCTAssertFalse(items.calls.contains("delete"))
        XCTAssertFalse(items.calls.contains("update"))
    }

    func testNewMasterKeyFallsBackToLocalWhenSyncUnavailable() throws {
        let items = FakeArchiveSecItems()
        let (service, store) = fixture(items)
        items.syncedAddStatus = errSecNotAvailable
        items.syncedReadStatus = errSecNotAvailable
        let key = Data(repeating: 0x73, count: 32)
        try store.addMasterKey(key)
        XCTAssertTrue(hasLegacy(service, items))
        XCTAssertTrue(try store.readMasterKey() == key)
        XCTAssertThrowsError(try store.addMasterKey(Data(repeating: 0x74, count: 32)))
        XCTAssertTrue(try store.readMasterKey() == key)
    }
}

/// Models the generic-password queries used by KeychainStore, with actual Security statuses.
/// Stores synthetic fixtures only; call history contains operation names, never values.
final class FakeArchiveSecItems: ArchiveSecItemAccess {
    private var items: [[String: Any]] = []
    private(set) var calls: [String] = []
    var statuses: [String: [OSStatus]] = [:]
    var beforeNextAdd: (() -> Void)?
    var beforeNextDelete: (() throws -> Void)?
    var syncedAddStatus: OSStatus?
    var syncedReadStatus: OSStatus?

    private func forcedStatus(_ operation: String) -> OSStatus? {
        calls.append(operation)
        guard var pending = statuses[operation], !pending.isEmpty else { return nil }
        let status = pending.removeFirst()
        statuses[operation] = pending
        return status
    }
    private func matches(_ item: [String: Any], _ query: [String: Any]) -> Bool {
        for key in [kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrSynchronizable] {
            if let expected = query[key as String] {
                // kSecAttrSynchronizableAny matches both kinds (Apple, kSecAttrSynchronizable).
                if (key as String) == (kSecAttrSynchronizable as String), (expected as? String) == (kSecAttrSynchronizableAny as String) { continue }
                guard let actual = item[key as String] as? NSObject,
                      actual.isEqual(expected) else { return false }
            }
        }
        return true
    }
    func add(_ attributes: [String: Any]) -> OSStatus {
        if let status = forcedStatus("add") { return status }
        if attributes[kSecAttrSynchronizable as String] as? Bool == true, let syncedAddStatus { return syncedAddStatus }
        let beforeAdd = beforeNextAdd
        beforeNextAdd = nil
        beforeAdd?()
        let identityKeys = [kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrSynchronizable].map { $0 as String }
        let identity = attributes.filter { identityKeys.contains($0.key) }
        if items.contains(where: { matches($0, identity) }) { return errSecDuplicateItem }
        items.append(attributes)
        return errSecSuccess
    }
    func copyMatching(_ query: [String: Any], result: inout CFTypeRef?) -> OSStatus {
        result = nil
        if let status = forcedStatus("copyMatching") { return status }
        if query[kSecAttrSynchronizable as String] as? Bool == true, let syncedReadStatus { return syncedReadStatus }
        let found = items.filter { matches($0, query) }
        guard let first = found.first else { return errSecItemNotFound }
        if query[kSecReturnData as String] as? Bool == true {
            result = first[kSecValueData as String] as CFTypeRef?
        } else if query[kSecReturnAttributes as String] as? Bool == true {
            let attributes = found.map { $0.filter { $0.key != kSecValueData as String } }
            if query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
                result = attributes as CFArray
            } else {
                result = attributes[0] as CFDictionary
            }
        }
        return errSecSuccess
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        if let status = forcedStatus("update") { return status }
        let indices = items.indices.filter { matches(items[$0], query) }
        guard !indices.isEmpty else { return errSecItemNotFound }
        for index in indices { items[index].merge(attributes) { _, new in new } }
        return errSecSuccess
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        if let status = forcedStatus("delete") { return status }
        let beforeDelete = beforeNextDelete; beforeNextDelete = nil
        do { try beforeDelete?() } catch { return errSecInternalError }
        let count = items.count
        items.removeAll { matches($0, query) }
        return items.count == count ? errSecItemNotFound : errSecSuccess
    }
}

import XCTest
import Security
@testable import Recap

final class AccountKeyStoreTests: XCTestCase {
    let account = "fixture-account"
    let id = String(repeating: "b", count: 32)
    var key: StoredAccountKey { StoredAccountKey(accountID: account, keyID: id, ordinal: 1, bytes: Data(repeating: 42, count: 32)) }
    func testExplicitSyncAndDeviceAttributesAddOnlyAndNoLegacyMaster() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        try KeychainStore(secItems: items).addMasterKey(Data(repeating: 1, count: 32))
        XCTAssertTrue(try store.keys(accountID: account).isEmpty)
        try store.addCandidate(key); try store.addDevice(key); try store.addSynced(key)
        for (synced, name, accessible) in [(true, "recap.account-key.\(account).\(id)", kSecAttrAccessibleAfterFirstUnlock),
            (false, "recap.account-key.\(account).\(id).device", kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly),
            (false, "recap.account-key-candidate.\(id)", kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)] {
            var result: CFTypeRef?
            XCTAssertEqual(items.copyMatching([kSecClass as String:kSecClassGenericPassword,
                kSecAttrService as String:"recap.archive-key", kSecAttrAccount as String:name,
                kSecAttrSynchronizable as String:synced, kSecReturnAttributes as String:true], result:&result), errSecSuccess)
            let attrs = try XCTUnwrap(result as? [String:Any])
            XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String, accessible as String)
            XCTAssertEqual(attrs[kSecAttrSynchronizable as String] as? Bool, synced)
        }
        try store.addDevice(key); try store.addSynced(key) // idempotence is equality, never replacement
        XCTAssertThrowsError(try store.addDevice(StoredAccountKey(accountID: account, keyID: id, ordinal: 1, bytes: Data(repeating: 9, count: 32))))
        XCTAssertTrue(try store.readKey(accountID: account, keyID: id)?.bytes == key.bytes)
        XCTAssertTrue(try store.keys(accountID: "another-account").isEmpty)
        XCTAssertFalse(items.calls.contains("update"))
    }
    func testCandidateRemovalNeverTouchesSyncedOrDevice() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        try store.addCandidate(key); try store.addDevice(key); try store.addSynced(key)
        XCTAssertThrowsError(try store.deleteCandidate(accountID: "another-account", keyID: id))
        try store.deleteCandidate(accountID: account, keyID: id)
        XCTAssertNotNil(try store.readKey(accountID: account, keyID: id))
    }
    func testKEY1RecoveryStatusDistinguishesLocalSyncedMissingAndConflict() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        XCTAssertEqual(store.recoveryStatus(accountID: account, keyID: id), .missing)
        try store.addDevice(key)
        XCTAssertEqual(store.recoveryStatus(accountID: account, keyID: id), .deviceOnly)
        XCTAssertFalse(items.calls.contains("delete"))
        try store.addSynced(key)
        XCTAssertEqual(store.recoveryStatus(accountID: account, keyID: id), .syncRequested)
        XCTAssertEqual(store.recoveryStatus(accountID: "another-account", keyID: id), .missing)
        items.syncedReadStatus = errSecNotAvailable
        XCTAssertEqual(store.recoveryStatus(accountID: account, keyID: id), .deviceOnly)
        items.syncedReadStatus = nil

        let conflicting = FakeArchiveSecItems(), otherStore = AccountKeyStore(items: conflicting)
        try otherStore.addDevice(key)
        try otherStore.addSynced(StoredAccountKey(accountID: account, keyID: id, ordinal: 1, bytes: Data(repeating: 91, count: 32)))
        XCTAssertEqual(otherStore.recoveryStatus(accountID: account, keyID: id), .conflict)
        XCTAssertTrue(try otherStore.readKey(accountID: account, keyID: id)?.bytes == key.bytes)
        XCTAssertFalse(conflicting.calls.contains("delete"))
    }
    func testCandidateAccountBindingAndActualRemoval() throws {
        let store = AccountKeyStore(items: FakeArchiveSecItems())
        try store.addCandidate(key); try store.addDevice(key); try store.addSynced(key)
        XCTAssertThrowsError(try store.deleteCandidate(accountID: "another-account", keyID: id))
        try store.deleteCandidate(accountID: account, keyID: id)
        XCTAssertTrue(try store.candidates(accountID: account).isEmpty)
        XCTAssertNotNil(try store.readKey(accountID: account, keyID: id))
    }
    func testR2PairIsAtomicSyncedAndProfileRemainsDeviceOnly() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        try store.addProfileID(String(repeating: "a", count: 32))
        let first = R2KeyPair(accessKeyID: "fixture-first", secretAccessKey: "fixture-secret1")
        let second = R2KeyPair(accessKeyID: "fixture-second", secretAccessKey: "fixture-secret2")
        try store.replaceR2KeyPair(first); try store.replaceR2KeyPair(second)
        XCTAssertTrue(try store.readR2KeyPair() == second)
        XCTAssertEqual(try store.readProfileID(), String(repeating: "a", count: 32))
        XCTAssertFalse(items.calls.contains("delete"))
        XCTAssertNil(try KeychainStore(secItems: items).readR2KeyPair(), "Legacy nonsync query cannot see synced credentials")
    }
    func testDeviceEraseKeepsSyncedAndFullEraseIsAccountScoped() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        let other = StoredAccountKey(accountID: "another-account", keyID: id, ordinal: 1, bytes: Data(repeating: 9, count: 32))
        try store.addDevice(key); try store.addSynced(key); try store.addCandidate(key)
        try store.addDevice(other); try store.addSynced(other)
        try AccountKeyEraser(deviceOnly: true, items: items).eraseAll(accountID: account)
        XCTAssertEqual(try store.keys(accountID: account).count, 1, "Synced key remains after local erase")
        XCTAssertEqual(try store.keys(accountID: other.accountID).count, 1)
        try AccountKeyEraser(items: items).eraseAll(accountID: account)
        XCTAssertTrue(try store.keys(accountID: account).isEmpty)
        XCTAssertEqual(try store.keys(accountID: other.accountID).count, 1)
    }
    func testFullEraseFailsRatherThanLeavingKeysWhenSyncEnumerationIsUnavailable() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        try store.addDevice(key); try store.addSynced(key)
        items.syncedReadStatus = errSecNotAvailable
        XCTAssertThrowsError(try AccountKeyEraser(items: items).eraseAll(accountID: account))
        items.syncedReadStatus = nil
        XCTAssertEqual(try store.keys(accountID: account).count, 1)
    }
    func testAccountKeySurfaceAndEraserConstructionAreRestricted() throws {
        let root = RepoFile.url("")
        let source = try String(contentsOf: RepoFile.url("Core/Accounts/AccountKeyStore.swift"), encoding:.utf8)
        let start = try XCTUnwrap(source.range(of:"protocol AccountKeyStoring {"))
        let end = try XCTUnwrap(source[start.upperBound...].firstIndex(of:"}"))
        let surface = String(source[start.upperBound..<end])
        let methods = surface.components(separatedBy:.newlines).compactMap { line -> String? in
            guard let begin = line.range(of:"func ") else { return nil }
            return String(line[begin.upperBound...].prefix { $0 != "(" })
        }
        XCTAssertEqual(methods, ["addSynced","addDevice","addCandidate","readKey","keys","candidates","deleteCandidate","addProfileID","readProfileID","replaceR2KeyPair","readR2KeyPair"])
        let storeStart = try XCTUnwrap(source.range(of:"struct AccountKeyStore:"))
        let eraserStart = try XCTUnwrap(source.range(of:"struct AccountKeyEraser {"))
        let storeBody = source[storeStart.lowerBound..<eraserStart.lowerBound]
        XCTAssertEqual(storeBody.components(separatedBy:"items.delete(").count - 1, 1)
        XCTAssertTrue(storeBody.contains("items.delete(query(name: AccountKeyItem.name(accountID, keyID, .candidate), synced: false))"))
        for folder in ["Core","App"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at:root.appendingPathComponent(folder),includingPropertiesForKeys:nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf:file,encoding:.utf8)
                XCTAssertFalse(text.contains("AccountKeyEraser(") && file.standardizedFileURL != root.appendingPathComponent("Core/Accounts/AccountDeletion.swift").standardizedFileURL, "Only deletion/local erase may construct the destructive capability: \(file.lastPathComponent)")
            }
        }
    }
    /// The archive upload queue must not read Keychain for every row. Its cache must notice key changes,
    /// expire after one minute and not keep serving a key after a locked-device failure.
    func testIdentityReadCacheKeepsRepeatReadsOffKeychainUntilAWriteExpiryOrFailure() throws {
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        try store.addDevice(key); try store.addSynced(key)
        var clock = Date(timeIntervalSince1970: 1_794_430_000)
        let cache = AccountKeyReadCache(now: { clock })
        let reads = { items.calls.filter { $0 == "copyMatching" }.count }
        let first = try XCTUnwrap(cache.read(accountID: account, keyID: id, store: store))
        XCTAssertEqual(first.key.bytes, key.bytes)
        XCTAssertEqual(first.held.map(\.keyID), [id])
        let warm = reads()
        for _ in 0..<50 { _ = try cache.read(accountID: account, keyID: id, store: store) }
        XCTAssertEqual(reads(), warm, "repeat reads stay in memory")

        try AccountKeyStore(items: items).addCandidate(key) // any instance's write drops the copy
        let afterWrite = reads()
        _ = try cache.read(accountID: account, keyID: id, store: store)
        XCTAssertGreaterThan(reads(), afterWrite)

        let beforeExpiry = reads()
        clock = clock.addingTimeInterval(AccountKeyReadCache.lifetime - 1)
        _ = try cache.read(accountID: account, keyID: id, store: store)
        XCTAssertEqual(reads(), beforeExpiry)
        clock = clock.addingTimeInterval(1)
        _ = try cache.read(accountID: account, keyID: id, store: store)
        XCTAssertGreaterThan(reads(), beforeExpiry, "a minute on, Keychain is read again")

        clock = clock.addingTimeInterval(AccountKeyReadCache.lifetime)
        items.statuses["copyMatching"] = [errSecInteractionNotAllowed]
        XCTAssertThrowsError(try cache.read(accountID: account, keyID: id, store: store)) {
            XCTAssertEqual($0 as? ArchiveKeychainError, .unavailable(errSecInteractionNotAllowed))
        }
        let afterLock = reads()
        XCTAssertNotNil(try cache.read(accountID: account, keyID: id, store: store), "the first read after unlock succeeds")
        XCTAssertGreaterThan(reads(), afterLock)

        let beforeInvalidate = reads()
        cache.invalidate()
        _ = try cache.read(accountID: account, keyID: id, store: store)
        XCTAssertGreaterThan(reads(), beforeInvalidate)
        XCTAssertNil(try cache.read(accountID: "another-account", keyID: id, store: store), "keyed by account")
    }
    func testRedactedDiagnostics() {
        XCTAssertEqual(String(reflecting:key), "Account key (redacted)"); XCTAssertTrue(Mirror(reflecting:key).children.isEmpty)
    }
}

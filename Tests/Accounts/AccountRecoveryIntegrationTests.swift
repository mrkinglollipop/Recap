import XCTest
import GRDB
import Security
@testable import Recap

/// Real K2a storage/adoption and K3 recovery, with only SecItem and the servers kept in memory.
@MainActor final class AccountRecoveryIntegrationTests: XCTestCase {
    func testAdoptMakeTypeBackAndRecoverRoundTrip() async throws {
        let db = try RecapDatabase(path: ":memory:")
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        let session = AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "fixture-user", created: true)
        let profileID = String(repeating: "a", count: 32)
        let keyID = String(repeating: "b", count: 32)
        let bytes = Data(repeating: 42, count: 32)
        let sessions = AccountSessionStore(items: items)
        try sessions.save(session); try store.addProfileID(profileID)
        try await db.queue.write {
            try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id) VALUES(1,?,'Mark','Cyan',1,?)",
                           arguments: [profileID, session.accountID])
        }
        let registry = MemoryAccountKeyServer()
        let adoption = AccountKeyAdoption(store: store, transport: registry, makeKey: { bytes }, makeID: { keyID })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "kk-" + UUID().uuidString))
        let coordinator = AccountCoordinator(database: db, sessions: sessions, profileKeys: KeychainStore(secItems: items),
            transport: FakeAccountTransport(), apple: FakeAccountApple(), keyAdoption: adoption, defaults: defaults)
        await coordinator.adoptKey()
        XCTAssertEqual(adoption.state, .usable)
        XCTAssertEqual(coordinator.step, .recoveryCode)
        XCTAssertEqual(try adoption.masterKey().keyCheck, try ArchiveMasterKey(keyData: bytes, profileID: profileID).keyCheck)

        let server = FakeRecoveryServer()
        server.keyRows = registry.rows.map { .init(keyId: $0.keyId, ordinal: Int($0.ordinal), anchored: $0.anchored) }
        server.objects = registry.meta
        let account = RecoveryAccount(token: session.token, accountID: session.accountID)
        let service = AccountRecoveryService(server: server, keys: store, database: db, now: { 1234 })
        let model = RecoveryCodeModel(purpose: .setUp, service: service, server: server, account: account, apple: nil)
        await model.start()
        XCTAssertEqual(model.stage, .show)
        let code = try XCTUnwrap(model.pending).code
        model.savedIt()
        XCTAssertTrue(server.wraps.isEmpty, "Showing a code must not store it")
        model.typed = code.text
        await model.submit(anchor: nil)
        XCTAssertEqual(model.stage, .works)
        XCTAssertEqual(try service.status(), RecoveryCodeStatus(setUpAt: 1234, lastTestedAt: 1234, revision: 1))
        let tested = try await service.test(code.text, account: account)
        XCTAssertEqual(tested, .works)
        let wrap = try XCTUnwrap(server.wraps[keyID])
        XCTAssertEqual(try AccountRecoveryWrap.open(wrap.wrap, code: code, accountID: account.accountID,
                                                   keyID: keyID, codeID: wrap.codeId), bytes)
        let recoveredStore = AccountKeyStore(items: FakeArchiveSecItems())
        let recovered = AccountRecoveryService(server: server, keys: recoveredStore, database: try RecapDatabase(path: ":memory:"))
        let outcome = try await recovered.enterCode(code.text, account: account)
        guard case .accepted(let accepted) = outcome else { return XCTFail("Recovery did not accept the adopted key") }
        XCTAssertEqual(accepted.keyID, keyID)
        XCTAssertEqual(try recoveredStore.readKey(accountID: account.accountID, keyID: keyID)?.bytes, bytes)
        XCTAssertEqual(try recoveredStore.readProfileID(), profileID)
    }

    func testRecoveryEntryPreservesOrdinalAndWaitsForOwnAccountConfirmation() async throws {
        let world = try RecoveryWorld()
        world.server.keyRows = [.init(keyId: world.key1ID, ordinal: 7, anchored: true)]
        world.server.objects["meta/keycheck-7.rcp"] = ArchiveProfileRecord(masterKey:
            try ArchiveMasterKey(keyData: world.key1, profileID: world.profileID, keyID: 7)).encoded
        let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
        let service = AccountRecoveryService(server: world.server, keys: store, database: try RecapDatabase(path: ":memory:"))
        let outcome = try await service.enterCode(try XCTUnwrap(world.oldCode).text, account: world.account)
        guard case .accepted(let accepted) = outcome else { return XCTFail("Recovery did not accept key 7") }
        XCTAssertEqual(accepted.ordinal, 7)
        XCTAssertEqual(try store.readKey(accountID: world.account.accountID, keyID: world.key1ID)?.ordinal, 7)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.archive-key",
            kSecAttrAccount as String: "recap.account-key.\(world.account.accountID).\(world.key1ID)", kSecAttrSynchronizable as String: true]
        var result: CFTypeRef?
        XCTAssertEqual(items.copyMatching(query, result: &result), errSecItemNotFound)
        try service.confirmOwnAccount(keyID: accepted.keyID, ordinal: accepted.ordinal, account: world.account)
        XCTAssertEqual(items.copyMatching(query, result: &result), errSecSuccess)
    }

    func testRecoveryAddsThrowOnDuplicatesAndPreserveStoredValues() throws {
        let store = AccountKeyStore(items: FakeArchiveSecItems())
        let account = "fixture-account", id = String(repeating: "b", count: 32), bytes = Data(repeating: 42, count: 32)
        let keys: any RecoveryKeyItems = store
        for add in [keys.addDevice, keys.addSynced, keys.addCandidate] {
            try add(account, id, 3, bytes)
            XCTAssertThrowsError(try add(account, id, 3, bytes)) { error in
                guard case ArchiveKeychainError.duplicateItem = error else { return XCTFail("Expected duplicate item") }
            }
        }
        try keys.addProfileID(id)
        XCTAssertThrowsError(try keys.addProfileID(id))
        XCTAssertEqual(try keys.readCandidate(accountID: account, keyID: id), bytes)
        XCTAssertThrowsError(try keys.readCandidate(accountID: "other-account", keyID: id))
        XCTAssertEqual(try store.readKey(accountID: account, keyID: id)?.ordinal, 3)
        XCTAssertEqual(try keys.readKeyBytes(accountID: account, keyID: id), bytes)
    }

    func testStartFreshUsesAccountBoundCandidateAndRecordsTheNewKeyProof() async throws {
        let world = try RecoveryWorld()
        world.server.freshProof = true
        let phone = try world.phone(holdingKey: false, profileRow: true)
        let store = AccountKeyStore(items: FakeArchiveSecItems())
        let service = AccountRecoveryService(server: world.server, keys: store, database: phone.db)
        let (_, pending) = try await service.prepareStartFresh(account: world.account)
        let made = try XCTUnwrap(pending)
        guard case .startFresh(let keyID, _, _) = made.purpose else { return XCTFail("Missing Start fresh candidate") }
        XCTAssertEqual(try store.candidates(accountID: world.account.accountID).map(\.keyID), [keyID])
        XCTAssertEqual(service.typeBack(made.code.text, for: made), .match)
        let outcome = try await service.finishStartFresh(made, account: world.account)
        XCTAssertEqual(outcome, .done(ordinal: 2, keyCheckWritten: true))
        let stored = try XCTUnwrap(store.readKey(accountID: world.account.accountID, keyID: keyID))
        XCTAssertEqual(stored.ordinal, 2)
        let proof = try await phone.db.queue.read { try Data.fetchOne($0, sql: "SELECT account_key_check FROM profile WHERE id=1") }
        XCTAssertEqual(proof, try ArchiveMasterKey(keyData: stored.bytes, profileID: world.profileID, keyID: 2).keyCheck)
        let tested = try await service.test(made.code.text, account: world.account)
        XCTAssertEqual(tested, .works)
    }
}

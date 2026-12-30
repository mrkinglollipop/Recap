import XCTest
import Security
import CryptoKit
import GRDB
@testable import Recap

/// A crash stops the run at a named effect, before or after its durable mutation.
final class KeyCrashPoint {
    enum Crash: Error { case stopped }
    var at: String?
    var after = false
    func effect<T>(_ name: String, _ work: () throws -> T) throws -> T {
        if at == name && !after { at = nil; throw Crash.stopped }
        let value = try work()
        if at == name { at = nil; throw Crash.stopped }
        return value
    }
}
final class RecordingAccountKeys: AccountKeyStoring {
    let items = FakeArchiveSecItems()
    lazy var real = AccountKeyStore(items: items)
    let crash = KeyCrashPoint()
    var operations: [String] = []
    func addSynced(_ key: StoredAccountKey) throws { operations.append("synced"); try crash.effect("synced") { try real.addSynced(key) } }
    func addDevice(_ key: StoredAccountKey) throws { operations.append("device"); try crash.effect("device") { try real.addDevice(key) } }
    func addCandidate(_ key: StoredAccountKey) throws { operations.append("candidate"); try crash.effect("candidate") { try real.addCandidate(key) } }
    func readKey(accountID: String, keyID: String) throws -> StoredAccountKey? { try real.readKey(accountID: accountID, keyID: keyID) }
    func keys(accountID: String) throws -> [StoredAccountKey] { try real.keys(accountID: accountID) }
    func candidates(accountID: String) throws -> [StoredAccountKey] { try real.candidates(accountID: accountID) }
    func deleteCandidate(accountID: String, keyID: String) throws { operations.append("deleteCandidate"); try crash.effect("deleteCandidate") { try real.deleteCandidate(accountID: accountID, keyID: keyID) } }
    func addProfileID(_ id: String) throws { try real.addProfileID(id) }
    func readProfileID() throws -> String? { try real.readProfileID() }
    func replaceR2KeyPair(_ pair: R2KeyPair) throws { try real.replaceR2KeyPair(pair) }
    func readR2KeyPair() throws -> R2KeyPair? { try real.readR2KeyPair() }
}
final class MemoryAccountKeyServer: AccountKeyTransport {
    var rows: [AccountRegistryKey] = []
    var objects: [AccountRegistry.ObjectCount] = []
    var meta: [String: Data] = [:]
    var registrations: [AccountKeyRegistration] = []
    var puts = 0
    var verifies = 0
    var clock: Int64 = 1_000_000
    var error: Error?
    var verificationMatches = true
    var refusePut: String?
    var beforeRegistryReply: (() async -> Void)?
    let crash = KeyCrashPoint()
    var current: String? { rows.filter { !$0.superseded }.max { $0.ordinal < $1.ordinal }?.keyId }
    func registry(token: String) async throws -> AccountRegistry {
        await beforeRegistryReply?()
        if let error { throw error }
        return AccountRegistry(keys: rows, current: current, objects: objects)
    }
    func register(_ body: AccountKeyRegistration, token: String) async throws -> AccountKeyAdopted {
        if let error { throw error }
        registrations.append(body)
        return try crash.effect("register") {
            if let row = rows.first(where: { $0.keyId == body.keyId }) {
                if row.superseded { throw AccountKeyServerError.refused("key-superseded") }
                return AccountKeyAdopted(result: "adopted", keyId: row.keyId, ordinal: row.ordinal)
            }
            if body.held != true, let id = current, let row = rows.first(where: { $0.keyId == id }) {
                guard body.supersedes == id, !row.anchored, clock >= row.registeredAt + 600_000 else { throw AccountKeyServerError.refused("conflict") }
                rows = rows.map { $0.keyId == id ? AccountRegistryKey(keyId: id, ordinal: $0.ordinal, registeredAt: $0.registeredAt, anchored: false, superseded: true) : $0 }
            }
            let ordinal = body.ordinal ?? ((rows.map(\.ordinal).max() ?? 0) + 1)
            rows.append(AccountRegistryKey(keyId: body.keyId, ordinal: ordinal, registeredAt: clock, anchored: false, superseded: false))
            return AccountKeyAdopted(result: "adopted", keyId: body.keyId, ordinal: ordinal)
        }
    }
    func getMeta(_ objectKey: String, token: String) async throws -> Data? {
        if let error { throw error }; return meta[objectKey]
    }
    func putMeta(_ data: Data, objectKey: String, keyID: String, token: String) async throws {
        if let refusePut { throw AccountKeyServerError.refused(refusePut) }
        try crash.effect("put") {
            puts += 1
            if meta[objectKey] == nil { meta[objectKey] = data }
            rows = rows.map { $0.keyId == keyID ? AccountRegistryKey(keyId: keyID, ordinal: $0.ordinal, registeredAt: $0.registeredAt, anchored: true, superseded: false) : $0 }
        }
    }
    func verifyMeta(_ data: Data, objectKey: String, token: String) async throws -> Bool {
        try crash.effect("verify") { verifies += 1; return verificationMatches && meta[objectKey] == data }
    }
}

@MainActor final class AccountKeyAdoptionTests: XCTestCase {
    let account = "fixture-account"
    let profile = String(repeating: "a", count: 32)
    let id = String(repeating: "b", count: 32)
    let bytes = Data(repeating: 42, count: 32)
    var session: AccountSession { AccountSession(token: "fixture-token", accountID: account, appleUser: "fixture-user", created: true) }
    func model(_ store: RecordingAccountKeys, _ server: MemoryAccountKeyServer, id: String? = nil) -> AccountKeyAdoption {
        AccountKeyAdoption(store: store, transport: server, now: { server.clock }, makeKey: { self.bytes }, makeID: { id ?? self.id })
    }
    func run(_ model: AccountKeyAdoption) async { await model.arrive(session: session, profileID: profile) }
    func seed(_ server: MemoryAccountKeyServer, anchored: Bool = true) throws {
        server.rows = [AccountRegistryKey(keyId: id, ordinal: 1, registeredAt: server.clock, anchored: anchored, superseded: false)]
        if anchored { server.meta[ArchiveProfileRecord.objectKey] = ArchiveProfileRecord(masterKey: try ArchiveMasterKey(keyData: bytes, profileID: profile)).encoded }
    }
    func testRK1CrashBeforeCandidateLeavesServerEmpty() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); store.crash.at = "candidate"
        await run(model(store, server))
        XCTAssertTrue(server.rows.isEmpty); XCTAssertTrue(try store.candidates(accountID: account).isEmpty)
    }
    func testKEY1SyncUnavailableStillAdoptsTheDurableDeviceKey() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        store.items.syncedAddStatus = errSecNotAvailable
        let m = model(store, server)
        await run(m)
        XCTAssertEqual(m.state, .usable)
        XCTAssertTrue(try store.readKey(accountID: account, keyID: id)?.bytes == bytes)
        XCTAssertEqual(store.real.recoveryStatus(accountID: account, keyID: id), .deviceOnly)
        store.items.syncedReadStatus = errSecNotAvailable
        XCTAssertEqual(try store.keys(accountID: account).count, 1)
        XCTAssertTrue(try store.real.readKeyBytes(accountID: account, keyID: id) == bytes)
        // Local sealing remains available; sync failure never generates a replacement.
        XCTAssertNotNil(try m.masterKey())
        XCTAssertEqual(server.rows.map(\.keyId), [id])
        store.items.syncedReadStatus = nil; store.items.syncedAddStatus = nil
        await run(m)
        XCTAssertEqual(m.state, .usable)
        XCTAssertEqual(store.real.recoveryStatus(accountID: account, keyID: id), .syncRequested)
    }

    func testKEY1UnreadableSyncWithoutLocalKeyNeverLooksLikeAnEmptyAccount() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        store.items.syncedReadStatus = errSecNotAvailable
        let m = model(store, server)
        await run(m)
        XCTAssertEqual(m.failure, .keychain)
        XCTAssertTrue(server.registrations.isEmpty)
    }
    func testRK2CrashAfterCandidateResumesSameID() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); store.crash.at = "candidate"; store.crash.after = true
        await run(model(store, server)); XCTAssertTrue(server.rows.isEmpty)
        let next = model(store, server, id: String(repeating: "c", count: 32)); await run(next)
        XCTAssertEqual(next.state, .usable); XCTAssertEqual(server.rows.map(\.keyId), [id])
    }
    func testRK3WriteRefusedNeverRegistersAndLocalSavesContinue() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); store.items.statuses["add"] = [errSecInteractionNotAllowed]
        let m = model(store, server); await run(m)
        XCTAssertEqual(m.failure, .keychain); XCTAssertTrue(server.registrations.isEmpty)
        let db = try RecapDatabase(path: ":memory:")
        try await db.queue.write { try $0.execute(sql: "INSERT INTO segment(start_time) VALUES(1)") }
        let count = try await db.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM segment") }
        XCTAssertEqual(count, 1)
        await run(m); XCTAssertEqual(m.state, .usable); XCTAssertEqual(server.rows.map(\.keyId), [id])
    }
    func testRK4LostRegisterAnswerRetriesSameID() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); server.crash.at = "register"; server.crash.after = true
        await run(model(store, server)); let next = model(store, server); await run(next)
        XCTAssertEqual(next.state, .usable); XCTAssertEqual(server.registrations.map(\.keyId), [id, id]); XCTAssertEqual(server.rows.count, 1)
    }
    func testRK5CrashBeforeDeviceResumesCandidate() async throws { try await resumeCrash("device", after: false) }
    func testRK6CrashBeforeSyncResumesDeviceAndWritesSync() async throws { try await resumeCrash("synced", after: false) }
    func testRK7CrashAfterSyncBeforeCandidateRemovalIsHarmless() async throws { try await resumeCrash("deleteCandidate", after: false) }
    private func resumeCrash(_ point: String, after: Bool) async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); store.crash.at = point; store.crash.after = after
        await run(model(store, server)); let next = model(store, server, id: String(repeating: "c", count: 32)); await run(next)
        XCTAssertEqual(next.state, .usable); XCTAssertEqual(server.rows.map(\.keyId), [id]); XCTAssertTrue(try store.candidates(accountID: account).isEmpty)
        XCTAssertEqual(try store.keys(accountID: account).count, 1)
        XCTAssertNotNil(try next.masterKey()); XCTAssertGreaterThan(server.verifies, 0)
    }
    func testRK8SealingBeforeUsableIsRefused() async {
        let m = model(RecordingAccountKeys(), MemoryAccountKeyServer()); XCTAssertThrowsError(try m.masterKey())
    }
    func testRK9UnanchoredWaitThenSupersedeAndOldPhoneWaits() async throws {
        let first = RecordingAccountKeys(), second = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        first.crash.at = "device"; await run(model(first, server))
        let secondModel = model(second, server, id: String(repeating: "c", count: 32)); await run(secondModel)
        XCTAssertEqual(secondModel.state, .waiting); XCTAssertEqual(server.rows.count, 1)
        server.clock += 600_000; await run(secondModel)
        XCTAssertEqual(secondModel.state, .usable); XCTAssertEqual(secondModel.adopted?.ordinal, 2)
        let resumed = model(first, server); await run(resumed)
        XCTAssertEqual(resumed.state, .waiting); XCTAssertTrue(try first.candidates(accountID: account).isEmpty)
        XCTAssertNotNil(server.meta["meta/keycheck-2.rcp"])
    }
    func testRK9PromotedButUnanchoredSupersededResumeDeletesOnlyCandidate() async throws {
        let first = RecordingAccountKeys(), second = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        first.crash.at = "synced"; first.crash.after = true
        await run(model(first,server))
        XCTAssertNotNil(try first.readKey(accountID:account,keyID:id)); XCTAssertEqual(try first.candidates(accountID:account).count,1)
        server.clock += 600_000
        let winner = model(second,server,id:String(repeating:"c",count:32)); await run(winner); XCTAssertEqual(winner.state,.usable)
        let resumed = model(first,server); await run(resumed)
        XCTAssertEqual(resumed.state,.waiting); XCTAssertThrowsError(try resumed.masterKey())
        XCTAssertTrue(try first.candidates(accountID:account).isEmpty)
        XCTAssertNotNil(try first.readKey(accountID:account,keyID:id),"Superseded promoted copies remain add-only")
        XCTAssertEqual(first.operations.filter { $0.hasPrefix("delete") },["deleteCandidate"])
    }
    func testRK10RaceLoserDeletesOnlyCandidateThenOpensWinner() async throws {
        let winner = RecordingAccountKeys(), loser = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        try loser.addCandidate(StoredAccountKey(accountID: account, keyID: String(repeating: "c", count: 32), ordinal: 1, bytes: Data(repeating: 9, count: 32)))
        await run(model(winner, server)); let losing = model(loser, server); await run(losing)
        XCTAssertEqual(losing.state, .waiting); XCTAssertEqual(loser.operations.filter { $0.hasPrefix("delete") }, ["deleteCandidate"])
        XCTAssertTrue(try loser.candidates(accountID: account).isEmpty)
        try loser.addSynced(try XCTUnwrap(winner.readKey(accountID: account, keyID: id)))
        await run(losing); XCTAssertEqual(losing.state, .usable)
    }
    func testRK11AnchoredSyncLagNeverMakesCandidate() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); try seed(server)
        let m = model(store, server); await run(m)
        XCTAssertEqual(m.state, .waiting); XCTAssertTrue(store.operations.isEmpty); XCTAssertTrue(server.registrations.isEmpty)
    }
    func testRK12UnreadableIsNotAbsentOrLocked() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); store.items.statuses["copyMatching"] = [errSecInteractionNotAllowed]
        let m = model(store, server); await run(m)
        XCTAssertEqual(m.failure, .keychain); XCTAssertEqual(m.state, .none); XCTAssertTrue(server.registrations.isEmpty); XCTAssertTrue(store.operations.isEmpty)
    }
    func testRK13ServerForgotHeldKeyReregistersSameIDOrdinal() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); let m = model(store, server); await run(m)
        server.rows = []; await m.arrive(session: session, profileID: profile, boundKeyID: id)
        XCTAssertEqual(m.state, .usable); XCTAssertEqual(server.rows.map(\.keyId), [id]); XCTAssertEqual(server.registrations.last?.held, true); XCTAssertEqual(server.registrations.last?.ordinal, 1)
    }
    func testRK13MissingMetaRequiresIndependentProfileProofAndRejectsBadSyncedKey() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        let first = model(store,server); await run(first)
        let proof = try first.masterKey().keyCheck
        server.rows = []; server.meta = [:]
        let resumed = model(store,server)
        await resumed.arrive(session:session,profileID:profile,boundKeyID:id,boundKeyCheck:proof)
        XCTAssertEqual(resumed.state,.usable); XCTAssertEqual(server.registrations.last?.keyId,id)
        XCTAssertEqual(server.registrations.last?.held,true); XCTAssertEqual(server.meta.count,1)
        let corrupt = RecordingAccountKeys(); try corrupt.addSynced(.init(accountID:account,keyID:id,ordinal:1,bytes:Data(repeating:9,count:32)))
        server.meta = [:]
        let bad = model(corrupt,server)
        await bad.arrive(session:session,profileID:profile,boundKeyID:id,boundKeyCheck:proof)
        XCTAssertEqual(bad.failure,.keyCheck); XCTAssertThrowsError(try bad.masterKey())
        XCTAssertFalse(corrupt.operations.contains("device")); XCTAssertTrue(server.meta.isEmpty)
        let noProof = model(store,server)
        await noProof.arrive(session:session,profileID:profile,boundKeyID:id)
        XCTAssertEqual(noProof.failure,.keyCheck); XCTAssertThrowsError(try noProof.masterKey())
    }
    func testRK14LostRegistryObjectsStayLocked() async {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); server.objects = [.init(keyId: id, count: 2)]
        let m = model(store, server); await run(m)
        XCTAssertEqual(m.state, .waiting); XCTAssertTrue(server.registrations.isEmpty); XCTAssertTrue(store.operations.isEmpty)
    }
    func testRK15UnknownAndSupersededWritesNeverEnableUse() async throws {
        for reason in ["unknown-key", "key-superseded"] {
            let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); server.refusePut = reason
            let m = model(store, server); await run(m); XCTAssertThrowsError(try m.masterKey())
            if reason == "key-superseded" { XCTAssertEqual(m.state, .waiting); XCTAssertTrue(try store.candidates(accountID: account).isEmpty) }
            else { server.refusePut = nil; await run(m); XCTAssertEqual(m.state, .usable); XCTAssertEqual(server.rows.count, 1) }
        }
    }
    func testRK16TwoPhoneMemorySyncWithSyncOffThenArrival() async throws {
        // Real two-iPhone timing remains a signed-device checklist; this is the same seam simulation.
        let a = RecordingAccountKeys(), b = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        await run(model(a, server)); let second = model(b, server); await run(second); XCTAssertEqual(second.state, .waiting)
        try b.addSynced(try XCTUnwrap(a.readKey(accountID: account, keyID: id)))
        await run(second); XCTAssertEqual(second.state, .usable); XCTAssertNotNil(try b.readKey(accountID: account, keyID: id))
    }
    func testRK17HeldKeyNeverMakesSecondEvenIfSuperseded() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); await run(model(store, server))
        server.rows = [AccountRegistryKey(keyId: id, ordinal: 1, registeredAt: 1, anchored: false, superseded: true)]
        let m = AccountKeyAdoption(store: store, transport: server, makeKey: { XCTFail("Must never make a second key"); return self.bytes })
        await run(m); XCTAssertEqual(m.state, .waiting); XCTAssertEqual(server.registrations.count, 1)
    }
    func testRK18BadSyncedArrivalNeverUsedOrCopiedAndEveryArrivalRechecks() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); try seed(server)
        try store.addSynced(StoredAccountKey(accountID: account, keyID: id, ordinal: 1, bytes: Data(repeating: 9, count: 32)))
        store.operations = []; let m = model(store, server); await run(m)
        XCTAssertEqual(m.failure, .keyCheck); XCTAssertEqual(m.state, .waiting); XCTAssertThrowsError(try m.masterKey()); XCTAssertTrue(store.operations.isEmpty)
        let good = RecordingAccountKeys(); try good.addSynced(StoredAccountKey(accountID: account, keyID: id, ordinal: 1, bytes: bytes))
        let g = model(good, server); await run(g); XCTAssertEqual(g.state, .usable)
        server.meta[ArchiveProfileRecord.objectKey] = ArchiveProfileRecord(masterKey: try ArchiveMasterKey(keyData: Data(repeating: 8, count: 32), profileID: profile)).encoded
        await run(g); XCTAssertEqual(g.failure, .keyCheck); XCTAssertThrowsError(try g.masterKey())
    }
    func testOfflineNeverTurnsMissingKeyIntoLockedPage() async {
        let server = MemoryAccountKeyServer(); server.error = URLError(.notConnectedToInternet)
        let m = model(RecordingAccountKeys(), server); await run(m)
        XCTAssertEqual(m.state, .none); XCTAssertEqual(m.failure, .connection)
    }
    func testOfflineAfterWaitingHidesLockedState() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); try seed(server)
        let m = model(store, server); await run(m); XCTAssertEqual(m.state, .waiting)
        server.error = URLError(.notConnectedToInternet); await run(m)
        XCTAssertEqual(m.state, .none); XCTAssertEqual(m.failure, .connection)
    }
    func testNewPhoneChecksMetaBeforeAddingProfileIDAndDeviceCopy() async throws {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); try seed(server)
        try store.addSynced(.init(accountID: account, keyID: id, ordinal: 1, bytes: bytes))
        let m = model(store, server)
        await m.arrive(session: session, profileID: nil)
        XCTAssertEqual(m.state, .usable); XCTAssertEqual(try store.readProfileID(), profile)
        XCTAssertEqual(try m.masterKey().profileID, profile)
    }
    func testSetupBindsKeyOnlyAfterMetaVerificationAndResumesAfterRelaunch() async throws {
        let db = try RecapDatabase(path: ":memory:"), store = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        let sessions = AccountSessionStore(items: store.items); try sessions.save(session)
        try store.addProfileID(profile)
        let profileID = profile, accountID = account
        try await db.queue.write { try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id) VALUES(1,?,'Mark','Cyan',1,?)", arguments:[profileID,accountID]) }
        let adoption = model(store, server)
        let defaults = UserDefaults(suiteName: "k2a-" + UUID().uuidString)!
        let coordinator = AccountCoordinator(database:db,sessions:sessions,profileKeys:KeychainStore(secItems:store.items),transport:FakeAccountTransport(),apple:FakeAccountApple(),keyAdoption:adoption,defaults:defaults)
        server.verificationMatches = false; await coordinator.adoptKey()
        XCTAssertEqual(coordinator.step,.keyAdoption)
        let missing = try await db.queue.read { try String.fetchOne($0,sql:"SELECT account_key_id FROM profile") }; XCTAssertNil(missing)
        server.verificationMatches = true; await coordinator.adoptKey()
        XCTAssertEqual(coordinator.step,.recoveryCode)
        let row = try await db.queue.read { try Row.fetchOne($0,sql:"SELECT account_key_id,key_id,account_key_check,setup_completed_at,recovery_verified_at FROM profile") }
        XCTAssertEqual(row?["account_key_id"] as String?,id); XCTAssertEqual(row?["key_id"] as Int?,1)
        XCTAssertTrue((row?["account_key_check"] as Data?) == (try adoption.masterKey().keyCheck))
        XCTAssertNil(row?["setup_completed_at"] as Int64?); XCTAssertNil(row?["recovery_verified_at"] as Int64?)
        let restarted = AccountCoordinator(database:db,sessions:sessions,profileKeys:KeychainStore(secItems:store.items),transport:FakeAccountTransport(),apple:FakeAccountApple(),keyAdoption:model(store,server),defaults:defaults)
        XCTAssertEqual(restarted.step,.keyAdoption); await restarted.adoptKey(); XCTAssertEqual(restarted.step,.recoveryCode)
    }
    func testMetaMismatchAndCrashAfterPutNeverCommitEarly() async throws {
        for point in ["put", "verify"] {
            let store = RecordingAccountKeys(), server = MemoryAccountKeyServer(); server.crash.at = point; server.crash.after = true
            let first = model(store, server); await run(first); XCTAssertThrowsError(try first.masterKey())
            let next = model(store, server); await run(next); XCTAssertEqual(next.state, .usable); XCTAssertEqual(server.meta.count, 1)
        }
        let server = MemoryAccountKeyServer(); server.verificationMatches = false
        let m = model(RecordingAccountKeys(), server); await run(m); XCTAssertThrowsError(try m.masterKey()); XCTAssertEqual(m.failure, .keyCheck)
    }
    func testSignOutDuringRegistryReplyCannotSaveOrPublishKey() async {
        let store = RecordingAccountKeys(), server = MemoryAccountKeyServer()
        let m = model(store, server)
        server.beforeRegistryReply = { m.reset() }
        await run(m); XCTAssertEqual(m.state, .none); XCTAssertTrue(store.operations.isEmpty); XCTAssertTrue(server.registrations.isEmpty)
    }
}

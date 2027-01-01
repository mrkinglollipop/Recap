import XCTest
import GRDB
import SwiftUI
import UIKit
import Security
import Combine
@testable import Recap

@MainActor final class A8ProofHTTP: AccountHTTPTransport {
    let linode: A4LinodeHTTP
    var fresh = false
    var requests: [URLRequest] = []
    init(_ linode: A4LinodeHTTP) { self.linode = linode }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        var code = 204, data = Data()
        switch request.url!.path {
        case "/v1/me/proof/apple/nonce":
            code = 200; data = Data(#"{"nonce":"proof-nonce","expiresAt":9999999999999}"#.utf8)
        case "/v1/me/proof/apple": fresh = true
        case "/v1/me/writer" where !fresh:
            code = 403; data = Data(#"{"error":"proof-needed"}"#.utf8)
        default: return try await linode.data(for: request)
        }
        return (data, HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor final class ArchiveRestoreTests: XCTestCase {
    @MainActor final class Fixture {
        let root: URL
        let live: RecapDatabase
        let source: RecapDatabase
        let remote = A4LinodeHTTP()
        let keys = RecordingAccountKeys()
        let master: ArchiveMasterKey
        let key: StoredAccountKey
        var session: AccountSession? = AccountSession(token: "restore-session", accountID: "account", appleUser: "apple", created: false)
        var backend: LinodeArchiveBackend!
        var driver: ArchiveRestore!
        init(ordinal: UInt8 = 1, synced: Bool = true, held: Bool = true, markNewcomer: Bool = false) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("a8a-" + UUID().uuidString)
            if markNewcomer {
                live = try RecapStorage(root: root, temporaryDirectory: root.appendingPathComponent("tmp"), markNewcomer: true).database
            } else {
                try ArchiveFiles.directory(root)
                live = try RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path)
            }
            source = try RecapDatabase(path: root.appendingPathComponent("source.sqlite").path)
            master = try ArchiveMasterKey(keyData: Data(repeating: 17, count: 32), profileID: String(repeating: "a", count: 32), keyID: ordinal)
            key = StoredAccountKey(accountID: "account", keyID: String(repeating: "b", count: 32), ordinal: ordinal, bytes: Data(repeating: 17, count: 32))
            if held { if synced { try keys.addSynced(key) } else { try keys.addDevice(key) } }
            keys.operations = []
            remote.keys[key.keyID] = ordinal; remote.writer = false
            remote.objects[ordinal == 1 ? "meta/profile.rcp" : "meta/keycheck-\(ordinal).rcp"] = ArchiveProfileRecord(masterKey: master).encoded
            try source.restoreWrite { db in
                try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,account_key_id,account_key_check,key_id,audio_store,archive_state_a4,writer_lost_at) VALUES(1,?,'Mark','Cyan',0,'account',?,?,?,'icloud','old-phone-state',9)", arguments: [master.profileID, key.keyID, master.keyCheck, ordinal])
                try db.execute(sql: """
                    INSERT INTO segment(id,uid,start_time,end_time,audio_path) VALUES(42,'segment-42',0,10,'audio/live/old.opuslog');
                    INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(42,0,10,'A transcript from the old phone','fixture');
                    INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(7,0,10000,'1970-01-01','closed');
                    INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(8,'extract','7',0,'openrouter','fixture',1,1,'journal',0);
                    INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','7','old recap',0,8);
                    INSERT INTO place(name,lat,lon,created_at) VALUES('Home',1,2,0);
                    INSERT INTO setting VALUES('processing.onDeviceOnly','true');
                    INSERT INTO archive_object(kind,segment_id,object_key,state,created_at,store) VALUES('audio',42,'audio/old.rca','uploaded',0,'icloud');
                    INSERT INTO snapshot_a7(object_key,put_lower,seen_upper,interim,epoch) VALUES('db/old',1,2,1,'old-epoch');
                    CREATE TABLE capture_progress (device TEXT PRIMARY KEY, next_sequence TEXT NOT NULL);
                    CREATE TABLE capture_overflow (device TEXT PRIMARY KEY, dropped TEXT NOT NULL);
                    INSERT INTO capture_progress VALUES('old-device','123');
                    """)
            }
            backend = LinodeArchiveBackend(baseURL: URL(string: "https://example.invalid")!, http: remote, session: { [weak self] in self?.session })
            driver = ArchiveRestore(database: live, root: root, backend: backend, keys: keys,
                keyTransport: RecapAccountTransport(baseURL: URL(string: "https://example.invalid")!, http: remote),
                session: { [weak self] in self?.session }, now: { 1_800_000_000_000 })
        }
        func snapshot(_ name: String = "db/2026/11/20261112T000000Z-snapshot-schedule-a7.rcdb", sealedWith other: ArchiveMasterKey? = nil) throws {
            let copy = root.appendingPathComponent(UUID().uuidString + ".sqlite"), compressed = copy.appendingPathExtension("lzfse")
            try source.backup(to: copy)
            try ArchiveFiles.compress(copy, to: compressed)
            remote.objects[name] = try ArchiveCrypto.seal(Data(contentsOf: compressed), objectKey: name, masterKey: other ?? master)
        }
        func journal(id: Int64, uid: String? = nil, kind: String = "confirm", item: String = "item-1", payload: [String: Any]? = nil,
                     name: String? = nil) throws {
            let payload = try JSONSerialization.data(withJSONObject: payload ?? [
                "uid": item, "kind": "fact", "text": "Restored owner item", "evidence": "evidence", "direction": "none",
                "person_name": "", "thread_title": "", "due_date": "", "confidence": "high", "owner_at": 5,
                "sources": [["segment_uid": "segment-42", "start_time": 1, "end_time": 2, "quote": "quote"]]
            ])
            let bytes = try JSONSerialization.data(withJSONObject: ["id": id, "uid": uid ?? "action-\(id)", "kind": kind, "at": 5,
                "item_uid": item, "payload": String(decoding: payload, as: UTF8.self)]) + Data([10])
            let name = name ?? "journal/2026/11/12/20261112T000000Z-\(id)-\(id).rcj"
            remote.objects[name] = try ArchiveCrypto.seal(bytes, objectKey: name, masterKey: master)
        }
        func restore() async { await driver.restore { try await self.backend.claimWriter() } }
        func staged() throws -> RecapDatabase { try RecapDatabase(path: driver.staged.path) }
        func copyIntoLive() throws { try source.queue.backup(to: live.queue) }
        func coordinator(saved: AccountSession? = nil, remote signIn: FakeAccountTransport = FakeAccountTransport(),
                         apple: FakeAccountApple? = nil, proof: A8ProofHTTP) throws -> AccountCoordinator {
            let sessions = AccountSessionStore(items: keys.items)
            if let saved { try sessions.save(saved) }
            return AccountCoordinator(database: live, sessions: sessions, profileKeys: KeychainStore(secItems: keys.items),
                transport: signIn, apple: apple ?? FakeAccountApple(), defaults: UserDefaults(suiteName: UUID().uuidString)!, archiveRoot: root,
                restoreKeys: keys, restoreKeyTransport: RecapAccountTransport(baseURL: URL(string: "https://example.invalid")!, http: remote),
                recoveryServer: RecapRecoveryServer(baseURL: URL(string: "https://example.invalid")!, http: proof), restoreBackend: backend)
        }
        func close() { try? live.queue.close(); try? source.queue.close(); try? FileManager.default.removeItem(at: root) }
    }

    func testLinodeSnapshotJournalOrderingAndDataCutover() async throws {
        let f = try Fixture(); defer { f.close() }
        try f.snapshot(); try f.journal(id: 1)
        f.remote.pageSize = 1
        await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        for suffix in ["-wal", "-shm"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.driver.staged.path + suffix), "cutover must not strand staged" + suffix)
        }
        var inspection = Configuration(); inspection.readonly = true
        let staged = try DatabaseQueue(path: f.driver.staged.path, configuration: inspection)
        let stagedMode = try await staged.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
        XCTAssertEqual(stagedMode, "delete")
        try staged.close()
        XCTAssertEqual(try f.live.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM profile") }, 0)
        let methods = f.remote.requests.map { ($0.httpMethod ?? "") + " " + $0.url!.path + "?" + ($0.url!.query ?? "") }
        let claim = try XCTUnwrap(methods.firstIndex { $0.hasPrefix("POST /v1/me/writer?") })
        XCTAssertLessThan(try XCTUnwrap(methods.firstIndex { $0.contains("GET /v1/objects/db/") }), claim)
        XCTAssertGreaterThan(try XCTUnwrap(methods.firstIndex { $0.contains("prefix=journal/") }), claim)
        XCTAssertFalse(f.keys.operations.contains("synced"))
        XCTAssertFalse(f.remote.requests.contains { $0.httpMethod == "DELETE" || $0.httpMethod == "PUT" })
        try f.live.queue.close()
        XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000))
        let restored = try RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path)
        defer { try? restored.queue.close() }
        try restored.restoreRead { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk"), "A transcript from the old phone")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT body FROM summary"), "old recap")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM place"), "Home")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM setting"), "true")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM item"), "Restored owner item")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM run WHERE kind='journal_replay'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM owner_action WHERE uploaded_at IS NOT NULL AND replayed_at IS NOT NULL"), 1)
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT archive_state_a4 FROM profile"))
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT writer_lost_at FROM profile"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM snapshot_a7"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM capture_progress"), 0)
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT audio_path FROM segment"))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT local_state FROM segment"), "local", "A8b owns verification: unreachable audio is never lost")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM archive_object WHERE kind='audio'"), "uploaded")
        }
        XCTAssertFalse(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.driver.work.path))
    }
    func testKEY1NewPhoneRestoresSnapshotWithOnlySyncedKeyAndNoRecoveryCode() async throws {
        let f = try Fixture(); defer { f.close() }
        try f.snapshot()
        // The fixture has only the synced item. Use the production store directly,
        // without any recovery service, typed code, or pre-existing local profile.
        let store = AccountKeyStore(items: f.keys.items)
        XCTAssertNil(try store.readProfileID())
        XCTAssertEqual(store.recoveryStatus(accountID: f.key.accountID, keyID: f.key.keyID), .syncRequested)
        let restore = ArchiveRestore(database: f.live, root: f.root, backend: f.backend,
            keys: store, keyTransport: RecapAccountTransport(baseURL: URL(string: "https://example.invalid")!, http: f.remote),
            session: { f.session })
        await restore.restore { try await f.backend.claimWriter() }
        XCTAssertEqual(restore.phase, .readyToReopen, restore.failure ?? "")
        let staged = try RecapDatabase(path: restore.staged.path)
        defer { try? staged.queue.close() }
        let text = try await staged.queue.read { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk") }
        XCTAssertEqual(text, "A transcript from the old phone")
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path.contains("recovery") })
        XCTAssertTrue(try store.readKey(accountID: f.key.accountID, keyID: f.key.keyID)?.bytes == f.key.bytes)
    }

    func testKEY1DeviceOnlyRestoreStillWorksWhenSyncedReadsAreUnavailable() async throws {
        let f = try Fixture(synced: false); defer { f.close() }
        try f.snapshot()
        f.keys.items.syncedReadStatus = errSecNotAvailable
        await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        XCTAssertFalse(f.keys.operations.contains("synced"), "Code-recovered keys still require own-Apple-Account confirmation")
        XCTAssertTrue(try f.keys.readKey(accountID: f.key.accountID, keyID: f.key.keyID)?.bytes == f.key.bytes)
    }
    func testFXARestoreRetiresUnfinishedDeviceCursorAndLaterSpeechSettles() async throws {
        let f = try Fixture(); defer { f.close() }
        try await f.source.queue.write { db in
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,sealed) VALUES(42,2,0)")
        }
        try f.snapshot(); await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let restored = try f.staged(); defer { try? restored.queue.close() }
        let r = try TranscriptRepository(database: restored, root: f.root, rewriteAfterCommit: false)
        XCTAssertNil(try r.coverage())
        let unfinished = try await restored.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_progress WHERE segment_id=42") }
        XCTAssertEqual(unfinished, 0)
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(length)))
        let capture = try CaptureStore(directory: f.root)
        for index in 0..<10 {
            try capture.append(.init(arrivalUnixMilliseconds: 1_000_000 + UInt64(index * 20), packetID: UInt16(index), source: .ring, opus: packet))
        }
        try capture.close()
        let audio = try XCTUnwrap(capture.segmentURLs().first)
        try r.register(url: audio)
        try r.commit(segment: 43, frameCount: 10, results: [.init(startUnixMilliseconds: 1_000_000, endUnixMilliseconds: 1_060_000,
            text: "A healthy conversation recorded after restoring the snapshot", engine: "apple-speech", isFinal: true)],
            consumedThrough: 1_060_000, finishingFileSize: UInt64(Data(contentsOf: audio).count))
        var settle = ConversationRules.Settle.standard; settle.aim = { .none }
        let b = ConversationBuilder(store: ProcessingStore(database: restored), coverage: { try r.coverage(in: $0) }, now: { 4_000_000 },
            settings: { .init(provider: "openrouter", model: "fixture", effort: "low") }, tuning: .init(brief: nil, settle: settle))
        try b.drain()
        try await restored.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM conversation WHERE start_time=1000000"), "closed")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=1000000"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM job WHERE kind='extract' AND target=(SELECT CAST(id AS TEXT) FROM conversation WHERE start_time=1000000)"), 1)
        }
    }
    func testAbandonedBeforeClaimLeavesOldWriterAndLiveDataAlone() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot()
        f.driver.beforeClaim = { f.driver.cancel() }
        await f.restore()
        XCTAssertEqual(f.driver.phase, .failed)
        XCTAssertFalse(f.remote.writer)
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path == "/v1/me/writer" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.driver.staged.path))
        XCTAssertEqual(try f.live.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM profile") }, 0)
    }
    func testDismissingTheMountedRestoreScreenBeforeClaimCancelsTheActualTask() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot()
        let model = try f.coordinator(saved:f.session,proof:A8ProofHTTP(f.remote))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let old = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene:scene)
        let host = UIHostingController(rootView:AnyView(AccountRestoreView(account:model,restore:f.driver)))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; old?.makeKey() }
        try await Task.sleep(for:.milliseconds(100))
        let staged = expectation(description:"staged before claim")
        var resume: CheckedContinuation<Void,Never>?
        f.driver.beforeClaim = {
            await withCheckedContinuation { continuation in resume = continuation; staged.fulfill() }
        }
        let task = Task { await f.restore() }
        await fulfillment(of:[staged],timeout:5)
        // Remove the actual SwiftUI screen as closing its parent sheet does.
        host.rootView = AnyView(EmptyView())
        try await Task.sleep(for:.milliseconds(100))
        resume?.resume()
        await task.value
        XCTAssertEqual(f.driver.phase,.failed)
        XCTAssertFalse(f.remote.writer)
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path == "/v1/me/writer" })
    }
    func testSnapshotFallbackAndDuplicateJournalUID() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot()
        let bad = "db/2026/11/20261113T000000Z-broken.rcdb"
        f.remote.objects[bad] = try ArchiveCrypto.seal(Data("not compressed sqlite".utf8), objectKey: bad, masterKey: f.master)
        try f.journal(id: 2); try f.journal(id: 3, uid: "action-2")
        f.remote.pageSize = 1
        await f.restore(); XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let db = try f.staged(); defer { try? db.queue.close() }
        XCTAssertEqual(try db.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM owner_action") }, 1)
        XCTAssertEqual(try db.restoreRead { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk") }, "A transcript from the old phone")
    }
    func testEmptyArchiveUsesNewestStoreMetadataAndLeavesUnresolvedJournalPending() async throws {
        let f = try Fixture(ordinal: 7, synced: false); defer { f.close() }
        for (stamp, store) in [("20261111T000000Z", "r2"), ("20261112T000000Z", "icloud")] {
            let name = "meta/stores/\(stamp).rcs"
            f.remote.objects[name] = try ArchiveCrypto.seal(JSONSerialization.data(withJSONObject: ["audio_store": store, "icloud_user_hash": "icloud-binding"]), objectKey: name, masterKey: f.master)
        }
        try f.journal(id: 1)
        await f.restore(); XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let db = try f.staged(); defer { try? db.queue.close() }
        try db.restoreRead { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT audio_store FROM profile"), "icloud")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT icloud_user_hash FROM profile"), "icloud-binding")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT key_id FROM profile"), 7)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM owner_action WHERE replayed_at IS NULL"), 1)
        }
        XCTAssertFalse(f.keys.operations.contains("synced"), "Recovery code key cannot silently sync")
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path.contains("audio/") })
    }
    /// Audit 2 #1: snapshots that exist but are all locked under an older key, or all damaged, are not
    /// an empty archive. Restore fails before the writer claim and stages nothing, so the live
    /// database stays. Only an account with no snapshot at all gets an empty one (test above).
    func testLockedOrUnreadableSnapshotsNeverInstallAnEmptyDatabase() async throws {
        for mode in ["locked", "damaged"] {
            let f = try Fixture(ordinal: 2); defer { f.close() }
            try f.live.restoreWrite { try $0.execute(sql: "INSERT INTO place(name,lat,lon,created_at) VALUES('Kept here',1,2,0)") }
            if mode == "locked" {
                let older = try ArchiveMasterKey(keyData: Data(repeating: 9, count: 32), profileID: f.master.profileID, keyID: 1)
                try f.snapshot(sealedWith: older)
            } else {
                let bad = "db/2026/11/20261113T000000Z-broken.rcdb"
                f.remote.objects[bad] = try ArchiveCrypto.seal(Data("not compressed sqlite".utf8), objectKey: bad, masterKey: f.master)
            }
            await f.restore()
            XCTAssertEqual(f.driver.phase, .failed, mode)
            XCTAssertEqual(f.driver.failure, "None of your backups could be opened with this iPhone’s key. Nothing was replaced.", mode)
            XCTAssertEqual(f.driver.lockedObjects, mode == "locked" ? 1 : 0, mode)
            XCTAssertFalse(f.remote.writer, mode)
            XCTAssertFalse(f.remote.requests.contains { $0.url!.path == "/v1/me/writer" }, mode)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.driver.staged.path), mode)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/pending").path), mode)
            try f.live.queue.close()
            XCTAssertFalse(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000), mode)
            let live = try RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path)
            defer { try? live.queue.close() }
            XCTAssertEqual(try live.restoreRead { try String.fetchOne($0, sql: "SELECT name FROM place") }, "Kept here", mode)
        }
    }
    func testBadKeyFailsBeforeLargeDownloadsOrClaimAndSlowKeyCanRetry() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot()
        f.remote.objects["meta/profile.rcp"] = ArchiveProfileRecord(masterKey: try ArchiveMasterKey(keyData: Data(repeating: 18, count: 32), profileID: f.master.profileID)).encoded
        await f.restore(); XCTAssertEqual(f.driver.phase, .failed)
        XCTAssertTrue(f.keys.operations.isEmpty)
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path.contains("/db/") || $0.url!.path == "/v1/me/writer" })
        f.remote.objects["meta/profile.rcp"] = ArchiveProfileRecord(masterKey: f.master).encoded
        await f.restore(); XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
    }
    func testDelayedSyncedKeyArrivalRetriesWithoutMakingAKey() async throws {
        let f = try Fixture(held:false); defer { f.close() }; try f.snapshot()
        await f.restore(); XCTAssertEqual(f.driver.phase, .failed)
        XCTAssertFalse(f.remote.writer)
        XCTAssertFalse(f.remote.requests.contains { $0.httpMethod == "POST" })
        try f.keys.addSynced(f.key); f.keys.operations = []
        await f.restore(); XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        XCTAssertEqual(f.keys.operations, ["device"])
    }
    func testSnapshotJournalBoundaryUsesOriginalHighWaterAndKeepsSnapshotRows() async throws {
        let f = try Fixture(); defer { f.close() }
        try f.source.restoreWrite { try $0.execute(sql: "INSERT INTO owner_action(id,uid,kind,at,item_uid,payload,replayed_at) VALUES(1,'action-1','confirm',1,'old-item','{}',1)") }
        try f.snapshot(); try f.journal(id:1); try f.journal(id:2)
        await f.restore(); XCTAssertEqual(f.driver.phase,.readyToReopen,f.driver.failure ?? "")
        let db = try f.staged(); defer { try? db.queue.close() }
        XCTAssertEqual(try db.restoreRead { try Int.fetchOne($0,sql:"SELECT count(*) FROM owner_action") },2)
        XCTAssertEqual(try db.restoreRead { try String.fetchOne($0,sql:"SELECT payload FROM owner_action WHERE id=1") },"{}")
        XCTAssertEqual(try db.restoreRead { try Int.fetchOne($0,sql:"SELECT count(*) FROM item WHERE uid='item-1'") },1)
    }
    /// Hunt 3 SYNC-3 (archive-backup-restore-2): after a switch of backup writer two phones number different actions
    /// alike. Restore keeps both: one at or below the snapshot's highest number is not dropped, and a clash with an
    /// action already imported does not fail the restore.
    func testJournalActionsFromTwoWritersWithTheSameNumberAreBothKept() async throws {
        for snapshotHasIt in [true, false] {
            let f = try Fixture(); defer { f.close() }
            if snapshotHasIt {
                try f.source.restoreWrite { try $0.execute(sql: "INSERT INTO owner_action(id,uid,kind,at,item_uid,payload,replayed_at) VALUES(1,'phone-a-1','confirm',1,'old-item','{}',1)") }
            }
            try f.snapshot()
            try f.journal(id: 1, uid: "phone-a-1", item: "item-a", name: "journal/2026/11/12/20261112T000000Z-a-1-1.rcj")
            try f.journal(id: 1, uid: "phone-b-1", item: "item-b", name: "journal/2026/11/12/20261112T000001Z-b-1-1.rcj")
            await f.restore(); XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
            let db = try f.staged(); defer { try? db.queue.close() }
            XCTAssertEqual(try db.restoreRead { try String.fetchAll($0, sql: "SELECT uid FROM owner_action ORDER BY id") }, ["phone-a-1", "phone-b-1"])
            XCTAssertEqual(try db.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM item WHERE uid='item-b'") }, 1, "the other phone's action is replayed")
        }
    }
    func testSessionOrEpochChangeAndMalformedJournalNeverCutOver() async throws {
        for mode in 0..<3 {
            let f = try Fixture(); defer { f.close() }; try f.snapshot()
            if mode == 0 { f.driver.beforeClaim = { f.session = nil } }
            if mode == 1 { f.driver.beforeClaim = { f.remote.epoch = "changed" } }
            if mode == 2 {
                let name = "journal/2026/11/12/20261112T000000Z-1-1.rcj"
                f.remote.objects[name] = try ArchiveCrypto.seal(Data("broken json\n".utf8), objectKey: name, masterKey: f.master)
            }
            await f.restore(); XCTAssertEqual(f.driver.phase, .failed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/pending").path))
        }
    }
    func testForgetDuringStagingAndBeforeLaunchAbandonsCopy() async throws {
        for beforeLaunch in [false, true] {
            let f = try Fixture(); defer { f.close() }; try f.snapshot()
            if !beforeLaunch { f.driver.beforePending = { try f.live.restoreWrite { try $0.execute(sql: "UPDATE forget_clock SET value=value+1") } } }
            await f.restore()
            if beforeLaunch {
                XCTAssertEqual(f.driver.phase, .readyToReopen)
                try f.live.restoreWrite { try $0.execute(sql: "UPDATE forget_clock SET value=value+1") }
                try f.live.queue.close()
                XCTAssertFalse(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000))
            } else { XCTAssertEqual(f.driver.phase, .failed) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.driver.staged.path))
        }
    }
    func testCutoverResumesEveryDurableBoundaryAndRetainsCaptureFiles() async throws {
        for step in ["moving", "previous-wal", "previous-shm", "previous", "previous-audio", "installed", "audio", "receipt"] {
            let f = try Fixture(); defer { f.close() }; try f.snapshot(); await f.restore()
            XCTAssertEqual(f.driver.phase, .readyToReopen)
            let capture = f.root.appendingPathComponent("audio/live/keep.opuslog")
            try ArchiveFiles.write(Data("new recording".utf8), to: capture)
            try f.live.queue.close()
            XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000, afterStep: {
                if $0 == step { throw ArchiveRestoreError.changed }
            }))
            XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000), step)
            // The capture is kept, quarantined beside the old database, never in the restored live tree.
            let quarantined = try Self.beforeRestore(f.root).appendingPathComponent("live/keep.opuslog")
            XCTAssertEqual(try Data(contentsOf: quarantined), Data("new recording".utf8), step)
            XCTAssertFalse(FileManager.default.fileExists(atPath: capture.path), step)
            let audio = f.root.appendingPathComponent("audio", isDirectory: true)
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path, isDirectory: &isDirectory), step)
            XCTAssertTrue(isDirectory.boolValue, step)
            XCTAssertEqual(try RecapStorage.audioFiles(audio), [], step)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/previous/recap.sqlite").path))
        }
    }
    func testCutoverKeepsHostedDestinationsAndPendingForgetAcrossInterruption() async throws {
        for interrupted in ["previous", "installed", "receipt"] {
            let f = try Fixture(); defer { f.close() }
            try f.source.restoreWrite { db in
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(42,100,200)")
            }
            try f.live.restoreWrite { db in
                try db.execute(sql: """
                    INSERT INTO hosted_audio_copy VALUES('https://cloud.example.com','hosted-fixture','segment-42');
                    INSERT INTO hosted_audio_copy VALUES('https://cloud.example.com','hosted-fixture','missing-from-snapshot');
                    INSERT INTO hosted_audio_forget VALUES('https://cloud.example.com','hosted-fixture','pending-id','missing-from-snapshot',300,400,1);
                    """)
            }
            try f.snapshot()
            try f.journal(id: 1, kind: "forget", payload: ["ranges": [
                ["segment_uid": "missing-from-snapshot", "start_time": 450, "end_time": 475]
            ]])
            await f.restore()
            XCTAssertEqual(f.driver.phase, .readyToReopen)
            try f.live.restoreWrite { db in
                try db.execute(sql: "INSERT INTO hosted_audio_copy VALUES('https://cloud.example.com','hosted-fixture','uploaded-after-staging')")
                try db.execute(sql: """
                    INSERT INTO owner_action(id,uid,kind,at,item_uid,payload)
                    VALUES(1,'previous-only','forget',1,'previous-only',?)
                    """, arguments: [#"{"ranges":[{"segment_uid":"uploaded-after-staging","start_time":700,"end_time":800}]}"#])
            }
            try f.live.queue.close()
            XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, afterStep: {
                if $0 == interrupted { throw ArchiveRestoreError.changed }
            }))
            XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session))
            let restored = try RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path)
            defer { try? restored.queue.close() }
            try restored.restoreWrite { db in
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT segment_uid FROM hosted_audio_copy ORDER BY segment_uid"),
                               ["missing-from-snapshot", "segment-42", "uploaded-after-staging"])
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT forget_id FROM hosted_audio_forget ORDER BY forget_id"),
                               ["hosted-missing-from-snapshot-450-475", "hosted-segment-42-100-200", "hosted-uploaded-after-staging-700-800", "pending-id"])
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT pending FROM hosted_audio_forget WHERE forget_id='pending-id'"), 1)
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(42,500,600)")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM hosted_audio_forget"), 5)
            }
        }
    }

    func testStagedSnapshotCanForgetHostedCopyMissingLocallyOnAFreshInstall() async throws {
        let f = try Fixture(); defer { f.close() }
        try f.source.restoreWrite { db in
            try db.execute(sql: "INSERT INTO hosted_audio_copy VALUES('https://cloud.example.com','hosted-fixture','snapshot-copy')")
        }
        try f.snapshot()
        try f.journal(id: 1, kind: "forget", payload: ["ranges": [
            ["segment_uid": "snapshot-copy", "start_time": 50, "end_time": 60]
        ]])
        await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen)
        let staged = try f.staged()
        defer { try? staged.queue.close() }
        try staged.restoreRead { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT forget_id FROM hosted_audio_forget"), "hosted-snapshot-copy-50-60")
        }
    }

    func testUnreadablePreviousDatabaseIsPreservedWithoutBlockingRestore() async throws {
        let f = try Fixture(); defer { f.close() }
        try f.live.restoreWrite { db in
            try db.execute(sql: """
                INSERT INTO hosted_audio_copy VALUES('https://cloud.example.com','hosted-fixture','only-on-previous');
                INSERT INTO hosted_audio_forget VALUES('https://cloud.example.com','hosted-fixture','retained-id','only-on-previous',300,400,1);
                """)
        }
        try f.snapshot(); await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen)
        try f.live.queue.close()
        let old = f.root.appendingPathComponent("recap.sqlite")
        let unreadable = Data("damaged fixture database".utf8)
        try unreadable.write(to: old)
        XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, afterStep: {
            if $0 == "hosted-forget-recovery" { throw ArchiveRestoreError.changed }
        }))
        XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session))
        let recovery = ArchiveRestoreCutover.hostedRecoveryFolder(f.root)
        let copies = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(copies.first).appendingPathComponent("recap.sqlite")), unreadable)
        let restored = try RecapDatabase(path: old.path)
        defer { try? restored.queue.close() }
        try restored.restoreRead { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT segment_uid FROM hosted_audio_copy"), "only-on-previous")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT forget_id FROM hosted_audio_forget"), "retained-id")
        }
    }

    func testCutoverQuarantinesOldAudioSoLaunchDoesNotImportItTwice() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot(); await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let files = ["audio/live/old.opuslog": "old phone capture", "audio/live/after.opuslog": "recorded after the snapshot",
                     "audio/external/import-1/clip.opuslog": "outside import"]
        for (path, text) in files { try ArchiveFiles.write(Data(text.utf8), to: f.root.appendingPathComponent(path)) }
        try f.live.queue.close()
        XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000))
        for (path, text) in files {
            let kept = try Self.beforeRestore(f.root).appendingPathComponent(String(path.dropFirst("audio/".count)))
            XCTAssertEqual(try Data(contentsOf: kept), Data(text.utf8), path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(path).path), path)
        }
        XCTAssertEqual(try RecapStorage.audioFiles(f.root.appendingPathComponent("audio", isDirectory: true)), [])
        // The next launch lists only audio the restored database knows: no new segment, no skip.
        let storage = try RecapStorage(root: f.root)
        defer { try? storage.database.queue.close() }
        let repository = try TranscriptRepository(storage: storage)
        try storage.registerAudioFiles(in: repository)
        let segments = try storage.database.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM segment") }
        XCTAssertEqual(segments, 1)
        let skips = try storage.database.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_skip_file") }
        XCTAssertEqual(skips, 0)
        // Pendant audio is always kept: the moved audio outlives the old database's seven-day retention.
        let kept = try Self.beforeRestore(f.root).appendingPathComponent("live/after.opuslog")
        XCTAssertFalse(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000 + 7 * SnapshotBackup.day))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/previous").path))
        XCTAssertEqual(try Data(contentsOf: kept), Data("recorded after the snapshot".utf8))
    }
    /// Audit 2 #2: a recording made on this iPhone that the backup lacks comes back into the live tree
    /// at cutover, with what was forgotten before the restore silenced, so launch registration adds it
    /// to the restored database and normal processing transcribes and recaps it. A recording the
    /// backup already has with a verified audio copy stays aside; one it lists with no other copy goes
    /// back onto its own row (hunt 3 SYNC-1). A kill at any later step carries each over exactly once.
    func testCutoverCarriesRecordingsTheBackupLacksIntoNormalProcessing() async throws {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0), packet = data.subdata(in: 2..<(2 + Int(size)))
        for step in [nil, "audio", "receipt"] as [String?] {
            let f = try Fixture(); defer { f.close() }
            let liveFolder = f.root.appendingPathComponent("audio/live", isDirectory: true)
            func record(at start: UInt64) throws -> URL {
                let capture = try CaptureStore(directory: liveFolder)
                for i in 0..<5 { try capture.append(CapturedFrame(arrivalUnixMilliseconds: start + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
                try capture.close()
                return try XCTUnwrap(capture.segmentURLs().first)
            }
            let backedUp = try record(at: 100_000), archived = try record(at: 150_000), drafted = try record(at: 170_000), recent = try record(at: 200_000)
            let draftedUID = try XCTUnwrap(ArchiveRestoreCutover.segmentUID(drafted.lastPathComponent))
            let archivedUID = try XCTUnwrap(ArchiveRestoreCutover.segmentUID(archived.lastPathComponent))
            let backedUpUID = try XCTUnwrap(ArchiveRestoreCutover.segmentUID(backedUp.lastPathComponent))
            let recentUID = try XCTUnwrap(ArchiveRestoreCutover.segmentUID(recent.lastPathComponent))
            XCTAssertNotEqual(backedUpUID, recentUID)
            // The backup knows the first recording; only this iPhone's database knows the second, and
            // part of it was forgotten here before the restore.
            try f.source.restoreWrite { db in
                try db.execute(sql: "INSERT INTO segment(id,uid,start_time,end_time) VALUES(43,?,100,100.1)", arguments: [backedUpUID])
                try db.execute(sql: "INSERT INTO segment(id,uid,start_time,end_time) VALUES(44,?,150,150.1)", arguments: [archivedUID])
                try db.execute(sql: "INSERT INTO archive_object(kind,segment_id,object_key,state,created_at,store) VALUES('audio',44,'audio/archived.rca','verified',0,'icloud')")
                // A draft the backup caught half way: its cursor does not survive the restore, so its file stays aside.
                try db.execute(sql: "INSERT INTO segment(id,uid,start_time,end_time) VALUES(45,?,170,170.1)", arguments: [draftedUID])
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(45,170,170.04,'Half a draft','fixture')")
                try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(45,0)")
            }
            try f.live.restoreWrite { db in
                try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(1,200,?)", arguments: ["audio/live/" + recent.lastPathComponent])
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,200020,200060)")
            }
            try f.snapshot(); await f.restore()
            XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
            try f.live.queue.close()
            if let step {
                XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000, afterStep: {
                    if $0 == step { throw ArchiveRestoreError.changed }
                }))
            }
            XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000), step ?? "")
            let aside = try Self.beforeRestore(f.root)
            XCTAssertTrue(FileManager.default.fileExists(atPath: aside.appendingPathComponent("live/" + archived.lastPathComponent).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: archived.path), "a recording the backup holds a verified copy of stays aside")
            XCTAssertTrue(FileManager.default.fileExists(atPath: aside.appendingPathComponent("live/" + drafted.lastPathComponent).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: drafted.path), "a half-drafted recording stays aside rather than being drafted again")
            XCTAssertTrue(FileManager.default.fileExists(atPath: backedUp.path), "the only copy of a recording the backup lists comes back")
            XCTAssertFalse(FileManager.default.fileExists(atPath: aside.appendingPathComponent("live/" + backedUp.lastPathComponent).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: aside.appendingPathComponent("live/" + recent.lastPathComponent).path))
            let reader = try CaptureFileReader(url: recent)
            var frames: [CapturedFrame] = []
            while let frame = try reader.next() { frames.append(frame) }
            XCTAssertEqual(frames.map(\.arrivalUnixMilliseconds), [200_000, 200_020, 200_040, 200_060, 200_080])
            XCTAssertEqual(frames.map { $0.opus == CaptureSilence.packet }, [false, true, true, false, false], "forgotten before the restore stays forgotten")

            let storage = try RecapStorage(root: f.root)
            defer { try? storage.database.queue.close() }
            let repository = try TranscriptRepository(storage: storage)
            try storage.registerAudioFiles(in: repository)
            let uids = try storage.database.restoreRead { try String.fetchAll($0, sql: "SELECT uid FROM segment ORDER BY id") }
            XCTAssertEqual(uids, ["segment-42", backedUpUID, archivedUID, draftedUID, recentUID], "the listed recording is not registered twice")
            let backedUpState = try storage.database.restoreRead { try String.fetchOne($0, sql: "SELECT local_state FROM segment WHERE uid=?", arguments: [backedUpUID]) }
            XCTAssertEqual(backedUpState, "local", "its audio is on this iPhone again")
            let backedUpPath = try storage.database.restoreRead { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE uid=?", arguments: [backedUpUID]) }
            XCTAssertEqual(backedUpPath, "audio/live/" + backedUp.lastPathComponent)
            let path = try storage.database.restoreRead { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE uid=?", arguments: [recentUID]) }
            XCTAssertEqual(path, "audio/live/" + recent.lastPathComponent)
            XCTAssertTrue(try repository.hasPendingAudio(), "the carried recording is transcribed like any other")
            // Transcription masks forgotten ranges by its own rows (concealment would fill silenced frames).
            let carried = try storage.database.restoreRead { try Row.fetchAll($0, sql: "SELECT f.chosen_start,f.chosen_end,f.local_audio FROM forgotten_range f JOIN segment s ON s.id=f.segment_id WHERE s.uid=?", arguments: [recentUID]) }
            XCTAssertEqual(carried.map { [$0["chosen_start"] as Int64, $0["chosen_end"] as Int64] }, [[200_020, 200_060]], step ?? "")
            XCTAssertEqual(carried.map { $0["local_audio"] as String }, ["removed"], step ?? "")
            XCTAssertEqual(try storage.database.restoreRead { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk WHERE segment_id<>45") }, "A transcript from the old phone")
        }
    }
    /// A kill after the carried segment and its ranges commit, but before the file moves: the next
    /// run moves the file onto that same row instead of skipping it or adding a second one.
    func testCarryOverFinishesAMoveAKillInterrupted() throws {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0), packet = data.subdata(in: 2..<(2 + Int(size)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("carry-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let aside = root.appendingPathComponent("audio-before-restore/0123456789abcdef", isDirectory: true)
        let capture = try CaptureStore(directory: aside.appendingPathComponent("live", isDirectory: true))
        for i in 0..<5 { try capture.append(CapturedFrame(arrivalUnixMilliseconds: 300_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
        try capture.close()
        let file = try XCTUnwrap(capture.segmentURLs().first), path = "audio/live/" + file.lastPathComponent
        let restored = try RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path)
        defer { try? restored.queue.close() }
        try restored.restoreWrite { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,audio_path) VALUES(5,300,?)", arguments: [path])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id) VALUES(5)")
        }
        ArchiveRestoreCutover.carryOver(from: aside, into: root.appendingPathComponent("audio", isDirectory: true), restored: restored,
                                        previous: root.appendingPathComponent("missing.sqlite"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.appendingPathComponent("live/" + file.lastPathComponent).path))
        XCTAssertEqual(try restored.restoreRead { try Int64.fetchAll($0, sql: "SELECT id FROM segment") }, [5])
    }
    /// Must-pass (data loss), hunt #800: Set Up Later, import a pasted transcript and an audio file, then
    /// restore a backup that predates them. Both imports must still be in Imports after the cutover:
    /// the text with its transcript, the audio back in the live tree where launch recovery finishes it.
    /// A kill at any later step carries each one over exactly once.
    func testCutoverKeepsImportsTheBackupLacks() async throws {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0), packet = data.subdata(in: 2..<(2 + Int(size)))
        for step in [nil, "audio", "receipt"] as [String?] {
            let f = try Fixture(); defer { f.close() }
            let label = step ?? "no kill"
            // A pasted transcript, committed the way Imports commits it (no audio file at all).
            let local = try TranscriptRepository(database: f.live, root: f.root, rewriteAfterCommit: false)
            let pasted = try ImportStore(repository: local, now: { Date(timeIntervalSince1970: 1_700_000_000) }).commitText(
                TranscriptParser.parse(pastedText: "Mark: The garden forms are due Friday.\n\nAlex: I will bring them."),
                confirmedTime: Date(timeIntervalSince1970: 1_700_000_000), door: "paste", contentHash: "pasted-hash", bytes: 64)
            // A placed audio import: its folder under audio/external/<uid>, its ready row and segment.
            let audioUID = "audio-import-uid", folder = f.root.appendingPathComponent("audio/external/" + audioUID, isDirectory: true)
            let capture = try CaptureStore(directory: folder)
            for i in 0..<5 { try capture.append(CapturedFrame(arrivalUnixMilliseconds: 400_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: packet)) }
            try capture.close()
            let file = try XCTUnwrap(capture.segmentURLs().first), audioPath = "audio/external/\(audioUID)/" + file.lastPathComponent
            try f.live.restoreWrite { db in
                try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,content_hash,bytes,recorded_at,time_source,time_known,duration_ms,state,created_at) VALUES(90,?,'audio','picker','audio-hash',10,400000,'metadata',1,100,'ready',1)", arguments: [audioUID])
                try db.execute(sql: "INSERT INTO segment(start_time,end_time,audio_path,import_id) VALUES(400,400.1,?,90)", arguments: [audioPath])
            }
            try f.snapshot(); await f.restore()
            XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
            XCTAssertFalse(f.driver.finishInPlace(), "imports make this install not fresh, so launch cutover runs")
            try f.live.queue.close()
            if let step {
                XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000, afterStep: {
                    if $0 == step { throw ArchiveRestoreError.changed }
                }))
            }
            XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000), label)

            let storage = try RecapStorage(root: f.root)
            defer { try? storage.database.queue.close() }
            let repository = try TranscriptRepository(storage: storage)
            // Launch order: import recovery, then registration.
            _ = try OutsideAudioPlacement(repository: repository, temporaryRoot: f.root.appendingPathComponent("tmp", isDirectory: true)).recover()
            try storage.registerAudioFiles(in: repository)
            let imports = try storage.database.restoreRead { try Row.fetchAll($0, sql: "SELECT uid,kind,state FROM outside_import ORDER BY kind") }
            XCTAssertEqual(imports.map { [$0["uid"] as String, $0["kind"] as String, $0["state"] as String] },
                           [[audioUID, "audio", "ready"], [pasted.uid, "text", "ready"]], label)
            // The pasted text is still the import's transcript, and processing is told it was added.
            let text = try storage.database.restoreRead { try String.fetchAll($0, sql: "SELECT c.text FROM transcript_chunk c JOIN segment s ON s.id=c.segment_id JOIN outside_import i ON i.id=s.import_id WHERE i.uid=? ORDER BY c.start_time", arguments: [pasted.uid]) }
            XCTAssertEqual(text.count, 2, label)
            XCTAssertTrue(text.first?.contains("garden forms") == true, label)
            XCTAssertEqual(try storage.database.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcript_change c JOIN segment s ON s.id=c.segment_id JOIN outside_import i ON i.id=s.import_id WHERE i.uid=? AND c.kind='added'", arguments: [pasted.uid]) }, 1, label)
            XCTAssertEqual(try storage.database.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM owner_action WHERE uid=?", arguments: ["import-" + pasted.uid]) }, 1, label)
            // The audio import is back in the live tree, on one segment of its import, to be transcribed again.
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(audioPath).path), label)
            let audioSegments = try storage.database.restoreRead { try String.fetchAll($0, sql: "SELECT s.audio_path FROM segment s JOIN outside_import i ON i.id=s.import_id WHERE i.uid=?", arguments: [audioUID]) }
            XCTAssertEqual(audioSegments, [audioPath], label)
            XCTAssertTrue(try repository.hasPendingAudio(), label)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try Self.beforeRestore(f.root).appendingPathComponent("external/" + audioUID).path), label)
            // The backup's own data is still there.
            XCTAssertEqual(try storage.database.restoreRead { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk WHERE segment_id=42") }, ["A transcript from the old phone"], label)
        }
    }
    /// The one folder a cutover moved the old audio tree into.
    static func beforeRestore(_ root: URL) throws -> URL {
        let parent = root.appendingPathComponent("audio-before-restore", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        XCTAssertEqual(names.count, 1)
        return parent.appendingPathComponent(names.first ?? "", isDirectory: true)
    }
    func testCutoverRefusesWrongAccountOrTamperedStage() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot(); await f.restore(); try f.live.queue.close()
        XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: nil, now: 1_800_000_000_000))
        try ArchiveFiles.write(Data("changed".utf8), to: f.driver.staged)
        XCTAssertThrowsError(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000))
    }
    func testReinstallUsesSavedSessionAndServerStateEvenWhenOriginalSignInCreatedAccount() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot()
        let proof = A8ProofHTTP(f.remote); proof.fresh = true
        let saved = AccountSession(token: "survived-reinstall", accountID: "account", appleUser: "apple", created: true)
        let apple = FakeAccountApple(), signIn = FakeAccountTransport()
        f.session = saved
        let model = try f.coordinator(saved: saved, remote: signIn, apple: apple, proof: proof)
        XCTAssertEqual(model.step, .restoreRequired)
        await model.resumeSavedAccount()
        XCTAssertTrue(f.remote.requests.contains { $0.url!.path == "/v1/me" })
        XCTAssertEqual(model.step, .restoreRequired)
        await model.restoreAccount(anchor: UIWindow())
        // Must-pass: a reinstall restore finishes in this launch. Recap shows the restored recaps
        // from the open database without needing a relaunch.
        XCTAssertEqual(model.restore?.phase, .installed, model.restore?.failure ?? "")
        XCTAssertEqual(model.step, .ready, model.message ?? "")
        XCTAssertEqual(try f.live.restoreRead { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk") }, "A transcript from the old phone")
        XCTAssertEqual(try f.live.restoreRead { try String.fetchOne($0, sql: "SELECT account_id FROM profile") }, "account")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/pending").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.driver.staged.path))
        XCTAssertFalse(model.restoreInterrupted)
        XCTAssertEqual(apple.authorizations, 0)
        XCTAssertTrue(signIn.bodies.isEmpty)
        // Force-closed straight afterwards: the next launch finds nothing pending and opens the restored data.
        try f.live.queue.close()
        XCTAssertFalse(try ArchiveRestoreCutover.apply(root: f.root, session: saved, now: 1_800_000_000_000))
        let relaunched = try RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path)
        defer { try? relaunched.queue.close() }
        XCTAssertEqual(try relaunched.restoreRead { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk") }, "A transcript from the old phone")
    }
    /// Must-pass: a force-close at any point of the in-place install loses nothing. The next launch
    /// either finds the restore already in place or installs the staged copy itself.
    func testInPlaceRestoreInterruptedAtEveryStepFinishesAtNextLaunch() async throws {
        for step in ["checked", "copied", "marker"] {
            let f = try Fixture(); defer { f.close() }
            try f.snapshot(); try f.journal(id: 1); await f.restore()
            XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
            XCTAssertThrowsError(try ArchiveRestoreCutover.installInPlace(root: f.root, live: f.live, session: f.session, now: 1_800_000_000_000, afterStep: {
                if $0 == step { throw ArchiveRestoreError.changed }
            }), step)
            try f.live.queue.close()
            _ = try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/pending").path), step)
            let relaunched = try RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path)
            defer { try? relaunched.queue.close() }
            try relaunched.restoreRead { db in
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk"), "A transcript from the old phone", step)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM item"), "Restored owner item", step)
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT account_id FROM profile"), "account", step)
                XCTAssertNotNil(try Int64.fetchOne(db, sql: "SELECT recovery_verified_at FROM profile"), step)
            }
        }
    }

    func testNewcomerMarkerDoesNotCountAsAudioDuringInPlaceRestore() async throws {
        let f = try Fixture(markNewcomer: true); defer { f.close() }
        XCTAssertTrue(RecapStorage.hasNewcomerMarker(f.root))
        try f.snapshot()
        await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        XCTAssertTrue(try ArchiveRestoreCutover.installInPlace(root: f.root, live: f.live, session: f.session))
        let transcript = try await f.live.queue.read { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk") }
        XCTAssertEqual(transcript, "A transcript from the old phone")
    }

    /// A snapshot from before database-backed Rules has no rule tables. Installing that real snapshot file must
    /// repopulate the migrated empty table from the downgrade-safe defaults copy in the same launch.
    func testInPlaceRestoreFromPreRulesSnapshotBringsRulesBack() async throws {
        let f = try Fixture(); defer { f.close() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "rules-restore-\(UUID())"))
        let rule = RecordingRule(trigger: RuleTrigger(thing: .place(.init(name: "Work", latitude: 1, longitude: 2, radius: 100)), moment: .starts),
                                 actions: [.bookmark])
        defaults.set(try JSONEncoder().encode([rule]), forKey: RecordingRuleStore.key)
        let store = RecordingRuleStore(defaults: defaults, database: f.live)
        XCTAssertEqual(store.rules, [rule])
        try await f.source.queue.write { db in
            try db.execute(sql: "DROP TABLE rule; DROP TABLE rule_store_state")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier IN ('rule2-backed-up-rules','rule3-durable-defaults-marker')")
        }
        try f.snapshot()
        await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let restored = expectation(description: "rules restored from defaults after file cutover")
        let observation = store.$rules.dropFirst().sink { if $0 == [rule] { restored.fulfill() } }
        defer { observation.cancel() }

        XCTAssertTrue(try ArchiveRestoreCutover.installInPlace(root: f.root, live: f.live, session: f.session))
        await fulfillment(of: [restored], timeout: 2)
        let bodies = try await f.live.queue.read { try Data.fetchAll($0, sql: "SELECT body FROM rule") }
        XCTAssertEqual(try bodies.map { try JSONDecoder().decode(RecordingRule.self, from: $0) }, [rule])
    }
    /// Must-pass: restoring on a reinstall or new phone publishes rules already stored in the snapshot,
    /// even though this install has no defaults fallback and has completed the defaults migration.
    func testInPlaceRestoreFromSnapshotBringsBackStoredRules() async throws {
        let f = try Fixture(); defer { f.close() }
        let suite = "rules-snapshot-restore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.removeObject(forKey: RecordingRuleStore.key)
        defaults.removeObject(forKey: RecordingRuleStore.legacyKey)
        let rule = RecordingRule(trigger: RuleTrigger(thing: .place(.init(name: "Gym", latitude: 3, longitude: 4, radius: 150)), moment: .starts),
                                 actions: [.bookmark])
        try await f.live.queue.write { try $0.execute(sql: "UPDATE rule_store_state SET defaults_copied=1 WHERE id=1") }
        let store = RecordingRuleStore(defaults: defaults, database: f.live)
        XCTAssertTrue(store.rules.isEmpty)
        try await f.source.queue.write { db in
            let body = try JSONEncoder().encode(rule)
            try db.execute(sql: "UPDATE rule_store_state SET defaults_copied=1 WHERE id=1")
            try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,?,?,?,0,0)",
                           arguments: [rule.id.uuidString.lowercased(), 0, true, body])
        }
        try f.snapshot()
        await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let restored = expectation(description: "snapshot rules published after file cutover")
        let observation = store.$rules.dropFirst().sink { if $0 == [rule] { restored.fulfill() } }
        defer { observation.cancel() }

        XCTAssertTrue(try ArchiveRestoreCutover.installInPlace(root: f.root, live: f.live, session: f.session))
        await fulfillment(of: [restored], timeout: 2)
        XCTAssertEqual(store.rules, [rule])

        let added = RecordingRule(trigger: rule.trigger, actions: [.stop])
        store.save(added)
        XCTAssertEqual(store.rules, [rule, added], "the refreshed store must accept edits without losing restored rules")
        let bodies = try await f.live.queue.read { try Data.fetchAll($0, sql: "SELECT body FROM rule ORDER BY position") }
        XCTAssertEqual(try bodies.map { try JSONDecoder().decode(RecordingRule.self, from: $0) }, [rule, added])
    }
    /// HANDOFF §5 low (b): the in-place install copies the database behind every open object, so a view's
    /// `AccountFlag` ("Show Tags on Rows") kept the pre-restore value until another settings write or a relaunch.
    func testInPlaceRestoreRefreshesAccountFlagsWithoutAnotherSettingsWrite() async throws {
        let f = try Fixture(); defer { f.close() }
        try await f.source.queue.write { try AccountSettings.set($0, value: false, forKey: TagRowSetting.key) }
        try f.snapshot(); await f.restore()
        XCTAssertEqual(f.driver.phase, .readyToReopen, f.driver.failure ?? "")
        let settings = try AccountSettings(database: f.live, observeChanges: true)
        let flag = AccountFlag.Flag(key: TagRowSetting.key, fallback: true, settings: settings)
        XCTAssertTrue(flag.value)
        let refreshed = expectation(description: "the flag shows the restored value")
        let observation = flag.$value.dropFirst().sink { if !$0 { refreshed.fulfill() } }
        defer { observation.cancel() }

        XCTAssertTrue(try ArchiveRestoreCutover.installInPlace(root: f.root, live: f.live, session: f.session))
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertFalse(flag.value)
    }
    /// An install with recordings of its own keeps the launch cutover, which moves its audio aside
    /// and carries recordings the backup lacks over. Nothing local changes in place.
    func testInPlaceRestoreLeavesInstallWithOwnRecordingsForLaunchCutover() async throws {
        for local in ["segment", "file"] {
            let f = try Fixture(); defer { f.close() }
            try f.snapshot(); await f.restore()
            if local == "segment" {
                try await f.live.queue.write { try $0.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(5,'audio/live/new.opuslog')") }
            } else {
                try ArchiveFiles.write(Data("new recording".utf8), to: f.root.appendingPathComponent("audio/live/keep.opuslog"))
            }
            XCTAssertFalse(f.driver.finishInPlace(), local)
            XCTAssertEqual(f.driver.phase, .readyToReopen, local)
            XCTAssertEqual(try f.live.restoreRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM profile") }, 0, local)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/pending").path), local)
            try f.live.queue.close()
            XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000), local)
        }
    }
    func testQuickStartKeepsCopiedDataChecksSameAccountAndClaimsWithFreshProof() async throws {
        let f = try Fixture(); defer { f.close() }; try f.copyIntoLive()
        let signIn = FakeAccountTransport(); signIn.accountID = "account"; signIn.created = false
        let proof = A8ProofHTTP(f.remote), apple = FakeAccountApple()
        let model = try f.coordinator(remote: signIn, apple: apple, proof: proof)
        XCTAssertTrue(model.transferRequired)
        XCTAssertNil(try f.keys.readProfileID())
        await model.signIn(anchor: UIWindow())
        XCTAssertEqual(model.step, .restoreRequired)
        // The server demands fresh proof once the sign-in's five-minute window has passed.
        await model.restoreAccount(anchor: UIWindow())
        XCTAssertEqual(model.step, .ready, model.message ?? "")
        XCTAssertFalse(model.transferRequired)
        XCTAssertEqual(try f.keys.readProfileID(), f.master.profileID)
        XCTAssertEqual(try f.live.restoreRead { try String.fetchOne($0, sql: "SELECT text FROM transcript_chunk") }, "A transcript from the old phone")
        XCTAssertEqual(try f.live.restoreRead { try String.fetchOne($0, sql: "SELECT audio_path FROM segment") }, "audio/live/old.opuslog")
        XCTAssertEqual(apple.authorizations, 2, "One sign-in, one fresh proof")
        XCTAssertTrue(proof.requests.contains { $0.url!.path == "/v1/me/proof/apple" })
        XCTAssertFalse(f.remote.requests.contains { $0.url!.query?.contains("prefix=db/") == true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("archive/restore/pending").path))
    }
    func testQuickStartWrongAccountCannotClaimOrChangeProfile() async throws {
        let f = try Fixture(); defer { f.close() }; try f.copyIntoLive()
        let proof = A8ProofHTTP(f.remote), signIn = FakeAccountTransport(); signIn.accountID = "different"; signIn.created = false
        let model = try f.coordinator(remote: signIn, proof: proof)
        await model.signIn(anchor: UIWindow())
        XCTAssertNil(model.session)
        XCTAssertEqual(try f.live.restoreRead { try String.fetchOne($0, sql: "SELECT account_id FROM profile") }, "account")
        XCTAssertTrue(proof.requests.isEmpty)
    }
    func testWriterCanBeTakenBackAfterPostClaimFailure() async throws {
        let f = try Fixture(); defer { f.close() }; try f.snapshot()
        f.driver.beforePending = { throw ArchiveRestoreError.changed }
        await f.restore(); XCTAssertEqual(f.driver.phase, .failed); XCTAssertTrue(f.remote.writer)
        let proof = A8ProofHTTP(f.remote), oldPhoneApple = FakeAccountApple()
        // The A4 Settings action always obtains new proof, even if a prior claim existed.
        let model = try f.coordinator(saved: f.session, apple: oldPhoneApple, proof: proof)
        await model.claimArchiveWriter()
        XCTAssertEqual(oldPhoneApple.authorizations, 1)
        XCTAssertTrue(proof.requests.contains { $0.url!.path == "/v1/me/writer" })
    }
    func testRestoreScreensRenderFoldedUnfoldedAndLargestText() async throws {
        LiveAccessibility.enable()
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V15-shots/A8A-shots")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var captures: [UIImage] = []
        for state in ["start", "transfer", "failed", "ready"] {
            let f = try Fixture(); defer { f.close() }
            if state == "transfer" { try f.copyIntoLive() }
            let model = try f.coordinator(saved: state == "transfer" ? nil : f.session, proof: A8ProofHTTP(f.remote))
            if state == "ready" { try f.snapshot(); await f.restore() }
            if state == "failed" { f.driver.beforeClaim = { throw ArchiveRestoreError.changed }; await f.restore() }
            for (pose,size) in [("folded",CGSize(width:466,height:678)),("unfolded",CGSize(width:951,height:669))] {
                for (name,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                    let old = scene.windows.first { $0.isKeyWindow }
                    let window = UIWindow(windowScene:scene); window.frame = CGRect(origin:.zero,size:size)
                    let view = AccountRestoreView(account:model,restore:f.driver).environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark)
                    let host = UIHostingController(rootView:view.frame(width:size.width,height:size.height)); host.safeAreaRegions = []
                    window.rootViewController = host; window.overrideUserInterfaceStyle = .dark; window.makeKeyAndVisible()
                    defer { window.isHidden = true; window.rootViewController = nil; old?.makeKey() }
                    host.view.frame = CGRect(origin:.zero,size:size); host.view.layoutIfNeeded()
                    try await Task.sleep(for:.milliseconds(100))
                    let nodes = LiveAccessibility.elements(in:host.view)
                    XCTAssertTrue(nodes.contains { $0.label.contains(state == "transfer" ? "Use this iPhone for Recap" : "Bringing back your recaps") })
                    let label = "\(state)-\(pose)-\(name)"
                    func capture(_ label: String) throws {
                        let image = UIGraphicsImageRenderer(size:size).image { _ in host.view.drawHierarchy(in:host.view.bounds,afterScreenUpdates:true) }
                        try XCTUnwrap(image.pngData()).write(to:directory.appendingPathComponent(label+".png")); captures.append(image)
                        try JSONSerialization.data(withJSONObject:LiveAccessibility.elements(in:host.view).map { ["label":$0.label] },options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent(label+".json"))
                    }
                    try capture(label)
                    func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
                    for scroll in scrolls(host.view) where scroll.contentSize.height > scroll.bounds.height {
                        scroll.setContentOffset(CGPoint(x:0,y:max(0,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)),animated:false)
                    }
                    try await Task.sleep(for:.milliseconds(100))
                    if state != "ready" {
                        XCTAssertTrue(LiveAccessibility.elements(in:host.view).contains { $0.label == (state == "transfer" ? "Use This iPhone" : "Bring Back My Recaps") })
                    }
                    if type == .accessibility5 { try capture(label+"-bottom") }
                }
            }
        }
        let width:CGFloat = 320, height:CGFloat = 500
        let sheet = UIGraphicsImageRenderer(size:CGSize(width:width*6,height:height*CGFloat((captures.count+5)/6))).image { _ in
            for (index,image) in captures.enumerated() {
                let scale = min(width/image.size.width,height/image.size.height)
                image.draw(in:CGRect(x:CGFloat(index%6)*width,y:CGFloat(index/6)*height,width:image.size.width*scale,height:image.size.height*scale))
            }
        }
        try XCTUnwrap(sheet.pngData()).write(to:directory.appendingPathComponent("contact.png"))
    }
}

private extension RecapDatabase {
    func restoreRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func restoreWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }
}

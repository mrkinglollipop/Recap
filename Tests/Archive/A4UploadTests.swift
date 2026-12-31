import XCTest
import GRDB
import SwiftUI
import UIKit
@testable import Recap

/// A file-backed fake of the checked-in Python wire. It does no networking.
@MainActor final class A4LinodeHTTP: ArchiveHTTPTransport {
    let events: AsyncStream<BackendEvent>
    private let continuation: AsyncStream<BackendEvent>.Continuation
    var onEvent: (@MainActor (BackendEvent) -> Void)?
    var requests: [URLRequest] = []
    var objects: [String: Data] = [:]
    var epoch = "epoch-one", writer = true, signedOut = false
    var notices: [[String: Any]] = []
    var uploadError: Error?
    var headError: Error?
    var afterUpload: (() -> Void)?
    var beforeState: (() -> Void)?
    var uploads = 0
    var keys: [String: UInt8] = [:]
    var superseded: Set<String> = []
    var operations: [String] = []
    var serverClock: (() -> Int64)?
    var stored: [String: (at: Int64, anchor: Bool)] = [:]
    var enforceLocks = false
    var refuseDeletes = false
    var refusedLocks: [String] = []
    var pageSize = 1000
    init() { var c: AsyncStream<BackendEvent>.Continuation!; events = AsyncStream { c = $0 }; continuation = c }
    func emit(_ event: BackendEvent) { continuation.yield(event); onEvent?(event) }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let path = request.url!.path, method = request.httpMethod!
        var code = 200, data = Data(), headers: [String: String] = [:]
        func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
        if signedOut { code = 401; data = try json(["error": "signed-out"]) }
        else if path == "/v1/me" {
            beforeState?()
            data = try json(["accountId": "account", "epoch": epoch, "writer": writer, "events": notices])
        } else if path == "/v1/me/events/ack" {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Int64]
            notices.removeAll { ($0["id"] as! Int64) <= body["upTo"]! }; code = 204
        } else if path == "/v1/me/writer" { writer = true; code = 204 }
        else if path == "/v1/me/keys", method == "GET" {
            let entries: [[String: Any]] = keys.map { ["keyId": $0.key, "ordinal": Int($0.value), "registeredAt": Int64(1), "anchored": true, "superseded": superseded.contains($0.key)] }
            let current: Any = keys.filter { !superseded.contains($0.key) }.max { $0.value < $1.value }?.key as Any? ?? NSNull()
            data = try json(["keys": entries, "current": current, "objects": []])
        } else if path == "/v1/me/keys", method == "POST" {
            let body = try JSONDecoder().decode(A4Registration.self, from: request.httpBody!)
            operations.append("key-\(body.ordinal)"); keys[body.keyId] = body.ordinal
            data = try json(["result": "adopted", "keyId": body.keyId, "ordinal": body.ordinal])
        } else if path == "/v1/objects" {
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let prefix = query.first { $0.name == "prefix" }!.value!, after = query.first { $0.name == "after" }?.value
            let desc = query.first { $0.name == "order" }!.value == "desc"
            let names = objects.keys.filter { $0.hasPrefix(prefix) && (after == nil || (desc ? $0 < after! : $0 > after!)) }.sorted { desc ? $0 > $1 : $0 < $1 }
            let page = Array(names.prefix(pageSize))
            data = try json(["items": page.map { ["key": $0, "size": objects[$0]!.count, "sha256": RecapAccountTransport.metaDigest(objects[$0]!)] }, "next": names.count > page.count ? page.last! as Any : NSNull()])
        } else if path.hasPrefix("/v1/objects/") {
            let key = String(path.dropFirst("/v1/objects/".count)); operations.append(method + " " + key)
            if method == "PUT" {
                if !writer { code = 409; data = try json(["error": "not-writer"]) }
                else if objects[key] != nil { code = 412 }
                else { objects[key] = request.httpBody; code = 201 }
            } else if method == "DELETE" {
                if !writer { code = 409; data = try json(["error": "not-writer"]) }
                else if !key.hasPrefix("db/") { code = 409; data = try json(["error": "locked"]) }
                else if enforceLocks && !canDelete(key) || refuseDeletes {
                    refusedLocks.append(key); code = 409; data = try json(["error": "locked"])
                }
                else { objects.removeValue(forKey: key); code = 204 }
            } else if let bytes = objects[key] {
                if method == "HEAD", let headError { throw headError }
                headers = ["Content-Length": String(bytes.count), "X-Recap-SHA256": RecapAccountTransport.metaDigest(bytes)]
                if method == "GET" { data = bytes }
            } else { code = 404 }
        } else { throw ArchiveBackendError.response }
        if let time = serverClock?() {
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            headers["Date"] = formatter.string(from: Date(timeIntervalSince1970: Double(time) / 1000))
        }
        return (data, HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!)
    }
    func canDelete(_ key: String) -> Bool {
        guard let value = stored[key], let time = serverClock?() else { return false }
        if value.anchor { return time >= value.at + 35 * SnapshotBackup.day }
        return time >= value.at + 2 * SnapshotBackup.day && stored.contains { objects[$0.key] != nil && $0.value.at > value.at }
    }
    private struct A4Registration: Decodable { let keyId: String; let ordinal: UInt8; let held: Bool }
    func upload(_ request: URLRequest, file: URL, objectKey: String) async throws -> String {
        requests.append(request); uploads += 1
        if let uploadError { throw uploadError }
        guard writer else { throw ArchiveBackendError.refused(409, "not-writer") }
        guard !signedOut else { throw ArchiveBackendError.refused(401, "signed-out") }
        operations.append("UPLOAD " + objectKey)
        if objects[objectKey] == nil {
            objects[objectKey] = try Data(contentsOf: file)
            if let time = serverClock?(), objectKey.hasPrefix("db/") {
                let anchor = !stored.contains { objects[$0.key] != nil && $0.value.anchor && $0.value.at / SnapshotBackup.day == time / SnapshotBackup.day }
                stored[objectKey] = (time, anchor)
            }
        }
        afterUpload?()
        return String(uploads)
    }
    func reconcile(_ rows: [ArchiveObjectRow], authorization: String?) async {
        for row in rows where row.state == "uploading" { emit(.init(objectKey: row.objectKey, error: nil)) }
    }
}
@MainActor final class A4UploadTests: XCTestCase {
    @MainActor final class Fixture {
        let root: URL; let db: RecapDatabase; let remote = A4LinodeHTTP()
        let master: ArchiveMasterKey; let stored: StoredAccountKey
        var clock: Int64 = 1_800_000_000_000
        var session: AccountSession? = AccountSession(token: "fixture", accountID: "account", appleUser: "apple", created: true)
        var adopted = true
        var extraKeys: [StoredAccountKey] = []
        var queue: ArchiveUploadQueue!
        var backend: LinodeArchiveBackend!
        init(onStatement: ((String) -> Void)? = nil) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            db = try RecapDatabase(path: root.appendingPathComponent("fixture.sqlite").path, onStatement: onStatement)
            let bytes = Data(repeating: 7, count: 32), profile = String(repeating: "a", count: 32)
            master = try ArchiveMasterKey(keyData: bytes, profileID: profile)
            stored = StoredAccountKey(accountID: "account", keyID: String(repeating: "b", count: 32), ordinal: 1, bytes: bytes)
            try db.queue.write { db in
                try db.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,account_id,account_key_id,account_key_check) VALUES(1,?,'Mark','Cyan',0,'account',?,?)", arguments: [profile, stored.keyID, master.keyCheck])
            }
            try reopen()
        }
        func reopen(snapshots: Bool = false, audio: (any ArchiveBackend)? = nil) throws {
            backend = LinodeArchiveBackend(baseURL: URL(string: "https://example.invalid")!, http: remote, session: { [weak self] in self?.session })
            var backends: [StoreKind: any ArchiveBackend] = [.linode: backend!]
            if let audio { backends[audio.kind] = audio }
            queue = try ArchiveUploadQueue(database: db, root: root, router: ArchiveRouter(backends: backends), linode: backend,
                keyTransport: RecapAccountTransport(baseURL: URL(string: "https://example.invalid")!, http: remote), currentSession: { [weak self] in self?.session },
                identity: { [weak self] in guard let self, self.adopted, let session = self.session else { return nil }; return ArchiveUploadIdentity(session: session, master: self.master, registryID: self.stored.keyID, heldKeys: [self.stored] + self.extraKeys) }, scheduledSnapshots: snapshots, now: { [weak self] in self?.clock ?? 0 })
            remote.onEvent = { [weak queue] event in queue?.receive(event) }
        }
        func action(_ id: Int64 = 1, payload: String = "{\"text\":\"before sign in\"}", uploaded: Int64? = nil) throws {
            try db.queue.write { try $0.execute(sql: "INSERT INTO owner_action(id,uid,kind,at,payload,uploaded_at) VALUES(?,?,'made-rename',?,?,?)", arguments: [id, "action-\(id)", clock - 100_000 + id, payload, uploaded]) }
        }
        func value<T: DatabaseValueConvertible>(_ sql: String) throws -> T? { try db.queue.read { try T.fetchOne($0, sql: sql) } }
        deinit { try? db.queue.close(); try? FileManager.default.removeItem(at: root) }
    }
    func testBackfillsPreSignInHistoryAndCommitsOnlyAfterHEAD() async throws {
        let f = try Fixture(); f.session = nil; try f.action(); try f.action(2)
        await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 0)
        XCTAssertNil(try f.value("SELECT uploaded_at FROM owner_action WHERE id=1") as Int64?)
        f.session = .init(token: "fixture", accountID: "account", appleUser: "apple", created: true)
        await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 1)
        let row = try XCTUnwrap(f.queue.rows().first)
        XCTAssertEqual(row.state, "uploading"); XCTAssertEqual(row.store, .linode)
        XCTAssertNil(try f.queue.protectedThrough())
        let plain = try ArchiveCrypto.open(XCTUnwrap(f.remote.objects[row.objectKey]), objectKey: row.objectKey, masterKey: f.master)
        XCTAssertTrue(String(decoding: plain, as: UTF8.self).contains("before sign in"))
        XCTAssertEqual(plain.split(separator: 10).count, 2)
        await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "verified")
        XCTAssertEqual(try f.queue.protectedThrough(), f.clock - 100_000 + 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.file(row).path))
    }
    func testAdoptionAndWriterAreBothRequired() async throws {
        let f = try Fixture(); try f.action(); f.adopted = false
        await f.queue.tick(); XCTAssertEqual(f.remote.requests.count, 0)
        f.adopted = true; f.remote.writer = false
        await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 0); XCTAssertEqual(f.queue.progress.status, .notWriter)
        XCTAssertEqual(try f.queue.rows().count, 0)
        XCTAssertNotNil(try f.value("SELECT writer_lost_at FROM profile") as Int64?)
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path == "/v1/me/writer" })
    }
    func testNotWriterDuringPUTPausesWithoutFailingOrClaiming() async throws {
        let f = try Fixture(); try f.action(); f.remote.uploadError = ArchiveBackendError.refused(409, "not-writer")
        await f.queue.tick()
        XCTAssertEqual(f.queue.progress.status, .notWriter)
        XCTAssertEqual(try f.queue.rows()[0].state, "staged")
        XCTAssertNil(try f.queue.protectedThrough())
        f.remote.uploadError = nil; f.remote.writer = false; f.clock += 60_000
        await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 1)
        f.remote.writer = true; await f.queue.tick(); await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "verified")
    }
    func test507QuotaAndDiskLowKeepRetryableBytesAndBackoff() async throws {
        for error in ["quota", "disk-low"] {
            let f = try Fixture(); try f.action(); f.remote.uploadError = ArchiveBackendError.refused(507, error)
            await f.queue.tick(); let row = try XCTUnwrap(f.queue.rows().first)
            XCTAssertEqual(row.state, "staged"); XCTAssertEqual(row.attempts, 1)
            XCTAssertEqual(row.nextAttempt, f.clock + 60_000); XCTAssertEqual(f.queue.progress.status, .full)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.queue.file(row).path))
            f.remote.uploadError = nil; await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 1); XCTAssertEqual(f.queue.progress.status, .full)
            f.clock += 60_000; await f.queue.tick(); await f.queue.tick()
            XCTAssertEqual(try f.queue.rows()[0].state, "verified")
        }
    }
    func testSessionEndingPausesAndPreservesEverything() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick()
        f.queue.sessionEnded = { ending in if ending == f.session { f.session = nil } }
        f.remote.signedOut = true; await f.queue.tick()
        XCTAssertNil(f.session); XCTAssertEqual(f.queue.progress.status, .signedOut)
        XCTAssertEqual(try f.value("SELECT count(*) FROM owner_action") as Int?, 1)
        XCTAssertNil(try f.queue.protectedThrough())
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.queue.file(try f.queue.rows()[0]).path))
    }
    func testSessionChangesWhileStateIsAwaitedCannotUploadOrApplyOldEpoch() async throws {
        let f = try Fixture(); try f.action(); f.remote.beforeState = { f.session = nil }
        await f.queue.tick()
        XCTAssertEqual(f.remote.uploads, 0)
        XCTAssertNil(try f.value("SELECT server_epoch FROM profile") as String?)
    }
    func testSessionEndingAfterUploadDoesNotAcknowledgeUntilReSignIn() async throws {
        let f = try Fixture(); try f.action(); f.remote.afterUpload = { f.session = nil }
        await f.queue.tick(); XCTAssertNil(try f.queue.protectedThrough())
        f.remote.afterUpload = nil; f.session = .init(token: "again", accountID: "account", appleUser: "apple", created: false)
        try f.reopen(); await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "verified"); XCTAssertEqual(f.remote.uploads, 1)
    }
    func testCrashBetweenUploadAndJournalCommitReconcilesWithoutAnotherPUT() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick()
        f.queue.beforeJournalCommit = { throw ArchiveBackendError.unavailable }
        await f.queue.tick()
        XCTAssertNil(try f.queue.protectedThrough()); XCTAssertNotEqual(try f.queue.rows()[0].state, "verified")
        try f.reopen(); f.clock += 60_000; await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "verified"); XCTAssertEqual(f.remote.uploads, 1)
        XCTAssertNotNil(try f.queue.protectedThrough())
    }
    func testLostUploadAndMissingOutboxRestageWithoutLosingJournal() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick()
        let row = try f.queue.rows()[0]; f.remote.objects.removeValue(forKey: row.objectKey)
        try FileManager.default.removeItem(at: f.queue.file(row)); try f.reopen()
        await f.queue.tick(); await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "verified"); XCTAssertEqual(f.remote.uploads, 2)
    }
    func test412UsesDigestAndNeverAcknowledgesMismatchingBytes() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick()
        let row = try f.queue.rows()[0]; f.remote.objects[row.objectKey] = Data("wrong but present".utf8)
        await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "failed"); XCTAssertNil(try f.queue.protectedThrough())
    }
    /// A journal whose server bytes mismatch used to stay `failed` and block every later journal (Forget receipts
    /// included) with no retry. Its actions now go up again under a new key, with the ones recorded since.
    func testMismatchedJournalGoesUpAgainUnderANewKeyAndNoLongerBlocksLaterActions() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick()
        let failed = try f.queue.rows()[0]; f.remote.objects[failed.objectKey] = Data("wrong but present".utf8)
        await f.queue.tick()
        XCTAssertEqual(try f.queue.rows()[0].state, "failed"); XCTAssertEqual(f.queue.progress.status, .verificationFailed)
        try f.action(2) // Recorded after the failure, as a Forget receipt would be.
        f.clock += 60_000; await f.queue.tick(); await f.queue.tick()
        let journals = try f.queue.rows("kind='journal'")
        XCTAssertEqual(journals.map(\.state), ["failed", "verified"])
        XCTAssertNotEqual(journals[1].objectKey, failed.objectKey, "never the key the server holds other bytes for")
        XCTAssertEqual(journals[1].first, 1); XCTAssertEqual(journals[1].last, 2)
        let left: Int? = try f.value("SELECT count(*) FROM owner_action WHERE uploaded_at IS NULL"); XCTAssertEqual(left, 0)
        XCTAssertEqual(f.queue.progress.status, .verificationFailed, "the server still holds the mismatched object, so the owner still hears")
    }
    func testJournalOrderAndContiguousBoundaryAcrossFailedFirstObject() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick(); try f.action(2)
        f.remote.headError = URLError(.notConnectedToInternet)
        await f.queue.tick(); XCTAssertEqual(try f.queue.rows().count, 1); XCTAssertNil(try f.queue.protectedThrough())
        f.remote.headError = nil; f.clock += 60_000; await f.queue.tick()
        XCTAssertEqual(try f.queue.rows().count, 2); XCTAssertEqual(f.remote.uploads, 2)
        XCTAssertEqual(try f.queue.protectedThrough(), f.clock - 160_000 + 1)
        await f.queue.tick(); XCTAssertEqual(try f.queue.rows().map(\.state), ["verified", "verified"])
    }
    func testForgetRestagesUnsentJournalFromBlankedRows() async throws {
        let f = try Fixture(); try f.action(); f.remote.uploadError = URLError(.notConnectedToInternet)
        await f.queue.tick(); let row = try f.queue.rows()[0]
        try f.queue.write { db in
            try db.execute(sql: "UPDATE owner_action SET payload='{}'"); try db.execute(sql: "UPDATE forget_clock SET value=value+1")
        }
        f.remote.uploadError = nil; f.clock += 60_000; await f.queue.tick(); await f.queue.tick()
        let plain = try ArchiveCrypto.open(XCTUnwrap(f.remote.objects[row.objectKey]), objectKey: row.objectKey, masterKey: f.master)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("before sign in"))
        XCTAssertEqual(try f.queue.rows()[0].state, "verified")
    }
    func testJournalIgnoresCellularAndLowDataRestrictions() async throws {
        let f = try Fixture(); try f.action()
        f.queue.policy = .init(connected: true, wifi: false, constrained: true, lowPower: true, batteryLow: true, pluggedIn: false)
        await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 1)
        let put = try XCTUnwrap(f.remote.requests.last { $0.httpMethod == "PUT" })
        XCTAssertTrue(put.allowsCellularAccess); XCTAssertTrue(put.allowsConstrainedNetworkAccess)
        XCTAssertFalse(f.queue.policy.permits(kind: "db", cellular: true))
    }
    func testEpochReseedIsOrderedAndDurableThroughSnapshotVerification() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick(); await f.queue.tick()
        let old = try f.queue.rows()[0]; f.remote.objects.removeValue(forKey: old.objectKey)
        try f.queue.write { try $0.execute(sql: "UPDATE owner_action SET payload='{}'") }
        f.remote.epoch = "epoch-two"; f.remote.operations.removeAll()
        await f.queue.tick()
        XCTAssertEqual(f.queue.progress.phase, 3)
        XCTAssertNil(try f.value("SELECT recode_prompt_at FROM profile") as Int64?)
        let operations = f.remote.operations
        let reg = try XCTUnwrap(operations.firstIndex(of: "key-1"))
        let meta = try XCTUnwrap(operations.firstIndex(of: "PUT meta/profile.rcp"))
        let head = try XCTUnwrap(operations.firstIndex(of: "HEAD " + old.objectKey))
        let journal = try XCTUnwrap(operations.firstIndex(of: "UPLOAD " + old.objectKey))
        XCTAssertTrue(reg < meta && meta < head && head < journal)
        try f.reopen(); await f.queue.tick()
        XCTAssertEqual(f.queue.progress.phase, 4)
        XCTAssertNil(try f.value("SELECT recode_prompt_at FROM profile") as Int64?)
        await f.queue.tick(); await f.queue.tick()
        XCTAssertNil(f.queue.progress.reseedEpoch)
        XCTAssertEqual(try f.value("SELECT server_epoch FROM profile") as String?, "epoch-two")
        XCTAssertNotNil(try f.value("SELECT recode_prompt_at FROM profile") as Int64?)
        XCTAssertEqual(try f.queue.rows().map(\.state), ["verified", "verified"])
        let uploadedJournal = try ArchiveCrypto.open(XCTUnwrap(f.remote.objects[old.objectKey]), objectKey: old.objectKey, masterKey: f.master)
        XCTAssertFalse(String(decoding: uploadedJournal, as: UTF8.self).contains("before sign in"))
    }
    func testSecondEpochDuringReseedRestartsAtKeys() async throws {
        let f = try Fixture(); await f.queue.tick(); f.remote.epoch = "epoch-two"
        f.remote.headError = URLError(.notConnectedToInternet)
        await f.queue.tick(); XCTAssertEqual(f.queue.progress.reseedEpoch, "epoch-two")
        f.remote.headError = nil; f.remote.epoch = "epoch-three"; f.remote.operations.removeAll()
        await f.queue.tick()
        XCTAssertEqual(f.remote.operations.first, "key-1"); XCTAssertEqual(f.queue.progress.reseedEpoch, "epoch-three")
    }
    func testEventsPersistUntilExplicitAcknowledgement() async throws {
        let f = try Fixture()
        f.remote.notices = [["id": Int64(1), "kind": "writer-claimed", "at": f.clock, "deviceLabel": "iPhone", "method": NSNull()]]
        await f.queue.tick(); await f.queue.tick(); XCTAssertEqual(f.queue.progress.notices.count, 1)
        try f.reopen(); XCTAssertEqual(f.queue.progress.notices.count, 1)
        XCTAssertFalse(f.remote.requests.contains { $0.url!.path.hasSuffix("events/ack") })
        try await f.queue.acknowledgeNotices(); XCTAssertTrue(f.queue.progress.notices.isEmpty)
        XCTAssertEqual(try f.value("SELECT events_seen FROM profile") as Int64?, 1)
    }
    func testForgetAfterStageBeforeSendNeverUploadsStaleText() async throws {
        let f = try Fixture(); try f.action()
        f.queue.beforeSend = {
            try f.queue.write { db in
                try db.execute(sql: "UPDATE owner_action SET payload='{}'")
                try db.execute(sql: "UPDATE forget_clock SET value=value+1")
            }
        }
        await f.queue.tick(); XCTAssertEqual(f.remote.uploads, 0)
        XCTAssertEqual(try f.queue.rows()[0].state, "pending")
        f.queue.beforeSend = {}; await f.queue.tick(); await f.queue.tick()
        let row = try f.queue.rows()[0]
        let plain = try ArchiveCrypto.open(XCTUnwrap(f.remote.objects[row.objectKey]), objectKey: row.objectKey, masterKey: f.master)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("before sign in"))
        XCTAssertEqual(row.state, "verified")
    }
    func testSupersededUnanchoredCopyDoesNotBlockAdoptedKeyReseed() async throws {
        let f = try Fixture(); await f.queue.tick()
        let lost = StoredAccountKey(accountID: "account", keyID: String(repeating: "c", count: 32), ordinal: 2, bytes: Data(repeating: 8, count: 32))
        f.extraKeys = [lost]; f.remote.keys[lost.keyID] = lost.ordinal; f.remote.superseded.insert(lost.keyID)
        f.remote.epoch = "epoch-two"; await f.queue.tick()
        XCTAssertEqual(f.queue.progress.phase, 4)
        XCTAssertFalse(f.remote.operations.contains("key-2"))
        XCTAssertFalse(f.remote.operations.contains("PUT meta/keycheck-2.rcp"))
        await f.queue.tick(); await f.queue.tick()
        XCTAssertNil(f.queue.progress.reseedEpoch)
    }
    func testReseedRestoresEveryHeldOrdinalAndSealedStoreBeforeObjectHEADs() async throws {
        let f = try Fixture(); try f.action(); await f.queue.tick(); await f.queue.tick()
        let old = try f.queue.rows()[0]
        let extra = StoredAccountKey(accountID: "account", keyID: String(repeating: "d", count: 32), ordinal: 2, bytes: Data(repeating: 9, count: 32))
        f.extraKeys = [extra]
        try f.queue.write { try $0.execute(sql: "UPDATE profile SET audio_store='r2',archive_endpoint='https://example.invalid',archive_bucket='audio-only'") }
        f.remote.epoch = "epoch-two"; f.remote.operations.removeAll(); await f.queue.tick()
        let ops = f.remote.operations
        XCTAssertTrue(ops.contains("key-1")); XCTAssertTrue(ops.contains("key-2"))
        XCTAssertTrue(ops.contains("PUT meta/profile.rcp")); XCTAssertTrue(ops.contains("PUT meta/keycheck-2.rcp"))
        let store = try XCTUnwrap(f.remote.objects.keys.first { $0.hasPrefix("meta/stores/") })
        let plain = try ArchiveCrypto.open(XCTUnwrap(f.remote.objects[store]), objectKey: store, masterKey: f.master)
        let json = try JSONSerialization.jsonObject(with: plain) as! [String: String]
        XCTAssertEqual(json["audio_store"], "r2"); XCTAssertEqual(json["archive_bucket"], "audio-only")
        XCTAssertLessThan(try XCTUnwrap(ops.firstIndex(of: "HEAD " + store)), try XCTUnwrap(ops.firstIndex(of: "HEAD " + old.objectKey)))
        XCTAssertEqual(try f.queue.rows("store IS NULL").count, 0)
        XCTAssertFalse(ops.contains { $0.hasPrefix("UPLOAD audio/") })
    }
    func testConsecutiveEpochsAtSameClockRebuildDistinctSnapshots() async throws {
        let f = try Fixture(); await f.queue.tick()
        f.remote.epoch = "epoch-two"
        await f.queue.tick(); await f.queue.tick(); await f.queue.tick()
        XCTAssertNil(f.queue.progress.reseedEpoch)
        let first = try XCTUnwrap(f.queue.rows("kind='db'").first)
        f.remote.objects.removeAll(); f.remote.epoch = "epoch-three"
        await f.queue.tick(); await f.queue.tick(); await f.queue.tick()
        XCTAssertNil(f.queue.progress.reseedEpoch)
        let snapshots = try f.queue.rows("kind='db'")
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertNotEqual(snapshots[1].objectKey, first.objectKey)
        XCTAssertEqual(snapshots[1].state, "verified")
        XCTAssertEqual(try f.value("SELECT server_epoch FROM profile") as String?, "epoch-three")
    }
    func testRouterPinsEveryKindAndRefusesUnchosenAudio() throws {
        XCTAssertEqual(try ArchiveRouter.store(kind: "journal", audioStore: "r2"), .linode)
        XCTAssertEqual(try ArchiveRouter.store(kind: "db", audioStore: "icloud"), .linode)
        XCTAssertEqual(try ArchiveRouter.store(kind: "audio", audioStore: "r2"), .r2)
        XCTAssertEqual(try ArchiveRouter.store(kind: "audio", audioStore: "icloud"), .icloud)
        XCTAssertThrowsError(try ArchiveRouter.store(kind: "audio", audioStore: nil))
        XCTAssertThrowsError(try ArchiveRouter.store(kind: "audio", audioStore: "linode"))
    }
    func testStagedOutboxAndSnapshotHaveRequiredProtectionOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Simulator returned no Data Protection attribute for either stage; strict journal and snapshot checks require a signed device.")
        #else
        let f = try Fixture(); try f.action(); await f.queue.tick()
        let journal = try f.queue.file(try f.queue.rows()[0])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: journal.path)[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        await f.queue.tick(); f.remote.epoch = "epoch-two"; await f.queue.tick(); await f.queue.tick()
        let snapshot = try XCTUnwrap(f.queue.rows("kind='db'").first)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: f.queue.file(snapshot).path)[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.queue.outbox.appendingPathComponent("snapshot.tmp.sqlite").path))
        #endif
    }
    func testHostedSessionCannotStartAnyOrdinaryArchiveRequest() async throws {
        let origin = try XCTUnwrap(URL(string: "https://cloud.example.com"))
        let session = AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "fixture-user",
                                     created: false, issuingOrigin: origin)
        let transport = A4LinodeHTTP()
        let backend = LinodeArchiveBackend(baseURL: origin, http: transport, session: { session })
        do {
            _ = try await backend.state()
            XCTFail("Hosted sign-in must not start ordinary backup.")
        } catch ArchiveBackendError.refused(401, _) { }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testLinodeWireHeadersReadListDeleteAndNoAudio() async throws {
        let f = try Fixture(), bytes = Data("fixture object".utf8), key = "journal/2026/11/12/20261112T120000Z-1-1.rcj"
        let file = f.root.appendingPathComponent("stage"); try bytes.write(to: file)
        let digest = ObjectDigest(size: Int64(bytes.count), sha256: RecapAccountTransport.metaDigest(bytes))
        _ = try await f.backend.put(objectKey: key, file: file, digest: digest, keyID: ArchiveFiles.keyID(f.stored.keyID))
        let put = try XCTUnwrap(f.remote.requests.last)
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), "*")
        XCTAssertEqual(put.value(forHTTPHeaderField: "X-Recap-Key-Id"), f.stored.keyID)
        XCTAssertEqual(put.value(forHTTPHeaderField: "X-Recap-SHA256"), digest.sha256)
        XCTAssertEqual(put.value(forHTTPHeaderField: "Content-Length"), String(bytes.count))
        let result = try await f.backend.verify(objectKey: key, expected: digest); if case .match = result {} else { XCTFail("exact HEAD") }
        let wrong = try await f.backend.verify(objectKey: key, expected: .init(size: digest.size, sha256: "wrong")); if case .mismatch = wrong {} else { XCTFail("hash required") }
        let output = f.root.appendingPathComponent("read")
        let downloaded = try await f.backend.get(objectKey: key, into: output); XCTAssertEqual(downloaded, digest)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
        let page = try await f.backend.list(prefix: "journal/", after: nil, order: .descending); XCTAssertEqual(page.items.map(\.key), [key])
        let deleted = try await f.backend.delete(objectKey: key); XCTAssertFalse(deleted)
        f.remote.writer = false
        do { _ = try await f.backend.delete(objectKey: key); XCTFail("not-writer must throw") } catch { XCTAssertEqual(error as? ArchiveBackendError, .refused(409, "not-writer")) }
        do { _ = try await f.backend.put(objectKey: "audio/forbidden", file: file, digest: digest, keyID: Data(repeating: 0, count: 16)); XCTFail("no audio on Linode") } catch { XCTAssertEqual(error as? ArchiveBackendError, .refused(422, "invalid-key")) }
    }
}

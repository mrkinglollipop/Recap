import XCTest
import GRDB
@testable import Recap

/// Control timing/offline failures around K1's existing HTTP fake; no provider/network is used.
final class ControlledMirrorHTTP: AccountHTTPTransport {
    let wire = FakeAccountHTTP()
    var error: Error?
    var before: ((URLRequest) async -> Void)?
    var attempts = 0
    var response: ((URLRequest) -> (Int, String))?
    init() { wire.responses = Array(repeating: (204, ""), count: 100) }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        attempts += 1
        await before?(request)
        if let error { throw error }
        if let response { wire.responses = [response(request)] }
        return try await wire.data(for: request)
    }
}

extension Array where Element == URLRequest {
    /// Recap, audio and profile requests. The account sets and health go on their own routes, ahead of recaps.
    var recaps: [URLRequest] { filter { !MirrorUploaderTests.accountRoutes.contains($0.url?.path ?? "") } }
    func on(_ path: String) -> [URLRequest] { filter { $0.url?.path == path } }
}

final class MirrorUploaderTests: XCTestCase {
    static let accountRoutes: Set<String> = ["/v1/mirror/account", "/v1/mirror/health"]
    static func json(_ request: URLRequest?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request?.httpBody)) as? [String: Any])
    }
    @MainActor final class Fixture {
        let local: QueueFixture
        let http: ControlledMirrorHTTP
        let defaults: UserDefaults
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-user", created: false)
        let uploader: MirrorUploader
        init(local: QueueFixture? = nil, http: ControlledMirrorHTTP = ControlledMirrorHTTP(),
             sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }, changeDelay: TimeInterval = 0.05,
             healthInterval: TimeInterval = 600, offScreenReadInterval: TimeInterval = 0, onScreenReadInterval: TimeInterval = 0,
             wholeLibraryReadInterval: TimeInterval = 0,
             exportConditions: (@MainActor () -> MirrorExportPolicy.Conditions)? = nil, defaults: UserDefaults? = nil) throws {
            self.local = try local ?? QueueFixture()
            self.defaults = defaults ?? UserDefaults(suiteName: "mcp3-" + UUID().uuidString)!
            self.http = http
            uploader = MirrorUploader(database: self.local.database, http: http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!, defaults: self.defaults, sleep: sleep,
                                      exportConditions: exportConditions ?? { MirrorUploader.liveExportConditions() },
                                      changeDelay: changeDelay, healthInterval: healthInterval, offScreenReadInterval: offScreenReadInterval,
                                      onScreenReadInterval: onScreenReadInterval, wholeLibraryReadInterval: wholeLibraryReadInterval)
        }
        func seed(_ index: Int64 = 0, processed: Bool = true) throws -> Int64 {
            let start = t0 + index * 600_000
            let id = try local.conversation([("Jane: Buy seeds",start,start+1_000)])
            if processed { try local.extract(id, extraction(title: "Garden", gist: "Spring planting", people: [("np1","Jane")], threads: [("nt1","Garden")], items: [XItem(kind: "promise", text: "Order seeds", person: "np1", thread: "nt1"), XItem(text: "Plant lavender", thread: "nt1")])) }
            return id
        }
    }
    @MainActor func eventually(_ reason: String = "worker settled", _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(reason)
    }
    @MainActor func testOrdinaryMirrorBindsAndHostedSessionCannotInheritItsConsent() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        f.uploader.setEnabled(true)
        try await eventually { f.uploader.enabled && !f.uploader.busy }

        var hosted = f.session
        hosted.issuingOrigin = URL(string: "https://cloud.example.com")
        await f.uploader.bind(hosted)
        XCTAssertFalse(f.uploader.enabled)
        let sent = f.http.attempts
        await f.uploader.requestEnable()
        XCTAssertEqual(f.http.attempts, sent)

        await f.uploader.bind(f.session)
        XCTAssertTrue(f.uploader.enabled, "Hosted sign-in must not erase the ordinary account's choice.")
    }

    @MainActor func testOffByDefaultThenUploadsOnlyAfterRealProcessingAndEditsReupload() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertFalse(f.uploader.enabled); XCTAssertEqual(f.http.attempts,0)
        f.uploader.setEnabled(true)
        let id = try f.seed(processed:false)
        await f.uploader.refresh()
        try await eventually { !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.count,0,"an unprocessed recap waits")
        try f.local.extract(id, extraction(title:"Garden",gist:"Spring",items:[XItem(kind:"promise",text:"Order seeds")]))
        try await eventually("processing must automatically upload") { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        try await f.local.database.queue.write { db in
            try db.execute(sql:"UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",arguments:["{\"title\":\"Edited garden\",\"gist\":\"New summary\"}",String(id)])
            try db.execute(sql:"UPDATE item SET text='Order lavender',owner_state='edited' WHERE conversation_id=?",arguments:[id])
        }
        try await eventually("edits must automatically upload") { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        let body = try Self.json(f.http.wire.requests.recaps.last)
        XCTAssertEqual(body["title"] as? String,"Edited garden")
        XCTAssertEqual(body["gist"] as? String,"New summary")
        XCTAssertEqual((body["follow_ups"] as? [[String:Any]])?.first?["text"] as? String,"Order lavender")
        // AGT1: every commitment carries its source and whose it is.
        let sourced = try XCTUnwrap((body["follow_ups"] as? [[String:Any]])?.first)
        XCTAssertNotNil(sourced["quote"] as? String)
        XCTAssertNotNil(sourced["direction"] as? String)
        XCTAssertNotNil(sourced["start_ms"])
    }
    @MainActor func testAccountProjectionUploadsWithoutShareableConversations() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.count == 2 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.map { $0.url?.path }, ["/v1/mirror/account", "/v1/mirror/health"])
        let body = try Self.json(f.http.wire.requests[0])
        XCTAssertEqual((body["ask_files"] as? [[String: Any]])?.count, 0)
        XCTAssertTrue(body["health"] is NSNull, "health has its own route")
        let health = try XCTUnwrap(try Self.json(f.http.wire.requests[1])["health"] as? [String: Any])
        XCTAssertEqual((health["jobs"] as? [String: Any])?["queued"] as? Int, 0)
    }
    /// Fail closed: an account set waiting to upload is not sent from the cached snapshot once a read fails, since
    /// the commit behind that read may have made one of its Ask files' sources private.
    @MainActor func testAPendingAccountSetIsNotUploadedFromACachedSnapshotAfterAFailedRead() async throws {
        let f = try Fixture(sleep: { _ in try await Task.sleep(for: .milliseconds(20)) }); defer { f.uploader.stop() }
        let id = try f.seed()
        _ = try f.seed(1)  // still shareable: its read is the one that fails below (a private recap is not read)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        f.http.error = URLError(.notConnectedToInternet)
        try await f.local.database.queue.write { db in
            let segment = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment ORDER BY id LIMIT 1"))
            let span = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [id]))
            let start: Int64 = span["start_time"]
            let end: Int64 = span["end_time"]
            try db.execute(sql: """
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at)
                    VALUES(90,'cited-file','document','Cited','Quotes the recap',1,1)
                """)
            try db.execute(sql: """
                INSERT INTO made_item_source(made_item_id,ref,segment_id,start_time,end_time,quote)
                    VALUES(90,'a1',?,?,?,'quote')
                """, arguments: [segment, start, end])
        }
        try await eventually("the new account set waits for a connection") {
            f.uploader.message == "Waiting for a connection. Retrying automatically."
        }
        // One commit makes the cited recap private and leaves the rest of the library unreadable.
        try await f.local.database.queue.write { db in
            let span = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [id]))
            let start: Int64 = span["start_time"]
            let end: Int64 = span["end_time"]
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                    VALUES('private',?,?,'noCloudAIOrClaude',0)
                """, arguments: [start, end])
            try db.execute(sql: "UPDATE segment SET uid=NULL")
        }
        try await eventually("the read fails") { f.uploader.readFailures >= 1 }
        let failures = f.uploader.readFailures
        f.http.error = nil
        try await eventually("the retries keep reading") { f.uploader.readFailures >= failures + 2 }
        try await Task.sleep(for: .milliseconds(200))
        let sent = try f.http.wire.requests.on("/v1/mirror/account").map { try Self.json($0) }
        let leaked = sent.contains { body in
            ((body["ask_files"] as? [[String: Any]]) ?? []).contains { $0["uid"] as? String == "cited-file" }
        }
        XCTAssertFalse(leaked, "the cached file is never sent after the read failed")
    }
    @MainActor func testAccountProjectionUploadsWhileConversationBackfillIsPaused() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        await f.uploader.bind(f.session)
        f.uploader.setEnabled(true)
        f.uploader.cancelBackfill()
        try await eventually { !f.http.wire.requests.isEmpty && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.first?.url?.path, "/v1/mirror/account")
        XCTAssertFalse(f.http.wire.requests.contains { $0.url?.path.contains("/conversations/") == true })
    }
    @MainActor func testBindingAnotherAccountClearsCachedAccountProjection() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { !f.http.wire.requests.on("/v1/mirror/health").isEmpty && !f.uploader.busy }
        let sent = f.http.wire.requests.count

        try await f.local.database.queue.write { db in try db.execute(sql: "DROP TABLE conversation") }
        let other = AccountSession(token: "other-token", accountID: "other-account", appleUser: "other-user", created: false)
        await f.uploader.bind(other)
        f.uploader.setEnabled(true)
        f.uploader.retry()
        try await eventually { f.uploader.message != nil && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.count, sent)
    }
    @MainActor func testRetryRechecksAccountRouteAfterServerUpgrade() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        var upgraded = false
        f.http.response = { request in
            request.url?.path == "/v1/mirror/account" && !upgraded ? (404, "") : (204, "")
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.count == 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.last?.url?.path, "/v1/mirror/account")
        XCTAssertNil(f.uploader.message)

        upgraded = true
        f.uploader.retry()
        try await eventually { f.http.wire.requests.count == 3 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.map { $0.url?.path },
                       ["/v1/mirror/account", "/v1/mirror/account", "/v1/mirror/health"])
    }
    /// Health ages change with the clock alone. They refresh with their own small upload, on a timer,
    /// and never resend the account sets or a recap.
    @MainActor func testHealthRefreshesOnItsOwnWithoutResendingRecapsOrAccountSets() async throws {
        let f = try Fixture(healthInterval: 0.3); defer { f.uploader.stop() }; let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        func health() -> [URLRequest] { f.http.wire.requests.filter { $0.url?.path == "/v1/mirror/health" } }
        try await eventually("health refreshes again while idle") { health().count >= 2 }
        let paths = f.http.wire.requests.map { $0.url?.path }
        XCTAssertEqual(paths.filter { $0 == "/v1/mirror/account" }.count, 1)
        XCTAssertEqual(paths.filter { $0 == "/v1/mirror/conversations/\(id)" }.count, 1)
        let bodies = try health().prefix(2).map { try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? [String: Any]) }
        XCTAssertEqual(Set(bodies[0].keys), ["health", "updated_at"])
        let times = bodies.compactMap { ($0["health"] as? [String: Any])?["generated_at"] as? Int64 }
        XCTAssertEqual(times.count, 2); XCTAssertGreaterThan(times[1], times[0])
    }
    @MainActor func testDocumentDigestsReuseOnlyByteIdenticalRecaps() {
        let previous = ["same": Data([1]), "edited": Data([2]), "removed": Data([3])]
        let current = ["same": Data([1]), "edited": Data([4]), "new": Data([5])]
        let digests = ["same": "digest-1", "edited": "digest-2", "removed": "digest-3"]
        var hashed: [Data] = []
        let updated = MirrorUploader.updateDocumentDigests(current, previous: previous, digests: digests) { body in
            hashed.append(body)
            return "digest-\(body[0])"
        }
        XCTAssertEqual(Set(hashed), [Data([4]), Data([5])])
        XCTAssertEqual(hashed.count, 2)
        XCTAssertEqual(updated, ["same": "digest-1", "edited": "digest-4", "new": "digest-5"])
    }

    /// A job changing state changes the counts, which go at once on the health route; no recap or account set is resent.
    @MainActor func testHealthCountsFollowJobsWithoutResendingRecaps() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        let queued = { () -> Int? in
            let body = try? Self.json(f.http.wire.requests.on("/v1/mirror/health").last)
            return ((body?["health"] as? [String: Any])?["jobs"] as? [String: Any])?["queued"] as? Int
        }
        let before = try XCTUnwrap(queued())
        try await f.local.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('health-job','health-generation','extract',?,0,'new','live','queued','openrouter','model','low',1,1,?,?)
                """, arguments: [String(id), t0, t0])
        }
        try await eventually("the new count is sent") { queued() == before + 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.count, 1)
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/account").count, 1)
    }
    /// Rebinding (token rotation) while a job-triggered health refresh is still sleeping in `changeDelay` must cancel
    /// and clear `healthRefreshTask`, so subsequent job commits still wake `/v1/mirror/health` without library reads.
    @MainActor func testJobHealthRefreshSurvivesRebindDuringChangeDelay() async throws {
        let f = try Fixture(changeDelay: 0.4); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("initial sync settles") {
            f.http.wire.requests.recaps.count == 1 && !f.http.wire.requests.on("/v1/mirror/health").isEmpty
                && f.uploader.changeSignals > 0 && !f.uploader.busy
        }
        let queued = { () -> Int? in
            let body = try? Self.json(f.http.wire.requests.on("/v1/mirror/health").last)
            return ((body?["health"] as? [String: Any])?["jobs"] as? [String: Any])?["queued"] as? Int
        }
        let before = try XCTUnwrap(queued())
        let checksBefore = f.uploader.changeChecks
        try await f.local.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('health-rebind-1','health-rebind-g1','extract',?,0,'new','live','queued','openrouter','model','low',1,1,?,?)
                """, arguments: [String(id), t0, t0])
        }
        try await eventually("job commit schedules debounced health refresh") { f.uploader.changeChecks > checksBefore }
        let rotated = AccountSession(token: "rotated-session", accountID: f.session.accountID, appleUser: f.session.appleUser, created: false)
        await f.uploader.bind(rotated)
        try await eventually("rebound session settles with first job count") {
            queued() == before + 1 && f.http.wire.requests.on("/v1/mirror/health").last?.value(forHTTPHeaderField: "Authorization") == "Bearer rotated-session"
                && !f.uploader.busy
        }
        let readsAfterBind = f.uploader.libraryReads
        let recapsAfterBind = f.http.wire.requests.recaps.count
        try await f.local.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('health-rebind-2','health-rebind-g2','extract',?,0,'new','live','queued','openrouter','model','low',1,1,?,?)
                """, arguments: [String(id), t0 + 1_000, t0 + 1_000])
        }
        try await eventually("second job still wakes health refresh after rebind") { queued() == before + 2 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/health").last?.value(forHTTPHeaderField: "Authorization"), "Bearer rotated-session")
        XCTAssertEqual(f.uploader.libraryReads, readsAfterBind, "job-only health refresh must not run a library read")
        XCTAssertEqual(f.http.wire.requests.recaps.count, recapsAfterBind)
    }
    /// A delayed health read started before a newer `refresh()` must not overwrite the newer health counts when it completes.
    @MainActor func testStaleHealthReadCannotOverwriteNewerHealthResult() async throws {
        let local = try QueueFixture(onDisk: true)
        let path = try XCTUnwrap(local.path)
        let id = try local.conversation([("Jane: Buy seeds", t0, t0 + 1_000)])
        try local.extract(id, extraction(title: "Garden", gist: "Spring planting", items: [XItem(text: "Plant lavender")]))

        let armPause = Flag()
        let paused = Flag()
        let releasePause = DispatchSemaphore(value: 0)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            if armPause.value, sql.contains("FROM job"), sql.contains("desired=1") {
                armPause.value = false
                paused.value = true
                _ = releasePause.wait(timeout: .now() + 5)
            }
        })
        let http = ControlledMirrorHTTP()
        let defaults = UserDefaults(suiteName: "health-stale-" + UUID().uuidString)!
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-user", created: false)
        let uploader = MirrorUploader(database: hookedDB, http: http, readPriority: .userInitiated,
                                      baseURL: URL(string: "https://fixture.invalid")!, defaults: defaults,
                                      exportConditions: { .idle }, notifications: NotificationCenter(), changeDelay: 0.05)
        defer { releasePause.signal(); uploader.stop() }

        await uploader.bind(session); uploader.setEnabled(true)
        try await eventually("initial sync settles") {
            http.wire.requests.recaps.count == 1 && !http.wire.requests.on("/v1/mirror/health").isEmpty
                && uploader.changeSignals > 0 && !uploader.busy
        }
        let queued = { () -> Int? in
            let body = try? Self.json(http.wire.requests.on("/v1/mirror/health").last)
            return ((body?["health"] as? [String: Any])?["jobs"] as? [String: Any])?["queued"] as? Int
        }
        let before = try XCTUnwrap(queued())

        // Trigger job #1 and pause its standalone health read inside MirrorHealth.read.
        armPause.value = true
        try await hookedDB.queue.write { db in
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('health-stale-1','health-stale-g1','extract',?,0,'new','live','queued','openrouter','model','low',1,1,?,?)
                """, arguments: [String(id), t0, t0])
        }
        try await eventually("standalone health read enters MirrorHealth.read") { paused.value }

        // While the older read is paused with queued == before + 1, commit job #2 and run a newer refresh().
        try await hookedDB.queue.write { db in
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('health-stale-2','health-stale-g2','extract',?,0,'new','live','queued','openrouter','model','low',1,1,?,?)
                """, arguments: [String(id), t0 + 1_000, t0 + 1_000])
        }
        await uploader.refresh(.request)
        try await eventually("newer refresh sends queued == before + 2") { queued() == before + 2 && !uploader.busy }
        let healthSendsAtNewer = http.wire.requests.on("/v1/mirror/health").count

        // Release the older paused read: its stale result must be dropped and never regress or resend health.
        releasePause.signal()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(queued(), before + 2)
        XCTAssertEqual(http.wire.requests.on("/v1/mirror/health").count, healthSendsAtNewer)
    }
    @MainActor func testUnchangedRefreshKeepsConversationAndAccountReceipts() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.count == 3 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests[0].url?.path, "/v1/mirror/account")
        XCTAssertEqual(f.http.wire.requests[1].url?.path, "/v1/mirror/health")
        XCTAssertTrue(f.http.wire.requests[2].url?.path.contains("/conversations/") == true)
        try await Task.sleep(for: .seconds(1.1))
        await f.uploader.refresh()
        try await eventually { !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.count, 3, "a later read of the same library resends nothing, health included")
        XCTAssertEqual(f.http.wire.requests.filter { $0.url?.path.contains("/conversations/") == true }.count, 1)
    }
    @MainActor func testFolderConversationWaitsForFailedAccountProjection() async throws {
        let f = try Fixture(sleep: { _ in try await Task.sleep(for: .seconds(120)) }); defer { f.uploader.stop() }
        let id = try f.seed()
        try await f.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('folder','Family',1)")
            let folder = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(?,?,1)",
                           arguments: [folder, id])
        }
        var accountFailed = false
        f.http.response = { request in
            if request.url?.path == "/v1/mirror/account", !accountFailed {
                accountFailed = true
                return (500, "{}")
            }
            return (204, "")
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { accountFailed && !f.uploader.busy }
        XCTAssertFalse(f.http.wire.requests.contains { $0.url?.path.contains("/conversations/") == true })
        XCTAssertTrue(f.http.wire.requests.on("/v1/mirror/health").isEmpty, "health waits for the account sets")

        f.uploader.retry()
        try await eventually {
            f.http.wire.requests.contains { $0.url?.path == "/v1/mirror/conversations/\(id)" } && !f.uploader.busy
        }
        XCTAssertEqual(f.http.wire.requests.suffix(3).map { $0.url?.path },
                       ["/v1/mirror/account", "/v1/mirror/health", "/v1/mirror/conversations/\(id)"])
    }
    /// Catalog A goes standalone; while that route is failing, a carrier recap delivers catalog B. When the
    /// library returns to A and no carrier is left, A must be sent again: the receipt has to say B.
    @MainActor func testConversationCarrierReplacesStandaloneAccountReceipt() async throws {
        let f = try Fixture(sleep: { _ in try await Task.sleep(for: .seconds(120)) }); defer { f.uploader.stop() }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.count == 2 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.first?.url?.path, "/v1/mirror/account")
        f.http.response = { request in request.url?.path == "/v1/mirror/account" ? (500, "{}") : (204, "") }
        try await f.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('b','Folder B',1)")
        }
        let id = try f.seed()
        try await eventually { !f.http.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty && !f.uploader.busy }
        let carrier = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(id)").last)
        XCTAssertEqual(carrier["account_projection"] as? Bool, true)
        XCTAssertEqual((carrier["folder_catalog"] as? [[String: Any]])?.map { $0["name"] as? String }, ["Folder B"])

        f.http.response = { _ in (204, "") }
        try await f.local.database.queue.write { db in
            try db.execute(sql: "DELETE FROM collection")
            try db.execute(sql: "DELETE FROM transcript_chunk")
        }
        try await eventually { f.http.wire.requests.contains { $0.httpMethod == "DELETE" } && !f.uploader.busy }
        let sent = f.http.wire.requests.count
        f.uploader.retry()
        try await eventually { !Array(f.http.wire.requests.dropFirst(sent)).on("/v1/mirror/account").isEmpty && !f.uploader.busy }
        let withdrawn = try Self.json(Array(f.http.wire.requests.dropFirst(sent)).on("/v1/mirror/account").last)
        XCTAssertEqual((withdrawn["folder_catalog"] as? [[String: Any]])?.count, 0)
    }
    @MainActor func testOlderServerGetsLegacyConversationPayloadAfterFieldRejection() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; let id = try f.seed()
        var upgraded = false
        f.http.response = { request in
            // An older server has neither the account nor the health route; the upgraded one has both.
            guard request.url?.path.contains("/conversations/") == true,
                  let data = request.httpBody,
                  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return upgraded ? (204, "") : (404, "") }
            return upgraded || body["folders"] == nil ? (204, "") : (422, "{}")
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let requests = f.http.wire.requests.filter { $0.url?.path == "/v1/mirror/conversations/\(id)" }
        XCTAssertEqual(requests.count, 2)
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[1].httpBody!) as? [String: Any])
        XCTAssertNil(legacy["folders"]); XCTAssertNil(legacy["health"]); XCTAssertNotNil(legacy["lines"])
        XCTAssertNil(f.uploader.message)

        upgraded = true
        f.uploader.retry()
        try await eventually { f.http.wire.requests.on("/v1/mirror/conversations/\(id)").count == 3 && !f.uploader.busy }
        let complete = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(id)").last)
        XCTAssertNotNil(complete["folders"]); XCTAssertNotNil(complete["folder_catalog"])
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/account").count, 2)
        XCTAssertNil(f.uploader.message)
    }
    @MainActor func testServerWithoutSemanticFieldPreservesConnectorPayloadAndRetriesAfterUpgrade() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        let path = "/v1/mirror/conversations/\(id)"
        f.http.response = { request in
            guard request.url?.path == path,
                  (try? Self.json(request)[MirrorDocument.semanticOptInKey]) != nil else { return (204, "") }
            return (422, #"{"error":"invalid","fields":["semantic_search_allowed"]}"#)
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let attempts = f.http.wire.requests.on(path)
        XCTAssertEqual(attempts.count, 2)
        let fallback = try Self.json(attempts.last)
        XCTAssertNil(fallback[MirrorDocument.semanticOptInKey])
        XCTAssertNotNil(fallback["folders"])
        XCTAssertNotNil(fallback["account_projection"])

        f.http.response = { _ in (204, "") }
        f.uploader.retry()
        try await eventually { f.http.wire.requests.on(path).count == 3 && !f.uploader.busy }
        let upgraded = try Self.json(f.http.wire.requests.on(path).last)
        XCTAssertEqual(upgraded[MirrorDocument.semanticOptInKey] as? Bool, true)
    }
    @MainActor func testServerWithoutCalendarDropsOnlyCalendarAndKeepsFolders() async throws {
        // Release review H2: a server without #626 rejects only `calendar`; folders, rules and health keep syncing.
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        try await f.local.database.queue.write { db in
            try AccountSettings.set(db, value: true, forKey: CalendarPreferences.enabledKey)
            try db.execute(sql: "INSERT INTO calendar_event(id,event_id,occurrence,title,start_time,end_time,attendees,notes) VALUES(7,'e',0,'Garden call',?,?,'[]','')",
                           arguments: [t0, t0 + 1_000])
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=7 WHERE id=?", arguments: [id])
        }
        let path = "/v1/mirror/conversations/\(id)"
        f.http.response = { request in
            guard request.url?.path == path, (try? Self.json(request)[MirrorDocument.calendarKey]) != nil else { return (204, "") }
            return (422, #"{"error":"invalid","fields":["calendar"]}"#)
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let attempts = f.http.wire.requests.on(path)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertNotNil(try Self.json(attempts.first)[MirrorDocument.calendarKey])
        let fallback = try Self.json(attempts.last)
        XCTAssertNil(fallback[MirrorDocument.calendarKey])
        XCTAssertNotNil(fallback["folders"])
        XCTAssertNotNil(fallback["account_projection"])
        XCTAssertNil(f.uploader.message)
    }
    @MainActor func testCarrierRecordsProjectionThatWasActuallySent() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        var refreshed = false
        f.http.before = { request in
            guard !refreshed, request.url?.path.contains("/conversations/") == true else { return }
            refreshed = true
            try? await f.local.database.queue.write { db in
                try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('new','New folder',1)")
            }
            await f.uploader.refresh()
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        // The folder lands while the carrier is in flight, so the carrier sent the catalog without it.
        // Its receipt must say so, leaving the new catalog to go standalone afterwards.
        try await eventually {
            refreshed && f.http.wire.requests.on("/v1/mirror/account").count == 2 && !f.uploader.busy
        }
        let paths = f.http.wire.requests.map { $0.url?.path ?? "" }
        let carrier = try XCTUnwrap(paths.firstIndex { $0.hasPrefix("/v1/mirror/conversations/") })
        XCTAssertEqual(try Self.json(f.http.wire.requests[carrier])["account_projection"] as? Bool, true)
        let standalone = try XCTUnwrap(paths.lastIndex(of: "/v1/mirror/account"))
        XCTAssertGreaterThan(standalone, carrier)
        let catalog = try Self.json(f.http.wire.requests[standalone])["folder_catalog"] as? [[String: Any]]
        XCTAssertEqual(catalog?.map { $0["name"] as? String }, ["New folder"])
    }
    @MainActor func testBackfillIncludesExistingUnprocessedConversation() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed(processed:false)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        XCTAssertEqual(f.uploader.completed,1); XCTAssertEqual(f.uploader.total,1)
        let body = try Self.json(f.http.wire.requests.recaps[0])
        XCTAssertEqual(body["title"] as? String,"Conversation")
        XCTAssertEqual((body["lines"] as? [[String:Any]])?.count,1)
    }
    @MainActor func testWireDocumentIncludesAllFieldsAndBearerAndStatusTime() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        let request = f.http.wire.requests.recaps[0]
        XCTAssertEqual(request.url?.path,"/v1/mirror/conversations/\(id)")
        XCTAssertEqual(request.httpMethod,"PUT"); XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fixture-session")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:request.httpBody!) as? [String:Any])
        XCTAssertEqual(Set(body.keys),["started_at","ended_at","updated_at","title","gist","summary_sections","follow_ups","people","topics","lines","bookmarked","transcript_timing","folders","place","account_projection","projection_updated_at","folder_catalog","ask_files","rules","rule_intervals","health",MirrorDocument.semanticOptInKey])
        XCTAssertEqual(body["bookmarked"] as? Bool,false)
        // #555: an ordinary shown, clock-timed recap opts in to the server's semantic search.
        XCTAssertEqual(body[MirrorDocument.semanticOptInKey] as? Bool,true)
        // The read time travels on the wire only, so the document itself stays byte-stable.
        XCTAssertEqual(body["account_projection"] as? Bool,true); XCTAssertGreaterThan(body["projection_updated_at"] as? Int64 ?? 0,t0)
        XCTAssertEqual(body["transcript_timing"] as? String,"clock")
        XCTAssertEqual(body["started_at"] as? Int64,t0); XCTAssertEqual(body["ended_at"] as? Int64,t0+1000)
        XCTAssertGreaterThan(body["updated_at"] as? Int64 ?? 0,t0)
        XCTAssertEqual(body["title"] as? String,"Garden")
        XCTAssertEqual(body["gist"] as? String,"Spring planting")
        XCTAssertEqual((body["summary_sections"] as? [[String:String]])?.first?["body"],"Plant lavender")
        let line = try XCTUnwrap((body["lines"] as? [[String:Any]])?.first)
        XCTAssertEqual(line["idx"] as? Int,0); XCTAssertEqual(line["start_ms"] as? Int,0); XCTAssertEqual(line["end_ms"] as? Int,1000)
        XCTAssertEqual(line["speaker"] as? String,"Jane"); XCTAssertEqual(line["text"] as? String,"Buy seeds")
        XCTAssertEqual((body["people"] as? [[String:Any]])?.first?["name"] as? String,"Jane")
        XCTAssertEqual((body["topics"] as? [[String:String]])?.first?["name"],"Garden")
        XCTAssertEqual((body["follow_ups"] as? [[String:Any]])?.first?["status"] as? String,"open")
        XCTAssertEqual(f.uploader.completed,1); XCTAssertEqual(f.uploader.total,1)
    }
    @MainActor func testBackfillCancelKeepsInFlightReceiptAndResumeAfterRelaunchSkipsCompleted() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        _ = try f.seed(); _ = try f.seed(1); _ = try f.seed(2)
        f.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { f.uploader.cancelBackfill() } }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        XCTAssertTrue(f.uploader.paused); XCTAssertEqual(f.uploader.completed,1); XCTAssertEqual(f.uploader.total,3)
        f.uploader.stop(); f.http.before = nil
        let next = MirrorUploader(database:f.local.database,http:f.http,readPriority:.userInitiated,defaults:f.defaults)
        defer { next.stop() }
        await next.bind(f.session)
        try await eventually { !next.busy }
        XCTAssertTrue(next.paused); XCTAssertEqual(next.completed,1)
        next.resume()
        try await eventually { f.http.wire.requests.recaps.count == 3 && !next.busy }
        XCTAssertEqual(next.completed,3)
        XCTAssertEqual(Set(f.http.wire.requests.recaps.map { $0.url!.path }).count,3)
    }
    @MainActor func testPausedBackfillStillUploadsNewlyProcessedConversation() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        _ = try f.seed(); _ = try f.seed(1)
        f.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { f.uploader.cancelBackfill() } }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        f.http.before = nil
        let id = try f.seed(2)
        try await eventually { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.last?.url?.path,"/v1/mirror/conversations/\(id)")
        XCTAssertTrue(f.uploader.paused)
    }
    @MainActor func testExistingRecordingDeletePathAutomaticallyDeletesMirrorIncludingOfflineRelaunch() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        f.http.error = URLError(.notConnectedToInternet)
        // The recording delete path removes transcript chunks; no DL1 source dependency is needed.
        try await f.local.database.queue.write { try $0.execute(sql:"DELETE FROM transcript_chunk") }
        try await eventually { f.uploader.message != nil && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.count,1)
        f.uploader.stop(); f.http.error = nil
        let next = MirrorUploader(database:f.local.database,http:f.http,readPriority:.userInitiated,defaults:f.defaults); defer { next.stop() }
        await next.bind(f.session)
        try await eventually { f.http.wire.requests.recaps.count == 2 && !next.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.last?.httpMethod,"DELETE")
        XCTAssertEqual(f.http.wire.requests.recaps.last?.url?.path,"/v1/mirror/conversations/\(id)")
    }
    // Audit 2: only a conversation the owner deleted asks the server to stop its family shares too.
    @MainActor func testDeletedConversationAsksTheServerToStopItsShares() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let kept = try f.seed(processed: false), deleted = try f.seed(1, processed: false)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        // Both leave the mirror (no transcript left); only one row is gone.
        try await f.local.database.queue.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk")
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [deleted])
        }
        try await eventually { f.http.wire.requests.recaps.count == 4 && !f.uploader.busy }
        let deletes = Dictionary(f.http.wire.requests.filter { $0.httpMethod == "DELETE" }.map { ($0.url?.lastPathComponent ?? "", $0) }, uniquingKeysWith: { _, last in last })
        XCTAssertEqual(deletes[String(deleted)]?.value(forHTTPHeaderField: "X-Recap-Deleted"), "1")
        let other = try XCTUnwrap(deletes[String(kept)])
        XCTAssertNil(other.value(forHTTPHeaderField: "X-Recap-Deleted"))
    }
    @MainActor func testSwitchOffSerializesBehindUploadAndPersistsOfflineClearBeforeReenable() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        // Switched off while the recap's PUT is in flight.
        f.http.before = { request in
            if request.httpMethod == "PUT", request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { f.uploader.setEnabled(false) }
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.map(\.httpMethod),["PUT","DELETE"])
        XCTAssertEqual(f.http.wire.requests.last?.url?.path,"/v1/mirror")
        XCTAssertFalse(f.uploader.enabled); XCTAssertFalse(f.uploader.clearing)
        f.http.before = nil; f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 3 && !f.uploader.busy }
        // The cleared server gets the account sets and health again, ahead of the recap.
        XCTAssertEqual(f.http.wire.requests.suffix(3).map { $0.url?.path ?? "" }.filter(Self.accountRoutes.contains),
                       ["/v1/mirror/account", "/v1/mirror/health"])
        f.http.error = URLError(.notConnectedToInternet); f.uploader.setEnabled(false)
        try await eventually { f.uploader.message != nil && !f.uploader.busy }
        XCTAssertTrue(f.uploader.clearing)
        f.uploader.stop(); f.http.error = nil
        let next = MirrorUploader(database:f.local.database,http:f.http,readPriority:.userInitiated,defaults:f.defaults); defer { next.stop() }
        await next.bind(f.session); next.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 5 && !next.busy }
        XCTAssertEqual(Array(f.http.wire.requests.recaps.suffix(2)).map(\.httpMethod),["DELETE","PUT"])
    }
    @MainActor func testOfflineAutomaticExponentialBackoffAndNoDuplicateUpload() async throws {
        // Only the recap route is unreachable. Between its two failures the account sets change and upload
        // successfully: that success must neither reset nor share the recap's own backoff.
        let delays = Box<[TimeInterval]>([]), offline = Box(true), local = try QueueFixture()
        let wire = ControlledMirrorHTTP()
        let f = try Fixture(local: local, http: wire, sleep: { delay in
            delays.value += [delay]
            if delays.value.count == 1 {
                try await local.database.queue.write { db in
                    try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('new','New folder',1)")
                }
                var waited = 0
                while wire.wire.requests.on("/v1/mirror/account").count < 2, waited < 500 { waited += 1; try await Task.sleep(for: .milliseconds(10)) }
            }
            try await Task.sleep(for:.milliseconds(20))
        })
        defer { f.uploader.stop() }; _ = try f.seed()
        f.http.before = { request in
            f.http.error = offline.value && !Self.accountRoutes.contains(request.url?.path ?? "") ? URLError(.notConnectedToInternet) : nil
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { delays.value.count >= 2 }
        XCTAssertEqual(Array(delays.value.prefix(2)),[2,4])
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/account").count, 2, "the account sets uploaded between the recap's failures")
        offline.value = false
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        await f.uploader.refresh()
        try await eventually { !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.count,1)
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/account").count, 2)
    }
    @MainActor func testWriterRefusalIsPlainAndRetryRequiresAction() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        var refused = true
        f.http.response = { request in
            refused && request.url?.path.hasPrefix("/v1/mirror/conversations/") == true ? (409,"{\"error\":\"not-writer\"}") : (204,"")
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.uploader.message != nil && !f.uploader.busy }
        XCTAssertEqual(f.uploader.message,"Only the writer iPhone can upload.")
        XCTAssertEqual(f.uploader.completed,0)
        let attempts = f.http.attempts
        await f.uploader.refresh(); XCTAssertEqual(f.http.attempts,attempts)
        refused = false
        f.uploader.retry()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.count,2); XCTAssertNil(f.uploader.message)
    }
    @MainActor func testPausedBackfillStillReuploadsEditsToCompletedRecap() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; let id = try f.seed(); _ = try f.seed(1)
        f.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { f.uploader.cancelBackfill() } }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        f.http.before = nil
        try await f.local.database.queue.write { db in
            try db.execute(sql:"UPDATE item SET text='Updated follow-up',owner_state='edited',due_date='2026-12-01' WHERE conversation_id=? AND kind='promise'",arguments:[id])
        }
        try await eventually { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        XCTAssertTrue(f.uploader.paused)
        XCTAssertEqual(f.http.wire.requests.recaps.last?.url?.path,"/v1/mirror/conversations/\(id)")
        let body = try Self.json(f.http.wire.requests.recaps.last)
        let followUp = try XCTUnwrap((body["follow_ups"] as? [[String:Any]])?.first)
        XCTAssertEqual(followUp["text"] as? String,"Updated follow-up")
        XCTAssertEqual(followUp["due"] as? String,"2026-12-01")
    }
    @MainActor func testRepeated507DeleteDoesNotBlockLaterRecapsAndAutomaticallyRecovers() async throws {
        let delays = Box<[TimeInterval]>([])
        let f = try Fixture(sleep: { delay in
            delays.value.append(delay)
            try await Task.sleep(for: .milliseconds(30))
        })
        defer { f.uploader.stop() }
        let first = try f.seed(); _ = try f.seed(1)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.uploader.completed == 2 && !f.uploader.busy }
        var serverFailed = true
        f.http.response = { request in
            request.httpMethod == "DELETE" && serverFailed ? (507, "{\"error\":\"disk-low\"}") : (204, "")
        }
        try await f.local.database.queue.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time<?", arguments: [Double(t0+2000)/1000])
        }
        let second = try f.seed(2)
        await f.uploader.refresh()
        try await eventually {
            f.http.wire.requests.filter { $0.httpMethod == "DELETE" }.count >= 2 &&
            f.http.wire.requests.contains { $0.httpMethod == "PUT" && $0.url!.lastPathComponent == String(second) } && !f.uploader.busy
        }
        XCTAssertEqual(f.uploader.message, "Recap's server couldn't take this right now. Retrying automatically.")
        XCTAssertEqual(Array(delays.value.prefix(2)), [2,4])
        XCTAssertEqual(f.uploader.completed, 1)
        serverFailed = false
        try await eventually { f.uploader.message == nil && !f.uploader.busy }
        let deletes = f.http.wire.requests.filter { $0.httpMethod == "DELETE" }
        XCTAssertGreaterThanOrEqual(deletes.count, 3)
        XCTAssertTrue(deletes.allSatisfy { $0.url!.lastPathComponent == String(first) })
    }
    @MainActor func testRejectedTextOnlyBacksOffThatRecapAndKeepsItsFailureVisible() async throws {
        for status in [413,422] {
            let f = try Fixture(sleep: { _ in try await Task.sleep(for: .seconds(120)) })
            defer { f.uploader.stop() }
            let first = try f.seed(), second = try f.seed(1)
            let firstPath = "/v1/mirror/conversations/\(first)"
            let secondPath = "/v1/mirror/conversations/\(second)"
            f.http.response = { request in request.url!.lastPathComponent == String(first) ? (status, "{}") : (204, "") }
            await f.uploader.bind(f.session); f.uploader.setEnabled(true)
            // A 422 may mean an older server that rejects the connector fields, so the same recap is tried
            // once more in the legacy shape; a 413 is not retried that way.
            let firstAttempts = status == 422 ? 2 : 1
            try await eventually("the first recap is rejected and the other uploads") {
                f.http.wire.requests.on(firstPath).count == firstAttempts
                    && f.http.wire.requests.on(secondPath).count == 1 && !f.uploader.busy
            }

            let rejected = f.http.wire.requests.on(firstPath)
            XCTAssertEqual(rejected.map(\.httpMethod), Array(repeating: "PUT", count: firstAttempts))
            let bodies = try rejected.map { try Self.json($0) }
            XCTAssertEqual(bodies.first?["account_projection"] as? Bool, true)
            if status == 422 { XCTAssertNil(bodies.dropFirst().first?["account_projection"]) }
            XCTAssertEqual(f.http.wire.requests.on(secondPath).map(\.httpMethod), ["PUT"])
            XCTAssertEqual(f.uploader.completed, 1)
            // The second recap may have uploaded before the rejection. Edit it now to prove
            // it can still upload while the first recap is backed off.
            try await f.local.database.queue.write { db in
                try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                               arguments: ["{\"title\":\"Edited garden\",\"gist\":\"Spring planting\"}", String(second)])
            }
            await f.uploader.refresh()
            await f.uploader.drained()
            let updated = f.http.wire.requests.on(secondPath)
            XCTAssertEqual(updated.map(\.httpMethod), ["PUT", "PUT"])
            let updatedBody = try Self.json(updated.last)
            XCTAssertEqual(updatedBody["title"] as? String, "Edited garden")
            XCTAssertEqual(f.http.wire.requests.on(firstPath).count, firstAttempts)
            XCTAssertEqual(f.uploader.completed, 1)
            XCTAssertEqual(f.uploader.message, "Recap's server couldn't accept one recap. Other recaps keep uploading.")
            f.http.response = { _ in (204, "") }; f.uploader.retry()
            try await eventually { f.uploader.completed == 2 && !f.uploader.busy }
            XCTAssertNil(f.uploader.message)
        }
    }
    @MainActor func testRetryReplacesHungWorkerAndIgnoresItsLateReply() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        var suspended: CheckedContinuation<Void, Never>?, hung = false
        f.http.before = { request in
            if !hung, request.url?.path.hasPrefix("/v1/mirror/conversations/") == true {
                hung = true; await withCheckedContinuation { suspended = $0 }
            }
        }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { suspended != nil && f.uploader.busy }
        f.uploader.retry()
        try await eventually { f.http.wire.requests.recaps.count == 1 && f.uploader.completed == 1 && !f.uploader.busy }
        f.http.wire.responses = [(422,"{}")]
        suspended?.resume(); suspended = nil
        try await eventually { f.http.wire.requests.recaps.count == 2 }
        XCTAssertEqual(f.uploader.completed, 1); XCTAssertNil(f.uploader.message); XCTAssertFalse(f.uploader.busy)
    }
    @MainActor func testRetryBeforeWorkerStartsKeepsSingleDrainAndSettlesBusy() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        for _ in 0..<3 { f.uploader.retry() }
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        // One drain: the account sets, health and the recap, once each.
        XCTAssertEqual(f.http.attempts, 3)
        XCTAssertEqual(Set(f.http.wire.requests.map { $0.url?.path }).count, 3); XCTAssertNil(f.uploader.message)
    }
    @MainActor func testTransportFailureNamesConnection() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        f.http.error = URLError(.notConnectedToInternet)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.uploader.message != nil && !f.uploader.busy }
        XCTAssertEqual(f.uploader.message, "Waiting for a connection. Retrying automatically.")
    }
    @MainActor func testMirrorDocumentUsesComputedSpeakerAndReassignmentWithPrefixFallback() throws {
        let f = try Fixture(); defer { f.uploader.stop() }; let id = try f.seed()
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='Buy seeds'")
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment) VALUES(1,?,?,?,'S1',(SELECT id FROM person WHERE name='Jane'),'owner')", arguments: [t0,t0+1000,t0])
        }
        func line() throws -> [String: Any] {
            let snapshot = try f.local.database.queue.read { try MirrorDocument.readAll($0, store: f.local.store) }
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.documents[String(id)])) as! [String: Any]
            return try XCTUnwrap((body["lines"] as? [[String: Any]])?.first)
        }
        XCTAssertEqual(try line()["speaker"] as? String, "Jane")
        XCTAssertEqual(try line()["text"] as? String, "Buy seeds")
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE person SET name='Janet' WHERE name='Jane'")
            // A computed identity also wins over a conflicting literal prefix, preserving spoken text.
            try db.execute(sql: "UPDATE transcript_chunk SET text='Jane: Buy seeds'")
        }
        XCTAssertEqual(try line()["speaker"] as? String, "Janet")
        XCTAssertEqual(try line()["text"] as? String, "Jane: Buy seeds")
        try f.local.database.queue.write { try $0.execute(sql: "DELETE FROM speaker_turn") }
        XCTAssertEqual(try line()["speaker"] as? String, "Jane")
        XCTAssertEqual(try line()["text"] as? String, "Buy seeds")
    }
    @MainActor func testSignOutStopsWorkAndOtherAccountStartsOff() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }; _ = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        let sent = f.http.wire.requests.count
        await f.uploader.bind(nil); XCTAssertFalse(f.uploader.enabled)
        f.uploader.setEnabled(true); XCTAssertFalse(f.uploader.enabled)
        await f.uploader.bind(AccountSession(token:"other",accountID:"other",appleUser:"other",created:false))
        XCTAssertFalse(f.uploader.enabled); XCTAssertEqual(f.http.wire.requests.count,sent)
    }
}

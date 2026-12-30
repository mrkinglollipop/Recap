import XCTest
import GRDB
@testable import Recap

/// Battery: the mirror observes a change signal only while it is on, and a burst of commits costs one read.
extension MirrorUploaderTests {
    /// Counts whole-library reads from now on. BAT2: the uploader's read records its region with its own statement
    /// trace (`MirrorDocument.readAllRecordingRegion`), which replaces a test's trace, so the count is the uploader's.
    @MainActor final class ReadCount {
        let uploader: MirrorUploader, base: Int
        init(_ uploader: MirrorUploader) { self.uploader = uploader; base = uploader.libraryReads }
        var value: Int { uploader.libraryReads - base }
    }
    @MainActor private func countMirrorReads(_ f: Fixture) throws -> ReadCount { ReadCount(f.uploader) }

    @MainActor private func retitle(_ f: Fixture, _ id: Int64, _ title: String) throws {
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                           arguments: ["{\"title\":\"\(title)\",\"gist\":\"Spring planting\"}", String(id)])
        }
    }

    @MainActor func testSwitchedOffMirrorNeitherObservesNorReadsRecaps() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        let reads = try countMirrorReads(f)
        await f.uploader.bind(f.session)
        XCTAssertFalse(f.uploader.observingChanges)
        try retitle(f, id, "Edited while off")
        // Returning to the app refreshes; with the mirror off that reads nothing.
        await f.uploader.refresh()
        try await eventually { !f.uploader.busy }
        XCTAssertFalse(f.uploader.observingChanges)
        XCTAssertFalse(f.uploader.changePending)
        XCTAssertEqual(reads.value, 0)
        XCTAssertEqual(f.http.attempts, 0)
    }

    @MainActor func testSwitchingOnAndOffStartsAndStopsTheObservation() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session)
        XCTAssertFalse(f.uploader.observingChanges)
        f.uploader.setEnabled(true)
        XCTAssertTrue(f.uploader.observingChanges)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        f.uploader.setEnabled(false)
        XCTAssertFalse(f.uploader.observingChanges)
        XCTAssertFalse(f.uploader.changePending)
        try await eventually { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.map(\.httpMethod), ["PUT", "DELETE"])
        let sent = f.http.wire.requests.count

        // Off: an edit is neither read nor uploaded.
        let reads = try countMirrorReads(f)
        try retitle(f, id, "Edited while off")
        await f.uploader.refresh()
        try await eventually { !f.uploader.busy }
        XCTAssertEqual(reads.value, 0)
        XCTAssertEqual(f.http.wire.requests.count, sent)

        // On again: the observation restarts and the back-fill carries the edit.
        f.uploader.setEnabled(true)
        XCTAssertTrue(f.uploader.observingChanges)
        try await eventually { f.http.wire.requests.recaps.count == 3 && !f.uploader.busy }
        let body = try Self.json(f.http.wire.requests.recaps.last)
        XCTAssertEqual(body["title"] as? String, "Edited while off")

        // Signing out stops it; a relaunch with the mirror on starts it again.
        await f.uploader.bind(nil)
        XCTAssertFalse(f.uploader.observingChanges)
        let next = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, defaults: f.defaults); defer { next.stop() }
        await next.bind(f.session)
        XCTAssertTrue(next.observingChanges)
    }

    @MainActor func testBurstOfCommitsReadsOnceAndUploadsOnce() async throws {
        let f = try Fixture(changeDelay: 1); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        // Settle the first upload and the observation's starting value.
        try await eventually("first upload settles") {
            f.http.wire.requests.recaps.count == 1 && f.uploader.changeSignals > 0 && !f.uploader.changePending && !f.uploader.busy
        }
        let reads = try countMirrorReads(f), signals = f.uploader.changeSignals, sent = f.http.wire.requests.count
        for n in 1...10 { try retitle(f, id, "Garden \(n)") }
        try await eventually("the burst uploads") { f.http.wire.requests.recaps.count == 2 && !f.uploader.changePending && !f.uploader.busy }
        XCTAssertGreaterThan(f.uploader.changeSignals, signals)
        XCTAssertEqual(reads.value, 1, "one read for the whole burst")
        XCTAssertEqual(f.http.wire.requests.count, sent + 1, "one upload for the whole burst, and nothing else")
        let request = try XCTUnwrap(f.http.wire.requests.last)
        XCTAssertEqual(request.httpMethod, "PUT")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["title"] as? String, "Garden 10", "the upload carries the last commit")
    }

    /// Battery: off screen, commits after a read wait out the off-screen interval instead of re-reading the whole library
    /// every few seconds; nothing uploads from the stale snapshot meanwhile. Coming on screen reads and uploads at once.
    @MainActor func testOffScreenReadWaitsItsTurnAndComingOnScreenReadsAtOnce() async throws {
        let screen = Box(true)
        let f = try Fixture(offScreenReadInterval: 600, exportConditions: {
            var conditions = MirrorExportPolicy.Conditions.idle
            conditions.onScreen = screen.value
            return conditions
        })
        defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first upload settles") {
            f.http.wire.requests.recaps.count == 1 && f.uploader.changeSignals > 0 && !f.uploader.changePending && !f.uploader.busy
        }
        screen.value = false
        let reads = try countMirrorReads(f)
        try retitle(f, id, "Edited off screen")
        try await eventually("the change is seen") { f.uploader.changePending }
        XCTAssertGreaterThan(f.uploader.changeWakeDelay ?? 0, 500, "off screen the next read waits out the interval")
        XCTAssertEqual(reads.value, 0, "no whole-library read off screen inside the interval")
        XCTAssertEqual(f.http.wire.requests.recaps.count, 1)

        screen.value = true
        f.uploader.cameOnScreen()
        try await eventually("on screen the edit uploads") { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        XCTAssertEqual(reads.value, 1)
        let body = try Self.json(f.http.wire.requests.recaps.last)
        XCTAssertEqual(body["title"] as? String, "Edited off screen")
    }

    /// Smoothness: on screen, commits soon after a read wait out the on-screen spacing instead of re-reading the whole
    /// library every few seconds during catch-up, and returning to the app does not re-read an unchanged library.
    @MainActor func testOnScreenReadsAreSpacedAndAnUnchangedReturnReadsNothing() async throws {
        // Off screen with no limit while the first upload settles, then on screen with the spacing.
        let screen = Box(false)
        let f = try Fixture(onScreenReadInterval: 600, exportConditions: {
            var conditions = MirrorExportPolicy.Conditions.idle
            conditions.onScreen = screen.value
            return conditions
        })
        defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first upload settles") {
            f.http.wire.requests.recaps.count == 1 && f.uploader.changeSignals > 0 && !f.uploader.changePending && !f.uploader.busy
        }
        screen.value = true
        let reads = try countMirrorReads(f)
        await f.uploader.refreshOnScreen()
        XCTAssertEqual(reads.value, 0, "coming back to an unchanged library reads nothing")

        try retitle(f, id, "Edited on screen")
        try await eventually("the change is seen") { f.uploader.changePending }
        XCTAssertGreaterThan(f.uploader.changeWakeDelay ?? 0, 500, "on screen the next read waits out the spacing")
        await f.uploader.refreshOnScreen()
        XCTAssertEqual(reads.value, 0, "no whole-library read on screen inside the spacing")
        XCTAssertEqual(f.http.wire.requests.recaps.count, 1)
    }

    /// Battery: off screen inside the wait, health that falls due goes on its own route without a whole-library read
    /// (it used to force one every health interval), and the stale snapshot uploads nothing else meanwhile.
    @MainActor func testOffScreenHealthGoesWithoutReadingTheLibrary() async throws {
        let screen = Box(true)
        let f = try Fixture(healthInterval: 0.3, offScreenReadInterval: 600, exportConditions: {
            var conditions = MirrorExportPolicy.Conditions.idle
            conditions.onScreen = screen.value
            return conditions
        })
        defer { f.uploader.stop() }
        let id = try f.seed()
        func health() -> Int { f.http.wire.requests.on("/v1/mirror/health").count }
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first upload and health settle") {
            f.http.wire.requests.recaps.count == 1 && health() >= 1 && f.uploader.changeSignals > 0
                && !f.uploader.changePending && f.uploader.readsInFlight == 0
        }
        screen.value = false
        let reads = try countMirrorReads(f)
        try retitle(f, id, "Edited off screen")
        try await eventually("the change is seen") { f.uploader.changePending }
        let sent = health()
        try await eventually("health falls due and goes while the read waits") { health() >= sent + 2 }
        XCTAssertEqual(reads.value, 0, "health needs no whole-library read")
        XCTAssertEqual(f.http.wire.requests.recaps.count, 1, "nothing uploads from the stale snapshot")
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/account").count, 1, "the account sets are not resent")
    }

    /// Release review #583: off screen, a commit that lands during a read may be missing from that snapshot. Account sets,
    /// the recap carrying them and profiles have no per-item database check, so they wait for a read with no commit
    /// during it; another recap's text still goes (it is checked against the database first). On screen they go at once.
    @MainActor func testOffScreenCommitDuringTheReadHoldsAccountSetsButNotText() async throws {
        let local = try QueueFixture(onDisk: true)
        let f = try Fixture(local: local); defer { f.uploader.stop() }
        let carrier = try f.seed(0), other = try f.seed(1)
        // The uploader's own pool on the same file, with a hook inside its library read (the trace runs on the reader).
        let armed = Box(false), writer = Box<RecapDatabase?>(nil), watched = Box<MirrorUploader?>(nil), before = Box(0)
        let path = try XCTUnwrap(local.path)
        let database = try RecapDatabase(path: path, onStatement: { sql in
            guard sql.contains(MirrorDocument.librarySQL), armed.value else { return }
            armed.value = false
            // A commit lands while this read runs (on another thread: the writer is not the reader) ...
            let committed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? writer.value?.queue.write { db in
                    try db.execute(sql: "UPDATE conversation SET end_time=end_time WHERE id=?", arguments: [carrier])
                }
                committed.signal()
            }
            committed.wait()
            // ... and the uploader sees it before this read is applied.
            for _ in 0..<500 {
                let seen = DispatchQueue.main.sync { MainActor.assumeIsolated { watched.value?.changeSignals ?? 0 } }
                if seen > before.value { break }
                usleep(10_000)
            }
        })
        writer.value = database
        let screen = Box(true)
        let uploader = MirrorUploader(database: database, http: f.http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!, defaults: f.defaults,
            exportConditions: {
                var conditions = MirrorExportPolicy.Conditions.idle
                conditions.onScreen = screen.value
                return conditions
            }, notifications: NotificationCenter(), changeDelay: 0.05, offScreenReadInterval: 600)
        defer { uploader.stop() }
        watched.value = uploader
        await uploader.bind(f.session); uploader.setEnabled(true)
        func puts(_ id: Int64) -> [URLRequest] { f.http.wire.requests.on("/v1/mirror/conversations/\(id)") }
        try await eventually("both recaps upload") {
            puts(carrier).count == 1 && puts(other).count == 1 && uploader.changeSignals > 0 && !uploader.changePending
                && uploader.readsInFlight == 0 && !uploader.busy
        }
        let accountSent = f.http.wire.requests.on("/v1/mirror/account").count

        screen.value = false
        // A new folder changes the account sets (and the recap carrying them); the other recap is retitled.
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('folder','Family',1)")
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                           arguments: ["{\"title\":\"Edited off screen\",\"gist\":\"Spring planting\"}", String(other)])
        }
        try await eventually("the change is seen") { uploader.changePending }
        before.value = uploader.changeSignals; armed.value = true
        await uploader.refresh()
        await uploader.drained()
        XCTAssertFalse(armed.value, "the commit landed during the read")
        XCTAssertEqual(puts(other).count, 2, "the other recap's text still goes")
        let body = try Self.json(puts(other).last)
        XCTAssertEqual(body["title"] as? String, "Edited off screen")
        XCTAssertEqual(f.http.wire.requests.on("/v1/mirror/account").count, accountSent, "the account sets wait for the next read")
        XCTAssertEqual(puts(carrier).count, 1, "so does the recap carrying them")

        screen.value = true
        uploader.cameOnScreen()
        try await eventually("on screen the account sets go") {
            f.http.wire.requests.on("/v1/mirror/account").count == accountSent + 1 && !uploader.busy
        }
    }

    /// A failed read applies nothing, so it must be retried without waiting for another commit.
    @MainActor func testFailedReadIsRetriedWithoutAnotherCommit() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        let uids = try await f.local.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,uid FROM segment").map { ($0["id"] as Int64, $0["uid"] as String?) }
        }
        // One commit edits the recap and breaks its transcript read (a segment without a uid).
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                           arguments: ["{\"title\":\"Edited\",\"gist\":\"Spring planting\"}", String(id)])
            try db.execute(sql: "UPDATE segment SET uid=NULL")
        }
        try await eventually("the read fails") { f.uploader.message == "Couldn’t read recaps. Try again." }
        let reads = try countMirrorReads(f)
        try await eventually("a failed read is retried with no new commit") { reads.value >= 2 }
        XCTAssertEqual(f.http.wire.requests.recaps.count, 1)
        // Once the data reads again, the edit uploads.
        try await f.local.database.queue.write { db in
            for (segment, uid) in uids { try db.execute(sql: "UPDATE segment SET uid=? WHERE id=?", arguments: [uid, segment]) }
        }
        try await eventually("the edit uploads") { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        let body = try Self.json(f.http.wire.requests.recaps.last)
        XCTAssertEqual(body["title"] as? String, "Edited")
    }

    /// Release review L3: a read that keeps failing (a corrupt row) backs off, doubling up to five minutes, instead of
    /// re-reading the whole library every few seconds for as long as the mirror is on. One good read resets it.
    @MainActor func testRepeatedReadFailuresBackOffAndAGoodReadResets() async throws {
        XCTAssertEqual(MirrorUploader.readRetryDelay(changeDelay: 5, failures: 0), 5)
        XCTAssertEqual(MirrorUploader.readRetryDelay(changeDelay: 5, failures: 1), 10)
        XCTAssertEqual(MirrorUploader.readRetryDelay(changeDelay: 5, failures: 3), 40)
        XCTAssertEqual(MirrorUploader.readRetryDelay(changeDelay: 5, failures: 5), 160)
        XCTAssertEqual(MirrorUploader.readRetryDelay(changeDelay: 5, failures: 6), 300, "capped at five minutes")
        XCTAssertEqual(MirrorUploader.readRetryDelay(changeDelay: 5, failures: 10_000), 300)
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        XCTAssertEqual(f.uploader.readFailures, 0)
        let uids = try await f.local.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,uid FROM segment").map { ($0["id"] as Int64, $0["uid"] as String?) }
        }
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                           arguments: ["{\"title\":\"Edited\",\"gist\":\"Spring planting\"}", String(id)])
            try db.execute(sql: "UPDATE segment SET uid=NULL")
        }
        try await eventually("failed reads are counted while they keep failing") { f.uploader.readFailures >= 3 }
        XCTAssertEqual(f.http.wire.requests.recaps.count, 1)
        try await f.local.database.queue.write { db in
            for (segment, uid) in uids { try db.execute(sql: "UPDATE segment SET uid=? WHERE id=?", arguments: [uid, segment]) }
        }
        try await eventually("the backed-off retry still reads and uploads the edit") { f.http.wire.requests.recaps.count == 2 && !f.uploader.busy }
        XCTAssertEqual(f.uploader.readFailures, 0, "a good read resets the backoff")
    }

    /// Must-pass (data loss, SYN-1): after a relaunch, bind's snapshot is empty until a library read applies. A read that
    /// keeps failing, with Try again in between, must never be taken for "every recap was deleted": no mirrored recap,
    /// audio or profile is deleted from the server, its receipt stays, and once reads work nothing is re-uploaded.
    @MainActor func testFailedFirstReadAfterRelaunchNeverDeletesTheMirror() async throws {
        let f = try Fixture()
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { f.http.wire.requests.recaps.count == 1 && !f.uploader.busy }
        f.uploader.stop()
        let uids = try await f.local.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,uid FROM segment").map { ($0["id"] as Int64, $0["uid"] as String?) }
        }
        // The library can't be read (a segment without a uid) when Recap starts again.
        try await f.local.database.queue.write { db in try db.execute(sql: "UPDATE segment SET uid=NULL") }
        let next = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!,
                                  defaults: f.defaults, changeDelay: 0.05); defer { next.stop() }
        await next.bind(f.session)
        XCTAssertEqual(next.readFailures, 1, "the first read fails")
        XCTAssertFalse(next.libraryLoaded)
        // The owner taps Try again: the worker pass reads again, that read fails too, and the pass ends.
        next.retry()
        await next.drained()
        XCTAssertGreaterThanOrEqual(next.readFailures, 1, "the retried read fails too")
        XCTAssertFalse(next.libraryLoaded)
        let deletes = { f.http.wire.requests.filter { $0.httpMethod == "DELETE" } }
        XCTAssertEqual(deletes().map { $0.url?.path ?? "" }, [], "an unread library is never reconciled as deleted")
        let saved = try XCTUnwrap(f.defaults.data(forKey: "mirror.\(f.session.accountID)"))
        let receipts = try XCTUnwrap((JSONSerialization.jsonObject(with: saved) as? [String: Any])?["receipts"] as? [String: String])
        XCTAssertNotNil(receipts[String(id)], "the receipt is kept")
        // Once the library reads again, the recap is still mirrored: nothing is deleted or sent again.
        try await f.local.database.queue.write { db in
            for (segment, uid) in uids { try db.execute(sql: "UPDATE segment SET uid=? WHERE id=?", arguments: [uid, segment]) }
        }
        next.retry()
        await next.drained()
        XCTAssertTrue(next.libraryLoaded, "a read applies")
        XCTAssertEqual(next.readFailures, 0)
        XCTAssertEqual(deletes().map { $0.url?.path ?? "" }, [])
        XCTAssertEqual(f.http.wire.requests.recaps.on("/v1/mirror/conversations/\(id)").count, 1, "the recap is not uploaded again")
    }

    /// Switching on saves the back-fill boundary with the switch, so a relaunch before the first read still back-fills.
    @MainActor func testBackfillBoundarySurvivesRelaunchBeforeTheFirstRead() async throws {
        let f = try Fixture()
        let id = try f.seed(processed: false)
        await f.uploader.bind(f.session)
        f.uploader.setEnabled(true)
        // Killed before the first read applies: the read and the worker are discarded.
        f.uploader.stop()
        let next = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, defaults: f.defaults); defer { next.stop() }
        await next.bind(f.session)
        try await eventually("the existing unprocessed conversation is back-filled") { f.http.wire.requests.recaps.count == 1 && !next.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.first?.url?.path, "/v1/mirror/conversations/\(id)")
        XCTAssertEqual(next.total, 1); XCTAssertEqual(next.completed, 1)
    }

    /// Privacy: a recap deleted while an upload of another recap is in flight must not start a new PUT
    /// from the old snapshot while the change read that drops it is still pending, and its previously mirrored
    /// copy must be deleted remotely once that read lands.
    @MainActor func testDeletedDuringInFlightUploadIsNotSentWhileItsReadIsPending() async throws {
        let local = try QueueFixture(onDisk: true)
        let path = try XCTUnwrap(local.path)
        // The deleted one is not yet processed, so deleting its row alone is valid: a processed one has items that
        // reference it (the app removes those first), as in `testDeletedConversationAsksTheServerToStopItsShares`.
        let first = try local.conversation([("Jane: Buy seeds", t0, t0 + 1_000)])
        try local.extract(first, extraction(title: "Garden", gist: "Spring planting",
                                            people: [("np1", "Jane")], threads: [("nt1", "Garden")],
                                            items: [XItem(kind: "promise", text: "Order seeds", person: "np1", thread: "nt1"),
                                                    XItem(text: "Plant lavender", thread: "nt1")]))
        let deletedStart = t0 + 600_000
        let deleted = try local.conversation([("Jane: Buy seeds", deletedStart, deletedStart + 1_000)])

        let armReadHold = Flag(), readEntered = Flag(), readGate = DispatchSemaphore(value: 0)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            guard armReadHold.value, sql.contains(MirrorDocument.librarySQL) else { return }
            armReadHold.value = false
            readEntered.value = true
            _ = readGate.wait(timeout: .now() + 5)
        })
        let http = ControlledMirrorHTTP()
        let defaults = UserDefaults(suiteName: "obs-delete-order-" + UUID().uuidString)!
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-user", created: false)
        let uploader = MirrorUploader(database: hookedDB, http: http, readPriority: .userInitiated,
                                      baseURL: URL(string: "https://fixture.invalid")!, defaults: defaults,
                                      exportConditions: { .idle }, notifications: NotificationCenter(), changeDelay: 0.05)

        var put1Suspended: CheckedContinuation<Void, Never>?
        var holdPut1 = false
        var recordingAttempts = false
        var postDelete = false
        var sendAttempts: [(method: String, path: String, postDelete: Bool)] = []
        defer {
            readGate.signal()
            put1Suspended?.resume(); put1Suspended = nil
            uploader.stop()
        }

        http.before = { request in
            let method = request.httpMethod ?? ""
            let reqPath = request.url?.path ?? ""
            if recordingAttempts {
                sendAttempts.append((method, reqPath, postDelete))
            }
            if holdPut1, method == "PUT", reqPath == "/v1/mirror/conversations/\(first)" {
                holdPut1 = false
                await withCheckedContinuation { put1Suspended = $0 }
            }
        }

        // 1. Settle observation and initial backfill uploads for both recaps so carrier freshness is established.
        await uploader.bind(session); uploader.setEnabled(true)
        try await eventually("initial uploads and observation settle") {
            http.wire.requests.on("/v1/mirror/conversations/\(first)").count == 1
                && http.wire.requests.on("/v1/mirror/conversations/\(deleted)").count == 1
                && uploader.changeSignals > 0 && !uploader.changePending
                && uploader.readsInFlight == 0 && !uploader.busy
        }

        // 2. Record baseline, then make both recaps pending in one transaction while keeping `deleted` deletable.
        let wireBaseline = http.wire.requests.count
        recordingAttempts = true
        holdPut1 = true
        try await hookedDB.queue.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='Jane: Buy seeds v2'")
        }
        try await eventually("PUT for first recap is held in flight") {
            put1Suspended != nil && !uploader.changePending && uploader.readsInFlight == 0
        }
        let firstNewPuts = sendAttempts
            .filter { $0.method == "PUT" && $0.path.hasPrefix("/v1/mirror/conversations/") }
            .map { URL(string: "https://fixture.invalid" + $0.path)?.lastPathComponent ?? "" }
        XCTAssertEqual(firstNewPuts, [String(first)], "Carrier recap 1 must be the first new conversation PUT attempt")

        // 3. Delete recap 2 while PUT 1 is in flight and hold the resulting change read at a bounded barrier.
        armReadHold.value = true
        try await hookedDB.queue.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time>=?", arguments: [Double(deletedStart) / 1000])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [deleted])
        }
        postDelete = true
        try await eventually("change read enters librarySQL and holds") { readEntered.value && uploader.readsInFlight > 0 }

        // 4. Release PUT 1: the worker must queue behind the pending change read instead of starting PUT 2.
        put1Suspended?.resume(); put1Suspended = nil
        let postBaselineRecaps = { Array(http.wire.requests.dropFirst(wireBaseline)).recaps }
        try await eventually("worker waits behind pending change read") {
            postBaselineRecaps().count == 1 && uploader.readsInFlight >= 2
        }
        XCTAssertEqual(postBaselineRecaps().count, 1)
        XCTAssertFalse(sendAttempts.contains { $0.method == "PUT" && $0.path == "/v1/mirror/conversations/\(deleted)" },
                       "No PUT for deleted recap 2 may be attempted while the change read is pending")

        // 5. Release the change read and settle: no new PUT for 2, and already-mirrored 2 is deleted remotely.
        readGate.signal()
        try await eventually("settled after delete read") {
            uploader.readsInFlight == 0 && !uploader.changePending && !uploader.busy
        }
        let postBaseline = Array(http.wire.requests.dropFirst(wireBaseline)).recaps
        let puts = postBaseline.filter { $0.httpMethod == "PUT" }.compactMap { $0.url?.lastPathComponent }
        let deletes = postBaseline.filter { $0.httpMethod == "DELETE" && $0.url?.lastPathComponent == String(deleted) }
        XCTAssertEqual(puts, [String(first)])
        XCTAssertFalse(puts.contains(String(deleted)))
        XCTAssertFalse(sendAttempts.contains { $0.postDelete && $0.method == "PUT" && $0.path == "/v1/mirror/conversations/\(deleted)" })
        XCTAssertEqual(deletes.count, 1, "Previously mirrored recap 2 must be deleted remotely")
        XCTAssertEqual(deletes.first?.value(forHTTPHeaderField: "X-Recap-Deleted"), "1")
    }

    /// Reproduces the carrier-skipped ordering deterministically: when carrier recap 1 waits for `setsCurrent`,
    /// non-carrier recap 2 can legally enter PUT before deletion. If recap 2 is then deleted while that pre-delete
    /// PUT is already in flight, no post-delete PUT for 2 may start and the uploader must delete 2 remotely afterwards.
    @MainActor func testPreDeleteInFlightNonCarrierUploadDeletesRemotelyAfterDeletion() async throws {
        let local = try QueueFixture(onDisk: true)
        let path = try XCTUnwrap(local.path)
        let first = try local.conversation([("Jane: Buy seeds", t0, t0 + 1_000)])
        try local.extract(first, extraction(title: "Garden", gist: "Spring planting",
                                            people: [("np1", "Jane")], threads: [("nt1", "Garden")],
                                            items: [XItem(kind: "promise", text: "Order seeds", person: "np1", thread: "nt1"),
                                                    XItem(text: "Plant lavender", thread: "nt1")]))
        let deletedStart = t0 + 600_000
        let deleted = try local.conversation([("Jane: Buy seeds", deletedStart, deletedStart + 1_000)])

        // Commit a harmless touch during the first library read so `readStartedAtRevision != postReadRevision`,
        // forcing `setsCurrent == false` on that pass: carrier 1 waits while non-carrier 2 starts first.
        let armCommitDuringRead = Flag()
        armCommitDuringRead.value = true
        let writerBox = Box<RecapDatabase?>(nil)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            guard armCommitDuringRead.value, sql.contains(MirrorDocument.librarySQL) else { return }
            armCommitDuringRead.value = false
            let committed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? writerBox.value?.queue.write { db in
                    try db.execute(sql: "UPDATE conversation SET end_time=end_time WHERE id=?", arguments: [first])
                }
                committed.signal()
            }
            _ = committed.wait(timeout: .now() + 5)
        })
        writerBox.value = hookedDB

        let http = ControlledMirrorHTTP()
        let defaults = UserDefaults(suiteName: "obs-predelete-noncarrier-" + UUID().uuidString)!
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-user", created: false)
        let uploader = MirrorUploader(database: hookedDB, http: http, readPriority: .userInitiated,
                                      baseURL: URL(string: "https://fixture.invalid")!, defaults: defaults,
                                      exportConditions: { .idle }, notifications: NotificationCenter(), changeDelay: 0.05)

        var put2Suspended: CheckedContinuation<Void, Never>?
        var holdPut2 = true
        var postDelete = false
        var sendAttempts: [(method: String, path: String, postDelete: Bool)] = []
        defer {
            put2Suspended?.resume(); put2Suspended = nil
            uploader.stop()
        }

        http.before = { request in
            let method = request.httpMethod ?? ""
            let reqPath = request.url?.path ?? ""
            sendAttempts.append((method, reqPath, postDelete))
            if holdPut2, method == "PUT", reqPath == "/v1/mirror/conversations/\(deleted)" {
                holdPut2 = false
                await withCheckedContinuation { put2Suspended = $0 }
            }
        }

        await uploader.bind(session); uploader.setEnabled(true)
        try await eventually("pre-delete PUT 2 enters flight while carrier 1 waits for fresh setsCurrent") {
            put2Suspended != nil
        }
        let preDeleteConvoPuts = sendAttempts
            .filter { !$0.postDelete && $0.method == "PUT" && $0.path.hasPrefix("/v1/mirror/conversations/") }
            .map { URL(string: "https://fixture.invalid" + $0.path)?.lastPathComponent ?? "" }
        XCTAssertEqual(preDeleteConvoPuts, [String(deleted)],
                       "Non-carrier 2 enters PUT before carrier 1 while setsCurrent is false")

        // Delete recap 2 while its pre-delete PUT is suspended in flight, then release that PUT.
        try await hookedDB.queue.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time>=?", arguments: [Double(deletedStart) / 1000])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [deleted])
        }
        postDelete = true
        put2Suspended?.resume(); put2Suspended = nil

        try await eventually("remote delete of 2 and upload of carrier 1 settle") {
            http.wire.requests.recaps.contains(where: { $0.httpMethod == "DELETE" && $0.url?.lastPathComponent == String(deleted) })
                && http.wire.requests.recaps.contains(where: { $0.httpMethod == "PUT" && $0.url?.lastPathComponent == String(first) })
                && uploader.readsInFlight == 0 && !uploader.changePending && !uploader.busy
        }

        let wirePuts = http.wire.requests.recaps.filter { $0.httpMethod == "PUT" }.compactMap { $0.url?.lastPathComponent }
        XCTAssertEqual(wirePuts, [String(deleted), String(first)],
                       "Wire order reflects pre-delete PUT 2 completing before carrier PUT 1")
        XCTAssertFalse(sendAttempts.contains { $0.postDelete && $0.method == "PUT" && $0.path == "/v1/mirror/conversations/\(deleted)" },
                       "No new PUT for 2 may start after deletion")
        let deleteRequests = http.wire.requests.recaps.filter {
            $0.httpMethod == "DELETE" && $0.url?.lastPathComponent == String(deleted)
        }
        XCTAssertEqual(deleteRequests.count, 1, "Pre-delete in-flight PUT 2 must be cleaned up with a remote DELETE")
        XCTAssertEqual(deleteRequests.first?.value(forHTTPHeaderField: "X-Recap-Deleted"), "1")
    }

    /// The change signal must cover every table `readAll` reads, or a change could go unseen.
    @MainActor func testChangeSignalCoversEveryTableTheMirrorReads() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed(); _ = try f.seed(1, processed: false)
        _ = try learnFromFirstLine(f, conversation: id)
        let store = f.local.store, root = FileManager.default.temporaryDirectory
        try f.local.database.queue.writeWithoutTransaction { db in
            var statements = Set<String>()
            db.trace { event in
                guard case let .statement(statement) = event, !statement.sql.hasPrefix("--") else { return }
                statements.insert(statement.sql)
            }
            let snapshot = try MirrorDocument.readAll(db, store: store, audioRoot: root)
            db.trace()
            XCTAssertEqual(snapshot.documents.count, 2)
            XCTAssertFalse(snapshot.profiles.isEmpty)
            var read = DatabaseRegion()
            for sql in statements { try read.formUnion(db.makeStatement(sql: sql).databaseRegion) }
            let observed = try MirrorDocument.changeRegion.databaseRegion(db)
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
            for table in ["conversation", "transcript_chunk", "segment", "summary", "item", "person", "thread", "profile_fact"] {
                XCTAssertTrue(read.isModified(byEventsOfKind: .delete(tableName: table)), "the trace saw \(table)")
            }
            // SRVAUD1: whether the server holds a recap's audio is read but deliberately not observed (unreadTables).
            for table in tables where read.isModified(byEventsOfKind: .delete(tableName: table)) && table != "server_processing" {
                XCTAssertTrue(observed.isModified(byEventsOfKind: .delete(tableName: table)), "\(table) is read but not observed")
            }
            for table in MirrorDocument.unreadTables {
                XCTAssertFalse(observed.isModified(byEventsOfKind: .delete(tableName: table)), "\(table) is not observed")
            }
        }
    }

    /// BAT2: account bookkeeping in `profile` must not wake a library read, because the read never selects it.
    /// A recap edit still triggers a read.
    @MainActor func testCommitOutsideTheReadRegionWakesNoRead() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first upload settles") {
            f.http.wire.requests.recaps.count == 1 && f.uploader.changeSignals > 0 && !f.uploader.changePending
                && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let reads = try countMirrorReads(f), signals = f.uploader.changeSignals, checks = f.uploader.changeChecks
        try await f.local.database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO profile(id,uid,display_name,color,created_at,upload_on_cellular) VALUES(1,'fixture','Recap','Cyan',1,1)")
            try db.execute(sql: "UPDATE profile SET events_seen=COALESCE(events_seen,0)+1 WHERE id=1")
        }
        // The observation's value for that commit arrives and is judged; no sleep, so no race is papered over.
        try await eventually("the commit is checked") { f.uploader.changeChecks > checks }
        XCTAssertEqual(f.uploader.changeSignals, signals, "a write the read never selects is not a change")
        XCTAssertFalse(f.uploader.changePending)
        XCTAssertEqual(reads.value, 0)

        try retitle(f, id, "Edited after the bookkeeping")
        try await eventually("the edit reads and uploads") { f.http.wire.requests.recaps.count == 2 && !f.uploader.changePending && !f.uploader.busy }
        XCTAssertEqual(reads.value, 1)
        let body = try Self.json(f.http.wire.requests.recaps.last)
        XCTAssertEqual(body["title"] as? String, "Edited after the bookkeeping")
    }

    /// BAT2: the region the uploader records is the one the statements of `readAll` select, and it covers what a recap
    /// document is built from.
    @MainActor func testRecordedRegionMatchesTheStatementsReadAllRuns() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        _ = try f.seed()
        let store = f.local.store, root = FileManager.default.temporaryDirectory
        try f.local.database.queue.writeWithoutTransaction { db in
            let recorded = try MirrorDocument.readAllRecordingRegion(db, store: store, audioRoot: root)
            let snapshot = recorded.snapshot, region = recorded.region
            XCTAssertEqual(snapshot.documents, try MirrorDocument.readAll(db, store: store, audioRoot: root).documents)
            for table in ["conversation", "transcript_chunk", "segment", "summary", "item", "person", "thread"] {
                XCTAssertTrue(region.isModified(byEventsOfKind: .insert(tableName: table)), table)
            }
            XCTAssertFalse(region.isModified(byEventsOfKind: .insert(tableName: "profile")), "profile is never read")
        }
    }

    /// Bugbot on #717: a change GRDB cannot describe row by row (`notifyChanges(in:)`, as after a restore copy) still wakes a read.
    func testUndescribedChangeInTheRegionIsRelevant() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in try db.execute(sql: "CREATE TABLE conversation(id INTEGER PRIMARY KEY, title TEXT)") }
        let tables = MirrorChangeTables()
        queue.add(transactionObserver: tables, extent: .observerLifetime)
        tables.markInstalled()
        let region = try queue.read { db in try db.makeStatement(sql: "SELECT title FROM conversation").databaseRegion }
        tables.adopt(region)
        _ = tables.takeRelevant()
        try queue.write { db in try db.notifyChanges(in: Table("conversation")) }
        XCTAssertTrue(tables.takeRelevant())
        try queue.write { db in try db.notifyChanges(in: .fullDatabase) }
        XCTAssertTrue(tables.takeRelevant())
    }
}

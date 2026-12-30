import XCTest
import GRDB
@testable import Recap

/// Regression tests for shipped MirrorUploader sync/consent races (findings 1, 2, 4):
/// 1. Enabled bind must hold account, carrier, and profile PUTs until post-observation writer-serialized freshness passes,
///    while preserving unrelated eligible text throughput.
/// 2. Region widening must block stale widened-region documents from checkpointing or transmitting and force a fresh rebuild,
///    while preserving out-of-region write filtering.
/// 4. Queued observer setup must never recreate the journal, region sidecar, or checkpoint after disable or sign-out.
final class MirrorSyncConsentTests: XCTestCase {
    private let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-user", created: false)

    @MainActor private func eventually(_ reason: String = "uploader settled", _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(reason)
    }

    private func seed(_ local: QueueFixture, _ index: Int64 = 0, title: String = "Garden", text: String = "Nora Chen: Buy seeds") throws -> Int64 {
        let start = t0 + index * 600_000
        let id = try local.conversation([(text, start, start + 1_000)])
        try local.extract(id, extraction(
            title: title,
            gist: "Spring planting",
            people: [("np1", "Nora Chen")],
            threads: [("nt1", "Garden")],
            items: [XItem(kind: "promise", text: "Order seeds", person: "np1", thread: "nt1")]
        ))
        return id
    }

    private func retitle(_ database: RecapDatabase, _ id: Int64, _ title: String) throws {
        try database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?",
                           arguments: ["{\"title\":\"\(title)\",\"gist\":\"Spring planting\"}", String(id)])
        }
    }

    private func addAskFile(_ database: RecapDatabase, id fileID: Int64, uid: String, title: String, citing conversationID: Int64) throws {
        try database.queue.write { db in
            let segment = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment ORDER BY id LIMIT 1"))
            let span = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time, end_time FROM conversation WHERE id=?", arguments: [conversationID]))
            let start: Int64 = span["start_time"]
            let end: Int64 = span["end_time"]
            try db.execute(sql: """
                INSERT INTO made_item(id, uid, kind, title, spec, spec_version, created_at)
                VALUES(?, ?, 'document', ?, 'Quotes the recap', 1, 1)
                """, arguments: [fileID, uid, title])
            try db.execute(sql: """
                INSERT INTO made_item_source(made_item_id, ref, segment_id, start_time, end_time, quote)
                VALUES(?, 'a1', ?, ?, ?, 'quote')
                """, arguments: [fileID, segment, start, end])
        }
    }

    private func containsAskFile(_ requests: [URLRequest], uid: String) throws -> Bool {
        for request in requests where request.httpMethod == "PUT" {
            let body = try MirrorUploaderTests.json(request)
            let files = (body["ask_files"] as? [[String: Any]]) ?? []
            if files.contains(where: { $0["uid"] as? String == uid }) { return true }
        }
        return false
    }

    private func regionSidecarPath(for dbPath: String) -> String {
        URL(fileURLWithPath: dbPath + MirrorChangeTables.journalSuffix).deletingPathExtension().path + "-region.json"
    }

    /// Finding 1: On an already-enabled bind, a privacy commit that lands during the bind read (before observation
    /// delivers) must never let `/v1/mirror/account`, a still-shareable carrier recap, or a profile upload the
    /// withdrawn Ask file or private-sourced profile fact; unrelated eligible text and the later corrected
    /// projection must still upload cleanly without spin.
    @MainActor func testEnabledBindPrivacyCommitDuringReadBlocksStaleAccountCarrierAndProfileThenSyncsSafely() async throws {
        let local = try QueueFixture(onDisk: true)
        let defaults = UserDefaults(suiteName: "sync-consent-f1-" + UUID().uuidString)!
        let setupHTTP = ControlledMirrorHTTP()

        // ID ordering: carrierID is lowest (carries account_projection), privateSourceID is middle, unrelatedID is last.
        let carrierID = try seed(local, 0, title: "Carrier recap", text: "Ivy Brooks: Review notes")
        let privateSourceID = try seed(local, 1, title: "Private source", text: "Nora Chen: Buy seeds")
        let unrelatedID = try seed(local, 2, title: "Unrelated recap", text: "Dana Whitfield: Walk the trail")

        // Establish an already-enabled mirror account in defaults with initial recaps synced.
        let setup = MirrorUploader(
            database: local.database,
            http: setupHTTP,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            wholeLibraryReadInterval: 1800
        )
        await setup.bind(session)
        setup.setEnabled(true)
        try await eventually("initial setup settles") {
            setupHTTP.wire.requests.on("/v1/mirror/conversations/\(carrierID)").count == 1
                && setupHTTP.wire.requests.on("/v1/mirror/conversations/\(privateSourceID)").count == 1
                && setupHTTP.wire.requests.on("/v1/mirror/conversations/\(unrelatedID)").count == 1
                && !setup.changePending && setup.readsInFlight == 0 && !setup.busy
        }
        await setup.refresh(.request)
        await setup.drained()
        setup.checkpointsSaved()
        setup.stop()

        // While stopped: add a withdrawn-to-be Ask file citing privateSourceID, a safe Ask file citing unrelatedID,
        // a profile fact sourced only from privateSourceID, and edits to both carrierID and unrelatedID.
        try addAskFile(local.database, id: 90, uid: "withdrawn-file", title: "Withdrawn Draft", citing: privateSourceID)
        try addAskFile(local.database, id: 91, uid: "safe-file", title: "Safe Draft", citing: unrelatedID)
        try await local.database.queue.write { db in
            let nora = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE name='Nora Chen'"))
            let rev = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [privateSourceID]))
            let line = try XCTUnwrap(try ConversationTranscript.read(db, conversationID: privateSourceID, store: local.store)?.lines.first)
            let source = ProfileStore.Source(
                conversationID: privateSourceID,
                transcriptRev: rev,
                segmentID: line.segmentID,
                start: line.startTime,
                end: line.endTime,
                lineKey: MirrorProfiles.Conversation.lineKey(line),
                sentence: "Buy seeds",
                speakerLabel: "Nora Chen"
            )
            _ = try ProfileStore(database: local.database).applyLearned(db, conversationID: privateSourceID, transcriptRev: rev, candidates: [
                ProfileStore.Candidate(
                    personID: nora,
                    field: "garden",
                    displayValue: "Private Seeds",
                    normalizedValue: nil,
                    unit: nil,
                    observedOn: nil,
                    observedPrecision: nil,
                    source: source
                )
            ])
        }
        try retitle(local.database, carrierID, "Carrier edited")
        try retitle(local.database, unrelatedID, "Unrelated edited")

        // Reopen on a separate pool with a reader hook that pauses the already-enabled bind read and commits
        // a privacy rule on privateSourceID while the bind snapshot is open (adapted from #583).
        let path = try XCTUnwrap(local.path)
        let armed = Flag()
        armed.value = true
        let committedDuringBind = Flag()
        let writer = Box<RecapDatabase?>(nil)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            guard sql.contains(MirrorDocument.librarySQL), armed.value else { return }
            armed.value = false
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.signal() }
                try? writer.value?.queue.write { db in
                    guard let span = try Row.fetchOne(db, sql: "SELECT start_time, end_time FROM conversation WHERE id=?", arguments: [privateSourceID]) else { return }
                    let start: Int64 = span["start_time"]
                    let end: Int64 = span["end_time"]
                    try db.execute(sql: """
                        INSERT INTO rule_processing_interval(rule_id, start_time, end_time, private_level, priority)
                        VALUES('private-bind-f1', ?, ?, 'noCloudAIOrClaude', 0)
                        """, arguments: [start, end])
                    committedDuringBind.value = true
                }
            }
            _ = done.wait(timeout: .now() + 5)
        })
        writer.value = hookedDB

        let http = ControlledMirrorHTTP()
        let uploader = MirrorUploader(
            database: hookedDB,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            wholeLibraryReadInterval: 1800
        )
        defer { uploader.stop() }

        await uploader.bind(session)
        XCTAssertTrue(committedDuringBind.value, "privacy rule must commit during the already-enabled bind read")

        try await eventually("post-observation refresh deletes private recap and syncs safe state") {
            let deletedPrivate = http.wire.requests.contains {
                $0.httpMethod == "DELETE" && $0.url?.path == "/v1/mirror/conversations/\(privateSourceID)"
            }
            let uploadedUnrelated = http.wire.requests.on("/v1/mirror/conversations/\(unrelatedID)").contains {
                (try? MirrorUploaderTests.json($0)["title"] as? String) == "Unrelated edited"
            }
            let uploadedCarrier = http.wire.requests.on("/v1/mirror/conversations/\(carrierID)").contains {
                (try? MirrorUploaderTests.json($0)["title"] as? String) == "Carrier edited"
            }
            let syncedSafeAccount = (try? self.containsAskFile(http.wire.requests.on("/v1/mirror/account"), uid: "safe-file")) == true
            return deletedPrivate && uploadedUnrelated && uploadedCarrier && syncedSafeAccount
                && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
        }

        // Neither /v1/mirror/account nor any conversation route (including still-shareable carrierID) ever carried withdrawn-file.
        XCTAssertFalse(try containsAskFile(http.wire.requests.on("/v1/mirror/account"), uid: "withdrawn-file"),
                       "withdrawn Ask file must never reach /v1/mirror/account")
        XCTAssertFalse(try containsAskFile(http.wire.requests.recaps, uid: "withdrawn-file"),
                       "withdrawn Ask file must never ride on a still-shareable carrier recap")

        // Profile PUTs must never carry the fact sourced solely from privateSourceID.
        let profilePuts = http.wire.requests.filter {
            $0.httpMethod == "PUT" && ($0.url?.path.hasPrefix("/v1/mirror/people/") == true)
        }
        for put in profilePuts {
            let body = try MirrorUploaderTests.json(put)
            let facts = (body["facts"] as? [[String: Any]]) ?? []
            XCTAssertFalse(facts.contains { $0["value"] as? String == "Private Seeds" },
                           "private-sourced profile fact must never upload")
        }

        XCTAssertEqual(uploader.readFailures, 0)
        XCTAssertLessThanOrEqual(uploader.libraryReads, 5, "must converge cleanly without retry spin")
    }

    /// Finding 1 (throttled off-screen bind): even when off-screen throttling holds a second read back,
    /// unrelated eligible non-carrier text still uploads immediately while stale account/carrier/profile
    /// remain blocked until a clean post-observation read runs on screen.
    @MainActor func testEnabledBindOffScreenCommitHoldsAccountSetsWhileAllowingUnrelatedText() async throws {
        let local = try QueueFixture(onDisk: true)
        let defaults = UserDefaults(suiteName: "sync-consent-f1-offscreen-" + UUID().uuidString)!
        let setupHTTP = ControlledMirrorHTTP()

        let carrierID = try seed(local, 0, title: "Carrier recap", text: "Ivy Brooks: Review notes")
        let privateSourceID = try seed(local, 1, title: "Private source", text: "Nora Chen: Buy seeds")
        let unrelatedID = try seed(local, 2, title: "Unrelated recap", text: "Dana Whitfield: Walk the trail")

        let setup = MirrorUploader(
            database: local.database,
            http: setupHTTP,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05
        )
        await setup.bind(session)
        setup.setEnabled(true)
        try await eventually("initial setup settles") {
            setupHTTP.wire.requests.recaps.count == 3 && !setup.changePending && setup.readsInFlight == 0 && !setup.busy
        }
        setup.stop()

        try addAskFile(local.database, id: 92, uid: "withdrawn-offscreen", title: "Withdrawn Offscreen", citing: privateSourceID)
        try addAskFile(local.database, id: 93, uid: "safe-offscreen", title: "Safe Offscreen", citing: unrelatedID)
        try retitle(local.database, unrelatedID, "Unrelated offscreen edit")

        let path = try XCTUnwrap(local.path)
        let armed = Flag()
        armed.value = true
        let writer = Box<RecapDatabase?>(nil)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            guard sql.contains(MirrorDocument.librarySQL), armed.value else { return }
            armed.value = false
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.signal() }
                try? writer.value?.queue.write { db in
                    guard let span = try Row.fetchOne(db, sql: "SELECT start_time, end_time FROM conversation WHERE id=?", arguments: [privateSourceID]) else { return }
                    let start: Int64 = span["start_time"]
                    let end: Int64 = span["end_time"]
                    try db.execute(sql: """
                        INSERT INTO rule_processing_interval(rule_id, start_time, end_time, private_level, priority)
                        VALUES('private-bind-f1-offscreen', ?, ?, 'noCloudAIOrClaude', 0)
                        """, arguments: [start, end])
                }
            }
            _ = done.wait(timeout: .now() + 5)
        })
        writer.value = hookedDB

        let screen = Box(false)
        let http = ControlledMirrorHTTP()
        let uploader = MirrorUploader(
            database: hookedDB,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: {
                var conditions = MirrorExportPolicy.Conditions.idle
                conditions.onScreen = screen.value
                return conditions
            },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            offScreenReadInterval: 600,
            onScreenReadInterval: 0
        )
        defer { uploader.stop() }

        await uploader.bind(session)

        // Unrelated eligible non-carrier text uploads promptly while off-screen throttling keeps stale account sets held.
        try await eventually("unrelated eligible text uploads") {
            http.wire.requests.on("/v1/mirror/conversations/\(unrelatedID)").contains {
                (try? MirrorUploaderTests.json($0)["title"] as? String) == "Unrelated offscreen edit"
            } && !uploader.busy
        }
        XCTAssertFalse(try containsAskFile(http.wire.requests, uid: "withdrawn-offscreen"),
                       "withdrawn Ask file must never leak on off-screen bind")

        // Coming on screen runs the fresh read and uploads the corrected projection without withdrawn-offscreen.
        screen.value = true
        uploader.cameOnScreen()
        try await eventually("corrected projection uploads on screen") {
            let syncedSafe = (try? self.containsAskFile(http.wire.requests.on("/v1/mirror/account"), uid: "safe-offscreen")) == true
            return syncedSafe && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
        }
        XCTAssertFalse(try containsAskFile(http.wire.requests, uid: "withdrawn-offscreen"))
    }

    /// Finding 2: Starting from an empty mirrored library (region excludes `calendar_event`), gaining the first
    /// calendar-linked recap widens the region. If Calendar Sync removes an attendee while that widening read's
    /// snapshot is open, the old attendee name must never reach the wire or disk checkpoint; a forced fresh rebuild
    /// must persist the corrected document across reopen, and an unrelated out-of-region write must still cost no read.
    @MainActor func testWidenedCalendarRegionBlocksStaleAttendeeForcesRebuildAndKeepsOutOfRegionFilter() async throws {
        let local = try QueueFixture(onDisk: true)
        let defaults = UserDefaults(suiteName: "sync-consent-f2-" + UUID().uuidString)!
        let path = try XCTUnwrap(local.path)

        let armed = Flag()
        let removedAttendee = Flag()
        let writer = Box<RecapDatabase?>(nil)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            guard armed.value, sql.contains("FROM calendar_event e JOIN conversation c") else { return }
            armed.value = false
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.signal() }
                try? writer.value?.queue.write { db in
                    // Calendar Sync removes Dana Whitfield while keeping conversation.calendar_event_id = 7 intact.
                    try db.execute(sql: "UPDATE calendar_event SET attendees=? WHERE id=7",
                                   arguments: ["[\"Nora Chen\"]"])
                    removedAttendee.value = true
                }
            }
            _ = done.wait(timeout: .now() + 5)
        })
        writer.value = hookedDB

        let http = ControlledMirrorHTTP()
        let uploader = MirrorUploader(
            database: hookedDB,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            wholeLibraryReadInterval: 1800
        )
        defer { uploader.stop() }

        // Empty mirrored library: initial read adopts a region that does NOT include `calendar_event`.
        await uploader.bind(session)
        uploader.setEnabled(true)
        try await eventually("empty library settles") {
            !http.wire.requests.on("/v1/mirror/account").isEmpty
                && uploader.changeSignals > 0 && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
        }

        // Enable Calendar, create the first calendar-linked recap with two attendees, and arm the widening-read hook.
        let id = try seed(local, 0, title: "Planning", text: "Nora Chen: Review schedule")
        try await hookedDB.queue.write { db in
            try AccountSettings.set(db, value: true, forKey: CalendarPreferences.enabledKey)
            try db.execute(sql: """
                INSERT INTO calendar_event(id, event_id, occurrence, title, start_time, end_time, attendees, notes)
                VALUES(7, 'cal-f2', 0, 'Garden Sync', ?, ?, ?, '')
                """, arguments: [t0, t0 + 1_000, "[\"Dana Whitfield\",\"Nora Chen\"]"])
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=7 WHERE id=?", arguments: [id])
        }
        armed.value = true

        try await eventually("forced rebuild uploads corrected calendar document") {
            !http.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty
                && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
        }
        XCTAssertTrue(removedAttendee.value, "attendee removal must commit during the widening read")

        // The removed attendee name must NEVER have been transmitted on the wire.
        let puts = http.wire.requests.on("/v1/mirror/conversations/\(id)").filter { $0.httpMethod == "PUT" }
        XCTAssertFalse(puts.isEmpty)
        for put in puts {
            let body = try MirrorUploaderTests.json(put)
            let meeting = try XCTUnwrap(body[MirrorDocument.calendarKey] as? [String: Any])
            let attendees = (meeting["attendees"] as? [String]) ?? []
            XCTAssertFalse(attendees.contains("Dana Whitfield"), "stale attendee from widened read must never reach the wire")
            XCTAssertEqual(attendees, ["Nora Chen"])
        }

        // Out-of-region commit (profile bookkeeping) must still cost zero reads after widening.
        let readsBeforeProfile = uploader.libraryReads
        let checksBeforeProfile = uploader.changeChecks
        try await hookedDB.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO profile(id,uid,display_name,color,created_at,upload_on_cellular) VALUES(1,'fixture','Recap','Cyan',1,1)")
            try db.execute(sql: "UPDATE profile SET events_seen=COALESCE(events_seen,0)+1 WHERE id=1")
        }
        try await eventually("out-of-region commit is checked") { uploader.changeChecks > checksBeforeProfile }
        XCTAssertEqual(uploader.libraryReads, readsBeforeProfile, "unrelated out-of-region write must cost no read")

        // Checkpoint saved on disk holds the corrected document and survives reopen without resending or bringing back Dana Whitfield.
        uploader.checkpointsSaved()
        uploader.stop()
        try local.database.queue.close()
        try hookedDB.queue.close()
        try local.reopen()

        let relaunchHTTP = ControlledMirrorHTTP()
        let relaunched = MirrorUploader(
            database: local.database,
            http: relaunchHTTP,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            wholeLibraryReadInterval: 1800
        )
        defer { relaunched.stop() }

        await relaunched.bind(session)
        try await eventually("relaunch settles from corrected checkpoint") {
            !relaunched.changePending && relaunched.readsInFlight == 0 && !relaunched.busy
        }
        XCTAssertEqual(relaunched.resumedReads, 1)
        XCTAssertEqual(relaunched.lastRebuilt, 0, "corrected document is reused cleanly from checkpoint")
        XCTAssertTrue(relaunchHTTP.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty,
                      "reopened mirror matches server receipt and sends no redundant PUT")

        // Force a fresh upload on a clean account state or verify the on-disk DB snapshot matches without Dana Whitfield.
        let snapshot = try await local.database.queue.read { try MirrorDocument.readAll($0, store: local.store) }
        let doc = try XCTUnwrap(snapshot.documents[String(id)])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: doc) as? [String: Any])
        let meeting = try XCTUnwrap(json[MirrorDocument.calendarKey] as? [String: Any])
        XCTAssertEqual(meeting["attendees"] as? [String], ["Nora Chen"])
    }

    /// Finding 2 (throttled off-screen widening): while off-screen throttling defers the forced rebuild,
    /// the widened snapshot never transmits the stale attendee, never checkpoints stale bytes (and discards
    /// prior checkpoint so off-screen relaunch cannot reuse stale cache), never spins, and forces a full
    /// (non-partial) rebuild once on screen.
    @MainActor func testWidenedCalendarRegionWhileThrottledOffScreenNeverSendsOrReusesCacheAndRebuildsFullOnScreen() async throws {
        let local = try QueueFixture(onDisk: true)
        let defaults = UserDefaults(suiteName: "sync-consent-f2-throttled-" + UUID().uuidString)!
        let path = try XCTUnwrap(local.path)

        let armed = Flag()
        let removedAttendee = Flag()
        let writer = Box<RecapDatabase?>(nil)
        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            guard armed.value, sql.contains("FROM calendar_event e JOIN conversation c") else { return }
            armed.value = false
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.signal() }
                try? writer.value?.queue.write { db in
                    try db.execute(sql: "UPDATE calendar_event SET attendees=? WHERE id=8",
                                   arguments: ["[\"Nora Chen\"]"])
                    removedAttendee.value = true
                }
            }
            _ = done.wait(timeout: .now() + 5)
        })
        writer.value = hookedDB

        let screen = Box(true)
        let http = ControlledMirrorHTTP()
        let uploader = MirrorUploader(
            database: hookedDB,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: {
                var conditions = MirrorExportPolicy.Conditions.idle
                conditions.onScreen = screen.value
                return conditions
            },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            offScreenReadInterval: 600,
            onScreenReadInterval: 0,
            wholeLibraryReadInterval: 1800
        )
        defer { uploader.stop() }

        // Empty mirrored library settles on screen, adopting a region without `calendar_event`.
        await uploader.bind(session)
        uploader.setEnabled(true)
        try await eventually("empty library settles") {
            !http.wire.requests.on("/v1/mirror/account").isEmpty
                && uploader.changeSignals > 0 && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
        }

        // Go off screen with 600s throttling, add the calendar-linked recap, and run the widening read explicitly.
        screen.value = false
        let id = try seed(local, 0, title: "Offscreen Planning", text: "Nora Chen: Review schedule")
        try await hookedDB.queue.write { db in
            try AccountSettings.set(db, value: true, forKey: CalendarPreferences.enabledKey)
            try db.execute(sql: """
                INSERT INTO calendar_event(id, event_id, occurrence, title, start_time, end_time, attendees, notes)
                VALUES(8, 'cal-f2-off', 0, 'Offscreen Sync', ?, ?, ?, '')
                """, arguments: [t0, t0 + 1_000, "[\"Dana Whitfield\",\"Nora Chen\"]"])
            try db.execute(sql: "UPDATE conversation SET calendar_event_id=8 WHERE id=?", arguments: [id])
        }
        armed.value = true
        let readsBeforeWiden = uploader.libraryReads
        await uploader.refresh(.request)
        await uploader.drained()
        uploader.checkpointsSaved()

        XCTAssertTrue(removedAttendee.value, "attendee removal must commit during the off-screen widening read")
        XCTAssertEqual(uploader.libraryReads, readsBeforeWiden + 1, "throttled widening must not spin into immediate re-reads")
        XCTAssertTrue(http.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty,
                      "widened snapshot must not transmit stale calendar document while throttled off-screen")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorReadCheckpoint.suffix),
                       "widened read must not leave a resumable checkpoint on disk before rebuild")
        XCTAssertTrue(uploader.changePending, "widened read schedules a throttled follow-up wake")

        // Coming on screen runs a forced full rebuild (not a partial cache-reusing read) and uploads the corrected document.
        let partialBeforeRebuild = uploader.partialReads
        screen.value = true
        uploader.cameOnScreen()
        try await eventually("on-screen forced full rebuild uploads corrected calendar document") {
            !http.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty
                && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
        }
        XCTAssertEqual(uploader.partialReads, partialBeforeRebuild, "forced rebuild after widening must not reuse cache partly")
        let puts = http.wire.requests.on("/v1/mirror/conversations/\(id)").filter { $0.httpMethod == "PUT" }
        XCTAssertEqual(puts.count, 1)
        let body = try MirrorUploaderTests.json(puts.last)
        let meeting = try XCTUnwrap(body[MirrorDocument.calendarKey] as? [String: Any])
        XCTAssertEqual(meeting["attendees"] as? [String], ["Nora Chen"])
    }

    /// Finding 4 (enable -> disable before yielding): queued observer setup must never recreate the journal,
    /// region sidecar, or checkpoint file after switching the mirror off synchronously.
    @MainActor func testEnableThenDisableBeforeYieldLeavesNoJournalSidecarOrCheckpoint() async throws {
        let local = try QueueFixture(onDisk: true)
        let path = try XCTUnwrap(local.path)
        let defaults = UserDefaults(suiteName: "sync-consent-f4-disable-" + UUID().uuidString)!
        let http = ControlledMirrorHTTP()
        _ = try seed(local, 0, title: "One")

        let uploader = MirrorUploader(
            database: local.database,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            wholeLibraryReadInterval: 1800
        )
        defer { uploader.stop() }

        await uploader.bind(session)
        // Enable then immediately disable before yielding to any queued observer setup Task.
        uploader.setEnabled(true)
        uploader.setEnabled(false)

        // Drain the queued observer setup Task, any writer work, and clearing pass cleanly.
        await uploader.observerSetupSettled()
        try await eventually("disable clear finishes") {
            !uploader.clearing && !uploader.busy && uploader.readsInFlight == 0
        }
        try await local.database.queue.writeWithoutTransaction { _ in }
        uploader.checkpointsSaved()

        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorChangeTables.journalSuffix),
                       "queued observer setup must not recreate journal after disable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: regionSidecarPath(for: path)),
                       "queued observer setup must not recreate region sidecar after disable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorReadCheckpoint.suffix),
                       "checkpoint must remain absent after disable")
    }

    /// Finding 4 (enable -> sign-out before yielding): queued observer setup must never recreate the journal,
    /// region sidecar, or checkpoint file after signing out synchronously.
    @MainActor func testEnableThenSignOutBeforeYieldLeavesNoJournalSidecarOrCheckpoint() async throws {
        let local = try QueueFixture(onDisk: true)
        let path = try XCTUnwrap(local.path)
        let defaults = UserDefaults(suiteName: "sync-consent-f4-signout-" + UUID().uuidString)!
        let http = ControlledMirrorHTTP()
        _ = try seed(local, 0, title: "One")

        let uploader = MirrorUploader(
            database: local.database,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 0.05,
            wholeLibraryReadInterval: 1800
        )
        defer { uploader.stop() }

        await uploader.bind(session)
        // Enable then immediately sign out before yielding to the queued observer setup Task.
        uploader.setEnabled(true)
        await uploader.bind(nil)

        await uploader.observerSetupSettled()
        try await local.database.queue.writeWithoutTransaction { _ in }
        uploader.checkpointsSaved()

        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorChangeTables.journalSuffix),
                       "queued observer setup must not recreate journal after sign-out")
        XCTAssertFalse(FileManager.default.fileExists(atPath: regionSidecarPath(for: path)),
                       "queued observer setup must not recreate region sidecar after sign-out")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorReadCheckpoint.suffix),
                       "checkpoint must remain absent after sign-out")
    }

    /// Concurrent refresh + carrier upload race: while a carrier recap is paused inside `confirmShareable`
    /// (`MirrorDocument.shareable`), a privacy commit lands on an Ask file's source AND a competing `refresh()`
    /// runs `takeDirtyMarkedWithRevision()` and enters `Self.read` before `confirmShareable` resumes.
    /// Because `relevantCommitRevision` is monotonic and non-consuming, the carrier's pre-send check aborts
    /// the stale send and no post-revocation request ever transmits the withdrawn Ask file.
    @MainActor func testConcurrentRefreshDoesNotHidePrivacyCommitFromInFlightCarrierCheck() async throws {
        let local = try QueueFixture(onDisk: true)
        let path = try XCTUnwrap(local.path)
        let defaults = UserDefaults(suiteName: "sync-consent-concurrent-" + UUID().uuidString)!
        let carrierID = try seed(local, 0, title: "Carrier", text: "Ivy Brooks: Review notes")
        let privateSourceID = try seed(local, 1, title: "Private source", text: "Nora Chen: Buy seeds")
        let safeID = try seed(local, 2, title: "Safe source", text: "Dana Whitfield: Walk the trail")

        let armedConfirm = Flag()
        let pausedInConfirm = Flag()
        let confirmGate = DispatchSemaphore(value: 0)
        let armedCompetingRead = Flag()
        let competingTookDirty = Flag()
        let competingReadGate = DispatchSemaphore(value: 0)

        let hookedDB = try RecapDatabase(path: path, onStatement: { sql in
            // Unique to MirrorDocument.shareable (called by confirmShareable, never by MirrorDocument.librarySQL).
            if armedConfirm.value, sql.contains("FROM claude_feed_application WHERE import_id=? AND acknowledged=0") {
                armedConfirm.value = false
                pausedInConfirm.value = true
                _ = confirmGate.wait(timeout: .now() + 5)
                return
            }
            // Reached only after takeDirtyFromWriter() (takeDirtyMarkedWithRevision()) has already executed.
            if armedCompetingRead.value, sql.contains(MirrorDocument.librarySQL) {
                armedCompetingRead.value = false
                competingTookDirty.value = true
                _ = competingReadGate.wait(timeout: .now() + 5)
            }
        })

        let http = ControlledMirrorHTTP()
        let uploader = MirrorUploader(
            database: hookedDB,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 60,
            wholeLibraryReadInterval: 1800
        )
        defer {
            confirmGate.signal()
            competingReadGate.signal()
            uploader.stop()
        }

        await uploader.bind(session)
        uploader.setEnabled(true)
        try await eventually("initial three uploads settle") {
            http.wire.requests.on("/v1/mirror/conversations/\(carrierID)").count == 1
                && http.wire.requests.on("/v1/mirror/conversations/\(privateSourceID)").count == 1
                && http.wire.requests.on("/v1/mirror/conversations/\(safeID)").count == 1
                && uploader.readsInFlight == 0 && !uploader.busy
        }

        // Fail /v1/mirror/account so the carrier recap carries the Ask files, then arm the confirmShareable pause
        // right when /v1/mirror/account fails (after refresh(.request) finishes MirrorAskFiles.files).
        http.response = { request in
            if request.url?.path == "/v1/mirror/account" {
                armedConfirm.value = true
                return (500, "{}")
            }
            return (204, "")
        }
        try addAskFile(hookedDB, id: 95, uid: "concurrent-withdrawn", title: "Concurrent Withdrawn", citing: privateSourceID)
        try addAskFile(hookedDB, id: 96, uid: "concurrent-safe", title: "Concurrent Safe", citing: safeID)
        try retitle(hookedDB, carrierID, "Carrier v2")

        await uploader.refresh(.request)
        try await eventually("carrier enters exact confirmShareable check") { pausedInConfirm.value }

        // Separate pre-revocation setup requests (including the deliberately failed 500 /v1/mirror/account attempt)
        // from post-revocation wire traffic.
        let preRevocationCount = http.wire.requests.count
        let preRevocation = Array(http.wire.requests.prefix(preRevocationCount))
        XCTAssertGreaterThanOrEqual(preRevocation.on("/v1/mirror/account").count, 2,
                                    "setup deliberately fails /v1/mirror/account before carrier runs")
        XCTAssertFalse(preRevocation.on("/v1/mirror/conversations/\(carrierID)").contains {
            (try? MirrorUploaderTests.json($0)["title"] as? String) == "Carrier v2"
        }, "carrier v2 must not have been sent before revocation")

        // Commit privacy revocation on privateSourceID while carrier is paused in confirmShareable.
        try await hookedDB.queue.write { db in
            let span = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time, end_time FROM conversation WHERE id=?", arguments: [privateSourceID]))
            let start: Int64 = span["start_time"]
            let end: Int64 = span["end_time"]
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id, start_time, end_time, private_level, priority)
                VALUES('private-concurrent', ?, ?, 'noCloudAIOrClaude', 0)
                """, arguments: [start, end])
        }

        // Start a competing refresh and prove it already ran takeDirtyMarkedWithRevision() by waiting until it
        // enters Self.read (`librarySQL`), while keeping it paused before finishRead publishes the new snapshot.
        armedCompetingRead.value = true
        let competingRefresh = Task { @MainActor in await uploader.refresh(.request) }
        try await eventually("competing refresh took dirty state and entered library read") { competingTookDirty.value }

        // Release confirmShareable while competingRefresh is still paused after taking dirty state:
        // drain must see the incremented non-consuming writer revision, abort the stale carrier PUT, and queue for refresh.
        confirmGate.signal()
        try await eventually("carrier aborted stale send and queued behind competing refresh") {
            uploader.readsInFlight >= 2
        }
        XCTAssertEqual(http.wire.requests.count, preRevocationCount,
                       "stale carrier PUT must be aborted before hitting the wire")

        http.response = { _ in (204, "") }
        competingReadGate.signal()
        await competingRefresh.value

        try await eventually("corrected post-revocation carrier and delete settle") {
            let post = Array(http.wire.requests.dropFirst(preRevocationCount))
            let sentCarrier = post.on("/v1/mirror/conversations/\(carrierID)").contains {
                (try? MirrorUploaderTests.json($0)["title"] as? String) == "Carrier v2"
            }
            let deletedPrivate = post.contains {
                $0.httpMethod == "DELETE" && $0.url?.path == "/v1/mirror/conversations/\(privateSourceID)"
            }
            return sentCarrier && deletedPrivate && uploader.readsInFlight == 0 && !uploader.busy
        }

        // Inspect ONLY post-revocation requests: concurrent-withdrawn must never appear on any route.
        let postRevocation = Array(http.wire.requests.dropFirst(preRevocationCount))
        XCTAssertFalse(try containsAskFile(postRevocation, uid: "concurrent-withdrawn"),
                       "competing refresh must never hide a privacy commit from an in-flight carrier check")
        XCTAssertTrue(try containsAskFile(postRevocation, uid: "concurrent-safe"),
                      "post-revocation sync must still upload safe Ask files")
    }

    /// Unsupported-field retry privacy check: when a carrier PUT receives 422 for unsupported `calendar` or
    /// `semantic_search_allowed` and an Ask file's source becomes private while awaiting that 422 response,
    /// `sendConversation` must re-verify freshness before the retry and abort sending the withdrawn Ask file.
    @MainActor func testCarrierUnsupportedFieldRetryRechecksFreshnessAfterPrivacyEdit() async throws {
        for unsupportedField in [MirrorDocument.calendarKey, MirrorDocument.semanticOptInKey] {
            let local = try QueueFixture(onDisk: true)
            let defaults = UserDefaults(suiteName: "sync-consent-retry-\(unsupportedField)-" + UUID().uuidString)!
            let carrierID = try seed(local, 0, title: "Carrier retry", text: "Ivy Brooks: Review notes")
            let privateSourceID = try seed(local, 1, title: "Private retry source", text: "Nora Chen: Buy seeds")

            try await local.database.queue.write { db in
                try AccountSettings.set(db, value: true, forKey: CalendarPreferences.enabledKey)
                try db.execute(sql: """
                    INSERT INTO calendar_event(id, event_id, occurrence, title, start_time, end_time, attendees, notes)
                    VALUES(11, 'cal-retry', 0, 'Retry Sync', ?, ?, '["Ivy Brooks"]', '')
                    """, arguments: [t0, t0 + 1_000])
                try db.execute(sql: "UPDATE conversation SET calendar_event_id=11 WHERE id=?", arguments: [carrierID])
            }
            try addAskFile(local.database, id: 97, uid: "retry-withdrawn", title: "Retry Withdrawn", citing: privateSourceID)
            try addAskFile(local.database, id: 98, uid: "retry-safe", title: "Retry Safe", citing: carrierID)

            let http = ControlledMirrorHTTP()
            let carrierPath = "/v1/mirror/conversations/\(carrierID)"
            let committedDuring422 = Flag()
            http.before = { request in
                guard request.url?.path == carrierPath, request.httpMethod == "PUT", !committedDuring422.value else { return }
                let body = try? MirrorUploaderTests.json(request)
                guard body?[unsupportedField] != nil else { return }
                committedDuring422.value = true
                // Privacy edit commits while awaiting the server's 422 response for the unsupported field.
                try? await local.database.queue.write { db in
                    guard let span = try Row.fetchOne(db, sql: "SELECT start_time, end_time FROM conversation WHERE id=?", arguments: [privateSourceID]) else { return }
                    let start: Int64 = span["start_time"]
                    let end: Int64 = span["end_time"]
                    try db.execute(sql: """
                        INSERT INTO rule_processing_interval(rule_id, start_time, end_time, private_level, priority)
                        VALUES('private-retry', ?, ?, 'noCloudAIOrClaude', 0)
                        """, arguments: [start, end])
                }
            }
            http.response = { request in
                if request.url?.path == "/v1/mirror/account" { return (500, "{}") }
                if request.url?.path == carrierPath, request.httpMethod == "PUT",
                   (try? MirrorUploaderTests.json(request)[unsupportedField]) != nil {
                    return (422, "{\"error\":\"invalid\",\"fields\":[\"\(unsupportedField)\"]}")
                }
                return (204, "")
            }

            let uploader = MirrorUploader(
                database: local.database,
                http: http,
                readPriority: .userInitiated,
                baseURL: URL(string: "https://fixture.invalid")!,
                defaults: defaults,
                exportConditions: { .idle },
                notifications: NotificationCenter(),
                changeDelay: 0.05,
                wholeLibraryReadInterval: 1800
            )
            defer { uploader.stop() }

            await uploader.bind(session)
            uploader.setEnabled(true)

            try await eventually("carrier retries cleanly after privacy edit for \(unsupportedField)") {
                let carrierPuts = http.wire.requests.on(carrierPath).filter { $0.httpMethod == "PUT" }
                return carrierPuts.count >= 2 && !uploader.changePending && uploader.readsInFlight == 0 && !uploader.busy
            }
            XCTAssertTrue(committedDuring422.value)

            let carrierPuts = http.wire.requests.on(carrierPath).filter { $0.httpMethod == "PUT" }
            XCTAssertEqual(carrierPuts.count, 2, "first attempt gets 422, stale retry is aborted, second PUT is post-refresh clean payload")
            let retryBody = try MirrorUploaderTests.json(carrierPuts.last)
            XCTAssertNil(retryBody[unsupportedField], "stripped unsupported field remains absent")
            let retryFiles = (retryBody["ask_files"] as? [[String: Any]]) ?? []
            XCTAssertFalse(retryFiles.contains { $0["uid"] as? String == "retry-withdrawn" },
                           "retry after \(unsupportedField) 422 must never transmit the withdrawn Ask file")
            XCTAssertTrue(retryFiles.contains { $0["uid"] as? String == "retry-safe" },
                          "retry after refresh must still carry safe Ask files")
        }
    }

    /// Retired refresh dirty-coverage restoration across rebind: forces the retired refresh's writer barrier
    /// (`takeDirtyMarkedWithRevision()`) to execute strictly AFTER the rebound session's `resumeSavedRead -> restoreTaken()`
    /// completes. Without the rejection-path `changeTables.restoreTaken()`, the rebound session's partial bind read
    /// would see empty dirty state, reuse the cached old title, and never upload the edit.
    @MainActor func testRetiredRefreshRestoresDirtyRowsAcrossRebind() async throws {
        let local = try QueueFixture(onDisk: true)
        let defaults = UserDefaults(suiteName: "sync-consent-rebind-restore-" + UUID().uuidString)!
        let id = try seed(local, 0, title: "Before edit", text: "Nora Chen: Buy seeds")

        let http = ControlledMirrorHTTP()
        let uploader = MirrorUploader(
            database: local.database,
            http: http,
            readPriority: .userInitiated,
            baseURL: URL(string: "https://fixture.invalid")!,
            defaults: defaults,
            exportConditions: { .idle },
            notifications: NotificationCenter(),
            changeDelay: 60,
            wholeLibraryReadInterval: 1800
        )
        let writerGate = DispatchSemaphore(value: 0)
        defer {
            writerGate.signal()
            uploader.stop()
        }

        await uploader.bind(session)
        uploader.setEnabled(true)
        // The sole recap carries account sets. Read after the first observation so the
        // carrier does not have to wait for the 60-second change wake used below.
        try await eventually("the initial observation is delivered") { uploader.changeChecks > 0 }
        await uploader.refresh(.request)
        await uploader.drained()
        uploader.checkpointsSaved()
        XCTAssertEqual(http.wire.requests.on("/v1/mirror/conversations/\(id)").count, 1)

        // Edit summary (conversation row stays identical, so only dirty coverage can rebuild this recap on a partial read).
        try retitle(local.database, id, "Edited before rebind")

        // Hold SQLite's serial writer queue BEFORE starting the retired refresh so its takeDirtyFromWriter() closure
        // queues behind writerGate and cannot execute until after the rebound session finishes resumeSavedRead().
        let writerHeld = Flag()
        let queue = local.database.queue
        DispatchQueue.global(qos: .userInitiated).async {
            try? queue.writeWithoutTransaction { _ in
                writerHeld.value = true
                _ = writerGate.wait(timeout: .now() + 5)
            }
        }
        try await eventually("SQLite writer queue is held") { writerHeld.value }

        let enqueuedTakeDirty = Flag()
        uploader.onEnqueuedTakeDirty = { enqueuedTakeDirty.value = true }
        let retiredRefresh = Task { @MainActor in await uploader.refresh(.change) }
        try await eventually("retired refresh enqueued takeDirtyFromWriter behind writerGate") { enqueuedTakeDirty.value }
        uploader.onEnqueuedTakeDirty = nil

        // While writerGate is still held (so retiredRefresh has NOT taken dirty state yet):
        // rebind to a refreshed token for the same enabled account. `resumeSavedRead` uses a DatabasePool reader +
        // checkpoint queue, calls `changeTables.restoreTaken()`, increments `resumedReads`, and queues `refresh(.bind)`.
        let refreshedSession = AccountSession(token: "fixture-session-2", accountID: session.accountID, appleUser: session.appleUser, created: false)
        let rebindTask = Task { @MainActor in await uploader.bind(refreshedSession) }
        try await eventually("rebind completed resumeSavedRead and queued behind retired refresh") {
            uploader.resumedReads == 1 && uploader.readsInFlight == 2
        }

        // Release writerGate: retiredRefresh's takeDirtyFromWriter() now drains changeTables.dirty AFTER rebind's
        // resumeSavedRead -> restoreTaken(), then rejects at `attempt != generation` and must restore dirty state
        // before handing the FIFO read turn to rebind's partial refresh(.bind).
        let partialBeforeRebind = uploader.partialReads
        writerGate.signal()
        await retiredRefresh.value
        await rebindTask.value

        XCTAssertGreaterThan(uploader.partialReads, partialBeforeRebind,
                             "rebound bind ran as a partial read against the resumed checkpoint")
        try await eventually("rebound session rebuilds and uploads the restored dirty edit") {
            http.wire.requests.on("/v1/mirror/conversations/\(id)").contains {
                (try? MirrorUploaderTests.json($0)["title"] as? String) == "Edited before rebind"
            } && !uploader.busy && uploader.readsInFlight == 0
        }
    }
}
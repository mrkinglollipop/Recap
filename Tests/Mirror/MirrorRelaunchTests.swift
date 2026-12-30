import XCTest
import GRDB
@testable import Recap

/// BAT4: a relaunch picks up the last saved mirror read. A recap changed before the app closed is rebuilt and sent;
/// unchanged recaps are reused byte for byte and not sent again. Without a journal it reads everything.
extension MirrorUploaderTests {
    /// The mirror on and settled over three recaps 100 minutes apart, with its last read saved.
    @MainActor private func settledMirror() async throws -> (local: QueueFixture, defaults: UserDefaults, ids: [Int64]) {
        let local = try QueueFixture(onDisk: true)
        let f = try Fixture(local: local, wholeLibraryReadInterval: 1800, exportConditions: { .idle })
        let ids = try [f.seed(0), f.seed(10), f.seed(20)]
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("every recap uploads") {
            ids.allSatisfy { f.http.wire.requests.on("/v1/mirror/conversations/\($0)").count == 1 }
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        // One more whole-library read takes whatever is pending, so the saved read covers every commit so far.
        await f.uploader.refresh()
        await f.uploader.drained()
        f.uploader.checkpointsSaved()
        f.uploader.stop()
        return (local, f.defaults, ids)
    }

    /// New words in one recap, committed after the last saved read and before the app closed.
    private func changeWords(_ local: QueueFixture, recap index: Int64) throws {
        let start = t0 + index * 600_000
        try local.database.queue.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='Jane: Buy seeds and compost' WHERE start_time=?",
                           arguments: [Double(start) / 1000])
        }
    }

    private static var offScreen: MirrorExportPolicy.Conditions {
        MirrorExportPolicy.Conditions(thermal: .nominal, onScreen: false,
                                      power: .init(charging: true, lowPower: false, batteryLevel: 1), recording: false)
    }

    /// A kill and relaunch: a new connection to the same file and a new uploader over the same saved state.
    @MainActor private func relaunch(_ local: QueueFixture, defaults: UserDefaults,
                                     conditions: MirrorExportPolicy.Conditions = .idle) throws -> Fixture {
        try local.database.queue.close()
        try local.reopen()
        return try Fixture(local: local, wholeLibraryReadInterval: 1800, exportConditions: { conditions }, defaults: defaults)
    }

    /// Two adjacent pendant recaps sharing a boundary at `t0 + 2_000`, settled with a saved checkpoint.
    @MainActor private func settledAdjacent(rightStart: Int64) async throws
        -> (local: QueueFixture, defaults: UserDefaults, left: Int64, right: Int64, initialLeftLines: String) {
        let local = try QueueFixture(onDisk: true)
        let f = try Fixture(local: local, wholeLibraryReadInterval: 1800, exportConditions: { .idle })
        let left = try f.local.conversation([
            ("Jane: Left line", t0, t0 + 1_000),
            ("Jane: Boundary line", t0 + 2_000, t0 + 2_500)
        ])
        let right = try f.local.conversation([("Jane: Right line", t0 + 600_000, t0 + 601_000)])
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET end_time=? WHERE id=?", arguments: [t0 + 3_000, left])
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?", arguments: [rightStart, right])
        }
        try f.local.extract(left, extraction(title: "Left", gist: "First", items: [XItem(text: "Keep boundary")]))
        try f.local.extract(right, extraction(title: "Right", gist: "Second", items: [XItem(text: "Follow up")]))
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("both adjacent recaps upload") {
            [left, right].allSatisfy { f.http.wire.requests.on("/v1/mirror/conversations/\($0)").count == 1 }
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let initialObject = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let initialLinesObject = try XCTUnwrap(initialObject["lines"])
        let initialLines = String(decoding: try JSONSerialization.data(withJSONObject: initialLinesObject, options: [.sortedKeys]), as: UTF8.self)
        await f.uploader.refresh()
        await f.uploader.drained()
        f.uploader.checkpointsSaved()
        f.uploader.stop()
        return (local, f.defaults, left, right, initialLines)
    }

    @MainActor func testRelaunchRebuildsOnlyTheRecapThatChangedAndSendsNothingElse() async throws {
        let (local, defaults, ids) = try await settledMirror()
        try changeWords(local, recap: 10)
        let f = try relaunch(local, defaults: defaults); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1, "the saved read is picked up")
        XCTAssertEqual(f.uploader.partialReads, 1, "the relaunch read is not a whole-library read")
        XCTAssertEqual(f.uploader.lastRebuilt, 1, "only the recap whose words changed is rebuilt")
        try await eventually("the changed recap is sent") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(ids[1])").count == 1
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        XCTAssertEqual(f.uploader.libraryReads, f.uploader.partialReads, "no whole-library read after the relaunch")
        let body = try JSONSerialization.data(withJSONObject: Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(ids[1])").last))
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("compost"), "the rebuilt recap carries the new words")
        for id in [ids[0], ids[2]] {
            XCTAssertTrue(f.http.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty, "an unchanged recap is not sent again")
        }
    }

    /// Nothing changed while the app was closed: the relaunch rebuilds nothing and sends nothing.
    @MainActor func testRelaunchWithNothingChangedRebuildsNothing() async throws {
        let (local, defaults, ids) = try await settledMirror()
        let f = try relaunch(local, defaults: defaults); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1)
        XCTAssertEqual(f.uploader.lastRebuilt, 0)
        try await eventually { !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy }
        XCTAssertEqual(f.uploader.libraryReads, f.uploader.partialReads, "no whole-library read after the relaunch")
        for id in ids { XCTAssertTrue(f.http.wire.requests.on("/v1/mirror/conversations/\(id)").isEmpty) }
    }

    @MainActor func testRelaunchUpgradesFormatTwoWithoutResendingCompletedAudio() async throws {
        let local = try QueueFixture(onDisk: true)
        let defaults = UserDefaults(suiteName: "mirror-format-" + UUID().uuidString)!
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-user", created: false)
        let http = AudioMirrorHTTP()
        func makeUploader() -> MirrorUploader {
            MirrorUploader(database: local.database, http: http, readPriority: .userInitiated,
                           baseURL: URL(string: "https://fixture.invalid")!, defaults: defaults, audioRoot: local.uploads,
                           exportConditions: { .idle }, notifications: NotificationCenter(),
                           exportPriority: .userInitiated, changeDelay: 0.05, wholeLibraryReadInterval: 1800)
        }

        let unchanged = try local.conversation([("Jane: Keep the notes", t0, t0 + 1_000)])
        let changedStart = t0 + 10 * 600_000
        let changed = try local.conversation([("Jane: Buy seeds", changedStart, changedStart + 1_000)])
        try local.extract(unchanged, extraction(title: "Notes", gist: "", items: []))
        try local.extract(changed, extraction(title: "Seeds", gist: "", items: []))
        let capture = try CaptureStore(directory: local.uploads.appendingPathComponent("audio/live"),
                                       now: { Date(timeIntervalSince1970: Double(t0) / 1000) })
        for index in 0..<50 {
            try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(t0 + Int64(index * 20)),
                                             packetID: UInt16(index), source: .ring, opus: CaptureSilence.packet))
        }
        try capture.close()
        let file = try XCTUnwrap(capture.segmentURLs().first)
        try local.write { db in
            try db.execute(sql: "UPDATE segment SET audio_path=?,start_time=?,end_time=? WHERE id=1",
                           arguments: ["audio/live/" + file.lastPathComponent, Double(t0) / 1000, Double(t0 + 1_000) / 1000])
        }

        let changedPath = "/v1/mirror/conversations/\(changed)"
        let unchangedPath = "/v1/mirror/conversations/\(unchanged)"
        do {
            let uploader = makeUploader()
            defer { uploader.stop() }
            await uploader.bind(session)
            uploader.setEnabled(true)
            try await eventually("both documents and the unchanged recap's audio are acknowledged") {
                uploader.completed == 2 && !uploader.busy && !uploader.changePending && uploader.readsInFlight == 0
            }
            await uploader.refresh()
            await uploader.drained()
            uploader.checkpointsSaved()
        }
        XCTAssertEqual(http.wire.requests.on(changedPath).map(\.httpMethod), ["PUT"])
        XCTAssertEqual(http.wire.requests.on(unchangedPath).map(\.httpMethod), ["PUT"])
        XCTAssertEqual(http.wire.requests.on(unchangedPath + "/audio/chunks/0").map(\.httpMethod), ["PUT"])
        XCTAssertEqual(http.progress?["complete"] as? Bool, true)

        // Formats 2 and 3 share the same storage layout. Keep the saved documents, journal and receipts intact.
        // The source words change after the saved read, while the database still journals the commit.
        try changeWords(local, recap: 10)
        let path = try XCTUnwrap(local.path)
        let checkpoint = try DatabaseQueue(path: path + MirrorReadCheckpoint.suffix)
        let journalURL = URL(fileURLWithPath: path + MirrorChangeTables.journalSuffix)
        let oldJournal = try JSONDecoder().decode(MirrorChangeTables.Journal.self, from: Data(contentsOf: journalURL))
        let oldBase = try XCTUnwrap(oldJournal.base)
        XCTAssertNil(oldJournal.interruptedCommit)
        XCTAssertFalse(oldJournal.dirty.full, "the old journal alone would allow a partial read")
        XCTAssertTrue(oldJournal.dirty.spans.contains { $0.contains(changedStart) })
        try await checkpoint.write { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT checkpoint FROM meta WHERE id=1"), oldBase)
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM entry ORDER BY id"), [unchanged, changed].sorted())
            try db.execute(sql: "UPDATE meta SET format=2 WHERE id=1")
        }

        let priorRequests = http.attempts.count
        try local.database.queue.close()
        try local.reopen()
        do {
            let uploader = makeUploader()
            defer { uploader.stop() }
            await uploader.bind(session)
            XCTAssertEqual(uploader.resumedReads, 0, "format 2 does not supply cached documents")
            XCTAssertEqual(uploader.partialReads, 0)
            XCTAssertEqual(uploader.lastRebuilt, 2, "the upgrade rebuilds both documents from the source")
            try await eventually("only the changed document is sent after the upgrade") {
                http.wire.requests.on(changedPath).count == 2
                    && !uploader.busy && !uploader.changePending && uploader.readsInFlight == 0
            }
            XCTAssertEqual(uploader.libraryReads - uploader.partialReads, 1, "format 2 requires just one full read")
            XCTAssertEqual(uploader.completed, 2, "the unchanged recap keeps its completed audio receipt")
            uploader.checkpointsSaved()
        }
        let upgradeRequests = http.attempts.dropFirst(priorRequests).filter {
            $0.url?.path.hasPrefix("/v1/mirror/conversations/") == true
        }
        XCTAssertEqual(upgradeRequests.map { $0.url?.path }, [changedPath], "no unchanged text, audio or DELETE is sent")
        XCTAssertEqual(upgradeRequests.map(\.httpMethod), ["PUT"])
        let rebuilt = try Self.json(upgradeRequests.first)
        let lines = try XCTUnwrap(rebuilt["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.compactMap { $0["text"] as? String }, ["Buy seeds and compost"])

        let newJournal = try JSONDecoder().decode(MirrorChangeTables.Journal.self, from: Data(contentsOf: journalURL))
        let newBase = try XCTUnwrap(newJournal.base)
        XCTAssertNotEqual(newBase, oldBase)
        try await checkpoint.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT format FROM meta WHERE id=1"), 3)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT checkpoint FROM meta WHERE id=1"), newBase)
        }

        let upgradedRequests = http.attempts.count
        try local.database.queue.close()
        try local.reopen()
        let uploader = makeUploader()
        defer { uploader.stop() }
        await uploader.bind(session)
        XCTAssertEqual(uploader.resumedReads, 1, "the next bind reuses the new on-disk checkpoint")
        XCTAssertEqual(uploader.partialReads, 1)
        XCTAssertEqual(uploader.lastRebuilt, 0)
        await uploader.drained()
        XCTAssertEqual(uploader.libraryReads, uploader.partialReads)
        XCTAssertEqual(uploader.completed, 2)
        XCTAssertTrue(http.attempts.dropFirst(upgradedRequests).allSatisfy {
            $0.url?.path.hasPrefix("/v1/mirror/conversations/") == false
        }, "a subsequent bind sends neither document nor audio again")
    }

    /// Without the journal nothing says what changed since the saved read: the whole library is read, and the change
    /// still reaches the mirror.
    @MainActor func testRelaunchWithoutTheJournalReadsTheWholeLibrary() async throws {
        let (local, defaults, ids) = try await settledMirror()
        try changeWords(local, recap: 10)
        let path = try XCTUnwrap(local.path)
        try FileManager.default.removeItem(atPath: path + MirrorChangeTables.journalSuffix)
        let f = try relaunch(local, defaults: defaults); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 0)
        XCTAssertEqual(f.uploader.partialReads, 0, "the relaunch read reads every recap")
        try await eventually("the changed recap is sent") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(ids[1])").count == 1 && !f.uploader.busy
        }
        XCTAssertTrue(f.http.wire.requests.on("/v1/mirror/conversations/\(ids[0])").isEmpty)
    }

    /// Switching the mirror off leaves no journal and no saved copy of its documents.
    @MainActor func testSwitchingOffRemovesTheSavedReadAndTheJournal() async throws {
        let (local, defaults, _) = try await settledMirror()
        let path = try XCTUnwrap(local.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + MirrorChangeTables.journalSuffix))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + MirrorReadCheckpoint.suffix))
        let f = try relaunch(local, defaults: defaults); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        f.uploader.setEnabled(false)
        f.uploader.checkpointsSaved()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorChangeTables.journalSuffix))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + MirrorReadCheckpoint.suffix))
    }

    /// Moving only the right neighbor's start from `t0 + 2_001` to `t0 + 2_000` leaves the left row unchanged
    /// while removing the boundary line from the left recap's `pendantEndExclusive`; even off screen, relaunch matches a full read.
    @MainActor func testRelaunchAfterRightStartTimeMoveMatchesFullRead() async throws {
        let (local, defaults, left, right, initialLines) = try await settledAdjacent(rightStart: t0 + 2_001)
        XCTAssertTrue(initialLines.contains("Boundary line"), "boundary line initially belongs to left")
        try await local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?", arguments: [t0 + 2_000, right])
        }
        let f = try relaunch(local, defaults: defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1)
        XCTAssertEqual(f.uploader.partialReads, 1)
        try await eventually("left recap re-uploads without boundary line") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 1
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let expected = try await f.local.database.queue.read { db in try MirrorDocument.readAll(db, store: f.local.store) }
        let expectedData = try XCTUnwrap(expected.documents[String(left)])
        let expectedObject = try JSONSerialization.jsonObject(with: expectedData) as? [String: Any]
        let sentObject = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let expectedLinesObject = try XCTUnwrap(expectedObject?["lines"])
        let sentLinesObject = try XCTUnwrap(sentObject["lines"])
        let expectedLines = try JSONSerialization.data(withJSONObject: expectedLinesObject, options: [.sortedKeys])
        let sentLines = try JSONSerialization.data(withJSONObject: sentLinesObject, options: [.sortedKeys])
        XCTAssertEqual(sentLines, expectedLines)
        XCTAssertFalse(String(decoding: sentLines, as: UTF8.self).contains("Boundary line"))
    }

    /// Deleting the right neighbor leaves the left row unchanged while expanding the left recap's
    /// `pendantEndExclusive`; even off screen, relaunch rebuilds left to match a full read.
    @MainActor func testRelaunchAfterRightDeleteMatchesFullReadOffScreen() async throws {
        let (local, defaults, left, right, initialLines) = try await settledAdjacent(rightStart: t0 + 2_000)
        XCTAssertFalse(initialLines.contains("Boundary line"), "boundary line initially belongs to right")
        try await local.database.queue.write { db in
            try db.execute(sql: "DELETE FROM item WHERE conversation_id=?", arguments: [right])
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(right)])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [right])
        }
        let path = try XCTUnwrap(local.path)
        let journalURL = URL(fileURLWithPath: path + MirrorChangeTables.journalSuffix)
        let journal = try JSONDecoder().decode(MirrorChangeTables.Journal.self, from: Data(contentsOf: journalURL))
        XCTAssertTrue(journal.dirty.full)
        XCTAssertNil(journal.interruptedCommit)
        let f = try relaunch(local, defaults: defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1)
        XCTAssertEqual(f.uploader.partialReads, 1)
        try await eventually("left recap re-uploads with boundary line") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 1
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let expected = try await f.local.database.queue.read { db in try MirrorDocument.readAll(db, store: f.local.store) }
        let expectedData = try XCTUnwrap(expected.documents[String(left)])
        let expectedObject = try JSONSerialization.jsonObject(with: expectedData) as? [String: Any]
        let sentObject = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let expectedLinesObject = try XCTUnwrap(expectedObject?["lines"])
        let sentLinesObject = try XCTUnwrap(sentObject["lines"])
        let expectedLines = try JSONSerialization.data(withJSONObject: expectedLinesObject, options: [.sortedKeys])
        let sentLines = try JSONSerialization.data(withJSONObject: sentLinesObject, options: [.sortedKeys])
        XCTAssertEqual(sentLines, expectedLines)
        XCTAssertTrue(String(decoding: sentLines, as: UTF8.self).contains("Boundary line"))
    }

    /// Live off-screen `start_time` move and `DELETE FROM conversation` still invalidate the left neighbor even while
    /// ordinary `dirty.full` is deferred by `wholeLibraryReadInterval`.
    @MainActor func testLiveOffScreenMoveAndDeleteInvalidateLeftNeighbor() async throws {
        let local = try QueueFixture(onDisk: true)
        let f = try Fixture(local: local, wholeLibraryReadInterval: 1800, exportConditions: { Self.offScreen })
        defer { f.uploader.stop() }
        let left = try f.local.conversation([
            ("Jane: Left line", t0, t0 + 1_000),
            ("Jane: Boundary line", t0 + 2_000, t0 + 2_500)
        ])
        let right = try f.local.conversation([("Jane: Right line", t0 + 600_000, t0 + 601_000)])
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET end_time=? WHERE id=?", arguments: [t0 + 3_000, left])
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?", arguments: [t0 + 2_001, right])
        }
        try f.local.extract(left, extraction(title: "Left", gist: "First", items: [XItem(text: "Keep boundary")]))
        try f.local.extract(right, extraction(title: "Right", gist: "Second", items: [XItem(text: "Follow up")]))
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("both adjacent recaps upload initially") {
            [left, right].allSatisfy { f.http.wire.requests.on("/v1/mirror/conversations/\($0)").count == 1 }
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        await f.uploader.refresh()
        await f.uploader.drained()

        // Move right's start onto the boundary line live, off screen.
        let partialBeforeMove = f.uploader.partialReads
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?", arguments: [t0 + 2_000, right])
        }
        await f.uploader.refresh(.change)
        XCTAssertGreaterThan(f.uploader.partialReads, partialBeforeMove, "ordinary full stays deferred off screen")
        try await eventually("left recap re-uploads without boundary line after live move") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 2
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let afterMoveExpected = try await f.local.database.queue.read { db in try MirrorDocument.readAll(db, store: f.local.store) }
        let afterMoveData = try XCTUnwrap(afterMoveExpected.documents[String(left)])
        let afterMoveObject = try JSONSerialization.jsonObject(with: afterMoveData) as? [String: Any]
        let afterMoveSent = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let afterMoveExpectedObject = try XCTUnwrap(afterMoveObject?["lines"])
        let afterMoveSentObject = try XCTUnwrap(afterMoveSent["lines"])
        let afterMoveExpectedLines = try JSONSerialization.data(withJSONObject: afterMoveExpectedObject, options: [.sortedKeys])
        let afterMoveSentLines = try JSONSerialization.data(withJSONObject: afterMoveSentObject, options: [.sortedKeys])
        XCTAssertEqual(afterMoveSentLines, afterMoveExpectedLines)
        XCTAssertFalse(String(decoding: afterMoveSentLines, as: UTF8.self).contains("Boundary line"))

        // Delete right live, off screen: left regains the boundary line.
        let partialBeforeDelete = f.uploader.partialReads
        try await f.local.database.queue.write { db in
            try db.execute(sql: "DELETE FROM item WHERE conversation_id=?", arguments: [right])
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(right)])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [right])
        }
        await f.uploader.refresh(.change)
        XCTAssertGreaterThan(f.uploader.partialReads, partialBeforeDelete, "ordinary full stays deferred off screen")
        try await eventually("left recap re-uploads with boundary line after live delete") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 3
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let afterDeleteExpected = try await f.local.database.queue.read { db in try MirrorDocument.readAll(db, store: f.local.store) }
        let afterDeleteData = try XCTUnwrap(afterDeleteExpected.documents[String(left)])
        let afterDeleteObject = try JSONSerialization.jsonObject(with: afterDeleteData) as? [String: Any]
        let afterDeleteSent = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let afterDeleteExpectedObject = try XCTUnwrap(afterDeleteObject?["lines"])
        let afterDeleteSentObject = try XCTUnwrap(afterDeleteSent["lines"])
        let afterDeleteExpectedLines = try JSONSerialization.data(withJSONObject: afterDeleteExpectedObject, options: [.sortedKeys])
        let afterDeleteSentLines = try JSONSerialization.data(withJSONObject: afterDeleteSentObject, options: [.sortedKeys])
        XCTAssertEqual(afterDeleteSentLines, afterDeleteExpectedLines)
        XCTAssertTrue(String(decoding: afterDeleteSentLines, as: UTF8.self).contains("Boundary line"))
    }

    /// Merging the right neighbor leaves the left row and right start unchanged while expanding the left recap's
    /// `pendantEndExclusive`; even off screen, partial relaunch rebuilds left to match a full read.
    @MainActor func testRelaunchAfterNeighborStateChangeMatchesFullRead() async throws {
        let (local, defaults, left, right, initialLines) = try await settledAdjacent(rightStart: t0 + 2_000)
        XCTAssertFalse(initialLines.contains("Boundary line"), "boundary line initially belongs to right")
        try await local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [right])
        }
        let f = try relaunch(local, defaults: defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1)
        XCTAssertEqual(f.uploader.partialReads, 1)
        try await eventually("left recap re-uploads with boundary line") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 1
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let expected = try await f.local.database.queue.read { db in try MirrorDocument.readAll(db, store: f.local.store) }
        let expectedData = try XCTUnwrap(expected.documents[String(left)])
        let expectedObject = try JSONSerialization.jsonObject(with: expectedData) as? [String: Any]
        let sentObject = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let expectedLinesObject = try XCTUnwrap(expectedObject?["lines"])
        let sentLinesObject = try XCTUnwrap(sentObject["lines"])
        let expectedLines = try JSONSerialization.data(withJSONObject: expectedLinesObject, options: [.sortedKeys])
        let sentLines = try JSONSerialization.data(withJSONObject: sentLinesObject, options: [.sortedKeys])
        XCTAssertEqual(sentLines, expectedLines)
        XCTAssertTrue(String(decoding: sentLines, as: UTF8.self).contains("Boundary line"))
    }

    /// An interrupted-commit journal fails closed on relaunch even off screen, rejecting the saved checkpoint.
    @MainActor func testRelaunchAfterInterruptedCommitFailsClosedOffScreen() async throws {
        let (local, defaults, ids) = try await settledMirror()
        try changeWords(local, recap: 10)
        let path = try XCTUnwrap(local.path)
        let journalURL = URL(fileURLWithPath: path + MirrorChangeTables.journalSuffix)
        var journal = try JSONDecoder().decode(MirrorChangeTables.Journal.self, from: Data(contentsOf: journalURL))
        XCTAssertNotNil(journal.base)
        journal.dirty.full = true
        journal.interruptedCommit = true
        try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
        let f = try relaunch(local, defaults: defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 0, "interrupted commit rejects saved checkpoint even off screen")
        XCTAssertEqual(f.uploader.partialReads, 0)
        XCTAssertEqual(f.uploader.libraryReads, 1)
        try await eventually("the changed recap is sent") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(ids[1])").count == 1
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let body = try JSONSerialization.data(withJSONObject: Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(ids[1])").last))
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("compost"))
    }

    /// An ordinary deferred `full` (committed unmapped table edit, not an interrupted commit) still reuses the
    /// saved checkpoint off screen until the periodic whole-library read runs.
    @MainActor func testRelaunchAfterDeferredFullReusesCheckpointOffScreen() async throws {
        let (local, defaults, _) = try await settledMirror()
        try await local.database.queue.write { db in try db.execute(sql: "UPDATE person SET name='Janet'") }
        let path = try XCTUnwrap(local.path)
        let journalURL = URL(fileURLWithPath: path + MirrorChangeTables.journalSuffix)
        let journal = try JSONDecoder().decode(MirrorChangeTables.Journal.self, from: Data(contentsOf: journalURL))
        XCTAssertNotNil(journal.base)
        XCTAssertTrue(journal.dirty.full)
        XCTAssertNil(journal.interruptedCommit)
        let f = try relaunch(local, defaults: defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1, "ordinary deferred full still reuses checkpoint off screen")
        XCTAssertEqual(f.uploader.partialReads, 1)
        XCTAssertEqual(f.uploader.libraryReads, 1)
    }

    /// A routine production-shaped `conversation` update naming unchanged `start_time` (as in `ConversationBuilder.swift`)
    /// rebuilds only the edited recap and leaves unrelated pendant recaps cached.
    @MainActor func testRoutineStartTimeExtensionRebuildsOnlyEditedRecap() async throws {
        let (local, defaults, ids) = try await settledMirror()
        let row = try await local.database.queue.read { db in
            try Row.fetchOne(db, sql: "SELECT start_time, end_time, day FROM conversation WHERE id=?", arguments: [ids[1]])
        }
        let start: Int64 = try XCTUnwrap(row?["start_time"])
        let end: Int64 = try XCTUnwrap(row?["end_time"])
        let day: String = try XCTUnwrap(row?["day"])
        try await local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=?,end_time=?,day=?,transcript_rev=transcript_rev+? WHERE id=?",
                           arguments: [start, end + 1_000, day, 1, ids[1]])
        }
        let f = try relaunch(local, defaults: defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1)
        XCTAssertEqual(f.uploader.partialReads, 1)
        XCTAssertEqual(f.uploader.lastRebuilt, 1, "only the edited recap rebuilds, not unrelated pendant recaps")
    }

    /// An excluded/private right neighbor still constrains the left neighbor's `pendantEndExclusive`; moving its start
    /// onto the boundary line invalidates left even off screen.
    @MainActor func testExcludedNeighborStartMoveRebuildsLeftOffScreen() async throws {
        let local = try QueueFixture(onDisk: true)
        let f0 = try Fixture(local: local, wholeLibraryReadInterval: 1800, exportConditions: { .idle })
        let left = try f0.local.conversation([
            ("Jane: Left line", t0, t0 + 1_000),
            ("Jane: Boundary line", t0 + 2_000, t0 + 2_500)
        ])
        let right = try f0.local.conversation([("Jane: Right line", t0 + 600_000, t0 + 601_000)])
        try await f0.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET end_time=? WHERE id=?", arguments: [t0 + 3_000, left])
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?",
                           arguments: [t0 + 2_001, right])
        }
        try f0.local.extract(left, extraction(title: "Left", gist: "First", items: [XItem(text: "Keep boundary")]))
        try f0.local.extract(right, extraction(title: "Right", gist: "Second", items: [XItem(text: "Follow up")]))
        try await f0.local.database.queue.write { db in
            // Excludes `right` from `librarySQL` without overlapping `left` (`end_time = t0 + 3_000`).
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,transcriber,priority)
                VALUES('private-right',?,?,'noCloudAIOrClaude',NULL,0)
                """, arguments: [t0 + 5_000, t0 + 602_000])
        }
        await f0.uploader.bind(f0.session); f0.uploader.setEnabled(true)
        try await eventually("left recap uploads while right stays excluded") {
            f0.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 1
                && !f0.uploader.changePending && f0.uploader.readsInFlight == 0 && !f0.uploader.busy
        }
        XCTAssertTrue(f0.http.wire.requests.on("/v1/mirror/conversations/\(right)").isEmpty)
        let initialObject = try Self.json(f0.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let initialLinesObject = try XCTUnwrap(initialObject["lines"])
        let initialLines = String(decoding: try JSONSerialization.data(withJSONObject: initialLinesObject, options: [.sortedKeys]), as: UTF8.self)
        XCTAssertTrue(initialLines.contains("Boundary line"))
        await f0.uploader.refresh()
        await f0.uploader.drained()
        f0.uploader.checkpointsSaved()
        f0.uploader.stop()

        try await local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=?", arguments: [t0 + 2_000, right])
        }
        let f = try relaunch(local, defaults: f0.defaults, conditions: Self.offScreen); defer { f.uploader.stop() }
        await f.uploader.bind(f.session)
        XCTAssertEqual(f.uploader.resumedReads, 1)
        XCTAssertEqual(f.uploader.partialReads, 1)
        try await eventually("left recap re-uploads without boundary line after excluded neighbor move") {
            f.http.wire.requests.on("/v1/mirror/conversations/\(left)").count == 1
                && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let expected = try await f.local.database.queue.read { db in try MirrorDocument.readAll(db, store: f.local.store) }
        let expectedData = try XCTUnwrap(expected.documents[String(left)])
        let expectedObject = try JSONSerialization.jsonObject(with: expectedData) as? [String: Any]
        let sentObject = try Self.json(f.http.wire.requests.on("/v1/mirror/conversations/\(left)").last)
        let expectedLinesObject = try XCTUnwrap(expectedObject?["lines"])
        let sentLinesObject = try XCTUnwrap(sentObject["lines"])
        let expectedLines = try JSONSerialization.data(withJSONObject: expectedLinesObject, options: [.sortedKeys])
        let sentLines = try JSONSerialization.data(withJSONObject: sentLinesObject, options: [.sortedKeys])
        XCTAssertEqual(sentLines, expectedLines)
        XCTAssertFalse(String(decoding: sentLines, as: UTF8.self).contains("Boundary line"))
    }
}

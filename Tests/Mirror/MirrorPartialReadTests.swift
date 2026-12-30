import XCTest
import GRDB
@testable import Recap

/// BAT3: a change-triggered mirror read rebuilds only the recaps commits touched (`MirrorDirty`) and reuses the
/// last read's documents for the rest. These hold a partial read to the whole-library read's answer, and keep SYN-1: a
/// recap leaves a partial read's snapshot (and so gets a remote DELETE) only when a whole-library read would drop it too.
extension MirrorUploaderTests {
    /// Three recaps 100 minutes apart, so a change to one is outside the others' `TranscriptCut.lookback`.
    @MainActor private func threeRecaps(_ f: Fixture) throws -> [Int64] { [try f.seed(0), try f.seed(10), try f.seed(20)] }

    /// A whole-library read with the change tables watching from then on, as the uploader runs it. `adoptRegion` false
    /// keeps every table watched: these fixtures hold no audio, so the read never selects `forgotten_range`.
    @MainActor private func watched(_ f: Fixture, adoptRegion: Bool = true, audioRoot: URL = FileManager.default.temporaryDirectory)
        throws -> (MirrorChangeTables, MirrorDocument.Cache) {
        let tables = MirrorChangeTables()
        let store = f.local.store
        let (cache, region) = try f.local.database.queue.writeWithoutTransaction { db -> (MirrorDocument.Cache, DatabaseRegion) in
            db.add(transactionObserver: tables, extent: .observerLifetime)
            let recorded = try MirrorDocument.readAllRecordingRegion(db, store: store, audioRoot: audioRoot)
            XCTAssertEqual(recorded.rebuilt, recorded.cache.entries.count, "a whole-library read builds every recap")
            return (recorded.cache, recorded.region)
        }
        tables.markInstalled()
        if adoptRegion { tables.adopt(region) }
        XCTAssertTrue(tables.takeDirty().full, "commits before the observer was added are unseen")
        return (tables, cache)
    }

    /// The partial read from `cache` with `changed`, and the whole-library read of the same database.
    @MainActor private func partial(_ f: Fixture, _ cache: MirrorDocument.Cache, _ changed: MirrorDirty)
        throws -> (part: MirrorDocument.Snapshot, whole: MirrorDocument.Snapshot, rebuilt: Int) {
        let store = f.local.store, root = FileManager.default.temporaryDirectory
        return try f.local.database.queue.read { db in
            let result = try MirrorDocument.read(db, store: store, audioRoot: root, previous: cache, changed: changed)
            var part = result.snapshot
            var whole = try MirrorDocument.readAll(db, store: store, audioRoot: root)
            // The read time only; the uploader sends it beside the documents, not in them.
            part.projectionGeneration = 0; whole.projectionGeneration = 0
            return (part, whole, result.rebuilt)
        }
    }

    @MainActor private func isAccountCarrier(_ data: Data?) throws -> Bool {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
        return object["account_projection"] as? Bool == true
    }

    /// New words in one recap rebuild that recap (and the one carrying the account sets) only, and the answer is the
    /// whole-library read's.
    @MainActor func testPartialReadAfterNewWordsMatchesTheWholeLibraryRead() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (tables, cache) = try watched(f)
        let start = t0 + 10 * 600_000
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='Jane: Buy seeds and compost' WHERE start_time=?", arguments: [Double(start) / 1000])
        }
        let changed = tables.takeDirty()
        XCTAssertFalse(changed.full, "a transcript chunk names the recaps around it")
        XCTAssertTrue(changed.touches(id: ids[1], start: start, end: start + 1_000, importID: nil))
        XCTAssertFalse(changed.touches(id: ids[2], start: t0 + 20 * 600_000, end: t0 + 20 * 600_000 + 1_000, importID: nil))
        let (part, whole, rebuilt) = try partial(f, cache, changed)
        XCTAssertEqual(part, whole)
        XCTAssertEqual(rebuilt, 1, "only the recap with changed words")
        XCTAssertTrue(String(decoding: try XCTUnwrap(part.documents[String(ids[1])]), as: UTF8.self).contains("compost"))
    }

    /// Nothing named: every recap, including the account-set carrier, is reused byte for byte.
    @MainActor func testPartialReadWithNothingChangedKeepsEveryRecap() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (_, cache) = try watched(f)
        let (part, whole, rebuilt) = try partial(f, cache, MirrorDirty())
        XCTAssertEqual(part, whole)
        XCTAssertEqual(Set(part.documents.keys), Set(ids.map(String.init)))
        XCTAssertEqual(rebuilt, 0)
    }

    @MainActor func testLibraryReadAndAudioManifestsMatchLegacyThroughLibraryChanges() throws {
        let audioFixture = try MirrorAudioTests.Fixture()
        let f = try Fixture(local: audioFixture.local)
        defer { audioFixture.close(); f.uploader.stop() }
        let audioID = String(audioFixture.id)
        let second = try f.seed(10, processed: false)
        let secondID = String(second)
        let store = f.local.store, root = audioFixture.root, queue = f.local.database.queue
        let (tables, initialCache) = try watched(f, adoptRegion: false, audioRoot: root)
        var cache = initialCache
        let uploadID = "5ac0ea44-7b0f-43cb-bc09-0504f010a5aa"

        func compare(_ stage: String, deferGlobalChanges: Bool = false) throws -> MirrorDocument.Snapshot {
            let changes = tables.takeDirty()
            let previous = cache
            let (legacy, current) = try queue.read { db in
                let legacy = try MirrorDocument.read(db, store: store, audioRoot: root) { db in
                    try Row.fetchAll(db, sql: MirrorDocument.librarySelectionSQL + " ORDER BY id").filter { row in
                        let start: Int64 = row["start_time"], end: Int64 = row["end_time"], importID: Int64? = row["import_id"]
                        if try RuleProcessingIntervals.policy(db, start: start, end: end).privateLevel == .noCloudAIOrClaude { return false }
                        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM claude_feed_application WHERE import_id=? AND acknowledged=0)",
                                                 arguments: [importID]) != true
                    }
                }.snapshot
                let current = try MirrorDocument.read(db, store: store, audioRoot: root, previous: previous,
                                                      changed: deferGlobalChanges ? .init() : changes)
                return (legacy, current)
            }
            cache = current.cache
            var expected = legacy, actual = current.snapshot
            // This generation is added next to the document on send. It is the only clock value in the snapshot.
            expected.projectionGeneration = 0; actual.projectionGeneration = 0
            // The old worker computed this each time it needed to compare a recording.
            expected.audioFingerprints = expected.audio.mapValues(\.fingerprint)
            XCTAssertEqual(actual, expected, stage)

            for (id, recording) in expected.audio {
                let oldManifest = try JSONSerialization.data(withJSONObject: [
                    "upload_id": uploadID, "content_type": "audio/mp4",
                    "duration_ms": recording.duration, "chunk_count": recording.chunks.count
                ], options: [.sortedKeys])
                let newRecording = try XCTUnwrap(actual.audio[id])
                let receipt = MirrorAudio.Receipt(fingerprint: try XCTUnwrap(actual.audioFingerprints[id]), uploadID: uploadID,
                                                  duration: newRecording.duration, chunks: newRecording.chunks)
                XCTAssertEqual(try receipt.manifestData(), oldManifest, stage)
            }
            return actual
        }

        let initial = try compare("initial read")
        XCTAssertEqual(Set(initial.documents.keys), [audioID, secondID])
        XCTAssertNotNil(initial.audio[audioID])
        XCTAssertEqual(try compare("unchanged"), initial)

        try queue.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET text='Jane: Buy compost' WHERE start_time=?",
                           arguments: [Double(t0 + 10 * 600_000) / 1000])
        }
        let edited = try compare("edit")
        XCTAssertNotEqual(edited.documents[secondID], initial.documents[secondID])
        try queue.write { db in
            try db.execute(sql: "CREATE TEMP TABLE mirror_restore AS SELECT * FROM conversation WHERE id=?", arguments: [second])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [second])
        }
        XCTAssertNil(try compare("delete").documents[secondID])
        try queue.write { db in
            try db.execute(sql: "INSERT INTO conversation SELECT * FROM mirror_restore")
            try db.execute(sql: "DROP TABLE mirror_restore")
        }
        XCTAssertNotNil(try compare("restore").documents[secondID])
        try queue.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [second])
        }
        let hidden = try compare("hidden in the app")
        XCTAssertNotNil(hidden.documents[secondID])
        let hiddenBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(hidden.documents[secondID])) as? [String: Any])
        XCTAssertEqual(hiddenBody[MirrorDocument.semanticOptInKey] as? Bool, false)

        try queue.write { db in
            // A future open-ended interval changes the account sets without touching either recap.
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,private_level,priority)
                VALUES('weaker',?,'noCloudAI',0)
                """, arguments: [t0 + 20 * 600_000])
        }
        let weak = try compare("weaker privacy", deferGlobalChanges: true)
        XCTAssertNotEqual(weak.accountProjection, initial.accountProjection)
        XCTAssertEqual(Set(weak.documents.keys), [audioID, secondID])
        try queue.write { db in
            // A stronger overlap wins even when it has lower priority. Keep the other recap.
            try db.execute(sql: "UPDATE rule_processing_interval SET start_time=? WHERE rule_id='weaker'", arguments: [t0])
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                VALUES('strongest',?,?,'noCloudAIOrClaude',1)
                """, arguments: [t0, t0 + 1_000])
        }
        let privateRead = try compare("stronger privacy")
        XCTAssertEqual(Set(privateRead.documents.keys), [secondID])
        XCTAssertNil(privateRead.audio[audioID])
        XCTAssertNil(privateRead.audioFingerprints[audioID])
    }

    /// SYN-1: a recap merged away or made private leaves a partial read even when no commit named it, because the library
    /// list and the exclusions are read in full every time, and no other recap leaves with it.
    @MainActor func testOnlyARecapAWholeReadWouldDropLeavesAPartialRead() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (_, cache) = try watched(f)
        let privateStart = t0 + 20 * 600_000
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [ids[1]])
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,transcriber,priority) VALUES('private',?,?,'noCloudAIOrClaude',NULL,0)",
                           arguments: [privateStart - 1_000, privateStart + 5_000])
        }
        let (part, whole, _) = try partial(f, cache, MirrorDirty())
        XCTAssertEqual(part, whole)
        XCTAssertEqual(Set(part.documents.keys), [String(ids[0])], "only the merged and the private recap left")
    }

    /// The account sets ride on the first recap with a document. When it leaves, the next one carries them in a partial
    /// read, as in a whole-library read.
    @MainActor func testAccountSetsMoveToTheNextRecapInAPartialRead() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (_, cache) = try watched(f)
        XCTAssertTrue(try isAccountCarrier(cache.entries[ids[0]]?.built?.document))
        XCTAssertFalse(try isAccountCarrier(cache.entries[ids[1]]?.built?.document))
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [ids[0]])
        }
        let (part, whole, _) = try partial(f, cache, MirrorDirty())
        XCTAssertEqual(part, whole)
        XCTAssertTrue(try isAccountCarrier(part.documents[String(ids[1])]))
        XCTAssertFalse(try isAccountCarrier(part.documents[String(ids[2])]))
    }

    /// A change that names no recap is `full`, and a `full` change rebuilds every recap.
    @MainActor func testChangeThatNamesNoRecapRebuildsEveryRecap() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (tables, cache) = try watched(f)
        try f.local.database.queue.write { db in try db.execute(sql: "UPDATE person SET name='Janet'") }
        let changed = tables.takeDirty()
        XCTAssertTrue(changed.full, "a renamed person can be in any recap")
        let (part, whole, rebuilt) = try partial(f, cache, changed)
        XCTAssertEqual(part, whole)
        XCTAssertEqual(rebuilt, ids.count)
    }

    /// Bugbot on #831: a transaction with a change that names no recap still names the recaps its mapped rows belong to,
    /// so a partial read off screen rebuilds those now.
    @MainActor func testUnnamedChangeKeepsTheRecapsItsTransactionNames() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (tables, _) = try watched(f)
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE person SET name='Janet'")
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Compost\",\"gist\":\"Spring\"}' WHERE scope='conversation' AND scope_key=?",
                           arguments: [String(ids[1])])
        }
        let changed = tables.takeDirty()
        XCTAssertTrue(changed.full)
        XCTAssertEqual(changed.conversations, [ids[1]])
    }

    /// Deleted rows can't be looked up: a lone delete is `full`, while a Forget's deletes are placed by its range.
    @MainActor func testDeletesAreFullUnlessTheirTransactionPlacesThem() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (tables, cache) = try watched(f, adoptRegion: false)
        let start = t0 + 10 * 600_000
        try f.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(1,?,?,'none')", arguments: [start, start + 1_000])
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time=?", arguments: [Double(start) / 1000])
        }
        let forget = tables.takeDirty()
        XCTAssertFalse(forget.full, "a Forget names its range")
        XCTAssertTrue(forget.touches(id: ids[1], start: start, end: start + 1_000, importID: nil))
        let (part, whole, _) = try partial(f, cache, forget)
        XCTAssertEqual(part, whole)

        let other = t0 + 20 * 600_000
        try f.local.database.queue.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time=?", arguments: [Double(other) / 1000])
        }
        XCTAssertTrue(tables.takeDirty().full, "a lone delete names no recap")
    }

    /// Release review addendum (#833): an item moved to another recap is named only by its new recap, so the move is a
    /// change that names no recap and the old recap is rebuilt too. A plain edit still names its recap.
    @MainActor func testItemMovedToAnotherRecapRebuildsTheOldOneToo() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (tables, cache) = try watched(f)
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE item SET conversation_id=? WHERE conversation_id=? AND kind='promise'", arguments: [ids[1], ids[0]])
        }
        let moved = tables.takeDirty()
        XCTAssertTrue(moved.full, "only the old value names the recap the item left")
        let (part, whole, _) = try partial(f, cache, moved)
        XCTAssertEqual(part, whole)

        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE item SET text='Order lavender' WHERE conversation_id=?", arguments: [ids[2]])
        }
        let edited = tables.takeDirty()
        XCTAssertFalse(edited.full)
        XCTAssertEqual(edited.conversations, [ids[2]])
    }

    /// A recap's own summary names it.
    @MainActor func testRecapSummaryNamesItsRecap() throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        let (tables, _) = try watched(f)
        try f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Compost\",\"gist\":\"Spring\"}' WHERE scope='conversation' AND scope_key=?",
                           arguments: [String(ids[2])])
        }
        let changed = tables.takeDirty()
        XCTAssertFalse(changed.full)
        XCTAssertEqual(changed.conversations, [ids[2]])
    }

    /// The uploader reads partly after its first whole-library read: an edit uploads from a partial read that rebuilt
    /// only what changed, and a recap merged away gets the only DELETE.
    @MainActor func testUploaderReadsPartlyAndDeletesOnlyTheRecapThatLeft() async throws {
        let f = try Fixture(wholeLibraryReadInterval: 1800, exportConditions: { .idle }); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first uploads settle") {
            f.http.wire.requests.recaps.count == 3 && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let partialReads = f.uploader.partialReads
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Compost\",\"gist\":\"Spring planting\"}' WHERE scope='conversation' AND scope_key=?",
                           arguments: [String(ids[1])])
        }
        try await eventually("the edit uploads") { f.http.wire.requests.recaps.count == 4 && !f.uploader.changePending && !f.uploader.busy }
        XCTAssertGreaterThan(f.uploader.partialReads, partialReads)
        XCTAssertLessThanOrEqual(f.uploader.lastRebuilt, 2)
        XCTAssertEqual(try Self.json(f.http.wire.requests.recaps.last)["title"] as? String, "Compost")

        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [ids[2]])
        }
        try await eventually("the merged recap is deleted") {
            f.http.wire.requests.contains { $0.httpMethod == "DELETE" } && !f.uploader.changePending && !f.uploader.busy
        }
        let deletes = f.http.wire.requests.filter { $0.httpMethod == "DELETE" }.compactMap(\.url?.lastPathComponent)
        XCTAssertEqual(deletes, [String(ids[2])])
    }

    /// JANK1: reads asked for together (bind, coming on screen, the worker) run one at a time, and each builds on the
    /// one before, so none of them reads the whole library because another was running.
    @MainActor func testOverlappingReadsWaitTheirTurnAndReadOnlyWhatChanged() async throws {
        let f = try Fixture(wholeLibraryReadInterval: 1800, exportConditions: { .idle }); defer { f.uploader.stop() }
        let ids = try threeRecaps(f)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first uploads settle") {
            f.http.wire.requests.recaps.count == 3 && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let reads = f.uploader.libraryReads, partialReads = f.uploader.partialReads
        try await f.local.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Compost\",\"gist\":\"Spring planting\"}' WHERE scope='conversation' AND scope_key=?",
                           arguments: [String(ids[1])])
        }
        let uploader = f.uploader
        async let screen: Void = uploader.refresh(.screen)
        async let worker: Void = uploader.refresh(.worker)
        async let change: Void = uploader.refresh(.change)
        _ = await (screen, worker, change)
        XCTAssertGreaterThanOrEqual(f.uploader.libraryReads - reads, 3)
        XCTAssertEqual(f.uploader.libraryReads - reads, f.uploader.partialReads - partialReads, "an overlapping read read the whole library")
        // The commit's own change wake may have queued a fourth read meanwhile; it is partial too.
        try await eventually("the edit uploads") { f.http.wire.requests.recaps.count == 4 && !f.uploader.changePending && !f.uploader.busy }
        XCTAssertEqual(try Self.json(f.http.wire.requests.recaps.last)["title"] as? String, "Compost")
    }

    /// On screen, a change that names no recap reads the whole library at once (off screen it waits for the interval).
    @MainActor func testOnScreenUnnamedChangeReadsTheWholeLibrary() async throws {
        let f = try Fixture(wholeLibraryReadInterval: 1800, exportConditions: { .idle }); defer { f.uploader.stop() }
        _ = try threeRecaps(f)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first uploads settle") {
            f.http.wire.requests.recaps.count == 3 && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let reads = f.uploader.libraryReads, partialReads = f.uploader.partialReads
        try await f.local.database.queue.write { db in try db.execute(sql: "UPDATE person SET name='Janet'") }
        try await eventually("the rename reads") { f.uploader.libraryReads > reads && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy }
        XCTAssertEqual(f.uploader.partialReads, partialReads)
        XCTAssertEqual(f.uploader.lastRebuilt, 3)
    }

    /// Bugbot on #831: off screen, a change that named no recap waits for a whole-library read, which runs when the
    /// interval ends even if no other commit comes.
    @MainActor func testOffScreenUnnamedChangeGetsAWholeLibraryReadWhenTheIntervalEnds() async throws {
        var conditions = MirrorExportPolicy.Conditions.idle
        conditions.onScreen = false
        let offScreen = conditions
        let f = try Fixture(wholeLibraryReadInterval: 3, exportConditions: { offScreen }); defer { f.uploader.stop() }
        _ = try threeRecaps(f)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("first uploads settle") {
            f.http.wire.requests.recaps.count == 3 && !f.uploader.changePending && f.uploader.readsInFlight == 0 && !f.uploader.busy
        }
        let partialReads = f.uploader.partialReads
        try await f.local.database.queue.write { db in try db.execute(sql: "UPDATE person SET name='Janet'") }
        try await eventually("the rename reads partly first") { f.uploader.partialReads > partialReads && f.uploader.readsInFlight == 0 }
        let reads = f.uploader.libraryReads
        try await eventually("a whole-library read follows without another commit") {
            f.uploader.libraryReads > reads && f.uploader.readsInFlight == 0 && f.uploader.lastRebuilt == 3
        }
    }
}

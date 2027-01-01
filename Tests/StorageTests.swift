import XCTest
import GRDB
@testable import Recap

final class StorageTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    func testNX6MigrationPreservesReferencedGrokPerson() throws {
        let path = try temporaryDirectory().appendingPathComponent("nx6.sqlite").path
        let fixture = try RecapDatabase(path: path, stopAfter: "cel1-cellular-backup-default-on")
        try fixture.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day) VALUES(1,1000,2000,'2026-11-15')")
            try db.execute(sql: "INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES(1,'fixture','g','extract','1',1,'new','live','done','openrouter','fixture','',1,1,1,1)")
            try db.execute(sql: "INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,1,'extract','1',1,'openrouter','fixture',1,1,'cloud',1)")
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(7,'Grok',1)")
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) VALUES(1,7)")
            try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,person_id,confidence) VALUES(1,'fixture',1,1,'fact','fixture','none',7,'high')")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,7,1)")
        }
        try fixture.queue.close()

        let migrated = try RecapDatabase(path: path)
        try migrated.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM person WHERE id=7"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job_input WHERE person_id=7"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE person_id=7"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_person WHERE person_id=7"), 1)
            XCTAssertNoThrow(try db.checkForeignKeys())
        }
    }
    func testStoreRoundTripRotationAndNotificationGaps() throws {
        let directory = try temporaryDirectory(), store = try CaptureStore(directory: directory)
        let frames = [
            CapturedFrame(arrivalUnixMilliseconds: 1_000, packetID: 65534, lastPacketID: 65535, streamID: 1, source: .live, opus: Data([0x98,1])),
            CapturedFrame(arrivalUnixMilliseconds: 1_020, packetID: 0, streamID: 1, source: .live, opus: Data([0x98,2])),
            CapturedFrame(arrivalUnixMilliseconds: 1_040, packetID: 3, streamID: 1, source: .live, opus: Data([0x98,3])),
            CapturedFrame(arrivalUnixMilliseconds: 1_060, packetID: 300, streamID: 1, source: .ring, opus: Data([0x98,4])),
            CapturedFrame(arrivalUnixMilliseconds: 1_080, packetID: 1000, streamID: 2, source: .live, opus: Data([0x98,5])),
            CapturedFrame(arrivalUnixMilliseconds: 601_000, packetID: 1001, streamID: 2, source: .live, opus: Data([0x98,6]))
        ]
        for frame in frames { try store.append(frame) }; try store.flush(); try store.close()
        let urls = store.segmentURLs(); XCTAssertEqual(urls.count, 2)
        var decoded: [CapturedFrame] = [], gaps: [CaptureGap] = []
        for url in urls {
            let reader = try CaptureFileReader(url: url)
            XCTAssertEqual(reader.codec, 21)
            while let frame = try reader.next() { decoded.append(frame) }; gaps += reader.gaps
        }
        XCTAssertEqual(decoded, frames)
        XCTAssertEqual(gaps, [CaptureGap(afterPacketID: 0, beforePacketID: 3, missingNotifications: 2)])
        XCTAssertThrowsError(try store.append(frames[0]))
    }
    func testReaderBuffersRecordsIntoSingle64KBRead() throws {
        let store = try CaptureStore(directory: temporaryDirectory())
        for index in 0..<1000 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(1_000 + index * 20),
                packetID: UInt16(index), source: .ring, opus: Data([0x98, 1])))
        }
        try store.close()
        let reader = try CaptureFileReader(url: XCTUnwrap(store.segmentURLs().first))
        while try reader.next() != nil {}
        XCTAssertLessThanOrEqual(reader.readSystemCallCount, 2,
            "a sub-64KB capture needs one buffered read and may need one EOF probe")
    }
    func testBackwardArrivalAfterStartIsRejectedButEqualTimeAccepted() throws {
        let store = try CaptureStore(directory: temporaryDirectory())
        for time: UInt64 in [1000, 2000, 2000] {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: time, packetID: 0, source: .live, opus: Data([0x98,1])))
        }
        XCTAssertThrowsError(try store.append(CapturedFrame(arrivalUnixMilliseconds: 1500, packetID: 1, source: .live, opus: Data([0x98,1])))) { error in
            guard case CaptureStoreError.clockBeforeStart = error else { return XCTFail("Unexpected: \(error)") }
        }
        try store.close()
    }
    func testFileProtectionOnDevice() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Simulator does not expose iOS Data Protection attributes; strict protection check requires a physical device.")
        #else
        let store = try CaptureStore(directory: temporaryDirectory())
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98,1])))
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
    }
    func testReaderRejectsCorruptHeaderAndTruncatedTail() throws {
        let directory = try temporaryDirectory(), store = try CaptureStore(directory: directory)
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 1, packetID: 0, source: .live, opus: Data([0x98,1])))
        try store.close(); let url = try XCTUnwrap(store.segmentURLs().first)
        let original = try Data(contentsOf: url)
        let corrupt = directory.appendingPathComponent("corrupt")
        try Data(original.dropLast()).write(to: corrupt)
        let reader = try CaptureFileReader(url: corrupt); XCTAssertThrowsError(try reader.next())
        var badHeader = original; badHeader[0] = 0
        try badHeader.write(to: corrupt); XCTAssertThrowsError(try CaptureFileReader(url: corrupt))
        try Data(original.prefix(8)).write(to: corrupt); XCTAssertThrowsError(try CaptureFileReader(url: corrupt))
    }
    func testMigrationFTSInsertUpdateDeleteAndReopen() throws {
        let path = try temporaryDirectory().appendingPathComponent("recap.sqlite").path
        let database = try RecapDatabase(path: path)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,100)")
            try db.execute(sql: "INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine) VALUES(1,1,100,101,'blue notebook Friday','fixture')")
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"), ["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "ring-custody-recording-uid", "own-model-run-provider", "own-model-ask-exchanges"])
            for table in ["segment", "connection_event", "bookmark", "transcript_chunk", "transcript_fts"] {
                XCTAssertTrue(try db.tableExists(table))
            }
        }
        XCTAssertEqual(try database.search("notebook"), ["blue notebook Friday"])
        try database.queue.write { db in try db.execute(sql: "UPDATE transcript_chunk SET text='green folder Monday' WHERE id=1") }
        XCTAssertEqual(try database.search("notebook"), [])
        XCTAssertEqual(try database.search("folder"), ["green folder Monday"])
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.search("Monday"), ["green folder Monday"])
        try reopened.queue.write { db in try db.execute(sql: "DELETE FROM transcript_chunk WHERE id=1") }
        XCTAssertEqual(try reopened.search("folder"), [])
        try database.record(CaptureEvent(unixMilliseconds: 1234, kind: "connected", detail: "test", appState: "background"))
        XCTAssertEqual(try database.queue.read { try Double.fetchOne($0, sql: "SELECT time FROM connection_event") }, 1.234)
    }
    func testRejectsForeignKeyAndReversedTranscriptRange() throws {
        let database = try RecapDatabase(path: ":memory:")
        XCTAssertThrowsError(try database.queue.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(999,2,3,'x','test')")
        })
        try database.queue.write { db in try db.execute(sql: "INSERT INTO segment(id,start_time) VALUES(1,0)") }
        XCTAssertThrowsError(try database.queue.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,3,2,'x','test')")
        })
    }
    func testIdleTimerFlushesWithoutAnotherAppend() throws {
        let store = try CaptureStore(directory: temporaryDirectory(), syncInterval: 1)
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98,1])))
        // A timer-driven flush must remain possible while ingestion is idle.
        let ready = expectation(description: "idle timer")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.15) { ready.fulfill() }
        wait(for: [ready], timeout: 3)
        try store.flush(); try store.close()
        let reader = try CaptureFileReader(url: XCTUnwrap(store.segmentURLs().first))
        XCTAssertEqual(try reader.next()?.packetID, 1)
    }
    /// Data loss: the production fsync cadence bounds power-loss exposure to at most 5 s, every frame still reaches
    /// the file before any sync (an app crash loses nothing), and flush, idle close and close each synchronize.
    func testDefaultSyncIntervalIsBoundedAndExplicitPathsStillSynchronize() throws {
        XCTAssertGreaterThan(CaptureStore.defaultSyncInterval, 0)
        XCTAssertLessThanOrEqual(CaptureStore.defaultSyncInterval, 5)
        let lock = NSLock(); var syncs = 0
        func count() -> Int { lock.lock(); defer { lock.unlock() }; return syncs }
        let store = try CaptureStore(directory: temporaryDirectory(), synchronize: { handle in
            lock.lock(); syncs += 1; lock.unlock(); try handle.synchronize()
        })
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 1000, packetID: 1, source: .live, opus: Data([0x98, 1])))
        XCTAssertEqual(count(), 1, "only the new file's header is synchronized when it opens")
        let url = try XCTUnwrap(store.openFileURL)
        let unsynced = try CaptureFileReader(url: url)
        XCTAssertEqual(try unsynced.next()?.packetID, 1, "the frame is in the file before any sync, not buffered")
        try store.flush()
        XCTAssertEqual(count(), 2, "flush synchronizes")
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 1020, packetID: 2, source: .live, opus: Data([0x98, 2])))
        try store.closeIfIdle(at: Date().addingTimeInterval(61))
        XCTAssertEqual(count(), 3, "idle close synchronizes")
        XCTAssertNil(store.openFileURL)
        try store.append(CapturedFrame(arrivalUnixMilliseconds: 90_000, packetID: 3, source: .live, opus: Data([0x98, 3])))
        XCTAssertEqual(count(), 4)
        try store.close()
        XCTAssertEqual(count(), 5, "close synchronizes")
        var ids: [UInt16] = []
        for segment in store.segmentURLs() {
            let reader = try CaptureFileReader(url: segment)
            while let frame = try reader.next() { ids.append(frame.packetID) }
        }
        XCTAssertEqual(ids, [1, 2, 3])
    }
}

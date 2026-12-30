import XCTest
import GRDB
@testable import Recap

/// AIQ1: final-recap spend and presentation invariants. No provider or network.
final class AIQ1Tests: XCTestCase {
    private func saveRecap(_ f: QueueFixture, conversation: Int64, body: String = "{\"title\":\"Original\",\"gist\":\"Keep me\"}") throws {
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation])!
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,?,'xai','fixture',1,1,'cloud',?)", arguments: [String(conversation), rev, f.now])
            try db.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,?,?)", arguments: [String(conversation), body, rev, db.lastInsertedRowID])
        }
    }

    func testPendantBacklogHoldsCloseUntilClearOrTwoHours() throws {
        let f = try QueueFixture()
        f.now = t0 + 10_000_000
        try f.chunk("held talk", t0, t0 + 60_000)
        try f.write { try $0.execute(sql: "INSERT INTO pendant_backlog(id,first_seen) VALUES(1,?)", arguments: [f.now]) }
        try f.builder.drain()
        XCTAssertEqual(try f.rows("SELECT state FROM conversation").first?["state"] as String?, "open")
        XCTAssertTrue(try f.jobs(1).isEmpty)
        try f.write { try $0.execute(sql: "DELETE FROM pendant_backlog") }
        try f.builder.drain()
        XCTAssertEqual(try f.jobs(1).map(\.reason), ["new"])

        let g = try QueueFixture(); g.now = t0 + 10_000_000
        try g.chunk("expired hold", t0, t0 + 60_000)
        try g.write { try $0.execute(sql: "INSERT INTO pendant_backlog(id,first_seen) VALUES(1,?)", arguments: [g.now - ConversationBuilder.pendantBacklogMaximum]) }
        try g.builder.drain()
        XCTAssertEqual(try g.jobs(1).map(\.reason), ["new"])
    }

    /// The last seconds of audio may still be on the pendant when the quiet rule is met. A close waits for that tail (it
    /// is closed against the last INFO's tail, not now), so speech in the tail joins the open conversation and the
    /// conversation gets one recap. The tail delays the close, it does not block it: streaming moves it on every INFO.
    func testPendantTailDelaysCloseSoItsSpeechGetsNoSecondRecap() throws {
        let end = t0 + 60_000, gap = ConversationBuilder.gap
        func state(_ f: QueueFixture) throws -> [String] { try f.rows("SELECT state FROM conversation WHERE state!='merged'").map { $0["state"] as String } }
        func tail(_ f: QueueFixture, _ from: Int64) throws {
            try f.write { try $0.execute(sql: "INSERT INTO pendant_backlog(id,tail_from) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET tail_from=excluded.tail_from", arguments: [from]) }
        }

        // Control, no tail known: the close comes at the rule, and the tail's speech reopens it for a second recap.
        let g = try QueueFixture()
        try g.chunk("talk", t0, end)
        g.now = end + gap + 5_000
        try g.builder.drain()
        XCTAssertEqual(try state(g), ["closed"])
        try g.chunk("tail words", end + 30_000, end + 40_000)
        try g.builder.drain()
        XCTAssertTrue(try g.count("SELECT count(*) FROM job WHERE reason='late_audio'") > 0, "the failure the tail prevents")

        let f = try QueueFixture()
        try f.chunk("talk", t0, end)
        f.now = end + gap + 5_000
        // The last INFO found audio from 10 s before now still on the pendant: the rule is not met before it.
        try tail(f, f.now - 10_000)
        try f.builder.drain()
        XCTAssertEqual(try state(f), ["open"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job"), 0)
        let tailHeld = "SELECT detail FROM connection_event WHERE kind='\(CloseTiming.heldKind)' AND detail LIKE 'pendant_tail %' ORDER BY id"
        XCTAssertEqual(try f.rows(tailHeld).map { $0["detail"] as String }, ["pendant_tail age_s=10"], "the tail is what kept it open")
        // The tail arrives (30 s after the last line, a pause that never splits) and the next INFO finds the ring empty.
        try f.chunk("tail words", end + 30_000, end + 40_000)
        try tail(f, f.now)
        try f.builder.drain()
        XCTAssertEqual(try state(f), ["open"], "the conversation grew; the rule restarts from its new last line")
        // Streaming goes on, each INFO about 13 s behind: the close comes once the rule is met before the tail.
        f.now = end + 40_000 + gap + 12_000
        try tail(f, f.now - 12_800)
        try f.builder.drain()
        XCTAssertEqual(try state(f), ["open"])
        f.now += 2_000
        try tail(f, f.now - 12_800)
        try f.builder.drain()
        XCTAssertEqual(try state(f), ["closed"])
        XCTAssertEqual(try f.rows(tailHeld).count, 1, "later tail holds within ten minutes are not logged again")
        XCTAssertEqual(try g.count("SELECT count(*) FROM connection_event WHERE detail LIKE 'pendant_tail %'"), 0)
        let id = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE state='closed'").first?["id"] as Int64?)
        XCTAssertEqual(try f.jobs(id).map(\.reason), ["new"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE reason='late_audio'"), 0)
    }

    /// A tail no INFO refreshed for longer than the cap (the pendant went away) is ignored, so it never blocks a close.
    func testStalePendantTailDoesNotHoldClose() throws {
        let f = try QueueFixture(), end = t0 + 60_000
        try f.chunk("talk", t0, end)
        f.now = end + ConversationBuilder.gap + 5_000
        try f.write { try $0.execute(sql: "INSERT INTO pendant_backlog(id,tail_from) VALUES(1,?)", arguments: [f.now - ConversationBuilder.pendantTailMaximum - 1]) }
        try f.builder.drain()
        XCTAssertEqual(try f.jobs(1).map(\.reason), ["new"])
    }

    /// The close-timing lines are phone-local like the shadow log: kept 14 days (pruned at launch with it), and a
    /// Forget deletes the lines whose conversation end is near the forgotten range, whichever path writes the range.
    func testCloseTimingLinesFollowForgetAndRetention() throws {
        let database = try RecapDatabase(path: ":memory:")
        func line(_ kind: String, _ detail: String, at ms: Int64) throws {
            try database.queue.write { try $0.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'unknown')",
                                                      arguments: [Double(ms) / 1000, kind, detail]) }
        }
        func details() throws -> [String] {
            try database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind IN (?,?) ORDER BY id",
                                                          arguments: [CloseTiming.closedKind, CloseTiming.heldKind]) }
        }
        let hour: Int64 = 3_600_000
        try line(CloseTiming.closedKind, "id=1 end_lag_s=700 coverage_lag_s=0", at: t0 + 700_000)          // ended at t0
        try line(CloseTiming.heldKind, "upgrade_pending id=1 end_lag_s=60", at: t0 + 60_000)              // ended at t0
        try line(CloseTiming.heldKind, "pendant_backlog age_s=5", at: t0 + 60_000)                        // no conversation
        try line(CloseTiming.heldKind, "pendant_tail age_s=12", at: t0 + 60_000)                          // no conversation
        try line(CloseTiming.closedKind, "id=2 end_lag_s=700 coverage_lag_s=0", at: t0 + 3 * hour + 700_000) // ended 3 h later
        try line("pendant", "connected", at: t0)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time) VALUES(1,1,?,?)", arguments: [t0 - 120_000, t0 - 60_000])
        }
        XCTAssertEqual(try details(), ["pendant_backlog age_s=5", "pendant_tail age_s=12", "id=2 end_lag_s=700 coverage_lag_s=0"],
                       "the lines naming an end near the forgotten minute go")
        try database.queue.write { try $0.execute(sql: "UPDATE forgotten_range SET end_time=? WHERE id=1", arguments: [t0 + 3 * hour]) }
        XCTAssertEqual(try details(), ["pendant_backlog age_s=5", "pendant_tail age_s=12"])
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM connection_event WHERE kind='pendant'") }, 1)

        let now = t0 + BoundaryObservation.retention + 120_000
        try line(CloseTiming.closedKind, "id=3 end_lag_s=10 coverage_lag_s=0", at: now - 60_000)
        try BoundaryShadow.prune(database: database, now: now)
        XCTAssertEqual(try details(), ["id=3 end_lag_s=10 coverage_lag_s=0"], "lines older than the retention go at launch")
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM connection_event WHERE kind='pendant'") }, 1,
                       "other capture log lines stay, however old")
    }

    /// A close held by transcription coverage names the oldest unsealed segment and its age (segment times are seconds,
    /// `now` is ms), at most once a minute per conversation.
    func testCoverageHoldIsLoggedOncePerMinutePerConversation() throws {
        let database = try RecapDatabase(path: ":memory:")
        let now = t0 + 600_000
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid,audio_path) VALUES(7,?,'00000000-0000-0000-0000-000000000007','a.opus')",
                           arguments: [Double(t0) / 1000])
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) VALUES(7)")
            for id in [1, 2] {
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'1970-01-01','open')",
                               arguments: [id, t0, t0 + 60_000])
            }
        }
        func held() throws -> [String] {
            try database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind=? ORDER BY id", arguments: [CloseTiming.heldKind]) }
        }
        try database.queue.write { try CloseTiming.heldByCoverage($0, conversation: 1, now: now) }
        try database.queue.write { try CloseTiming.heldByCoverage($0, conversation: 1, now: now + 30_000) }
        XCTAssertEqual(try held(), ["coverage id=1 end_lag_s=540 segment=7 age_s=600"])
        try database.queue.write { try CloseTiming.heldByCoverage($0, conversation: 2, now: now + 30_000) }
        XCTAssertEqual(try held().count, 2, "another conversation has its own minute")
        try database.queue.write { try CloseTiming.heldByCoverage($0, conversation: 1, now: now + 61_000) }
        XCTAssertEqual(try held().last, "coverage id=1 end_lag_s=601 segment=7 age_s=661")
    }

    /// The capture log says when each conversation closed and what held a close, so a report of conversations that
    /// never end can be read from the phone's data. Log only: one line per close, a hold at most every 10 minutes.
    /// #400 item 9: the close-timing lines are written inside the transaction that closes conversations. A line that
    /// cannot be written is dropped; it never undoes the drain's closes or their first recaps.
    func testAFailedCloseTimingLineDoesNotUndoTheClose() throws {
        let f = try QueueFixture()
        f.now = t0 + 10_000_000
        try f.chunk("talk", t0, t0 + 60_000)
        try f.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER close_timing_refused BEFORE INSERT ON connection_event
                WHEN new.kind IN ('\(CloseTiming.closedKind)','\(CloseTiming.heldKind)')
                BEGIN SELECT RAISE(ABORT,'close timing line refused'); END
                """)
        }
        try f.builder.drain()
        XCTAssertEqual(try f.rows("SELECT state FROM conversation").first?["state"] as String?, "closed")
        XCTAssertEqual(try f.jobs(1).map(\.reason), ["new"], "the close and its first recap commit without the line")
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind IN (?,?)", [CloseTiming.closedKind, CloseTiming.heldKind]), 0)
    }

    func testCloseAndHoldAreLoggedOnceWithoutChangingTheClose() throws {
        let f = try QueueFixture()
        f.now = t0 + 10_000_000
        try f.chunk("held talk", t0, t0 + 60_000)
        try f.write { try $0.execute(sql: "INSERT INTO pendant_backlog(id,first_seen) VALUES(1,?)", arguments: [f.now - 5_000]) }
        func lines(_ kind: String) throws -> [String] {
            try f.database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind=? ORDER BY id", arguments: [kind]) }
        }
        try f.builder.drain(); try f.builder.drain()
        XCTAssertEqual(try f.rows("SELECT state FROM conversation").first?["state"] as String?, "open")
        XCTAssertEqual(try lines(CloseTiming.heldKind).filter { $0.hasPrefix("pendant_backlog ") }, ["pendant_backlog age_s=5"],
                       "two drains in the same ten minutes log the hold once")
        f.now += CloseTiming.heldEvery
        try f.builder.drain()
        XCTAssertEqual(try lines(CloseTiming.heldKind).filter { $0.hasPrefix("pendant_backlog ") }.count, 2)
        XCTAssertTrue(try lines(CloseTiming.closedKind).isEmpty)

        try f.write { try $0.execute(sql: "DELETE FROM pendant_backlog") }
        try f.builder.drain(); try f.builder.drain()
        XCTAssertEqual(try f.jobs(1).map(\.reason), ["new"], "the close itself is unchanged")
        let closed = try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE state='closed'") }
        let id = try XCTUnwrap(closed)
        let lag = (f.now - (t0 + 60_000)) / 1000
        XCTAssertEqual(try lines(CloseTiming.closedKind), ["id=\(id) end_lag_s=\(lag) coverage_lag_s=0"], "one line per close, no audio times")
    }

    func testRecappedWordReplacementsKeepSummaryAndQueueNothing() throws {
        let f = try QueueFixture(), id = try f.conversation([("old words", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        for n in 1...3 {
            try f.write { db in
                try db.execute(sql: "UPDATE transcript_chunk SET text=?", arguments: ["upgrade \(n)"])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,1,?)", arguments: [t0, t0 + 60_000, f.now + Int64(n)])
            }
            try f.builder.drain()
        }
        XCTAssertEqual(try f.jobs(id).filter { $0.reason == "transcript_replaced" }.count, 0)
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(id)))
    }

    func testAutomaticRetranscriptionToSilenceDoesNotRestructurePublishedRecap() throws {
        let f = try QueueFixture(), id = try f.conversation([("old words", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        let desiredBefore = try f.jobs(id).filter { $0.desired && $0.reason != "new" }.map(\.id)
        let revision = try XCTUnwrap(try f.rows("SELECT transcript_rev FROM conversation WHERE id=?", [id]).first?["transcript_rev"] as Int64?)
        try f.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=1")
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,1,?)", arguments: [t0, t0 + 60_000, f.now])
        }

        try f.builder.drain()

        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE state='closed'"), 1, "v2 step 8: automatic transcription cannot split a published card")
        XCTAssertEqual(try f.rows("SELECT transcript_rev FROM conversation WHERE id=?", [id]).first?["transcript_rev"] as Int64?, revision)
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(id)))
        XCTAssertEqual(try f.jobs(id).filter { $0.desired && $0.reason != "new" }.map(\.id), desiredBefore)
    }

    func testLateAudioNeverRefreshesRecapAndOwnerUpdateQueuesOnce() throws {
        let f = try QueueFixture(), id = try f.conversation([("hour", t0, t0 + 3_600_000)])
        try saveRecap(f, conversation: id)
        try f.chunk("ten extra minutes", t0 + 10_000, t0 + 610_000, segment: 3)
        try f.builder.drain()
        XCTAssertTrue(try f.jobs(id).filter { $0.reason == "late_audio" }.isEmpty)
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(id)))
        let hint = try XCTUnwrap(try f.rows("SELECT update_hint FROM conversation WHERE id=?", [id]).first?["update_hint"] as String?)
        XCTAssertGreaterThanOrEqual((try JSONSerialization.jsonObject(with: Data(hint.utf8)) as? [String: Int64])?["added_speech_ms"] ?? 0, 9 * 60_000)

        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now) }
        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now) }
        XCTAssertEqual(try f.jobs(id).filter { $0.reason == "owner_update" && $0.desired }.count, 1)
    }

    func testReprocessOnceSkipsExistingRecap() throws {
        let f = try QueueFixture(), id = try f.conversation([("already done", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        try f.write { try $0.execute(sql: "PRAGMA user_version = \(ConversationRules.reprocessPending)") }
        try f.builder.drain()
        XCTAssertTrue(try f.jobs(id).filter { $0.reason == "stale" }.isEmpty)
    }

    func testQueueChokePointRefusesEveryAutomaticRewriteButAllowsOwnerImprove() throws {
        let f = try QueueFixture(), id = try f.conversation([("already written", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        try f.write { try $0.execute(sql: "DELETE FROM job") }

        for reason in ["new", "stale", "late_audio", "transcript_replaced", "import", "fallback_redo"] {
            try f.write { db in
                try ExtractionJobs.queue(db, target: String(id), rev: 99, reason: reason, settings: f.settings, now: f.now)
            }
        }
        XCTAssertTrue(try f.jobs(id).isEmpty)

        try f.write { db in
            try ExtractionJobs.queue(db, target: String(id), rev: 100, reason: "improve", settings: f.settings, now: f.now)
        }
        XCTAssertEqual(try f.jobs(id).filter { $0.reason == "improve" && $0.desired }.count, 1)
    }

    func testOneDayRollupJobPerFinishedConversationRecap() throws {
        let f = try QueueFixture()
        let ids = try [0, 20, 40].map { minute in
            try f.conversation([("talk \(minute)", t0 + Int64(minute) * 60_000, t0 + Int64(minute + 1) * 60_000)])
        }
        try f.write { try $0.execute(sql: "DELETE FROM job") }
        let day = try XCTUnwrap(try f.rows("SELECT day FROM conversation WHERE id=?", [ids[0]]).first?["day"] as String?)
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now })
        for id in ids {
            try saveRecap(f, conversation: id)
            try f.write { try f.store.bumpScopes($0, day: day) }
            _ = try scheduler.pass()
            XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='day' AND target=? AND state='queued'", [day]), 1)
            XCTAssertEqual(try scheduler.pass(), 0, "the close hold and rollup pass must coalesce")
            try f.write { try $0.execute(sql: "UPDATE job SET state='done',desired=1 WHERE kind='day' AND target=?", arguments: [day]) }
        }
        XCTAssertEqual(try f.rows("SELECT count(DISTINCT generation) AS n FROM job WHERE kind='day' AND target=?", [day]).first?["n"] as Int64?, 3)
    }

    func testRecappedNeighboursInsideSoftGapNeverRegroup() throws {
        for modelCombine in [false, true] {
            let f = try QueueFixture()
            let left = try f.conversation([("left", t0, t0 + 10_000)])
            try f.write { db in
                try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'model','looks_like_two',?)", arguments: [t0, t0 + 80_000, t0 + 70_000, f.now])
            }
            let right = try f.conversation([("right", t0 + 70_000, t0 + 80_000)])
            try saveRecap(f, conversation: left)
            try saveRecap(f, conversation: right)
            try f.write { db in
                try db.execute(sql: "DELETE FROM conversation_adjustment")
                if modelCombine {
                    try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('combine',?,?,NULL,'model','continues',?)", arguments: [t0, t0 + 80_000, f.now])
                }
            }
            try f.write { try $0.execute(sql: "DELETE FROM job") }

            try f.builder.rebuildAll()

            XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state='closed' ORDER BY start_time").map { $0["id"] as Int64 }, [left, right])
            XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 2)
            XCTAssertEqual(try f.count("SELECT count(*) FROM job"), 0)
        }
    }

    func testDayWaitsForRecapEventDespiteOtherFingerprintChanges() throws {
        let f = try QueueFixture(), id = try f.conversation([("talk", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        let day = try XCTUnwrap(try f.rows("SELECT day FROM conversation WHERE id=?", [id]).first?["day"] as String?)
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now })
        try f.write { try $0.execute(sql: "UPDATE job SET state='done',desired=0 WHERE kind='extract' AND reason='new' AND target=?", arguments: [String(id)]) }
        try f.write { db in
            try f.store.bumpScopes(db, day: day)
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=1 WHERE scope_key=?", arguments: [day])
        }
        _ = try scheduler.pass()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='day' AND target=? AND state='queued'", [day]), 1)
        try f.write { try $0.execute(sql: "UPDATE job SET state='done' WHERE kind='day'; UPDATE conversation SET end_time=end_time+60000 WHERE id=?", arguments: [id]) }
        XCTAssertEqual(try scheduler.pass(), 0, "late span growth alone must not refresh a day")

        try f.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,owner_named,last_seen) VALUES(99,'Before',1,?)", arguments: [f.now])
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) SELECT ?,99,run_id FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [id, String(id)])
            try db.execute(sql: "UPDATE person SET name='After' WHERE id=99")
        }
        XCTAssertEqual(try scheduler.pass(), 0, "renaming a person alone must not refresh a day")
        try f.write { try $0.execute(sql: "UPDATE rollup_input SET rev=rev+1,dirty_recap=1 WHERE scope_key=?", arguments: [day]) }
        XCTAssertEqual(try scheduler.pass(), 1, "an applied recap event queues exactly one day job")
        XCTAssertEqual(try scheduler.pass(), 0)
    }

    func testRecappedCombineQueuesOneSurvivorExtraction() throws {
        let f = try QueueFixture()
        try f.chunk("left", t0, t0 + 60_000, segment: 1)
        try f.chunk("right", t0 + 20 * 60_000, t0 + 21 * 60_000, segment: 2)
        try f.builder.drain()
        let ids = try f.rows("SELECT id FROM conversation WHERE state='closed' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 2)
        for id in ids { try saveRecap(f, conversation: id) }

        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.combine(ids[0], ids[1])

        let survivor = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE state='closed'").first?["id"] as Int64?)
        XCTAssertEqual(try f.jobs(survivor).filter { $0.reason == "late_audio" }.count, 1)
        XCTAssertEqual(try f.rows("SELECT count(*) AS n FROM job WHERE kind='extract' AND reason='late_audio' AND desired=1").first?["n"] as Int64?, 1)
    }

    func testRecappedSeparateQueuesOneExtractionPerSide() throws {
        let f = try QueueFixture()
        let id = try f.conversation([
            ("first", t0, t0 + 60_000),
            ("second", t0 + 90_000, t0 + 150_000)
        ])
        try saveRecap(f, conversation: id)

        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.separate(id, at: 2)

        let sides = try f.rows("SELECT id FROM conversation WHERE state='closed' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(sides.count, 2)
        for side in sides {
            XCTAssertEqual(try f.jobs(side).filter { $0.reason == "late_audio" && $0.desired }.count, 1)
        }
    }

    func testHeldDayIsReconsideredWhenConversationCloses() throws {
        let f = try QueueFixture()
        f.now = t0 + 61_000
        try f.chunk("still open", t0, t0 + 60_000)
        try f.builder.drain()
        let id = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE state='open'").first?["id"] as Int64?)
        try saveRecap(f, conversation: id)
        let day = try XCTUnwrap(try f.rows("SELECT day FROM conversation WHERE id=?", [id]).first?["day"] as String?)
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now })
        XCTAssertEqual(try scheduler.pass(), 0)
        let heldRev = try XCTUnwrap(try f.rows("SELECT rev FROM rollup_input WHERE scope_key=?", [day]).first?["rev"] as Int64?)

        f.now = t0 + 10 * 60_000
        try f.builder.drain()
        let closedRev = try XCTUnwrap(try f.rows("SELECT rev FROM rollup_input WHERE scope_key=?", [day]).first?["rev"] as Int64?)
        XCTAssertGreaterThan(closedRev, heldRev)
        try f.write { try $0.execute(sql: "DELETE FROM job WHERE kind='extract' AND target=?", arguments: [String(id)]) }
        _ = try scheduler.pass()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='day' AND target=? AND state='queued'", [day]), 1)
    }

    func testUnchangedRebuildHasZeroSpeechGrowth() throws {
        let f = try QueueFixture(), id = try f.conversation([("same audio", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        let baseline = try XCTUnwrap(try f.rows("SELECT recap_speech_ms FROM conversation WHERE id=?", [id]).first?["recap_speech_ms"] as Int64?)

        try f.builder.rebuildAll()

        let after = try XCTUnwrap(try f.rows("SELECT recap_speech_ms FROM conversation WHERE id=?", [id]).first?["recap_speech_ms"] as Int64?)
        let current = try f.database.queue.read { db in
            try ConversationBuilder.speechDuration(db, from: t0, to: t0 + 60_000)
        }
        XCTAssertEqual(after, baseline)
        XCTAssertEqual(max(0, current - baseline), 0)
        XCTAssertTrue(try f.jobs(id).filter { $0.reason == "late_audio" }.isEmpty)
    }

    func testPendingReplacementKeepsConversationAndDaySummariesReadable() throws {
        let f = try QueueFixture(), id = try f.conversation([("original", t0, t0 + 60_000)])
        try saveRecap(f, conversation: id)
        try f.write { db in
            try db.execute(sql: "INSERT INTO rollup_input(scope_key,rev) VALUES('2026-11-11',2) ON CONFLICT(scope_key) DO UPDATE SET rev=excluded.rev")
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('day','2026-11-11',1,'xai','fixture',1,1,'cloud',?)", arguments: [f.now])
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day','2026-11-11','{\"paragraph\":\"Old day\",\"sections\":[]}',1,?)", arguments: [db.lastInsertedRowID])
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id])
        }
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id))?.body.contains("Original"), true)
        XCTAssertEqual(try RollupStore(store: f.store).day("2026-11-11")?.paragraph, "Old day")
    }

    // MARK: - REG1: an automatic fold keeps the recap and offers Update recap

    /// Two closed cards a minute apart that a model split kept apart. With that split gone, the
    /// next rebuild folds the right card into the left with no owner adjustment. `continues`
    /// stands in for the right card's own first recap saying it continues the left one.
    private func foldedPair(recapLeft: Bool, recapRight: Bool, continues: Bool = false) throws -> (f: QueueFixture, left: Int64, right: Int64) {
        let f = try QueueFixture()
        let left = try f.conversation([("left", t0, t0 + 10_000)])
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'model','looks_like_two',?)", arguments: [t0, t0 + 80_000, t0 + 70_000, f.now])
        }
        let right = try f.conversation([("right", t0 + 70_000, t0 + 80_000)])
        if recapLeft { try saveRecap(f, conversation: left) }
        if recapRight { try saveRecap(f, conversation: right, body: "{\"title\":\"Right\",\"gist\":\"Only the right\"}") }
        try f.write { db in
            try db.execute(sql: "DELETE FROM conversation_adjustment")
            if continues {
                try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('combine',?,?,NULL,'model','continues',?)", arguments: [t0, t0 + 80_000, f.now])
            }
            try db.execute(sql: "DELETE FROM job")
        }
        return (f, left, right)
    }
    private func coverage(_ f: QueueFixture, _ id: Int64) throws -> [Int64?] {
        let row = try XCTUnwrap(try f.rows("SELECT coverage_start,coverage_end FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]).first)
        return [row["coverage_start"] as Int64?, row["coverage_end"] as Int64?]
    }
    private func regrouped(_ f: QueueFixture, _ id: Int64) throws -> Int64? {
        try f.rows("SELECT json_extract(update_hint,'$.regrouped') AS r FROM conversation WHERE id=?", [id]).first?["r"] as Int64?
    }
    private func updateNote(_ f: QueueFixture, _ id: Int64) throws -> String? {
        let detail = try f.database.queue.read { try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 80_000) }
        return detail.updateNote
    }

    /// EDGE1: a recap must not absorb speech across a standing place cut, even on later rebuilds.
    /// When the cut is undone, the two cards can fold as before.
    func testPublishedCardNeverAbsorbsSpeechAcrossAStandingCut() throws {
        let f = try QueueFixture()
        let left = try f.conversation([("left", t0, t0 + 10_000)])
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'signal',?,?)",
                           arguments: [t0, t0 + 80_000, t0 + 70_000, PlaceBoundary.reason, f.now])
        }
        let right = try f.conversation([("right", t0 + 70_000, t0 + 80_000)])
        try saveRecap(f, conversation: left)
        try f.write { try $0.execute(sql: "DELETE FROM job") }
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }, [left, right])
        XCTAssertNil(try regrouped(f, left), "the recap still covers its whole card")
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged'").count, 2, "a later rebuild never creeps across it")

        try f.write { try $0.execute(sql: "UPDATE conversation_adjustment SET undone_at=? WHERE origin='signal'", arguments: [f.now]) }
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged'").map { $0["id"] as Int64 }, [left], "with the cut undone, REG1 folds as before")
    }

    /// GRP-1: two published cards that touch (a standing cut with no pause between them) stay two cards on a
    /// rebuild. Both guards took the first card holding the shared instant, the left one, so the right card
    /// was folded into it and its recap retired.
    func testRebuildKeepsTwoPublishedCardsThatTouchAtACut() throws {
        let f = try QueueFixture()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'signal',?,?)",
                           arguments: [t0, t0 + 20_000, t0 + 10_000, PlaceBoundary.reason, f.now])
        }
        try f.chunk("left", t0, t0 + 10_000)
        try f.chunk("right", t0 + 10_000, t0 + 20_000)
        try f.builder.drain()
        let ids = try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 2, "the cut makes two cards")
        for id in ids { try saveRecap(f, conversation: id) }
        try f.write { try $0.execute(sql: "DELETE FROM job") }

        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }, ids)
        for id in ids { XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(id)), "each card keeps its recap") }
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged'").count, 2, "a later rebuild keeps them apart")
    }

    func testRebuildKeepsALongerCardWholeWhenItTouchesTheCardBefore() throws {
        // The right card's second line starts more than the soft gap after the left card's end, but well within it of
        // its own first line; judged against the left card, a rebuild used to cut the right card in two.
        let f = try QueueFixture()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'signal',?,?)",
                           arguments: [t0, t0 + 20_000, t0 + 10_000, PlaceBoundary.reason, f.now])
        }
        let second = t0 + 20_000 + ConversationBuilder.gap - 1_000
        try f.chunk("left", t0, t0 + 10_000)
        try f.chunk("right one", t0 + 10_000, t0 + 20_000)
        try f.chunk("right two", second, second + 10_000)
        try f.builder.drain()
        let ids = try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 2, "the cut makes two cards and the right one holds both its lines")
        for id in ids { try saveRecap(f, conversation: id) }
        try f.write { try $0.execute(sql: "DELETE FROM job") }

        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }, ids)
        XCTAssertEqual(try f.rows("SELECT end_time FROM conversation WHERE id=?", [ids[1]]).first?["end_time"] as Int64?, second + 10_000)
        for id in ids { XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(id))) }
    }
    func testRebuildKeepsAnUnrecappedCardWholeWhenItTouchesARecappedOne() throws {
        let f = try QueueFixture()
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'signal',?,?)",
                           arguments: [t0, t0 + 20_000, t0 + 10_000, PlaceBoundary.reason, f.now])
        }
        let second = t0 + 20_000 + ConversationBuilder.gap - 1_000
        try f.chunk("left", t0, t0 + 10_000)
        try f.chunk("right one", t0 + 10_000, t0 + 20_000)
        try f.chunk("right two", second, second + 10_000)
        try f.builder.drain()
        let ids = try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 2)
        try saveRecap(f, conversation: ids[0])
        try f.write { try $0.execute(sql: "DELETE FROM job") }

        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT end_time FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["end_time"] as Int64 },
                       [t0 + 10_000, second + 10_000], "the right card is not judged against the left card's end")
    }

    func testAutomaticFoldIntoRecappedCardKeepsRecapRecordsCoverageAndOffersUpdate() throws {
        let (f, left, right) = try foldedPair(recapLeft: true, recapRight: false)
        try f.builder.rebuildAll()

        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged'").map { $0["id"] as Int64 }, [left])
        XCTAssertEqual(try f.rows("SELECT merged_into FROM conversation WHERE id=?", [right]).first?["merged_into"] as Int64?, left)
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(left))?.body.contains("Keep me"), true, "write-once: the fold never rewrites the recap")
        XCTAssertEqual(try coverage(f, left), [t0, t0 + 10_000], "the recap covers the card's span before the fold")
        XCTAssertEqual(try regrouped(f, left), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract'"), 0, "the owner decides whether to pay for a rewrite")
        XCTAssertEqual(try updateNote(f, left), "This card now includes more conversation than its recap covers")
    }

    func testAutomaticFoldOfRecappedCardIntoUnrecappedCardKeepsItsRecapAndOffersUpdate() throws {
        let (f, left, right) = try foldedPair(recapLeft: false, recapRight: true, continues: true)
        try f.builder.rebuildAll()

        XCTAssertEqual(try f.rows("SELECT id FROM conversation WHERE state!='merged'").map { $0["id"] as Int64 }, [left])
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(left))?.body.contains("Only the right"), true, "the folded card's recap is carried, not rewritten")
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(right)))
        XCTAssertEqual(try coverage(f, left), [t0 + 70_000, t0 + 80_000], "the carried recap covers only the card it was written for")
        XCTAssertEqual(try regrouped(f, left), 1)
        XCTAssertTrue(try f.desired(left).isEmpty, "no automatic extraction for the folded card")
        XCTAssertTrue(try f.desired(right).isEmpty)
        XCTAssertEqual(try updateNote(f, left), "This card now includes more conversation than its recap covers")
    }

    func testOwnerCombineStillClearsTheRecapForItsRewriteAndAddsNoFoldHint() throws {
        let f = try QueueFixture()
        try f.chunk("left", t0, t0 + 60_000, segment: 1)
        try f.chunk("right", t0 + 20 * 60_000, t0 + 21 * 60_000, segment: 2)
        try f.builder.drain()
        let ids = try f.rows("SELECT id FROM conversation WHERE state='closed' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 2)
        for id in ids { try saveRecap(f, conversation: id) }

        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now }).combine(ids[0], ids[1])

        let survivor = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE state='closed'").first?["id"] as Int64?)
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(survivor)), "the owner's Combine clears the recap for its rewrite")
        XCTAssertEqual(try f.desired(survivor).filter { $0.reason == "late_audio" }.count, 1)
        XCTAssertNil(try regrouped(f, survivor))
    }

    func testOwnerUpdateOfAFoldedCardClearsTheOfferAndCoverageForGood() throws {
        let (f, left, _) = try foldedPair(recapLeft: true, recapRight: false)
        try f.builder.rebuildAll()
        XCTAssertEqual(try regrouped(f, left), 1)

        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: left, settings: f.settings, now: f.now) }
        try f.extract(left, extraction(title: "Whole card", gist: "Left and right", items: []))

        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(left))?.body.contains("Left and right"), true)
        XCTAssertNil(try f.rows("SELECT update_hint FROM conversation WHERE id=?", [left]).first?["update_hint"] as String?)
        XCTAssertEqual(try coverage(f, left), [nil, nil], "the new recap covers the whole card")
        XCTAssertNil(try updateNote(f, left))
        try f.builder.rebuildAll()
        XCTAssertNil(try f.rows("SELECT update_hint FROM conversation WHERE id=?", [left]).first?["update_hint"] as String?,
                     "speech the new recap already covers never offers Update again")
        XCTAssertTrue(try f.desired(left).isEmpty)
    }

    func testRedoOfAFoldedCardClearsRegroupedOffer() throws {
        let (f, left, _) = try foldedPair(recapLeft: true, recapRight: false)
        try f.builder.rebuildAll()
        XCTAssertEqual(try regrouped(f, left), 1)

        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [left])!
            try ExtractionJobs.queue(db, target: String(left), rev: rev, reason: "improve", settings: f.settings, now: f.now)
        }
        try f.extract(left, extraction(title: "Redone card", gist: "Left and right", items: []))

        XCTAssertNil(try regrouped(f, left))
        XCTAssertNil(try updateNote(f, left))
    }

    func testOwnerUpdateKeepsOfferForChunkArrivingAfterPrepare() throws {
        let (f, left, _) = try foldedPair(recapLeft: true, recapRight: false)
        try f.builder.rebuildAll()
        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: left, settings: f.settings, now: f.now) }
        let job = try XCTUnwrap(try f.desired(left).first { $0.reason == "owner_update" })
        let prepared = try f.prepare(job)

        try f.chunk("after the request", t0 + 80_000, t0 + 90_000, segment: 3)
        try f.builder.drain()
        let response = extraction(title: "Requested card", gist: "Left and right", items: [])
        XCTAssertEqual(try f.respond(prepared, response), .received)
        try f.queue.applyReady()

        let row = try XCTUnwrap(try f.rows("SELECT update_hint,recap_speech_ms FROM conversation WHERE id=?", [left]).first)
        let raw = try XCTUnwrap(row["update_hint"] as String?)
        let hint = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual((hint["added_speech_ms"] as? NSNumber)?.int64Value, 10_000)
        XCTAssertEqual(hint["regrouped"] as? Bool, true)
        XCTAssertEqual(row["recap_speech_ms"] as Int64?, 20_000,
                       "the baseline is the speech sent before the chunk arrived")
        XCTAssertNotNil(try updateNote(f, left))
    }

    func testFirstTextImportRecapWithLeadInHasNoUpdateOffer() throws {
        let f = try QueueFixture(), recorded = t0
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,timing,duration_ms,state,created_at)
                VALUES(1,'lead-in-import','text','paste',?,'owner',1,'given',30000,'ready',0)
                """, arguments: [recorded])
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,kind,import_id) VALUES(91,?,?,?,'text',1)",
                           arguments: [Double(recorded + 10_000) / 1000, Double(recorded + 20_000) / 1000,
                                       "10000000-0000-0000-0000-000000000091"])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(91,?,?,?,'text-import')",
                           arguments: [Double(recorded + 10_000) / 1000, Double(recorded + 20_000) / 1000, "imported words"])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(91,1)")
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(91,'added',?,?,1,0)",
                           arguments: [recorded + 10_000, recorded + 20_000])
        }
        try f.builder.drain()
        let conversation = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE import_id=1").first?["id"] as Int64?)
        try f.write { try $0.execute(sql: "UPDATE conversation SET recap_speech_ms=777 WHERE id=?", arguments: [conversation]) }

        try f.extract(conversation, extraction(title: "Imported", gist: "Text", items: []))

        let row = try XCTUnwrap(try f.rows("SELECT update_hint,recap_speech_ms FROM conversation WHERE id=?", [conversation]).first)
        XCTAssertNil(row["update_hint"] as String?)
        XCTAssertEqual(row["recap_speech_ms"] as Int64?, 777, "an import apply leaves the pendant-speech baseline alone")
    }

    func testOwnerConfirmedItemDoesNotDoubleCountRequestSpeech() throws {
        let f = try QueueFixture()
        let conversation = try f.conversation([
            ("first half", t0, t0 + 10_000),
            ("second half", t0 + 10_000, t0 + 20_000)
        ])
        try f.extract(conversation, extraction(items: [XItem(text: "Keep this", chunks: ["c1"])]))
        try f.store.confirm(uid: try XCTUnwrap(try f.items(conversation).first).uid)
        // queueOwnerUpdate is deliberately a no-op unless the card is currently offering an
        // update. This fixture is about overlapping item provenance in such a request, so give it
        // the offer that the owner is accepting before queueing the request.
        try f.write {
            try $0.execute(sql: "UPDATE conversation SET update_hint='{\"regrouped\":true}' WHERE id=?",
                           arguments: [conversation])
        }
        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: conversation, settings: f.settings, now: f.now) }
        let job = try XCTUnwrap(try f.desired(conversation).first { $0.reason == "owner_update" })
        let prepared = try f.prepare(job)

        try f.chunk("after the request", t0 + 20_000, t0 + 30_000)
        try f.builder.drain()
        XCTAssertEqual(try f.respond(prepared, extraction(title: "Updated", gist: "All", items: [])), .received)
        try f.queue.applyReady()

        let row = try XCTUnwrap(try f.rows("SELECT update_hint,recap_speech_ms FROM conversation WHERE id=?", [conversation]).first)
        let raw = try XCTUnwrap(row["update_hint"] as String?)
        let hint = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual((hint["added_speech_ms"] as? NSNumber)?.int64Value, 10_000)
        XCTAssertEqual(row["recap_speech_ms"] as Int64?, 20_000)
    }
}

import GRDB
import XCTest
@testable import Recap

/// FGT2: a backup predating the delete restores recaps its sweep wiped. Anything the backup cannot
/// cover is rewritten once, and nothing that quotes deleted words returns.
final class RecapRecoveryTests: XCTestCase {
    override func tearDownWithError() throws { try ForgetFixture.tearDownAll() }
    private func at(_ seconds: Int64) -> Int64 { 1_825_856_113_000 + seconds * 1000 } // 2027-11-10 14:15:13 UTC

    func testRestoresWhatTheSweepWipedReleasesTheRestAndKeepsRollupsWaitingUntilThen() throws {
        let f = try ForgetFixture()
        try f.chunk("segment", at(0), at(1))
        let backupAt: Int64 = 1_827_510_240_000   // 2027-11-29 17:44 UTC
        let stamp = backupAt + 3_600_000          // the delete, an hour later
        let run = try XCTUnwrap(f.insertRun(target: "1").run)
        var kept: Int64 = 0, deleted: Int64 = 0
        try f.write { db in
            func conversation(_ start: Int64, _ end: Int64, day: String) throws -> Int64 {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,'closed',1)", arguments: [start, end, day])
                return db.lastInsertedRowID
            }
            kept = try conversation(at(0), at(100), day: "2027-11-28")
            deleted = try conversation(at(1_000), at(1_100), day: "2027-11-28")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id,layout) VALUES('conversation',?,?,1,?,?)",
                           arguments: [String(kept), #"{"title":"Old title","gist":"Old gist"}"#, run, #"{"auto":true}"#])
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day','2027-11-28','{\"day\":1}',1,?)", arguments: [run])
            // The day that held the deleted words (`at` is 2027-11-10 in New York).
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day','2027-11-10','{\"day\":2}',1,?)", arguments: [run])
            func item(_ uid: String, _ quoted: (Int64, Int64)) throws {
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES(?,?,?,'fact','A key detail','high')",
                               arguments: [uid, kept, run])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')",
                               arguments: [db.lastInsertedRowID, quoted.0, quoted.1])
            }
            try item("plain", (at(10), at(20)))
            try item("quotes-deleted", (at(1_010), at(1_020)))
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(?,5,'Redo','{\"title\":\"Older\"}')", arguments: [kept])
        }
        // The phone's backup, made before the delete.
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)

        // The delete and its runaway sweep (FGT1), as the old build left them.
        var late: Int64 = 0
        try f.write { db in
            let ranges = #"{"ranges":[{"end_time":\#(at(1_100)),"start_time":\#(at(1_000))}]}"#
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('f','forget',?,?,?)", arguments: [stamp, ranges, stamp])
            try db.execute(sql: "DELETE FROM summary WHERE scope_key IN (?, '2027-11-28', '2027-11-10')", arguments: [String(kept)])
            try db.execute(sql: "DELETE FROM recap_version")
            try db.execute(sql: "DELETE FROM item WHERE owner_state='none'")
            try db.execute(sql: "UPDATE conversation SET transcript_rev=2 WHERE id=?", arguments: [kept])
            try db.execute(sql: """
                INSERT INTO rollup_input(scope_key,rev,dirty_recap) VALUES('2027-11-28',3,1)
                ON CONFLICT(scope_key) DO UPDATE SET rev=3,dirty_recap=1
                """)
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-29','closed',2)", arguments: [at(5_000), at(5_100)])
            late = db.lastInsertedRowID
            for target in [kept, late] {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                    prompt_version,schema_version,error,created_at,updated_at)
                    VALUES(?,?,'extract',?,1,1,2,'transcript_replaced','batch','held','openai','m','low',1,1,?,?,?)
                    """, arguments: ["sweep-\(target)", "sweep-\(target)", String(target), ForgetSweepRepair.heldError, stamp, stamp])
            }
            XCTAssertTrue(try RecapRecovery.pending(db), "rollups wait while the rewrites are held")
            XCTAssertEqual(try RecapRecovery.forgetStamp(db), stamp)
        }

        var outcome = RecapRecovery.Outcome()
        try backup.read { s in
            try f.write { db in
                outcome = try RecapRecovery.apply(db, snapshot: s, takenAt: backupAt, timeZone: TimeZone(identifier: "America/New_York")!, now: stamp + 10)
            }
        }
        XCTAssertEqual(outcome, RecapRecovery.Outcome(restored: 1, released: 1, scopes: 1))
        let summary = try XCTUnwrap(f.rows("SELECT body,input_rev,layout FROM summary WHERE scope='conversation' AND scope_key=?", [String(kept)]).first)
        XCTAssertEqual(summary["body"] as String, #"{"title":"Old title","gist":"Old gist"}"#)
        XCTAssertEqual(summary["layout"] as String?, #"{"auto":true}"#, "folding and the write-up's layout come back")
        XCTAssertEqual(summary["input_rev"] as Int64, 2, "current against today's transcript, so nothing re-queues it")
        XCTAssertEqual(try f.rows("SELECT uid FROM item WHERE conversation_id=?", [kept]).map { $0["uid"] as String }, ["plain"],
                       "an item quoting the deleted words never comes back")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item_source s JOIN item i ON i.id=s.item_id WHERE i.uid='plain'"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [kept]), 1, "Versions come back")
        XCTAssertEqual(try f.value("SELECT state FROM job WHERE job_key=?", ["sweep-\(kept)"]) as String?, "superseded", "a restored recap is not bought again")
        let released = try XCTUnwrap(f.rows("SELECT state,error FROM job WHERE job_key=?", ["sweep-\(late)"]).first)
        XCTAssertEqual(released["state"] as String, "queued", "no backup copy: written once")
        XCTAssertNil(released["error"] as String?)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='day' AND scope_key='2027-11-28'"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='day' AND scope_key='2027-11-10'"), 0,
                       "a day that held deleted words is written again, never restored")
        XCTAssertEqual(try f.value("SELECT dirty_recap FROM rollup_input WHERE scope_key='2027-11-28'") as Int64?, 0, "the restored day is not bought again")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(deleted)]), 0)
        try f.database.queue.read { XCTAssertFalse(try RecapRecovery.pending($0), "rollups resume") }

        // Running it again changes nothing.
        try backup.read { s in
            try f.write { db in
                XCTAssertEqual(try RecapRecovery.apply(db, snapshot: s, takenAt: backupAt, timeZone: .current, now: stamp + 20).released, 0)
            }
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE conversation_id=?", [kept]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [kept]), 1)
    }

    /// FGT4: an older backup fills what the newest lacks (bringing back a run a cleanup removed); only the
    /// delete's own day is rewritten on its own; an older recap in no backup waits for the owner.
    func testOlderBackupsFillInAndOlderDaysWaitForTheOwner() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let olderAt: Int64 = 1_827_426_793_000     // 2027-11-28 18:33:13 UTC
        let newerAt: Int64 = 1_827_510_240_000     // 2027-11-29 17:44 UTC
        let stamp = newerAt + 3_600_000
        var found: Int64 = 0, lost: Int64 = 0, today: Int64 = 0, rewritten: Int64 = 0
        try f.write { db in
            func conversation(_ start: Int64, day: String) throws -> Int64 {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,'closed',1)", arguments: [start, start + 60_000, day])
                return db.lastInsertedRowID
            }
            found = try conversation(at(0), day: "2027-11-18")
            lost = try conversation(at(1_000), day: "2027-11-18")
            today = try conversation(at(2_000), day: "2027-11-29")
            rewritten = try conversation(at(3_000), day: "2027-11-18")
        }
        let run = try XCTUnwrap(f.insertRun(target: String(found)).run)
        try f.insertSummary(scope: "conversation", key: String(found), body: #"{"title":"Found","gist":"From the older backup"}"#, run: run)
        let original = try XCTUnwrap(f.insertRun(target: String(rewritten)).run)
        try f.insertSummary(scope: "conversation", key: String(rewritten), body: #"{"title":"Original","gist":"Original gist"}"#, run: original)
        let older = try DatabaseQueue()
        try f.database.queue.backup(to: older)
        try f.write { try $0.execute(sql: "DELETE FROM summary WHERE scope='conversation'") }
        let newer = try DatabaseQueue()
        try f.database.queue.backup(to: newer)
        try f.write { db in
            try db.execute(sql: "DELETE FROM run WHERE id=?", arguments: [run])   // a later cleanup
            let ranges = #"{"ranges":[{"end_time":\#(at(9_100)),"start_time":\#(at(9_000))}]}"#
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('f','forget',?,?,?)", arguments: [stamp, ranges, stamp])
            // A later AI rewrite of an older card already landed.
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,2,?)",
                           arguments: [String(rewritten), #"{"title":"AI rewrite","gist":"Rewritten gist"}"#, original])
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('sweep-done','sweep-done','extract',?,1,1,2,'transcript_replaced','batch','done','openai','m','low',1,1,?,?)
                """, arguments: [String(rewritten), stamp, stamp])
            for target in [found, lost, today] {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                    prompt_version,schema_version,error,created_at,updated_at)
                    VALUES(?,?,'extract',?,1,1,2,'transcript_replaced','batch','held','openai','m','low',1,1,?,?,?)
                    """, arguments: ["sweep-\(target)", "sweep-\(target)", String(target), ForgetSweepRepair.heldError, stamp, stamp])
            }
        }

        var outcome = RecapRecovery.Outcome(), restored = Set<Int64>()
        try newer.read { s in
            try f.write { outcome = try RecapRecovery.restore($0, snapshot: s, takenAt: newerAt, timeZone: ny, now: stamp + 1, first: true, restored: &restored) }
        }
        XCTAssertEqual(outcome.restored, 0)
        try f.database.queue.read { XCTAssertTrue(try RecapRecovery.olderHeld($0, timeZone: ny), "so the next backup is tried") }
        try older.read { s in
            try f.write { outcome = outcome + (try RecapRecovery.restore($0, snapshot: s, takenAt: olderAt, timeZone: ny, now: stamp + 2, first: false, restored: &restored)) }
        }
        XCTAssertEqual(outcome.restored, 2)
        XCTAssertEqual(restored, [found, rewritten])
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(rewritten)]) as String?,
                       #"{"title":"Original","gist":"Original gist"}"#, "the original wins over the later AI rewrite")
        XCTAssertEqual(try f.value("SELECT body FROM recap_version WHERE conversation_id=?", [rewritten]) as String?,
                       #"{"title":"AI rewrite","gist":"Rewritten gist"}"#, "which stays in Versions")
        try f.database.queue.read { XCTAssertTrue(try RecapRecovery.olderLeft($0, timeZone: ny, restored: restored), "one is in no backup") }
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(found)]) as String?,
                       #"{"title":"Found","gist":"From the older backup"}"#)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM run WHERE id=?", [run]), 1, "the run the recap needs comes back")
        try f.write { outcome = outcome + (try RecapRecovery.settle($0, timeZone: ny, now: stamp + 3)) }
        XCTAssertEqual(outcome, RecapRecovery.Outcome(restored: 2, released: 1, scopes: 0, waiting: 1))
        func state(_ target: Int64) throws -> String? { try f.value("SELECT state||'/'||IFNULL(error,'') FROM job WHERE job_key=?", ["sweep-\(target)"]) }
        XCTAssertEqual(try state(found).map { String($0.prefix(11)) }, "superseded/")
        XCTAssertEqual(try state(today), "queued/", "the delete's own day is rewritten")
        XCTAssertEqual(try state(lost), "held/\(RecapRecovery.unmatchedError)", "an older day in no backup is never bought on its own")
        try f.database.queue.read { db in
            XCTAssertFalse(try RecapRecovery.pending(db), "rollups resume")
            XCTAssertEqual(try RecapRecovery.waiting(db), 1)
        }
        XCTAssertTrue(RecapRecovery.Problem.unmatched(1).message.hasPrefix("1 recap from before this update wasn't restored from a backup"))

        // The owner chose AI rewrites.
        try f.write { XCTAssertEqual(try RecapRecovery.releaseHeld($0, now: stamp + 4), 1) }
        XCTAssertEqual(try state(lost), "queued/")
    }

    /// FGT4 migration: rewrites the earlier build released for older days go back on hold unless already sent.
    func testMigrationHoldsUnsentOlderRewritesAgain() throws {
        let f = try ForgetFixture()
        let stamp: Int64 = 1_827_513_840_000   // 2027-11-29 18:44 UTC
        var ids: [String: Int64] = [:]
        try f.write { db in
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('f','forget',?,?,?)",
                           arguments: [stamp, #"{"ranges":[{"end_time":\#(at(9_100)),"start_time":\#(at(9_000))}]}"#, stamp])
            for (name, day, state) in [("queued", "2027-11-18", "queued"), ("sent", "2027-11-18", "batched"), ("today", "2027-11-29", "queued")] {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,'closed',1)",
                               arguments: [at(Int64(ids.count) * 100), at(Int64(ids.count) * 100 + 60), day])
                let id = db.lastInsertedRowID
                ids[name] = id
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                    prompt_version,schema_version,created_at,updated_at)
                    VALUES(?,?,'extract',?,1,1,2,'transcript_replaced','batch',?,'openai','m','low',1,1,?,?)
                    """, arguments: ["j\(id)", "j\(id)", String(id), state, stamp, stamp])
            }
            XCTAssertEqual(try RecapRecovery.reholdOlder(db, timeZone: TimeZone(identifier: "America/New_York")!, now: stamp + 1), 1)
        }
        func state(_ name: String) throws -> String? { try f.value("SELECT state FROM job WHERE target=?", [String(ids[name]!)]) }
        XCTAssertEqual(try state("queued"), "held")
        XCTAssertEqual(try state("sent"), "batched", "already sent: nothing to stop")
        XCTAssertEqual(try state("today"), "queued")
        try f.database.queue.read { XCTAssertTrue(try RecapRecovery.pending($0), "the next launch tries the backups again") }
    }

    /// FGT4: the migration, queue recovery and spend sweep keep work from older days on hold. This covers
    /// a job interrupted during send, a spend hold, a failure, a new generation and a queued day rollup.
    func testRecoveryHoldsOlderWorkUntilTheOwnerChooses() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let stamp: Int64 = 1_827_513_840_000   // 2027-11-29 18:44 UTC
        var ids: [String: Int64] = [:]
        try f.write { db in
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('f','forget',?,?,?)",
                           arguments: [stamp, #"{"ranges":[{"end_time":\#(at(99_100)),"start_time":\#(at(99_000))}]}"#, stamp])
            func job(_ key: String, target: Int64, state: String, error: String?, desired: Bool = true, created: Int64 = stamp) throws {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,desired,provider,model,effort,
                                    prompt_version,schema_version,error,created_at,updated_at)
                    VALUES(?,?,'extract',?,1,1,2,'transcript_replaced','batch',?,?,'openai','m','low',1,1,?,?,?)
                    """, arguments: [key, key, String(target), state, desired, error, created, created])
            }
            let cases: [(String, String, String, String?)] = [
                ("queued", "2027-11-18", "queued", nil), ("sending", "2027-11-18", "sending", nil), ("spend", "2027-11-17", "held", "held_spend"),
                ("failed", "2027-11-16", "failed", "server_error"), ("regen", "2027-11-18", "superseded", nil), ("today", "2027-11-29", "queued", nil),
            ]
            for (index, (name, day, state, error)) in cases.enumerated() {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,'closed',2)",
                               arguments: [at(Int64(index) * 100), at(Int64(index) * 100 + 60), day])
                ids[name] = db.lastInsertedRowID
                try job("sweep-\(name)", target: db.lastInsertedRowID, state: state, error: error, desired: state != "superseded")
            }
            // A settings change re-queued the swept card as a new generation, stamped after the delete.
            try job("regen-2", target: ids["regen"]!, state: "queued", error: nil, created: stamp + 5_000)
            // Relaunch queues a live `late_audio` rewrite for a card affected by the sweep.
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-12','closed',2)",
                           arguments: [at(5_000), at(5_060)])
            ids["wave"] = db.lastInsertedRowID
            try job("sweep-wave", target: ids["wave"]!, state: "superseded", error: nil, desired: false)
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('wave-2','wave-2','extract',?,1,1,3,'late_audio','live','queued','openai','m','low',1,1,?,?)
                """, arguments: [String(ids["wave"]!), stamp + 4_000, stamp + 4_000])
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,created_at,updated_at)
                VALUES('older-day','older-day','day','2027-11-18',1,1,1,'stale','live','queued','openai','m','low',1,1,?,?)
                """, arguments: [stamp + 6_000, stamp + 6_000])
            XCTAssertEqual(try RecapRecovery.reholdOlder(db, timeZone: ny, now: stamp + 7_000), 6)
        }
        try f.queue.recover(settings: f.settings)
        try f.write { _ = try SpendHolds.sweep($0, over: false, now: stamp + 8_000) }
        try f.database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM job j JOIN conversation c ON c.id=CAST(j.target AS INTEGER)
                WHERE j.kind='extract' AND j.desired=1 AND j.state NOT IN ('held','superseded','done') AND c.day < '2027-11-29'
                """), 0, "nothing before the delete day is sent without the owner")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job WHERE kind='day' AND target='2027-11-18' AND state!='superseded'"), 0,
                           "the day is not written from blank recaps")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job WHERE target=? AND desired=1 AND state='queued'", arguments: [String(ids["today"]!)]), 1,
                           "the delete's own day still goes ahead")
            XCTAssertTrue(try RecapRecovery.pending(db))
            XCTAssertEqual(try RecapRecovery.blockedDays(db), ["2027-11-12", "2027-11-16", "2027-11-17", "2027-11-18"])
        }
        XCTAssertTrue(RecapRecovery.blocks("2027-W46", ["2027-11-18"], timeZone: ny), "nor its week")
        XCTAssertFalse(RecapRecovery.blocks("2027-W47", ["2027-11-18"], timeZone: ny))

        // FGT5: the gate, where requests leave the phone. Nothing from before it closed goes out, today's included.
        let since = stamp + 7_500
        try f.write { try RecapRecovery.installGate($0, now: since) }
        let today = try XCTUnwrap(f.value("SELECT id FROM job WHERE target=? AND desired=1 AND state='queued'", [String(ids["today"]!)]) as Int64?)
        XCTAssertNil(try f.queue.prepare(jobID: today, gate: { true }), "the gate stops it before anything is built or sent")
        XCTAssertEqual(try f.value("SELECT state||'/'||error FROM job WHERE id=?", [today]) as String?, "held/\(RecapRecovery.gatedError)")
        try f.database.queue.read { db in
            XCTAssertTrue(try RecapRecovery.gates(db, kind: "day", target: "2027-11-29", reason: "stale", timeZone: ny))
            XCTAssertTrue(try RecapRecovery.gates(db, kind: "week", target: "2027-W46", reason: "stale", timeZone: ny))
            XCTAssertFalse(try RecapRecovery.gates(db, kind: "day", target: "2027-12-04", reason: "stale", timeZone: ny), "a new day passes")
            XCTAssertFalse(try RecapRecovery.gates(db, kind: "extract", target: String(ids["today"]!), reason: "improve", timeZone: ny), "an owner request passes")
            XCTAssertEqual(try RecapRecovery.waiting(db), 1, "counted in the question shown to the owner")
        }
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-29','closed',1)", arguments: [since + 60_000, since + 120_000])
            XCTAssertFalse(try RecapRecovery.gates(db, kind: "extract", target: String(db.lastInsertedRowID), reason: "new", timeZone: ny), "a new recording passes")
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-29','closed',1)", arguments: [stamp + 1_000, stamp + 2_000])
            XCTAssertFalse(try RecapRecovery.gates(db, kind: "extract", target: String(db.lastInsertedRowID), reason: "new", timeZone: ny),
                           "talk recorded after the delete and synced at this launch gets its first recap")
            XCTAssertTrue(try RecapRecovery.gates(db, kind: "extract", target: String(db.lastInsertedRowID), reason: "late_audio", timeZone: ny))
            // The owner releases held work once and opens the gate.
            XCTAssertEqual(try RecapRecovery.releaseHeld(db, now: since + 1), 7)
            XCTAssertNil(try RecapRecovery.gateSince(db))
        }
    }

    /// FGT6: one more pass brings back originals of cards the relaunch regrouped
    /// (matched by overlap, days before the delete only), keeps the later AI version in Versions, and the
    /// day summaries the gate holds reach the owner's question, so the gate can open. Nothing is sent.
    func testRematchRestoresRegroupedCardsAndTheGateCanOpen() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000          // 2027-11-29 17:44 UTC
        let stamp: Int64 = 1_827_538_080_330             // the delete, 2027-11-30 01:28:00.330 UTC
        let dayJob = "older-day"
        var ids: [String: Int64] = [:]
        try f.write { db in
            for (name, start, end, day) in [("moved", at(0), at(1_000), "2027-11-19"), ("far", at(2_000), at(3_000), "2027-11-19"),
                                            ("today", at(4_000), at(5_000), "2027-11-29")] {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,?,'closed',1)", arguments: [start, end, day])
                ids[name] = db.lastInsertedRowID
            }
        }
        for name in ["moved", "far", "today"] {
            let run = try XCTUnwrap(f.insertRun(target: String(ids[name]!)).run)
            try f.insertSummary(scope: "conversation", key: String(ids[name]!), body: #"{"title":"Original \#(name)"}"#, run: run)
        }
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        try f.write { db in
            // The delete, then the relaunch regrouped the cards and the AI rewrote them.
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('f','forget',?,?,?)",
                           arguments: [stamp, #"{"ranges":[{"end_time":\#(at(99_100)),"start_time":\#(at(99_000))}]}"#, stamp])
            try db.execute(sql: "UPDATE conversation SET end_time=?, transcript_rev=3 WHERE id=?", arguments: [at(1_200), ids["moved"]!])   // overlaps 1000/1200
            try db.execute(sql: "UPDATE conversation SET start_time=?, end_time=?, transcript_rev=3 WHERE id=?", arguments: [at(2_800), at(4_000), ids["far"]!])
            try db.execute(sql: "UPDATE conversation SET end_time=?, transcript_rev=3 WHERE id=?", arguments: [at(5_100), ids["today"]!])
            for (name, target) in ids {
                try db.execute(sql: "UPDATE summary SET body=? WHERE scope='conversation' AND scope_key=?", arguments: [#"{"title":"AI \#(name)"}"#, String(target)])
                for (key, reason, state, created) in [("sweep-\(name)", "transcript_replaced", "superseded", stamp), ("wave-\(name)", "late_audio", "done", stamp + 144_000)] {
                    try db.execute(sql: """
                        INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,desired,provider,model,effort,
                                        prompt_version,schema_version,created_at,updated_at)
                        VALUES(?,?,'extract',?,1,1,3,?,'live',?,?,'openai','m','low',1,1,?,?)
                        """, arguments: [key, key, String(target), reason, state, state == "done", created, created])
                }
            }
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                prompt_version,schema_version,error,created_at,updated_at)
                VALUES(?,?,'day','2027-11-19',1,1,1,'stale','live','held','openai','m','low',1,1,?,?,?)
                """, arguments: [dayJob, dayJob, RecapRecovery.gatedError, stamp + 200_000, stamp + 200_000])
            try RecapRecovery.installGate(db, now: stamp + 100_000)
            XCTAssertFalse(try RecapRecovery.pending(db), "the earlier recovery left nothing held")
            XCTAssertEqual(try RecapRecovery.waiting(db), 0, "so before FGT6 the owner was never asked")
            try RecapRecovery.requestRematch(db)   // the migration
            XCTAssertTrue(try RecapRecovery.pending(db))
            XCTAssertNotNil(try RecapRecovery.forgetStamp(db))
        }

        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                let outcome = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 300_000, first: true, restored: &restored)
                    + RecapRecovery.settle(db, timeZone: ny, now: stamp + 300_000)
                try RecapRecovery.rematchDone(db)
                XCTAssertEqual(outcome.restored, 1)
                XCTAssertEqual(outcome.released, 0, "nothing is sent")
            }
        }
        func body(_ name: String) throws -> String? { try f.value("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(ids[name]!)]) }
        XCTAssertEqual(try body("moved"), #"{"title":"Original moved"}"#, "a regrouped card still overlapping its backup gets its original back")
        XCTAssertEqual(try f.value("SELECT body FROM recap_version WHERE conversation_id=?", [ids["moved"]!]) as String?, #"{"title":"AI moved"}"#,
                       "the later AI version stays in Versions")
        XCTAssertEqual(try body("far"), #"{"title":"AI far"}"#, "too little overlap: not the same card")
        XCTAssertEqual(try body("today"), #"{"title":"AI today"}"#, "the delete's own day matches exact spans only")
        try f.database.queue.read { db in
            XCTAssertFalse(try RecapRecovery.pending(db))
            XCTAssertEqual(try RecapRecovery.waiting(db), 0)
            XCTAssertEqual(try RecapRecovery.waitingSummaries(db), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job WHERE state IN ('queued','sending')"), 0, "nothing goes out without him")
        }
        XCTAssertTrue(RecapRecovery.Problem.unmatched(0, summaries: 1).message.hasPrefix("1 day summary from before this update is waiting"))
        // The owner's tap opens the gate.
        try f.write { db in
            XCTAssertEqual(try RecapRecovery.keepAsTheyAre(db, now: stamp + 400_000), 0)
            XCTAssertNil(try RecapRecovery.gateSince(db))
        }
        XCTAssertEqual(try f.value("SELECT state FROM job WHERE job_key=?", [dayJob]) as String?, "queued",
                       "the day summary is queued once the owner opens the gate")
    }

    /// FGT7: people learning, related links and topic summaries obey the recovery gate: talk from before
    /// the delete never goes out on its own while it is closed; talk recorded after the delete passes.
    func testOtherAIUsesObeyTheGate() throws {
        let f = try ForgetFixture()
        let stamp: Int64 = 1_827_538_080_330
        let run = try XCTUnwrap(f.insertRun(target: "1").run)
        try f.write { db in
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES('f','forget',?,?,?)",
                           arguments: [stamp, #"{"ranges":[{"end_time":1,"start_time":0}]}"#, stamp])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev) VALUES(1,?,?,'2027-11-19','closed',1),(2,?,?,'2027-11-29','closed',1),(3,?,?,'2027-11-29','closed',1)",
                           arguments: [stamp - 9_000_000, stamp - 8_000_000, stamp + 60_000, stamp + 120_000, stamp - 500_000, stamp - 400_000])
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,desired,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                VALUES('sweep','sweep','extract','3',1,1,1,'transcript_replaced','live','superseded',0,'openai','m','low',1,1,?,?)
                """, arguments: [stamp, stamp])
            try db.execute(sql: "INSERT INTO thread(id,title) VALUES(7,'Old'),(8,'New')")
            try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(1,7,?),(2,7,?),(2,8,?)", arguments: [run, run, run])
            XCTAssertFalse(try RecapRecovery.gatesConversation(db, id: 1), "no gate on an untouched account")
            try RecapRecovery.installGate(db, now: stamp + 300_000)
            XCTAssertTrue(try RecapRecovery.gatesConversation(db, id: 1))
            XCTAssertTrue(try RecapRecovery.gatesConversation(db, id: 3), "the delete's own day, before the delete")
            XCTAssertFalse(try RecapRecovery.gatesConversation(db, id: 2), "recorded after the delete")
            XCTAssertTrue(try RecapRecovery.gatesTopic(db, id: 7))
            XCTAssertFalse(try RecapRecovery.gatesTopic(db, id: 8))
            try RecapRecovery.keepAsTheyAre(db, now: stamp + 400_000)
            XCTAssertFalse(try RecapRecovery.gatesConversation(db, id: 1), "the owner opens the gate")
            XCTAssertFalse(try RecapRecovery.gatesTopic(db, id: 7))
        }
    }

    // MARK: FGT8

    /// An automatic job and its run, finished when it was queued.
    private func rewrite(_ db: Database, target: String, kind: String = "extract", reason: String, at stamp: Int64) throws -> Int64 {
        let key = "\(reason)-\(kind)-\(target)-\(stamp)"
        try db.execute(sql: """
            INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                            prompt_version,schema_version,created_at,updated_at)
            VALUES(?,?,?,?,1,1,3,?,'live','done','openai','m','low',1,1,?,?)
            """, arguments: [key, key, kind, target, reason, stamp, stamp])
        try db.execute(sql: """
            INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,applied,finished_at)
            VALUES(?,?,?,3,'openai','m',1,1,'low','cloud',1,?)
            """, arguments: [db.lastInsertedRowID, kind, target, stamp])
        return db.lastInsertedRowID
    }
    private func forget(_ db: Database, _ uid: String, at stamp: Int64) throws {
        try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload,replayed_at) VALUES(?,'forget',?,?,?)",
                       arguments: [uid, stamp, #"{"ranges":[{"end_time":\#(at(99_100)),"start_time":\#(at(99_000))}]}"#, stamp])
    }
    private func sweep(_ db: Database, target: Int64, at stamp: Int64, state: String = "superseded") throws {
        let key = "sweep-\(target)-\(stamp)"
        try db.execute(sql: """
            INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,desired,provider,model,effort,
                            prompt_version,schema_version,created_at,updated_at)
            VALUES(?,?,'extract',?,1,1,2,'transcript_replaced','batch',?,?,'openai','m','low',1,1,?,?)
            """, arguments: [key, key, String(target), state, state != "superseded", stamp, stamp])
    }

    /// FGT8: an earlier delete can also have sweep rows, but recovery must use the latest runaway delete.
    /// Migration freezes that choice so a later delete cannot move it. An account without a runaway sweep gets nothing.
    func testTheRunawayDeleteIsTheOneUndoneNotAnEarlierOne() throws {
        let f = try ForgetFixture()
        let early: Int64 = 1_826_307_902_900, incident: Int64 = 1_827_538_080_330, later = incident + 86_400_000
        try f.write { db in
            try forget(db, "early", at: early); try forget(db, "incident", at: incident); try forget(db, "later", at: later)
            for index in 0..<Int64(12) {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-11','closed',2)",
                               arguments: [at(index * 100), at(index * 100 + 60)])
                let id = db.lastInsertedRowID
                try sweep(db, target: id, at: early, state: "done")
                try sweep(db, target: id, at: incident)
                if index < 2 { try sweep(db, target: id, at: later, state: "done") }
            }
            XCTAssertEqual(try RecapRecovery.deleteStamp(db), later, "until the migration: the latest delete with sweep rows")
            try RecapRecovery.freezeIncident(db)
            XCTAssertEqual(try RecapRecovery.deleteStamp(db), incident, "the latest runaway delete: not an earlier one, not a later small one")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job WHERE \(RecapRecovery.sweepJob)"), 12, "only its own sweep rows")
            XCTAssertTrue(try RecapRecovery.pending(db), "the recovery runs once more")
        }
        let g = try ForgetFixture()
        try g.write { db in
            try forget(db, "small", at: incident)
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-11','closed',2)", arguments: [at(0), at(60)])
            try sweep(db, target: db.lastInsertedRowID, at: incident, state: "done")
            try RecapRecovery.freezeIncident(db)
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [RecapRecovery.incidentKey]))
            XCTAssertFalse(try RecapRecovery.pending(db), "no runaway delete: nothing runs")
        }
    }

    /// FGT8: a card the relaunch regrouped under a new id gets its original back by span; its AI recap stays in
    /// Versions, the model's hiding since the delete is undone, and the day summary the AI rewrote comes back.
    func testACardWithANewIdGetsItsOriginalBack() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000, stamp: Int64 = 1_827_538_080_330
        var old: Int64 = 0, card: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-10','closed',1)", arguments: [at(0), at(600)])
            old = db.lastInsertedRowID
        }
        let original = try XCTUnwrap(f.insertRun(target: String(old)).run)
        try f.insertSummary(scope: "conversation", key: String(old), body: #"{"title":"Original"}"#, run: original)
        try f.insertSummary(scope: "day", key: "2027-11-10", body: #"{"day":"original"}"#, run: original)
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        try f.write { db in
            try forget(db, "incident", at: stamp)
            try sweep(db, target: old, at: stamp)
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-10','closed',3)", arguments: [at(0), at(600)])
            card = db.lastInsertedRowID
            try db.execute(sql: "UPDATE conversation SET state='merged', merged_into=? WHERE id=?", arguments: [card, old])
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation'")
            let ai = try rewrite(db, target: String(card), reason: "late_audio", at: stamp + 1_000)
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"AI\"}',3,?)", arguments: [String(card), ai])
            try ConversationOperations(store: f.store, now: { stamp + 2_000 }).record(db, kind: "ambient", start: at(0), end: at(600), value: true, previous: false,
                                                                                         reason: "media", origin: .model, createdAt: stamp + 2_000)
            try db.execute(sql: "UPDATE conversation SET ambient=1, hidden_reason='media' WHERE id=?", arguments: [card])
            let day = try rewrite(db, target: "2027-11-10", kind: "day", reason: "stale", at: stamp + 3_000)
            try db.execute(sql: "UPDATE summary SET body='{\"day\":\"AI\"}', run_id=? WHERE scope='day'", arguments: [day])
        }
        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                let outcome = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 10_000, first: true, restored: &restored)
                XCTAssertEqual(outcome.restored, 1)
                XCTAssertEqual(outcome.scopes, 1)
            }
        }
        XCTAssertEqual(restored, [card])
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(card)]) as String?, #"{"title":"Original"}"#)
        XCTAssertEqual(try f.value("SELECT body FROM recap_version WHERE conversation_id=?", [card]) as String?, #"{"title":"AI"}"#, "the AI version stays in Versions")
        XCTAssertEqual(try f.value("SELECT ambient FROM conversation WHERE id=?", [card]) as Int64?, 0, "shown as it was before the delete")
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='day'") as String?, #"{"day":"original"}"#, "the day summary comes back too")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE state IN ('queued','sending')"), 0, "nothing is sent")
    }

    /// FGT8: keep versions the owner restored and day summaries they improved since the delete.
    func testWhatTheOwnerChoseSinceTheDeleteStays() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000, stamp: Int64 = 1_827_538_080_330
        var card: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-10','closed',1)", arguments: [at(0), at(600)])
            card = db.lastInsertedRowID
        }
        let original = try XCTUnwrap(f.insertRun(target: String(card)).run)
        try f.insertSummary(scope: "conversation", key: String(card), body: #"{"title":"Original"}"#, run: original)
        try f.insertSummary(scope: "day", key: "2027-11-10", body: #"{"day":"original"}"#, run: original)
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        try f.write { db in
            try forget(db, "incident", at: stamp)
            try sweep(db, target: card, at: stamp)
            let ai = try rewrite(db, target: String(card), reason: "late_audio", at: stamp + 1_000)
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"AI\"}', run_id=? WHERE scope='conversation'", arguments: [ai])
            // The owner restores a different version.
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(?,?,'Restore','{\"title\":\"AI\"}')", arguments: [card, stamp + 2_000])
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Picked\"}' WHERE scope='conversation'")
            let improved = try rewrite(db, target: "2027-11-10", kind: "day", reason: "improve", at: stamp + 3_000)
            try db.execute(sql: "UPDATE summary SET body='{\"day\":\"improved\"}', run_id=? WHERE scope='day'", arguments: [improved])
        }
        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                let outcome = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 10_000, first: true, restored: &restored)
                XCTAssertEqual(outcome.restored, 0)
                XCTAssertEqual(outcome.scopes, 0)
            }
        }
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='conversation'") as String?, #"{"title":"Picked"}"#)
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='day'") as String?, #"{"day":"improved"}"#)
    }

    /// FGT8: when AI rewrites split an older card, rejoin it over its original span and restore its recap.
    /// Keep the AI recaps in Versions and the cut undone, without queuing new work.
    func testPiecesTheAICutApartAreRejoinedAndGetTheOriginalBack() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000, stamp: Int64 = 1_827_538_080_330
        let card = try f.conversation([("One.", at(0), at(20)), ("Two.", at(30), at(50)), ("Three.", at(60), at(80))])
        let original = try XCTUnwrap(f.insertRun(target: String(card)).run)
        try f.insertSummary(scope: "conversation", key: String(card), body: #"{"title":"Original"}"#, run: original)
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        // The delete's sweep wiped the recap; the relaunch's AI rewrite cut the card at "Two." and wrote each piece.
        var piece: Int64 = 0
        try f.write { db in
            try forget(db, "incident", at: stamp)
            try sweep(db, target: card, at: stamp)
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation'")
            let operations = ConversationOperations(store: f.store, now: { stamp + 1 })
            _ = try operations.record(db, kind: "split", start: at(0), end: at(80), point: at(30), origin: .model, createdAt: stamp + 1)
            try operations.rebuild(db)
            piece = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE state!='merged' AND start_time=?", arguments: [at(30)]))
            XCTAssertNotEqual(piece, card)
            for (id, title) in [(card, "AI one"), (piece, "AI two")] {
                let run = try rewrite(db, target: String(id), reason: "late_audio", at: stamp + 2)
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,?)",
                               arguments: [String(id), #"{"title":"\#(title)"}"#, run])
            }
            // The day summary was already written from the AI recaps before the restore.
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0")
        }
        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                let operations = ConversationOperations(store: f.store, now: { stamp + 10 })
                let outcome = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 10, first: true,
                                                        restored: &restored, regroup: { try operations.rebuild($0) })
                XCTAssertEqual(outcome.restored, 1)
            }
        }
        let cards = try f.rows("SELECT id,start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time")
        XCTAssertEqual(cards.count, 1, "one card again")
        let id: Int64 = cards[0]["id"]
        XCTAssertEqual(cards[0]["start_time"] as Int64, at(0)); XCTAssertEqual(cards[0]["end_time"] as Int64, at(80))
        XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]) as String?, #"{"title":"Original"}"#)
        let versions = try RecapVersionStore(database: f.database).versions(conversationID: id).map(\.body).sorted()
        XCTAssertEqual(versions, [#"{"title":"AI one"}"#, #"{"title":"AI two"}"#], "both AI pieces stay in Versions")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_adjustment WHERE kind='split' AND undone_at IS NULL"), 0, "the AI's cut stays undone")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind='extract' AND state IN ('queued','sending','failed')"), 0, "nothing goes to the AI")
        XCTAssertTrue(restored.contains(piece), "no older backup is searched for the piece")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM rollup_input WHERE dirty_recap=1"), 0,
                       "putting the original back never marks the older day to be bought again")
    }

    /// FGT8: when the rebuild cannot give back the backup's card, nothing changes.
    func testPiecesStayWhenTheRebuildCannotRejoinThem() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000, stamp: Int64 = 1_827_538_080_330
        let card = try f.conversation([("One.", at(0), at(20)), ("Two.", at(30), at(50))])
        let original = try XCTUnwrap(f.insertRun(target: String(card)).run)
        try f.insertSummary(scope: "conversation", key: String(card), body: #"{"title":"Original"}"#, run: original)
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        try f.write { db in
            try forget(db, "incident", at: stamp)
            try sweep(db, target: card, at: stamp)
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation'")
            let operations = ConversationOperations(store: f.store, now: { stamp + 1 })
            _ = try operations.record(db, kind: "split", start: at(0), end: at(50), point: at(30), origin: .model, createdAt: stamp + 1)
            try operations.rebuild(db)
            for id in try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE state!='merged'") {
                let run = try rewrite(db, target: String(id), reason: "late_audio", at: stamp + 2)
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"AI\"}',1,?)", arguments: [String(id), run])
            }
        }
        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                // A rebuild that changes nothing: the pieces stay apart.
                let outcome = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 10, first: true,
                                                        restored: &restored, regroup: { _ in })
                XCTAssertEqual(outcome.restored, 0)
            }
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state!='merged'"), 2)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND body='{\"title\":\"AI\"}'"), 2, "their recaps are untouched")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_adjustment WHERE kind='split' AND undone_at IS NULL"), 1)
    }

    /// FGT9: a model join can place a piece of one backup card inside a neighbouring card, beyond FGT8's
    /// rejoin of pieces wholly inside one card. A join can also hide an entire original. Restore every card
    /// over its backup span with its original recap. Keep AI recaps in Versions and model cuts and joins
    /// undone. Nothing is queued and no older day is marked for rewrite.
    func testCutAndJoinedCardsGoBackToTheBackupsBoundaries() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000, stamp: Int64 = 1_827_538_080_330
        try f.conversation([("One.", at(0), at(20)), ("Two.", at(30), at(50)), ("Three.", at(60), at(80)),
                            ("Four.", at(300), at(320)), ("Five.", at(330), at(350)),
                            ("Six.", at(2_000), at(2_020)), ("Seven.", at(2_300), at(2_320))])
        let cards = try f.rows("SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time").map { $0["id"] as Int64 }
        XCTAssertEqual(cards.count, 4, "four cards in the backup")
        var runs: [Int64] = []
        for (index, id) in cards.enumerated() {
            let run = try XCTUnwrap(f.insertRun(target: String(id)).run)
            try f.insertSummary(scope: "conversation", key: String(id), body: #"{"title":"Original \#(index)"}"#, run: run)
            runs.append(run)
        }
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        // The delete's sweep wiped the recaps. The relaunch cut the first card at "Two." and joined "Two." onward to the
        // second card, and joined the last two; the AI wrote the first two pieces, and the joined last card got the third
        // card's original back from FGT8.
        try f.write { db in
            try forget(db, "incident", at: stamp)
            for id in cards { try sweep(db, target: id, at: stamp) }
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation'")
            let operations = ConversationOperations(store: f.store, now: { stamp + 1 })
            _ = try operations.record(db, kind: "split", start: at(0), end: at(80), point: at(30), origin: .model, createdAt: stamp + 1)
            _ = try operations.record(db, kind: "combine", start: at(30), end: at(350), point: at(300), origin: .model, createdAt: stamp + 1)
            _ = try operations.record(db, kind: "combine", start: at(2_000), end: at(2_320), point: at(2_300), origin: .model, createdAt: stamp + 1)
            try operations.rebuild(db)
            let live = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time")
            XCTAssertEqual(live.map { [$0["start_time"] as Int64, $0["end_time"] as Int64] },
                           [[at(0), at(20)], [at(30), at(350)], [at(2_000), at(2_320)]], "cut, joined across, and joined")
            for (index, row) in live.enumerated() {
                let id: Int64 = row["id"]
                if index < 2 {
                    let run = try rewrite(db, target: String(id), reason: "late_audio", at: stamp + 2)
                    try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,?)",
                                   arguments: [String(id), #"{"title":"AI \#(index)"}"#, run])
                } else {
                    try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"Original 2\"}',1,?)",
                                   arguments: [String(id), runs[2]])
                }
            }
            try db.execute(sql: "UPDATE rollup_input SET dirty_recap=0")
        }
        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                let operations = ConversationOperations(store: f.store, now: { stamp + 10 })
                let outcome = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 10, first: true,
                                                        restored: &restored, regroup: { try operations.rebuild($0) })
                XCTAssertEqual(outcome.restored, 4)
            }
        }
        let live = try f.rows("SELECT id,start_time,end_time FROM conversation WHERE state!='merged' ORDER BY start_time")
        XCTAssertEqual(live.map { [$0["start_time"] as Int64, $0["end_time"] as Int64] },
                       [[at(0), at(80)], [at(300), at(350)], [at(2_000), at(2_020)], [at(2_300), at(2_320)]], "the backup's four cards")
        for (index, row) in live.enumerated() {
            XCTAssertEqual(try f.value("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(row["id"] as Int64)]) as String?,
                           #"{"title":"Original \#(index)"}"#)
        }
        let versions = try live.prefix(2).flatMap { try RecapVersionStore(database: f.database).versions(conversationID: $0["id"]).map(\.body) }.sorted()
        XCTAssertEqual(versions, [#"{"title":"AI 0"}"#, #"{"title":"AI 1"}"#], "the AI recaps stay in Versions")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_adjustment WHERE kind IN ('split','combine') AND undone_at IS NULL"), 0,
                       "the model's cuts and joins stay undone")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind='extract' AND state IN ('queued','sending','failed','held')"), 0, "nothing goes to the AI")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind IN ('day','week') AND state IN ('queued','sending','failed','held')"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM rollup_input WHERE dirty_recap=1"), 0, "no older day is marked to be bought again")
    }

    /// FGT9: a card the owner edited since the delete keeps its shape and recap, as does the backup card it shares.
    func testACardTheOwnerEditedSinceTheDeleteKeepsItsShape() throws {
        let f = try ForgetFixture()
        let ny = TimeZone(identifier: "America/New_York")!
        let backupAt: Int64 = 1_827_510_240_000, stamp: Int64 = 1_827_538_080_330
        let card = try f.conversation([("One.", at(0), at(20)), ("Two.", at(30), at(50))])
        let original = try XCTUnwrap(f.insertRun(target: String(card)).run)
        try f.insertSummary(scope: "conversation", key: String(card), body: #"{"title":"Original"}"#, run: original)
        let backup = try DatabaseQueue()
        try f.database.queue.backup(to: backup)
        try f.write { db in
            try forget(db, "incident", at: stamp)
            try sweep(db, target: card, at: stamp)
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation'")
            let operations = ConversationOperations(store: f.store, now: { stamp + 1 })
            _ = try operations.record(db, kind: "split", start: at(0), end: at(50), point: at(30), origin: .model, createdAt: stamp + 1)
            try operations.rebuild(db)
            for id in try Int64.fetchAll(db, sql: "SELECT id FROM conversation WHERE state!='merged'") {
                let run = try rewrite(db, target: String(id), reason: "late_audio", at: stamp + 2)
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id,title_owner_edited) VALUES('conversation',?,'{\"title\":\"Mine\"}',1,?,1)",
                               arguments: [String(id), run])
            }
        }
        var restored = Set<Int64>()
        try backup.read { s in
            try f.write { db in
                let operations = ConversationOperations(store: f.store, now: { stamp + 10 })
                _ = try RecapRecovery.restore(db, snapshot: s, takenAt: backupAt, timeZone: ny, now: stamp + 10, first: true,
                                              restored: &restored, regroup: { try operations.rebuild($0) })
            }
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state!='merged'"), 2)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND body='{\"title\":\"Mine\"}'"), 2)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_adjustment WHERE kind='split' AND undone_at IS NULL"), 1)
    }

    /// FGT9: while the restore pass waits to run, nothing automatic goes out for talk from before the delete.
    func testNothingOlderGoesOutWhileTheRestoreWaits() throws {
        let f = try ForgetFixture()
        let stamp: Int64 = 1_827_538_080_330
        let card = try f.conversation([("One.", at(0), at(20))])
        try f.write { db in
            try forget(db, "incident", at: stamp)
            for index in 0..<Int64(RecapRecovery.runaway) {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2027-11-11','closed',2)",
                               arguments: [at(1_000 + index * 100), at(1_000 + index * 100 + 60)])
                try sweep(db, target: db.lastInsertedRowID, at: stamp)
            }
            try RecapRecovery.freezeIncident(db)
            try RecapRecovery.openGate(db)
            XCTAssertFalse(try RecapRecovery.gates(db, kind: "extract", target: String(card), reason: "late_audio", timeZone: .current))
            try RecapRecovery.requestRematch(db)
            XCTAssertTrue(try RecapRecovery.gates(db, kind: "extract", target: String(card), reason: "late_audio", timeZone: .current))
            XCTAssertFalse(try RecapRecovery.gates(db, kind: "extract", target: String(card), reason: "improve", timeZone: .current), "owner requests pass")
        }
    }

    func testOverlapMatching() {
        XCTAssertTrue(RecapRecovery.matches(old: (0, 10), live: (0, 10), overlap: false))
        XCTAssertFalse(RecapRecovery.matches(old: (0, 10), live: (0, 12), overlap: false))
        XCTAssertTrue(RecapRecovery.matches(old: (0, 10), live: (0, 12), overlap: true))
        XCTAssertTrue(RecapRecovery.matches(old: (0, 10), live: (5, 10), overlap: true), "half of the two spans together")
        XCTAssertFalse(RecapRecovery.matches(old: (0, 10), live: (8, 20), overlap: true))
    }

    func testSnapshotTimeComesFromTheObjectKey() {
        XCTAssertEqual(RecapRecovery.snapshotTime("db/2027/11/20271129T174400Z-snapshot"), 1_827_510_240_000)
        XCTAssertNil(RecapRecovery.snapshotTime("meta/profile.rcp"))
    }
}

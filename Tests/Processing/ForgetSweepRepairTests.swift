import GRDB
import XCTest
@testable import Recap

/// FGT1: the repair holds paid rewrites that a prior forget queued for conversations containing none of the
/// forgotten words, and leaves the rest alone.
final class ForgetSweepRepairTests: XCTestCase {
    func testHoldsOnlyRewritesAForgetQueuedForConversationsItNeverTouched() throws {
        let f = try ForgetFixture()
        let stamp: Int64 = 9_000_000_000_000
        try f.write { db in
            func conversation(_ start: Int64, _ end: Int64) throws -> Int64 {
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev) VALUES(?,?,'2026-11-29','closed',2)",
                               arguments: [start, end])
                return db.lastInsertedRowID
            }
            let touched = try conversation(at(0), at(100))
            let untouched = try conversation(at(10_000), at(10_100))
            let otherwise = try conversation(at(20_000), at(20_100))
            let payload = #"{"ranges":[{"chosen_end":\#(at(60)),"chosen_start":\#(at(50)),"end_time":\#(at(60)),"segment_uid":"s1","start_time":\#(at(50))}]}"#
            try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES('f1','forget',?,NULL,?,?)",
                           arguments: [stamp, payload, stamp])
            func job(_ key: String, _ target: Int64, reason: String, state: String, error: String?, created: Int64) throws {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,
                                    prompt_version,schema_version,error,created_at,updated_at)
                    VALUES(?,?,'extract',?,1,1,2,?,'batch',?,'openai','m','low',1,1,?,?,?)
                    """, arguments: [key, key, String(target), reason, state, error, created, created])
            }
            try job("touched", touched, reason: "late_audio", state: "queued", error: nil, created: stamp)
            try job("untouched", untouched, reason: "transcript_replaced", state: "queued", error: nil, created: stamp)
            try job("untouched-held", untouched, reason: "transcript_replaced", state: "held", error: "held_spend", created: stamp)
            try job("sent", untouched, reason: "transcript_replaced", state: "batched", error: nil, created: stamp)
            try job("new-card", otherwise, reason: "new", state: "queued", error: nil, created: stamp)
            try job("later", otherwise, reason: "transcript_replaced", state: "queued", error: nil, created: stamp + 1)
            // Step 3's rewrite of a card whose span the forget shortened, or that only quoted the words: never held.
            try job("step3", otherwise, reason: "late_audio", state: "queued", error: nil, created: stamp)
            XCTAssertEqual(try ForgetSweepRepair.holdRunawayRewrites(db, now: stamp + 5), 2)
        }
        let states = Dictionary(uniqueKeysWithValues: try f.rows("SELECT job_key,state,error FROM job").map {
            ($0["job_key"] as String, "\($0["state"] as String)/\(($0["error"] as String?) ?? "-")")
        })
        XCTAssertEqual(states["touched"], "queued/-", "a conversation that held the forgotten words is still rewritten")
        XCTAssertEqual(states["untouched"], "held/held_forget_sweep")
        XCTAssertEqual(states["untouched-held"], "held/held_forget_sweep", "the spending sweep can no longer release it")
        XCTAssertEqual(states["sent"], "batched/-", "already sent: nothing to hold")
        XCTAssertEqual(states["new-card"], "queued/-", "a first recap is not a forget's rewrite")
        XCTAssertEqual(states["later"], "queued/-", "not queued by the forget")
        XCTAssertEqual(states["step3"], "queued/-", "a forget's own late_audio rewrite always goes ahead")
    }
}

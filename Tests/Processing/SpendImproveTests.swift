import Foundation
import GRDB
import XCTest
@testable import Recap

/// P9: the spend ledger, threshold and holds (flow 10), Improve (flow 9), the settings read
/// model, R53 and R60 on the batch route, and the live check against the fake.
final class SpendImproveTests: XCTestCase {
    private let hour: Int64 = 3_600_000
    private let utc = TimeZone(secondsFromGMT: 0)!

    // MARK: Month sums

    func testMonthSumsJobAndAskAttemptsInTheLocalMonthWithUnknownsCounted() throws {
        let f = try BatchFixture()
        let x = try f.batchConversation("x words", at: 1_000)
        let o = try f.batchConversation("o words", at: 4 * hour)
        let xJob = try XCTUnwrap(f.q.jobs(x).last?.id), oJob = try XCTUnwrap(f.q.jobs(o).last?.id)
        let november: Int64 = 1_793_491_200_000 // 2026-11-01T00:00:00Z
        try f.q.write { db in
            try db.execute(sql: "UPDATE job SET provider='openrouter' WHERE id=?", arguments: [oJob])
            for (job, started, outcome, cost) in [(xJob, november + 1, "ok", 1_000_000), (xJob, november + 2, "ok", 2_000_000), (oJob, november + 3, "ok", 500_000),
                                                  (xJob, november - 1_800_000, "ok", 9_000_000)] as [(Int64, Int64, String, Int64)] {
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES(?,?,?,?,?,'provider')",
                               arguments: [job, started, started + 1, outcome, cost])
            }
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome) VALUES(?,?,?,'unknown')", arguments: [xJob, november + 4, november + 5])
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome) VALUES(?,?,?,'ok')", arguments: [xJob, november + 6, november + 7])
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome) VALUES(?,?,?,'error')", arguments: [xJob, november + 8, november + 9])
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at) VALUES(?,?)", arguments: [xJob, november + 10])
            try db.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES('xai','grok-4.7',?,?,'ok',250000,'provider')",
                           arguments: [november + 11, november + 12])
            try db.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,ended_at,outcome) VALUES('xai','grok-4.7',?,?,'unknown')", arguments: [november + 13, november + 14])
        }
        let month = try f.read { try SpendLedger.month($0, now: t0, timeZone: self.utc, batchUsable: true) }
        XCTAssertEqual(month.xaiMicroUSD, 3_000_000, "October's attempt is not this month")
        XCTAssertEqual(month.openRouterMicroUSD, 500_000)
        XCTAssertEqual(month.askMicroUSD, 250_000)
        XCTAssertEqual(month.askCalls, 2)
        XCTAssertEqual(month.calls, 7)
        XCTAssertEqual(month.unknownCost, 5, "by cost, not outcome (Codex 8): the unknown, the ok with no cost, the error with no cost, the one in flight, and Ask's")
        XCTAssertEqual(month.totalMicroUSD, 3_750_000)
        XCTAssertEqual(month.queued, 2)
        XCTAssertNil(month.estimateMicroUSD, "no ok attempt with tokens: count only")
        // In UTC+2 the 31 October 23:30 UTC attempt falls on 1 November.
        let east = try f.read { try SpendLedger.month($0, now: t0, timeZone: TimeZone(secondsFromGMT: 7_200)!, batchUsable: true) }
        XCTAssertEqual(east.xaiMicroUSD, 12_000_000)
        XCTAssertEqual(try f.read { try SpendLedger.total($0, now: t0, timeZone: self.utc) }, 3_750_000)
        XCTAssertTrue(try f.read { try SpendLedger.over($0, now: t0, timeZone: self.utc, threshold: 3_749_999) })
        XCTAssertFalse(try f.read { try SpendLedger.over($0, now: t0, timeZone: self.utc, threshold: 3_750_000) })
        // The next month starts from zero.
        XCTAssertEqual(try f.read { try SpendLedger.total($0, now: t0 + 30 * 24 * hour, timeZone: self.utc) }, 0)
    }

    func testPersonalModelCostsNothingAndItsReplacementsAreNotHeldForSpend() throws {
        let fixture = try QueueFixture()
        let personal = try fixture.conversation([("Personal fixture", t0, t0 + 5_000)])
        let cloud = try fixture.conversation([("Cloud fixture", t0 + hour, t0 + hour + 5_000)])
        try fixture.write { db in
            try db.execute(sql: """
                UPDATE job SET reason='transcript_replaced',state='queued';
                UPDATE job SET provider='own_model',model='fixture-model' WHERE kind='extract' AND target=?;
                """, arguments: [String(personal)])
            XCTAssertEqual(try SpendEstimate.perJob(db, provider: "own_model", model: "fixture-model", batch: false, price: { _ in nil }), 0)
            XCTAssertNil(try SpendEstimate.perJob(db, provider: "xai", model: "fixture-model", batch: false, price: { _ in nil }))
            XCTAssertEqual(try SpendHolds.sweep(db, over: true, now: fixture.now).held, 1)
        }
        XCTAssertEqual(try fixture.jobs(personal).first?.state, "queued")
        XCTAssertEqual(try fixture.jobs(cloud).first?.state, "held")
    }

    func testTheEstimateAveragesTheLastFiftyOkAttemptsAtTheRoutesPrice() throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let job = try XCTUnwrap(f.q.jobs(id).last?.id)
        try f.q.write { db in
            for n in 0..<60 {
                let (input, output) = n < 10 ? (900_000, 900_000) : (1_000, 100)
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,cached_tokens,output_tokens) VALUES(?,?,?,'ok',?,0,?)",
                               arguments: [job, 1_000 + n, 2_000 + n, input, output])
            }
        }
        let batchPrice = (1_000 * 2 + 100 * 6) * 8 / 10
        XCTAssertEqual(try f.read { try SpendEstimate.perJob($0, provider: "xai", model: "grok-4.7", batch: true, price: { _ in nil }) }, Int64(batchPrice))
        XCTAssertEqual(try f.read { try SpendEstimate.perJob($0, provider: "xai", model: "grok-4.7", batch: false, price: { _ in nil }) }, 2_600)
        XCTAssertNil(try f.read { try SpendEstimate.perJob($0, provider: "xai", model: "unknown-model", batch: true, price: { _ in nil }) })
        let month = try f.read { try SpendLedger.month($0, now: f.q.now, timeZone: self.utc, batchUsable: true) }
        XCTAssertEqual(month.queued, 1)
        XCTAssertEqual(month.estimateMicroUSD, Int64(batchPrice), "a batch-route xAI job is estimated at the batch price")
        // Claude C5, C13: an unusable route sends the job live, so it is priced live.
        XCTAssertEqual(try f.read { try SpendLedger.month($0, now: f.q.now, timeZone: self.utc, batchUsable: false) }.estimateMicroUSD, 2_600)
        let unverified = try BatchFixture(verified: false)
        try unverified.batchConversation()
        try unverified.q.write { db in
            let job = try Int64.fetchOne(db, sql: "SELECT id FROM job")!
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,cached_tokens,output_tokens) VALUES(?,1,2,'ok',1000,0,100)", arguments: [job])
        }
        XCTAssertEqual(try unverified.read { try SpendOverview.load($0, now: unverified.q.now, timeZone: self.utc, threshold: 50_000_000,
                                                                   settings: unverified.q.settings, route: unverified.route) }.month.estimateMicroUSD, 2_600,
                       "the overview prices by the route's state")
        // OpenRouter from the stored price snapshot.
        try f.q.write { db in try db.execute(sql: "UPDATE job SET provider='openrouter', model='m/x' WHERE id=?", arguments: [job]) }
        let snapshot = ProviderPriceSnapshot(prompt: "0.000001", completion: "0.000002", cached: nil, fetchedAt: Date())
        XCTAssertEqual(try f.read { try SpendEstimate.perJob($0, provider: "openrouter", model: "m/x", batch: false, price: { _ in snapshot }) }, 1_200)
        XCTAssertNil(try f.read { try SpendEstimate.perJob($0, provider: "openrouter", model: "m/x", batch: false, price: { _ in nil }) })
    }

    // MARK: Threshold and holds

    func testTheThresholdDefaultsToNoLimitForANewInstallAndAnExistingInstallKeepsFiftyDollars() throws {
        func suite() throws -> (AccountSettings, String) {
            let name = "p9-threshold-\(UUID().uuidString)"
            return (try XCTUnwrap(AccountSettings(suiteName: name)), name)
        }
        let (fresh, a) = try suite(); defer { fresh.removePersistentDomain(forName: a) }
        let threshold = SpendThreshold(defaults: fresh)
        XCTAssertEqual(threshold.microUSD, SpendThreshold.noLimit, "SO-F: No Limit is the new default")
        SpendThreshold.settle(defaults: fresh, existingData: false)
        XCTAssertTrue(threshold.isNoLimit)
        XCTAssertEqual(fresh.object(forKey: SpendThreshold.key) as? NSNumber, -1)
        threshold.set(20_000_000)
        XCTAssertEqual(threshold.microUSD, 20_000_000)
        threshold.set(0)
        XCTAssertEqual(threshold.microUSD, 20_000_000, "zero or less is refused")
        threshold.set(SpendThreshold.noLimit)
        XCTAssertTrue(threshold.isNoLimit)
        // An install with data from before No Limit was under the implicit $50 and keeps it.
        let (existing, b) = try suite(); defer { existing.removePersistentDomain(forName: b) }
        SpendThreshold.settle(defaults: existing, existingData: true)
        XCTAssertEqual(SpendThreshold(defaults: existing).microUSD, 50_000_000)
        SpendThreshold.settle(defaults: existing, existingData: false)
        XCTAssertEqual(SpendThreshold(defaults: existing).microUSD, 50_000_000, "settled once; a stored choice is never changed")
        // A limit someone saved is kept as it is.
        let (saved, c) = try suite(); defer { saved.removePersistentDomain(forName: c) }
        SpendThreshold(defaults: saved).set(100_000_000)
        SpendThreshold.settle(defaults: saved, existingData: true)
        XCTAssertEqual(SpendThreshold(defaults: saved).microUSD, 100_000_000)
        XCTAssertFalse(try RecapDatabase(path: ":memory:").queue.read { try SpendLedger.over($0, now: 0, timeZone: .current, threshold: SpendThreshold.noLimit, reserved: nil) })
    }

    private func replaced(_ f: BatchFixture, _ text: String, at start: Int64) throws -> Int64 {
        try f.batchConversation(text, at: start, reason: "transcript_replaced")
    }

    func testHoldsTakeOnlyUntouchedReplacementsWholeAndReleaseWhenUnder() async throws {
        let f = try BatchFixture()
        let held = try replaced(f, "replace me", at: 1_000)
        let fresh = try f.batchConversation("brand new", at: 4 * hour)
        let tried = try replaced(f, "tried once", at: 8 * hour)
        let improve = try f.batchConversation("improve me", at: 12 * hour, reason: "improve")
        let released = try replaced(f, "released one", at: 16 * hour)
        try f.q.write { db in
            try db.execute(sql: "UPDATE job SET attempts=1 WHERE target=?", arguments: [String(tried)])
            try db.execute(sql: "UPDATE job SET error='released' WHERE target=?", arguments: [String(released)])
        }
        let first = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        XCTAssertEqual(first.held, 1)
        XCTAssertEqual(try [held, fresh, tried, improve, released].map(f.jobState), ["held", "queued", "queued", "queued", "queued"])
        XCTAssertEqual(try f.q.jobs(held).last?.error, "held_spend")
        XCTAssertEqual(try f.read { try SpendHolds.heldConversations($0) }, 1)
        // The owner's release: back to queued, never held again.
        XCTAssertEqual(try f.write { db in try SpendHolds.release(db, target: String(held), now: f.q.now) }, 1)
        _ = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        XCTAssertEqual(try f.jobState(held), "queued")
        XCTAssertEqual(try f.q.jobs(held).last?.error, "released")
        // A new replacement is held; under the threshold every hold is lifted.
        let other = try replaced(f, "other one", at: 20 * hour)
        _ = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        XCTAssertEqual(try f.jobState(other), "held")
        let lifted = try f.write { db in try SpendHolds.sweep(db, over: false, now: f.q.now) }
        XCTAssertEqual(lifted.released, 1)
        XCTAssertEqual(try f.jobState(other), "queued")
        XCTAssertNil(try f.q.jobs(other).last?.error)
    }

    func testThePrepareGateAndTheWorkerHoldAReplacementWhileOver() async throws {
        let f = try BatchFixture()
        let live = try f.q.conversation([("live replacement", 1_000, 3_000)])
        try f.q.write { db in try db.execute(sql: "UPDATE job SET reason='transcript_replaced' WHERE target=?", arguments: [String(live)]) }
        let over = Flag()
        over.value = true
        f.q.queue.holdReplacements = { _, _ in over.value }
        let job = try XCTUnwrap(f.q.jobs(live).last)
        XCTAssertNil(try f.q.queue.prepare(jobID: job.id, gate: { true }), "held inside prepare's transaction")
        XCTAssertEqual(try f.jobState(live), "held")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt"), 0, "no attempt, no byte")
        let batch = try replaced(f, "batch replacement", at: 4 * hour)
        let w = await f.worker()
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(batch), "held")
        XCTAssertEqual(f.fake.log.count, 0, "nothing sent while held")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_submission"), 0)
        over.value = false
        let changed = try await w.pass()
        XCTAssertTrue(changed, "released holds make the transport go round again")
        XCTAssertEqual(try f.jobState(live), "queued")
        XCTAssertEqual(try f.jobState(batch), "batched")
    }

    // MARK: Improve

    private func context(_ f: BatchFixture, threshold: Int64 = 50_000_000, batchUsable: Bool = true) -> ImproveContext {
        ImproveContext(settings: f.q.settings, threshold: threshold, timeZone: utc, batchUsable: batchUsable)
    }

    /// Codex 6, Claude C12, C19: the scope, every closed conversation not yet produced under the
    /// settings whatever its run's origin (or none), the release of held replacements, rollups
    /// only where no extraction was queued, dedup on repeat, and never held.
    func testImproveScopesEveryClosedConversationAndReleasesHeldReplacements() throws {
        let f = try BatchFixture()
        f.q.settings.model = "grok-old"
        let a = try f.q.conversation([("alpha words", 1_000, 3_000)])
        try f.q.extract(a, FakeXAIBatch.validText)                                 // a cloud run on another model
        let b = try f.q.conversation([("beta words", 4 * hour, 4 * hour + 2_000)])   // never extracted
        f.q.settings.model = "grok-4.7"
        let c = try f.q.conversation([("gamma words", 8 * hour, 8 * hour + 2_000)])
        try f.q.extract(c, FakeXAIBatch.validText)                                 // done on the current model: a no-op
        let d = try f.q.conversation([("delta words", 12 * hour, 12 * hour + 2_000)])
        let e = try replaced(f, "replace me", at: 16 * hour)
        try f.q.write { db in
            // d: a device run whose cloud redo failed on a code P7's sweep never revives (R134).
            try db.execute(sql: """
                INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,applied,finished_at)
                VALUES('extract',?,1,'apple_fm','fm',1,1,'low','device',1,1)
                """, arguments: [String(d)])
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [db.lastInsertedRowID, d])
            try db.execute(sql: "UPDATE job SET state='failed', error='malformed', attempts=5 WHERE target=?", arguments: [String(d)])
            try db.execute(sql: "INSERT OR IGNORE INTO rollup_input(scope_key,rev) VALUES('1970-01-09',3)")
        }
        _ = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        XCTAssertEqual(try f.jobState(e), "held")
        let one = try f.read { try Improve.plan($0, scope: .conversation(a), context: self.context(f), now: f.q.now) }
        XCTAssertEqual(one.conversations, [a]); XCTAssertEqual(one.rollups, []); XCTAssertEqual(one.route, "live")
        XCTAssertFalse(one.needsConfirmation); XCTAssertFalse(one.needsExtraConfirmation)
        let everything = try f.read { try Improve.plan($0, scope: .everything, context: self.context(f), now: f.q.now) }
        XCTAssertEqual(everything.conversations, [a, b, d], "any origin or none; done and held keys left out")
        XCTAssertEqual(everything.held, 1)
        XCTAssertFalse(everything.rollups.contains("1970-01-09"),
                       "SO-F: an empty scope is never offered (its build retires it unsent, so it would be offered forever)")
        XCTAssertFalse(everything.rollups.contains("1970-01-01"), "a day with extractions queued is left to P8's stale rule")
        XCTAssertEqual(try f.read { try SpendHolds.notOnCurrentModel($0, settings: f.q.settings) }, 2, "a and the device-run d")
        XCTAssertTrue(everything.needsConfirmation, "library-wide Improve always shows its exact count and estimate")
        XCTAssertThrowsError(try f.write { db in try Improve.queue(db, plan: everything, confirmations: [], context: self.context(f), now: f.q.now) })
        let queued = try f.write { db in try Improve.queue(db, plan: everything, confirmations: [.count], context: self.context(f), now: f.q.now) }
        XCTAssertEqual(queued.conversations, [a, b, d])
        for id in [a, b, d] {
            let job = try XCTUnwrap(f.q.jobs(id).last { $0.model == "grok-4.7" })
            XCTAssertEqual(job.state, "queued"); XCTAssertTrue(job.desired)
        }
        XCTAssertEqual(try f.q.jobs(a).last?.route, "live", "under 25: live")
        XCTAssertEqual(try f.q.jobs(d).last?.state, "queued", "the failed redo key is revived")
        XCTAssertEqual(try f.jobState(e), "queued"); XCTAssertEqual(try f.q.jobs(e).last?.error, "released")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE kind='day' AND target='1970-01-09'"), 0)
        // Repeating queues nothing; never held; a release is not held again.
        XCTAssertEqual(try f.read { try Improve.plan($0, scope: .everything, context: self.context(f), now: f.q.now) }.extractCount, 0)
        _ = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        XCTAssertEqual(try [a, b, e].map(f.jobState), ["queued", "queued", "queued"])
    }

    /// Flow 9 and 10: 25 or more jobs need the count confirmation and take the batch route;
    /// Improve-everything over the threshold needs the extra one; a plan that grew is refused.
    func testImproveConfirmationsAndTheBatchRouteAtTwentyFive() throws {
        let f = try BatchFixture()
        f.q.settings.model = "grok-old"
        var ids: [Int64] = []
        for n in 0..<25 { ids.append(try f.q.conversation([("words \(n)", Int64(n) * 4 * hour + 1_000, Int64(n) * 4 * hour + 3_000)])) }
        f.q.settings.model = "grok-4.7"
        try f.q.write { db in
            let job = try Int64.fetchOne(db, sql: "SELECT id FROM job LIMIT 1")!
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,input_tokens,cached_tokens,output_tokens,cost_microusd,cost_source) VALUES(?,?,?,'ok',1000,0,100,60000000,'provider')",
                           arguments: [job, t0, t0 + 1])
            try db.execute(sql: "UPDATE job SET model='grok-4.7' WHERE id=?", arguments: [job])
        }
        let plan = try f.read { try Improve.plan($0, scope: .everything, context: self.context(f), now: f.q.now) }
        XCTAssertEqual(plan.extractCount, 25); XCTAssertEqual(plan.route, "batch")
        XCTAssertTrue(plan.needsConfirmation); XCTAssertTrue(plan.needsExtraConfirmation, "$60 is over $50")
        XCTAssertEqual(plan.estimateMicroUSD, Int64((1_000 * 2 + 100 * 6) * 8 / 10) * 25, "the batch price on a usable route")
        XCTAssertEqual(try f.read { try Improve.plan($0, scope: .everything, context: self.context(f, batchUsable: false), now: f.q.now) }.estimateMicroUSD,
                       2_600 * 25, "an unusable route goes live, at the live price")
        XCTAssertThrowsError(try f.write { db in try Improve.queue(db, plan: plan, confirmations: [.overThreshold], context: self.context(f), now: f.q.now) }) {
            XCTAssertEqual($0 as? Improve.Refusal, .needsConfirmation)
        }
        XCTAssertThrowsError(try f.write { db in try Improve.queue(db, plan: plan, confirmations: [.count], context: self.context(f), now: f.q.now) }) {
            XCTAssertEqual($0 as? Improve.Refusal, .needsExtraConfirmation)
        }
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE reason='improve'"), 0, "a refusal queues nothing")
        // A conversation added after the plan was shown: refused with the new plan.
        f.q.settings.model = "grok-old" // made under the old model, so it needs Improve
        let late = try f.q.conversation([("late words", 200 * hour, 200 * hour + 2_000)])
        f.q.settings.model = "grok-4.7"
        XCTAssertThrowsError(try f.write { db in try Improve.queue(db, plan: plan, confirmations: [.count, .overThreshold], context: self.context(f), now: f.q.now) }) {
            guard case .changed(let fresh)? = $0 as? Improve.Refusal else { return XCTFail("\($0)") }
            XCTAssertTrue(fresh.conversations.contains(late))
        }
        let again = try f.read { try Improve.plan($0, scope: .everything, context: self.context(f), now: f.q.now) }
        try f.write { db in _ = try Improve.queue(db, plan: again, confirmations: [.count, .overThreshold], context: self.context(f), now: f.q.now) }
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE reason='improve' AND route='batch' AND state='queued'"), 26,
                       "batched though the month is over the threshold")
        // A day scope under 25 needs no confirmation.
        XCTAssertFalse(try f.read { try Improve.plan($0, scope: .day("1970-01-01"), context: self.context(f), now: f.q.now) }.needsConfirmation)
    }

    /// Select's Redo writes only the checked conversations across days, each once, with no rollup of its own.
    func testAChosenSetRedoesOnlyThoseConversations() throws {
        let f = try BatchFixture()
        let first = try f.q.conversation([("first words", 1 * hour, 1 * hour + 2_000)])
        _ = try f.q.conversation([("second words", 30 * hour, 30 * hour + 2_000)])
        let third = try f.q.conversation([("third words", 60 * hour, 60 * hour + 2_000)])
        let plan = try f.read { try Improve.plan($0, scope: .conversations([third, first]), context: self.context(f), now: f.q.now, force: true) }
        XCTAssertEqual(plan.conversations, [first, third])
        XCTAssertEqual(plan.rollups, [])
        XCTAssertFalse(plan.needsConfirmation)
        try f.write { db in _ = try Improve.queue(db, plan: plan, confirmations: [], context: self.context(f), now: f.q.now, force: true) }
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job WHERE reason='improve' AND kind='extract'"), 2)
        XCTAssertEqual(try f.read { try Improve.plan($0, scope: .conversations([]), context: self.context(f), now: f.q.now, force: true) }.extractCount, 0)
    }

    // MARK: The settings read model (R136: API only)

    func testTheOverviewReadModelAndTheRouteSettings() throws {
        let f = try BatchFixture(verified: false)
        XCTAssertEqual(f.route.state, .unverified)
        XCTAssertFalse(f.route.usable)
        f.route.set(.verified)
        XCTAssertTrue(f.route.usable)
        f.route.pause()
        XCTAssertFalse(f.route.usable)
        f.route.clearPause()
        XCTAssertTrue(f.route.usable)
        try replaced(f, "held one", at: 1_000)
        _ = try f.write { db in try SpendHolds.sweep(db, over: true, now: f.q.now) }
        let overview = try f.read { try SpendOverview.load($0, now: f.q.now, timeZone: self.utc, threshold: 50_000_000, settings: f.q.settings, route: f.route) }
        XCTAssertFalse(overview.over)
        XCTAssertEqual(overview.heldConversations, 1)
        XCTAssertEqual(overview.rows.map(\.title), ["This month", "xAI", "OpenRouter", "Ask", "Calls", "Cost unknown", "Queued", "Monthly limit",
                                                    "Held transcript updates", "Not on the current model", "Batch"])
        XCTAssertEqual(overview.rows.first { $0.title == "Monthly limit" }?.value, "$50.00")
        XCTAssertEqual(overview.rows.first { $0.title == "Queued" }?.value, "1 job")
        XCTAssertEqual(overview.rows.first { $0.title == "Batch" }?.value, "On")
        XCTAssertEqual(SpendOverview.dollars(1_234_567), "$1.23")
        XCTAssertEqual(SpendOverview.dollars(5_000), "$0.01")
        XCTAssertEqual(SpendOverview.dollars(0), "$0.00")
    }

    // MARK: R53 and R60 on the batch route

    func testASettingsChangeBeforeTheSubmissionKeepsTheJobOutAndOneAfterDrainsItsResult() async throws {
        let f = try BatchFixture()
        let id = try f.batchConversation()
        let other = ConversationBuilder.JobSettings(provider: "xai", model: "grok-other", effort: "low")
        _ = try await f.worker(settings: { other }).pass()
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM batch_submission"), 0, "R53: a job made under other settings is not batched")
        XCTAssertEqual(try f.jobState(id), "queued")
        let w = await f.worker(settings: { [f] in f.q.settings })
        _ = try await w.pass()
        XCTAssertEqual(try f.jobState(id), "batched")
        let batchedJob = try XCTUnwrap(f.q.jobs(id).last)
        try f.q.changeSettings(model: "grok-newer")
        f.fake.complete()
        f.q.now += BatchWorker.pollInterval
        _ = try await w.pass()
        let old = try XCTUnwrap(f.q.jobs(id).first { $0.id == batchedJob.id })
        XCTAssertEqual(old.state, "superseded")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM run WHERE job_id=? AND applied=0 AND via_batch=1", [batchedJob.id]), 1, "R60: recorded, not applied")
        XCTAssertEqual(try f.q.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND cost_microusd=100000", [batchedJob.id]), 1, "its cost is counted")
        XCTAssertEqual(try f.q.jobs(id).last?.model, "grok-newer")
    }

    // MARK: The live check (against the fake only)

    func testTheLiveCheckVerifiesTheRouteAgainstTheFakeAndTurnsItOffOnAnyMiss() async throws {
        let f = try BatchFixture(verified: false)
        let fake = f.fake
        fake.result = { id, _ in
            id == "check-3" ? FakeXAIBatch.completedLine(id, body: FakeXAIBatch.responsesBody("{\"o", status: "incomplete"))
                : FakeXAIBatch.completedLine(id, body: FakeXAIBatch.responsesBody("{\"ok\":true}"))
        }
        var check = BatchLiveCheck(http: fake, keys: FakeKeys(), route: f.route, model: "grok-4.7", tmp: f.tmp)
        check.wait = { _ in fake.complete() }
        let result = await check.run()
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(f.route.state, .verified)
        XCTAssertEqual(fake.log.map(\.method), ["POST", "POST", "GET", "GET", "GET", "DELETE"], "upload, create, one poll, two results pages, delete")
        XCTAssertEqual(fake.liveFiles.count, 0)
        XCTAssertEqual(fake.batches.first?.lines.count, 3)
        let third = try XCTUnwrap(fake.batches.first?.lines.last?.body)
        XCTAssertEqual(third["max_output_tokens"]?.integer, 1)
        for entry in fake.log { XCTAssertFalse(entry.url.contains(TestProviderSecrets.value)); XCTAssertNil(entry.body.range(of: Data(TestProviderSecrets.value.utf8))) }
        XCTAssertEqual(f.batchFiles(), [])
        // Line 3 completes instead of stopping at its cap: off.
        let g = try BatchFixture(verified: true)
        let other = g.fake
        other.result = { id, _ in FakeXAIBatch.completedLine(id, body: FakeXAIBatch.responsesBody("{\"ok\":true}")) }
        var failing = BatchLiveCheck(http: other, keys: FakeKeys(), route: g.route, model: "grok-4.7", tmp: g.tmp)
        failing.wait = { _ in other.complete() }
        let off = await failing.run()
        XCTAssertEqual(off, .off("check_line_3"))
        XCTAssertEqual(g.route.state, .off)
        XCTAssertEqual(other.liveFiles.count, 0, "the file is deleted on a miss too")
        // A refused create, and no key.
        let h = try BatchFixture(verified: false)
        h.fake.fail("POST", "/v1/batches", status: 400)
        let refused = await BatchLiveCheck(http: h.fake, keys: FakeKeys(), route: h.route, model: "grok-4.7", tmp: h.tmp, wait: { _ in }).run()
        XCTAssertEqual(refused, .off("check_status_400"))
        XCTAssertEqual(h.fake.liveFiles.count, 0)
        let none = await BatchLiveCheck(http: h.fake, keys: NoKeys(), route: h.route, model: "grok-4.7", tmp: h.tmp, wait: { _ in }).run()
        XCTAssertEqual(none, .off("check_no_key"))
    }
}

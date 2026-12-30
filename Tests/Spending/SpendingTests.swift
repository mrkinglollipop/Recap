import XCTest
import GRDB
@testable import Recap

final class SpendingTests: XCTestCase {
    func testBalanceParsingUsesOnlyRemainingAndHandlesNullZeroNegativeAndMalformed() throws {
        func parse(_ json: String) throws -> Int64? { try OpenRouterBalanceParser.remaining(Data(json.utf8)) }
        XCTAssertEqual(try parse(#"{"data":{"limit_remaining":74.512345,"usage":25.5}}"#), 74_512_345)
        XCTAssertEqual(try parse(#"{"data":{"limit_remaining":0}}"#), 0)
        XCTAssertEqual(try parse(#"{"data":{"limit_remaining":-0.25}}"#), 0)
        XCTAssertNil(try parse(#"{"data":{"limit_remaining":null}}"#))
        XCTAssertThrowsError(try parse(#"{"data":{"limit_remaining":"5"}}"#))
        XCTAssertThrowsError(try parse(#"{"data":{"limit_remaining":true}}"#))
        XCTAssertThrowsError(try parse(#"{"data":{"total_credits":100,"total_usage":25}}"#))
    }
    func testMonthUsageIsOpenRoutersOwnMonthlyMeter() {
        func month(_ json: String) -> Int64? { OpenRouterBalanceParser.monthUsage(Data(json.utf8)) }
        XCTAssertEqual(month(#"{"data":{"usage":94.79,"usage_monthly":4.738680345,"limit_remaining":null}}"#), 4_738_680)
        XCTAssertEqual(month(#"{"data":{"usage_monthly":0}}"#), 0)
        XCTAssertNil(month(#"{"data":{"usage":94.79}}"#))
        XCTAssertNil(month(#"{"data":{"usage_monthly":"4"}}"#))
    }
    func testCrossingFiresOnceAndRearmsOnlyAbove() {
        var rule = BalanceCrossing()
        XCTAssertFalse(rule.observe(6, threshold: 5))
        XCTAssertFalse(rule.observe(5, threshold: 5))
        XCTAssertTrue(rule.observe(4, threshold: 5))
        XCTAssertFalse(rule.observe(3, threshold: 5))
        XCTAssertFalse(rule.observe(5, threshold: 5))
        XCTAssertFalse(rule.observe(4, threshold: 5))
        XCTAssertFalse(rule.observe(6, threshold: 5))
        XCTAssertTrue(rule.observe(4, threshold: 5))
    }
    @MainActor func testNoKeyHidesBalanceAndNeverFetches() async throws {
        let suite = "sp1-none-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var requests = 0
        let balance = OpenRouterBalance(defaults: defaults, keys: FakeProviderKeys(), fetch: { _ in requests += 1; return Data() }, notify: { _ in XCTFail("No notification") })
        await balance.refresh(screenOpen: true)
        XCTAssertFalse(balance.hasKey); XCTAssertNil(balance.remaining); XCTAssertEqual(requests, 0)
    }
    @MainActor func testBalanceCacheHourlyRefreshScreenOpenAndDurableCrossing() async throws {
        let suite = "sp1-balance-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(); try keys.save("fake", for: .openrouter)
        var amount = 6, calls = 0, notifications = 0, stamp = Date(timeIntervalSince1970: 1000)
        let fetch: (String) async throws -> Data = { _ in calls += 1; return Data("{\"data\":{\"limit_remaining\":\(amount)}}".utf8) }
        let balance = OpenRouterBalance(defaults: defaults, keys: keys, now: { stamp }, fetch: fetch, notify: { _ in notifications += 1 })
        XCTAssertEqual(balance.warningMicroUSD, 5_000_000)
        await balance.refresh(); XCTAssertEqual(calls, 1)
        amount = 4; await balance.refresh(); XCTAssertEqual(calls, 1)
        await balance.refresh(screenOpen: true); XCTAssertEqual(notifications, 1)
        await balance.refresh(screenOpen: true); XCTAssertEqual(notifications, 1)
        let restored = OpenRouterBalance(defaults: defaults, keys: keys, now: { stamp }, fetch: fetch, notify: { _ in notifications += 1 })
        XCTAssertEqual(restored.remaining, 4_000_000)
        await restored.refresh(screenOpen: true); XCTAssertEqual(notifications, 1)
        amount = 6; await restored.refresh(screenOpen: true)
        amount = 4; stamp = stamp.addingTimeInterval(3601); await restored.refresh()
        XCTAssertEqual(notifications, 2)
        try keys.delete(for: .openrouter); restored.synchronizeKey()
        XCTAssertFalse(restored.hasKey); XCTAssertNil(restored.remaining)
    }
    @MainActor func testBalanceWakeUsesTheAttemptSavedOnThisPhone() async throws {
        let suite = "sp1-wake-\(UUID())"
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        let keys = FakeProviderKeys()
        try keys.save("fixture", for: .anthropic)
        var now = Date(timeIntervalSince1970: 10_000)
        func nextWake() -> Date? { OpenRouterBalance.nextBackgroundRefresh(now: now, defaults: local, keys: keys) }
        XCTAssertNil(nextWake(), "A different provider's key adds no OpenRouter balance wake")

        try keys.save("fixture", for: .openrouter)
        XCTAssertEqual(nextWake(), now, "A saved key with no attempt can check immediately")
        var requests = 0
        let balance = OpenRouterBalance(defaults: local, settings: settings, keys: keys, now: { now }, fetch: { _ in
            requests += 1
            return Data(#"{"data":{"limit_remaining":6}}"#.utf8)
        }, notify: { _ in XCTFail("The balance is above the warning threshold") })
        await balance.refresh()
        XCTAssertEqual(requests, 1)
        XCTAssertNil(settings.object(forKey: "spending.balance.attempt"))
        let due = now.addingTimeInterval(3_600)
        now = now.addingTimeInterval(900)
        XCTAssertEqual(nextWake(), due, "A check 15 minutes ago leaves 45 minutes before it is due")
        await balance.refresh()
        XCTAssertEqual(requests, 1)

        now = due
        XCTAssertEqual(nextWake(), now)
        await balance.refresh()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(nextWake(), now.addingTimeInterval(3_600))
        try keys.delete(for: .openrouter)
        XCTAssertNil(nextWake())
    }

    @MainActor func testOnDeviceOnlyBlocksBalanceRequestsAndBackgroundWakes() async throws {
        let suite = "balance-privacy-\(UUID())"
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        settings.set(true, forKey: "processing.onDeviceOnly")
        let keys = FakeProviderKeys()
        try keys.save("fixture", for: .openrouter)
        let now = Date(timeIntervalSince1970: 10_000)
        var requests = 0
        let balance = OpenRouterBalance(defaults: local, settings: settings, keys: keys, now: { now }, fetch: { _ in
            requests += 1
            return Data(#"{"data":{"limit_remaining":6}}"#.utf8)
        }, notify: { _ in XCTFail("The balance is above the warning threshold") })
        func nextWake() -> Date? { OpenRouterBalance.nextBackgroundRefresh(now: now, defaults: local, settings: settings, keys: keys) }

        XCTAssertNil(nextWake())
        await balance.refresh()
        await balance.refresh(screenOpen: true)
        XCTAssertEqual(requests, 0)
        settings.set(false, forKey: "processing.onDeviceOnly")
        XCTAssertEqual(nextWake(), now, "The blocked attempts did not consume a refresh")
        await balance.refresh()
        XCTAssertEqual(requests, 1)
    }

    func testHeldListUsesTitlesAndReleaseOnlyTheSelectedConversation() throws {
        let f = try BatchFixture()
        let first = try f.batchConversation("First", at: 1000), second = try f.batchConversation("Second", at: 14_400_000)
        try f.write { db in try db.execute(sql: "UPDATE job SET state='held',error='held_spend'") }
        let list = try f.read { try SpendHolds.heldList($0) }
        XCTAssertEqual(Set(list.map(\.id)), Set([String(first), String(second)]))
        XCTAssertTrue(list.allSatisfy { !$0.title.isEmpty && !$0.day.isEmpty })
        try f.write { try SpendHolds.release($0, target: String(first), now: f.q.now) }
        XCTAssertEqual(try f.read { try SpendHolds.heldList($0).map(\.id) }, [String(second)])
    }
    func testImproveOneCountProgressCancelKeepsDoneAndRunSurvivesReopen() throws {
        let f = try BatchFixture()
        for n in 0..<3 { try f.batchConversation(at: Int64(n) * 14_400_000 + 1000) }
        try f.write { db in try db.execute(sql: "UPDATE job SET state='superseded',desired=0") }
        let context = ImproveContext(settings: f.q.settings, threshold: 50_000_000, timeZone: .current, batchUsable: true)
        let plan = try f.read { try Improve.plan($0, scope: .everything, context: context, now: f.q.now) }
        XCTAssertEqual(plan.extractCount, 3)
        XCTAssertEqual(try f.read { try Improve.reasons($0, plan: plan) }.missing, 3)
        try f.write { try Improve.queue($0, plan: plan, confirmations: [.count], context: context, now: f.q.now) }
        let started = try XCTUnwrap(f.read { try Improve.progress($0) })
        XCTAssertEqual(started.total, 3); XCTAssertEqual(started.done, 0)
        XCTAssertEqual(started.conversations, 3); XCTAssertTrue(started.blocksOtherWrites)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='done' WHERE id=(SELECT MIN(id) FROM job)")
            _ = try Improve.cancel(db, run: started.id, now: f.q.now)
        }
        let stopped = try XCTUnwrap(f.read { try Improve.progress($0) })
        XCTAssertEqual(stopped.done, 1); XCTAssertFalse(stopped.running); XCTAssertTrue(stopped.cancelled)
        XCTAssertEqual(try f.read { try Improve.plan($0, scope: .everything, context: context, now: f.q.now) }.extractCount, 2)
        try f.reopen()
        XCTAssertEqual(try f.read { try Improve.progress($0) }, stopped)
    }
    func testMultipartImproveFailureIsNoLongerRunning() throws {
        let f = try BatchFixture()
        try f.batchConversation(at: 1_000)
        try f.write { db in try db.execute(sql: "UPDATE job SET state='superseded',desired=0") }
        let context = ImproveContext(settings: f.q.settings, threshold: 50_000_000, timeZone: .current, batchUsable: true)
        let plan = try f.read { try Improve.plan($0, scope: .everything, context: context, now: f.q.now) }
        try f.write { try Improve.queue($0, plan: plan, confirmations: [.count], context: context, now: f.q.now) }
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='received',parts=2 WHERE generation IN (SELECT generation FROM improve_member)")
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,desired,kind,target,part,parts,input_rev,reason,route,state,
                  provider,model,effort,prompt_version,schema_version,attempts,next_attempt_at,created_at,updated_at)
                SELECT job_key || '-failed-part',generation,desired,kind,target,2,2,input_rev,reason,route,'failed',
                  provider,model,effort,prompt_version,schema_version,5,next_attempt_at,created_at,updated_at
                FROM job WHERE part=1 AND generation IN (SELECT generation FROM improve_member)
                """)
        }
        let progress = try XCTUnwrap(f.read { try Improve.progress($0) })
        XCTAssertEqual(progress.pending, 0)
        XCTAssertFalse(progress.running, "a received sibling does not keep a terminally failed generation running")
        XCTAssertNil(progress.currentTitle)
    }
    func testOwnerSwitchKeepsVerificationAndProviderRowsHideUnused() throws {
        let f = try BatchFixture()
        XCTAssertTrue(f.route.usable)
        f.route.setOwnerEnabled(false); XCTAssertFalse(f.route.usable); XCTAssertEqual(f.route.state, .verified)
        f.route.setOwnerEnabled(true); XCTAssertTrue(f.route.usable)
        XCTAssertEqual(try f.read { try SpendOverview.usedProviders($0, now: f.q.now, timeZone: .current) }, [])
        let id = try f.batchConversation()
        let job = try XCTUnwrap(f.q.jobs(id).last?.id)
        try f.write { try $0.execute(sql: "INSERT INTO job_attempt(job_id,started_at,cost_microusd,cost_source) VALUES(?,?,0,'provider')", arguments: [job, f.q.now]) }
        XCTAssertEqual(try f.read { try SpendOverview.usedProviders($0, now: f.q.now, timeZone: .current) }, ["xai"])
    }
    func testCancelledBatchCollectsFinishedRecapsAndNeverResendsTheRestAfterRelaunch() async throws {
        let f = try BatchFixture()
        for n in 0..<25 { try f.batchConversation(at: Int64(n) * 14_400_000 + 1000) }
        try f.write { try $0.execute(sql: "UPDATE job SET state='superseded',desired=0") }
        let context = ImproveContext(settings: f.q.settings, threshold: 50_000_000, timeZone: .current, batchUsable: true)
        let plan = try f.read { try Improve.plan($0, scope: .everything, context: context, now: f.q.now) }
        try f.write { try Improve.queue($0, plan: plan, confirmations: [.count], context: context, now: f.q.now) }
        let worker = await f.worker()
        _ = try await worker.pass()
        let batch = try XCTUnwrap(f.fake.batches.first)
        let first = try XCTUnwrap(batch.lines.first?.customID)
        f.fake.complete(only: [first], in: batch.id)
        let progress = try XCTUnwrap(f.read { try Improve.progress($0) })
        _ = try f.write { try Improve.cancel($0, run: progress.id, now: f.q.now) }
        // A new actor has no in-memory cancel request: the persisted run must cancel it.
        let relaunched = await f.worker()
        _ = try await relaunched.pass()
        _ = try f.q.queue.applyReady()
        let stopped = try XCTUnwrap(f.read { try Improve.progress($0) })
        XCTAssertEqual(stopped.total, 25)
        XCTAssertEqual(stopped.done, 1)
        XCTAssertFalse(stopped.running)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM job WHERE kind='extract' AND state='superseded'") }, 24)
        XCTAssertGreaterThan(f.fake.calls("POST", "/v1/batches/"), 0)
        let attempts = try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM job_attempt") }
        _ = try await relaunched.pass()
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM job_attempt") }, attempts)
    }

    func testCustomLimitRejectsZeroMalformedAndOverflowAndKeepsCents() {
        for text in ["", "0", "0.00", "-5", "5oops", "5.00.1", "999999999999999999999999999"] { XCTAssertNil(SpendUI.amount(text), text) }
        XCTAssertEqual(SpendUI.amount("75"), 75_000_000)
        XCTAssertEqual(SpendUI.amount("75.25"), 75_250_000)
        XCTAssertEqual(SpendUI.amount("75,25"), 75_250_000)
    }

    func testBatchTestCancelLeavesNotTestedAndCleansUp() async throws {
        let f = try BatchFixture(verified: false)
        var check = BatchLiveCheck(http: f.fake, keys: FakeKeys(), route: f.route, model: "grok-4.7", tmp: f.tmp)
        check.wait = { _ in withUnsafeCurrentTask { $0?.cancel() }; throw CancellationError() }
        let task = Task { await check.run() }
        _ = await task.value
        XCTAssertEqual(f.route.state, .unverified)
        XCTAssertEqual(f.fake.batches.first?.cancelled, true)
        XCTAssertEqual(f.fake.liveFiles.count, 0)
    }

    @MainActor func testRepeatedConfirmationKeepsTheActiveRunAndItsCancel() async throws {
        let f = try BatchFixture()
        for n in 0..<25 { try f.batchConversation(at: Int64(n) * 14_400_000 + 1000) }
        let keys = FakeProviderKeys(); try keys.save("fake", for: .openrouter)
        let settings = ProviderSettings(defaults: f.defaults, keys: keys)
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in XCTFail("Nothing submitted") })
        model.beginImprove()
        XCTAssertTrue(model.confirming)
        model.queueImprove(confirmed: true)
        let started = try XCTUnwrap(model.progress)
        XCTAssertTrue(started.running)
        model.queueImprove(confirmed: true)
        XCTAssertEqual(model.progress?.id, started.id)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM improve_run") }, 1)
        await model.cancelImprove()
        XCTAssertEqual(model.progress?.id, started.id)
        XCTAssertEqual(model.progress?.cancelled, true)
        XCTAssertEqual(model.progress?.pending, 0)
    }

    @MainActor func testGoingOverWhileTheSheetIsOpenRequiresTheNewWarning() throws {
        let f = try BatchFixture()
        SpendThreshold(defaults: f.defaults).set(50_000_000)  // an install that kept its $50 limit
        for n in 0..<25 { try f.batchConversation(at: Int64(n) * 14_400_000 + 1000) }
        let keys = FakeProviderKeys(); try keys.save("fake", for: .openrouter)
        let settings = ProviderSettings(defaults: f.defaults, keys: keys)
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        model.beginImprove()
        XCTAssertTrue(model.confirming)
        XCTAssertEqual(model.plan?.needsExtraConfirmation, false)
        let stamp = SpendingModel.now
        try f.write { try $0.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES('openrouter','fake',?,?,'ok',51000000,'provider')", arguments: [stamp, stamp + 1]) }
        model.queueImprove(confirmed: true)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM improve_run") }, 0, "The old count confirmation does not approve going over")
        XCTAssertTrue(model.confirming)
        XCTAssertEqual(model.plan?.needsExtraConfirmation, true)
        model.queueImprove(confirmed: true)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM improve_run") }, 1)
        XCTAssertEqual(model.progress?.running, true)
    }

    /// SO-F: with No Limit (the new default) the same spend never asks for an over-limit
    /// confirmation, holds nothing and shows no limit.
    @MainActor func testNoLimitNeverAsksForTheOverLimitWarningAndHoldsNothing() throws {
        let f = try BatchFixture()
        XCTAssertTrue(SpendThreshold(defaults: f.defaults).isNoLimit, "no limit stored reads as No Limit")
        for n in 0..<25 { try f.batchConversation(at: Int64(n) * 14_400_000 + 1000) }
        let keys = FakeProviderKeys(); try keys.save("fake", for: .openrouter)
        let settings = ProviderSettings(defaults: f.defaults, keys: keys)
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        let stamp = SpendingModel.now
        try f.write { try $0.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,ended_at,outcome,cost_microusd,cost_source) VALUES('openrouter','fake',?,?,'ok',900000000,'provider')", arguments: [stamp, stamp + 1]) }
        model.beginImprove()
        XCTAssertEqual(model.plan?.needsExtraConfirmation, false)
        XCTAssertEqual(model.overview?.over, false)
        XCTAssertEqual(model.holdStatus?.holding, false)
        XCTAssertFalse(try f.read { try SpendLedger.over($0, now: stamp, timeZone: .current, threshold: SpendThreshold.noLimit, reserved: nil) },
                       "nothing in flight without an estimate holds updates either")
        model.queueImprove(confirmed: true)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM improve_run") }, 1)
    }

}

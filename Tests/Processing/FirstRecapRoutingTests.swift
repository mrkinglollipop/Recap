import XCTest
import GRDB
@testable import Recap

/// The first recap and rewrites of the same recap (update hint, Combine, Separate) use the First Recap model.
/// Improve, Redo and the wand use the requested model (Improve With by default). Nothing switches models on its own.
final class FirstRecapRoutingTests: XCTestCase {
    private let opus = "claude-opus-5-5", haiku = "claude-haiku-5-5", sonnet = "claude-sonnet-5-5", fable = "claude-fable-5-2"

    /// Improve With Opus at medium, First Recap Haiku at medium.
    private func settings(first: String? = "claude-haiku-5-5") -> ConversationBuilder.JobSettings {
        var settings = ConversationBuilder.JobSettings(provider: "anthropic", model: opus, effort: "medium")
        settings.firstRecap = first.map { ConversationBuilder.JobSettings.Model(provider: "anthropic", model: $0, effort: "medium") }
        return settings
    }
    private func fixture(first: String? = "claude-haiku-5-5") throws -> (QueueFixture, Int64) {
        let f = try QueueFixture()
        f.settings = settings(first: first)
        let id = try f.conversation([("we need new footings by friday", t0, t0 + 5_000)])
        return (f, id)
    }
    private func newest(_ f: QueueFixture, _ id: Int64) throws -> ProcessingQueue.Job {
        try XCTUnwrap(try f.desired(id).last)
    }
    private func queue(_ f: QueueFixture, _ id: Int64, reason: String, settings: ConversationBuilder.JobSettings? = nil, ownerRequested: Bool = false) throws {
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id])!
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: reason, settings: settings ?? f.settings, now: f.now, ownerRequested: ownerRequested)
        }
    }

    func testAConversationsFirstRecapIsQueuedOnTheFirstRecapModel() throws {
        let (f, id) = try fixture()
        let job = try newest(f, id)
        XCTAssertEqual(job.reason, "new")
        XCTAssertEqual(job.model, haiku)
        XCTAssertEqual(job.key, ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: job.inputRev, settings: f.settings.firstRecapSettings).key,
                       "the key carries the model that writes it")
    }

    func testEveryAutomaticReasonAndOwnerRewriteOfTheSameRecapUsesTheFirstRecapModel() throws {
        for reason in ["new", "late_audio", "transcript_replaced", "fallback_redo", "stale", "import", "owner_update", "combined"] {
            let (f, id) = try fixture()
            try f.write { try $0.execute(sql: "UPDATE job SET desired=0 WHERE target=?", arguments: [String(id)]) }
            try queue(f, id, reason: reason, ownerRequested: reason == "late_audio")
            XCTAssertEqual(try newest(f, id).model, haiku, reason)
        }
    }

    func testImproveAndRedoUseTheImproveModelAndTheWandUsesThePickedModel() throws {
        let (f, id) = try fixture()
        try queue(f, id, reason: "improve")
        let improve = try newest(f, id)
        XCTAssertEqual(improve.reason, "improve")
        XCTAssertEqual([improve.provider, improve.model, improve.effort], ["anthropic", opus, "medium"])

        let picked = f.settings.picking("gpt-6.2-sol")
        XCTAssertNil(picked.firstRecap)
        XCTAssertEqual([picked.provider, picked.model, picked.effort], ["openai", "gpt-6.2-sol", "medium"], "a picked model runs at the improve effort")
        try queue(f, id, reason: "improve", settings: picked)
        XCTAssertEqual(try newest(f, id).model, "gpt-6.2-sol")
        XCTAssertEqual(try f.desired(id).count, 1, "the wand's pick replaces the unfinished generation; nothing else stays queued")
    }

    func testAnImproveThroughImprovePlanUsesThePickedModel() throws {
        let (f, id) = try fixture()
        let context = ImproveContext(settings: f.settings.picking(sonnet), threshold: SpendThreshold.noLimit, timeZone: TimeZone(secondsFromGMT: 0)!, batchUsable: false)
        try f.write { db in
            let plan = try Improve.plan(db, scope: .conversation(id), context: context, now: f.now, force: true)
            XCTAssertEqual(plan.conversations, [id])
            try Improve.queue(db, plan: plan, confirmations: [], context: context, now: f.now, force: true)
        }
        let job = try newest(f, id)
        XCTAssertEqual([job.reason, job.model], ["improve", sonnet])
    }

    func testWithNoFirstRecapChoiceEveryJobUsesTheImproveModel() throws {
        let (f, id) = try fixture(first: nil)
        XCTAssertEqual(try newest(f, id).model, opus)
        try queue(f, id, reason: "improve")
        XCTAssertEqual(try newest(f, id).model, opus)
    }

    /// Upgrade: nothing saved means the First Recap model is today's recaps model at its effort, so
    /// `current` carries no separate first-recap model and no job changes.
    func testAnUpgradeWithNothingSavedKeepsTodaysModelForBoth() throws {
        let f = try QueueFixture(), defaults = try AccountSettings(database: f.database)
        XCTAssertNil(AIPreferences.firstRecapModelChoice(defaults))
        XCTAssertEqual(AIPreferences.firstRecapModel(defaults), AIPreferences.model(defaults))
        XCTAssertEqual(AIPreferences.firstRecapEffort(defaults), AIPreferences.effort(defaults, ask: false))
        XCTAssertNil(ConversationBuilder.JobSettings.current(defaults: defaults).firstRecap)

        XCTAssertTrue(AIPreferences.setFirstRecapModel(haiku, defaults: defaults))
        XCTAssertFalse(AIPreferences.setFirstRecapModel("not-a-model", defaults: defaults))
        let current = ConversationBuilder.JobSettings.current(defaults: defaults)
        XCTAssertEqual(current.model, AIPreferences.model(defaults), "Improve With is unchanged")
        XCTAssertEqual(current.firstRecap?.model, haiku)
        XCTAssertEqual(current.forJob(kind: "extract", reason: "new").model, haiku)
        XCTAssertEqual(current.forJob(kind: "extract", reason: "improve").model, AIPreferences.model(defaults))
        XCTAssertEqual(current.forJob(kind: "day", reason: "stale").model, AIPreferences.model(defaults), "rollups stay on the improve model")
    }

    /// A new install starts on Sonnet 5.5 for the first recap without changing Improve With. An install with conversations
    /// or jobs keeps one model for both, even after every conversation is deleted. A saved choice is never touched.
    func testOnlyANewInstallStartsOnTheDefaultFirstRecapModel() throws {
        XCTAssertEqual(AIPreferences.defaultFirstRecapModel, sonnet)
        let empty = try QueueFixture(), fresh = try AccountSettings(database: empty.database)
        AIPreferences.settleFirstRecap(defaults: fresh, database: empty.database)
        XCTAssertEqual(AIPreferences.firstRecapModel(fresh), sonnet)
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: fresh).forJob(kind: "extract", reason: "new").model, sonnet)
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: fresh).forJob(kind: "extract", reason: "improve").model, AIPreferences.model(fresh))

        let (used, _) = try fixture()
        let upgraded = try AccountSettings(database: used.database)
        AIPreferences.settleFirstRecap(defaults: upgraded, database: used.database)
        XCTAssertNil(AIPreferences.firstRecapModelChoice(upgraded))
        XCTAssertEqual(AIPreferences.firstRecapModel(upgraded), AIPreferences.model(upgraded))
        XCTAssertNil(ConversationBuilder.JobSettings.current(defaults: upgraded).firstRecap, "one model for both, as before")
        AIPreferences.settleFirstRecap(defaults: upgraded, existingData: false)
        XCTAssertEqual(AIPreferences.firstRecapModel(upgraded), AIPreferences.model(upgraded), "settled once; an emptied library does not move him")

        XCTAssertTrue(AIPreferences.setFirstRecapModel(haiku, defaults: fresh))
        AIPreferences.settleFirstRecap(defaults: fresh, existingData: false)
        XCTAssertEqual(AIPreferences.firstRecapModel(fresh), haiku, "his choice stays")
    }

    /// The First Recap, Improve With and Other Uses efforts are independent. An upgrade keeps each value,
    /// and changing one never moves another.
    func testEffortsAreIndependentAndAnUpgradeKeepsEachValue() throws {
        let f = try QueueFixture(), defaults = try AccountSettings(database: f.database)
        defaults.set(ProcessingEffort.high.rawValue, forKey: "processing.effort.anthropic")
        AIPreferences.settleEfforts(defaults: defaults)
        XCTAssertEqual(AIPreferences.firstRecapEffort(defaults), .high, "First Recap keeps what it ran at")
        XCTAssertEqual(AIPreferences.effort(for: .summaries, defaults), .high)
        XCTAssertEqual(AIPreferences.effort(for: .people, defaults), .medium, "People keeps its Medium")

        defaults.set(ProcessingEffort.low.rawValue, forKey: "processing.effort.anthropic")
        XCTAssertEqual(AIPreferences.firstRecapEffort(defaults), .high, "Improve With does not move First Recap")
        XCTAssertEqual(AIPreferences.effort(for: .summaries, defaults), .high, "or Other Uses")
        AIPreferences.setFirstRecapEffort(.medium, defaults: defaults)
        XCTAssertEqual(AIPreferences.effort(defaults, ask: false), .low, "First Recap does not move Improve With")
        AIPreferences.settleEfforts(defaults: defaults)
        XCTAssertEqual(AIPreferences.firstRecapEffort(defaults), .medium, "settling never overwrites a pick")
    }

    /// A settings change moves an unfinished first recap to the new First Recap model without discarding or paying
    /// again for a model the owner explicitly picked.
    func testASettingsChangeMovesFirstRecapsAndKeepsPickedModels() throws {
        let (f, id) = try fixture()
        f.settings.firstRecap?.model = sonnet
        try f.queue.replaceGenerations(settings: f.settings)
        XCTAssertEqual(try newest(f, id).model, sonnet)

        try queue(f, id, reason: "improve", settings: f.settings.picking(fable))
        f.settings.model = sonnet
        try f.queue.replaceGenerations(settings: f.settings)
        let job = try newest(f, id)
        XCTAssertEqual([job.reason, job.model], ["improve", fable])
        XCTAssertTrue(ProcessingQueue.matches(job, f.settings), "a picked model still matches, so the transport sends it")
    }

    func testRetiredPickedModelFallsBackToCurrentSettings() throws {
        let (f, id) = try fixture()
        try queue(f, id, reason: "improve", settings: ConversationBuilder.JobSettings(
            provider: "openrouter", model: "retired/model", effort: "medium"
        ))
        let old = try newest(f, id)
        XCTAssertEqual(old.model, "retired/model")
        XCTAssertEqual(ProcessingQueue.wanted(old, f.settings).model, opus)
        XCTAssertFalse(ProcessingQueue.matches(old, f.settings), "recovery replaces a model the app can no longer send")
    }

    @MainActor func testWandModelsRequireAnActiveAccountForTheirVendor() throws {
        let f = try QueueFixture(), defaults = try AccountSettings(database: f.database), keys = FakeProviderKeys()
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .anthropic)
            .add(name: "Claude", key: "sk-ant-fixture", status: .working)
        XCTAssertFalse(AIModels.usable(defaults: defaults, keys: keys).contains { AIModels.vendor(of: $0) == .openai },
                       "without a ChatGPT account the wand must not offer a ChatGPT model")
        _ = try ClaudeAccounts(defaults: defaults, keys: keys, vendor: .openai)
            .add(name: "ChatGPT", key: "sk-openai-fixture", status: .working)
        XCTAssertTrue(AIModels.usable(defaults: defaults, keys: keys).contains("gpt-6.2-sol"))
    }

    /// No automatic hand-off: a first recap that failed for good stays failed, nothing else is
    /// queued, and the recap page gets one line saying why.
    func testAFailedFirstRecapQueuesNoOtherModelAndSaysWhy() throws {
        let (f, id) = try fixture()
        try f.write { try $0.execute(sql: "UPDATE job SET state='failed',attempts=5,error='incomplete' WHERE target=?", arguments: [String(id)]) }
        try f.queue.replaceGenerations(settings: f.settings)
        _ = try f.queue.applyReady(settings: { f.settings })
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE target=? AND state!='failed'", [String(id)]), 0)
        let detail = try f.database.queue.read { db in
            try f.store.recapDetail(db, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 5_000)
        }
        XCTAssertEqual(detail.failure, "Claude Haiku 5.5 couldn’t write this recap after 5 tries: the reply was cut off.")
        XCTAssertNil(detail.workingModel)
        XCTAssertNil(detail.writtenBy)
    }

    /// A split conversation fails as one: part 1 received and part 2 failed for good is a failure
    /// that names part 2's reason, not "writing" forever and not the sibling's `sibling_failed`.
    func testAFailedPartOfASplitFirstRecapIsTheFailureLine() throws {
        let f = try QueueFixture()
        f.settings = settings()
        f.estimate = { $0.contains("LONG") ? 50_000 : 1 }
        let id = try f.conversation(BatchFix1Tests.longLines)
        func detail() throws -> ProcessingStore.RecapDetail {
            try f.database.queue.read { db in try f.store.recapDetail(db, conversationID: id, importID: nil, startTime: 1_000, endTime: 16_000) }
        }
        _ = try f.prepare(newest(f, id))
        XCTAssertGreaterThan(try f.desired(id).count, 1, "the fixture splits")
        XCTAssertEqual(try detail().workingModel, haiku)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='received' WHERE target=? AND part=1", arguments: [String(id)])
            try db.execute(sql: "UPDATE job SET state='failed',attempts=1,error='sibling_failed' WHERE target=? AND part>2", arguments: [String(id)])
            try db.execute(sql: "UPDATE job SET state='failed',attempts=5,error='incomplete' WHERE target=? AND part=2", arguments: [String(id)])
        }
        let failed = try detail()
        XCTAssertNil(failed.workingModel)
        XCTAssertEqual(failed.failure, "Claude Haiku 5.5 couldn’t write this recap after 5 tries: the reply was cut off.")
    }

    /// Restore puts back an earlier version's words but keeps the card's run: the end line names no
    /// writer until a newer run is applied.
    func testARestoredRecapNamesNoWriterUntilANewerRun() throws {
        let (f, id) = try fixture()
        func writtenBy() throws -> String? {
            try f.database.queue.read { db in try f.store.recapDetail(db, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 5_000) }.writtenBy
        }
        func run(_ model: String, finished: Int64) throws {
            try f.write { db in
                try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'anthropic',?,1,1,'cloud',?)",
                               arguments: [String(id), model, finished])
                let run = db.lastInsertedRowID
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, id])
                try db.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?)",
                               arguments: [String(id), "{\"title\":\"Footings\",\"gist\":\"New footings by Friday\"}", run])
            }
        }
        try run(haiku, finished: 100)
        XCTAssertEqual(try writtenBy(), "Written by Claude Haiku 5.5")
        try f.write { db in
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(?,200,'Restore','{}')", arguments: [id])
        }
        XCTAssertNil(try writtenBy(), "an earlier version's words are not Haiku's")
        try run(sonnet, finished: 300)
        XCTAssertEqual(try writtenBy(), "Written by Claude Sonnet 5.5")
    }

    func testWriterWords() {
        XCTAssertEqual(RecapWriter.writtenBy(origin: "cloud", model: haiku), "Written by Claude Haiku 5.5")
        XCTAssertEqual(RecapWriter.writtenBy(origin: "cloud", model: "gpt-6.2-sol"), "Written by GPT-6.2 Sol")
        XCTAssertEqual(RecapWriter.writtenBy(origin: "device", model: "apple-fm"), "Written on this iPhone")
        XCTAssertEqual(RecapWriter.writtenBy(origin: "cloud", model: haiku, hosted: true), "Written by Recap Cloud")
        XCTAssertEqual(RecapWriter.writtenBy(origin: "cloud", model: "gpt-6.2-sol", hosted: false), "Written by GPT-6.2 Sol")
        XCTAssertEqual(RecapWriter.writtenBy(origin: "device", model: "apple-fm", hosted: true), "Written on this iPhone")
        XCTAssertNil(RecapWriter.writtenBy(origin: "cloud", model: "grok-4.7"))
        XCTAssertEqual(RecapWriter.failure(model: sonnet, attempts: 1, error: "rejected_400"), "Claude Sonnet 5.5 couldn’t write this recap: the request was refused.")
        XCTAssertEqual(RecapWriter.failure(model: sonnet, attempts: 1, error: "hosted_too_large"),
                       "Recap Cloud couldn’t write this recap: the conversation is too long to send.")
        XCTAssertFalse(RecapWriter.failure(model: sonnet, attempts: 1, error: "hosted_too_large").localizedCaseInsensitiveContains("Claude"))
        XCTAssertNil(RecapWriter.nextStep("hosted_too_large", laterRetryLeft: false))
        XCTAssertEqual(RecapWriter.failure(model: opus, attempts: 5, error: "retry;routing=1"), "Claude Opus 5.5 couldn’t write this recap after 5 tries.")
    }
}

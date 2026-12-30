import XCTest
import GRDB
@testable import Recap

/// Write Recap With (ROUT4): a routine step can choose the model that writes a conversation's first recap. A
/// conversation that starts while the step holds is queued on that model; models the owner picks keep theirs.
final class RoutineRecapModelTests: XCTestCase {
    private let first = ConversationBuilder.JobSettings(provider: "anthropic", model: "claude-opus-5-5", effort: "high")

    private func evening(_ model: String) -> RecordingRule {
        RecordingRule(trigger: .init(thing: .charging, moment: .while), actions: [.recapModel(model)])
    }

    func testActionRoundTripsAndOnlyKnownModelsAreAllowed() throws {
        let action = RuleAction.recapModel("claude-haiku-5-5")
        XCTAssertEqual(try JSONDecoder().decode(RuleAction.self, from: JSONEncoder().encode(action)), action)
        XCTAssertTrue(RoutineRecapModels.allowed("claude-sonnet-5-5"))
        XCTAssertTrue(RoutineRecapModels.allowed("gpt-6.2-sol"))
        XCTAssertTrue(RoutineRecapModels.allowed("claude-fable-5-2"), "every model the app offers, picked by him")
        XCTAssertFalse(RoutineRecapModels.allowed("claude-fable-5-1"), "not a model the app offers")
        XCTAssertFalse(RoutineRecapModels.allowed(""))
    }

    func testConversationStartingDuringTheStepIsRoutedToItsModel() throws {
        let f = try QueueFixture()
        let rule = evening("claude-sonnet-5-5")
        let intervals = RuleProcessingIntervals(database: f.database)
        var previous: [String: Bool] = [:]
        try intervals.evaluate(engine: .init(rules: [rule], signals: [.charging: true]), at: UInt64(t0), previous: &previous)
        let during = try f.conversation([("Planning the trip", t0 + 1_000, t0 + 2_000)])
        try intervals.evaluate(engine: .init(rules: [rule], signals: [.charging: false]), at: UInt64(t0 + 600_000), previous: &previous)
        let after = try f.conversation([("Later on", t0 + 900_000, t0 + 901_000)])

        try f.database.queue.read { db in
            XCTAssertEqual(try RuleProcessingIntervals.recapModel(db, conversation: String(during)), "claude-sonnet-5-5")
            XCTAssertNil(try RuleProcessingIntervals.recapModel(db, conversation: String(after)))

            let routed = try ProcessingQueue.routed(db, kind: "extract", reason: "new", target: String(during), first)
            XCTAssertEqual(routed.model, "claude-sonnet-5-5")
            XCTAssertEqual(routed.provider, "anthropic")
            XCTAssertEqual(routed.effort, "high", "the first-recap effort carries over when the vendor has it")
            XCTAssertEqual(try ProcessingQueue.routed(db, kind: "extract", reason: "new", target: String(after), first), first)
            XCTAssertEqual(try ProcessingQueue.routed(db, kind: "extract", reason: "improve", target: String(during), first), first,
                           "Improve keeps the model the owner picked")
            XCTAssertEqual(try ProcessingQueue.routed(db, kind: "extract", reason: "ask", target: String(during), first), first)
            XCTAssertEqual(try ProcessingQueue.routed(db, kind: "day", reason: "new", target: String(during), first), first,
                           "only conversation recaps are routed")
        }
    }

    func testAnUnknownModelStoredInAStepIsIgnored() throws {
        let f = try QueueFixture()
        let rule = evening("claude-fable-5-1")
        let intervals = RuleProcessingIntervals(database: f.database)
        var previous: [String: Bool] = [:]
        try intervals.evaluate(engine: .init(rules: [rule], signals: [.charging: true]), at: UInt64(t0), previous: &previous)
        let during = try f.conversation([("Anything", t0 + 1_000, t0 + 2_000)])
        try f.database.queue.read { db in
            XCTAssertNil(try RuleProcessingIntervals.recapModel(db, conversation: String(during)))
            XCTAssertEqual(try ProcessingQueue.routed(db, kind: "extract", reason: "new", target: String(during), first), first)
        }
    }

    /// A routine that picks a template and a model makes one recap call, in its own format and on its own model,
    /// even when a default template is set. No extra template write-up runs.
    func testARoutineWithATemplateAndAModelBuysExactlyOneRecapCall() throws {
        let f = try QueueFixture()
        let store = RecapTemplateStore(database: f.database)
        let workshop = try store.create(name: "Workshop", outline: "Outline · Exercises")
        let fallback = try store.create(name: "Class", outline: "Lesson · Homework")
        try store.setWriteDefault(fallback.uid)
        let rule = RecordingRule(trigger: .init(thing: .charging, moment: .while),
                                 actions: [.recapTemplate(workshop.uid), .recapModel("claude-sonnet-5-5")])
        let intervals = RuleProcessingIntervals(database: f.database)
        var previous: [String: Bool] = [:]
        try intervals.evaluate(engine: .init(rules: [rule], signals: [.charging: true]), at: UInt64(t0), previous: &previous)
        let during = try f.conversation([("Pottery class", t0 + 1_000, t0 + 2_000)])

        try f.database.queue.write { db in
            let rev = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [during]))
            // The same first recap asked for twice (a rebuild, a relaunch) still joins the one job.
            for _ in 0..<2 {
                try ExtractionJobs.queue(db, target: String(during), rev: rev, reason: "new", settings: first, now: t0 + 3_000)
            }
        }
        try f.database.queue.read { db in
            let jobs = try Row.fetchAll(db, sql: "SELECT model FROM job WHERE kind='extract' AND target=? AND state!='superseded'",
                                        arguments: [String(during)])
            XCTAssertEqual(jobs.map { $0["model"] as String }, ["claude-sonnet-5-5"], "one recap call, on the routine's model")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT template_name FROM conversation WHERE id=?", arguments: [during]), "Workshop",
                           "the routine's template is the format of that one recap, over the default")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM template_result"), 0, "no second template write-up")
        }
    }

    /// The rebuild keeps every trigger other tables hang on the interval table, so templates still freeze.
    func testMigrationKeepsTheTemplateFreezeTrigger() throws {
        let f = try QueueFixture()
        let triggers = try f.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='trigger' AND sql LIKE '%rule_processing_interval%'")
        }
        XCTAssertTrue(triggers.contains("conversation_template_freeze"), "\(triggers)")
        let columns = try f.database.queue.read { db in try db.columns(in: "rule_processing_interval").map(\.name) }
        XCTAssertTrue(columns.contains("recap_model"))
        XCTAssertTrue(columns.contains("template_uid"))
    }
}

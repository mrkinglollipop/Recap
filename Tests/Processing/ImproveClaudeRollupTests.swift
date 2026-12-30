import XCTest
import GRDB
@testable import Recap

/// SO-F part 5: after Improve re-extracts on Claude, a summary rebuild should make progress without offering the
/// same summaries again. The real transport and scheduler run against a fake Claude endpoint.
final class ImproveClaudeRollupTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let day: Int64 = 86_400_000
    private let claude = ConversationBuilder.JobSettings(provider: "anthropic", model: "claude-opus-5-5", effort: "medium")

    /// A Claude Messages body for whatever the request asked: an extraction, a day or a week.
    /// The extraction request for the middle day's only conversation ("footings 1").
    static func asksAboutTheMiddleDay(_ request: URLRequest) -> Bool {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let system = ((body["system"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let input = ((body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ""
        return system != RollupContract.dayPrompt && system != RollupContract.weekPrompt && input.contains("footings 1")
    }
    static func answer(_ request: URLRequest) -> Data {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let system = ((body["system"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let input = ((body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ""
        let ref = input.range(of: #"\bi[1-9][0-9]*\b"#, options: .regularExpression).map { String(input[$0]) } ?? "i1"
        var text: String
        if system == RollupContract.dayPrompt {
            text = Self.json(["paragraph": "A day of deck work.", "sections": [["title": "Deck", "lines": [["text": "Footings came up.", "items": [ref]]]]]])
        } else if system == RollupContract.weekPrompt {
            text = Self.json(["summary": "A week of deck work.", "themes": [["text": "Footings", "items": [ref]]]])
        } else {
            text = extraction(title: "Deck", gist: "Footings", items: [XItem(text: "Footings need 4 inches")])
            // Claude (CS2's prompt) calls the middle day's only conversation "not a conversation". An Improve
            // re-extraction is an owner rewrite, so this never hides it (the last check of the Improve test).
            if asksAboutTheMiddleDay(request) { text = text.replacingOccurrences(of: "\"ambient\":false", with: "\"ambient\":true") }
        }
        return ClaudeProviderTests.response(content: [["type": "text", "text": text]])
    }
    private static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func context(_ settings: ConversationBuilder.JobSettings) -> ImproveContext {
        ImproveContext(settings: settings, threshold: SpendThreshold.noLimit, timeZone: utc, batchUsable: false)
    }

    /// Three conversations on three days of one ISO week, extracted and rolled up under xAI; then
    /// the owner moves to Claude. `now` sits mid-week, so the week is not due yet.
    private func fixture() throws -> (QueueFixture, Box<ConversationBuilder.JobSettings>, [Int64]) {
        let f = try QueueFixture()
        var ids: [Int64] = []
        for n in 0..<3 {
            let start = t0 - Int64(2 - n) * day
            ids.append(try f.conversation([("we need new footings \(n)", start, start + 5_000)]))
            try f.extract(ids[n], extraction(title: "Deck \(n)", items: [XItem(text: "Footings \(n)")]))
        }
        f.now = t0 + 60 * 60_000
        // Seed actual old day/week summaries. Without these, the rollup-only branch below
        // never ran: the scheduler built the days and Improve ignored the missing week.
        let oldSettings = f.settings
        let oldScheduler = RollupScheduler(queue: f.queue, settings: { oldSettings }, now: { f.now })
        try oldScheduler.pass()
        let week = try XCTUnwrap(RollupScopes.week(ofDay: "2026-11-11", timeZone: utc))
        func applyOldRollups() throws {
            for job in try f.queue.due() where job.kind != "extract" {
                let prepared = try f.prepare(job)
                let text = job.kind == "week"
                    ? Self.json(["summary": "An old week.", "themes": [["text": "Footings", "items": ["i1"]]]])
                    : Self.json(["paragraph": "An old day.", "sections": [["title": "Deck", "lines": [["text": "Footings", "items": ["i1"]]]]]])
                XCTAssertEqual(try f.respond(prepared, text), .received)
                try f.queue.applyReady()
            }
        }
        try applyOldRollups()
        XCTAssertTrue(try oldScheduler.requestWeek(week), "the running week is not written automatically (2026-11-21); an explicit request seeds its old summary")
        try applyOldRollups()
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope IN ('day','week')"), 4)
        let persisted = Box(claude)
        f.settings = claude
        return (f, persisted, ids)
    }
    private func transport(_ f: QueueFixture, _ persisted: Box<ConversationBuilder.JobSettings>, _ http: FakeProcessingHTTP) -> ProcessingTransport {
        let scheduler = RollupScheduler(queue: f.queue, settings: { persisted.value }, now: { f.now })
        let suite = "sof-\(UUID().uuidString)"
        let defaults = AccountSettings(suiteName: suite)!
        return ProcessingTransport(queue: f.queue, http: http, keys: ClaudeFixtureKeys(), pauses: f.pauses, isOnDeviceOnly: { false },
                                   settings: { persisted.value }, scheduler: scheduler, now: { f.now }, defaults: defaults)
    }
    /// GRDB's synchronous read, also from async tests.
    private func read<T>(_ f: QueueFixture, _ body: (Database) throws -> T) throws -> T { try f.database.queue.read(body) }
    private func claudeHTTP() -> FakeProcessingHTTP {
        let http = FakeProcessingHTTP { _, _ in (Data(), 500, [:]) }
        http.probe = { request in (Self.answer(request), 200) }
        return http
    }

    func testImproveOnClaudeThenItsRollupsLeavesNothingToRebuildAndShowsTheRollupRun() async throws {
        let (f, persisted, ids) = try fixture()
        let plan = try read(f) { try Improve.plan($0, scope: .everything, context: self.context(self.claude), now: f.now) }
        XCTAssertEqual(plan.conversations, ids, "every recap was made under xAI")
        try f.write { db in _ = try Improve.queue(db, plan: plan, confirmations: [.count], context: self.context(self.claude), now: f.now) }
        let http = claudeHTTP()
        // Count the replies that call the middle day "not a conversation", so the last check cannot pass by default.
        let notAConversation = Box(0)
        http.probe = { request in
            if Self.asksAboutTheMiddleDay(request) { notAConversation.value += 1 }
            return (Self.answer(request), 200)
        }
        // The extractions, then whatever the scheduler queues for their days, all on Claude. The
        // days were last written by the fixture; past 30 minutes their new recaps write them at once.
        f.now += RollupScheduler.interval
        try await transport(f, persisted, http).run()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE kind='extract' AND desired=1 AND state='done' AND provider='anthropic'"), 3)
        let failed = try f.rows("SELECT kind,target,error FROM job WHERE state='failed'")
        XCTAssertTrue(failed.isEmpty, "no rollup fails on Claude: \(failed)")

        // What Improve offers now: the scopes the scheduler leaves (the week is not due yet).
        let second = try read(f) { try Improve.plan($0, scope: .everything, context: self.context(self.claude), now: f.now) }
        XCTAssertEqual(second.extractCount, 0)
        XCTAssertEqual(second.rollupCount, 1, "v2 step 11: days do not refresh without a conversation-recap event; only the explicitly stale rollup remains")
        if second.rollupCount > 0 {
            try f.write { db in _ = try Improve.queue(db, plan: second, confirmations: [.count], context: self.context(self.claude), now: f.now) }
            let running = try XCTUnwrap(try read(f) { try Improve.progress($0) })
            XCTAssertTrue(running.running, "a rollup-only run shows while it runs")
            XCTAssertEqual(running.total, second.rollupCount)
            XCTAssertEqual(running.done, 0)
            try await transport(f, persisted, http).run()
            let finished = try XCTUnwrap(try read(f) { try Improve.progress($0) })
            XCTAssertFalse(finished.running)
            XCTAssertEqual(finished.done, second.rollupCount, "every rebuilt summary counts as done")
        }
        let failedAfter = try f.rows("SELECT kind,target,error FROM job WHERE state='failed'")
        XCTAssertTrue(failedAfter.isEmpty, "no rollup fails on Claude: \(failedAfter)")
        let third = try read(f) { try Improve.plan($0, scope: .everything, context: self.context(self.claude), now: f.now) }
        XCTAssertEqual(third.extractCount, 0)
        XCTAssertEqual(third.rollupCount, 0, "the same summaries are not offered again: \(third.rollups)")
        // Improve is an owner rewrite: like Redo it never reclassifies the card (ProcessingQueue `ownerRewrite`), so
        // Claude's "not a conversation" for the middle day leaves it shown and its day keeps its rollup input.
        XCTAssertGreaterThan(notAConversation.value, 0, "Claude was asked about the middle day and called it not a conversation")
        XCTAssertEqual(try f.count("SELECT ambient FROM conversation WHERE id=?", [ids[1]]), 0, "an Improve answer never hides the recap it rewrote")
    }

    // MARK: - Part 4: Improve stops nagging

    private func offered(_ f: QueueFixture, _ settings: ConversationBuilder.JobSettings) throws -> (ImprovePlan, Improve.Reasons) {
        try f.database.queue.read { db in
            let plan = try Improve.plan(db, scope: .everything, context: self.context(settings), now: f.now)
            return (plan, try Improve.reasons(db, plan: plan))
        }
    }

    func testEffortPromptAndSchemaAloneAreNeverOfferedButAModelOrTranscriptChangeIs() throws {
        let f = try QueueFixture()
        f.settings = claude
        let id = try f.conversation([("we need new footings", t0, t0 + 5_000)])
        let job = try XCTUnwrap(try f.desired(id).first)
        let prepared = try f.prepare(job)
        _ = try f.queue.receive(prepared, .response(status: 200, data: ClaudeProviderTests.response(content: [["type": "text", "text": extraction(items: [XItem(text: "Footings")])]]), headers: [:]), pauses: f.pauses)
        try f.queue.applyReady()
        XCTAssertEqual(try offered(f, claude).0.extractCount, 0, "made under the current settings")

        var effort = claude; effort.effort = "max"
        XCTAssertEqual(try offered(f, effort).0.extractCount, 0, "a different effort alone is not a reason to remake a recap")

        var model = claude; model.model = "claude-sonnet-5-5"
        let (byModel, why) = try offered(f, model)
        XCTAssertEqual(byModel.conversations, [id]); XCTAssertEqual(why.olderModel, 1); XCTAssertEqual(why.line, "Made with an older model")

        var prompt = claude; prompt.promptVersion += 1
        let (byPrompt, promptWhy) = try offered(f, prompt)
        XCTAssertTrue(byPrompt.conversations.isEmpty); XCTAssertEqual(promptWhy, Improve.Reasons())
        var schema = claude; schema.schemaVersion += 1
        XCTAssertTrue(try offered(f, schema).0.conversations.isEmpty)

        // A newer transcript: a cloud upgrade, an edit, or a speaker named since (DZ1's
        // `changingLabels` bumps the revision), whose automatic redo is not queued (processing off).
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id])
        }
        let (byTranscript, transcriptWhy) = try offered(f, claude)
        XCTAssertEqual(byTranscript.conversations, [id]); XCTAssertEqual(transcriptWhy.newerTranscript, 1)
        XCTAssertEqual(transcriptWhy.line, "Transcript or speakers changed since")
        // WRITE1 (#143): the written recap refuses an automatic redo, so Improve keeps offering it.
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id])!
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "transcript_replaced", settings: self.claude, now: f.now, route: "live")
        }
        XCTAssertEqual(try offered(f, claude).0.conversations, [id], "an automatic redo is never queued for a written recap")
        // Once a Redo is queued, Improve has nothing to add.
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id])!
            try ExtractionJobs.queue(db, target: String(id), rev: rev, reason: "transcript_replaced", settings: self.claude, now: f.now, route: "live", ownerRequested: true)
        }
        XCTAssertEqual(try offered(f, claude).0.extractCount, 0)
    }

    func testAFailedRecapIsStillOfferedAndSaysSo() throws {
        let f = try QueueFixture()
        f.settings = claude
        let id = try f.conversation([("we need new footings", t0, t0 + 5_000)])
        try f.write { db in try db.execute(sql: "UPDATE job SET state='failed', error='malformed', attempts=5 WHERE target=?", arguments: [String(id)]) }
        let (plan, why) = try offered(f, claude)
        XCTAssertEqual(plan.conversations, [id]); XCTAssertEqual(why.failed, 1); XCTAssertEqual(why.line, "Failed or missing")
    }
}

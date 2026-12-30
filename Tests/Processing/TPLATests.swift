import XCTest
import GRDB
@testable import Recap

/// TPL-A gates (docs/design/templates-scope.md §6.1): bounds, legacy decoding, cited-item mapping,
/// missing and empty groups, Follow-ups narration without status, Forget/Delete, frozen
/// selections across retries, upgrades and day refreshes, and call counts across outline lengths.
final class TPLATests: XCTestCase {
    private func sections(_ value: [(String, [Int])]) -> [[String: Any]] { value.map { ["heading": $0.0, "items": $0.1] } }
    /// `extraction(...)` with schema 4's `sections`.
    private func templated(items: [XItem], sections value: [(String, [Int])], title: String = "Title") -> String {
        var object = try! JSONSerialization.jsonObject(with: Data(extraction(title: title, items: items).utf8)) as! [String: Any]
        object["sections"] = sections(value)
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func layout(_ f: QueueFixture, _ id: Int64) throws -> RecapLayout? {
        RecapLayout.decode(try f.database.queue.read { try String.fetchOne($0, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]) })
    }
    private func uid(_ f: QueueFixture, _ text: String) throws -> String {
        try XCTUnwrap(try f.database.queue.read { try String.fetchOne($0, sql: "SELECT uid FROM item WHERE text=?", arguments: [text]) })
    }
    private func sentInput(_ f: QueueFixture, _ id: Int64) throws -> String {
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        return input(of: try f.prepare(job).body)
    }

    // MARK: - Bounds

    func testOutlineAndNameBoundsRejectOverflowWithoutCutting() throws {
        XCTAssertNoThrow(try RecapTemplates.validate(outline: RecapTemplates.conversationOutline))
        XCTAssertNoThrow(try RecapTemplates.validate(outline: "Decisions\nFollow-ups: keep them brief\nPeople · Open questions"))
        XCTAssertEqual(RecapTemplates.headings("Decisions\nFollow-ups: keep them brief\nPeople · Open questions"),
                       ["Decisions", "Follow-ups", "People", "Open questions"])
        func invalid(_ outline: String) -> RecapTemplates.Invalid? {
            do { try RecapTemplates.validate(outline: outline); return nil } catch { return error as? RecapTemplates.Invalid }
        }
        XCTAssertEqual(invalid("  \n · "), .empty)
        XCTAssertEqual(invalid(String(repeating: "a", count: 401)), .tooLong)
        XCTAssertNil(invalid(String(repeating: "a", count: 40)))
        // 257 scalars of two bytes each: inside 400 scalars, over 512 bytes.
        XCTAssertEqual(invalid(String(repeating: "é", count: 257)), .tooManyBytes)
        XCTAssertEqual(invalid("A · B · C · D · E · F"), .tooManyHeadings)
        XCTAssertNil(invalid("A · B · C · D · E"))
        XCTAssertEqual(invalid(String(repeating: "h", count: 41)), .headingTooLong)
        XCTAssertNil(invalid(String(repeating: "h", count: 40) + ": a longer note that guides emphasis is fine"))
        XCTAssertThrowsError(try RecapTemplates.validate(name: " "))
        XCTAssertThrowsError(try RecapTemplates.validate(name: String(repeating: "n", count: 41)))
        XCTAssertNoThrow(try RecapTemplates.validate(name: String(repeating: "n", count: 40)))

        let f = try QueueFixture()
        let store = RecapTemplateStore(database: f.database)
        XCTAssertEqual(try store.defaults().map(\.outline), [RecapTemplates.conversationOutline, RecapTemplates.nightlyOutline])
        XCTAssertThrowsError(try store.save(.conversation, outline: String(repeating: "x", count: 401)))
        XCTAssertEqual(try store.template(.conversation).outline, RecapTemplates.conversationOutline, "an overflow is rejected, never cut")
        try store.save(.conversation, outline: "Decisions · Follow-ups · People · Open questions")
        XCTAssertEqual(try store.template(.conversation).outline, "Decisions · Follow-ups · People · Open questions")
        try store.reset(.conversation)
        XCTAssertEqual(try store.template(.conversation).outline, RecapTemplates.conversationOutline)
    }

    func testTemplateEditsEnqueueNothingAndTickTheSnapshotSequence() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("We chose the shaded plan.", t0, t0 + 5_000)])
        try f.extract(id, extraction(items: [XItem(kind: "decision", text: "Shaded plan")]))
        let jobs = try f.count("SELECT COUNT(*) FROM job"), seq = try f.count("SELECT value FROM change_seq")
        try RecapTemplateStore(database: f.database).save(.conversation, outline: "Decisions · People")
        try RecapTemplateStore(database: f.database).save(.day, outline: "Highlights")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job"), jobs, "a template edit enqueues no job")
        XCTAssertEqual(try f.count("SELECT value FROM change_seq"), seq + 2, "recap_template is snapshot content")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE layout IS NULL"), 1, "an existing recap is untouched")
    }

    // MARK: - Legacy decoding

    func testMergedPromptUpgradeNeverRefreshesAnExistingRecapOnLaunchOrOpen() throws {
        for age: Int64 in [60_000, 10 * 86_400_000] {
            let f = try QueueFixture(onDisk: true)
            let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
            try f.extract(id, extraction(items: [XItem(kind: "decision", text: "Use oak")]))
            try f.write { try $0.execute(sql: "UPDATE run SET prompt_version=8,schema_version=3 WHERE kind='extract'") }
            let summary = try f.rows("SELECT * FROM summary"), jobs = try f.count("SELECT count(*) FROM job")
            f.now = t0 + 5_000 + age
            try f.reopen()
            XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0, "launch must keep the shipped recap")
            let refreshed = try f.database.queue.write {
                try ProcessingQueue.refreshContract($0, conversation: id, settings: f.settings, now: f.now)
            }
            XCTAssertFalse(refreshed, "opening an older recap must not buy a new extraction")
            XCTAssertEqual(try f.count("SELECT count(*) FROM job"), jobs)
            XCTAssertEqual(try f.rows("SELECT * FROM summary"), summary)
        }
    }

    func testTemplateUpgradeKeepsPaidWorkAndReceivedResultsAcrossRelaunch() throws {
        for receiveBeforeUpgrade in [false, true] {
            let f = try QueueFixture(onDisk: true)
            let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
            let job = try XCTUnwrap(f.desired(id).first)
            let prepared = try f.prepare(job)
            // A persisted pre-update request. Building old contracts is intentionally unsupported;
            // the real upgrade resumes their stored bytes and schema-3 replies.
            var oldSettings = f.settings; oldSettings.promptVersion = 8; oldSettings.schemaVersion = 3
            let oldKeys = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: job.inputRev, settings: oldSettings)
            try f.write { try $0.execute(sql: "UPDATE job SET prompt_version=8,schema_version=3,job_key=?,generation=? WHERE id=?", arguments: [oldKeys.key, oldKeys.generation, prepared.jobID]) }
            let reply = extraction(items: [XItem(kind: "decision", text: "Use oak")])
            if receiveBeforeUpgrade { XCTAssertEqual(try f.respond(prepared, reply), .received) }
            f.settings.promptVersion = ExtractionContract.promptVersion
            f.settings.schemaVersion = ExtractionContract.schemaVersion
            XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0, "formatting must not replace already paid work")
            if !receiveBeforeUpgrade { XCTAssertEqual(try f.respond(prepared, reply), .received) }
            try f.reopen()
            try f.queue.recover(settings: f.settings)
            XCTAssertEqual(try f.items(id).map(\.text), ["Use oak"])
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job"), 1, "no second cloud request")
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM run WHERE applied=1 AND prompt_version=8"), 1)
        }
    }

    func testExplicitEmptyGroupsKeepUnmatchedItemsUnderKeyPoints() async throws {
        let f = try QueueFixture()
        try RecapTemplateStore(database: f.database).save(.conversation, outline: "People")
        let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
        try f.extract(id, templated(items: [XItem(kind: "decision", text: "Use oak")], sections: []))
        let detail = try await f.database.queue.read { try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        let conversation = RecapConversation(id: "audit", startMilliseconds: t0, endMilliseconds: t0 + 5_000, lines: [], conversationID: id)
        XCTAssertEqual(RecapSummaryContent(detail: detail, conversation: conversation).sections.map(\.title), ["Key points"])

        let local = try QueueFixture()
        try RecapTemplateStore(database: local.database).save(.conversation, outline: "People")
        let localID = try local.p7Conversation([("We chose oak.", t0, t0 + 5_000)])
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor { input in
            let standard = P7FakeExtractor.standard(input)
            let item = standard.items[0]
            return LocalExtractionOutput(title: standard.title, gist: standard.gist, items: [
                .init(evidence: item.evidence, kind: "decision", text: "Use oak", direction: "none", dueDate: "", confidence: "high", sources: item.sources)])
        }
        let applied = await local.p7Runner([extractor], onDevice: onDevice, clock: Box(local.now)).pass()
        XCTAssertEqual(applied, 1)
        let localDetail = try await local.database.queue.read { try local.store.recapDetail($0, conversationID: localID, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        XCTAssertEqual(RecapSummaryContent(detail: localDetail, conversation: conversation).sections.map(\.title), ["Key points"])
    }

    func testTemplateUpgradeKeepsAReceivedDayRecap() throws {
        let f = try QueueFixture()
        f.now = t0 + 3_600_000
        let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
        try f.extract(id, extraction(items: [XItem(kind: "decision", text: "Use oak")]))
        let day = try XCTUnwrap(try f.rows("SELECT day FROM conversation WHERE id=?", [id]).first?["day"] as String?)
        let revision = try XCTUnwrap(try f.rows("SELECT rev FROM rollup_input WHERE scope_key=?", [day]).first?["rev"] as Int64?)
        try f.write { try ExtractionJobs.queue($0, kind: "day", target: day, rev: revision, reason: "stale", settings: f.settings.forKind("day"), now: f.now) }
        let job = try XCTUnwrap(try f.rows("SELECT * FROM job WHERE kind='day'").first.map(ProcessingQueue.Job.init))
        let prepared = try f.prepare(job)
        var old = f.settings.forKind("day"); old.promptVersion = 1
        let keys = ConversationBuilder.jobKeys(kind: "day", target: day, part: 1, inputRev: revision, settings: old)
        try f.write { try $0.execute(sql: "UPDATE job SET prompt_version=1,job_key=?,generation=? WHERE id=?", arguments: [keys.key, keys.generation, job.id]) }
        XCTAssertEqual(try f.respond(prepared, #"{"paragraph":"We chose oak.","sections":[]}"#), .received)
        try f.queue.recover(settings: f.settings)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='day'"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind='day'"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM run WHERE kind='day' AND applied=1 AND prompt_version=1"), 1)
    }

    func testTemplateUpgradeDoesNotBypassFallbackRetryLimits() async throws {
        for code in ["credits", "offline"] {
            let f = try QueueFixture()
            let id = try f.p7Conversation([("We chose oak.", t0, t0 + 5_000)])
            let onDevice = Flag(); onDevice.value = true
            let applied = await f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(f.now)).pass()
            XCTAssertEqual(applied, 1)
            let job = try XCTUnwrap(f.desired(id).first)
            let prepared = try f.prepare(job)
            var old = f.settings; old.promptVersion = 8; old.schemaVersion = 3
            let keys = ConversationBuilder.jobKeys(target: String(id), part: 1, inputRev: job.inputRev, settings: old)
            try f.write { db in
                try db.execute(sql: "UPDATE job SET prompt_version=8,schema_version=3,job_key=?,generation=?,state='failed',error=?,attempts=5 WHERE id=?", arguments: [keys.key, keys.generation, code, job.id])
                try db.execute(sql: "UPDATE job_attempt SET ended_at=?,outcome='error' WHERE id=?", arguments: [f.now, prepared.attemptID])
            }
            let budget = RedoReviveBudget()
            if code == "offline" { for _ in 0..<RedoReviveBudget.maxRevivesPerConversation { budget.spend(id) } }
            XCTAssertEqual(try LocalExtractorRunner.redoSweep(database: f.database, settings: f.settings, now: f.now, budget: budget), 0,
                           "a template upgrade must not bypass a non-revivable error or an exhausted retry budget")
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job"), 1)
            XCTAssertTrue(try f.desired(id).allSatisfy { $0.state == "failed" })
        }
    }

    func testQueuedDayKeepsItsSelectionBeforeTheFirstRequestIsBuilt() throws {
        let f = try QueueFixture()
        f.now = t0 + 3_600_000
        let templates = RecapTemplateStore(database: f.database)
        try templates.save(.day, outline: "Decisions")
        let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
        try f.extract(id, extraction(items: [XItem(kind: "decision", text: "Use oak")]))
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now })
        XCTAssertEqual(try scheduler.pass(), 1, "the day; the running week waits until it is over")
        try templates.save(.day, outline: "People")
        let job = try XCTUnwrap(try f.rows("SELECT * FROM job WHERE kind='day' AND state='queued'").first.map(ProcessingQueue.Job.init))
        XCTAssertTrue(input(of: try f.prepare(job).body).contains(RecapTemplates.promptLine("Decisions")),
                      "editing Settings must not change an already queued day recap")
    }

    func testTemplateUpgradeDoesNotAutomaticallyRetryAFailedDay() throws {
        let f = try QueueFixture()
        f.now = t0 + 3_600_000
        let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
        try f.extract(id, extraction(items: [XItem(kind: "decision", text: "Use oak")]))
        let scheduler = RollupScheduler(queue: f.queue, settings: { f.settings }, now: { f.now })
        XCTAssertEqual(try scheduler.pass(), 1, "the day; the running week waits until it is over")
        let job = try XCTUnwrap(try f.rows("SELECT * FROM job WHERE kind='day'").first.map(ProcessingQueue.Job.init))
        let prepared = try f.prepare(job)
        var old = f.settings.forKind("day"); old.promptVersion = 1
        let keys = ConversationBuilder.jobKeys(kind: "day", target: job.target, part: 1, inputRev: job.inputRev, settings: old)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET prompt_version=1,job_key=?,generation=?,state='failed',error='credits',attempts=5 WHERE id=?", arguments: [keys.key, keys.generation, job.id])
            try db.execute(sql: "UPDATE job_attempt SET ended_at=?,outcome='error' WHERE id=?", arguments: [f.now, prepared.attemptID])
        }
        f.now += RollupScheduler.interval + 1
        XCTAssertEqual(try f.queue.replaceGenerations(settings: f.settings), 0)
        XCTAssertEqual(try scheduler.pass(), 0, "a formatting upgrade must not restart a failed day recap")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind='day'"), 1)
    }

    func testByteOverflowExplainsTheLimitThatWasExceeded() throws {
        let outline = "Notes: " + String(repeating: "😀", count: 127)
        XCTAssertLessThan(outline.unicodeScalars.count, 400)
        XCTAssertGreaterThan(outline.utf8.count, 512)
        do { try RecapTemplates.validate(outline: outline); XCTFail("overflow accepted") }
        catch let invalid as RecapTemplates.Invalid {
            XCTAssertTrue(invalid.message.contains("512"), "show the byte limit, not an unexceeded character limit")
        }
    }

    func testSchemaThreeReplyDecodesWithoutLayoutAndKeepsTodaysGrouping() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("We agreed. I will call Dana.", t0, t0 + 5_000)])
        let legacy = extraction(items: [XItem(kind: "promise", text: "You will call Dana"), XItem(kind: "decision", text: "Use oak")])
        XCTAssertFalse(legacy.contains("sections"))
        try f.extract(id, legacy)
        XCTAssertNil(try layout(f, id))
        let detail = try f.database.queue.read { try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        XCTAssertNil(detail.layout)
        let content = RecapSummaryContent(detail: detail, conversation: RecapConversation(id: "tpla", startMilliseconds: t0, endMilliseconds: t0 + 5_000, lines: [], conversationID: id))
        XCTAssertEqual(content.sections.map(\.title), ["Decisions", "Commitments"], "a recap without a layout keeps the SUM1 order")
        // A malformed sections value is formatting only: the recap still applies.
        let result = try ExtractionValidator().validate(Data(#"{"title":"T","gist":"G","classification":"conversation","continues_previous":false,"looks_like_two":false,"split_at_line":0,"topic_shift":false,"people":[],"threads":[],"items":[],"sections":"bad"}"#.utf8),
                                                        sourceMap: [:], people: [], threads: [], existingPeople: [])
        XCTAssertTrue(result.sections.isEmpty)
    }

    // MARK: - Cited-item mapping, missing and empty groups

    func testSectionsMapToRetainedItemsInTemplateOrderAndUnplacedItemsGoUnderKeyPoints() throws {
        let f = try QueueFixture()
        try RecapTemplateStore(database: f.database).save(.conversation, outline: "Follow-ups · Decisions · Open questions")
        let id = try f.conversation([("Nora will send the estimate. We chose shade.", t0, t0 + 5_000)])
        let items = [XItem(kind: "decision", text: "Shaded seating"),
                     XItem(kind: "promise", text: "Nora will send the estimate Friday"),
                     XItem(kind: "fact", text: "Uncited fact", chunks: ["c99"]),     // dropped by the validator
                     XItem(kind: "fact", text: "Paving takes two days")]
        try f.extract(id, templated(items: items, sections: [
            ("Decisions", [1, 1, 3, 0, 9]),          // duplicate, dropped item, out of range
            ("follow-ups", [2, 1]),                   // case folded; item 1 already placed
            ("Invented heading", [4]),                // not in the template
            ("Open questions", [])                    // nothing supports it
        ]))
        let decision = try uid(f, "Shaded seating"), promise = try uid(f, "Nora will send the estimate Friday"), fact = try uid(f, "Paving takes two days")
        let stored = try XCTUnwrap(try layout(f, id))
        XCTAssertEqual(stored.groups.map(\.heading), ["Follow-ups", "Decisions", "Key points"])
        XCTAssertEqual(stored.groups.map(\.items), [[promise], [decision], [fact]])
        let detail = try f.database.queue.read { try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        var content = RecapSummaryContent(detail: detail, conversation: RecapConversation(id: "tpla", startMilliseconds: t0, endMilliseconds: t0 + 5_000, lines: [], conversationID: id))
        XCTAssertEqual(content.sections.map(\.title), ["Follow-ups", "Decisions", "Key points"])
        XCTAssertEqual(content.sections.map { $0.points.map(\.text) }, [["Nora will send the estimate Friday"], ["Shaded seating"], ["Paving takes two days"]])
        // An owner drop empties Decisions: the heading is left out, nothing else moves.
        try f.store.drop(uid: decision)
        let after = try f.database.queue.read { try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 5_000) }
        content = RecapSummaryContent(detail: after, conversation: RecapConversation(id: "tpla", startMilliseconds: t0, endMilliseconds: t0 + 5_000, lines: [], conversationID: id))
        XCTAssertEqual(content.sections.map(\.title), ["Follow-ups", "Key points"])
    }

    func testLayoutKeepsTemplateKeyPointsAndMultiPartPositionsDoNotCollide() {
        let layout = RecapLayout.make(headings: ["Decisions", "Key points", "Follow-ups"],
                                      groups: [("Decisions", [0]), ("Follow-ups", [3]), ("Decisions", [2])],
                                      uids: ["a", nil, "c", "d", "e"])
        XCTAssertEqual(layout.groups, [.init(heading: "Decisions", items: ["a", "c"]), .init(heading: "Key points", items: ["e"]),
                                       .init(heading: "Follow-ups", items: ["d"])])
        XCTAssertEqual(RecapLayout.decode(layout.encoded()), layout)
        XCTAssertNil(RecapLayout.decode("not json"))
    }

    // MARK: - Follow-ups narration without status (day)

    func testDayPromptAllowsFollowUpsNarrationWithoutStatus() throws {
        XCTAssertTrue(RollupContract.dayPrompt.contains("Describe a follow-up the way it was said"))
        XCTAssertTrue(RollupContract.dayPrompt.contains("with no counts and no open, done or overdue status"))
        XCTAssertTrue(RollupContract.dayPrompt.contains("Write to the owner as \"you\""))
        XCTAssertFalse(RollupContract.dayPrompt.contains("Do not write a follow-ups"))
        XCTAssertTrue(ExtractionContract.prompt.contains("with no open, done, pending or overdue status"))
        XCTAssertTrue(ExtractionContract.prompt.contains("Open questions are questions explicitly raised and left unanswered"))
        let json = #"{"paragraph":"p","sections":[{"title":"Follow-ups","lines":[{"text":"Nora said she would send it Friday.","items":["i1"]}]},{"title":"Action items","lines":[{"text":"x","items":["i1"]}]}]}"#
        guard case .day(_, let kept, _) = try RollupValidator().validate(Data(json.utf8), kind: "day", sent: ["i1"]) else { return XCTFail() }
        XCTAssertEqual(kept.map(\.title), ["Follow-ups"])
    }

    // MARK: - Frozen selections

    func testConversationKeepsTheOutlineFrozenAtCreationThroughRetryAndUpgrade() throws {
        let f = try QueueFixture()
        let store = RecapTemplateStore(database: f.database)
        try store.save(.conversation, outline: "Decisions · People")
        let early = try f.conversation([("first words", t0, t0 + 5_000)])
        try store.save(.conversation, outline: "Ideas · Questions")
        let later = try f.conversation([("later words", t0 + 3_600_000, t0 + 3_605_000)])
        XCTAssertTrue(try sentInput(f, early).contains(RecapTemplates.promptLine("Decisions · People") + "\nTRANSCRIPT:"))
        XCTAssertTrue(try sentInput(f, later).contains(RecapTemplates.promptLine("Ideas · Questions")))
        // A retry resends the stored request body, which a later edit does not touch; a rebuild
        // under other settings (an upgrade) reads the same frozen outline.
        let job = try XCTUnwrap(try f.desired(early).first)
        let stored = try f.database.queue.read { try String.fetchOne($0, sql: "SELECT request_body FROM job WHERE id=?", arguments: [job.id]) }
        XCTAssertTrue(try XCTUnwrap(stored).contains("Decisions · People"))
        try store.reset(.conversation)
        XCTAssertEqual(try f.database.queue.read { try String.fetchOne($0, sql: "SELECT request_body FROM job WHERE id=?", arguments: [job.id]) }, stored)
        try f.changeSettings(model: "grok-4.8")
        XCTAssertTrue(try sentInput(f, early).contains(RecapTemplates.promptLine("Decisions · People")))
        // The local path reads the same column.
        XCTAssertEqual(try f.database.queue.read { try RecapTemplates.conversationOutline($0, id: early) }, "Decisions · People")
    }

    func testDayFreezesTheNightlyOutlineAtFirstGenerationAndRefreshesReuseIt() throws {
        let f = try QueueFixture()
        f.now = t0 + 3_600_000
        let store = RecapTemplateStore(database: f.database)
        let id = try f.conversation([("We chose oak.", t0, t0 + 5_000)])
        try f.extract(id, extraction(items: [XItem(kind: "decision", text: "Use oak")]))
        let day = try XCTUnwrap(try f.database.queue.read { try String.fetchOne($0, sql: "SELECT day FROM conversation WHERE id=?", arguments: [id]) })
        func build() throws -> String {
            try f.write { db in
                let rev = try Int64.fetchOne(db, sql: "SELECT rev FROM rollup_input WHERE scope_key=?", arguments: [day]) ?? 0
                try ExtractionJobs.queue(db, kind: "day", target: day, rev: rev, reason: "stale", settings: f.settings.forKind("day"), now: f.now)
            }
            let job = try XCTUnwrap(try f.database.queue.read { try Row.fetchOne($0, sql: "SELECT * FROM job WHERE kind='day' AND target=? AND state='queued' ORDER BY id DESC", arguments: [day]).map(ProcessingQueue.Job.init) })
            return input(of: try f.prepare(job).body)
        }
        XCTAssertTrue(try build().contains(RecapTemplates.promptLine(RecapTemplates.nightlyOutline)))
        try store.save(.day, outline: "Decisions · Follow-ups")
        // A refresh of the same day (a new revision) keeps the frozen outline.
        try f.write { try $0.execute(sql: "UPDATE job SET state='superseded',desired=0 WHERE kind='day'"); try $0.execute(sql: "UPDATE rollup_input SET rev=rev+1 WHERE scope_key=?", arguments: [day]) }
        XCTAssertTrue(try build().contains(RecapTemplates.promptLine(RecapTemplates.nightlyOutline)))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM rollup_input WHERE template_outline=?", [RecapTemplates.nightlyOutline]), 1)
    }

    // MARK: - Call counts across outline lengths

    func testCloudPartsAreTheSameForShortAndLongOutlines() throws {
        let builder = ExtractionInputBuilder(estimateTokens: { $0.utf8.count })
        let words = String(repeating: "w", count: 3_000)
        let lines = (0..<160).map { index in
            ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "00000000-0000-0000-0000-000000000001",
                                           startTime: t0 + Int64(index) * 3_000, endTime: t0 + Int64(index) * 3_000 + 2_000, text: words)
        }
        func parts(_ template: String?) throws -> [Int] {
            var context = ExtractionInputBuilder.Context(startTime: t0, endTime: t0 + 500_000, timeZone: TimeZone(secondsFromGMT: 0)!, previous: nil,
                                                         people: [], threads: [], keep: [], dropped: [], lines: lines)
            context.template = template
            return try builder.build(context, identity: .init(target: "1", inputRevision: 0, provider: "xai", model: "m", effort: "low")).map { $0.sourceMap.count }
        }
        let short = try parts("Notes"), long = try parts(String(repeating: "Heading of forty characters long ok · ", count: 5).prefix(399).description)
        XCTAssertGreaterThan(short.count, 1)
        XCTAssertEqual(short, long, "a longer outline must not add a part")
        XCTAssertEqual(try parts(RecapTemplates.conversationOutline), short)
    }

    func testLocalWindowsAndCallsAreTheSameForShortAndLongOutlines() async throws {
        let lines = (0..<40).map { index in
            ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "00000000-0000-0000-0000-000000000001",
                                           startTime: t0 + Int64(index) * 3_000, endTime: t0 + Int64(index) * 3_000 + 2_000, text: "line \(index) words words")
        }
        func calls(_ template: String) async throws -> (windows: Int, summaries: Int) {
            let input = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 200_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines, template: template)
            let windows = Box(0), summaries = Box(0)
            // Content-dependent counts: only the reserved allowance, never the outline, enters the budget.
            let session = P7FakeSession(contextSize: 900, tokens: { $0.utf8.count / 3 + 1 }, windowReply: { prompt in
                windows.value += 1
                XCTAssertTrue(prompt.contains(RecapTemplates.promptLine(template)))
                return LocalWindowReply(title: "T", gist: "G", items: [])
            })
            session.summaryReply = { prompt in
                summaries.value += 1
                XCTAssertTrue(prompt.contains(RecapTemplates.promptLine(template)))
                return LocalSummaryReply(title: "T", gist: "G")
            }
            _ = try await LocalWindowing().run(input, session: session)
            return (windows.value, summaries.value)
        }
        let short = try await calls("Notes")
        let long = try await calls(String(repeating: "x", count: 400))
        XCTAssertGreaterThan(short.windows, 1)
        XCTAssertEqual(short.windows, long.windows)
        XCTAssertEqual(short.summaries, long.summaries)
    }

    func testLocalSectionsMergeAcrossWindowsByPosition() async throws {
        let lines = (0..<2).map { index in
            ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "00000000-0000-0000-0000-000000000001",
                                           startTime: t0 + Int64(index) * 3_000, endTime: t0 + Int64(index) * 3_000 + 2_000, text: "line \(index)")
        }
        let input = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 10_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines, template: "Decisions · Key points")
        func item(_ text: String, _ kind: String, _ chunk: String) -> LocalWindowReply.Item {
            .init(evidence: "e", kind: kind, text: text, direction: kind == "promise" ? "owed_to_me" : "none", dueDate: "", chunks: [chunk], confidence: "high")
        }
        // This fixture used to fit both lines in one window, so it never tested the merge.
        let session = P7FakeSession(contextSize: 40, windowReply: { prompt in
            let chunk = prompt.contains("[c2 ") ? "c2" : "c1"
            return LocalWindowReply(title: "T", gist: "G", items: [item("Fact", "fact", chunk), item("Choice " + chunk, "decision", chunk), item("Bad", "nope", chunk)],
                             sections: [.init(heading: "Decisions", items: [2, 3, 2, 7]), .init(heading: "", items: [1])])
        })
        let output = try await LocalWindowing().run(input, session: session)
        XCTAssertEqual(session.windowPrompts.count, 2)
        XCTAssertEqual(session.summaryPrompts.count, 1)
        XCTAssertEqual(output?.items.map(\.text), ["Fact", "Choice c1", "Choice c2"])
        XCTAssertEqual(output?.items.map { $0.sources.first?.startTime }, [t0, t0, t0 + 3_000])
        XCTAssertEqual(output?.sections, [.init(heading: "Decisions", items: [1, 2])], "one heading across windows is one section")
    }
}

// MARK: - Forget and Delete

final class TPLAForgetTests: ForgetTestCase {
    func testForgetAndDeleteRemoveTheLayoutWithTheRecap() async throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("alpha one", at(0), at(5)), ("alpha two", at(5), at(10))])
        var object = try JSONSerialization.jsonObject(with: Data(extraction(items: [XItem(kind: "decision", text: "an item")]).utf8)) as! [String: Any]
        object["sections"] = [["heading": "Decisions", "items": [1]]]
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE layout IS NOT NULL"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE template_outline IS NOT NULL"), 1)
        _ = try await f.forget(at(0), at(10))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE layout IS NOT NULL"), 0, "Forget removes the layout with the recap")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation"), 0, "and the frozen template with its conversation")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_template"), 2, "shared templates remain")
    }
}

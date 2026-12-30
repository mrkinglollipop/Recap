import XCTest
import GRDB
@testable import Recap

final class TPLBTests: XCTestCase {
    private func rule(_ uid: String, moment: RuleMoment = .while) -> RecordingRule {
        RecordingRule(trigger: .init(thing: .carPlay, moment: moment), actions: [.recapTemplate(uid)])
    }
    private func snapshot(_ f: QueueFixture, _ id: Int64) throws -> [String] {
        try f.database.queue.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT template_name,template_outline FROM conversation WHERE id=?", arguments: [id]))
            return [row["template_name"], row["template_outline"]]
        }
    }
    private func rules() -> RecordingRuleStore {
        RecordingRuleStore(defaults: UserDefaults(suiteName: "tplb-" + UUID().uuidString)!)
    }

    func testOldRuleJSONAndNewActionRoundTrip() throws {
        let old = Data(#"[{"id":"00000000-0000-0000-0000-000000000001","enabled":true,"trigger":{"thing":{"carPlay":{}},"moment":"while"},"conditions":[],"actions":[{"keepPrivate":{}},{"transcribeWith":{"_0":"apple"}}]}]"#.utf8)
        let decoded = try JSONDecoder().decode([RecordingRule].self, from: old)
        XCTAssertEqual(decoded[0].actions, [.keepPrivate(.noCloudAI), .transcribeWith("apple")])
        let updated = rule("meetings")
        XCTAssertEqual(try JSONDecoder().decode(RecordingRule.self, from: JSONEncoder().encode(updated)), updated)
    }

    func testNamedCRUDValidationDefaultsAndNoRegeneration() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database), rules = rules()
        let id = try f.conversation([("Keep this recap", t0, t0 + 1_000)])
        let frozen = try snapshot(f, id), jobs = try f.count("SELECT COUNT(*) FROM job")
        let before = try f.count("SELECT value FROM change_seq")
        let named = try store.create(name: "Meetings", outline: "People · Decisions")
        XCTAssertGreaterThan(try f.count("SELECT value FROM change_seq"), before)
        try store.save(uid: named.uid, name: "Reviews", outline: "Decisions")
        XCTAssertEqual(try store.all().last?.name, "Reviews")
        XCTAssertThrowsError(try store.create(name: "", outline: "People"))
        XCTAssertThrowsError(try store.create(name: String(repeating: "n", count: 41), outline: "People"))
        XCTAssertThrowsError(try store.save(uid: named.uid, name: "Reviews", outline: String(repeating: "x", count: 401)))
        XCTAssertThrowsError(try store.save(uid: "stale", name: "Missing", outline: "People"))
        XCTAssertThrowsError(try store.delete(uid: RecapTemplates.uid(.conversation), rules: rules))
        XCTAssertThrowsError(try store.save(uid: RecapTemplates.uid(.day), name: "Renamed", outline: "People"))
        try store.delete(uid: named.uid, rules: rules)
        XCTAssertEqual(try store.all().count, 2)
        XCTAssertEqual(try snapshot(f, id), frozen)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job"), jobs)
    }

    func testOverlapReorderAndFirstSpeechNotWholeConversation() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database)
        let a = try store.create(name: "Meetings", outline: "Decisions · People")
        let b = try store.create(name: "Dictation", outline: "Ideas · Questions")
        let high = rule(a.uid), low = rule(b.uid), intervals = RuleProcessingIntervals(database: f.database)
        var previous: [String: Bool] = [:]
        func evaluate(_ time: Int64, _ ordered: [RecordingRule], on: Bool = true) throws {
            try intervals.evaluate(engine: .init(rules: ordered, signals: [.carPlay: on]), at: UInt64(time), previous: &previous)
        }
        try evaluate(t0, [high,low])
        let first = try f.conversation([("First retained speech", t0+1_000, t0+2_000)])
        XCTAssertEqual(try snapshot(f, first), [a.name,a.outline])
        // Reorder changes future selection even for already-active When rules.
        try evaluate(t0+3_000, [low,high])
        try f.chunk("Same conversation after the reorder", t0+4_000, t0+5_000)
        try f.builder.drain()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE state!='merged'"), 1)
        XCTAssertEqual(try snapshot(f, first), [a.name,a.outline])
        let second = try f.conversation([("New conversation", t0+900_000, t0+901_000)])
        XCTAssertEqual(try snapshot(f, second), [b.name,b.outline])
        try evaluate(t0+902_000, [low,high], on: false)
        let third = try f.conversation([("Outside both rules", t0+1_800_000, t0+1_801_000)])
        XCTAssertEqual(try snapshot(f, third).last, RecapTemplates.conversationOutline)
        // A rule that begins only after first speech must not style the conversation.
        try evaluate(t0+1_802_000, [high])
        try f.chunk("Rule begins during this conversation", t0+1_803_000, t0+1_804_000)
        try f.builder.drain()
        XCTAssertEqual(try snapshot(f, third).last, RecapTemplates.conversationOutline)
    }

    func testHalfOpenFirstSpeechBoundaryAndDisabledRuleExpiry() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database:f.database)
        let named = try store.create(name:"Meetings",outline:"People")
        let intervals = RuleProcessingIntervals(database:f.database)
        var previous: [String:Bool] = [:]
        let active = rule(named.uid)
        try intervals.evaluate(engine:.init(rules:[active],signals:[.carPlay:true]),at:UInt64(t0),previous:&previous)
        var disabled = active; disabled.enabled = false
        try intervals.evaluate(engine:.init(rules:[disabled],signals:[.carPlay:true]),at:UInt64(t0+1_000),previous:&previous)
        // Direct inserts isolate the first-speech timestamp from the builder's grouping rules.
        try f.database.queue.write { db in
            for (start, expected) in [(t0-1,RecapTemplates.conversationOutline),(t0,named.outline),(t0+999,named.outline),(t0+1_000,RecapTemplates.conversationOutline)] {
                try db.execute(sql:"INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-14','closed')",arguments:[start,start])
                XCTAssertEqual(try RecapTemplates.conversationOutline(db,id:db.lastInsertedRowID),expected)
            }
        }
    }

    func testWhenStartsEndsExpiryAndReorder() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database)
        let a = try store.create(name: "Meetings", outline: "Decisions")
        let b = try store.create(name: "Dictation", outline: "Ideas")
        let intervals = RuleProcessingIntervals(database: f.database)
        var previous: [String: Bool] = [:]
        var start = rule(a.uid, moment: .starts), other = rule(b.uid, moment: .starts)
        func evaluate(_ time: Int64, on: Bool, _ list: [RecordingRule]) throws {
            try intervals.evaluate(engine: .init(rules: list, signals: [.carPlay: on]), at: UInt64(time), previous: &previous)
        }
        try evaluate(t0, on: false, [start,other]); try evaluate(t0+100, on: true, [start,other])
        try evaluate(t0+200, on: true, [other,start])
        let id = try f.conversation([("Reordered When rule", t0+300, t0+400)])
        XCTAssertEqual(try snapshot(f,id).last,b.outline)
        try evaluate(t0+500, on: false, [other,start])
        start.trigger.moment = .ends
        try evaluate(t0+600, on: true, [start]); try evaluate(t0+700, on: false, [start])
        let endID = try f.conversation([("After When ends", t0+900_000, t0+901_000)])
        XCTAssertEqual(try snapshot(f,endID).last,a.outline)
        // Builder close expires an Ends action through RUL's existing conversation-end path.
        let after = try f.conversation([("After expiration", t0+1_800_000, t0+1_801_000)])
        XCTAssertEqual(try snapshot(f,after).last,RecapTemplates.conversationOutline)
    }

    func testDeletedTemplateClearsRulesAndFallsBackWithoutTouchingSnapshots() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database), rules = rules()
        let named = try store.create(name: "Meetings", outline: "People")
        var r = rule(named.uid); r.actions += [.bookmark]; rules.save(r)
        var previous: [String: Bool] = [:]
        try RuleProcessingIntervals(database: f.database).evaluate(engine: .init(rules: [r], signals: [.carPlay:true]), at: UInt64(t0), previous: &previous)
        let first = try f.conversation([("First conversation",t0+100,t0+200)])
        try store.delete(uid: named.uid, rules: rules)
        XCTAssertEqual(rules.rules.first?.actions,[.recapTemplate(""),.bookmark])
        XCTAssertEqual(try snapshot(f,first),[named.name,named.outline])
        let next = try f.conversation([("Deleted reference in historical interval",t0+900_000,t0+901_000)])
        XCTAssertEqual(try snapshot(f,next).last,RecapTemplates.conversationOutline)
        XCTAssertEqual(try store.template(.day).outline,RecapTemplates.nightlyOutline)
    }

    /// Audit: "Rules using it will use the conversation default." A rule whose only action was the deleted
    /// template must stay a complete, saveable rule that shows the default, not an empty rule.
    func testDeletingTemplateLeavesSoleActionRuleOnConversationDefault() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database), rules = rules()
        let named = try store.create(name: "Meetings", outline: "People")
        let only = rule(named.uid); rules.save(only)
        try store.delete(uid: named.uid, rules: rules)
        let after = try XCTUnwrap(rules.rules.first { $0.id == only.id })
        XCTAssertEqual(after.actions, [.recapTemplate("")])
    }

    func testDefaultChoiceDoesNotMaskLowerOverrideAndNightlyIsIsolated() throws {
        let f = try QueueFixture(), store = RecapTemplateStore(database: f.database)
        let named = try store.create(name: "Meetings", outline: "People")
        var previous: [String: Bool] = [:]
        try RuleProcessingIntervals(database: f.database).evaluate(engine: .init(rules: [rule(""),rule(named.uid)], signals: [.carPlay:true]), at: UInt64(t0), previous: &previous)
        let id = try f.conversation([("Named override",t0+100,t0+200)])
        XCTAssertEqual(try snapshot(f,id).last,named.outline)
        let day = try XCTUnwrap(f.store.conversations().first?.day)
        let nightly = try f.database.queue.write { try RecapTemplates.dayOutline($0,key:day) }
        XCTAssertEqual(nightly,RecapTemplates.nightlyOutline)
        try store.save(.conversation,outline:"Questions")
        try store.save(uid:named.uid,name:"Renamed",outline:"Decisions")
        XCTAssertEqual(try snapshot(f,id),[named.name,named.outline])
        let prepared = try f.prepare(XCTUnwrap(f.jobs(id).first))
        XCTAssertTrue(input(of:prepared.body).contains(RecapTemplates.promptLine(named.outline)))
    }

    func testMigrationPreservesOldIntervalsAndExistingConversationSelection() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("tplb-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["","-wal","-shm"] { try? FileManager.default.removeItem(atPath:path+suffix) } }
        let old = try RecapDatabase(path:path,stopAfter:"tpla-recap-templates")
        try old.queue.write { db in
            try db.execute(sql:"INSERT INTO rule_processing_interval(rule_id,start_time,transcriber,priority) VALUES('old',0,'apple',0)")
            try db.execute(sql:"INSERT INTO conversation(start_time,end_time,day,state) VALUES(1,2,'2026-11-14','closed')")
        }
        try old.queue.close()
        let upgraded = try RecapDatabase(path:path)
        try upgraded.queue.read { db in
            XCTAssertEqual(try RuleProcessingIntervals.policy(db,start:1,end:1).transcriber,"apple")
            XCTAssertEqual(try String.fetchOne(db,sql:"SELECT template_outline FROM conversation"),RecapTemplates.conversationOutline)
            XCTAssertEqual(try Int.fetchOne(db,sql:"SELECT COUNT(*) FROM rule_processing_interval"),1)
        }
    }

    func testSnapshotDatabaseRestoreKeepsNamedTemplatesAndFrozenSelection() throws {
        let f = try QueueFixture(onDisk:true), store = RecapTemplateStore(database:f.database)
        let named = try store.create(name:"Meetings",outline:"People")
        var previous: [String: Bool] = [:]
        try RuleProcessingIntervals(database:f.database).evaluate(engine:.init(rules:[rule(named.uid)],signals:[.carPlay:true]),at:UInt64(t0),previous:&previous)
        let id = try f.conversation([("Snapshot conversation",t0+100,t0+200)])
        let restored = try RecapDatabase(path:":memory:")
        try f.database.queue.backup(to:restored.queue)
        XCTAssertEqual(try RecapTemplateStore(database:restored).all().last,named)
        XCTAssertEqual(try restored.queue.read { try RecapTemplates.conversationOutline($0,id:id) },named.outline)
    }

    @MainActor func testRuleToLocalRecapPassUsesSelectedLayoutAndCitations() async throws {
        let f = try QueueFixture(); f.now = t0+300_000
        let named = try RecapTemplateStore(database:f.database).create(name:"Meetings",outline:"Decisions · People")
        var previous: [String: Bool] = [:]
        try RuleProcessingIntervals(database:f.database).evaluate(engine:.init(rules:[rule(named.uid)],signals:[.carPlay:true]),at:UInt64(t0),previous:&previous)
        let id = try f.conversation([("A conversation long enough for local extraction",t0+100,t0+5_000)])
        let fake = P7FakeExtractor { input in
            var output = P7FakeExtractor.standard(input)
            output.sections = [.init(heading:"People",items:[0])]
            return output
        }
        let runner = LocalExtractorRunner(store:f.store,extractors:[fake],pauses:f.pauses,isActive:{true},isOnDeviceOnly:{true},now:{f.now})
        let applied = await runner.pass()
        XCTAssertEqual(applied,1)
        XCTAssertEqual(fake.inputs.count,1)
        XCTAssertEqual(fake.inputs.first?.template,named.outline)
        XCTAssertEqual(try snapshot(f,id),[named.name,named.outline])
        let detail = try await f.database.queue.read { try f.store.recapDetail($0,conversationID:id,importID:nil,startTime:t0+100,endTime:t0+5_000) }
        XCTAssertFalse(detail.items.isEmpty)
        XCTAssertTrue(detail.items.allSatisfy { !$0.sources.isEmpty })
        XCTAssertEqual(detail.layout?.groups.map(\.heading),["People"])
    }
}

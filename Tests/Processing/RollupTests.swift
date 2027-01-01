import XCTest
import GRDB
import UIKit
import CryptoKit
@testable import Recap

/// Slice P8: rollups and their due times. Every test names the failure it catches. No test
/// reaches the network: sends go to `FakeProcessingHTTP`; the key is `TestProviderSecrets` only.
/// The store's zone is UTC (`QueueFixture`), so 21:00 local is 21:00Z.

private let dayKey = "2026-11-11"           // a Wednesday
private let weekKey = "2026-W46"            // 2026-11-09 to 2026-11-15
private let minute: Int64 = 60_000
private let dayDue: Int64 = 1_794_430_800_000   // 2026-11-11 21:00 UTC
private let weekDue: Int64 = 1_794_787_200_000  // 2026-11-16 00:00 UTC: the week is over (the Monday after)

private final class FakeRefresh: ProcessingRefreshScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var submitted: [Date] = []
    private var cancelled = 0
    var submits: [Date] { lock.lock(); defer { lock.unlock() }; return submitted }
    var cancels: Int { lock.lock(); defer { lock.unlock() }; return cancelled }
    func submit(earliest: Date) { lock.lock(); submitted.append(earliest); lock.unlock() }
    func cancel() { lock.lock(); cancelled += 1; lock.unlock() }
}

private struct ItemSpec {
    var kind = "fact"; var text: String; var chunks = ["c1"]; var person = ""; var thread = ""; var due = ""
}
private func extractionJSON(title: String, gist: String = "", people: [(String, String)] = [], threads: [(String, String)] = [],
                            items: [ItemSpec]) -> String {
    let object: [String: Any] = [
        "title": title, "gist": gist, "ambient": false, "continues_previous": false, "looks_like_two": false,
        "people": people.map { ["ref": $0.0, "name": $0.1] }, "threads": threads.map { ["ref": $0.0, "title": $0.1] },
        "items": items.map { ["evidence": "quoted", "kind": $0.kind, "text": $0.text, "direction": $0.kind == "promise" ? "i_owe" : "none", "person_ref": $0.person,
                              "due_date": $0.due, "thread_ref": $0.thread, "chunks": $0.chunks, "confidence": "high", "same_as": ""] }]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
private func dayJSON(_ sections: [(String, [(String, [String])])]) -> String { dayJSON("A day of deck work.", sections) }
private func dayJSON(_ paragraph: String, _ sections: [(String, [(String, [String])])]) -> String {
    let object: [String: Any] = ["paragraph": paragraph,
                                 "sections": sections.map { ["title": $0.0, "lines": $0.1.map { ["text": $0.0, "items": $0.1] }] }]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
private func weekJSON(_ themes: [(String, [String])]) -> String { weekJSON("A week of deck work.", themes) }
private func weekJSON(_ summary: String, _ themes: [(String, [String])]) -> String {
    let object: [String: Any] = ["summary": summary, "themes": themes.map { ["text": $0.0, "items": $0.1] }]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
private func simpleDay(_ refs: [String]) -> String { dayJSON([("Deck", [("Footings came up.", refs)])]) }
private func body(_ data: Data) -> [String: Any] { try! JSONSerialization.jsonObject(with: data) as! [String: Any] }

/// A `QueueFixture` with a rollup scheduler, a fake refresh and P18's hook recorded.
private final class Kit {
    let f: QueueFixture
    let refresh = FakeRefresh()
    let persisted: Box<ConversationBuilder.JobSettings>
    var hooks: [String] = []

    init(onDisk: Bool = false) throws {
        f = try QueueFixture(onDisk: onDisk)
        f.now = t0 + 60 * minute  // 15:02 UTC, before the day's 21:00
        persisted = Box(f.settings)
        wire()
    }
    func wire() { f.queue.onDayDue = { [unowned self] in self.hooks.append($0) } }
    func reopen() throws { try f.reopen(); wire() }
    func scheduler() -> RollupScheduler {
        let persisted = self.persisted
        return RollupScheduler(queue: f.queue, settings: { persisted.value }, now: { [unowned self] in self.f.now }, refresher: refresh)
    }
    /// Day cadence tests count day requests only, whatever the pass does for the week.
    /// Tests of the whole scheduler/week count call `scheduler().pass()` directly.
    @discardableResult func pass() throws -> Int {
        let before = Set(try f.rows("SELECT id FROM job WHERE kind='day' AND desired=1 AND state='queued'").map { $0["id"] as Int64 })
        _ = try scheduler().pass()
        let after = Set(try f.rows("SELECT id FROM job WHERE kind='day' AND desired=1 AND state='queued'").map { $0["id"] as Int64 })
        return after.subtracting(before).count
    }
    func transport(_ http: FakeProcessingHTTP, onDevice: Flag = Flag(), maxLive: Int = 4, withScheduler: Bool = true) -> ProcessingTransport {
        let persisted = self.persisted
        return ProcessingTransport(queue: f.queue, http: http, keys: FakeKeys(), pauses: f.pauses, isOnDeviceOnly: { onDevice.value },
                                   maxLive: maxLive, settings: { persisted.value }, scheduler: withScheduler ? scheduler() : nil, now: { [unowned self] in self.f.now })
    }
    func jobs(_ kind: String, _ key: String) throws -> [ProcessingQueue.Job] {
        try f.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE kind=? AND target=? ORDER BY id", arguments: [kind, key]).map(ProcessingQueue.Job.init) }
    }
    func latest(_ kind: String = "day", _ key: String = dayKey) throws -> ProcessingQueue.Job { try XCTUnwrap(try jobs(kind, key).last) }
    @discardableResult
    func extracted(_ lines: [(String, Int64, Int64)], _ json: String) throws -> Int64 {
        let conversation = try f.conversation(lines)
        try f.extract(conversation, json)
        return conversation
    }
    func itemID(_ text: String) throws -> Int64 { try XCTUnwrap(try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM item WHERE text=?", arguments: [text]) }) }
    func ref(_ text: String) throws -> String { "i\(try itemID(text))" }
    func uid(_ text: String) throws -> String { try XCTUnwrap(try f.database.queue.read { try String.fetchOne($0, sql: "SELECT uid FROM item WHERE text=?", arguments: [text]) }) }
    func edit(_ text: String, due: String = "") throws {
        try f.store.edit(uid: try uid(text), changes: .init(kind: "fact", text: text, evidence: "", direction: "none", personID: nil, threadID: nil, dueDate: due))
    }
    func changeGist() throws {
        try f.write { try $0.execute(sql: "UPDATE summary SET body=json_set(body,'$.gist',?) WHERE scope='conversation'", arguments: ["Changed gist at \(f.now)"]) }
    }
    /// Prepares the newest queued job of the scope, answers it with `text` and applies.
    @discardableResult
    func send(_ text: String, kind: String = "day", key: String = dayKey, status: String = "completed") throws -> ProcessingQueue.Receipt {
        let job = try XCTUnwrap(try jobs(kind, key).last { $0.state == "queued" && $0.desired }, "a queued \(kind) job")
        let prepared = try f.prepare(job)
        let receipt = try f.respond(prepared, text, status: status)
        try f.queue.applyReady()
        return receipt
    }
    func scope(_ key: String = dayKey) throws -> (rev: Int64, due: Int64?) {
        try f.database.queue.read { db in
            let row = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT rev,due_at FROM rollup_input WHERE scope_key=?", arguments: [key]))
            return (row["rev"], row["due_at"])
        }
    }
    func summaryRev(_ kind: String = "day", _ key: String = dayKey) throws -> Int64? {
        try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT input_rev FROM summary WHERE scope=? AND scope_key=?", arguments: [kind, key]) }
    }
    func totalChanges() throws -> Int { try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT total_changes()")! } }
    func attempts(_ kind: String = "day", _ key: String = dayKey) throws -> Int {
        try f.count("SELECT count(*) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.kind=? AND j.target=?", [kind, key])
    }
}

final class RollupTests: XCTestCase {
    private let footings: [(String, Int64, Int64)] = [("we need new footings", t0, t0 + 5_000), ("I will send the photos", t0 + 10_000, t0 + 15_000)]
    private let one = extractionJSON(title: "Deck footing plan", gist: "Dan and I agreed on footings", items: [ItemSpec(text: "Footings need 4 inches")])

    func testPersonalDaySummaryUsesItsOwnWireAndAppliesThroughTheRollupValidator() async throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let defaults = try AccountSettings(database: kit.f.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com/proxy"),
                               model: .init(id: "fixture", context: 32768), key: nil)
        let settings = ConversationBuilder.JobSettings.current(defaults: defaults)
        let rev = try kit.scope().rev
        try kit.f.write { db in
            try ExtractionJobs.queue(db, kind: "day", target: dayKey, rev: rev, reason: "stale",
                                     settings: settings.forKind("day"), now: kit.f.now, route: "live")
        }
        let cloud = FakeProcessingHTTP { _, _ in
            XCTFail("The selected personal model owns this summary")
            return (Data(), 500, [:])
        }
        let item = try kit.ref("Footings need 4 inches")
        let client = OwnModelClient { request, _, _ in
            XCTAssertEqual(request.url?.host(), "desk.example.com")
            let body = try XCTUnwrap(request.httpBody)
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Deck footing plan"))
            return (200, try JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["content": simpleDay([item])], "finish_reason": "stop"]]
            ]))
        }
        let transport = ProcessingTransport(queue: kit.f.queue, http: cloud, keys: FakeKeys(), pauses: kit.f.pauses,
                                            isOnDeviceOnly: { false }, now: { kit.f.now }, defaults: defaults,
                                            ownModel: selection, ownModelClient: client)
        try await transport.launch()
        XCTAssertEqual(try kit.latest().state, "done")
        XCTAssertEqual(try kit.summaryRev(), rev)
        XCTAssertEqual(try kit.f.count("SELECT COUNT(*) FROM run WHERE provider='own_model' AND kind='day'"), 1)
        XCTAssertTrue(cloud.uploads.isEmpty)
    }

    /// The golden fixture: A (title, gist, Dan, the Deck topic; a confirmed follow-up with a said
    /// date a week later, a fact, a dropped decision, and a held repeat), B (items, summary
    /// cleared, R58) and C (ambient).
    private func goldenKit() throws -> Kit {
        let kit = try Kit()
        try kit.extracted(footings, extractionJSON(title: "Deck footing plan", gist: "Dan and I agreed on \"new\" footings",
                                                     people: [("np1", "Dan")], threads: [("nt1", "Deck rebuild")], items: [
            ItemSpec(kind: "promise", text: "Send Dan the footing photos by Friday", chunks: ["c2"], person: "np1", thread: "nt1", due: "2026-11-18"),
            ItemSpec(text: "Footings need 4 inches"),
            ItemSpec(kind: "decision", text: "Use poured concrete")]))
        try kit.f.store.confirm(uid: try kit.uid("Send Dan the footing photos by Friday"))
        try kit.f.store.drop(uid: try kit.uid("Use poured concrete"))
        let b = try kit.extracted([("the club shift moved", t0 + 600_000, t0 + 605_000)],
                                  extractionJSON(title: "Club schedule", gist: "Shift moved", items: [ItemSpec(text: "Club shift moves to Thursday")]))
        try kit.f.write { try $0.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(b)]) }
        let c = try kit.extracted([("the tv says rain", t0 + 1_200_000, t0 + 1_205_000)], extractionJSON(title: "TV", gist: "Weather", items: [ItemSpec(text: "TV says rain")]))
        let fact = try kit.itemID("Footings need 4 inches")
        try kit.f.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [c])
            try db.execute(sql: """
                INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,dup_of)
                SELECT 'held-repeat',conversation_id,run_id,'fact','Footings need four inches','high',id FROM item WHERE id=?
                """, arguments: [fact])
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) SELECT id,1,?,?,'we need new footings' FROM item WHERE uid='held-repeat'",
                           arguments: [t0, t0 + 5_000])
        }
        return kit
    }

    // MARK: - Row P8's test column

    /// Catches: a status, done, open or due field in the day input, a said date (`due_date`)
    /// carried in it, a dropped, held-repeat or ambient item sent, or a change to the line format.
    /// ULB1: each item line carries its conversation's start time (B, with no summary, still has its own).
    func testDeletionStopsNewSendsBeforeWaitingOnTheLocalExtractor() async throws {
        let f = try QueueFixture(onDisk: true)
        _ = try f.conversation([("A job that must not be submitted", t0, t0 + 5_000)])
        let gate = P7Gate(), waiting = Flag()
        defer { gate.open() }
        let http = FakeProcessingHTTP { _, _ in throw URLError(.networkConnectionLost) }
        let transport = ProcessingTransport(queue: f.queue, http: http, keys: FakeKeys(), pauses: f.pauses,
                                            isOnDeviceOnly: { false }, now: { f.now })
        let stopping = Task {
            await transport.stopForAccountDeletion {
                waiting.value = true
                await gate.wait()
            }
        }
        await p7WaitUntil("extractor shutdown held") { waiting.value }
        try await transport.run()
        await transport.networkSatisfied()
        await transport.reconcileServerFirstRecaps()
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertTrue(http.probes.isEmpty)
        gate.open()
        await stopping.value
        try f.database.queue.close()
    }

    func testGoldenDayInputHasNoStatusOrSaidDateField() throws {
        let kit = try goldenKit()
        XCTAssertEqual(try kit.pass(), 1)
        let prepared = try kit.f.prepare(try kit.latest())
        let promise = try kit.ref("Send Dan the footing photos by Friday"), fact = try kit.ref("Footings need 4 inches")
        let club = try kit.ref("Club shift moves to Thursday")
        let golden = """
            DAY Wed 2026-11-11
            TEMPLATE (the owner's recap headings in order; formatting only, never evidence): Highlights · Decisions · People
            ITEMS:
            \(promise) promise "Send Dan the footing photos by Friday" person "Dan" topic "Deck rebuild" conversation 2:02 PM "Deck footing plan" owner confirmed
            \(fact) fact "Footings need 4 inches" person "" topic "" conversation 2:02 PM "Deck footing plan" owner none
            \(club) fact "Club shift moves to Thursday" person "" topic "" conversation 2:12 PM "" owner none
            CONVERSATIONS:
            2:02 PM-2:02 PM "Deck footing plan" notes "Dan and I agreed on \\"new\\" footings"
            """
        let sent = input(of: prepared.body)
        XCTAssertEqual(sent, golden)
        for banned in ["2026-11-18", "status", "due", " done", " open", "needs", "poured concrete", "four inches", "TV says rain"] {
            XCTAssertFalse(sent.contains(banned), banned)
        }
        XCTAssertEqual(try kit.latest().sourceMap, "[\"\(promise)\",\"\(fact)\",\"\(club)\"]", "the refs sent, for apply")
        let request = body(prepared.body)
        XCTAssertEqual(((request["text"] as? [String: Any])?["format"] as? [String: Any])?["name"] as? String, "recap_day_v2")
        XCTAssertEqual(request["max_output_tokens"] as? Int, 4000)
        XCTAssertEqual((request["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        // PPL5 (#112) bumped the day prompt to 3; the cache key follows RollupContract's versions.
        XCTAssertEqual(request["prompt_cache_key"] as? String, "recap-day-p\(RollupContract.promptVersion)-s\(RollupContract.schemaVersion)")
        XCTAssertEqual(request["prompt_cache_key"] as? String, "recap-day-p7-s2") // SRC1: day item lines may say whose voice
        XCTAssertEqual(request["instructions"] as? String, RollupContract.dayPrompt)
    }

    /// ULB1. Catches: a day item line without its conversation's start time, a time in UTC instead of
    /// the day's zone, or a plan that changed later in the day no longer telling which came later.
    func testDayItemLinesCarryTheirConversationsLocalStartTime() {
        let zone = TimeZone(identifier: "America/New_York")!
        let morning: Int64 = 1_795_353_600_000 // 2026-11-22 8:20 AM New York
        let afternoon: Int64 = morning + 25_440_000 // 3:24 PM New York
        func item(_ id: Int64, _ text: String, conversation: Int64, title: String, start: Int64) -> RollupInputBuilder.ItemLine {
            .init(id: id, kind: "fact", text: text, personID: nil, person: "", threadID: nil, thread: "", conversationID: conversation,
                  conversationTitle: title, conversationStart: start, ownerState: "none", runID: 1, sources: [])
        }
        let items = [item(1, "Working Wednesday and Friday", conversation: 10, title: "Morning plans", start: morning),
                     item(2, "Working Thursday instead of Wednesday", conversation: 11, title: "Schedule change", start: afternoon)]
        let notes = [RollupInputBuilder.ConversationNote(id: 10, startTime: morning, endTime: morning + 60_000, day: "2026-11-22", title: "Morning plans", gist: "", runID: 1),
                     RollupInputBuilder.ConversationNote(id: 11, startTime: afternoon, endTime: afternoon + 60_000, day: "2026-11-22", title: "Schedule change", gist: "", runID: 1)]
        let day = RollupInputBuilder().render(.init(kind: "day", key: "2026-11-22", days: ["2026-11-22"], items: items, conversations: notes), timeZone: zone)
        XCTAssertTrue(day.contains("i1 fact \"Working Wednesday and Friday\" person \"\" topic \"\" conversation 8:20 AM \"Morning plans\" owner none"), day)
        XCTAssertTrue(day.contains("i2 fact \"Working Thursday instead of Wednesday\" person \"\" topic \"\" conversation 3:24 PM \"Schedule change\" owner none"), day)
        XCTAssertTrue(day.contains("\n3:24 PM-3:25 PM \"Schedule change\" notes \"\""), "the same clock as the CONVERSATIONS lines")
        let week = RollupInputBuilder().render(.init(kind: "week", key: "2026-W47", days: ["2026-11-22"], items: items, conversations: notes), timeZone: zone)
        XCTAssertTrue(week.contains("i1 fact \"Working Wednesday and Friday\" person \"\" topic \"\" conversation \"Morning plans\" owner none"), "the week's item line is unchanged")
    }

    /// SRC1. Catches: a day crediting the owner with an unidentified or unsure voice (an auto match below
    /// `VoiceLabels.sureAt`, or spans that disagree), an assistant's report not marked as one, a hedged item or a
    /// low-confidence item not marked, a tag on an undiarized item, or any tag reaching the week.
    func testDayItemLinesSayWhoseVoiceAndHedges() throws {
        let kit = try Kit()
        let lines: [(String, Int64, Int64)] = [("I'll book the vet", t0, t0 + 5_000), ("Dana picks up the kids", t0 + 10_000, t0 + 15_000),
                                               ("the rent goes up", t0 + 20_000, t0 + 25_000), ("markets closed higher", t0 + 30_000, t0 + 35_000),
                                               ("maybe we go Sunday", t0 + 40_000, t0 + 45_000), ("the van is fixed", t0 + 50_000, t0 + 55_000)]
        try kit.extracted(lines, extractionJSON(title: "Morning", items: [
            ItemSpec(kind: "promise", text: "Book the vet", chunks: ["c1"]), ItemSpec(text: "Dana picks up the kids", chunks: ["c2"]),
            ItemSpec(text: "Rent goes up", chunks: ["c3"]), ItemSpec(text: "Markets closed higher", chunks: ["c4"]),
            ItemSpec(kind: "decision", text: "Maybe go Sunday", chunks: ["c5"]), ItemSpec(text: "Van is fixed", chunks: ["c6", "c2"])]))
        try kit.f.write { db in
            let me = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1"))
            try db.execute(sql: "INSERT INTO person(name) VALUES('Dana')")
            let dana = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_profile(id,kind,reason,created_at,updated_at) VALUES(98,'non_person','voice_assistant',0,0)")
            func turn(_ at: Int64, person: Int64?, _ assignment: String, _ confidence: Double?, confirmed: Bool = false, suppressed: Int64? = nil) throws {
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence,owner_confirmed,suppressed_profile_id,suppression_owned)
                    VALUES(1,?,?,?,'S1',?,?,?,?,?,?)
                    """, arguments: [at, at + 5_000, t0, person, assignment, confidence, confirmed, suppressed, suppressed != nil])
            }
            try turn(t0, person: me, "owner", 1, confirmed: true)            // the owner's tagged voice
            try turn(t0 + 10_000, person: dana, "auto", 0.9)                 // a sure match
            try turn(t0 + 20_000, person: dana, "auto", 0.6)                 // an unsure match, "Dana?"
            try turn(t0 + 30_000, person: nil, "none", nil, suppressed: 98)  // set aside as a voice assistant
            try turn(t0 + 50_000, person: me, "owner", 1, confirmed: true)  // c6 the owner, c2 Dana: they disagree
            try db.execute(sql: "UPDATE item SET confidence='low' WHERE text='Rent goes up'")
        }
        let material = try XCTUnwrap(try kit.f.database.queue.read { try RollupInputBuilder.collect($0, key: dayKey, timeZone: kit.f.store.timeZone) })
        let day = RollupInputBuilder().render(material, timeZone: kit.f.store.timeZone)
        func line(_ text: String) throws -> String { try XCTUnwrap(day.split(separator: "\n").first { $0.contains("\"\(text)\"") }.map(String.init), text) }
        XCTAssertTrue(try line("Book the vet").hasSuffix("owner none said owner"), day)
        XCTAssertTrue(try line("Dana picks up the kids").hasSuffix("owner none said \"Dana\""), day)
        XCTAssertTrue(try line("Rent goes up").hasSuffix("owner none said unknown confidence low"), day)
        XCTAssertTrue(try line("Markets closed higher").hasSuffix("owner none said assistant"), day)
        XCTAssertTrue(try line("Maybe go Sunday").hasSuffix("owner none tentative"), "no turn reaches it: no said tag. \(day)")
        XCTAssertTrue(try line("Van is fixed").hasSuffix("owner none said unknown"), day)
        let week = RollupInputBuilder().render(.init(kind: "week", key: weekKey, days: [dayKey], items: material.items, conversations: []),
                                               timeZone: kit.f.store.timeZone)
        for tag in ["said ", "tentative", "confidence low"] { XCTAssertFalse(week.contains(tag), "the week's item line is unchanged: \(tag)") }
    }

    /// Catches: the week carrying gists (decision 4) or a different item line from the day's, except
    /// that only the day's item line carries its conversation's time (ULB1).
    func testGoldenWeekInputTakesTitlesNotGists() throws {
        let kit = try goldenKit()
        XCTAssertTrue(try kit.scheduler().requestWeek(weekKey))
        let prepared = try kit.f.prepare(try kit.latest("week", weekKey))
        let promise = try kit.ref("Send Dan the footing photos by Friday"), fact = try kit.ref("Footings need 4 inches")
        let club = try kit.ref("Club shift moves to Thursday")
        XCTAssertEqual(input(of: prepared.body), """
            WEEK 2026-W46 Mon 2026-11-09 to Sun 2026-11-15
            ITEMS:
            \(promise) promise "Send Dan the footing photos by Friday" person "Dan" topic "Deck rebuild" conversation "Deck footing plan" owner confirmed
            \(fact) fact "Footings need 4 inches" person "" topic "" conversation "Deck footing plan" owner none
            \(club) fact "Club shift moves to Thursday" person "" topic "" conversation "" owner none
            CONVERSATIONS:
            Wed 2026-11-11 2:02 PM "Deck footing plan"
            """)
        XCTAssertEqual((body(prepared.body)["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
    }

    /// Catches: a day schema or validator that allows a `needs_you`, follow-ups or count field,
    /// misses a limit, leaves a string or array unbounded, or goes past CPA 1b's guaranteed limits;
    /// and a task-list section kept (decision 9).
    func testDayAndWeekOutputShapeWithinLimitsAndNoTaskFields() throws {
        func walk(_ node: Any, _ path: String, _ visit: ([String: Any], String) -> Void) {
            guard let object = node as? [String: Any] else { return }
            visit(object, path)
            for (key, value) in object { walk(value, path + "/" + key, visit) }
        }
        for (kind, schemaText) in [("day", RollupContract.daySchema), ("week", RollupContract.weekSchema)] {
            let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(schemaText.utf8)) as? [String: Any])
            walk(schema, kind) { object, path in
                if object["type"] as? String == "string" {
                    XCTAssertNotNil(object["maxLength"], path); XCTAssertLessThanOrEqual(object["maxLength"] as? Int ?? 9999, 2048, path)
                }
                if object["type"] as? String == "array" {
                    XCTAssertNotNil(object["maxItems"], path); XCTAssertLessThanOrEqual(object["maxItems"] as? Int ?? 9999, 256, path)
                }
                if object["type"] as? String == "object" { XCTAssertEqual(object["additionalProperties"] as? Bool, false, path) }
                if let properties = object["properties"] as? [String: Any] {
                    for key in properties.keys {
                        for banned in ["needs", "follow", "count", "status", "open", "done", "due", "todo"] {
                            XCTAssertFalse(key.lowercased().contains(banned), "\(path): \(key)")
                        }
                    }
                }
            }
        }
        let day = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(RollupContract.daySchema.utf8)) as? [String: Any])
        let props = try XCTUnwrap(day["properties"] as? [String: Any])
        XCTAssertEqual(Set(props.keys), ["paragraph", "sections", "remember"])
        let remember = try XCTUnwrap(props["remember"] as? [String: Any])
        XCTAssertEqual(remember["maxItems"] as? Int, 5)
        let rememberLine = try XCTUnwrap((remember["items"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual((rememberLine["text"] as? [String: Any])?["maxLength"] as? Int, 160)
        XCTAssertEqual((rememberLine["items"] as? [String: Any])?["maxItems"] as? Int, 4)
        XCTAssertEqual((props["paragraph"] as? [String: Any])?["maxLength"] as? Int, 400)
        let sections = try XCTUnwrap(props["sections"] as? [String: Any])
        XCTAssertEqual(sections["maxItems"] as? Int, 5)
        let section = try XCTUnwrap((sections["items"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual(Set(section.keys), ["title", "lines"])
        XCTAssertEqual((section["title"] as? [String: Any])?["maxLength"] as? Int, 40)
        let lines = try XCTUnwrap(section["lines"] as? [String: Any])
        XCTAssertEqual(lines["maxItems"] as? Int, 4); XCTAssertEqual(lines["minItems"] as? Int, 1)
        let line = try XCTUnwrap((lines["items"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual(Set(line.keys), ["text", "items"])
        XCTAssertEqual((line["items"] as? [String: Any])?["minItems"] as? Int, 1)
        XCTAssertEqual(((line["items"] as? [String: Any])?["items"] as? [String: Any])?["pattern"] as? String, "^i[1-9][0-9]*$")

        let validator = RollupValidator()
        let good = dayJSON([("Deck", [("Footings came up.", ["i1"])])])
        XCTAssertEqual(try validator.validate(Data(good.utf8), kind: "day"),
                       .day(paragraph: "A day of deck work.", sections: [RollupSection(title: "Deck", lines: [RollupLine(text: "Footings came up.", items: ["i1"])])]))
        let breaches = [
            dayJSON(String(repeating: "a", count: 401), []),
            dayJSON("   ", []),
            dayJSON((0..<6).map { ("S\($0)", [("line", ["i1"])]) }),
            dayJSON([(String(repeating: "t", count: 41), [("line", ["i1"])])]),
            dayJSON([("Deck", (0..<5).map { ("line \($0)", ["i1"]) })]),
            dayJSON([("Deck", [("line", [])])]),
            dayJSON([("Deck", [("line", (1...9).map { "i\($0)" })])]),
            dayJSON([("Deck", [("line", ["c1"])])]),
            dayJSON([("Deck", [(String(repeating: "x", count: 301), ["i1"])])]),
            #"{"paragraph":"p","sections":[],"needs_you":[]}"#,
            #"{"paragraph":"p","sections":[],"count":3}"#,
            #"{"paragraph":"p"}"#,
        ]
        for breach in breaches { XCTAssertThrowsError(try validator.validate(Data(breach.utf8), kind: "day"), breach) }
        for title in ["To-do", "TODO", "Needs you", "Action items", "Open  items"] {
            let result = try validator.validate(Data(dayJSON([(title, [("x", ["i1"])]), ("Deck", [("y", ["i1"])])]).utf8), kind: "day")
            guard case .day(_, let kept, _) = result else { return XCTFail() }
            XCTAssertEqual(kept.map(\.title), ["Deck"], title)
        }
        // TPL-A: a Follow-ups section narrates what someone said they would do; it is kept.
        for title in ["Follow-ups", "follow ups"] {
            let result = try validator.validate(Data(dayJSON([(title, [("x", ["i1"])]), ("Deck", [("y", ["i1"])])]).utf8), kind: "day")
            guard case .day(_, let kept, _) = result else { return XCTFail() }
            XCTAssertEqual(kept.map(\.title), [title, "Deck"], title)
        }
        // TTR1: "remember" is at most 5 lines of at most 160 characters citing 1 to 4 refs; a line citing a ref
        // that wasn't sent is dropped at apply; a body stored before v2 (no "remember") reads with an empty list.
        func withRemember(_ lines: [(String, [String])]) -> String {
            let object: [String: Any] = ["paragraph": "p", "sections": [] as [Any], "remember": lines.map { ["text": $0.0, "items": $0.1] }]
            return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        for breach in [withRemember((0..<6).map { ("r\($0)", ["i1"]) }), withRemember([(String(repeating: "r", count: 161), ["i1"])]),
                       withRemember([("r", (1...5).map { "i\($0)" })]), withRemember([("r", [])])] {
            XCTAssertThrowsError(try validator.validate(Data(breach.utf8), kind: "day"))
        }
        let applied = try validator.validate(Data(withRemember([("Kept", ["i1"]), ("Not sent", ["i2"])]).utf8), kind: "day", sent: ["i1"])
        XCTAssertEqual(applied, .day(paragraph: "p", sections: [], remember: [RollupLine(text: "Kept", items: ["i1"])]))
        XCTAssertEqual(RollupValidator.decode(try applied.encoded(), kind: "day"), applied, "stored and read back")
        guard case .day(_, _, let legacy)? = RollupValidator.decode(dayJSON([("Deck", [("y", ["i1"])])]), kind: "day") else { return XCTFail() }
        XCTAssertEqual(legacy, [])
        XCTAssertThrowsError(try validator.validate(Data(weekJSON(String(repeating: "s", count: 601), []).utf8), kind: "week"))
        XCTAssertThrowsError(try validator.validate(Data(weekJSON((0..<7).map { ("t\($0)", ["i1"]) }).utf8), kind: "week"))
        XCTAssertThrowsError(try validator.validate(Data(#"{"summary":"s","themes":[],"people":2}"#.utf8), kind: "week"))
        XCTAssertNoThrow(try validator.validate(Data(weekJSON([("Deck", ["i1"])]).utf8), kind: "week"))
    }

    /// R51 a, R57 a. Catches: a day job missing a conversation span, an item source span, a
    /// person or topic, or the inputs of the run behind a gist or an item; in particular A's span
    /// when B's gist carried A's words through B's PREVIOUS line and A itself is not in the day.
    func testDayJobInputsHoldEverySpanEntityAndRunInputsIncludingThePreviousChain() throws {
        let kit = try Kit()
        let a = try kit.extracted([("alpha words", t0, t0 + 5_000)], extractionJSON(title: "Alpha", gist: "Alpha gist", items: [ItemSpec(text: "Alpha fact")]))
        let b = try kit.extracted([("beta words", t0 + 600_000, t0 + 605_000), ("more beta", t0 + 610_000, t0 + 615_000)],
                                  extractionJSON(title: "Beta", gist: "Beta gist with alpha words", people: [("np1", "Dan")], threads: [("nt1", "Deck")],
                                                 items: [ItemSpec(text: "Beta fact", chunks: ["c2"], person: "np1", thread: "nt1")]))
        // A is now ambient: it is not in the day, so its span can only arrive through B's run.
        try kit.f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [a]) }
        XCTAssertEqual(try kit.pass(), 1)
        let prepared = try kit.f.prepare(try kit.latest())
        XCTAssertFalse(input(of: prepared.body).contains("Alpha"))
        let inputs = try kit.f.inputs(prepared.jobID)
        let aSpan: [Int64] = [t0, t0 + 5_000], bSpan: [Int64] = [t0 + 600_000, t0 + 615_000]
        XCTAssertTrue(inputs.spans.contains(aSpan), "A's span through B's PREVIOUS line")
        XCTAssertTrue(inputs.spans.contains(bSpan), "B's span: its title and gist went in")
        XCTAssertTrue(inputs.spans.contains([t0 + 610_000, t0 + 615_000]), "the item's source span")
        let dan = try XCTUnwrap(try kit.f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE name='Dan'") })
        let deck = try XCTUnwrap(try kit.f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM thread WHERE title='Deck'") })
        XCTAssertTrue(inputs.people.contains(dan)); XCTAssertTrue(inputs.threads.contains(deck))
        // Every input of the runs behind B's summary and B's item is carried, each row once.
        let runs = try kit.f.rows("SELECT run_id FROM summary WHERE scope='conversation' AND scope_key=? UNION SELECT run_id FROM item WHERE conversation_id=?", [String(b), b])
        let expected = try kit.f.database.queue.read { db -> ProcessingQueue.Inputs in
            var all = ProcessingQueue.Inputs()
            for row in runs { all.formUnion(try kit.f.queue.runInputs(db, run: row["run_id"])) }
            return all
        }
        XCTAssertTrue(expected.spans.isSubset(of: Set(inputs.spans)))
        XCTAssertTrue(expected.people.isSubset(of: Set(inputs.people)))
        XCTAssertTrue(expected.threads.isSubset(of: Set(inputs.threads)))
        XCTAssertEqual(inputs.spans.count, Set(inputs.spans).count, "each span once")
        XCTAssertEqual(inputs.people.count, Set(inputs.people).count, "each person once")
        XCTAssertEqual(inputs.threads.count, Set(inputs.threads).count, "each topic once")
    }

    /// R58. Catches: a conversation with no summary contributing a title or gist (an old one,
    /// or an empty notes line), or losing its items.
    func testConversationWithNoSummaryGivesItsItemsAndNoTitleOrGist() throws {
        let kit = try Kit()
        let a = try kit.extracted(footings, extractionJSON(title: "Deck footing plan", gist: "Old gist", items: [ItemSpec(text: "Footings need 4 inches")]))
        try kit.f.write { try $0.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(a)]) }
        XCTAssertEqual(try kit.pass(), 1)
        let sent = input(of: try kit.f.prepare(try kit.latest()).body)
        XCTAssertTrue(sent.contains("fact \"Footings need 4 inches\" person \"\" topic \"\" conversation 2:02 PM \"\" owner none"))
        XCTAssertFalse(sent.contains("Deck footing plan")); XCTAssertFalse(sent.contains("Old gist"))
        XCTAssertTrue(sent.hasSuffix("CONVERSATIONS:"), "no conversation line at all")
    }

    /// Flow 8. Catches: a line citing an id that was not sent being kept, a section left empty
    /// being kept, or a day with only its paragraph refused.
    func testInvalidItemRefsAreDroppedAndAParagraphAloneStillApplies() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let good = try kit.ref("Footings need 4 inches")
        try kit.pass()
        XCTAssertEqual(try kit.send(dayJSON([("Deck", [("Real line", [good]), ("Invented", [good, "i999"])]), ("Ghost", [("Only invented", ["i998"])])])), .received)
        let day = try XCTUnwrap(try RollupStore(store: kit.f.store).day(dayKey))
        XCTAssertEqual(day.sections.map(\.title), ["Deck"])
        XCTAssertEqual(day.sections[0].lines.map(\.text), ["Real line"])
        // Every line invented: the paragraph alone still applies. A second recap is the event
        // that buys the next day write (v2 step 11); an item edit alone would not.
        try kit.extracted([("the railing is ready", t0 + 10 * minute, t0 + 11 * minute)],
                          extractionJSON(title: "Railing", items: [ItemSpec(text: "Railing is ready")]))
        kit.f.now += 31 * minute
        try kit.pass()
        XCTAssertEqual(try kit.send(dayJSON("Only the paragraph.", [("Ghost", [("x", ["i997"])])])), .received)
        XCTAssertEqual(try RollupStore(store: kit.f.store).day(dayKey)?.paragraph, "Only the paragraph.")
        XCTAssertEqual(try RollupStore(store: kit.f.store).day(dayKey)?.sections, [])
        XCTAssertEqual(try kit.summaryRev(), try kit.scope().rev)
    }

    /// Catches: an item with `dup_of` (held in Review) or a dropped item reaching the rollup,
    /// in the text or in the refs a line may cite.
    func testDupOfAndDroppedItemsAreExcluded() throws {
        let kit = try goldenKit()
        try kit.pass()
        let job = try kit.latest()
        _ = try kit.f.prepare(job)
        let map = try XCTUnwrap(try kit.latest().sourceMap)
        let held = try XCTUnwrap(try kit.f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM item WHERE uid='held-repeat'") })
        XCTAssertFalse(map.contains("\"i\(held)\""))
        XCTAssertFalse(map.contains("\"\(try kit.ref("Use poured concrete"))\""))
    }

    /// R43. Catches: an owner edit bumping a scope other than its day and week, or a said date a
    /// week later (from an edit or from an extraction apply) touching that later day or week.
    /// The existing `ProcessingStoreTests.testEditConfirmAndDropJournalFullPostActionPayloadAndOnlyOwnScopes`
    /// covers an edit to 2040-12-31; these are the two seven-days-later cases.
    func testSaidDateAWeekLaterBumpsNoOtherDayFromAnEditOrAnApply() throws {
        let kit = try Kit()
        try kit.extracted(footings, extractionJSON(title: "Deck", items: [ItemSpec(kind: "promise", text: "Send photos by next Wednesday", due: "2026-11-18")]))
        XCTAssertEqual(try kit.f.database.queue.read { try String.fetchOne($0, sql: "SELECT due_date FROM item") }, "2026-11-18", "the said date was kept")
        let keys = { try kit.f.database.queue.read { try String.fetchAll($0, sql: "SELECT scope_key FROM rollup_input ORDER BY scope_key") } }
        XCTAssertEqual(try keys(), [dayKey, weekKey], "apply")
        let before = try kit.scope()
        try kit.edit("Send photos by next Wednesday", due: "2026-11-18")
        XCTAssertEqual(try keys(), [dayKey, weekKey], "edit")
        XCTAssertEqual(try kit.scope().rev, before.rev + 1)
    }

    /// R7. Catches: a due time missed while the app was closed waiting for anything but the next
    /// foreground: the runtime's own `didBecomeActive` observer runs a pass, and the pass builds
    /// the day although its last build was under 30 minutes ago (the due time overrides that).
    @MainActor
    func testDueTimePassedWhileClosedRunsAtTheNextForeground() async throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        kit.f.now = dayDue - 8 * minute
        XCTAssertEqual(try kit.pass(), 1)
        XCTAssertEqual(try kit.send(simpleDay([ref])), .received)
        let built = try kit.summaryRev()
        XCTAssertNotNil(try kit.scope().due, "a build before 21:00 leaves the due time")
        kit.f.now = dayDue - 5 * minute
        try kit.edit("Footings need 4 inches")
        kit.f.now = dayDue + 10 * minute  // the app was closed through 21:00
        let suite = "p8-foreground-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("openrouter", forKey: "processing.provider")
        defaults.set("x-ai/grok-4.7", forKey: "processing.model.openrouter")
        let center = NotificationCenter()
        let held = Box<[@Sendable () async -> Void]>([])
        let http = FakeProcessingHTTP { _, data in
            (router(input(of: data).hasPrefix("WEEK") ? weekJSON([("Deck", [ref])]) : simpleDay([ref])), 200, [:])
        }
        let runtime = ProcessingRuntime(database: kit.f.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: kit.f.uploads,
                                        schedule: { held.value.append($0) }, rollups: kit.refresh, activation: center, now: { [kit] in kit.f.now },
                                        jobSettings: { .openRouterFixture })
        XCTAssertNotNil(runtime.scheduler)
        XCTAssertEqual(held.value.count, 0)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<1_000 where held.value.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(held.value.count, 1, "becoming active scheduled a pass")
        await held.value[0]()
        XCTAssertEqual(http.uploads.count, 0, "v2 step 11: foreground does not refresh a day without a recap event")
        XCTAssertEqual(http.uploads.filter { input(of: $0.body).hasPrefix("DAY Wed 2026-11-11") }.count, 0)
        XCTAssertEqual(http.uploads.filter { input(of: $0.body).hasPrefix("WEEK") }.count, 0, "2026-11-21: the week is written only once it is over")
        XCTAssertEqual(try kit.summaryRev(), built, "v2 step 11: the edit did not rebuild the day")
        XCTAssertNil(try kit.scope().due, "the due delivery cleared the due time")
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(weekDue) / 1000), "next: the week's end, Monday 00:00")
    }

    /// Flow 8, BLZ7. Catches: expiration leaving a live call in flight (the foreground session
    /// dies with the suspended app, and a handler still waiting gets the app terminated), the
    /// cancelled call not counting as a possibly paid attempt, or the pass going on to prepare the next job,
    /// re-pick or run the scheduler after its task was cancelled.
    func testExpirationLeavesJobsQueued() async throws {
        let kit = try Kit()
        let first = try kit.f.conversation([("first", t0, t0 + 5_000)])
        let second = try kit.f.conversation([("second", t0 + 600_000, t0 + 605_000)])
        let started = expectation(description: "the first upload is in flight")
        started.assertForOverFulfill = false
        let release = Flag()
        let validExtraction = extractionJSON(title: "Recovered extraction", items: [])
        let http = FakeProcessingHTTP { _, data in
            started.fulfill()
            while !release.value { try await Task.sleep(nanoseconds: 5_000_000) }
            let input = input(of: data)
            let reply = input.hasPrefix("WEEK") ? weekJSON([]) : input.hasPrefix("DAY") ? dayJSON([]) : validExtraction
            return (xai(reply), 200, [:])
        }
        let transport = kit.transport(http, maxLive: 1)
        let task = Task { try await transport.run() }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()  // the system's expiration; the fake's sleep throws, as URLSession does
        try await task.value
        release.value = true
        XCTAssertEqual(http.uploads.count, 1, "the upload in flight was cancelled; nothing else was sent")
        let sentFirst = try XCTUnwrap(kit.f.jobs(first).first), sentSecond = try XCTUnwrap(kit.f.jobs(second).first)
        XCTAssertEqual([sentFirst.state, sentSecond.state], ["queued", "queued"], "both wait for the next pass")
        XCTAssertEqual([sentFirst.attempts, sentSecond.attempts], [0, 1], "the newest job was sent and counts; the older job was never sent")
        XCTAssertEqual(try kit.f.rows("SELECT outcome FROM job_attempt").map { $0["outcome"] as String }, ["unknown"],
                       "the cancelled call is recorded once, its cost unknown; the job not sent has no attempt")
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 0, "the scheduler did not run after cancellation")
        let resume = Date(timeIntervalSince1970: Double(kit.f.now + ProcessingRefresh.resumeDelay) / 1000)
        XCTAssertEqual(kit.refresh.submits.last, resume, "the stopped pass asked for the next refresh soon")
        // Once the counted cancellation's ordinary one-minute backoff has elapsed, the next pass sends both.
        // Applying them also makes the current day and week rollups due; answer those with their
        // own schemas so this fixture does not turn expected follow-up work into malformed retries.
        kit.f.now += minute
        try await transport.run()
        XCTAssertEqual(http.uploads.filter { !input(of: $0.body).hasPrefix("DAY") && !input(of: $0.body).hasPrefix("WEEK") }.count, 3,
                       "the cancelled extraction was sent once, then both extraction jobs were sent once after backoff")
        XCTAssertEqual(http.uploads.count, 4, "the recovery pass also sends the newly due day once; the running week waits until it is over")
        XCTAssertEqual(Set(try [first, second].compactMap { try kit.f.jobs($0).first?.state }), ["done"])
    }

    /// The HTTP handle has already finished while isActive is still suspended. Neither
    /// deletion caller may close the account until the transport has saved its receipt.
    func testDeletionJoinsTheResponseAfterHTTPFinishesEvenWhenTheCallerIsCancelled() async throws {
        let f = try QueueFixture(onDisk: true)
        _ = try f.conversation([("One live job", t0, t0 + 5_000)])
        let held = P7Gate(), inside = Flag(), cancelled = Flag(), received = Flag(), returned = Flag()
        defer { held.open() }
        let http = FakeProcessingHTTP { _, _ in throw URLError(.networkConnectionLost) }
        let transport = ProcessingTransport(queue: f.queue, http: http, keys: FakeKeys(), pauses: f.pauses,
                                            isOnDeviceOnly: { false }, now: { f.now }, isActive: {
            await withTaskCancellationHandler {
                inside.value = true
                await held.wait()
            } onCancel: { cancelled.value = true }
            return false
        })
        await transport.setHook { step in if case .received = step { received.value = true } }
        let pass = Task { try await transport.run() }
        await p7WaitUntil("classifying the failed response") { inside.value }
        let first = Task {
            await transport.stopForAccountDeletion()
            returned.value = true
            XCTAssertTrue(received.value, "Closing now would race the last queue write")
        }
        first.cancel()
        await p7WaitUntil("the pass was cancelled or shutdown returned early") { cancelled.value || returned.value }
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(returned.value)
        let secondEntered = Flag()
        let second = Task {
            await transport.stopForAccountDeletion { secondEntered.value = true }
            XCTAssertTrue(received.value, "A second shutdown must join the same work")
        }
        await p7WaitUntil("both callers reached shutdown") { secondEntered.value }
        XCTAssertFalse(received.value)
        held.open()
        await first.value
        await second.value
        try await pass.value
        XCTAssertTrue(received.value)
        try f.database.queue.close()
        try await transport.run()
        await transport.networkSatisfied()
        await transport.onDeviceOnlyChanged()
        XCTAssertEqual(http.uploads.count, 1)
    }

    /// BLZ7. Catches: a background refresh whose `run()` joined a pass the app started (it
    /// returns at once) ending while that pass goes on, or its expiration not stopping it.
    func testExpireStopsAJoinedPassAndIdleWaitsForIt() async throws {
        let kit = try Kit()
        let first = try kit.f.conversation([("first", t0, t0 + 5_000)])
        _ = try kit.f.conversation([("second", t0 + 600_000, t0 + 605_000)])
        let started = expectation(description: "the first upload is in flight")
        started.assertForOverFulfill = false
        let validExtraction = extractionJSON(title: "Recovered extraction", items: [])
        let http = FakeProcessingHTTP { _, _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return (xai(validExtraction), 200, [:])
        }
        let transport = kit.transport(http, maxLive: 1)
        let foreground = Task.detached { try await transport.run() }  // the app's pass, never cancelled
        await fulfillment(of: [started], timeout: 10)
        try await transport.run()  // the background handler joins and returns at once
        let waited = Flag()
        let idle = Task { await transport.idle(); waited.value = true }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(waited.value, "idle() waits while the joined pass runs")
        await transport.expire()  // the handler's expiration while the app is in the background
        try await foreground.value
        await idle.value
        XCTAssertTrue(waited.value)
        XCTAssertEqual(http.uploads.count, 1, "nothing more was sent after expire()")
        XCTAssertEqual(try kit.f.jobs(first).first?.state, "queued")
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind='extract' AND state='queued' AND attempts=1"), 1)
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind='extract' AND state='queued' AND attempts=0"), 1)
        XCTAssertNotNil(kit.refresh.submits.last, "the stopped pass requested the next refresh")
        // The stop lasts only for that pass.
        http.respond = { _, _ in (xai(validExtraction), 200, [:]) }
        kit.f.now += minute
        try await transport.run()
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind='extract' AND state='done'"), 2)
    }

    /// BLZ7. Catches: idle() outliving its own task's expiration while a pass goes on (the
    /// handler would never return), or expire() with no pass running stopping a later one.
    func testIdleReturnsWhenItsTaskIsCancelledAndExpireWithoutAPassDoesNothing() async throws {
        let kit = try Kit()
        _ = try kit.f.conversation([("first", t0, t0 + 5_000)])
        let started = expectation(description: "the upload is in flight")
        started.assertForOverFulfill = false
        let release = Flag()
        let http = FakeProcessingHTTP { _, _ in
            started.fulfill()
            while !release.value { try await Task.sleep(nanoseconds: 5_000_000) }
            return (xai(self.one), 200, [:])
        }
        let transport = kit.transport(http)
        await transport.expire()  // no pass yet: nothing to stop
        let foreground = Task.detached { try await transport.run() }
        await fulfillment(of: [started], timeout: 10)
        let idle = Task { await transport.idle() }
        idle.cancel()
        await idle.value  // returns although the pass still runs
        release.value = true
        try await foreground.value
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind='extract' AND state='done'"), 1,
                       "the earlier expire() did not stop this pass")
    }

    /// BLZ7. Catches: a stopped pass not asking for a refresh soon, or an unreadable store
    /// cancelling the pending refresh instead of asking again.
    func testAStoppedPassAndAnUnreadableStoreStillRequestTheNextRefresh() async throws {
        let kit = try Kit()
        let scheduler = kit.scheduler()
        scheduler.refresh(stopped: true)
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(kit.f.now + ProcessingRefresh.resumeDelay) / 1000))
        let cancels = kit.refresh.cancels
        scheduler.refresh()
        XCTAssertEqual(kit.refresh.cancels, cancels + 1, "nothing due and nothing left: no refresh (R7)")
        try await kit.f.database.queue.write { try $0.execute(sql: "DROP TABLE rollup_input") }
        let submits = kit.refresh.submits.count
        scheduler.refresh()
        XCTAssertEqual(kit.refresh.cancels, cancels + 1, "a failed read never cancels the chain")
        XCTAssertEqual(kit.refresh.submits.count, submits + 1)
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(kit.f.now + ProcessingRefresh.resumeDelay) / 1000))
    }

    func testEveryWakeQueryRunsOnMigratedStorageWithServerRecapsOffAndOn() throws {
        for enabled in [false, true] {
            let kit = try Kit()
            let stamp = kit.f.now
            kit.f.testPilot.value = enabled ? .on : .off
            let session = AccountSession(token: "fixture", accountID: "owner", appleUser: "fixture", created: false)
            try kit.f.write { db in
                try AccountSettings.set(db, value: ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey)
                XCTAssertEqual(try ServerFirstRecapPolicy.dispatchEnabled(db, session: { session }), enabled)
            }
            let scheduler = kit.scheduler()
            XCTAssertNil(try scheduler.nextWake(after: stamp))
            XCTAssertNil(try kit.f.queue.nextAttempt(after: stamp))
            XCTAssertNil(try kit.f.queue.nextServerRecapPoll(after: stamp))

            try kit.f.conversation([("A recap waiting to write", t0, t0 + 5_000)])
            try kit.f.write { db in
                try db.execute(sql: """
                    UPDATE job SET next_attempt_at=? WHERE state='queued';
                    INSERT OR REPLACE INTO rollup_input(scope_key,rev,due_at) VALUES(?,1,?),(?,1,?);
                    INSERT INTO batch_submission(id,name,state,created_at) VALUES(1,'legacy','open',?),(2,'server','creating',?);
                    INSERT INTO server_first_recap_batch(submission_id,id,account_id,expires_at,body)
                      VALUES(2,'handoff','owner',?,X'')
                    """, arguments: [stamp + 2 * minute, dayKey, stamp - minute, weekKey, weekDue,
                                     stamp, stamp, stamp + ServerFirstRecapHandoff.maximumAge])
            }
            XCTAssertEqual(try kit.f.queue.nextAttempt(after: stamp), stamp + 2 * minute)
            XCTAssertNil(try kit.f.queue.nextAttempt(after: stamp, includePhone: false))
            XCTAssertEqual(try kit.f.queue.nextServerRecapPoll(after: stamp), stamp + minute)
            XCTAssertNotNil(try kit.f.database.queue.read { try BatchDeadlines.next($0, now: stamp) })
            XCTAssertEqual(try scheduler.nextWake(after: stamp), stamp + minute)
        }
    }

    func testReadFailureReportsTheQueryAndCountsEveryFallback() throws {
        let kit = try Kit()
        let scheduler = kit.scheduler()
        try kit.f.write { try $0.execute(sql: "DROP TABLE server_first_recap_batch") }
        XCTAssertThrowsError(try scheduler.nextWake(after: kit.f.now)) { error in
            let failure = error as? BackgroundRetryDiagnostics.ReadFailure
            XCTAssertEqual(failure?.operation, "batch_deadline")
            XCTAssertEqual((failure?.underlying as? DatabaseError)?.resultCode, .SQLITE_ERROR)
        }
        let previousRecorder = HeatActivity.recorder
        let previousFlush = HeatActivity.costsWaiting
        HeatActivity.recorder = { _, _ in }
        HeatActivity.costsWaiting = nil
        defer { HeatActivity.recorder = previousRecorder; HeatActivity.costsWaiting = previousFlush }
        _ = HeatActivity.takeCosts()
        scheduler.refresh()
        scheduler.refresh()
        XCTAssertEqual(HeatActivity.takeCosts()[BackgroundRetryDiagnostics.rollupFallback]?.count, 2)
        let fallback = Date(timeIntervalSince1970: Double(kit.f.now + ProcessingRefresh.resumeDelay) / 1000)
        XCTAssertEqual(kit.refresh.submits, [fallback, fallback])
    }

    /// Catches: a cancelled task still queueing a rollup or picking a job in `run()`.
    func testCancelledTaskLeavesRunWithoutQueueingOrPicking() async throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        _ = try kit.f.conversation([("another", t0 + 600_000, t0 + 605_000)])  // a queued extraction
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        let transport = kit.transport(http)
        let gate = Flag()
        let task = Task { while !gate.value { await Task.yield() }; try await transport.run() }
        task.cancel()
        gate.value = true
        try await task.value
        XCTAssertEqual(http.uploads.count, 0)
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 0)
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job_attempt"), 1, "only the extraction sent before")
    }

    /// Catches: a model-made count, a merged or ambient conversation counted, or Me counted.
    func testWeekSQLCountsAndTheConversationSet() throws {
        let kit = try Kit()
        try kit.f.write { db in
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES
                  (101,1,2,'2026-11-09','closed'),(102,3,4,'2026-11-11','closed'),(103,5,6,'2026-11-15','open'),
                  (104,7,8,'2026-11-12','closed'),(105,9,10,'2026-11-12','merged'),(106,11,12,'2026-11-16','closed');
                UPDATE conversation SET ambient=1 WHERE id=104;
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(50,'extract','101',0,'xai','m',1,1,'cloud',1);
                INSERT INTO person(id,name) VALUES(20,'Dan'),(21,'Grok'),(22,'Bob'),(23,'Cy');
                INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES
                  (101,1,50),(101,20,50),(102,20,50),(102,21,50),(104,22,50),(105,23,50),(106,23,50);
                """)
        }
        let store = RollupStore(store: kit.f.store)
        XCTAssertEqual(try store.conversations(scope: weekKey).map(\.id), [101, 102, 103])
        XCTAssertEqual(try store.conversations(scope: "2026-11-12").map(\.id), [])
        XCTAssertEqual(try store.weekCounts(weekKey), RollupStore.WeekCounts(conversations: 3, people: 2), "Dan and Grok; not Me, Bob (ambient) or Cy (merged, next week)")
        XCTAssertEqual(try store.weekCounts("2026-W40"), RollupStore.WeekCounts(conversations: 0, people: 0))
    }

    // MARK: - The P6 seam

    func testExtractionJobKeysAreDeterministicAndSeparatePartsKindsAndGenerations() throws {
        let xai = ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low", promptVersion: 11, schemaVersion: 4)
        let keys = ConversationBuilder.jobKeys(target: "42", part: 1, inputRev: 3, settings: xai)
        XCTAssertEqual(keys.key, ConversationBuilder.jobKeys(target: "42", part: 1, inputRev: 3, settings: xai).key)
        XCTAssertNotEqual(keys.key, ConversationBuilder.jobKeys(target: "42", part: 2, inputRev: 3, settings: xai).key)
        XCTAssertEqual(keys.generation, ConversationBuilder.jobKeys(target: "42", part: 2, inputRev: 3, settings: xai).generation)
        let router = ConversationBuilder.JobSettings(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low", promptVersion: 11, schemaVersion: 4)
        let part2 = ConversationBuilder.jobKeys(target: "7", part: 2, inputRev: 0, settings: router)
        XCTAssertNotEqual(part2.key, keys.key)
        XCTAssertNotEqual(part2.generation, keys.generation)
        XCTAssertEqual(ConversationBuilder.jobKeys(kind: "extract", target: "42", part: 1, inputRev: 3, settings: xai).key, keys.key)
        XCTAssertEqual(xai.forKind("extract"), xai)
        XCTAssertNotEqual(ConversationBuilder.jobKeys(kind: "day", target: dayKey, part: 1, inputRev: 5, settings: xai.forKind("day")).key,
                          ConversationBuilder.jobKeys(kind: "week", target: weekKey, part: 1, inputRev: 2, settings: xai.forKind("week")).key)
        // A P6 fixture's queued row and the builder's own key computation agree with flow 5's hash.
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        func sha(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(job.key, sha("k2|extract|\(conversation)|1|\(job.inputRev)|\(ExtractionContract.promptVersion)|\(ExtractionContract.schemaVersion)|xai|grok-4.7|low"))
        XCTAssertEqual(job.generation, sha("k2|extract|\(conversation)|\(job.inputRev)|\(ExtractionContract.promptVersion)|\(ExtractionContract.schemaVersion)|xai|grok-4.7|low"))
        XCTAssertEqual(job.kind, "extract"); XCTAssertEqual(job.effort, "low")
    }

    /// Catches: a transport without a scheduler (every P6 test) queueing a rollup after an apply.
    func testTransportWithoutASchedulerQueuesNoRollup() async throws {
        let kit = try Kit()
        _ = try kit.f.conversation(footings)
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        try await kit.transport(http, withScheduler: false).run()
        XCTAssertEqual(http.uploads.count, 1)
        XCTAssertGreaterThan(try kit.scope().rev, 0, "the apply bumped the day")
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind!='extract'"), 0)
        XCTAssertEqual(kit.refresh.submits.count + kit.refresh.cancels, 0)
    }

    /// Catches: `due()` joining '2026-11-11' to conversation 2026, or `isObsolete` draining a
    /// rollup because `Int64("2026-11-11")` is nil.
    func testRollupIsNeverObsoleteByTargetFormatAndNeverJoinsConversation2026() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        try kit.f.write { try $0.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(2026,?,?,'2026-11-11','merged')", arguments: [t0, t0 + 1]) }
        try kit.pass()
        let due = try kit.f.queue.due()
        XCTAssertEqual(due.map(\.kind), ["day"], "the running week is not written mid-week")
        XCTAssertEqual(try kit.send(simpleDay([try kit.ref("Footings need 4 inches")])), .received, "not drained")
        XCTAssertEqual(try kit.latest().state, "done")
        XCTAssertEqual(try kit.f.rows("SELECT applied FROM run WHERE kind='day'").map { $0["applied"] as Int }, [1])
    }

    /// Catches: the transport gate refusing a week (effort `medium`) because it compares with the
    /// extraction settings, and a settings change leaving an unfinished rollup on the old choice.
    func testWeekPassesTheTransportGateAndASettingsChangeReplacesARollupGenerationWhole() async throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        XCTAssertTrue(try kit.scheduler().requestWeek(weekKey))
        let http = FakeProcessingHTTP { _, body in
            (xai(input(of: body).hasPrefix("WEEK") ? weekJSON([("Deck", [ref])]) : simpleDay([ref])), 200, [:])
        }
        try await kit.transport(http).run()
        let week = try kit.latest("week", weekKey)
        XCTAssertEqual(week.state, "done"); XCTAssertEqual(week.effort, "medium")
        let weekBody = try XCTUnwrap(http.uploads.first { input(of: $0.body).hasPrefix("WEEK") }?.body)
        XCTAssertEqual((body(weekBody)["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
        XCTAssertEqual(try RollupStore(store: kit.f.store).week(weekKey)?.themes.map(\.text), ["Deck"])

        // An unfinished day under grok-4.7, then the model changes.
        try kit.edit("Footings need 4 inches")
        kit.f.now += 31 * minute
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: item edits do not automatically refresh a finished day")
        let rowsBefore = try kit.jobs("day", dayKey).count
        kit.persisted.value.model = "grok-4.7-b"; kit.f.settings.model = "grok-4.7-b"
        _ = try kit.f.queue.replaceGenerations(settings: kit.persisted.value)
        let rows = try kit.jobs("day", dayKey)
        XCTAssertEqual(rows.count, rowsBefore, "the change itself queues nothing (fix 1)")
        XCTAssertEqual(try kit.f.queue.replaceGenerations(settings: kit.persisted.value), 0, "a second reconcile changes nothing")
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: settings changes do not refresh a day without a recap event")
    }

    /// Fix 1. Catches: a settings change re-queueing a day while one of its conversations is
    /// provisional with a redo pending (the change skipped the scheduler's wait), then sending it.
    func testSettingsChangeDuringAProvisionalWaitSendsNoDayUntilTheRedoLands() async throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        XCTAssertEqual(try kit.pass(), 1)  // a day job, queued and unsent
        let old = try kit.latest()
        let provisional = try kit.f.conversation([("device words", t0 + 600_000, t0 + 605_000)])  // its extract job stays queued
        try kit.f.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'apple_fm','fm',1,1,'device',1)", arguments: [String(provisional)])
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [db.lastInsertedRowID, provisional])
        }
        kit.persisted.value.model = "grok-4.7-b"; kit.f.settings.model = "grok-4.7-b"
        let http = FakeProcessingHTTP { _, data in
            let text = input(of: data)
            return (xai(text.hasPrefix("DAY") ? simpleDay([ref]) : text.hasPrefix("WEEK") ? weekJSON([("Deck", [ref])]) : self.one), 200, [:])
        }
        // The change replaces the redo's extraction too; hold every send back so the redo cannot land yet.
        kit.f.pauses.pauseProvider(.xai, .authentication)
        try await kit.transport(http).run()
        XCTAssertEqual(try kit.jobs("day", dayKey).map(\.state), ["superseded"], "retired; no replacement while the wait holds")
        XCTAssertEqual(try kit.jobs("day", dayKey).first?.id, old.id)
        XCTAssertEqual(http.uploads.count, 0)
        XCTAssertEqual(try kit.attempts(), 0)
        // The redo lands first, then the day is built under the new model.
        kit.f.pauses.clearProvider(.xai)
        try await kit.transport(http).run()
        let sent = http.uploads.map { input(of: $0.body).hasPrefix("DAY") ? "day" : input(of: $0.body).hasPrefix("WEEK") ? "week" : "extract" }
        XCTAssertEqual(sent.first, "extract", "the extraction redo lands first")
        XCTAssertEqual(Array(sent.dropFirst()), ["day"], "then the day; the running week waits until it is over")
        XCTAssertEqual(try kit.latest().model, "grok-4.7-b")
        XCTAssertEqual(try kit.latest().state, "done")
    }

    /// Fix 1 and decision 11. Catches: a settings change reviving a failed rollup generation at
    /// a fresh key inside the 30-minute rule; and, once the rule allows, the scheduler (not the
    /// change) being what queues it.
    func testSettingsChangeDoesNotReviveAFailedRollupInsideTheThirtyMinuteRule() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        try kit.pass()
        for _ in 0..<5 {
            let job = try XCTUnwrap(try kit.jobs("day", dayKey).last { $0.state == "queued" })
            kit.f.now = max(kit.f.now, job.nextAttemptAt)
            let prepared = try kit.f.prepare(job)
            _ = try kit.f.queue.receive(prepared, .lost, pauses: kit.f.pauses)
        }
        XCTAssertEqual(try kit.latest().state, "failed")
        let failed = try kit.latest()
        kit.persisted.value.model = "grok-4.7-b"; kit.f.settings.model = "grok-4.7-b"
        XCTAssertEqual(try kit.f.queue.replaceGenerations(settings: kit.persisted.value), 1, "the failed day is retired; no week is queued while it runs")
        XCTAssertEqual(try kit.jobs("day", dayKey).map(\.state), ["superseded"], "retired, not revived at a fresh key")
        XCTAssertEqual(try kit.pass(), 0, "inside 30 minutes of the last attempt")
        kit.f.now += 31 * minute
        XCTAssertEqual(try kit.pass(), 1, "the failed write-once day is retried once the rule allows")
        XCTAssertNotEqual(try kit.latest().key, failed.key)
    }

    /// AIQ1 E6. A recap that lands while a day request is in flight owns the next day build;
    /// applying the older request must not clear that newer event.
    func testRecapAppliedWhileDayIsInFlightQueuesExactlyOneFollowupDay() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let firstRef = try kit.ref("Footings need 4 inches")
        XCTAssertEqual(try kit.pass(), 1)
        let prepared = try kit.f.prepare(try kit.latest())
        XCTAssertEqual(try kit.f.respond(prepared, simpleDay([firstRef])), .received)

        let second = try kit.f.conversation([("the railing is ready", t0 + 10 * minute, t0 + 11 * minute)])
        try kit.f.write { db in
            let revision = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [second])!
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,?,'xai','fixture',1,1,'cloud',?)", arguments: [String(second), revision, kit.f.now])
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,?,?)", arguments: [String(second), extractionJSON(title: "Railing", items: []), revision, db.lastInsertedRowID])
            try db.execute(sql: "UPDATE job SET state='done' WHERE kind='extract' AND target=?", arguments: [String(second)])
            try kit.f.store.bumpScopes(db, day: dayKey)
        }

        try kit.f.queue.applyReady()
        XCTAssertEqual(try kit.pass(), 0, "2026-11-21: inside 30 minutes of the last write the new recap waits")
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.pass(), 1, "the recap event that landed in flight queues one follow-up day")
        XCTAssertEqual(try kit.pass(), 0, "the follow-up is not duplicated")
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 2)
    }

    /// Fix 1. Catches: a settings change queueing a rollup for a scope that is already current
    /// or whose input is empty.
    func testSettingsChangeQueuesNothingForACurrentOrEmptyScope() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        try kit.pass()
        let job = try kit.latest()
        kit.persisted.value.model = "grok-4.7-b"; kit.f.settings.model = "grok-4.7-b"
        try kit.f.queue.replaceGenerations(settings: kit.persisted.value)
        XCTAssertEqual(try kit.jobs("day", dayKey).map(\.state), ["superseded"])
        // The scope became current before the scheduler ran (a result applied): nothing to queue.
        let rev = try kit.scope().rev
        try kit.f.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('day',?,?,'xai','grok-4.7',1,1,'cloud',1)", arguments: [dayKey, rev])
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day',?,?,?,?)",
                           arguments: [dayKey, simpleDay([ref]), rev, db.lastInsertedRowID])
        }
        kit.f.now += 120 * minute
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.jobs("day", dayKey).map(\.id), [job.id])
    }

    /// Catches: a rollup received before a kill applied twice or lost after a reopen from disk.
    func testRollupReceivedThenKillAndReopenAppliesExactlyOnce() throws {
        let kit = try Kit(onDisk: true)
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        kit.f.now = dayDue + minute
        try kit.pass()
        let prepared = try kit.f.prepare(try kit.latest())
        XCTAssertEqual(try kit.f.respond(prepared, simpleDay([ref])), .received)
        try kit.reopen()  // killed after `received`; nothing in memory survives
        try kit.f.queue.recover()
        XCTAssertEqual(try kit.latest().state, "done")
        XCTAssertEqual(kit.hooks, [dayKey], "the due build applied after the reopen")
        try kit.f.queue.recover()
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM run WHERE kind='day'"), 1)
        XCTAssertEqual(try kit.summaryRev(), try kit.scope().rev)
        XCTAssertNil(try kit.latest().requestBody); XCTAssertNil(try kit.latest().responseBody)
        XCTAssertGreaterThan(try kit.f.count("SELECT count(*) FROM job_input WHERE job_id=?", [prepared.jobID]), 0, "inputs kept")
    }

    /// Decision 1. Catches: a result built at an older revision being applied, its cost lost, its
    /// bodies kept, or the scheduler re-queueing inside 30 minutes.
    func testStaleRollupResultIsDrainedAppliedZeroWithItsCostKept() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        try kit.pass()
        let prepared = try kit.f.prepare(try kit.latest())
        try kit.edit("Footings need 4 inches")  // the revision moves while the request is out
        XCTAssertEqual(try kit.f.respond(prepared, simpleDay([ref])), .drained)
        let job = try XCTUnwrap(try kit.f.queue.job(id: prepared.jobID))
        XCTAssertEqual(job.state, "superseded"); XCTAssertNil(job.requestBody); XCTAssertNil(job.responseBody); XCTAssertNil(job.sourceMap)
        XCTAssertEqual(try kit.f.rows("SELECT applied FROM run WHERE job_id=?", [prepared.jobID]).map { $0["applied"] as Int }, [0])
        XCTAssertEqual(try kit.f.rows("SELECT cost_microusd FROM job_attempt WHERE id=?", [prepared.attemptID]).first?["cost_microusd"] as Int64?, 100_000)
        XCTAssertNil(try kit.summaryRev())
        kit.f.now += 10 * minute
        XCTAssertEqual(try kit.pass(), 0, "inside 30 minutes of the last attempt")
        kit.f.now += 21 * minute
        XCTAssertEqual(try kit.pass(), 1, "the drained write-once day is retried once the rule allows")
        XCTAssertEqual(try kit.pass(), 0, "and only once")
    }

    /// AIQ1 v2 step 11. Catches an item or gist edit incorrectly standing in for `dirty_recap`.
    /// The 30-minute guard belongs only to retries of failed/superseded days that are still unwritten;
    /// neither elapsed time nor the delivery deadline turns an ordinary edit into a refresh.
    func testDayEditsDoNotRefreshWithoutDirtyRecap() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        XCTAssertEqual(try kit.pass(), 1)
        try kit.send(simpleDay([try kit.ref("Footings need 4 inches")]))
        kit.f.now += 8 * minute; try kit.edit("Footings need 4 inches"); try kit.changeGist()
        kit.f.now += 10 * minute
        XCTAssertEqual(try kit.pass(), 0, "18 minutes after the last attempt")
        kit.f.now += 13 * minute
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: the removed 30-minute day refresh never buys a job")
        XCTAssertEqual(try kit.pass(), 0, "already queued")
        // 20:45 build, 20:50 edit: at 20:55 the rule holds; at 21:01 the due time overrides it.
        kit.f.now = dayDue - 15 * minute; try kit.edit("Footings need 4 inches"); try kit.changeGist()
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: an edit alone does not refresh the day")
        kit.f.now = dayDue - 10 * minute; try kit.edit("Footings need 4 inches"); try kit.changeGist()
        kit.f.now = dayDue - 5 * minute
        XCTAssertEqual(try kit.pass(), 0)
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: due time does not turn an edit into a recap event")
    }

    func testDayPromptVersionBumpQueuesAndRewritesNothingAlreadyWritten() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        XCTAssertEqual(try kit.pass(), 1)
        try kit.send(simpleDay([try kit.ref("Footings need 4 inches")]))
        try kit.f.write { db in
            try db.execute(sql: "UPDATE job SET prompt_version=2 WHERE kind='day'")
            try db.execute(sql: "UPDATE run SET prompt_version=2 WHERE kind='day'")
        }
        let body = try kit.f.store.summary(scope: "day", key: dayKey)?.body
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.f.store.summary(scope: "day", key: dayKey)?.body, body)
    }

    /// Flow 8. Catches: a day built while one of its conversations is provisional (a device run)
    /// with its cloud redo still pending, including at its due time.
    func testDayWaitsWhileAProvisionalConversationHasARedoPending() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let provisional = try kit.f.conversation([("device words", t0 + 600_000, t0 + 605_000)])  // its extract job stays queued
        try kit.f.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'apple_fm','fm',1,1,'device',1)", arguments: [String(provisional)])
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [db.lastInsertedRowID, provisional])
        }
        XCTAssertEqual(try kit.pass(), 0)
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0, "a due time does not override the wait")
        XCTAssertNotNil(try kit.scope().due)
        // The redo lands: the day is built at once.
        try kit.f.extract(provisional, extractionJSON(title: "Device", items: [ItemSpec(text: "Cloud fact")]))
        XCTAssertEqual(try kit.pass(), 1)
    }

    /// Decision 3. Catches: an empty day sending a request, keeping an old summary that may quote
    /// a dropped item, or a pass over an empty day with no summary writing anything.
    func testEmptyDaySendsNothingDeletesItsOldSummaryAndASecondPassWritesNothing() throws {
        let kit = try Kit()
        let a = try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        try kit.pass(); try kit.send(simpleDay([ref]))
        XCTAssertNotNil(try kit.summaryRev())
        try kit.f.store.drop(uid: try kit.uid("Footings need 4 inches"))
        try kit.f.write { try $0.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(a)]) }
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertNil(try kit.summaryRev(), "the old rollup is gone")
        XCTAssertNil(try kit.scope().due, "a passed due time is cleared")
        XCTAssertEqual(kit.hooks, [], "nothing to announce")
        let before = try kit.totalChanges()
        XCTAssertEqual(try kit.pass(), 0)
        kit.f.now += 120 * minute
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.totalChanges(), before, "no write at all")
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 1, "only the first build")
    }

    /// Decision 3 at the request build. Catches: a queued rollup whose input went empty being
    /// sent, given an attempt, or leaving its old summary.
    func testEmptyInputAtTheRequestBuildIsSupersededUnsentAndDeletesTheSummary() throws {
        let kit = try Kit()
        let a = try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        try kit.pass(); try kit.send(simpleDay([ref]))
        // A second recap is the event that queues the next day (v2 step 11).
        let b = try kit.extracted([("the railing is ready", t0 + 10 * minute, t0 + 11 * minute)],
                                  extractionJSON(title: "Railing", items: [ItemSpec(text: "Railing is ready")]))
        kit.f.now += 31 * minute
        XCTAssertEqual(try kit.pass(), 1)
        // The input empties without a revision change reaching this job (a direct removal).
        try kit.f.write { db in
            try db.execute(sql: "UPDATE item SET owner_state='dropped'")
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key IN (?,?)", arguments: [String(a), String(b)])
        }
        kit.f.now = dayDue + minute
        XCTAssertNil(try kit.f.queue.prepare(jobID: try kit.latest().id, gate: { true }))
        let job = try kit.latest()
        XCTAssertEqual(job.state, "superseded"); XCTAssertNil(job.requestBody)
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [job.id]), 0)
        XCTAssertNil(try kit.summaryRev()); XCTAssertNil(try kit.scope().due)
    }

    /// R7. Catches: the refresh request carrying anything but the earliest future due time (21:00
    /// local on the day, then the week's end, 00:00 on the next Monday), or a pending request left
    /// with none due.
    func testRefreshRequestCarriesTheEarliestFutureDueTime() async throws {
        let kit = try Kit()
        _ = try kit.f.conversation(footings)
        let http = FakeProcessingHTTP { body, data in
            let text = input(of: data)
            if text.hasPrefix("DAY") || text.hasPrefix("WEEK") {
                let refs = text.split(separator: "\n").filter { $0.hasPrefix("i") }.map { String($0.prefix { $0 != " " }) }
                return (xai(text.hasPrefix("DAY") ? simpleDay(refs) : weekJSON([("Deck", refs)])), 200, [:])
            }
            return (xai(self.one), 200, [:])
        }
        try await kit.transport(http).run()
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(dayDue) / 1000), "21:00 on the day")
        kit.f.now = dayDue + minute
        try await kit.transport(http).run()
        XCTAssertNil(try kit.scope().due)
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(weekDue) / 1000), "the week's end, Monday 00:00")
        XCTAssertTrue(try kit.jobs("week", weekKey).isEmpty, "nothing was bought for the running week")
        kit.f.now = weekDue + minute
        try await kit.transport(http).run()
        XCTAssertNil(try kit.scope(weekKey).due)
        XCTAssertEqual(try kit.jobs("week", weekKey).map(\.state), ["done"], "the finished week is written once")
        XCTAssertEqual(kit.refresh.cancels, 1, "nothing due: the pending request is cancelled")
        // 21:00 is local to the store's zone, not UTC: New York is UTC-5 in November.
        let york = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let scopes = try XCTUnwrap(RollupScopes.scopes(day: dayKey, timeZone: york))
        XCTAssertEqual(scopes.dayDue, dayDue + 5 * 60 * minute)
        XCTAssertEqual(scopes.weekDue, weekDue + 5 * 60 * minute)
        XCTAssertEqual(RollupScopes.weekEnd(weekKey, timeZone: york), weekDue + 5 * 60 * minute)
        XCTAssertEqual(scopes.week, weekKey)
        XCTAssertEqual(RollupScopes.days(ofWeek: weekKey, timeZone: york), ["2026-11-09", "2026-11-10", "2026-11-11", "2026-11-12", "2026-11-13", "2026-11-14", "2026-11-15"])
        XCTAssertEqual(RollupScopes.days(ofWeek: "2026-W53", timeZone: york)?.first, "2026-12-28", "1 Jan 2026 is a Thursday: 53 ISO weeks")
        XCTAssertNil(RollupScopes.days(ofWeek: "2027-W53", timeZone: york), "2027 has 52")
        XCTAssertEqual(RollupScopes.days(ofWeek: "2026-W01", timeZone: york)?.first, "2025-12-29")
    }

    /// Decision 12. Catches: "On-device only" letting a due rollup be queued or sent, the
    /// scheduler clearing a due time or firing the hook, or any write by the pass at all.
    func testOnDeviceOnlyADueRollupCreatesNoRequestAndTheSchedulerWritesNothing() async throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        kit.f.now = dayDue + minute
        let onDevice = Flag(); onDevice.value = true
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        let transport = kit.transport(http, onDevice: onDevice)
        try await transport.run()  // the first pass of the transport recovers (no rows change)
        let before = try kit.totalChanges()
        try await transport.run()
        XCTAssertEqual(try kit.totalChanges(), before)
        XCTAssertEqual(http.uploads.count, 0)
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 0)
        XCTAssertEqual(try kit.scope().due, dayDue)
        XCTAssertEqual(kit.hooks, [])
        XCTAssertEqual(kit.refresh.submits.count + kit.refresh.cancels, 0)
        // Off again: the due time still in `due_at` runs.
        onDevice.value = false
        let http2 = FakeProcessingHTTP { _, data in
            let ref = try! kit.ref("Footings need 4 inches")
            return (xai(input(of: data).hasPrefix("WEEK") ? weekJSON([("Deck", [ref])]) : simpleDay([ref])), 200, [:])
        }
        try await kit.transport(http2).run()
        XCTAssertEqual(http2.uploads.count, 1, "one day; the running week waits until it is over")
        XCTAssertEqual(kit.hooks, [dayKey])
    }

    /// Catches: a line resolving to an item's later source instead of its first (start, end, then
    /// segment uid), the line's moment taken from another item, or a deleted item breaking the read.
    func testReadAPIResolvesEachLineToItsFirstItemsFirstSource() throws {
        let kit = try Kit()
        try kit.extracted(footings, extractionJSON(title: "Deck", items: [ItemSpec(text: "Two sources", chunks: ["c2", "c1"]), ItemSpec(text: "Later one", chunks: ["c2"])]))
        let two = try kit.ref("Two sources"), later = try kit.ref("Later one")
        try kit.pass()
        try kit.send(dayJSON([("Deck", [("Both", [two, later]), ("Later first", [later, two])])]))
        let store = RollupStore(store: kit.f.store)
        var day = try XCTUnwrap(try store.day(dayKey))
        XCTAssertEqual(day.sections[0].lines[0].moment, RollupStore.Anchor(segmentID: 1, startTime: t0, endTime: t0 + 5_000))
        XCTAssertEqual(day.sections[0].lines[1].moment, RollupStore.Anchor(segmentID: 1, startTime: t0 + 10_000, endTime: t0 + 15_000))
        XCTAssertEqual(day.sections[0].lines[0].items.map(\.uid), [try kit.uid("Two sources"), try kit.uid("Later one")])
        let laterID = try kit.itemID("Later one")
        try kit.f.write { try $0.execute(sql: "DELETE FROM item WHERE id=?", arguments: [laterID]) }
        day = try XCTUnwrap(try store.day(dayKey))
        XCTAssertEqual(day.sections[0].lines[1].items.map(\.itemID), [try kit.itemID("Two sources")], "a missing item is skipped")
        XCTAssertEqual(day.sections[0].lines[1].moment?.startTime, t0)
        XCTAssertNil(try store.day("2026-11-12"))
    }

    /// R67. Catches: a day's incomplete retry doubling from extraction's 8000 instead of 4000, a
    /// second retry, or a second `incomplete` not failing the job.
    func testIncompleteDayIsResentOnceWithItsCapDoubledThenFails() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        try kit.pass()
        let first = try kit.f.prepare(try kit.latest())
        XCTAssertEqual(first.outputCap, 4000); XCTAssertEqual(first.kind, .day)
        XCTAssertEqual(body(first.body)["max_output_tokens"] as? Int, 4000)
        XCTAssertEqual(try kit.f.respond(first, "", status: "incomplete"), .requeued)
        XCTAssertEqual(try kit.latest().outputCap, 8000)
        let second = try kit.f.prepare(try kit.latest())
        XCTAssertEqual(second.outputCap, 8000)
        XCTAssertEqual(body(second.body)["max_output_tokens"] as? Int, 8000)
        XCTAssertEqual(input(of: second.body), input(of: first.body), "the input is unchanged")
        XCTAssertEqual(try kit.f.respond(second, "", status: "incomplete"), .failed)
        XCTAssertEqual(try kit.latest().state, "failed")
    }

    /// Flow 5 order. Catches: a rollup sorted ahead of fallback redo or after a transcript
    /// replacement, weeks ahead of days, or the oldest target first.
    func testDueOrderPutsRollupsAfterFallbackRedoAndBeforeTranscriptReplacement() throws {
        let kit = try Kit()
        kit.f.queue.batchRouteLive = { _ in true } // Include batch fallbacks when checking live-pick order.
        let rows: [(String, String, String, String, String)] = [  // kind, target, reason, route, provider
            ("week", "2026-W45", "stale", "live", "xai"), ("extract", "9", "transcript_replaced", "batch", "openrouter"),
            ("day", "2026-11-10", "stale", "live", "xai"), ("week", "2026-W46", "stale", "live", "xai"),
            ("extract", "8", "fallback_redo", "live", "xai"), ("day", "2026-11-11", "stale", "live", "xai")]
        try kit.f.write { db in
            for (index, row) in rows.enumerated() {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                    VALUES(?,?,?,?,1,?,?,'queued',?,'m','low',1,1,0,0)
                    """, arguments: ["k\(index)", "g\(index)", row.0, row.1, row.2, row.3, row.4])
            }
        }
        XCTAssertEqual(try kit.f.queue.due().map { "\($0.kind):\($0.target)" },
                       ["extract:8", "day:2026-11-11", "day:2026-11-10", "week:2026-W46", "week:2026-W45", "extract:9"])
    }

    /// Catches: a rollup whose revision fell behind its scope's being sent, or given an attempt.
    func testJobBehindTheScopeRevisionAtTheRequestBuildIsSupersededUnsent() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        try kit.pass()
        let job = try kit.latest()
        try kit.edit("Footings need 4 inches")
        XCTAssertNil(try kit.f.queue.prepare(jobID: job.id, gate: { true }))
        let after = try XCTUnwrap(try kit.f.queue.job(id: job.id))
        XCTAssertEqual(after.state, "superseded"); XCTAssertFalse(after.desired); XCTAssertNil(after.requestBody)
        XCTAssertEqual(try kit.attempts(), 0)
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job_input WHERE job_id=?", [job.id]), 0)
    }

    /// Decision 11 and the 120K rule. Catches: an input over 120K estimated tokens being sent,
    /// truncated or given an attempt; the scheduler reviving the failed job at the same revision;
    /// or a new revision not getting a new key.
    func testInputOver120KFailsAsInputTooLargeAndIsNotQueuedAgainAtTheSameRevision() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        kit.f.queue.estimateTokens = { $0.hasPrefix("DAY ") ? 120_001 : 1 }
        try kit.pass()
        let job = try kit.latest()
        XCTAssertNil(try kit.f.queue.prepare(jobID: job.id, gate: { true }))
        let failed = try XCTUnwrap(try kit.f.queue.job(id: job.id))
        XCTAssertEqual(failed.state, "failed"); XCTAssertEqual(failed.error, "input_too_large"); XCTAssertNil(failed.requestBody)
        XCTAssertEqual(try kit.attempts(), 0)
        for hours in [1, 3, 30] {
            kit.f.now = t0 + Int64(hours) * 60 * minute
            XCTAssertEqual(try kit.pass(), 0, "not revived after \(hours) h")
        }
        XCTAssertEqual(try kit.jobs("day", dayKey).map(\.state), ["failed"])
        try kit.edit("Footings need 4 inches")
        XCTAssertEqual(try kit.pass(), 1, "a new revision is a new key")
        XCTAssertNotEqual(try kit.latest().key, job.key)
    }

    /// A failed rollup at 5 attempts: decision 11 at the scheduler, not only for the size rule.
    func testFailedRollupAfterFiveAttemptsIsNotQueuedAgainAtTheSameRevision() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        try kit.pass()
        for _ in 0..<5 {
            let job = try XCTUnwrap(try kit.jobs("day", dayKey).last { $0.state == "queued" })
            kit.f.now = max(kit.f.now, job.nextAttemptAt)
            let prepared = try kit.f.prepare(job)
            _ = try kit.f.queue.receive(prepared, .lost, pauses: kit.f.pauses)
        }
        XCTAssertEqual(try kit.latest().state, "failed")
        kit.f.now += 24 * 60 * minute
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.attempts(), 5)
    }

    /// Decision 10. Catches: a due time that was served and then written again by a later edit
    /// skipping the 30-minute rule, and the decision-2 clear followed by an edit forcing more
    /// (or fewer) than exactly one build.
    func testServedDueTimeWrittenAgainKeepsTheThirtyMinuteRuleAndTheDecision2ClearForcesOneBuild() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        kit.f.now = dayDue - 10 * minute
        XCTAssertEqual(try kit.pass(), 1); try kit.send(simpleDay([ref]))  // 20:50, current
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0); XCTAssertNil(try kit.scope().due, "decision 2"); XCTAssertEqual(kit.hooks, [dayKey])
        kit.f.now = dayDue + 2 * minute; try kit.edit("Footings need 4 inches"); try kit.changeGist()
        XCTAssertEqual(try kit.scope().due, dayDue, "bumpScopes writes the passed 21:00 again")
        kit.f.now = dayDue + 3 * minute
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: a day edit without a recap event does not force a build")
        kit.f.now = dayDue + 5 * minute; try kit.edit("Footings need 4 inches"); try kit.changeGist()
        XCTAssertEqual(try kit.scope().due, dayDue)
        kit.f.now = dayDue + 6 * minute
        XCTAssertEqual(try kit.pass(), 0, "served: the 30-minute rule decides")
        kit.f.now = dayDue + 32 * minute
        XCTAssertEqual(try kit.pass(), 0, "29 minutes after the 21:03 attempt")
        kit.f.now = dayDue + 34 * minute
        XCTAssertEqual(try kit.pass(), 0, "v2 step 11: the removed 30-minute refresh stays disabled")
    }

    /// P18's hook. Catches: the hook not firing, firing twice, firing on a build that lands
    /// before 21:00, or firing for a week.
    func testDayDueHookFiresOnceOnTheDueApplyAndOnceWhenCurrentAtTheDueTime() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        try kit.pass(); try kit.send(simpleDay([ref]))
        XCTAssertEqual(kit.hooks, [], "a build before 21:00 does not announce")
        kit.f.now = dayDue + minute
        try kit.pass()
        XCTAssertEqual(kit.hooks, [dayKey], "current at its due time (decision 2)")
        try kit.pass()
        XCTAssertEqual(kit.hooks, [dayKey])

        let stale = try Kit()
        try stale.extracted(footings, one)
        let staleRef = try stale.ref("Footings need 4 inches")
        stale.f.now = dayDue + minute
        XCTAssertEqual(try stale.pass(), 1)
        XCTAssertEqual(stale.hooks, [], "nothing before the due build applies")
        try stale.send(simpleDay([staleRef]))
        XCTAssertEqual(stale.hooks, [dayKey], "the due build applied")
        try stale.pass()
        XCTAssertEqual(stale.hooks, [dayKey])
        // The week: due clears, no hook.
        stale.f.now = weekDue + minute
        XCTAssertEqual(try stale.scheduler().pass(), 1, "the week is written once it is over")
        try stale.send(weekJSON([("Deck", [staleRef])]), kind: "week", key: weekKey)
        XCTAssertNil(try stale.scope(weekKey).due)
        XCTAssertEqual(stale.hooks, [dayKey])
    }

    /// Decision 2. Catches: a request made for a day that is already current at its due time.
    func testCurrentDayAtItsDueTimeMakesNoRequest() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        try kit.pass(); try kit.send(simpleDay([try kit.ref("Footings need 4 inches")]))
        let attempts = try kit.attempts()
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.attempts(), attempts)
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 1)
    }

    /// Catches: a week built before its due time without a request, or `requestWeek` held by the
    /// 30-minute rule.
    func testWeekIsBuiltOnlyWhenDueOrOnRequest() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        XCTAssertEqual(try kit.pass(), 1)
        XCTAssertTrue(try kit.jobs("week", weekKey).isEmpty, "2026-11-21: a running week is not written automatically")
        XCTAssertTrue(try kit.scheduler().requestWeek(weekKey), "an explicit request still builds it")
        XCTAssertFalse(try kit.scheduler().requestWeek(weekKey), "already queued")
        XCTAssertFalse(try kit.scheduler().requestWeek("2026-W99"))
        XCTAssertFalse(try kit.scheduler().requestWeek(dayKey))
    }

    /// Decision 13, measured. Catches nothing by itself; it records how many scopes the first
    /// pass queues over 30 earlier days with no rollups, for the orchestrator (P8-REPORT gaps).
    func testBacklogFirstPassOverThirtyEarlierDays() throws {
        let kit = try Kit()
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 10, day: 12)))
        try kit.f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,0,'00000000-0000-0000-0000-000000000001')")
            for offset in 0..<30 {
                let date = try XCTUnwrap(utc.date(byAdding: .day, value: offset, to: start))
                let c = utc.dateComponents([.year, .month, .day], from: date)
                let day = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
                let at = Int64(date.timeIntervalSince1970 * 1000) + 12 * 60 * minute
                let id = Int64(offset + 1)
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,?,'closed')", arguments: [id, at, at + 60_000, day])
                try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'xai','grok-4.7',1,1,'cloud',?)", arguments: [String(id), at])
                let run = db.lastInsertedRowID
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES(?,?,?,'fact',?,'high')", arguments: ["u\(id)", id, run, "Fact \(id)"])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')", arguments: [db.lastInsertedRowID, at, at + 1_000])
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"T\",\"gist\":\"G\"}',0,?)", arguments: [String(id), run])
                try kit.f.store.bumpScopes(db, day: day)
            }
        }
        kit.f.now = t0 - 122 * minute  // 2026-11-11 12:00 UTC, the day after the last one
        let queued = try kit.scheduler().pass()
        let days = try kit.f.count("SELECT count(*) FROM job WHERE kind='day'"), weeks = try kit.f.count("SELECT count(*) FROM job WHERE kind='week'")
        XCTAssertEqual(days, 30); XCTAssertEqual(weeks, 4, "W42 through W45 are over and written; the running W46 is not")
        XCTAssertEqual(queued, 34)
    }

    /// Catches: a task identifier missing from `BGTaskSchedulerPermittedIdentifiers`, `fetch` or
    /// `processing` missing, or `bluetooth-central` lost.
    func testInfoPlistDeclaresTheRefreshIdentifierAndFetchAndKeepsBluetooth() throws {
        let url = RepoFile.url("Config/Info.plist")
        // The checked-in plist spells the bundle id as $(RECAP_BUNDLE_ID); Xcode expands it at build time.
        let source = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "$(RECAP_BUNDLE_ID)", with: RecapIdentity.bundleID)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(source.utf8), format: nil) as? [String: Any])
        XCTAssertEqual(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String], [RecapIdentity.id("snapshot"), PendantPullBackground.identifier, ProcessingRefresh.identifier, RecapIdentity.id("claude.refresh"), TranscriptionCatchUp.identifier, RecapIdentity.id("import.*"), ContinuedTranscription.permittedIdentifier])
        XCTAssertEqual(ProcessingRefresh.identifier, RecapIdentity.id("processing.refresh"))
        XCTAssertEqual(TranscriptionCatchUp.identifier, RecapIdentity.id("transcription.catchup"))
        let modes = try XCTUnwrap(plist["UIBackgroundModes"] as? [String])
        XCTAssertTrue(modes.contains("fetch")); XCTAssertTrue(modes.contains("bluetooth-central"))
        XCTAssertTrue(modes.contains("processing")); XCTAssertTrue(modes.contains("remote-notification"))
    }
}

extension RollupTests {
    func testExtractionWaveCoalescesDayAndWeekAtLatestRevisionAndExplicitRefreshWorks() throws {
        let kit = try Kit()
        kit.f.now = t0 + 300_000
        try kit.extracted(footings, one)
        kit.f.now = t0 + 900_000
        let pending = try kit.f.conversation([("Other deck detail", t0 + 600_000, t0 + 605_000)])
        kit.f.now = t0 + 900_000
        XCTAssertEqual(try kit.pass(), 0, "no intermediate day rollup while extraction drains")
        XCTAssertTrue(try kit.jobs("day", dayKey).isEmpty)
        XCTAssertFalse(try kit.scheduler().requestWeek(weekKey), "explicit refresh also waits for pending extraction")
        try kit.f.extract(pending, one)
        XCTAssertEqual(try kit.pass(), 1)
        XCTAssertEqual(try kit.latest().inputRev, try kit.scope().rev)
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 1)
        XCTAssertEqual(try kit.pass(), 0)
    }
    func testAlreadyQueuedRoutineRollupAndDueDeliveryWaitForLatestWaveRevision() throws {
        let kit = try Kit()
        kit.f.now = t0 + 5 * minute
        try kit.extracted(footings, one)
        XCTAssertEqual(try kit.pass(), 1)
        let day = try kit.latest()
        kit.f.now = t0 + 900_000
        let pending = try kit.f.conversation([("New backlog item", t0 + 600_000, t0 + 605_000)])
        kit.f.now = t0 + 900_000
        XCTAssertNil(try kit.f.queue.prepare(jobID: day.id, gate: { true }))
        XCTAssertEqual(try kit.attempts(), 0)
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.scope().due, dayDue, "due delivery is retained while extraction drains")
        try kit.f.extract(pending, one)
        XCTAssertEqual(try kit.pass(), 1)
        XCTAssertEqual(try kit.latest().reason, "stale")
        XCTAssertNotNil(try kit.f.queue.prepare(jobID: kit.latest().id, gate: { true }), "the landed recap's day write is sent")
    }
}

// Notification deadlines are independent of extraction. RFR1 waits for active extraction
// even after the former settlement deadline; held/failed work does not hold usable material.
extension RollupTests {
    func testPermanentlyQueuedConversationCannotStarveDayRecapPastSettlementDeadline() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let ref = try kit.ref("Footings need 4 inches")
        let stuck = try kit.f.conversation([("Never settles", t0 + 600_000, t0 + 605_000)])
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 0, "healthy extraction wave still has time to settle")
        kit.scheduler().refresh()
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(dayDue + RollupJobs.settlementGrace) / 1000))
        kit.f.now = dayDue + RollupJobs.settlementGrace
        XCTAssertEqual(try kit.pass(), 0, "active extraction still holds the paid refresh after the old deadline")
        XCTAssertTrue(try kit.jobs("day", dayKey).isEmpty)
        XCTAssertNil(try RollupStore(store: kit.f.store).day(dayKey))
        XCTAssertEqual(try kit.f.desired(stuck).first?.state, "queued", "pending extraction was not paused or mutated")
        // The result lands: one day request, with all of the real inputs, becomes eligible.
        kit.f.now += RollupScheduler.interval
        try kit.f.extract(stuck, one)
        XCTAssertEqual(try kit.pass(), 1)
        let job = try kit.latest()
        let prepared = try kit.f.prepare(job)
        XCTAssertEqual(try kit.f.respond(prepared, simpleDay([ref])), .received)
        XCTAssertEqual(try kit.f.queue.applyReady(), 1)
        XCTAssertEqual(try kit.latest().state, "done")
        XCTAssertNotNil(try RollupStore(store: kit.f.store).day(dayKey))
        XCTAssertEqual(try kit.attempts(), 1)
    }

    func testPermanentlyPendingDeviceRedoAndHeldFailedWorkDoNotBlockForever() throws {
        for state in ["queued", "held", "failed"] {
            let kit = try Kit()
            try kit.extracted(footings, one)
            let stuck = try kit.f.conversation([("Device words", t0 + 600_000, t0 + 605_000)])
            try kit.f.write { db in
                try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'apple_fm','fm',1,1,'device',1)", arguments: [String(stuck)])
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [db.lastInsertedRowID, stuck])
                try db.execute(sql: "UPDATE job SET state=? WHERE kind='extract' AND target=?", arguments: [state, String(stuck)])
            }
            kit.f.now = dayDue + RollupJobs.settlementGrace
            if state == "queued" {
                XCTAssertEqual(try kit.pass(), 0, "active redo waits for its real result")
                XCTAssertTrue(try kit.jobs("day", dayKey).isEmpty)
            } else {
                XCTAssertEqual(try kit.pass(), 1, state)
                XCTAssertNotNil(try kit.f.queue.prepare(jobID: kit.latest().id, gate: { true }), state)
            }
        }
    }
}

// The week summary is written once, after the week is over.
extension RollupTests {
    /// Catches: an upgrade after the legacy Sunday 21:00 deadline passed failing to wake at the
    /// new Monday 00:00 week boundary.
    func testRefreshMigratesAWeeklyWakeFromSundayToMonday() throws {
        let kit = try Kit()
        _ = try kit.f.conversation(footings)
        let legacySundayDue = weekDue - 3 * 60 * minute
        try kit.f.write { db in
            try db.execute(sql: "UPDATE rollup_input SET due_at=? WHERE scope_key=?", arguments: [legacySundayDue, weekKey])
        }
        kit.f.now = legacySundayDue + minute
        kit.scheduler().refresh()
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(weekDue) / 1000), "the upgrade still wakes when the week is actually over")
    }

    /// Catches: a legacy Sunday-21:00 due_at losing the settlement wake after the week is over, so a week
    /// whose extraction was still settling at the Monday wake waited for some unrelated wake.
    func testLegacyWeekDueStillGetsItsSettlementWakeAfterTheWeekEnds() throws {
        let kit = try Kit()
        _ = try kit.f.conversation(footings)
        let legacySundayDue = weekDue - 3 * 60 * minute
        try kit.f.write { db in
            try db.execute(sql: "UPDATE rollup_input SET due_at=? WHERE scope_key=?", arguments: [legacySundayDue, weekKey])
        }
        kit.f.now = weekDue + minute
        let before = kit.refresh.submits.count
        kit.scheduler().refresh()
        XCTAssertEqual(kit.refresh.submits.count, before + 1, "a wake is still asked for")
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(weekDue + RollupJobs.settlementGrace) / 1000),
                       "the grace runs from the week's end, not from the legacy Sunday due time")
    }

    /// Catches: a recap on any day of a running week buying a week summary.
    func testRecapsDuringTheWeekQueueNoWeekSummary() throws {
        let kit = try Kit()
        for offset in 0..<5 {  // Wednesday to Sunday of W46
            let start = t0 + Int64(offset) * 24 * 60 * minute
            kit.f.now = start + 60 * minute
            try kit.extracted([("deck talk \(offset)", start, start + 5_000)],
                              extractionJSON(title: "Deck \(offset)", items: [ItemSpec(text: "Fact \(offset)")]))
            _ = try kit.scheduler().pass()
            kit.f.now += RollupScheduler.interval
            _ = try kit.scheduler().pass()
            XCTAssertTrue(try kit.jobs("week", weekKey).isEmpty, "day \(offset) of the running week")
        }
        kit.f.now = weekDue - minute  // Sunday 23:59
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind='week'"), 0)
        _ = try kit.scheduler().pass()
        XCTAssertEqual(try kit.f.count("SELECT count(*) FROM job WHERE kind='week'"), 0, "one minute before the week ends")
    }

    /// Catches: a finished week written more than once plus one follow-up, or late recaps buying
    /// one write each.
    func testFinishedWeekIsWrittenOnceAndLateRecapsBuyAtMostOneMore() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        kit.f.now = weekDue + minute
        _ = try kit.scheduler().pass()
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 1, "written at the first chance after the week ends")
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        _ = try kit.scheduler().pass()
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 1, "current: nothing more")
        // Three late recaps for the finished week, each landing well apart.
        for n in 0..<3 {
            kit.f.now += 2 * RollupScheduler.interval
            let start = t0 + Int64(n + 1) * 60 * minute
            try kit.extracted([("late words \(n)", start, start + 5_000)],
                              extractionJSON(title: "Late \(n)", items: [ItemSpec(text: "Late fact \(n)")]))
            _ = try kit.scheduler().pass()
            if let queued = try kit.jobs("week", weekKey).last(where: { $0.state == "queued" }) {
                XCTAssertEqual(queued.reason, "stale")
                try kit.send(weekJSON([]), kind: "week", key: weekKey)
            }
        }
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 2, "one write and one follow-up for the late recaps, not one per recap")
        XCTAssertEqual(try kit.attempts("week", weekKey), 2)
        XCTAssertTrue(try kit.scheduler().requestWeek(weekKey), "an explicit request is still served")
    }

    func testForgetCanRebuildAWeeklySummaryAfterTheFollowUpAllowance() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        kit.f.now = weekDue + minute
        _ = try kit.scheduler().pass()
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        kit.f.now += 2 * RollupScheduler.interval
        try kit.extracted([("late words", t0 + 60 * minute, t0 + 60 * minute + 5_000)],  // its own conversation, an hour after the footings
                          extractionJSON(title: "Late", items: [ItemSpec(text: "Late fact")]))
        _ = try kit.scheduler().pass()
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        XCTAssertEqual(try kit.jobs("week", weekKey).count, RollupJobs.weekWritesAfterEnd)

        // Forget invalidates the rollup and bumps its revision, but completed jobs remain as audit history.
        try kit.f.write { db in
            try db.execute(sql: "DELETE FROM summary WHERE scope='week' AND scope_key=?", arguments: [weekKey])
            try db.execute(sql: "UPDATE rollup_input SET rev=rev+1 WHERE scope_key=?", arguments: [weekKey])
        }
        kit.f.now += 2 * RollupScheduler.interval
        _ = try kit.scheduler().pass()
        XCTAssertEqual(try kit.jobs("week", weekKey).count, RollupJobs.weekWritesAfterEnd + 1,
                       "a missing summary is rebuilt even after the ordinary late-recap allowance")
    }
}

// Today is rewritten when the owner opens the app and it changed, at 21:00, and otherwise at most once per
// 30 minutes. It is never rewritten once per recap.
extension RollupTests {
    /// Catches: each recap of a busy day buying its own Today write, or the last recap of the day
    /// never reaching Today.
    func testRecapsThroughADayBuyAtMostOneDayWritePerThirtyMinutes() throws {
        let kit = try Kit()
        var writes: [Int64] = []
        for n in 0..<8 {  // one recap every 12 minutes for 95 minutes
            let start = t0 + Int64(n) * 12 * minute
            kit.f.now = start + 11 * minute
            try kit.extracted([("talk \(n)", start, start + 5_000)], extractionJSON(title: "Talk \(n)", items: [ItemSpec(text: "Fact \(n)")]))
            if try kit.pass() == 1 {
                writes.append(kit.f.now)
                try kit.send(dayJSON("Day \(n)", []))
            }
        }
        XCTAssertEqual(writes, [t0 + 11 * minute, t0 + 47 * minute, t0 + 83 * minute], "eight recaps, three writes: one per 30 minutes")
        XCTAssertEqual(try kit.f.count("SELECT dirty_recap FROM rollup_input WHERE scope_key=?", [dayKey]), 1, "the last recap is still owed")
        // The app is woken when the rule frees the owed write, so it lands with the app closed.
        kit.scheduler().refresh()
        XCTAssertEqual(kit.refresh.submits.last, Date(timeIntervalSince1970: Double(t0 + 113 * minute) / 1000))
        kit.f.now = t0 + 113 * minute
        XCTAssertEqual(try kit.pass(), 1, "the final write after the last recap of the day")
        try kit.send(dayJSON("Day final", []))
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.pass(), 0, "nothing new since: nothing more")
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 4)
        XCTAssertEqual(try kit.attempts(), 4)
    }

    /// Catches: opening the app leaving a changed Today stale for up to 30 minutes, an open with
    /// nothing new buying a write, or one open buying a write per later recap.
    func testOpeningTheAppRewritesAChangedDayOnce() throws {
        let kit = try Kit()
        let scheduler = kit.scheduler()
        try kit.extracted(footings, one)
        XCTAssertEqual(try scheduler.pass(), 1)
        try kit.send(dayJSON("Morning", []))
        kit.f.now += 2 * minute
        scheduler.noteOwnerOpened()
        XCTAssertEqual(try scheduler.pass(), 0, "an open with nothing new since the last write buys nothing")
        kit.f.now += 2 * minute
        try kit.extracted([("the railing is ready", t0 + 20 * minute, t0 + 21 * minute)],
                          extractionJSON(title: "Railing", items: [ItemSpec(text: "Railing is ready")]))
        XCTAssertEqual(try scheduler.pass(), 0, "the open was taken by the pass before the recap: it waits")
        kit.f.now += minute
        scheduler.noteOwnerOpened()
        XCTAssertEqual(try scheduler.pass(), 1, "opening the app writes the changed day now")
        try kit.send(dayJSON("With the railing", []))
        kit.f.now += minute
        try kit.extracted([("stain arrives friday", t0 + 40 * minute, t0 + 41 * minute)],
                          extractionJSON(title: "Stain", items: [ItemSpec(text: "Stain arrives Friday")]))
        XCTAssertEqual(try scheduler.pass(), 0, "that open was used: the next recap waits out the 30 minutes")
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 2)
        kit.f.now += minute
        scheduler.noteOwnerOpened()
        XCTAssertEqual(try scheduler.pass(), 1, "a later open writes it")
    }

    /// Catches: the 30-minute rule leaving the 21:00 evening recap on a day without its latest recap.
    func testTheEveningDueTimeWritesAHeldDayAtOnce() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        kit.f.now = dayDue - 15 * minute
        XCTAssertEqual(try kit.pass(), 1)
        try kit.send(dayJSON("Afternoon", []))
        kit.f.now = dayDue - 10 * minute
        try kit.extracted([("the railing is ready", t0 + 20 * minute, t0 + 21 * minute)],
                          extractionJSON(title: "Railing", items: [ItemSpec(text: "Railing is ready")]))
        XCTAssertEqual(try kit.pass(), 0, "held by the 30-minute rule")
        XCTAssertEqual(kit.hooks, [])
        kit.f.now = dayDue + minute
        XCTAssertEqual(try kit.pass(), 1, "21:00 writes the day with its latest recap at once")
        try kit.send(dayJSON("Evening", []))
        XCTAssertEqual(kit.hooks, [dayKey], "the evening recap is announced on the fresh day")
    }
}

// RFR1: compare purchased inputs, not broad scope revision counters.
extension RollupTests {
    func testRFR1UnrelatedRevisionBuysNoDayOrWeekAcrossReopen() throws {
        let kit = try Kit(onDisk: true)
        try kit.extracted(footings, one)
        _ = try kit.pass()
        _ = try kit.scheduler().requestWeek(weekKey)
        try kit.send(simpleDay([try kit.ref("Footings need 4 inches")]))
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        try kit.f.write { try kit.f.store.bumpScopes($0, day: dayKey) }
        kit.f.now += RollupScheduler.interval
        try kit.reopen()
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.attempts(), 1)
        XCTAssertEqual(try kit.attempts("week", weekKey), 1)
        XCTAssertLessThan(try XCTUnwrap(kit.summaryRev()), try kit.scope().rev,
            "v2 step 11: an unrelated broad revision does not refresh a finished day")
    }

    func testRFR1TodayWaitsForExtractionThenRefreshesExactlyOnce() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        _ = try kit.pass(); try kit.send(simpleDay([try kit.ref("Footings need 4 inches")]))
        kit.f.now += RollupScheduler.interval
        let pending = try kit.f.conversation([("New conversation", t0 + 600_000, t0 + 605_000)])
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertFalse(try kit.scheduler().requestWeek(weekKey), "manual refresh also waits for pending extraction")
        try kit.f.extract(pending, extractionJSON(title: "A real new recap", gist: "A new gist", items: []))
        _ = try kit.pass()
        XCTAssertEqual(try kit.jobs("day", dayKey).filter { $0.state == "queued" && $0.desired }.count, 1)
        try kit.send(dayJSON("Updated Today", []))
        XCTAssertEqual(try kit.pass(), 0)
        XCTAssertEqual(try kit.attempts(), 2)
    }

    func testRFR1UnrelatedBumpDuringFlightAppliesWithoutRepurchase() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        _ = try kit.pass()
        let prepared = try kit.f.prepare(kit.latest())
        try kit.f.write { try kit.f.store.bumpScopes($0, day: dayKey) }
        kit.f.now += RollupScheduler.interval
        _ = try kit.pass()
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 1)
        _ = try kit.f.respond(prepared, simpleDay([try kit.ref("Footings need 4 inches")]))
        _ = try kit.f.queue.applyReady()
        XCTAssertEqual(try kit.latest().state, "done")
        XCTAssertEqual(try kit.summaryRev(), try kit.scope().rev)
        XCTAssertEqual(try kit.attempts(), 1)
    }

    func testRFR1ForcedConversationLoopStopsOnlyThatItemAndRecordsCause() throws {
        let kit = try Kit(onDisk: true)
        let conversation = try kit.f.conversation(footings)
        let job = try XCTUnwrap(kit.f.desired(conversation).first)
        for _ in 0..<RefreshInputs.hourlyLimit {
            let prepared = try kit.f.prepare(try XCTUnwrap(kit.f.queue.job(id: job.id)))
            _ = try kit.f.queue.receive(prepared, .lost, pauses: kit.f.pauses)
            // Simulate the bug: retry limits are accidentally reset without an input change.
            try kit.f.write { try $0.execute(sql: "UPDATE job SET state='queued',attempts=0,error=NULL,next_attempt_at=0 WHERE id=?", arguments: [job.id]) }
            kit.f.now += 1
        }
        try kit.reopen()
        XCTAssertNil(try kit.f.queue.prepare(jobID: job.id, gate: { true }))
        XCTAssertEqual(try kit.f.queue.job(id: job.id)?.error, "unchanged_input_loop")
        let causes = try kit.f.database.queue.read { try RefreshInputs.causes($0) }
        XCTAssertEqual(causes.map(\.id), ["extract:\(conversation):1"])
        let other = try kit.f.conversation([("Other conversation", t0 + 600_000, t0 + 605_000)])
        XCTAssertNotNil(try kit.f.queue.prepare(jobID: XCTUnwrap(kit.f.desired(other).first).id, gate: { true }))
    }
}

extension RollupTests {
    func testRFR1ForcedDayLoopStopsAndRealInputChangeResumes() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        _ = try kit.pass()
        let day = try kit.latest()
        for _ in 0..<RefreshInputs.hourlyLimit {
            let prepared = try kit.f.prepare(try XCTUnwrap(kit.f.queue.job(id: day.id)))
            _ = try kit.f.queue.receive(prepared, .lost, pauses: kit.f.pauses)
            try kit.f.write { try $0.execute(sql: "UPDATE job SET state='queued',attempts=0,error=NULL,next_attempt_at=0 WHERE id=?", arguments: [day.id]) }
            kit.f.now += 1
        }
        XCTAssertNil(try kit.f.queue.prepare(jobID: day.id, gate: { true }))
        XCTAssertEqual(try kit.attempts(), RefreshInputs.hourlyLimit)
        XCTAssertEqual(try kit.f.database.queue.read { try RefreshInputs.causes($0).map(\.id) }, ["day:\(dayKey):1"])
        try kit.changeGist()
        try kit.f.write { try kit.f.store.bumpScopes($0, day: dayKey) }
        kit.f.now += RollupScheduler.interval
        _ = try kit.pass()
        XCTAssertNotNil(try kit.f.queue.prepare(jobID: kit.latest().id, gate: { true }))
        // A distinct real input is never limited by the unchanged-input guard.
        try kit.f.database.queue.write { db in
            for index in 0..<100 {
                XCTAssertTrue(try RefreshInputs.purchase(db, item: "day:normal:1", fingerprint: "input-\(index)", now: kit.f.now))
            }
        }
    }

    func testRFR1FinishedWeekAndGistOnlyEditDoesNotBuyWeek() throws {
        let kit = try Kit()
        let c = try kit.extracted(footings, one)
        kit.f.now = weekDue + minute
        XCTAssertEqual(try kit.scheduler().pass(), 2, "the day and the finished week")
        try kit.send(dayJSON("Day", []))
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        try kit.f.write { db in
            try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.gist','A real changed gist') WHERE scope='conversation' AND scope_key=?", arguments: [String(c)])
            try kit.f.store.bumpScopes(db, day: dayKey)
        }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.scheduler().pass(), 0, "v2 step 11: gist edits refresh neither day nor week without a recap event")
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 1)
    }
}

extension RollupTests {
    func testRFR1ChangedRenderedInputRefreshesEvenWithoutBroadRevisionBump() throws {
        let kit = try Kit()
        _ = try kit.extracted(footings, one)
        kit.f.now = weekDue + minute
        _ = try kit.pass()
        try kit.send(dayJSON("Day", []))
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        let before = try kit.scope().rev
        try kit.f.write { try $0.execute(sql: "UPDATE item SET text='A real changed item' WHERE text='Footings need 4 inches'") }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.scheduler().pass(), 1, "v2 step 11: rendered item edits refresh the finished week once more, but not the day")
        XCTAssertEqual(try kit.jobs("day", dayKey).count, 1)
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 2)
        XCTAssertEqual(try kit.scope().rev, before)
    }
}

// RFR1 audit: an unsent attempt is not a purchase, and a day older than rollups gets written.
extension RollupTests {
    func testRFR1AuditOfflineSendsNeverTripTheLoopGuard() throws {
        let kit = try Kit()
        let conversation = try kit.f.conversation(footings)
        let job = try XCTUnwrap(kit.f.desired(conversation).first)
        for attempt in 0..<(RefreshInputs.hourlyLimit + 4) {
            let prepared = try XCTUnwrap(try kit.f.queue.prepare(jobID: job.id, gate: { true }), "offline attempt \(attempt) must not stop the recap")
            _ = try kit.f.queue.receive(prepared, .offline, pauses: kit.f.pauses)
            kit.f.now += minute + 1
        }
        XCTAssertNotNil(try kit.f.queue.prepare(jobID: job.id, gate: { true }), "back online: the conversation is still sent")
        XCTAssertTrue(try kit.f.database.queue.read { try RefreshInputs.causes($0) }.isEmpty)
    }

    func testRFR1AuditDayOlderThanRollupsIsWrittenOnce() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        // Recorded before the rollup feature: recaps, but no rollup_input row and no day summary.
        try kit.f.write { try $0.execute(sql: "DELETE FROM rollup_input") }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.pass(), 1, "the unwritten day is built automatically")
        XCTAssertNil(try kit.scope().due, "no evening due time for a backfilled day")
        try kit.send(simpleDay([try kit.ref("Footings need 4 inches")]))
        XCTAssertNotNil(try RollupStore(store: kit.f.store).day(dayKey))
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.pass(), 0, "written once, not again")
        XCTAssertEqual(try kit.attempts(), 1)
        XCTAssertEqual(kit.hooks, [])
    }
}

// Audit 2 #16: a rename or a time-zone change used to re-buy every past week at once.
extension RollupTests {
    private func weekFingerprints(_ kit: Kit, zone: TimeZone) throws -> (rendered: String, content: String) {
        try kit.f.database.queue.read { db in
            let material = try XCTUnwrap(try RollupInputBuilder.collect(db, key: weekKey, timeZone: zone))
            return (RollupInputBuilder.fingerprint(material, timeZone: zone), RollupInputBuilder.contentFingerprint(material))
        }
    }

    /// Catches: the week's identity following the phone's zone instead of what it says.
    func testAudit2WeekContentIgnoresTheZoneTheTimesAreShownIn() throws {
        let kit = try Kit()
        try kit.extracted(footings, one)
        let utc = try weekFingerprints(kit, zone: TimeZone(secondsFromGMT: 0)!)
        let away = try weekFingerprints(kit, zone: TimeZone(secondsFromGMT: 5 * 3600)!)
        XCTAssertNotEqual(utc.rendered, away.rendered, "the sent text shows times in the phone's zone")
        XCTAssertEqual(utc.content, away.content, "a trip does not change what the week says")
    }

    /// Catches: renaming a person or topic re-buying the weeks they appear in, or a real item
    /// change no longer refreshing the week.
    func testAudit2RenameBuysNoWeekButARealChangeStillDoes() throws {
        let kit = try Kit()
        try kit.extracted(footings, extractionJSON(title: "Deck footing plan", gist: "Dan and I agreed on footings",
                                                   people: [("np1", "Dan")], threads: [("nt1", "Deck rebuild")],
                                                   items: [ItemSpec(text: "Footings need 4 inches", person: "np1", thread: "nt1")]))
        kit.f.now = weekDue + minute
        XCTAssertEqual(try kit.scheduler().pass(), 2)
        try kit.send(dayJSON("Day", []))
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        let zone = TimeZone(secondsFromGMT: 0)!
        let before = try weekFingerprints(kit, zone: zone)
        try kit.f.write { db in
            try db.execute(sql: "UPDATE person SET name='Daniel' WHERE name='Dan'")
            try db.execute(sql: "UPDATE thread SET title='Back deck' WHERE title='Deck rebuild'")
        }
        let renamed = try weekFingerprints(kit, zone: zone)
        XCTAssertNotEqual(renamed.rendered, before.rendered, "the rename shows in the sent text")
        XCTAssertEqual(renamed.content, before.content)
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.scheduler().pass(), 0, "a rename alone buys no week")
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 1)

        try kit.f.write { try $0.execute(sql: "UPDATE item SET text='A real changed item' WHERE text='Footings need 4 inches'") }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.scheduler().pass(), 1, "a real item change still refreshes the week")
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 2)
        let prepared = try kit.f.prepare(try kit.latest("week", weekKey))
        XCTAssertTrue(input(of: prepared.body).contains("\"Daniel\""), "the refresh carries the new name")
    }

    /// Catches: a week built before #16 (no saved content identity) being re-bought on upgrade.
    func testAudit2WeekBuiltBeforeTheFixRecordsItsContentWithoutBuying() throws {
        let kit = try Kit()
        try kit.extracted(footings, extractionJSON(title: "Deck footing plan", people: [("np1", "Dan")],
                                                   items: [ItemSpec(text: "Footings need 4 inches", person: "np1")]))
        kit.f.now = weekDue + minute
        XCTAssertEqual(try kit.scheduler().pass(), 2)
        try kit.send(dayJSON("Day", []))
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        // As an older build saved it: the rendered fingerprint only.
        try kit.f.write { db in
            let run = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT run_id FROM summary WHERE scope='week' AND scope_key=?", arguments: [weekKey]))
            let rendered = try XCTUnwrap(try RefreshInputs.built(db, scope: weekKey, run: run))
            try RefreshInputs.saveBuilt(db, scope: weekKey, run: run, fingerprint: rendered)
        }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.scheduler().pass(), 0)
        try kit.f.write { try $0.execute(sql: "UPDATE person SET name='Daniel' WHERE name='Dan'") }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try kit.scheduler().pass(), 0, "the identity recorded on the first pass absorbs a later rename")
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 1)
    }
}

// SCAN1: between full scans a pass reads only days with an event and weeks a trigger marked.
// Each test keeps one scheduler, as the app does, so passes after the first are incremental.
extension RollupTests {
    private func touched(_ kit: Kit) throws -> Set<String> {
        Set(try kit.f.rows("SELECT scope_key FROM rollup_touch").map { $0["scope_key"] as String })
    }
    private func clearTouched(_ kit: Kit) throws { try kit.f.write { try $0.execute(sql: "DELETE FROM rollup_touch") } }
    /// A finished week written once, with its day, under one scheduler that has run its full scan.
    private func writtenWeek() throws -> (Kit, RollupScheduler) {
        let kit = try Kit()
        let scheduler = kit.scheduler()
        try kit.extracted(footings, one)
        kit.f.now = weekDue + minute
        XCTAssertEqual(try scheduler.pass(), 2)
        XCTAssertTrue(scheduler.lastScan.full, "the first pass after launch reads everything")
        try kit.send(dayJSON("Day", []))
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 0)
        XCTAssertFalse(scheduler.lastScan.full)
        return (kit, scheduler)
    }

    /// Catches: a later migration that rebuilds `job`, `conversation`, `summary`, `item` or `rollup_input` by
    /// DROP and RENAME, which silently drops that table's `rollup_touch_*` triggers (#984 L1).
    func testSCAN1TriggersSurviveEveryMigration() throws {
        let kit = try Kit()
        let names = Set(try kit.f.rows("SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'rollup_touch_%'").map { $0["name"] as String })
        let expected: Set<String> = ["conversation_i", "conversation_u", "conversation_d", "summary_i", "summary_u", "summary_d",
                                     "item_i", "item_u", "item_d", "rollup_input_i", "rollup_input_u", "job_u"].map { "rollup_touch_" + $0 }.reduce(into: []) { $0.insert($1) }
        XCTAssertEqual(names, expected)
    }

    /// Catches: a pass still reading every week, or a settled week keeping its marker.
    func testSCAN1ACurrentWeekIsNotReadAgainUntilSomethingInItChanges() throws {
        let (kit, scheduler) = try writtenWeek()
        XCTAssertEqual(try touched(kit), [], "a current week keeps no marker")
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 0)
        XCTAssertEqual(scheduler.lastScan, .init(full: false, scopes: []), "nothing changed: nothing is read")

        // A raw edit no store method made: the trigger still marks the day, and the week is read.
        try kit.f.write { try $0.execute(sql: "UPDATE item SET text='Footings need 6 inches' WHERE text='Footings need 4 inches'") }
        XCTAssertEqual(try touched(kit), [dayKey])
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 1, "the changed finished week buys its one follow-up write")
        XCTAssertEqual(scheduler.lastScan.scopes, [weekKey])
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 2)
    }

    /// Catches: a write path that changes what a week says without marking it, which before
    /// SCAN1 only the full scan of every week on every pick caught.
    func testSCAN1EveryWriteThatChangesAWeekMarksIt() throws {
        let kit = try Kit()
        let a = try kit.extracted(footings, extractionJSON(title: "Deck footing plan", people: [("np1", "Dan")],
                                                           items: [ItemSpec(text: "Footings need 4 inches", person: "np1"), ItemSpec(text: "Posts are cedar")]))
        XCTAssertEqual(try touched(kit), [dayKey, weekKey], "a new recap marks its day and, through its bump, its week")
        let later = "2026-11-12"
        let paths: [(String, Set<String>, () throws -> Void)] = [
            ("item edit (owner)", [dayKey, weekKey], { try kit.edit("Footings need 4 inches") }),
            ("item text, raw", [dayKey], { try kit.f.write { try $0.execute(sql: "UPDATE item SET text='Posts are pine' WHERE text='Posts are cedar'") } }),
            ("item person", [dayKey], { try kit.f.write { try $0.execute(sql: "UPDATE item SET person_id=NULL WHERE text='Posts are pine'") } }),
            ("item dropped (owner)", [dayKey, weekKey], { try kit.f.store.drop(uid: try kit.uid("Posts are pine")) }),
            ("recap text (gist)", [dayKey], { try kit.changeGist() }),
            ("recap title", [dayKey], { try kit.f.write { try $0.execute(sql: "UPDATE summary SET body=json_set(body,'$.title','New title') WHERE scope='conversation'") } }),
            ("conversation moved to another day", [dayKey, later], { try kit.f.write { try $0.execute(sql: "UPDATE conversation SET day=? WHERE id=?", arguments: [later, a]) } }),
            ("conversation set aside as ambient", [later], { try kit.f.write { try $0.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [a]) } }),
            ("item deleted", [later], { try kit.f.write { try $0.execute(sql: "DELETE FROM item WHERE text='Posts are pine'") } }),
            ("recap deleted", [later], { try kit.f.write { try $0.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(a)]) } }),
            ("week summary deleted", [weekKey], { try kit.f.write { db in
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) SELECT 'week',?,'{}',1,run_id FROM item LIMIT 1", arguments: [weekKey])
                try db.execute(sql: "DELETE FROM rollup_touch")
                try db.execute(sql: "DELETE FROM summary WHERE scope='week'")
            } }),
            ("scope revision bump", [weekKey], { try kit.f.write { try $0.execute(sql: "UPDATE rollup_input SET rev=rev+1 WHERE scope_key=?", arguments: [weekKey]) } }),
        ]
        for (name, expected, write) in paths {
            try clearTouched(kit)
            try write()
            XCTAssertEqual(try touched(kit), expected, name)
        }
        // What a week does not say marks nothing: a rename (weeks compare ids) and an evidence quote.
        try clearTouched(kit)
        try kit.f.write { db in
            try db.execute(sql: "UPDATE person SET name='Daniel' WHERE name='Dan'")
            try db.execute(sql: "UPDATE item SET evidence='quoted again'")
        }
        XCTAssertEqual(try touched(kit), [])
    }

    /// Catches (agy audit): a day request retired unsent after the pass consumed its marker, which
    /// left a never-written day unread until the next full scan.
    func testSCAN1ARequestRetiredUnsentMarksItsScopeAgain() throws {
        let kit = try Kit()
        let scheduler = kit.scheduler()
        try kit.extracted(footings, one)
        XCTAssertEqual(try scheduler.pass(), 1)
        try kit.f.write { try $0.execute(sql: "UPDATE rollup_input SET rev=rev+1 WHERE scope_key=?", arguments: [dayKey]) }
        XCTAssertEqual(try scheduler.pass(), 0, "the request is still queued")
        XCTAssertFalse(scheduler.lastScan.full)
        try kit.f.write { try $0.execute(sql: "UPDATE job SET state='superseded' WHERE kind='day' AND state='queued'") }
        XCTAssertTrue(try touched(kit).contains(dayKey), "retiring the request marks its day")
        XCTAssertEqual(try scheduler.pass(), 1, "the day is owed and bought again")
        XCTAssertFalse(scheduler.lastScan.full)
    }

    /// Catches: a week held by the 30-minute rule losing its marker, so the late recap that
    /// changed it is never written.
    func testSCAN1AHeldWeekIsReadAgainWhenTheHoldEndsWithoutANewEdit() throws {
        let (kit, scheduler) = try writtenWeek()
        // The week was attempted at weekDue + minute; a late recap lands four minutes later.
        kit.f.now = weekDue + 5 * minute
        try kit.extracted([("late words", t0 + 60 * minute, t0 + 60 * minute + 5_000)],
                          extractionJSON(title: "Late", items: [ItemSpec(text: "Late fact")]))
        _ = try scheduler.pass()
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 1, "inside the 30 minutes")
        XCTAssertEqual(try touched(kit), [weekKey], "the held week keeps its marker")
        kit.f.now = weekDue + minute + RollupScheduler.interval
        _ = try scheduler.pass()
        XCTAssertFalse(scheduler.lastScan.full)
        XCTAssertEqual(try kit.jobs("week", weekKey).count, 2, "written once the hold ends, with no new edit")
    }

    /// Catches (Bugbot): a finished week whose due time passed but that settled without clearing it
    /// (writes spent, or a failed request) being read again on every pick between full scans.
    func testSCAN1APastDueWeekThatSettledIsNotReadOnEveryPick() throws {
        let (kit, scheduler) = try writtenWeek()
        try kit.f.write { try $0.execute(sql: "UPDATE item SET text='Footings need 6 inches' WHERE text='Footings need 4 inches'") }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 1, "the one follow-up write")
        try kit.send(weekJSON([]), kind: "week", key: weekKey)
        try kit.f.write { try $0.execute(sql: "UPDATE item SET text='Footings need 8 inches' WHERE text='Footings need 6 inches'") }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 0, "the week's writes are spent")
        let late = kit.f.now - minute
        try kit.f.write { db in
            try db.execute(sql: "UPDATE rollup_input SET due_at=? WHERE scope_key=?", arguments: [late, weekKey])
            try db.execute(sql: "DELETE FROM rollup_touch")
        }
        kit.f.now += minute
        XCTAssertEqual(try scheduler.pass(), 0)
        XCTAssertEqual(scheduler.lastScan, .init(full: false, scopes: [weekKey]), "a passed due time is read once")
        XCTAssertEqual(try kit.scope(weekKey).due, late, "settling leaves the due time as it was")
        kit.f.now += minute
        XCTAssertEqual(try scheduler.pass(), 0)
        XCTAssertEqual(scheduler.lastScan, .init(full: false, scopes: []), "and not again until something marks the week")
        try kit.f.write { try $0.execute(sql: "UPDATE rollup_input SET rev=rev+1 WHERE scope_key=?", arguments: [weekKey]) }
        kit.f.now += minute
        _ = try scheduler.pass()
        XCTAssertEqual(scheduler.lastScan.scopes, [weekKey], "a marker reads it again")
    }

    /// Catches: a missed marker leaving a week stale forever. The full scan once a day, and after
    /// a settings change, is the safety net.
    func testSCAN1AMissedMarkerIsCaughtByTheDailyFullScan() throws {
        let (kit, scheduler) = try writtenWeek()
        try kit.f.write { db in
            try db.execute(sql: "UPDATE item SET text='A change nobody marked' WHERE text='Footings need 4 inches'")
            try db.execute(sql: "DELETE FROM rollup_touch")
        }
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 0, "between full scans an unmarked week is not read")
        kit.f.now += RollupScheduler.fullScanInterval
        XCTAssertEqual(try scheduler.pass(), 1, "the daily full scan finds it")
        XCTAssertTrue(scheduler.lastScan.full)
        kit.f.now += minute
        _ = try scheduler.pass()
        XCTAssertFalse(scheduler.lastScan.full)
        kit.persisted.value.model = "another-model"
        _ = try scheduler.pass()
        XCTAssertTrue(scheduler.lastScan.full, "a settings change reads everything once")
    }

    /// Catches: an incremental pass skipping a day's own events (a new recap, its 21:00 due time).
    func testSCAN1DaysStillActOnTheirOwnEventsBetweenFullScans() throws {
        let kit = try Kit()
        let scheduler = kit.scheduler()
        try kit.extracted(footings, one)
        XCTAssertEqual(try scheduler.pass(), 1)
        try kit.send(dayJSON("Morning", []))
        kit.f.now += RollupScheduler.interval
        XCTAssertEqual(try scheduler.pass(), 0)
        XCTAssertFalse(scheduler.lastScan.full)
        try kit.extracted([("the railing is ready", t0 + 20 * minute, t0 + 21 * minute)],
                          extractionJSON(title: "Railing", items: [ItemSpec(text: "Railing is ready")]))
        XCTAssertEqual(try scheduler.pass(), 1, "a new recap buys its day")
        try kit.send(dayJSON("With the railing", []))
        kit.f.now = dayDue + minute
        XCTAssertEqual(try scheduler.pass(), 0)
        XCTAssertFalse(scheduler.lastScan.full)
        XCTAssertEqual(kit.hooks, [dayKey], "the 21:00 hook fires from an incremental pass")
    }
}

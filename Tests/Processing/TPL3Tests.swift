import XCTest
import GRDB
@testable import Recap

final class TPL3Tests: XCTestCase {
    /// TPL4: the default template sets the format of the one recap, not a second write-up. A routine's template
    /// takes precedence, and existing rows keep their format.
    func testDefaultTemplateIsTheFormatOfTheOneRecap() throws {
        let f = try QueueFixture()
        let store = RecapTemplateStore(database: f.database)
        let hour: Int64 = 3_600_000
        let before = try f.conversation([("before any default", t0, t0 + 1_000)])
        let workshop = try store.create(name: "Workshop", outline: "Outline · Exercises")
        let other = try store.create(name: "Class", outline: "Lesson · Homework")
        try store.setWriteDefault(workshop.uid)
        let after = try f.conversation([("with a default", t0 + hour, t0 + hour + 1_000)])
        try f.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,priority,template_uid) VALUES('r',?,?,0,?)",
                           arguments: [t0 + 2 * hour, t0 + 3 * hour, other.uid])
        }
        let routine = try f.conversation([("in a routine", t0 + 2 * hour + 10_000, t0 + 2 * hour + 11_000)])
        try store.setWriteDefault(nil)
        let cleared = try f.conversation([("default cleared", t0 + 4 * hour, t0 + 4 * hour + 1_000)])
        let rows = try f.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,template_name,template_outline FROM conversation").reduce(into: [Int64: [String?]]()) {
                $0[$1["id"] as Int64] = [$1["template_name"], $1["template_outline"]]
            }
        }
        let builtIn = try XCTUnwrap(store.all().first { $0.role == .conversation })
        XCTAssertEqual(rows[before], [builtIn.name, builtIn.outline], "a row made before the choice keeps its format")
        XCTAssertEqual(rows[after], ["Workshop", "Outline · Exercises"], "the default is the format of the one recap")
        XCTAssertEqual(rows[routine], ["Class", "Lesson · Homework"], "a routine's template wins over the default")
        XCTAssertEqual(rows[cleared], [builtIn.name, builtIn.outline])
        XCTAssertEqual(Set(rows.keys).count, 4)
    }

    func testDefaultOrderDuplicateAndDeletionPersist() throws {
        let f = try QueueFixture(onDisk: true)
        var store = RecapTemplateStore(database: f.database)
        let a = try store.create(name: "A", outline: "One"), b = try store.create(name: "B", outline: "Two")
        try store.setWriteDefault(a.uid); XCTAssertEqual(try store.writeDefault()?.uid, a.uid)
        let copy = try store.duplicate(a); XCTAssertNotEqual(copy.uid, a.uid); XCTAssertEqual(copy.outline, a.outline)
        try store.moveNamed(fromOffsets: IndexSet(integer: 1), toOffset: 0); XCTAssertEqual(try store.all().filter { $0.role == nil }.first?.uid, b.uid)
        let last = try store.create(name: "Last", outline: "Three")
        XCTAssertEqual(try store.all().filter { $0.role == nil }.last?.uid, last.uid, "new templates append after the saved order")
        try f.write { try $0.execute(sql: "UPDATE recap_template SET list_order=99 WHERE uid IN (?,?)", arguments: [a.uid, copy.uid]) }
        XCTAssertEqual(Array(try store.all().filter { $0.role == nil }.suffix(2).map(\.uid)), [a.uid, copy.uid], "tied order values use stable database-id order")
        try f.reopen()
        store = RecapTemplateStore(database: f.database)
        XCTAssertEqual(try store.writeDefault()?.uid, a.uid, "the default must survive an actual database relaunch")
        let ruleDefaults = UserDefaults(suiteName: "TPL3Tests.\(UUID().uuidString)")!
        try store.delete(uid: a.uid, rules: RecordingRuleStore(defaults: ruleDefaults)); XCTAssertNil(try store.writeDefault())
    }

    func testOnlyLiveBuiltConversationsAreAutomaticCandidates() throws {
        let f = try QueueFixture()
        let live = try f.conversation([("captured here", t0, t0 + 1_000)])
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at)
                VALUES(91,'import-91','audio','picker',?,'owner','ready',0)
                """, arguments: [t0 + 2_000])
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,import_id) VALUES(?,?,'2026-11-11','closed',91)", arguments: [t0 + 2_000, t0 + 3_000])
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-11','closed')", arguments: [t0 + 4_000, t0 + 5_000])
        }
        let flags = try f.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,automatic_template_eligible FROM conversation ORDER BY id").reduce(into: [Int64: Int]()) {
                $0[$1["id"] as Int64] = $1["automatic_template_eligible"]
            }
        }
        XCTAssertEqual(flags[live], 1)
        XCTAssertEqual(flags.values.filter { $0 == 0 }.count, 2, "imported and restored/synced rows are never automatic")
    }

    func testRebuildAllUsesTheRealNonLiveBuilderPath() throws {
        let f = try QueueFixture()
        _ = try f.conversation([("rebuilt words", t0, t0 + 1_000)])
        try ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings }).rebuildAll()
        let flags = try f.database.queue.read { db in
            try Int.fetchAll(db, sql: "SELECT automatic_template_eligible FROM conversation")
        }
        XCTAssertFalse(flags.isEmpty)
        XCTAssertTrue(flags.allSatisfy { $0 == 0 })
    }

    func testLiveBuilderSplitOfClosedRowIsNotAutomaticCandidate() throws {
        let f = try QueueFixture()
        _ = try f.conversation([("left", t0, t0 + 1_000), ("right", t0 + 70_000, t0 + 71_000)])
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET state='closed', automatic_template_eligible=0")
            try db.execute(sql: "UPDATE transcript_chunk SET start_time=start_time+200000, end_time=end_time+200000 WHERE text='right'")
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) SELECT segment_id,'replaced',CAST(round(MIN(start_time)*1000) AS INTEGER),CAST(round(MAX(end_time)*1000) AS INTEGER),0 FROM transcript_chunk")
            try f.builder.drain(db)
        }
        let flags = try f.database.queue.read { try Int.fetchAll($0, sql: "SELECT automatic_template_eligible FROM conversation") }
        XCTAssertGreaterThan(flags.count, 1)
        XCTAssertTrue(flags.allSatisfy { $0 == 0 }, "rows split from a closed/swapped conversation must remain ineligible")
    }
}

import XCTest
import GRDB
@testable import Recap

final class AskTemplateActionTests: XCTestCase {
    typealias Fixture = AskRecapActionsTests.Fixture
    func action(_ f: Fixture, uid: String = "", name: String = "Meetings", outline: String = "Decisions · Follow-ups · People · Open questions") throws -> AskAction {
        try f.action(.saveTemplate, ["uid": uid, "name": name, "outline": outline])
    }
    func template(_ f: Fixture, _ uid: String) throws -> RecapTemplate? {
        try f.queue.database.queue.read { try RecapTemplateStore(database: f.queue.database).template($0, uid: uid) }
    }
    func testMigrationKeepsExistingCardsAndAcceptsTemplateReceipt() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("migration.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "askr-recap-actions")
        try old.queue.write { db in
            let exchange = try AskStore(database: old).beginExchange(db, threadID: nil, question: "Keep", scope: .everything, scopeLabel: "")
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES('old',?,'combine_conversations','Kept','payload','Before')", arguments: [exchange.exchangeID])
        }
        let before = try old.queue.read { try Row.fetchAll($0, sql: "SELECT uid,exchange_id,kind,title,start,\"end\",target,state,detail FROM ask_action") }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.write { db in
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT uid,exchange_id,kind,title,start,\"end\",target,state,detail FROM ask_action"), before)
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title) SELECT 'template',exchange_id,'save_recap_template','Meetings' FROM ask_action WHERE uid='old'")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try migrated.queue.close()
    }
    func testToolSavesImmediatelyAndUndoRemovesTemplate() throws {
        let f = try Fixture(), before = try f.queue.count("SELECT count(*) FROM recap_template")
        let proposed = try action(f, outline: "Decisions\nFollow-ups: keep them brief"), plan = try AskTemplatePlan.decode(proposed)
        XCTAssertEqual(proposed.state, "added")
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM recap_template"), before + 1)
        try f.registry.undo(uid: proposed.uid)
        XCTAssertNil(try template(f, plan.uid))
        XCTAssertEqual(try f.saved(proposed).state, "undone")
    }
    func testCreateApplyOnceDefaultIsolationAndUndoNoJobsOrRevisionChanges() throws {
        let f = try Fixture(), id = try f.completed()
        let defaults = try RecapTemplateStore(database: f.queue.database).defaults()
        let oldJobs = try f.queue.count("SELECT count(*) FROM job")
        let oldRevision = try f.queue.count("SELECT transcript_rev FROM conversation WHERE id=\(id)")
        let proposed = try action(f), plan = try AskTemplatePlan.decode(proposed)
        try f.registry.apply(uid: proposed.uid)
        let first = try f.saved(proposed)
        try f.registry.apply(uid: proposed.uid)
        XCTAssertEqual(try f.saved(proposed).target, first.target)
        XCTAssertEqual(try template(f, plan.uid), plan.after)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM recap_template"), 3)
        XCTAssertEqual(try RecapTemplateStore(database: f.queue.database).defaults(), defaults)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM job"), oldJobs)
        XCTAssertEqual(try f.queue.count("SELECT transcript_rev FROM conversation WHERE id=\(id)"), oldRevision)
        try f.registry.undo(uid: proposed.uid)
        try f.registry.undo(uid: proposed.uid)
        XCTAssertNil(try template(f, plan.uid))
        XCTAssertEqual(try f.saved(proposed).state, "undone")
    }
    func testEditNamedAndBothDefaultsPreservesUIDRoleAndUndo() throws {
        let f = try Fixture(), creation = try action(f)
        try f.registry.apply(uid: creation.uid)
        let uid = try AskTemplatePlan.decode(creation).uid
        for target in [uid, RecapTemplates.uid(.conversation), RecapTemplates.uid(.day)] {
            let before = try XCTUnwrap(template(f, target))
            let name = before.role == nil ? "Team meetings" : before.name
            let proposed = try action(f, uid: target, name: name, outline: "People · Decisions")
            XCTAssertTrue(proposed.detail.contains("Edit \(before.name)"))
            XCTAssertTrue(proposed.detail.contains("Before\nName: \(before.name)\nOutline:\n\(before.outline)"))
            try f.registry.apply(uid: proposed.uid)
            let after = try XCTUnwrap(template(f, target))
            XCTAssertEqual(after.uid, before.uid); XCTAssertEqual(after.role, before.role)
            XCTAssertEqual(after.name, name); XCTAssertEqual(after.outline, "People · Decisions")
            try f.registry.undo(uid: proposed.uid)
            XCTAssertEqual(try template(f, target), before)
        }
    }
    func testStaleEditedAndDeletedTargetsAndUndoNeverOverwrite() throws {
        // PPL5 (#112): Ask saves a template at once, so no card waits to be applied over a newer edit.
        // A repeated apply is a no-op, and Undo refuses once the owner edited or deleted the template.
        let f = try Fixture(), store = RecapTemplateStore(database: f.queue.database)
        let proposed = try action(f, uid: RecapTemplates.uid(.conversation), name: RecapTemplates.conversationName)
        XCTAssertEqual(proposed.state, "added")
        try store.save(.conversation, outline: "People")
        try f.registry.apply(uid: proposed.uid)
        XCTAssertThrowsError(try f.registry.undo(uid: proposed.uid))
        XCTAssertEqual(try store.template(.conversation).outline, "People")
        XCTAssertEqual(try f.saved(proposed).state, "added")
        let create = try action(f)
        let uid = try AskTemplatePlan.decode(create).uid
        let edit = try action(f, uid: uid, outline: "Decisions")
        try f.queue.database.queue.write { try store.removeCreated($0, uid: uid) }
        try f.registry.apply(uid: edit.uid)
        XCTAssertThrowsError(try f.registry.undo(uid: edit.uid))
        XCTAssertNil(try template(f, uid))
        let applied = try action(f, uid: RecapTemplates.uid(.day), name: RecapTemplates.nightlyName)
        try f.registry.apply(uid: applied.uid)
        try store.save(.day, outline: "People")
        XCTAssertThrowsError(try f.registry.undo(uid: applied.uid))
        XCTAssertEqual(try store.template(.day).outline, "People")
    }
    func testInvalidLimitsMissingTargetsAndDefaultRenameProduceNoCard() throws {
        let f = try Fixture()
        var state = AskTools.State()
        let tools = AskTools(database: f.queue.database, asks: AskStore(database: f.queue.database))
        let invalid: [(String,String,String)] = [
            ("", "", "Decisions"), ("", String(repeating: "a", count: 41), "Decisions"),
            ("", String(repeating: " ", count: 40) + "A", "Decisions"),
            ("", "Meetings", ""), ("", "Meetings", String(repeating: "a", count: 401)),
            ("", "Meetings", "A:" + String(repeating: "😀", count: 128)),
            ("", "Meetings", "A · B · C · D · E · F"), ("", "Meetings", String(repeating: "a", count: 41)),
            ("deleted", "Meetings", "Decisions"), ("default-day", "Renamed", "Decisions")]
        for (uid,name,outline) in invalid {
            let output = try tools.run(call: .init(callID: "invalid", name: "save_recap_template", arguments: AskTools.json(["uid":uid,"name":name,"outline":outline])), exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)
            XCTAssertNotNil(try AskToolFixture.object(Data(output.utf8))["error"], output)
        }
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action"), 0)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM recap_template"), 2)
    }
    func testStoreValidationAndClosedExchangeRejectWithoutWrite() throws {
        let f = try Fixture(), store = RecapTemplateStore(database: f.queue.database)
        XCTAssertThrowsError(try store.save(.day, outline: ""))
        try f.queue.database.queue.write { try $0.execute(sql: "UPDATE ask_exchange SET state='answered' WHERE id=?", arguments: [f.exchange.id]) }
        XCTAssertThrowsError(try f.registry.propose(.saveTemplate, arguments: ["uid":"","name":"Meetings","outline":"People"], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid))
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action"), 0)
    }
}

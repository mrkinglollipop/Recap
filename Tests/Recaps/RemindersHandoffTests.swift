import XCTest
import GRDB
import SwiftUI
@testable import Recap

@MainActor final class RemindersHandoffTests: XCTestCase {
    final class Phone: RemindersDestinationStore {
        var allowed = true
        var requests = 0
        var lists = [ReminderList(id: "list-1", title: "Personal"), ReminderList(id: "list-2", title: "Work")]
        var saved: [(String, String, URL)] = []
        var fails = false
        var onSave: (() -> Void)?
        var permission: (() async -> Void)?
        var fullAccess = false
        var incomplete: [ReminderSnapshot] = []
        var existing: [String: ReminderSnapshot] = [:]
        var readRequests = 0
        var onIncompleteRead: (() -> Void)?
        var remindersFullAccess: Bool { fullAccess }
        func incompleteReminders() async -> [ReminderSnapshot] { readRequests += 1; onIncompleteRead?(); return fullAccess ? incomplete : [] }
        func reminders(ids: [String]) async -> [String: ReminderSnapshot] {
            readRequests += 1
            return fullAccess ? existing.filter { ids.contains($0.key) } : [:]
        }
        func requestReminders() async throws -> Bool { requests += 1; await permission?(); return allowed }
        func reminderLists() -> [ReminderList] { lists }
        func saveReminder(title: String, listID: String, url: URL) throws -> String {
            if fails { throw AskActionError.noCalendar }
            saved.append((title, listID, url)); onSave?()
            return "reminder-\(saved.count)"
        }
    }
    private func fixture() throws -> SearchFixture {
        let f = try SearchFixture()
        try f.chunk("I will send the footing photos.", f.t(0), f.t(5), announce: false)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,?,?,'2026-05-28','closed')", arguments: [f.t(0), f.t(30)])
        }
        try f.summary(41, body: #"{"title":"Deck plans","gist":"Footing photos and a revised drawing."}"#)
        try f.database.queue.write { db in
            for (id, text, direction) in [(1, "Send Dan the footing photos.", "i_owe"), (2, "Dan will send the revised stair drawing.", "owed_to_me")] {
                try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,confidence) VALUES(?,?,41,1,'promise',?,?,'high')", arguments: [id, "fu1-\(id)", text, direction])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'fixture')", arguments: [id, f.t(0), f.t(5)])
            }
        }
        return f
    }
    private func rows(_ f: SearchFixture, _ sql: String) throws -> [Row] { try f.database.queue.read { try Row.fetchAll($0, sql: sql) } }
    private func settle(_ model: RemindersHandoffModel) async throws {
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.busy)
    }
    func testSendUsesExactListAndOwnerTextAndPersistsReceiptSourcesAndJournal() async throws {
        let f = try fixture(), phone = Phone(), service = RemindersHandoff(database: f.database, phone: Phone())
        let handoff = RemindersHandoff(database: f.database, phone: phone)
        try await f.database.queue.write { try $0.execute(sql: "UPDATE item SET text='My edited wording',owner_state='edited' WHERE uid='fu1-1'") }
        let result = try await handoff.send(itemUID: "fu1-1", listID: "list-2")
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(phone.saved.first?.0, "My edited wording")
        XCTAssertEqual(phone.saved.first?.1, "list-2")
        XCTAssertEqual(RemindersHandoff.itemUID(in: try XCTUnwrap(phone.saved.first?.2)), "fu1-1")
        let row = try XCTUnwrap(rows(f, "SELECT * FROM handoff").first)
        XCTAssertEqual(row["state"] as String, "sent"); XCTAssertEqual(row["target_id"] as String, "list-2")
        XCTAssertEqual(row["external_id"] as String, "reminder-1"); XCTAssertEqual(row["sent_text"] as String, "My edited wording")
        XCTAssertEqual(try rows(f, "SELECT * FROM handoff_source").count, 1)
        XCTAssertEqual(try rows(f, "SELECT * FROM owner_action WHERE kind='handoff' AND replayed_at IS NOT NULL").count, 1)
        XCTAssertEqual(try service.states()["fu1-1"], "sent")
    }
    func testRepeatAndConcurrentTapCreateOneReminderEvenIfListChanges() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        phone.permission = { await Task.yield() }
        async let first = handoff.send(itemUID: "fu1-1", listID: "list-1")
        async let second = handoff.send(itemUID: "fu1-1", listID: "list-2")
        let results = try await [first, second]
        XCTAssertEqual(results.filter { $0 == .sent }.count, 1)
        let repeated = try await handoff.send(itemUID: "fu1-1", listID: "list-2")
        XCTAssertEqual(repeated, .alreadySent); XCTAssertEqual(phone.saved.count, 1)
        XCTAssertEqual(try rows(f, "SELECT * FROM handoff").count, 1)
    }
    func testNoneDeniedAndMissingListDoNotWriteOrFallBackToAnotherList() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        for id in ["", "missing", "list-1"] {
            phone.allowed = id != "list-1"
            do { _ = try await handoff.send(itemUID: "fu1-1", listID: id); XCTFail("must fail for \(id)") }
            catch { }
        }
        XCTAssertTrue(phone.saved.isEmpty); XCTAssertTrue(try rows(f, "SELECT * FROM handoff").isEmpty)
    }
    func testFailedSaveCanRetryAndUncertainSendCannotDuplicate() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        phone.fails = true
        do { _ = try await handoff.send(itemUID: "fu1-1", listID: "list-1"); XCTFail() } catch { }
        XCTAssertEqual(try handoff.states()["fu1-1"], "failed")
        phone.fails = false
        _ = try await handoff.send(itemUID: "fu1-1", listID: "list-1")
        try await f.database.queue.write { try $0.execute(sql: "UPDATE handoff SET state='sending'") }
        let result = try await handoff.send(itemUID: "fu1-1", listID: "list-1")
        XCTAssertEqual(result, .uncertain); XCTAssertEqual(phone.saved.count, 1)
    }
    func testUnavailableFollowUpsCannotSend() async throws {
        for change in ["UPDATE item SET kind='fact'", "UPDATE item SET owner_state='dropped'", "UPDATE item SET dup_of=2 WHERE id=1", "DELETE FROM item WHERE id=1"] {
            let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
            try await f.database.queue.write { try $0.execute(sql: change) }
            do { _ = try await handoff.send(itemUID: "fu1-1", listID: "list-1"); XCTFail(change) } catch { }
            XCTAssertTrue(phone.saved.isEmpty)
        }
    }
    func testSendAllSkipsSentAndKeepsSuccessfulWorkAfterFailure() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        let model = RemindersHandoffModel(handoff: handoff)
        phone.onSave = { phone.fails = true }
        model.send(["fu1-1", "fu1-2"], listID: "list-1")
        try await settle(model)
        XCTAssertEqual(try handoff.states(), ["fu1-1": "sent", "fu1-2": "failed"])
        XCTAssertEqual(model.message, "1 sent. 1 couldn’t be sent.")
        phone.fails = false; phone.onSave = nil
        model.send(["fu1-1", "fu1-2"], listID: "list-1")
        try await settle(model)
        XCTAssertEqual(phone.saved.count, 2)
        XCTAssertEqual(Set(try handoff.states().values), ["sent"])
    }
    /// The summary loads states with an async read, never a main-thread wait for a reader.
    func testRefreshLoadsStatesAndLinkedWithoutASynchronousRead() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        _ = try await handoff.send(itemUID: "fu1-1", listID: "list-1")
        try await f.database.queue.write { try $0.execute(sql: "UPDATE handoff SET error='linked'") }
        let model = RemindersHandoffModel(handoff: handoff)
        XCTAssertTrue(model.states.isEmpty)
        await model.configure(database: nil)
        XCTAssertEqual(model.states, ["fu1-1": "sent"])
        XCTAssertEqual(model.linked, ["fu1-1"])
        XCTAssertFalse(model.canSend("fu1-1")); XCTAssertTrue(model.canSend("fu1-2"))
    }
    func testCancelPreservesCompletedSendsAndResumeDoesNotRepeatThem() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        let model = RemindersHandoffModel(handoff: handoff)
        phone.onSave = { model.cancel() }
        model.send(["fu1-1", "fu1-2"], listID: "list-1")
        try await settle(model)
        XCTAssertEqual(try handoff.states(), ["fu1-1": "sent"])
        XCTAssertEqual(model.message, "Cancelled. 1 sent to Reminders.")
        phone.onSave = nil
        model.send(["fu1-1", "fu1-2"], listID: "list-1")
        try await settle(model)
        XCTAssertEqual(phone.saved.count, 2)
    }
    func testBacklinkResolvesSourceConversationAndSurvivesItemReplacement() async throws {
        let f = try fixture(), phone = Phone(), handoff = RemindersHandoff(database: f.database, phone: phone)
        _ = try await handoff.send(itemUID: "fu1-1", listID: "list-1")
        let url = RemindersHandoff.link(itemUID: "fu1-1")
        XCTAssertEqual(try ReminderRecapLink.target(url: url, database: f.database)?.conversation.id, "41")
        XCTAssertEqual(try ReminderRecapLink.target(url: url, database: f.database)?.anchor?.startTime, f.t(0))
        try await f.database.queue.write { try $0.execute(sql: "DELETE FROM item") }
        XCTAssertEqual(try ReminderRecapLink.target(url: url, database: f.database)?.conversation.id, "41")
        XCTAssertNil(RemindersHandoff.itemUID(in: URL(string: "https://example.com/follow-up?item=fu1-1")!))
        XCTAssertNil(try ReminderRecapLink.target(url: RemindersHandoff.link(itemUID: "missing"), database: f.database))
        XCTAssertEqual(RemindersHandoff.itemUID(in: RemindersHandoff.link(itemUID: "a&b / c")), "a&b / c")
    }
}

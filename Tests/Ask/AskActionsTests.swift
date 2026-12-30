import XCTest
import GRDB
@testable import Recap

@MainActor final class AskActionsTests: XCTestCase {
    static let reminder: [String: Any] = ["title": "Order cedar", "due": "2026-11-14T09:30", "list": "Ignored"]
    static let event: [String: Any] = ["title": "Deck planning", "start": "2026-11-15T10:00", "end": ""]

    private func call(_ f: AskToolFixture, _ phone: Phone, _ name: String, _ arguments: [String: Any], defaults: AccountSettings? = nil) async throws -> [String: Any] {
        var state = AskTools.State()
        let tools = AskTools(database: f.database, asks: f.asks, timeZone: TimeZone(secondsFromGMT: 0)!, phoneActions: phone, defaults: defaults ?? .standard)
        let text = try await tools.runAsync(call: .init(callID: "external", name: name, arguments: AskTools.json(arguments)), exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    func testReminderCreatesOnceAndUndoDeletesIdentifier() async throws {
        let f = try AskToolFixture(), phone = Phone()
        let suite = "ask.external." + UUID().uuidString, defaults = AccountSettings(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("follow-ups", forKey: RemindersPreferences.listID)
        let result = try await call(f, phone, "create_reminder", Self.reminder, defaults: defaults)
        XCTAssertEqual(result["status"] as? String, "done")
        XCTAssertEqual(phone.reminders.count, 1)
        XCTAssertEqual(phone.reminders.first?.listID, "follow-ups")
        let action = try XCTUnwrap(AskActionStore(database: f.database).action(uid: XCTUnwrap(result["uid"] as? String)))
        XCTAssertEqual(action.state, "added")
        try AskActionStore(database: f.database).undoExternal(action, phone: phone)
        XCTAssertEqual(phone.deletedReminders, ["reminder-1"])
        XCTAssertEqual(try AskActionStore(database: f.database).action(uid: action.uid)?.state, "undone")
    }

    func testEventCreatesOnceAndUndoDeletesIdentifier() async throws {
        let f = try AskToolFixture(), phone = Phone()
        let result = try await call(f, phone, "create_event", Self.event)
        XCTAssertEqual(result["status"] as? String, "done")
        XCTAssertEqual(phone.events.count, 1)
        let action = try XCTUnwrap(AskActionStore(database: f.database).action(uid: XCTUnwrap(result["uid"] as? String)))
        try AskActionStore(database: f.database).undoExternal(action, phone: phone)
        XCTAssertEqual(phone.deletedEvents, ["event-1"])
    }

    func testDeniedAccessReturnsOneLineReasonAndCreatesNothing() async throws {
        let f = try AskToolFixture(), phone = Phone(); phone.allowed = false
        let result = try await call(f, phone, "create_reminder", Self.reminder)
        XCTAssertEqual(result["error"] as? String, "Access was not allowed.")
        XCTAssertTrue(phone.reminders.isEmpty)
        XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_action") }, 0)
    }

    func testBadArgumentsCreateNothing() async throws {
        let f = try AskToolFixture(), phone = Phone()
        let result = try await call(f, phone, "create_event", ["title": "X", "start": "", "end": ""])
        XCTAssertNotNil(result["error"])
        XCTAssertTrue(phone.events.isEmpty)
    }

    func testDatesUsePhoneZoneAndRejectNonexistentLocalTime() {
        let zone = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(AskActionStore.date("2026-11-14T09:30", timeZone: zone)?.timeIntervalSince1970, 1_794_666_600)
        XCTAssertNil(AskActionStore.date("2026-03-08T02:30", timeZone: zone))
    }

    final class Phone: PhoneActionStore {
        var allowed = true
        var requests: [String] = []
        var reminders: [(title: String, due: Date?, listID: String?)] = []
        var events: [(title: String, start: Date, end: Date)] = []
        var deletedReminders: [String] = [], deletedEvents: [String] = []
        func requestReminders() async throws -> Bool { requests.append("reminders"); return allowed }
        func requestEvents() async throws -> Bool { requests.append("events"); return allowed }
        func addReminder(title: String, due: Date?, listID: String?) throws -> String {
            reminders.append((title, due, listID)); return "reminder-\(reminders.count)"
        }
        func addEvent(title: String, start: Date, end: Date) throws -> String {
            events.append((title, start, end)); return "event-\(events.count)"
        }
        func deleteReminder(identifier: String) throws { deletedReminders.append(identifier) }
        func deleteEvent(identifier: String) throws { deletedEvents.append(identifier) }
    }
}

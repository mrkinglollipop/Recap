import XCTest
import GRDB
@testable import Recap

/// Routines action "Send Commitments to Reminders": new recaps only, once per routine and conversation, never a
/// duplicate, never a back-fill, and quiet when Reminders can't be used.
@MainActor final class RoutineRemindersTests: XCTestCase {
    final class Phone: RemindersDestinationStore {
        var requests = 0
        var cancelRequest: Int?
        var saved: [(String, String)] = []
        var saveAttempts = 0
        var failSave: Int?
        enum Failure: Error { case save }
        func requestReminders() async throws -> Bool {
            requests += 1
            if requests == cancelRequest { throw CancellationError() }
            return true
        }
        func reminderLists() -> [ReminderList] { [ReminderList(id: "list-1", title: "Personal")] }
        func saveReminder(title: String, listID: String, url: URL) throws -> String {
            saveAttempts += 1
            if saveAttempts == failSave { throw Failure.save }
            saved.append((title, listID))
            return "reminder-\(saved.count)"
        }
    }
    private let now: Int64 = 1_800_000_000_000
    private let hour: Int64 = 3_600_000

    nonisolated private func database() throws -> RecapDatabase {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
        }
        return database
    }
    nonisolated private func conversation(_ db: Database, id: Int64, start: Int64, state: String = "closed", mergedInto: Int64? = nil) throws {
        try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(?,?,?,'2027-01-15',?,?)",
                       arguments: [id, start, start + 600_000, state, mergedInto])
        try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1)",
                       arguments: [String(id), #"{"title":"Plans","gist":"Plans for the week."}"#])
    }
    nonisolated private func item(_ db: Database, uid: String, conversation: Int64, text: String, direction: String = "i_owe") throws {
        try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,direction,confidence) VALUES(?,?,1,'promise',?,?,'high')",
                       arguments: [uid, conversation, text, direction])
    }
    private func routine(_ scope: RoutineRemindersScope = .mine) -> RecordingRule {
        RecordingRule(trigger: RuleTrigger(thing: .recapWritten(ConversationMatch()), moment: .ends), actions: [.sendCommitments(scope.rawValue)])
    }
    /// Saves the routine the way the app does (so `since` is stamped), made at `at`.
    nonisolated private func save(_ db: Database, _ rule: RecordingRule, at: Int64) throws {
        try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,0,1,?,?,?)",
                       arguments: [rule.id.uuidString.lowercased(), try JSONEncoder().encode(rule), at, at])
        try RoutineReminders.syncSince(db, rules: [rule], now: at)
    }
    /// One pass of the runner: file, then send what is waiting.
    @discardableResult
    private func pass(_ database: RecapDatabase, _ phone: Phone, at: Int64, listID: String = "list-1", access: Bool = true) async throws -> Int {
        try await database.queue.write { _ = try RoutineFiling.run($0, now: at) }
        let jobs = try await database.queue.write { try RoutineReminders.pendingJobs($0) }
        var sent = 0
        for job in jobs { sent += await RoutineReminders.run(job, database: database, phone: phone, listID: listID, access: access) }
        return sent
    }

    func testNewRecapSendsOnlyMineOnceAndNeverAgain() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
            try item(db, uid: "b", conversation: 1, text: "Dana will send the lease", direction: "owed_to_me")
        }
        let first = try await pass(database, phone, at: now)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(phone.saved.map(\.0), ["Send Dana the form"], "only mine is sent")
        // More passes, a Redo with new item ids, and the same routine saved again: nothing is sent twice.
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM item WHERE uid='a'")
            try item(db, uid: "a2", conversation: 1, text: "Send Dana the form")
            try save2(db, rule)
        }
        try await pass(database, phone, at: now + hour)
        try await pass(database, phone, at: now + 2 * hour)
        XCTAssertEqual(phone.saved.count, 1)
        let status = try await database.queue.read { try RoutineReminders.status($0, rule: rule.id) }
        XCTAssertEqual(status.sent, 1)
        XCTAssertEqual(status.line, "1 commitment sent so far.")
    }
    nonisolated private func save2(_ db: Database, _ rule: RecordingRule) throws {
        try db.execute(sql: "UPDATE rule SET body=?,updated_at=updated_at+1 WHERE id=?", arguments: [try JSONEncoder().encode(rule), rule.id.uuidString.lowercased()])
        try RoutineReminders.syncSince(db, rules: [rule], now: now + 99 * hour)
    }

    func testMineAndOwedToMeSendsBoth() async throws {
        let database = try database(), phone = Phone(), rule = routine(.all)
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
            try item(db, uid: "b", conversation: 1, text: "Dana will send the lease", direction: "owed_to_me")
            try item(db, uid: "c", conversation: 1, text: "Dropped one")
            try db.execute(sql: "UPDATE item SET owner_state='dropped' WHERE uid='c'")
        }
        try await pass(database, phone, at: now)
        XCTAssertEqual(Set(phone.saved.map(\.0)), ["Send Dana the form", "Dana will send the lease"])
    }

    func testFailedEventKitSaveRetriesAndCreatesOneReminderWithServerRecapsOff() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        phone.failSave = 1
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
        }
        let first = try await pass(database, phone, at: now)
        XCTAssertEqual(first, 0)
        XCTAssertTrue(phone.saved.isEmpty)
        let waiting = try await database.queue.read { db in
            (try String.fetchOne(db, sql: "SELECT state FROM handoff WHERE item_uid='a'"),
             try RoutineReminders.status(db, rule: rule.id))
        }
        XCTAssertEqual(waiting.0, "failed")
        XCTAssertEqual(waiting.1.waiting, 1)
        XCTAssertNotEqual(waiting.1.note, "uncertain")
        let second = try await pass(database, phone, at: now + hour)
        XCTAssertEqual(second, 1)
        let after = try await pass(database, phone, at: now + 2 * hour)
        XCTAssertEqual(after, 0)
        XCTAssertEqual(phone.saveAttempts, 2)
        XCTAssertEqual(phone.saved.count, 1)
    }

    func testInterruptedReminderReservationIsVisibleAndNeverReplayed() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
            try db.execute(sql: """
                INSERT INTO handoff(uid,item_id,item_uid,destination,target_id,sent_text,created_at,state)
                SELECT 'unfinished',id,uid,'reminders','list-1',text,?,'sending' FROM item WHERE uid='a'
                """, arguments: [now])
        }
        _ = try await pass(database, phone, at: now + hour)
        _ = try await pass(database, phone, at: now + 2 * hour)
        XCTAssertTrue(phone.saved.isEmpty)
        let status = try await database.queue.read { try RoutineReminders.status($0, rule: rule.id) }
        XCTAssertEqual(status.note, "uncertain")
    }

    func testAnAlreadySentCommitmentIsNotSentAgainAfterARejoin() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - 2 * hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
        }
        try await pass(database, phone, at: now)
        XCTAssertEqual(phone.saved.count, 1)
        // The conversation is combined into a new one that carries the same commitment under a new id.
        try await database.queue.write { db in
            try conversation(db, id: 2, start: now - 2 * hour)
            try db.execute(sql: "UPDATE conversation SET state='merged',merged_into=2 WHERE id=1")
            try item(db, uid: "a-new", conversation: 2, text: "send dana the form ")
        }
        try await pass(database, phone, at: now + hour)
        XCTAssertEqual(phone.saved.count, 1, "the same words from a combined conversation are never sent again")
    }

    func testNothingIsBackFilled() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            // Old talk from before the routine, a conversation from before the action was added to an older routine.
            try conversation(db, id: 1, start: now - 30 * hour)
            try item(db, uid: "a", conversation: 1, text: "Old commitment")
            try conversation(db, id: 2, start: now - 3 * hour)
            try item(db, uid: "b", conversation: 2, text: "Commitment before the action")
            try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,0,1,?,?,?)",
                           arguments: [rule.id.uuidString.lowercased(), try JSONEncoder().encode(rule), now - 40 * hour, now - 40 * hour])
            try RoutineReminders.syncSince(db, rules: [rule], now: now - hour)   // the action was added an hour ago
            try conversation(db, id: 3, start: now - 30 * 60_000)
            try item(db, uid: "c", conversation: 3, text: "New commitment")
        }
        try await pass(database, phone, at: now)
        XCTAssertEqual(phone.saved.map(\.0), ["New commitment"])
        // Apply to Earlier Recaps never sends.
        let past = try await database.queue.write { db -> Int in
            let ids = try RoutineFiling.pastMatches(db, rule: rule)
            return try RoutineFiling.applyToPast(db, rule: rule, conversations: ids, now: now)
        }
        XCTAssertEqual(past, 0, "a step that only sends has nothing to file on earlier recaps")
        try await pass(database, phone, at: now + hour)
        XCTAssertEqual(phone.saved.count, 1)
    }

    func testRemovingTheActionDropsItsStamp() async throws {
        let database = try database(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now)
            XCTAssertNotNil(try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [RoutineReminders.sinceKey(rule.id)]))
            try RoutineReminders.syncSince(db, rules: [], now: now + hour)
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [RoutineReminders.sinceKey(rule.id)]))
        }
    }

    func testRecoveryGateHoldsTheSend() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
            // The gate closed after this conversation started: it is from before the recovery.
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?)", arguments: [RecapRecovery.gateKey, String(now - 30 * 60_000)])
        }
        try await pass(database, phone, at: now)
        XCTAssertTrue(phone.saved.isEmpty)
        XCTAssertEqual(phone.requests, 0)
    }

    func testMissingAccessOrListWaitsQuietlyThenSendsOnTheNextPass() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
        }
        try await pass(database, phone, at: now, access: false)
        var status = try await database.queue.read { try RoutineReminders.status($0, rule: rule.id) }
        XCTAssertEqual(status.waiting, 1)
        XCTAssertEqual(status.line, "Waiting: allow Recap to use Reminders in Settings.")
        try await pass(database, phone, at: now + hour, listID: "")
        status = try await database.queue.read { try RoutineReminders.status($0, rule: rule.id) }
        XCTAssertEqual(status.line, "Waiting: choose a Reminders list in Settings.")
        XCTAssertEqual(phone.requests, 0, "the runner never asks for access")
        XCTAssertTrue(phone.saved.isEmpty)
        try await pass(database, phone, at: now + 2 * hour)
        XCTAssertEqual(phone.saved.count, 1)
        status = try await database.queue.read { try RoutineReminders.status($0, rule: rule.id) }
        XCTAssertEqual(status.waiting, 0)
        XCTAssertEqual(status.sent, 1)
    }

    func testUndoBeforeTheSendKeepsItFromEverSending() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "Send Dana the form")
            _ = try RoutineFiling.run(db, now: now)
            _ = try RoutineFiling.undo(db, rule: rule.id)
        }
        try await pass(database, phone, at: now + hour)
        XCTAssertTrue(phone.saved.isEmpty)
    }

    func testBacklogRechecksUndoForEachSend() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            let conversationIDs: [Int64] = [3, 1, 2]
            for id in conversationIDs {
                try conversation(db, id: id, start: now - (4 - id) * hour)
                try item(db, uid: "commitment-\(id)", conversation: id, text: "Commitment \(id)")
            }
            _ = try RoutineFiling.run(db, now: now)
        }
        let jobs = try await database.queue.write { try RoutineReminders.pendingJobs($0) }
        XCTAssertEqual(jobs.map(\.conversationID), [1, 2, 3])
        let first = try XCTUnwrap(jobs.first)
        await RoutineReminders.run(first, database: database, phone: phone, listID: "list-1", access: true)
        _ = try await database.queue.write { try RoutineFiling.undo($0, rule: rule.id, conversations: [2]) }
        for job in jobs.dropFirst() {
            await RoutineReminders.run(job, database: database, phone: phone, listID: "list-1", access: true)
        }
        try await pass(database, phone, at: now + hour)
        XCTAssertEqual(phone.saved.map { $0.0 }, ["Commitment 1", "Commitment 3"])
    }

    func testInterruptedBatchKeepsUnsentCommitmentsPending() async throws {
        let database = try database(), phone = Phone(), rule = routine()
        try await database.queue.write { db in
            try save(db, rule, at: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour)
            try item(db, uid: "a", conversation: 1, text: "First commitment")
            try item(db, uid: "b", conversation: 1, text: "Second commitment")
        }
        phone.cancelRequest = 2
        try await pass(database, phone, at: now)
        XCTAssertEqual(phone.saved.map { $0.0 }, ["First commitment"])
        let waiting = try await database.queue.read { try RoutineReminders.status($0, rule: rule.id).waiting }
        XCTAssertEqual(waiting, 1)
        try await pass(database, phone, at: now + hour)
        XCTAssertEqual(phone.saved.map { $0.0 }, ["First commitment", "Second commitment"])
    }

    func testActionRoundTripsAndOldRowsStillDecode() throws {
        let action = RuleAction.sendCommitments("all")
        let decoded = try JSONDecoder().decode(RuleAction.self, from: JSONEncoder().encode(action))
        XCTAssertEqual(decoded, action)
        XCTAssertTrue(decoded.isFiling)
        XCTAssertEqual(RoutineRemindersScope(raw: "nonsense"), .mine)
    }
}

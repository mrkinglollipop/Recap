import XCTest
import GRDB
@testable import Recap

/// Routines slice 5: an "A Recap Is Written" step files each matching new conversation once, after its recap is
/// written, and Undo takes back exactly what it filed.
final class RoutineFilingTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000
    private let hour: Int64 = 3_600_000

    private func database() throws -> RecapDatabase {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'journal','test',1,1,'journal',1)")
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(7,'Dana Smith')")
            try db.execute(sql: "INSERT INTO collection(id,uid,name,created_at) VALUES(4,'budget-folder','Budget',1)")
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(9,'House Search',1)")
        }
        return database
    }
    private func conversation(_ db: Database, id: Int64, start: Int64, title: String, gist: String = "", with person: Int64? = nil, recap: Bool = true) throws {
        try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2027-01-15','closed')", arguments: [id, start, start + 600_000])
        if let person { try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [id, person]) }
        if recap {
            let body = String(data: try JSONSerialization.data(withJSONObject: ["title": title, "gist": gist]), encoding: .utf8)!
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1)", arguments: [String(id), body])
        }
    }
    private func save(_ db: Database, _ rule: RecordingRule, createdAt: Int64) throws {
        try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,?,1,?,?,?)",
                       arguments: [rule.id.uuidString.lowercased(), (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rule") ?? 0), try JSONEncoder().encode(rule), createdAt, createdAt])
    }
    private func filing(_ match: ConversationMatch, _ actions: [RuleAction]) -> RecordingRule {
        RecordingRule(trigger: RuleTrigger(thing: .recapWritten(match), moment: .ends), actions: actions)
    }

    func testMatchingRecapIsFiledOnceAndOthersAreLeftAlone() throws {
        let database = try database()
        let rule = filing(ConversationMatch(words: "budget, invoice"), [.addToFolder("budget-folder"), .colorTag("green"), .addTopic("house search"), .notify("")])
        let notices = try database.queue.write { db -> [RoutineFiling.Notice] in
            try save(db, rule, createdAt: now - 5 * hour)
            try conversation(db, id: 1, start: now - 2 * hour, title: "Budget review", gist: "We went over the numbers.")
            try conversation(db, id: 2, start: now - hour, title: "Dinner plans")
            try conversation(db, id: 3, start: now - hour, title: "Invoice", recap: false)
            try conversation(db, id: 4, start: now - 6 * hour, title: "Old budget talk")
            return try RoutineFiling.run(db, now: now)
        }
        XCTAssertEqual(notices.map(\.conversationID), [1])
        XCTAssertEqual(notices.first?.body, "Budget review", "an empty Notify text shows the recap's title")
        try database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM collection_item WHERE collection_id=4"), [1])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT color FROM conversation_color WHERE conversation_id=1"), ["green"])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT thread_id FROM conversation_thread WHERE conversation_id=1"), [9])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collection_item WHERE conversation_id IN (2,3,4)"), 0,
                           "no match, no recap yet, or started before the routine existed")
        }
        // A second pass (another recap write, a Redo) files nothing again and notifies no one.
        XCTAssertEqual(try database.queue.write { try RoutineFiling.run($0, now: now + 60_000) }, [])
        // Its recap arrives: now conversation 3 is filed.
        let later = try database.queue.write { db -> [RoutineFiling.Notice] in
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','3','{\"title\":\"Invoice\"}',0,1)")
            return try RoutineFiling.run(db, now: now + 120_000)
        }
        XCTAssertEqual(later.map(\.conversationID), [3])
    }

    func testWithAndClockConditions() throws {
        let database = try database()
        var rule = filing(ConversationMatch(with: ["Dana"]), [.colorTag("blue")])
        let calendar = Calendar(identifier: .gregorian)
        let start = now - hour
        let weekday = calendar.component(.weekday, from: Date(timeIntervalSince1970: Double(start) / 1000))
        rule.conditions = [.days([weekday == 1 ? 2 : 1])]
        try database.queue.write { db in
            try save(db, rule, createdAt: now - 5 * hour)
            try conversation(db, id: 1, start: start, title: "Catch up", with: 7)
            try RoutineFiling.run(db, now: now, calendar: calendar)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_color"), 0, "the day condition does not hold")
            rule.conditions = []
            try db.execute(sql: "UPDATE rule SET body=?", arguments: [try JSONEncoder().encode(rule)])
            try conversation(db, id: 2, start: start, title: "Lunch")
            try RoutineFiling.run(db, now: now, calendar: calendar)
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_color"), [1], "only the conversation Dana was in")
        }
    }

    /// Renaming a person or place must not break a routine that names them. A person's old name remains
    /// an alias for "With"; a place rename updates the step's "Where".
    func testRenamedPersonAndPlaceStillMatch() throws {
        let database = try database()
        let rule = filing(ConversationMatch(with: ["Dana"], place: "gym"), [.colorTag("blue")])
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(3,'Gym',0,0,1)")
            try save(db, rule, createdAt: now - 5 * hour)
            try PeopleTopicsStore(database: database).renamePerson(db, id: 7, to: "Danielle Smith")
            try PlaceStore.rename(db, place: 3, to: "Gold's Gym Downtown")
            let body = try XCTUnwrap(try Data.fetchOne(db, sql: "SELECT body FROM rule"))
            let saved = try JSONDecoder().decode(RecordingRule.self, from: body)
            XCTAssertEqual(saved.trigger.thing, .recapWritten(ConversationMatch(with: ["Dana"], place: "Gold's Gym Downtown")),
                           "Where follows the renamed place")
            try conversation(db, id: 1, start: now - hour, title: "Workout", with: 7)
            try db.execute(sql: "UPDATE conversation SET place_id=3 WHERE id=1")
            try RoutineFiling.run(db, now: now)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT color FROM conversation_color WHERE conversation_id=1"), ["blue"],
                           "With still finds Dana under her new name")
        }
    }

    /// A routine turned off and on again does not file what was recorded while it was off.
    func testARoutineTurnedBackOnSkipsWhatCameWhileItWasOff() throws {
        let database = try database()
        var rule = filing(ConversationMatch(), [.colorTag("red")])
        let store = RecordingRuleStore(defaults: UserDefaults(suiteName: UUID().uuidString)!, database: database)
        store.save(rule)
        rule.enabled = false
        store.save(rule)
        try database.queue.write { db in
            try db.execute(sql: "UPDATE rule SET created_at=?", arguments: [now - 5 * hour])
            try conversation(db, id: 1, start: Int64(Date().timeIntervalSince1970 * 1000) - 60_000, title: "While off")
        }
        rule.enabled = true
        store.save(rule)
        try database.queue.write { db in
            try RoutineFiling.run(db, now: Int64(Date().timeIntervalSince1970 * 1000))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_color"), 0)
        }
    }

    func testImportanceNeverOverridesTheOwnerAndStaysOutOfOwnerMarks() throws {
        let database = try database()
        try database.queue.write { db in
            try save(db, filing(ConversationMatch(), [.markImportance(ConversationImportance.noise)]), createdAt: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour, title: "Groceries")
            try conversation(db, id: 2, start: now - hour, title: "Contract call")
            try db.execute(sql: "UPDATE conversation SET owner_signal='matters' WHERE id=2")
            try RoutineFiling.run(db, now: now)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT owner_signal FROM conversation WHERE id=1"), "noise")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT owner_signal FROM conversation WHERE id=2"), "matters", "the owner's own mark wins")
            XCTAssertTrue(try RoutineFiling.markIsFromRoutine(db, conversation: 1))
            XCTAssertFalse(try RoutineFiling.markIsFromRoutine(db, conversation: 2))
            XCTAssertEqual(try ConversationImportance.examples(db, excluding: 99, people: [], place: nil).map(\.conversationID), [2],
                           "a routine's mark is never an example of what the owner finds important")
        }
    }

    func testUndoTakesBackOnlyWhatTheRoutineFiled() throws {
        let database = try database()
        let rule = filing(ConversationMatch(), [.addToFolder("budget-folder"), .colorTag("red"), .addTopic("House Search"), .markImportance(ConversationImportance.matters)])
        try database.queue.write { db in
            try save(db, rule, createdAt: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour, title: "Viewing")
            try conversation(db, id: 2, start: now - hour, title: "Already filed")
            // The owner had already put conversation 2 in the folder and tagged it red.
            try db.execute(sql: "INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(4,2,5)")
            try db.execute(sql: "INSERT INTO conversation_color(conversation_id,color,added_at) VALUES(2,'red',5)")
            try RoutineFiling.run(db, now: now)
            XCTAssertEqual(try RoutineFiling.undo(db, rule: rule.id), 2)
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM collection_item"), [2], "the owner's own filing stays")
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_color"), [2])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_thread"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation WHERE owner_signal IS NOT NULL"), 0)
            XCTAssertEqual(try RoutineFiling.filedCount(db, rule: rule.id), 0)
            // Undo lasts: the next run neither files them again nor notifies again.
            XCTAssertEqual(try RoutineFiling.run(db, now: now + 1), [])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_thread"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation WHERE owner_signal IS NOT NULL"), 0)
        }
    }

    func testTheOwnersOwnMarkIsNeverTheRoutinesAndUndoLeavesIt() throws {
        let database = try database()
        let rule = filing(ConversationMatch(), [.markImportance(ConversationImportance.matters)])
        try database.queue.write { db in
            try save(db, rule, createdAt: now - 5 * hour)
            try conversation(db, id: 1, start: now - hour, title: "Viewing")
            try RoutineFiling.run(db, now: now)
            XCTAssertTrue(try RoutineFiling.markIsFromRoutine(db, conversation: 1))
        }
        // The owner clears the mark, then marks it Matters.
        try ConversationImportance.set(nil, conversation: 1, database: database)
        try ConversationImportance.set(ConversationImportance.matters, conversation: 1, database: database)
        try database.queue.write { db in
            XCTAssertFalse(try RoutineFiling.markIsFromRoutine(db, conversation: 1))
            try RoutineFiling.undo(db, rule: rule.id)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT owner_signal FROM conversation WHERE id=1"), ConversationImportance.matters)
        }
    }

    func testOldRowsAndNewActionsRoundTrip() throws {
        let step = filing(ConversationMatch(words: "Budget", with: ["Dana"], place: "Office"),
                          [.addToFolder("u"), .colorTag("red"), .addTopic("T"), .markImportance("noise"), .notify("Hi")])
        XCTAssertEqual(try JSONDecoder().decode(RecordingRule.self, from: JSONEncoder().encode(step)), step)
        let empty = try JSONEncoder().encode(ConversationMatch())
        XCTAssertEqual(String(data: empty, encoding: .utf8), "{}")
        XCTAssertEqual(ConversationMatch(words: "Budget, Rent").subject, "a recap about “Budget” or “Rent”")
        XCTAssertFalse(ConversationMatch(place: "Office").matches(title: "x", gist: "", people: [], placeName: nil))
    }

    func testApplyToEarlierRecapsFilesOldMatchesOnceAndUndoTakesThemBack() throws {
        let database = try database()
        let rule = filing(ConversationMatch(words: "budget"), [.addToFolder("budget-folder"), .notify("")])
        try database.queue.write { db in
            try save(db, rule, createdAt: now)
            try conversation(db, id: 1, start: now - 400 * 24 * hour, title: "Budget last year")
            try conversation(db, id: 2, start: now - 2 * hour, title: "Budget this week")
            try conversation(db, id: 3, start: now - 2 * hour, title: "Dinner")
            try conversation(db, id: 4, start: now - hour, title: "Budget", recap: false)
            XCTAssertEqual(try RoutineFiling.run(db, now: now), [], "conversations from before the step are left to Apply")
            XCTAssertEqual(try RoutineFiling.pastMatches(db, rule: rule), [1, 2], "any age; no recap yet means not yet")
            XCTAssertEqual(try RoutineFiling.applyToPast(db, rule: rule, conversations: [1, 2], now: now), 2)
            XCTAssertEqual(try RoutineFiling.pastMatches(db, rule: rule), [])
            XCTAssertEqual(try RoutineFiling.applyToPast(db, rule: rule, conversations: [1, 2], now: now + 1), 0, "never twice")
            XCTAssertEqual(try RoutineFiling.filedCount(db, rule: rule.id), 2)
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM collection_item ORDER BY conversation_id"), [1, 2])
            XCTAssertEqual(try RoutineFiling.undo(db, rule: rule.id), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collection_item"), 0)
            XCTAssertEqual(try RoutineFiling.pastMatches(db, rule: rule), [1, 2], "after Undo it can be applied again")
        }
    }
}

import XCTest
import Combine
import GRDB
@testable import Recap

/// Main actor, as in the app: the store's edits and its database observation's deliveries both run on main. Off main,
/// an edit raced a delivery between its write and its sequence update, so an older list could briefly come back.
@MainActor final class RecordingRuleDatabaseMigrationTests: XCTestCase {
    func testV2RulesMoveToDatabaseWithoutLossAndOnlyOnce() throws {
        let suite = "rule-db-v2-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let placeID = UUID()
        let rules = [
            RecordingRule(id: UUID(), trigger: RuleTrigger(thing: .place(PlaceRule(name: "Work", latitude: 51.5, longitude: -0.1, radius: 180)), moment: .starts),
                          conditions: [.place(id: placeID, PlaceRule(name: "Not Home", latitude: 51.4, longitude: -0.2, radius: 120), inside: false)],
                          actions: [.bookmark], delivery: .notification),
            RecordingRule(id: UUID(), enabled: false,
                          trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: [2, 3], start: 540, end: 600)), moment: .while),
                          actions: [.recapTemplate("meeting")], delivery: .quietly)
        ]
        defaults.set(try JSONEncoder().encode(rules), forKey: RecordingRuleStore.key)
        let database = try RecapDatabase(path: ":memory:")

        let migrated = RecordingRuleStore(defaults: defaults, database: database)
        XCTAssertEqual(migrated.rules, rules)
        let copied = try database.queue.read { try Bool.fetchOne($0, sql: "SELECT defaults_copied FROM rule_store_state WHERE id=1") }
        XCTAssertEqual(copied, true)
        migrated.setEnabled(rules[1].id, true)
        let reopened = RecordingRuleStore(defaults: defaults, database: database)
        XCTAssertEqual(reopened.rules.map(\.id), rules.map(\.id))
        XCTAssertTrue(reopened.rules[1].enabled, "A second launch must not overwrite the newer table from defaults")
        guard case .place(let id, let place, let inside) = reopened.rules[0].conditions[0] else {
            return XCTFail("Place condition was lost")
        }
        XCTAssertEqual(id, placeID); XCTAssertEqual(place.name, "Not Home"); XCTAssertFalse(inside)
    }

    func testV2DefaultsCopyKnownAndFutureRowsWithoutLoss() throws {
        let suite = "rule-db-future-default-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let known = RecordingRule(trigger: RuleTrigger(thing: .time(.init(weekdays: [2], start: 60, end: 120)), moment: .starts),
                                  actions: [.bookmark])
        let knownBody = try JSONEncoder().encode(known)
        let futureID = UUID().uuidString.lowercased()
        let futureBody = Data("{ \"id\" : \"\(futureID)\", \"enabled\" : false, \"future_trigger\" : {\"version\":3} }".utf8)
        var list = Data("[\n".utf8)
        list.append(knownBody); list.append(Data(",\n".utf8)); list.append(futureBody); list.append(Data("\n]".utf8))
        defaults.set(list, forKey: RecordingRuleStore.key)
        let database = try RecapDatabase(path: ":memory:")

        let store = RecordingRuleStore(defaults: defaults, database: database)

        XCTAssertEqual(store.rules, [known])
        let rows = try database.queue.read { try Row.fetchAll($0, sql: "SELECT id,body FROM rule ORDER BY position") }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["id"] as String, known.id.uuidString.lowercased())
        XCTAssertEqual(rows[1]["id"] as String, futureID)
        XCTAssertEqual(rows[1]["body"] as Data, futureBody, "A newer build's row must remain byte-for-byte intact")
        let copied = try database.queue.read { try Bool.fetchOne($0, sql: "SELECT defaults_copied FROM rule_store_state WHERE id=1") }
        XCTAssertEqual(copied, true)
    }

    func testOneUnreadableRowStillCopiesEveryOtherRule() throws {
        let suite = "rule-db-bad-row-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = RecordingRule(trigger: RuleTrigger(thing: .time(.init(weekdays: [2], start: 60, end: 120)), moment: .starts),
                                  actions: [.bookmark])
        let last = RecordingRule(enabled: false, trigger: RuleTrigger(thing: .time(.init(weekdays: [3], start: 540, end: 600)), moment: .while),
                                 actions: [.dontRecord])
        let badID = UUID().uuidString.lowercased()
        let badBody = Data("{\"id\":\"\(badID)\",\"trigger\":7}".utf8)
        let firstBody = try JSONEncoder().encode(first)
        let lastBody = try JSONEncoder().encode(last)
        var list = Data("[".utf8)
        list.append(firstBody); list.append(Data(",".utf8))
        list.append(badBody); list.append(Data(",".utf8))
        list.append(lastBody); list.append(Data("]".utf8))
        defaults.set(list, forKey: RecordingRuleStore.key)
        let database = try RecapDatabase(path: ":memory:")

        let store = RecordingRuleStore(defaults: defaults, database: database)

        XCTAssertEqual(store.rules, [first, last], "One row this build cannot read must not empty the list")
        let rows = try database.queue.read { try Row.fetchAll($0, sql: "SELECT id,body FROM rule ORDER BY position") }
        XCTAssertEqual(rows.map { $0["id"] as String }, [first.id.uuidString.lowercased(), badID, last.id.uuidString.lowercased()])
        XCTAssertEqual(rows[1]["body"] as Data, badBody)
        let copied = try database.queue.read { try Bool.fetchOne($0, sql: "SELECT defaults_copied FROM rule_store_state WHERE id=1") }
        XCTAssertEqual(copied, true)
        XCTAssertEqual(RecordingRuleStore(defaults: defaults, database: database).rules, [first, last])
    }

    func testUnreadableDefaultsListIsNeitherCopiedNorMarkedDone() throws {
        let suite = "rule-db-unreadable-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let truncated = Data("[{\"id\":\"".utf8)
        defaults.set(truncated, forKey: RecordingRuleStore.key)
        let database = try RecapDatabase(path: ":memory:")

        let store = RecordingRuleStore(defaults: defaults, database: database)

        XCTAssertTrue(store.rules.isEmpty)
        let copied = try database.queue.read { try Bool.fetchOne($0, sql: "SELECT defaults_copied FROM rule_store_state WHERE id=1") }
        XCTAssertEqual(copied, false, "A list that cannot be read must not be marked copied")
        XCTAssertEqual(defaults.data(forKey: RecordingRuleStore.key), truncated, "The saved list stays as it was")
    }

    func testEmptyNewerDatabaseDoesNotRestoreDefaultsRules() throws {
        let suite = "rule-db-empty-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rule = RecordingRule(trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: [2], start: 60, end: 120)), moment: .while),
                                 actions: [.dontRecord])
        defaults.set(try JSONEncoder().encode([rule]), forKey: RecordingRuleStore.key)
        let database = try RecapDatabase(path: ":memory:")

        let migrated = RecordingRuleStore(defaults: defaults, database: database)
        migrated.delete(rule.id)
        XCTAssertTrue(migrated.rules.isEmpty)

        let reopened = RecordingRuleStore(defaults: defaults, database: database)
        XCTAssertTrue(reopened.rules.isEmpty, "A completed migration must not repopulate an intentionally empty table")
    }

    func testV1RulesKeepIDsAndOrderWhenCopiedToDatabase() throws {
        let suite = "rule-db-v1-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let originals = [
            RecordingRuleV1(id: UUID(), enabled: true, effect: .dontRecord,
                            condition: .time(TimeWindowRule(weekdays: [1], start: 60, end: 120))),
            RecordingRuleV1(id: UUID(), enabled: false, effect: .recordOnly,
                            condition: .place(PlaceRule(name: "Gym", latitude: 1, longitude: 2, radius: 100)))
        ]
        defaults.set(try JSONEncoder().encode(originals), forKey: RecordingRuleStore.legacyKey)
        let database = try RecapDatabase(path: ":memory:")

        let migrated = RecordingRuleStore(defaults: defaults, database: database).rules
        XCTAssertEqual(migrated.map(\.id), originals.map(\.id))
        XCTAssertEqual(migrated.map(\.enabled), originals.map(\.enabled))
        XCTAssertEqual(migrated.map(\.delivery), [.quietly, .quietly])
        XCTAssertNotNil(defaults.data(forKey: RecordingRuleStore.legacyKey), "Keep the old value for downgrade safety")
    }

    func testInPlaceRestoreReloadsRulesBeforeTheNextEdit() async throws {
        let suite = "rule-db-restore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try RecapDatabase(path: ":memory:")
        let store = RecordingRuleStore(defaults: defaults, database: database)
        let restored = RecordingRule(trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: [2], start: 540, end: 600)), moment: .starts),
                                     actions: [.bookmark])
        let reloaded = expectation(description: "database observation reloads restored rules")
        let observation = store.$rules.dropFirst().sink { rules in
            if rules == [restored] { reloaded.fulfill() }
        }
        defer { observation.cancel() }

        try await database.queue.write { db in
            let body = try JSONEncoder().encode(restored)
            try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,?,?,?,0,0)",
                           arguments: [restored.id.uuidString.lowercased(), 0, true, body])
            try db.notifyChanges(in: .fullDatabase)
        }
        await fulfillment(of: [reloaded], timeout: 2)

        let added = RecordingRule(trigger: restored.trigger, actions: [.stop])
        store.save(added)
        let count = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM rule") }
        XCTAssertEqual(count, 2, "an edit after restore must not erase rules restored behind the store")
    }

    func testEditingKeepsUndecodableRowsAndOriginalCreationTime() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "rule-db-future-\(UUID())"))
        let database = try RecapDatabase(path: ":memory:")
        let original = RecordingRule(trigger: RuleTrigger(thing: .time(.init(weekdays: [2], start: 60, end: 120)), moment: .starts),
                                     actions: [.bookmark])
        let store = RecordingRuleStore(defaults: defaults, database: database)
        store.save(original)
        try await database.queue.write { db in
            try db.execute(sql: "UPDATE rule SET created_at=123 WHERE id=?", arguments: [original.id.uuidString.lowercased()])
            try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES('future',99,1,X'FFFF',456,456)")
        }

        var edited = original
        edited.enabled = false
        store.save(edited)

        let rows = try await database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,body,created_at FROM rule ORDER BY id")
        }
        XCTAssertEqual(rows.count, 2)
        let future = try XCTUnwrap(rows.first { ($0["id"] as String) == "future" })
        XCTAssertEqual(future["body"] as Data, Data([0xff, 0xff]))
        XCTAssertEqual(future["created_at"] as Int64, 456)
        let existing = try XCTUnwrap(rows.first { ($0["id"] as String) == original.id.uuidString.lowercased() })
        XCTAssertEqual(existing["created_at"] as Int64, 123)
    }

    func testBackToBackDeletesDoNotAcceptAnOlderObservedList() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "rule-db-delete-\(UUID())"))
        let database = try RecapDatabase(path: ":memory:")
        let store = RecordingRuleStore(defaults: defaults, database: database)
        let rules = (0..<3).map { minute in
            RecordingRule(trigger: RuleTrigger(thing: .time(.init(weekdays: [2], start: minute, end: minute + 1)), moment: .starts),
                          actions: [.bookmark])
        }
        rules.forEach(store.save)
        let empty = expectation(description: "the last committed list stays current")
        let observation = store.$rules.dropFirst().sink { if $0.isEmpty { empty.fulfill() } }
        defer { observation.cancel() }

        rules.forEach { store.delete($0.id) }
        try await database.queue.write { try $0.execute(sql: "UPDATE rule_store_state SET defaults_copied=1 WHERE id=1") }
        await fulfillment(of: [empty], timeout: 2)

        XCTAssertTrue(store.rules.isEmpty)
        let count = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM rule") }
        XCTAssertEqual(count, 0)
    }
}

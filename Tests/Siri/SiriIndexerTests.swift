import XCTest
import AppIntents
import GRDB
import UIKit
@testable import Recap

private actor FakeSiriIndex: SiriEntityIndex {
    var ids: [String: Set<String>] = [:]
    var deletions: [String: Set<String>] = [:]
    var calls = 0
    /// Every id each index call carried, in order, by type.
    var sent: [String: [String]] = [:]
    func sentCount(_ type: String) -> Int { sent[type, default: []].count }
    /// How many times one entity was sent. A fresh database already holds the owner's own person row, so counting every
    /// PersonEntity would count it too.
    func sentCount(_ id: String, type: String) -> Int { sent[type, default: []].filter { $0 == id }.count }
    func index<E: IndexedEntity>(_ entities: [E]) async throws {
        calls += 1
        ids[String(describing: E.self), default: []].formUnion(entities.map { $0.id.entityIdentifierString })
        sent[String(describing: E.self), default: []] += entities.map { $0.id.entityIdentifierString }
    }
    func delete<E: IndexedEntity>(_ identifiers: [E.ID], ofType: E.Type) async throws {
        let key = String(describing: E.self), values = Set(identifiers.map(\.entityIdentifierString))
        deletions[key, default: []].formUnion(values)
        ids[key, default: []].subtract(values)
    }
    var clears = 0
    func deleteAll() async throws { clears += 1; ids = [:] }
    func contains(_ id: String, type: String) -> Bool { ids[type, default: []].contains(id) }
    func removed(_ id: String, type: String) -> Bool { deletions[type, default: []].contains(id) }
}

final class SiriIndexerTests: XCTestCase {
    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<150 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Indexer did not reach expected state", file: file, line: line)
    }
    func testCommitIndexesAndDeleteRemovesPeopleAndTopics() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex()
        let worker = SiriEntityIndexer(database: db, index: fake, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        try await db.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)")
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(1,'Deck',1)")
        }
        await eventually { let person = await fake.contains("2", type: "PersonEntity"); let topic = await fake.contains("1", type: "TopicEntity"); return person && topic }
        try await db.queue.write { db in
            try db.execute(sql: "DELETE FROM person WHERE id=2")
            try db.execute(sql: "DELETE FROM thread WHERE id=1")
        }
        await eventually { let person = await fake.removed("2", type: "PersonEntity"); let topic = await fake.removed("1", type: "TopicEntity"); return person && topic }
        let error = await worker.lastError
        XCTAssertNil(error)
    }
    /// BAT2: a later pass sends Spotlight only what changed; an unchanged person is not sent again.
    func testLaterPassSendsOnlyChangedEntities() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex()
        let worker = SiriEntityIndexer(database: db, index: fake, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)") }
        await eventually { await fake.contains("2", type: "PersonEntity") }
        await worker.waitUntilIdle()
        let people = await fake.sentCount("2", type: "PersonEntity")
        XCTAssertEqual(people, 1)
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(1,'Deck',1)") }
        await eventually { await fake.contains("1", type: "TopicEntity") }
        await worker.waitUntilIdle()
        let unchanged = await fake.sentCount("2", type: "PersonEntity")
        XCTAssertEqual(unchanged, 1, "An unchanged person is not sent again")
        try await db.queue.write { db in try db.execute(sql: "UPDATE person SET name='Dana Lee' WHERE id=2") }
        await eventually { await fake.sentCount("2", type: "PersonEntity") == 2 }
    }
    /// BAT4: after relaunch, Spotlight receives only changes. Without the saved digests, everything is sent once.
    func testRelaunchSendsOnlyWhatChanged() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("siri-\(UUID().uuidString).sqlite").path
        let db = try RecapDatabase(path: path), first = FakeSiriIndex()
        let before = SiriEntityIndexer(database: db, index: first, debounce: .milliseconds(10), updateShortcuts: {})
        await before.start(); await before.waitUntilIdle()
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)") }
        await eventually { await first.contains("2", type: "PersonEntity") }
        await before.waitUntilIdle()

        let relaunched = FakeSiriIndex()
        let after = SiriEntityIndexer(database: db, index: relaunched, debounce: .milliseconds(10), updateShortcuts: {})
        await after.start(); await after.waitUntilIdle()
        let resent = await relaunched.calls
        XCTAssertEqual(resent, 0, "nothing Spotlight already holds is sent again")
        try await db.queue.write { db in try db.execute(sql: "UPDATE person SET name='Dana Lee' WHERE id=2") }
        await eventually { await relaunched.sentCount("2", type: "PersonEntity") == 1 }
        await before.waitUntilIdle(); await after.waitUntilIdle()

        try FileManager.default.removeItem(atPath: path + "-siri-sent.json")
        let fresh = FakeSiriIndex()
        let restored = SiriEntityIndexer(database: db, index: fresh, debounce: .milliseconds(10), updateShortcuts: {})
        await restored.start(); await restored.waitUntilIdle()
        let all = await fresh.sentCount("2", type: "PersonEntity")
        XCTAssertEqual(all, 1, "without the saved digests every entity is sent once")
    }

    /// Catches: Spotlight never healing after iOS drops the app's index, because unchanged entities are never re-sent.
    func testRelaunchAWeekAfterTheLastFullSendSendsEverythingAgain() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("siri-\(UUID().uuidString).sqlite").path
        let db = try RecapDatabase(path: path), first = FakeSiriIndex()
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)") }
        let start = Date()
        let before = SiriEntityIndexer(database: db, index: first, debounce: .milliseconds(10), updateShortcuts: {}, now: start)
        await before.start(); await before.waitUntilIdle()
        let firstSend = await first.sentCount("2", type: "PersonEntity")
        XCTAssertEqual(firstSend, 1)

        let soon = FakeSiriIndex()
        let early = SiriEntityIndexer(database: db, index: soon, debounce: .milliseconds(10), updateShortcuts: {},
                                      now: start.addingTimeInterval(SiriEntityIndexer.fullSendEvery - 60))
        await early.start(); await early.waitUntilIdle()
        let resentEarly = await soon.calls
        XCTAssertEqual(resentEarly, 0, "inside the week nothing unchanged is sent again")

        let later = FakeSiriIndex()
        let healed = SiriEntityIndexer(database: db, index: later, debounce: .milliseconds(10), updateShortcuts: {},
                                       now: start.addingTimeInterval(SiriEntityIndexer.fullSendEvery + 60))
        await healed.start(); await healed.waitUntilIdle()
        let resent = await later.sentCount("2", type: "PersonEntity")
        XCTAssertEqual(resent, 1, "a week on, every entity is sent once more")
    }
    func testKindChangeReindexesPersonWithNewKind() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex()
        let worker = SiriEntityIndexer(database: db, index: fake, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Biscuit',1)") }
        await eventually { await fake.contains("2", type: "PersonEntity") }
        await worker.waitUntilIdle()
        let before = await fake.calls
        try await db.queue.write { db in try db.execute(sql: "UPDATE person SET kind='pet' WHERE id=2") }
        await eventually { let calls = await fake.calls; return calls > before }
        await worker.waitUntilIdle()
        let stored = try SiriEntityStore(database: db).people().first { $0.id == "2" }
        XCTAssertEqual(stored?.kind, .pet)
        let error = await worker.lastError
        XCTAssertNil(error)
    }
    func testMergeRemovesOldConversationAndDeleteRemovesFollowUp() async throws {
        let f = try SearchFixture(), fake = FakeSiriIndex()
        try f.chunk("deck", f.t(0)); try f.chunk("deck again", f.t(300)); try f.drain()
        let ids = try f.conversationIDs()
        try f.summary(ids[0], body: #"{"title":"Deck","gist":"Cedar"}"#)
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('promise',?,1,'promise','Send photos','high')", arguments: [ids[1]])
        }
        let worker = SiriEntityIndexer(database: f.database, index: fake, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        let initial = await fake.contains(String(ids[0]), type: "ConversationEntity")
        XCTAssertTrue(initial)
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET state='merged',merged_into=? WHERE id=?", arguments: [ids[1], ids[0]])
            try db.execute(sql: "DELETE FROM item WHERE uid='promise'")
        }
        await eventually { let conversation = await fake.removed(String(ids[0]), type: "ConversationEntity"); let promise = await fake.removed("promise", type: "FollowUpEntity"); return conversation && promise }
        let live = await fake.contains(String(ids[1]), type: "ConversationEntity")
        XCTAssertTrue(live)
        // A physical deletion of the remaining row also removes its indexed identity.
        try await f.database.queue.write { db in
            // Remove the merged tombstone first: it has a real foreign key to the live row.
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [ids[0]])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [ids[1]])
        }
        await eventually { await fake.removed(String(ids[1]), type: "ConversationEntity") }
    }
    /// Audit 2 #18: account deletion erases the ID manifest, so Spotlight must be emptied outright and nothing re-indexed.
    func testStopAndClearEmptiesSpotlightAndStopsIndexing() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex()
        let suite = "siri-index-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let worker = SiriEntityIndexer(database: db, index: fake, defaults: defaults, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)") }
        await eventually { await fake.contains("2", type: "PersonEntity") }
        try await worker.stopAndClear()
        let clears = await fake.clears, before = await fake.calls
        XCTAssertEqual(clears, 1)
        XCTAssertNil(defaults.dictionary(forKey: "siri.indexedEntityIDs"))
        try await db.queue.write { db in try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(3,'Eli',1)") }
        await worker.requestRefresh()
        await worker.waitUntilIdle()
        let after = await fake.calls, indexed = await fake.contains("3", type: "PersonEntity")
        XCTAssertEqual(after, before, "Nothing is indexed after the clear")
        XCTAssertFalse(indexed)
    }
    func testRollbackDoesNotIndex() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex()
        let worker = SiriEntityIndexer(database: db, index: fake, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        // Migration seeds the owner's Me row, which the initial refresh legitimately indexes.
        let before = await fake.calls
        try await db.queue.writeWithoutTransaction { db in
            try db.inTransaction {
                try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(2,'Dana',1)")
                return .rollback
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        let calls = await fake.calls
        XCTAssertEqual(calls, before, "A rolled-back write must cause no additional index calls")
    }
    func testPersistedManifestRemovesRowsDeletedWhileNotRunning() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex()
        let suite = "siri-index-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Simulate the previous process's successfully saved index identity.
        defaults.set(["person": ["42"]], forKey: "siri.indexedEntityIDs")
        let worker = SiriEntityIndexer(database: db, index: fake, defaults: defaults, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        let removed = await fake.removed("42", type: "PersonEntity")
        XCTAssertTrue(removed)
    }
    func testProcessingRunCommitUpdatesShortcutParameters() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex(), updates = CallLog()
        let worker = SiriEntityIndexer(database: db, index: fake, debounce: .milliseconds(10), updateShortcuts: { updates.add("refresh") })
        await worker.start(); await worker.waitUntilIdle()
        XCTAssertEqual(updates.values.count, 1)
        try await db.queue.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract','fixture',0,'xai','fixture',1,1,'cloud',1)")
        }
        await eventually { updates.values.count == 2 }
    }
    /// REVIEW-DAYNAV: catches Spotlight keeping a day titled "Today · ..." after midnight (or a zone change) until some
    /// unrelated database commit happens to re-index it.
    func testMidnightAndAZoneChangeReindexDayTitles() async throws {
        let db = try RecapDatabase(path: ":memory:"), fake = FakeSiriIndex(), updates = CallLog(), center = NotificationCenter()
        let worker = SiriEntityIndexer(database: db, index: fake, debounce: .milliseconds(10), center: center, updateShortcuts: { updates.add("refresh") })
        await worker.start(); await worker.waitUntilIdle()
        XCTAssertEqual(updates.values.count, 1)
        center.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        await eventually { updates.values.count == 2 }
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        await eventually { updates.values.count == 3 }
    }

    func testAmbientPromisesLeaveQueryAndIndexWhileCountedPromisesStay() async throws {
        let f = try SearchFixture(), fake = FakeSiriIndex()
        for n in 0..<3 { try f.chunk("fixture conversation", f.t(Double(n) * 300)) }
        try f.drain()
        let original = try f.conversationIDs()
        let imported = try f.importLane(uid: "ambient-import", recordedAt: f.t(900))
        try f.summary(original[0], body: #"{"title":"Counted","gist":"Fixture"}"#)
        let importConversation: Int64 = try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,ambient,import_id) VALUES(?,?,'2026-05-28','closed',1,?)", arguments: [f.t(900), f.t(905), imported])
            return db.lastInsertedRowID
        }
        let lanes = original + [importConversation]
        try await f.database.queue.write { db in
            for (n, conversation) in lanes.enumerated() {
                let id = n + 10
                try db.execute(sql: "INSERT INTO person(id,name,last_seen) VALUES(?,?,?)", arguments: [id, "Person \(n)", f.t(1_000_000)])
                try db.execute(sql: "INSERT INTO thread(id,title) VALUES(?,?)", arguments: [id, "Topic \(n)"])
                try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [conversation, id])
                try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,1)", arguments: [conversation, id])
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,person_id,thread_id) VALUES(?,?,1,'promise','Send photos','high',?,?)", arguments: ["promise-\(n)", conversation, id, id])
            }
        }
        let worker = SiriEntityIndexer(database: f.database, index: fake, debounce: .milliseconds(10), updateShortcuts: {})
        await worker.start(); await worker.waitUntilIdle()
        let before = await fake.contains("promise-1", type: "FollowUpEntity")
        XCTAssertTrue(before, "The promise starts in a counted conversation")
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE id=?", arguments: [original[1]])
            try db.execute(sql: "UPDATE conversation SET state='merged',merged_into=? WHERE id=?", arguments: [original[0], original[2]])
        }
        let query = FollowUpEntityQuery(database: f.database)
        let values = try await query.suggestedEntities()
        XCTAssertEqual(Set(values.map(\.id)), ["promise-0", "promise-3"], "Ordinary ambient and merged are excluded; ambient imports stay counted")
        let byID = try await query.entities(for: ["promise-1", "promise-2"])
        XCTAssertTrue(byID.isEmpty)
        let people = try await PersonEntityQuery(database: f.database).suggestedEntities()
        XCTAssertEqual(Set(people.map(\.id)), ["1", "10", "13"], "Me remains owner-named; model support must be counted")
        let topics = try await TopicEntityQuery(database: f.database).suggestedEntities()
        XCTAssertEqual(Set(topics.map(\.id)), ["10", "13"])
        let days = try await DayEntityQuery(database: f.database).suggestedEntities()
        XCTAssertEqual(days.count, 1)
        XCTAssertTrue(days[0].line.contains("2 conversations"))
        await eventually {
            let ambient = await fake.removed("promise-1", type: "FollowUpEntity")
            let merged = await fake.removed("promise-2", type: "FollowUpEntity")
            return ambient && merged
        }
        let ambientIndexed = await fake.contains("promise-1", type: "FollowUpEntity")
        let mergedIndexed = await fake.contains("promise-2", type: "FollowUpEntity")
        let countedIndexed = await fake.contains("promise-0", type: "FollowUpEntity")
        let importIndexed = await fake.contains("promise-3", type: "FollowUpEntity")
        XCTAssertFalse(ambientIndexed); XCTAssertFalse(mergedIndexed)
        XCTAssertTrue(countedIndexed); XCTAssertTrue(importIndexed)
        await worker.waitUntilIdle()
        let indexedPeople = await fake.contains("11", type: "PersonEntity")
        let indexedTopics = await fake.contains("11", type: "TopicEntity")
        XCTAssertFalse(indexedPeople); XCTAssertFalse(indexedTopics)
        let importEntity = try await ConversationEntityQuery(database: f.database).entities(for: [String(importConversation)])
        XCTAssertEqual(importEntity.map(\.id), [String(importConversation)])
        let error = await worker.lastError
        XCTAssertNil(error)
    }

}

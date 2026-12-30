import XCTest
import GRDB
@testable import Recap

/// The on-disk fixture has 100k 256-dimensional turns. No code or fixture adds a delay.
/// VT1: a voice edit holds the writer throughout rather than copying the database for each edit.
/// A settings write waits for it, but reads do not. The fixture opens a `DatabasePool` so it can
/// exercise that difference; an in-memory queue would serialize both reads and writes.
@MainActor
final class DB1ResponsivenessTests: XCTestCase {
    private func choices() -> AskModelSettings {
        let name = "db1.tests." + UUID().uuidString, defaults = AccountSettings(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys(), catalog: AskUIModelTests.Catalog())
    }
    func testRecentQuestionsDuringAskVoiceEditDoesNotBlockMain() async throws {
        let f = try AskPeopleActionsTests.Fixture(named: true, onDisk: true)
        try DB1Seed.seed(f)
        let action = try f.action(.correctSpeaker, f.args(.correctSpeaker))
        let model = AskCoordinator(database: f.db, service: nil, choices: choices(), recapActions: f.registry)
        model.select(try XCTUnwrap(model.threads.first))
        let edit = Task { await model.addAction(action) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(model.addingActionUIDs.contains(action.uid), "the real voice edit must still be running")
        let started = CFAbsoluteTimeGetCurrent()
        model.recent()
        let blocked = CFAbsoluteTimeGetCurrent() - started
        await edit.value
        print("DB1 Ask Recent main-actor wait: \(blocked) s")
        XCTAssertEqual(try f.base.saved(action).state, "added", model.message ?? "")
        XCTAssertLessThan(blocked, 0.1)
    }
    /// db1-audit: the Ask card's Undo reverses the same 100k voice edit. It must not freeze the app either.
    func testUndoingAskVoiceEditDoesNotBlockMain() async throws {
        let f = try AskPeopleActionsTests.Fixture(named: true, onDisk: true)
        try DB1Seed.seed(f)
        let action = try f.action(.correctSpeaker, f.args(.correctSpeaker))
        let model = AskCoordinator(database: f.db, service: nil, choices: choices(), recapActions: f.registry)
        model.select(try XCTUnwrap(model.threads.first))
        await model.addAction(action)
        XCTAssertEqual(try f.base.saved(action).state, "added", model.message ?? "")
        let started = CFAbsoluteTimeGetCurrent()
        model.undoAction(try f.base.saved(action))
        model.recent()
        let blocked = CFAbsoluteTimeGetCurrent() - started
        while model.addingActionUIDs.contains(action.uid) { try await Task.sleep(for: .milliseconds(100)) }
        print("DB1 Ask voice Undo main-actor wait: \(blocked) s")
        XCTAssertLessThan(blocked, 0.1)
        XCTAssertEqual(try f.base.saved(action).state, "undone", model.message ?? "")
        XCTAssertNil(model.message)
    }
}

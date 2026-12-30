import XCTest
import GRDB
import SwiftUI
@testable import Recap

final class AskCaptureActionsTests: XCTestCase {
    final class Fixture {
        let queue: QueueFixture
        let suite = "ASKA7." + UUID().uuidString
        let defaults: UserDefaults
        let rules: RecordingRuleStore
        let history: RuleFiringLog
        let pauses: CapturePauseStore
        let exchange: AskService.ExchangeID
        var time: UInt64 = 1_800_000_000_000
        var available = true
        var changes = 0
        var registry: AskCaptureActions {
            AskCaptureActions(database: queue.database, rules: rules, history: history, pauses: pauses, canPause: { self.available }, didChangePause: { self.changes += 1 }, now: { self.time })
        }
        init() throws {
            let queue = try QueueFixture()
            self.queue = queue
            defaults = UserDefaults(suiteName: suite)!
            rules = RecordingRuleStore(defaults: defaults); history = RuleFiringLog(defaults: defaults)
            pauses = try CapturePauseStore(database: queue.database)
            exchange = try queue.database.queue.write { db in
                let value = try AskStore(database: queue.database).beginExchange(db, threadID: nil, question: "Change recording", scope: .everything, scopeLabel: "")
                return .init(threadID: value.threadID, id: value.exchangeID, uid: value.exchangeUID)
            }
        }
        deinit { defaults.removePersistentDomain(forName: suite) }
        func rule(place: Bool = false) -> RecordingRule {
            RecordingRule(effect: .dontRecord, condition: place ? .place(.init(name: "Office", latitude: 40, longitude: -73, radius: 200)) : .time(.init(weekdays: [2,3,4,5,6], start: 540, end: 1020)))
        }
        func json<T: Encodable>(_ value: T) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
        func action(_ action: AskCaptureAction, _ arguments: [String: String] = [:]) throws -> AskAction {
            var state = AskTools.State()
            let output = try AskTools(database: queue.database, asks: AskStore(database: queue.database), captureActions: registry).run(call: .init(callID: "capture", name: action.rawValue, arguments: AskTools.json(arguments)), exchangeID: exchange.id, exchangeUID: exchange.uid, state: &state)
            let object = try AskToolFixture.object(Data(output.utf8))
            XCTAssertEqual(object["status"] as? String, "proposed", output)
            return try XCTUnwrap(AskActionStore(database: queue.database).action(uid: XCTUnwrap(object["uid"] as? String)))
        }
        func saved(_ action: AskAction) throws -> AskAction { try XCTUnwrap(AskActionStore(database: queue.database).action(uid: action.uid)) }
        func markCount() throws -> Int { try queue.count("SELECT count(*) FROM bookmark") }
    }

    func testRegistrySchemasAndReadAreAvailableWithoutWrites() throws {
        let f = try Fixture()
        for action in AskCaptureAction.allCases {
            let definition = try XCTUnwrap(AskTools.definitions.first { $0.name == action.rawValue })
            XCTAssertTrue(AskTools.writes(action.rawValue))
            XCTAssertEqual(definition.parameters["additionalProperties"], .bool(false))
        }
        XCTAssertFalse(AskTools.writes("read_capture_rules"))
        f.rules.save(f.rule(place: true))
        let read = try f.registry.read()
        XCTAssertTrue(read.contains("Office")); XCTAssertTrue(read.contains("pendant_bookmarks"))
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action"), 0)
    }
    func testEveryCancelLeavesAllDomainStateUntouched() throws {
        for kind in AskCaptureAction.allCases {
            let f = try Fixture(), rule = f.rule(place: true)
            f.rules.save(rule)
            f.history.record(.init(time: f.time, kind: .paused, what: "Paused", why: "Office"))
            let mark = try f.queue.database.queue.write { try CaptureBookmarkStore.add($0, at: f.time, label: "Pendant tap") }
            var args: [String: String] = [:]
            switch kind {
            case .createRule: args = ["rule": try f.json(rule)]
            case .editRule: args = ["rule_id": rule.id.uuidString, "rule": try f.json(rule)]
            case .enableRule: args = ["rule_id": rule.id.uuidString, "enabled": "false"]
            case .reorderRules: args = ["rule_ids": try f.json([rule.id])]
            case .deleteRule: args = ["rule_id": rule.id.uuidString]
            case .deleteHistory: break
            case .pause: args = ["length": "1h"]
            case .resume: try f.pauses.pause(length: .oneHour, source: .app, now: f.time)
            case .bookmark: args = ["time": "now"]
            case .unbookmark: args = ["bookmark_id": String(mark.id)]
            }
            let before = try f.registry.read()
            let action = try f.action(kind, args)
            try AskActionStore(database: f.queue.database).finish(uid: action.uid, state: "cancelled")
            try f.registry.apply(uid: action.uid)
            XCTAssertEqual(try f.registry.read(), before, kind.rawValue)
            XCTAssertEqual(f.changes, 0)
        }
    }
    func testReceiptWriteFailureRollsBackDomainChanges() throws {
        let f = try Fixture(), rule = f.rule()
        f.rules.save(rule)
        let edit = try f.action(.enableRule, ["rule_id": rule.id.uuidString, "enabled": "false"])
        let pause = try f.action(.pause, ["length": "1h"])
        let bookmark = try f.action(.bookmark, ["time": "now"])
        try f.queue.database.queue.write { try $0.execute(sql: "CREATE TRIGGER fail_ask_receipt BEFORE UPDATE ON ask_action BEGIN SELECT RAISE(ABORT,'test receipt failure'); END") }
        for action in [edit, pause, bookmark] { XCTAssertThrowsError(try f.registry.apply(uid: action.uid)) }
        XCTAssertEqual(f.rules.rules, [rule]); XCTAssertTrue(f.pauses.intervals.isEmpty)
        XCTAssertEqual(try f.markCount(), 0)
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM capture_pause"), 0)
    }
    func testCreateCancelWritesNothingApplyOnceAndUndo() throws {
        let f = try Fixture(), rule = f.rule(place: true)
        let action = try f.action(.createRule, ["rule": f.json(rule)])
        XCTAssertTrue(f.rules.rules.isEmpty)
        try AskActionStore(database: f.queue.database).finish(uid: action.uid, state: "cancelled")
        try f.registry.apply(uid: action.uid)
        XCTAssertTrue(f.rules.rules.isEmpty)
        let second = try f.action(.createRule, ["rule": f.json(rule)])
        try f.registry.apply(uid: second.uid); try f.registry.apply(uid: second.uid)
        XCTAssertEqual(f.rules.rules.count, 1)
        XCTAssertEqual(f.rules.rules.first?.place, rule.place)
        try f.registry.undo(uid: second.uid); try f.registry.undo(uid: second.uid)
        XCTAssertTrue(f.rules.rules.isEmpty)
        XCTAssertEqual(try f.saved(second).state, "undone")
        XCTAssertTrue(RecordingRuleStore(defaults: f.defaults).rules.isEmpty)
    }
    func testRulePlaceAndConditionsEditUndoRestoresEveryField() throws {
        let f = try Fixture()
        var rule = f.rule(place: true)
        rule.actions.append(.onlyRecord)
        rule.conditions = [.days([2,3]), .timeRange(start: 500, end: 600), .place(id: UUID(), .init(name: "Home", latitude: 41, longitude: -74, radius: 500), inside: false), .calendarBusy(calendarIDs: ["work"], calendarTitles: ["Work"])]
        f.rules.save(rule)
        var edited = rule
        edited.trigger.thing = .calendar(.init(calendarIDs: ["work"], calendarTitles: ["Work"], titleWord: "Doctor", leadMinutes: 10, tailMinutes: 5))
        edited.actions = [.onlyRecord]; edited.enabled = false
        let action = try f.action(.editRule, ["rule_id": rule.id.uuidString, "rule": f.json(edited)])
        XCTAssertEqual(f.rules.rules, [rule])
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(f.rules.rules, [edited])
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(RecordingRuleStore(defaults: f.defaults).rules, [rule])
        XCTAssertTrue(action.detail.hasPrefix("Before: Office · Enabled · Don't record, Only record then"))
        XCTAssertTrue(action.detail.contains("Outside Home")); XCTAssertTrue(action.detail.contains("lead 10"))
    }
    func testEnableReorderDeleteUndoAndStaleRules() throws {
        let f = try Fixture(), first = f.rule(), second = f.rule(place: true)
        f.rules.save(first); f.rules.save(second)
        let enable = try f.action(.enableRule, ["rule_id": first.id.uuidString, "enabled": "false"])
        try f.registry.apply(uid: enable.uid); try f.registry.apply(uid: enable.uid)
        XCTAssertFalse(f.rules.rules[0].enabled)
        try f.registry.undo(uid: enable.uid)
        XCTAssertEqual(f.rules.rules, [first, second])
        let reorder = try f.action(.reorderRules, ["rule_ids": f.json([second.id, first.id])])
        try f.registry.apply(uid: reorder.uid)
        XCTAssertEqual(f.rules.rules, [second, first]); try f.registry.undo(uid: reorder.uid)
        XCTAssertEqual(f.rules.rules, [first, second])
        let deletion = try f.action(.deleteRule, ["rule_id": first.id.uuidString])
        try f.registry.apply(uid: deletion.uid); try f.registry.undo(uid: deletion.uid)
        XCTAssertEqual(f.rules.rules, [first, second])
        let stale = try f.action(.deleteRule, ["rule_id": first.id.uuidString])
        f.rules.delete(first.id)
        XCTAssertThrowsError(try f.registry.apply(uid: stale.uid))
        XCTAssertEqual(f.rules.rules, [second]); XCTAssertEqual(try f.saved(stale).state, "proposed")
        let edited = try f.action(.enableRule, ["rule_id": second.id.uuidString, "enabled": "false"])
        var changed = second; changed.enabled = false; f.rules.save(changed)
        XCTAssertThrowsError(try f.registry.apply(uid: edited.uid))
        XCTAssertEqual(f.rules.rules, [changed])
    }
    func testHistoryRetainsExactLogAndRefusesNewEntriesOnApplyAndUndo() throws {
        let f = try Fixture()
        let entry = RuleFiring(time: f.time, kind: .paused, what: "Paused", why: "At Office", ruleID: UUID())
        f.history.record(entry)
        let action = try f.action(.deleteHistory)
        XCTAssertEqual(f.history.entries, [entry])
        try f.registry.apply(uid: action.uid); try f.registry.apply(uid: action.uid)
        XCTAssertTrue(f.history.entries.isEmpty)
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(RuleFiringLog(defaults: f.defaults).entries, [entry])
        let stale = try f.action(.deleteHistory)
        f.history.record(.init(time: f.time + 1, kind: .resumed, what: "Resumed", why: "Manual"))
        XCTAssertThrowsError(try f.registry.apply(uid: stale.uid))
        let deletion = try f.action(.deleteHistory); try f.registry.apply(uid: deletion.uid)
        f.history.record(entry)
        XCTAssertThrowsError(try f.registry.undo(uid: deletion.uid))
        XCTAssertEqual(f.history.entries, [entry])
    }
    func testPauseCancelApplyOnceUndoKeepsLostIntervalAndNoHardware() throws {
        let f = try Fixture()
        let cancelled = try f.action(.pause, ["length": "1h"])
        XCTAssertTrue(f.pauses.intervals.isEmpty)
        try AskActionStore(database: f.queue.database).finish(uid: cancelled.uid, state: "cancelled")
        try f.registry.apply(uid: cancelled.uid)
        XCTAssertTrue(f.pauses.intervals.isEmpty)
        let action = try f.action(.pause, ["length": "15m"])
        try f.registry.apply(uid: action.uid); try f.registry.apply(uid: action.uid)
        XCTAssertEqual(f.pauses.intervals.count, 1); XCTAssertEqual(f.changes, 1)
        XCTAssertEqual(f.pauses.status(at: f.time), .pausedUntil(f.time + 900_000))
        f.time += 60_000
        try f.registry.undo(uid: action.uid); try f.registry.undo(uid: action.uid)
        XCTAssertEqual(f.pauses.status(at: f.time), .recording)
        XCTAssertTrue(f.pauses.dropsLive(at: f.time - 1))
        XCTAssertTrue(try f.saved(action).detail.contains("The paused stretch was not recorded"))
        XCTAssertEqual(f.changes, 2)
    }
    func testLiveSessionAdapterChangesCaptureWithoutAnyTransportCall() throws {
        let f = try Fixture(), transport = ScriptedTransport(), scheduler = ManualScheduler()
        let session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: scheduler, preferences: f.defaults, settings: try AccountSettings(database: f.queue.database), pauses: f.pauses)
        session.start(); transport.emit(.power(true))
        let device = UUID(); session.select(device); transport.emit(.connected(device))
        var registry = session.askCaptureActions(database: f.queue.database)
        registry.rules = f.rules; registry.history = f.history
        let commands = transport.commands, writes = transport.writes.count
        let action = try f.action(.pause, ["length": "1h"])
        try registry.apply(uid: action.uid)
        XCTAssertTrue(try XCTUnwrap(session.pauseStatus(at: scheduler.now)).isPaused)
        XCTAssertEqual(transport.commands, commands); XCTAssertEqual(transport.writes.count, writes)
        scheduler.now += 1000
        try registry.undo(uid: action.uid)
        XCTAssertEqual(session.pauseStatus(at: scheduler.now), .recording)
        XCTAssertEqual(transport.commands, commands); XCTAssertEqual(transport.writes.count, writes)
    }
    func testAskResumePreservesInMemoryObservationAfterBackwardClockStep() throws {
        let f = try Fixture()
        try f.pauses.pause(length: .untilResume, source: .app, now: f.time)
        f.pauses.observe(now: f.time + 500) // under the persistence threshold
        let resume = try f.action(.resume)
        f.time -= 100
        try f.registry.apply(uid: resume.uid)
        XCTAssertEqual(f.pauses.intervals.last?.observedUntil, f.time + 600)
        XCTAssertTrue(f.pauses.dropsRingRecord(stampedAt: f.time + 600 + CapturePauseInterval.ringMargin - 1))
    }
    func testResumeUndoRestoresDeadlineSourceAndPreservesRecordedGap() throws {
        let f = try Fixture()
        let prior = try XCTUnwrap(f.pauses.pause(length: .oneHour, source: .control, now: f.time))
        f.time += 1000
        let action = try f.action(.resume)
        try f.registry.apply(uid: action.uid); try f.registry.apply(uid: action.uid)
        XCTAssertEqual(f.pauses.status(at: f.time), .recording)
        f.time += 5000
        try f.registry.undo(uid: action.uid)
        let restored = try XCTUnwrap(f.pauses.openPause(at: f.time))
        XCTAssertEqual(restored.deadline, prior.deadline); XCTAssertEqual(restored.source, prior.source)
        XCTAssertFalse(f.pauses.dropsLive(at: f.time - 1))
        XCTAssertTrue(f.pauses.dropsLive(at: prior.start + 1))
        XCTAssertEqual(restored.start, f.time)
    }
    func testPauseStaleTargetExpiryDisconnectAndChangedUndoRefuseCleanly() throws {
        let f = try Fixture()
        let action = try f.action(.pause, ["length": "1h"])
        f.available = false
        XCTAssertThrowsError(try f.registry.apply(uid: action.uid)); XCTAssertTrue(f.pauses.intervals.isEmpty)
        f.available = true
        try f.pauses.pause(length: .fifteenMinutes, source: .app, now: f.time)
        XCTAssertThrowsError(try f.registry.apply(uid: action.uid))
        let resume = try f.action(.resume)
        f.time += 900_000
        XCTAssertThrowsError(try f.registry.apply(uid: resume.uid))
        let second = try f.action(.pause, ["length": "untilResume"])
        try f.registry.apply(uid: second.uid)
        try f.pauses.resume(now: f.time + 1)
        XCTAssertThrowsError(try f.registry.undo(uid: second.uid))
    }
    /// aska7-audit: a disconnected pendant is not a stale target; the owner is told why and can tap again later.
    func testDisconnectedPauseSaysPendantNotConnectedAndStaysConfirmable() throws {
        let f = try Fixture()
        let action = try f.action(.pause, ["length": "1h"])
        f.available = false
        XCTAssertThrowsError(try f.registry.apply(uid: action.uid)) { error in
            XCTAssertEqual(error.localizedDescription, "Pendant not connected. Nothing changed; recording was not paused.")
        }
        XCTAssertTrue(f.pauses.intervals.isEmpty); XCTAssertEqual(f.changes, 0)
        XCTAssertEqual(try f.saved(action).state, "proposed")
        f.available = true
        try f.registry.apply(uid: action.uid)
        XCTAssertTrue(f.pauses.status(at: f.time).isPaused)
        XCTAssertEqual(try f.saved(action).state, "added")
        let missing = AskCaptureActions(database: f.queue.database, rules: f.rules, history: f.history, pauses: nil, canPause: { true }, now: { f.time })
        let resume = try f.action(.resume)
        XCTAssertThrowsError(try missing.apply(uid: resume.uid)) { XCTAssertEqual($0.localizedDescription, "Pause unavailable. Nothing changed.") }
    }
    func testBookmarkCancelApplyOnceUndoAndStaleRemoval() throws {
        let f = try Fixture()
        let cancelled = try f.action(.bookmark, ["time": "now"])
        XCTAssertEqual(try f.markCount(), 0)
        try AskActionStore(database: f.queue.database).finish(uid: cancelled.uid, state: "cancelled")
        try f.registry.apply(uid: cancelled.uid); XCTAssertEqual(try f.markCount(), 0)
        let action = try f.action(.bookmark, ["time": "now"])
        try f.registry.apply(uid: action.uid); try f.registry.apply(uid: action.uid)
        XCTAssertEqual(try f.markCount(), 1)
        let id = try XCTUnwrap(f.queue.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM bookmark") })
        let remove = try f.action(.unbookmark, ["bookmark_id": String(id)])
        try f.registry.apply(uid: remove.uid); try f.registry.apply(uid: remove.uid)
        XCTAssertEqual(try f.markCount(), 0)
        try f.registry.undo(uid: remove.uid)
        let restored = try f.queue.database.queue.read { try CaptureBookmarkStore.read($0, id: id) }
        XCTAssertEqual(restored?.time, Double(f.time) / 1000); XCTAssertEqual(restored?.label, "Pendant tap")
        let stale = try f.action(.unbookmark, ["bookmark_id": String(id)])
        try f.queue.database.queue.write { try $0.execute(sql: "UPDATE bookmark SET label='Changed' WHERE id=?", arguments: [id]) }
        XCTAssertThrowsError(try f.registry.apply(uid: stale.uid)); XCTAssertEqual(try f.markCount(), 1)
        XCTAssertThrowsError(try f.registry.undo(uid: action.uid))
        try f.queue.database.queue.write { try $0.execute(sql: "UPDATE bookmark SET label='Pendant tap' WHERE id=?", arguments: [id]) }
        try f.registry.undo(uid: action.uid); XCTAssertEqual(try f.markCount(), 0)
    }
    @MainActor func testBackgroundToolsSnapshotOwnerRulesBeforeEnteringDatabase() async throws {
        let f = try Fixture(), rule = f.rule(place: true)
        f.rules.save(rule)
        let read = try await Task.detached { try f.registry.read() }.value
        XCTAssertTrue(read.contains("Office"))
        let action = try await Task.detached { try f.action(.enableRule, ["rule_id": rule.id.uuidString, "enabled": "false"]) }.value
        XCTAssertEqual(f.rules.rules, [rule])
        f.rules.setEnabled(rule.id, false)
        XCTAssertThrowsError(try f.registry.apply(uid: action.uid))
        XCTAssertEqual(try f.saved(action).state, "proposed")
    }
    func testExistingUnsupportedRuleTargetsStayUnavailable() throws {
        let f = try Fixture()
        let unsupported = RecordingRule(trigger: .init(thing: .charging, moment: .starts), actions: [.start])
        f.rules.save(unsupported)
        for (kind, args) in [(AskCaptureAction.deleteRule, ["rule_id": unsupported.id.uuidString]), (.enableRule, ["rule_id": unsupported.id.uuidString, "enabled": "false"]), (.editRule, ["rule_id": unsupported.id.uuidString, "rule": try f.json(f.rule())]), (.reorderRules, ["rule_ids": try f.json([unsupported.id])])] {
            XCTAssertThrowsError(try f.registry.propose(kind, arguments: args, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid))
        }
        XCTAssertEqual(f.rules.rules, [unsupported])
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action"), 0)
    }
    func testUnsupportedRulesAndMalformedOrderNeverPropose() throws {
        let f = try Fixture()
        var rule = f.rule()
        for bad in [RecordingRule(trigger: .init(thing: .charging, moment: .while), actions: [.dontRecord]), RecordingRule(trigger: rule.trigger, actions: [.keepPrivate(.noCloudAI)]), RecordingRule(trigger: rule.trigger, actions: [.transcribeWith("cloud")]), RecordingRule(trigger: .init(thing: rule.trigger.thing, moment: .starts), actions: [.start])] {
            XCTAssertThrowsError(try f.registry.propose(.createRule, arguments: ["rule": f.json(bad)], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid))
        }
        rule.notify = true
        XCTAssertThrowsError(try f.registry.propose(.createRule, arguments: ["rule": f.json(rule)], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid))
        XCTAssertEqual(try f.queue.count("SELECT count(*) FROM ask_action"), 0)
        f.rules.save(f.rule())
        XCTAssertThrowsError(try f.registry.propose(.reorderRules, arguments: ["rule_ids": "[]"], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid))
    }
}

@MainActor final class AskCaptureCardTests: XCTestCase {
    func testEveryNewActionRendersInSharedCardAndUndoExplainsLoss() async throws {
        let f = try AskCaptureActionsTests.Fixture()
        var rule = f.rule(place: true)
        rule.actions.append(.onlyRecord)
        f.rules.save(rule)
        let model = AskCoordinator(database: f.queue.database, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: f.queue.database), keys: AskToolFixture.Keys()), captureActions: f.registry)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/aska7-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for kind in AskCaptureAction.allCases {
            var arguments: [String: String] = [:]
            switch kind {
            case .createRule: arguments = ["rule": try f.json(rule)]
            case .editRule: arguments = ["rule_id": rule.id.uuidString, "rule": try f.json(rule)]
            case .enableRule: arguments = ["rule_id": rule.id.uuidString, "enabled": "false"]
            case .reorderRules: arguments = ["rule_ids": try f.json([rule.id])]
            case .deleteRule: arguments = ["rule_id": rule.id.uuidString]
            case .deleteHistory: break
            case .pause: arguments = ["length": "1h"]
            case .resume: try f.pauses.pause(length: .oneHour, source: .app, now: f.time)
            case .bookmark: arguments = ["time": "now"]
            case .unbookmark:
                let mark = try await f.queue.database.queue.write { try CaptureBookmarkStore.add($0, at: f.time, label: "Pendant tap") }
                arguments = ["bookmark_id": String(mark.id)]
            }
            let action = try f.action(kind, arguments)
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                try await LiveAccessibility.host(NavigationStack { AskActionCard(action: action, model: model).padding() }.preferredColorScheme(scheme), size: CGSize(width: 466, height: 678)) { view in
                    let labels = LiveAccessibility.elements(in: view).map(\.label).joined(separator: "\n")
                    XCTAssertTrue(labels.contains("Before:"), labels); XCTAssertTrue(labels.contains("After:"), labels)
                    XCTAssertTrue(labels.contains(kind.button), labels); XCTAssertTrue(labels.contains("Cancel"), labels)
                    let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(kind.rawValue + "-" + mode + ".png"))
                }
            }
        }
        let resume = try f.action(.resume)
        await model.addAction(resume)
        let applied = try f.saved(resume)
        let labels = try await LiveAccessibility.host(AskActionCard(action: applied, model: model), size: CGSize(width: 466, height: 678)) { LiveAccessibility.elements(in: $0).map(\.label).joined(separator: "\n") }
        XCTAssertTrue(labels.contains("Undo"), labels); XCTAssertTrue(labels.contains("paused stretch was not recorded"), labels)
        model.undoAction(applied)
        XCTAssertTrue(f.pauses.status(at: f.time).isPaused)
    }
}

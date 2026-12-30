import XCTest
import GRDB
import SwiftUI
@testable import Recap

final class AskLocalSettingsActionsTests: XCTestCase {
    struct Example {
        let setting: AskLocalSetting
        var target = ""
        let value: String
    }
    static let examples: [Example] = [
        .init(setting: .onDeviceOnly, value: "true"), .init(setting: .provider, value: "anthropic"),
        .init(setting: .processingModel, target: "anthropic", value: "claude-opus-5-5"),
        .init(setting: .answerModel, target: "anthropic", value: "claude-opus-5-5"),
        .init(setting: .favorite, target: "x-ai/grok-4.7", value: "true"),
        .init(setting: .claudeAccount, value: "2"), .init(setting: .claudeName, target: "2", value: "Personal"),
        .init(setting: .summaryEffort, value: "high"), .init(setting: .answerEffort, value: "low"),
        .init(setting: .claudeFallback, value: "true"), .init(setting: .transcriberEngine, value: "apple"),
        .init(setting: .phoneModel, value: "ultra"), .init(setting: .cloudModel, value: "x-ai/grok-stt-2.0"),
        .init(setting: .monthlyLimit, value: "25.50"), .init(setting: .balanceWarning, value: "2.25"),
        .init(setting: .cheaperRoute, value: "false"), .init(setting: .eveningRecap, value: "true"),
        .init(setting: .remindersDestination, target: "fixture-list", value: ""),
        .init(setting: .pendantTap, value: "nothing"), .init(setting: .pendantDoubleTap, value: "newConversation")
    ]
    final class Fixture {
        let database: RecapDatabase
        let settings: AccountSettings
        let exchange: AskService.ExchangeID
        var lists = [ReminderList(id: "fixture-list", title: "Tasks")]
        var registry: AskLocalSettingsActions { .init(database: database, reminderLists: { self.lists }, phoneModelAvailable: { _ in true }) }
        init() throws {
            let database = try RecapDatabase(path: ":memory:")
            self.database = database
            settings = try AccountSettings(database: database)
            settings.set("verified", forKey: BatchRouteState.routeKey)
            settings.set("openrouter", forKey: "processing.provider")
            exchange = try database.queue.write { db in
                let e = try AskStore(database: database).beginExchange(db, threadID: nil, question: "Change my preference", scope: .everything, scopeLabel: "")
                return .init(threadID: e.threadID, id: e.exchangeID, uid: e.exchangeUID)
            }
        }
        func action(_ example: Example) throws -> AskAction {
            let uid = try registry.propose(arguments: ["setting": example.setting.rawValue, "target": example.target, "value": example.value], exchangeID: exchange.id, exchangeUID: exchange.uid)
            return try saved(uid)
        }
        func saved(_ uid: String) throws -> AskAction { try XCTUnwrap(AskActionStore(database: database).action(uid: uid)) }
        func snapshot() throws -> [AccountSettings.Snapshot] {
            try database.queue.read { db in try AccountSettings.snapshot(db, keys: String.fetchAll(db, sql: "SELECT key FROM setting ORDER BY key")) }
        }
    }
    func testEverySettingPlansWithoutWritesCancelApplyOnceAndExactUndo() throws {
        XCTAssertEqual(Set(Self.examples.map(\.setting)), Set(AskLocalSetting.allCases))
        for example in Self.examples {
            let f = try Fixture(), before = try f.snapshot()
            let cancelled = try f.action(example)
            XCTAssertEqual(try f.snapshot(), before)
            try AskActionStore(database: f.database).finish(uid: cancelled.uid, state: "cancelled")
            try f.registry.apply(uid: cancelled.uid)
            XCTAssertEqual(try f.snapshot(), before)
            let action = try f.action(example)
            XCTAssertTrue(action.detail.contains("Before:")); XCTAssertTrue(action.detail.contains("After:"))
            try f.registry.apply(uid: action.uid)
            let applied = try f.snapshot()
            XCTAssertEqual(try f.saved(action.uid).state, "added")
            try f.registry.apply(uid: action.uid)
            XCTAssertEqual(try f.snapshot(), applied)
            try f.registry.undo(uid: action.uid)
            XCTAssertEqual(try f.snapshot(), before, example.setting.rawValue)
            try f.registry.undo(uid: action.uid)
            XCTAssertEqual(try f.snapshot(), before)
            XCTAssertEqual(try f.saved(action.uid).state, "undone")
            for table in ["job", "ask_attempt", "mirror_outbox"] {
                if try f.database.queue.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?)", arguments: [table]) }) == true {
                    XCTAssertEqual(try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") }, 0)
                }
            }
        }
    }
    func testStaleValueContextAndVanishedListRefuseWithoutChanges() throws {
        let f = try Fixture()
        let action = try f.action(.init(setting: .pendantTap, value: "nothing"))
        f.settings.set("newConversation", forKey: PendantButtonAction.tapKey)
        let changed = try f.snapshot()
        XCTAssertThrowsError(try f.registry.apply(uid: action.uid))
        XCTAssertEqual(try f.snapshot(), changed)
        let model = try f.action(.init(setting: .answerModel, target: "anthropic", value: "claude-opus-5-5"))
        f.settings.set("anthropic", forKey: "processing.provider")
        XCTAssertThrowsError(try f.registry.apply(uid: model.uid))
        let list = try f.action(.init(setting: .remindersDestination, target: "fixture-list", value: ""))
        f.lists = []
        XCTAssertThrowsError(try f.registry.apply(uid: list.uid))
        XCTAssertNil(f.settings.object(forKey: "handoff.reminders.listID"))
    }
    func testUndoRestoresManualOnInsteadOfRestoringAutomaticPrivacy() throws {
        let f = try Fixture()
        let key = ServerProcessingMode.onDeviceOnlyKey
        XCTAssertTrue(f.settings.set(NSNumber(value: 2), forKey: key))
        let action = try f.action(.init(setting: .onDeviceOnly, value: "false"))
        try f.registry.apply(uid: action.uid)
        XCTAssertFalse(f.settings.bool(forKey: key))
        try f.registry.undo(uid: action.uid)
        XCTAssertTrue(f.settings.bool(forKey: key))
        XCTAssertEqual((f.settings.object(forKey: key) as? NSNumber)?.intValue, 1)
    }
    func testUndoDoesNotOverwriteLaterOwnerEditAndRestoresMultiKeyState() throws {
        let f = try Fixture()
        f.settings.set("old-list", forKey: "handoff.reminders.listID")
        f.settings.set("Old title", forKey: "handoff.reminders.listTitle")
        let before = try f.snapshot()
        let action = try f.action(.init(setting: .remindersDestination, target: "fixture-list", value: "invented title"))
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(f.settings.string(forKey: "handoff.reminders.listTitle"), "Tasks")
        try f.registry.undo(uid: action.uid)
        XCTAssertEqual(try f.snapshot(), before)
        let next = try f.action(.init(setting: .pendantTap, value: "nothing"))
        try f.registry.apply(uid: next.uid)
        f.settings.set("bookmark", forKey: PendantButtonAction.tapKey)
        XCTAssertThrowsError(try f.registry.undo(uid: next.uid))
        XCTAssertEqual(f.settings.string(forKey: PendantButtonAction.tapKey), "bookmark")
    }
    func testOpenRouterModelSnapshotsApplyAndUndoWithoutSerializationDrift() throws {
        for setting in [AskLocalSetting.processingModel, .answerModel] {
            let f = try Fixture()
            let cached = ProviderModel(id: "fixture/local", name: "Locally cached model", supportedParameters: ["tools", "response_format"], price: .init(prompt: "0.000001", completion: "0.000002", cached: nil, fetchedAt: Date(timeIntervalSince1970: 0)))
            f.settings.set(try JSONEncoder().encode([cached]), forKey: setting == .answerModel ? "ask.modelCatalog" : "processing.modelCatalog.openrouter")
            let before = try f.snapshot()
            for _ in 0..<5 {
                let action = try f.action(.init(setting: setting, target: "openrouter", value: cached.id))
                try f.registry.apply(uid: action.uid)
                XCTAssertEqual(try f.saved(action.uid).state, "added")
                try f.registry.undo(uid: action.uid)
                XCTAssertEqual(try f.snapshot(), before)
            }
        }
    }
    func testAskModelChangesReachTheAIModelKeysAndUndoExactly() throws {
        let f = try Fixture(), before = try f.snapshot()
        let gpt = try f.action(.init(setting: .processingModel, target: "openai", value: "gpt-6.2-sol"))
        try f.registry.apply(uid: gpt.uid)
        XCTAssertEqual(AIPreferences.model(f.settings), "gpt-6.2-sol")
        let back = try f.action(.init(setting: .processingModel, target: "anthropic", value: "claude-sonnet-5-5"))
        try f.registry.apply(uid: back.uid)
        XCTAssertEqual(AIPreferences.model(f.settings), "claude-sonnet-5-5")
        try f.registry.undo(uid: back.uid)
        XCTAssertEqual(AIPreferences.model(f.settings), "gpt-6.2-sol")
        try f.registry.undo(uid: gpt.uid)
        XCTAssertEqual(try f.snapshot(), before)
        XCTAssertThrowsError(try f.action(.init(setting: .answerModel, target: "openai", value: "claude-opus-5-5")))
    }
    func testFailedMultiPreferenceWriteRollsBackReceiptAndAllValues() throws {
        let f = try Fixture()
        let action = try f.action(.init(setting: .remindersDestination, target: "fixture-list", value: ""))
        let before = try f.snapshot()
        try f.database.queue.write { db in
            try db.execute(sql: "CREATE TRIGGER fixture_refuse_title BEFORE INSERT ON setting WHEN new.key='handoff.reminders.listTitle' BEGIN SELECT RAISE(ABORT,'fixture unavailable'); END")
        }
        XCTAssertThrowsError(try f.registry.apply(uid: action.uid))
        XCTAssertEqual(try f.snapshot(), before)
        XCTAssertEqual(try f.saved(action.uid).state, "proposed")
    }
    func testOnlyLocallyKnownCloudModelsAndDownloadedPhoneModelsAreSelectable() throws {
        let f = try Fixture()
        f.settings.set(try JSONEncoder().encode(["fixture/stt"]), forKey: "transcriber.modelCatalog")
        let action = try f.action(.init(setting: .cloudModel, value: "fixture/stt"))
        try f.registry.apply(uid: action.uid)
        XCTAssertEqual(f.settings.string(forKey: "transcriber.model"), "fixture/stt")
        try f.registry.undo(uid: action.uid)
        f.settings.set("apple", forKey: "transcriber.choice")
        XCTAssertThrowsError(try f.action(.init(setting: .phoneModel, value: "ultra")))
        let engine = try f.action(.init(setting: .transcriberEngine, value: "cloud"))
        try f.registry.apply(uid: engine.uid)
        XCTAssertTrue(f.settings.bool(forKey: "transcriber.appleFallback"))
        try f.registry.undo(uid: engine.uid)
        XCTAssertNil(f.settings.object(forKey: "transcriber.appleFallback"))
        f.settings.removeObject(forKey: "transcriber.choice")
        var unavailable = f.registry
        unavailable.phoneModelAvailable = { _ in false }
        XCTAssertThrowsError(try unavailable.propose(arguments: ["setting": "phone_model", "target": "", "value": "ultra"], exchangeID: f.exchange.id, exchangeUID: f.exchange.uid))
    }
    func testToolsRejectSecretsExternalActionsAndInvalidValues() throws {
        let f = try Fixture()
        let tools = AskTools(database: f.database, asks: AskStore(database: f.database))
        XCTAssertTrue(AskTools.writes(AskLocalSettingsAction.name))
        XCTAssertNotNil(AskTools.definitions.first { $0.name == AskLocalSettingsAction.name })
        var state = AskTools.State()
        for setting in ["provider_key", "recovery_code", "mirror", "backup", "mic_gain", "delete_model", "sign_out"] {
            let output = try tools.run(call: .init(callID: "test", name: AskLocalSettingsAction.name, arguments: AskTools.json(["setting": setting, "target": "", "value": ""])), exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, state: &state)
            XCTAssertTrue(output.contains("error"))
        }
        for example in [Example(setting: .claudeAccount, value: "3"), .init(setting: .monthlyLimit, value: "-1"), .init(setting: .onDeviceOnly, value: "yes"), .init(setting: .answerEffort, value: "minimal"), .init(setting: .processingModel, target: "openrouter", value: "unloaded/model")] {
            XCTAssertThrowsError(try f.action(example))
        }
        XCTAssertEqual(try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ask_action") }, 0)
    }
    @MainActor final class PickerState: ObservableObject { @Published var blocked = true }
    struct PickerHost: View {
        @ObservedObject var state: PickerState
        let load: () async -> Void
        var body: some View {
            ModelPickerView(title: "Models", current: "", models: [], loading: false, message: nil,
                            onDeviceOnly: state.blocked, load: load, select: { _ in })
        }
    }
    @MainActor func testLocalOnlyPreferenceRefreshDoesNotStartCatalogFetchBehindCard() async throws {
        let state = PickerState()
        var calls = 0
        try await LiveAccessibility.host(PickerHost(state: state, load: { calls += 1 }), size: CGSize(width: 466, height: 678)) { _ in
            XCTAssertEqual(calls, 0)
            state.blocked = false
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(calls, 0)
        }
    }
    @MainActor func testSharedCardRendersEverySettingAndUndoWithoutProcessingWake() async throws {
        let f = try Fixture()
        let choices = AskModelSettings(defaults: f.settings, keys: AskToolFixture.Keys())
        let phone = AskActionsTests.Phone()
        let coordinator = AskCoordinator(database: f.database, service: nil, choices: choices, phoneActions: phone, localSettingsActions: f.registry)
        coordinator.announceOnDeviceOnly = {}; coordinator.eveningNotificationsAllowed = { true }
        var wakes = 0
        // A TranscriptsModel's own drain posts with itself as sender (any model left in the host app
        // can drain during this long test); the edit wakes Ask could cause post with none, so only those count.
        let token = NotificationCenter.default.addObserver(forName: TranscriptsModel.didDrain, object: nil, queue: .main) { note in
            if !(note.object is TranscriptsModel) { wakes += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/aska6-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for example in Self.examples {
            let action = try f.action(example)
            for (name, size, scheme) in [("folded-light", CGSize(width: 466, height: 678), ColorScheme.light), ("unfolded-dark", CGSize(width: 951, height: 669), .dark)] {
                let labels = try await LiveAccessibility.host(AskActionCard(action: action, model: coordinator).padding(20).preferredColorScheme(scheme), size: size) { view in
                    let image = UIGraphicsImageRenderer(size: size).image { _ in view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(example.setting.rawValue + "-" + name + ".png"))
                    return LiveAccessibility.elements(in: view).map(\.label).joined(separator: "\n")
                }
                XCTAssertTrue(labels.contains("Apply"), labels); XCTAssertTrue(labels.contains("Cancel"), labels)
                XCTAssertTrue(labels.contains("Before:"), labels); XCTAssertTrue(labels.contains("After:"), labels)
            }
            // Coordinator takes the same receipt and must not kick conversation processing.
            do {
                await coordinator.addAction(action)
                let applied = try f.saved(action.uid)
                XCTAssertEqual(applied.state, "added")
                let labels = try await LiveAccessibility.host(AskActionCard(action: applied, model: coordinator).padding(), size: CGSize(width: 466, height: 678)) { LiveAccessibility.elements(in: $0).map(\.label).joined(separator: "\n") }
                XCTAssertTrue(labels.contains("Undo"), labels)
                coordinator.undoAction(applied)
                XCTAssertEqual(try f.saved(action.uid).state, "undone")
            }
        }
        XCTAssertEqual(wakes, 0)
        XCTAssertTrue(phone.requests.isEmpty); XCTAssertTrue(phone.reminders.isEmpty); XCTAssertTrue(phone.events.isEmpty)
    }
    /// aska6-audit: the Settings switch cancels in-flight cloud transfers when turned on; Ask must too.
    /// Turning it off (apply or undo) announces nothing, so nothing is swept and sent.
    @MainActor func testOnDeviceOnlyFromAskStopsCloudWorkLikeSettingsSwitch() async throws {
        let f = try Fixture()
        let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(defaults: f.settings, keys: AskToolFixture.Keys()),
                                         phoneActions: AskActionsTests.Phone(), localSettingsActions: f.registry)
        var announced = 0
        coordinator.announceOnDeviceOnly = { announced += 1 }
        let on = try f.action(.init(setting: .onDeviceOnly, value: "true"))
        await coordinator.addAction(on)
        XCTAssertEqual(try f.saved(on.uid).state, "added")
        XCTAssertEqual(announced, 1)
        coordinator.undoAction(try f.saved(on.uid))
        XCTAssertFalse(f.settings.bool(forKey: "processing.onDeviceOnly"))
        XCTAssertEqual(announced, 1)
        // Undoing an Ask "off" turns the switch back on: that must stop cloud work too.
        f.settings.set(true, forKey: "processing.onDeviceOnly")
        let off = try f.action(.init(setting: .onDeviceOnly, value: "false"))
        await coordinator.addAction(off)
        XCTAssertEqual(announced, 1)
        coordinator.undoAction(try f.saved(off.uid))
        XCTAssertTrue(f.settings.bool(forKey: "processing.onDeviceOnly"))
        XCTAssertEqual(announced, 2)
    }
    /// aska6-audit: Ask never prompts for notifications, so "On" without permission would never deliver.
    @MainActor func testEveningRecapOnRefusesUntilNotificationsAreAllowed() async throws {
        let f = try Fixture()
        let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(defaults: f.settings, keys: AskToolFixture.Keys()),
                                         phoneActions: AskActionsTests.Phone(), localSettingsActions: f.registry)
        coordinator.announceOnDeviceOnly = {}
        var allowed = false
        coordinator.eveningNotificationsAllowed = { allowed }
        let before = try f.snapshot()
        let on = try f.action(.init(setting: .eveningRecap, value: "true"))
        await coordinator.addAction(on)
        XCTAssertEqual(try f.saved(on.uid).state, "proposed")
        XCTAssertEqual(try f.snapshot(), before)
        XCTAssertNotNil(coordinator.message)
        allowed = true
        await coordinator.addAction(try f.saved(on.uid))
        XCTAssertEqual(try f.saved(on.uid).state, "added")
        XCTAssertTrue(f.settings.bool(forKey: EveningRecap.enabledKey))
        // Turning it off never needs permission.
        allowed = false
        let off = try f.action(.init(setting: .eveningRecap, value: "false"))
        await coordinator.addAction(off)
        XCTAssertEqual(try f.saved(off.uid).state, "added")
        XCTAssertFalse(f.settings.bool(forKey: EveningRecap.enabledKey))
    }
}

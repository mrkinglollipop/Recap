import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class AskScreenRoutesTests: XCTestCase {
    private func propose(_ route: AskScreenRoute, _ f: AskToolFixture, target: String = "") throws -> AskAction {
        var state = AskTools.State()
        let result = try f.call(route.rawValue, ["target": target], state: &state)
        XCTAssertEqual(result["status"] as? String, "proposed", "\(result)")
        return try XCTUnwrap(AskActionStore(database: f.database).action(uid: XCTUnwrap(result["uid"] as? String)))
    }
    private func model(_ f: AskToolFixture, phone: AskActionsTests.Phone) throws -> AskCoordinator {
        let defaults = try AccountSettings(database: f.database)
        return AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()), phoneActions: phone)
    }
    func testAllNamedRoutesCancelAndOpenOnceWithoutCallingPhone() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone(), model = try model(f, phone: phone)
        for route in AskScreenRoute.allCases {
            XCTAssertTrue(AskTools.writes(route.rawValue))
            let target = route == .share || route == .deleteRecap ? "1" : ""
            let cancelled = try propose(route, f, target: target)
            model.cancelAction(cancelled)
            await model.addAction(cancelled)
            XCTAssertNil(model.screenAction)
            let action = try propose(route, f, target: target)
            let before = try f.read { try Row.fetchAll($0, sql: "SELECT * FROM conversation") }
            let opened = SiriOpening.shared.request
            await model.addAction(action)
            if route == .files {
                // Files is a tab, not a screen in a sheet: the card closes Ask and selects the Files tab once.
                XCTAssertNil(model.screenAction)
                XCTAssertEqual(SiriOpening.shared.request, opened + 1)
                XCTAssertEqual(SiriOpening.shared.tab, 3)
                SiriOpening.shared.consumed()
            } else {
                XCTAssertEqual(model.screenAction?.kind, route.rawValue)
                XCTAssertEqual(model.screenAction?.target, target)
            }
            model.screenAction = nil
            let reopened = SiriOpening.shared.request
            await model.addAction(action)
            XCTAssertNil(model.screenAction)
            XCTAssertEqual(SiriOpening.shared.request, reopened, "\(route.rawValue) opens only once")
            model.undoAction(action)
            XCTAssertEqual(try f.read { try Row.fetchAll($0, sql: "SELECT * FROM conversation") }, before)
            XCTAssertEqual(try AskActionStore(database: f.database).action(uid: action.uid)?.state, "opened")
        }
        XCTAssertTrue(phone.requests.isEmpty); XCTAssertTrue(phone.events.isEmpty); XCTAssertTrue(phone.reminders.isEmpty)
    }
    func testRedoToolAndPersistedRedoCardOpenScopedImproveWithoutQueuingCloudWork() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone(), model = try model(f, phone: phone)
        let jobs = try f.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM job") }
        var state = AskTools.State()
        let result = try f.call("redo_recap", ["conversation_id": "1"], state: &state)
        let action = try XCTUnwrap(AskActionStore(database:f.database).action(uid:XCTUnwrap(result["uid"] as? String)))
        XCTAssertEqual(action.kind, "redo_recap")
        XCTAssertEqual(action.target, "1")
        await model.addAction(action)
        XCTAssertEqual(model.screenAction?.kind, "redo_recap")
        XCTAssertEqual(model.screenAction?.target, "1")
        XCTAssertEqual(try f.read { try Int.fetchOne($0,sql:"SELECT count(*) FROM job") },jobs)
        let scoped = SpendingModel(settings: nil, defaults: try AccountSettings(database: f.database), database: { f.database },
                                   improveScope: .conversation(1), forceImprove: true)
        scoped.refresh()
        XCTAssertEqual(scoped.plan?.scope, .conversation(1))
        XCTAssertEqual(scoped.plan?.conversations, [1], "Ask redo offers only its target, even when a library Improve would be wider")
        let old = try AskRecapActionsTests.Fixture(), id = try old.completed()
        let legacy = try old.action(.redo,["conversation_id":String(id)])
        let oldModel = AskCoordinator(database:old.queue.database,service:nil,choices:AskModelSettings(defaults:old.defaults,keys:AskToolFixture.Keys()),recapActions:old.registry)
        let before = try old.queue.count("SELECT count(*) FROM job")
        await oldModel.addAction(legacy)
        XCTAssertEqual(AskScreenRoute.resolve(try XCTUnwrap(oldModel.screenAction)),.improve)
        XCTAssertEqual(try old.queue.count("SELECT count(*) FROM job"),before)
    }
    func testRedoToolRejectsMissingOrMergedConversationWithoutStoringAction() throws {
        for target in ["999", "not-an-id", "1"] {
            let f = try AskToolFixture()
            if target == "1" { try f.write { try $0.execute(sql: "UPDATE conversation SET state='merged' WHERE id=1") } }
            let before = try f.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM ask_action") }
            var state = AskTools.State()
            let result = try f.call("redo_recap", ["conversation_id": target], state: &state)
            XCTAssertNotNil(result["error"], target)
            XCTAssertEqual(try f.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM ask_action") }, before)
        }
    }
    func testStaleChangedAndVanishedRecapTargetsRefuseCleanly() async throws {
        for remove in [false, true] {
            let f = try AskToolFixture()
            let action = try propose(.share, f, target: "1")
            try f.write { try $0.execute(sql: remove ? "DELETE FROM conversation WHERE id=1" : "UPDATE conversation SET day='2030-01-01' WHERE id=1") }
            XCTAssertNil(try AskScreenRouteStore(database: f.database).open(uid: action.uid))
            let saved = try XCTUnwrap(AskActionStore(database: f.database).action(uid: action.uid))
            XCTAssertEqual(saved.state, "failed"); XCTAssertTrue(saved.detail.contains("changed"))
        }
    }
    func testUnsupportedTargetsAndSecretsAreRejected() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        for route in AskScreenRoute.allCases {
            let result = try f.call(route.rawValue, ["target": "not-a-real-target"], state: &state)
            XCTAssertNotNil(result["error"], route.rawValue)
            XCTAssertNotNil(try f.call(route.rawValue, ["target": "", "key": "not-a-key"], state: &state)["error"])
        }
    }
    func testSettingsRouteSelectionUsesExistingPages() {
        let pages: [(AskScreenRoute, SettingsPage)] = [(.account,.accountBackup),(.backup,.accountBackup),(.passkeys,.passkeys),(.devices,.devices),(.recovery,.recoveryCode),(.deleteAccount,.deleteAccount),(.keys,.ai),(.pendant,.pendant),(.firmware,.firmware),(.transcription,.transcription),(.spending,.spending),(.improve,.improve),(.mirror,.recapInClaude),(.imports,.imports),(.notifications,.notifications)]
        for (route, page) in pages { XCTAssertEqual(route.settingsPage, page) }
    }
    func testOpenFilesRouteSelectsFilesLibraryAndDescribesMadeByAsk() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone(), model = try model(f, phone: phone)
        let action = try propose(.files, f)
        model.presented = true
        let request = SiriOpening.shared.request
        await model.addAction(action)
        XCTAssertFalse(model.presented)
        XCTAssertNil(model.screenAction)
        XCTAssertGreaterThan(SiriOpening.shared.request, request)
        XCTAssertEqual(SiriOpening.shared.tab, 3)
        XCTAssertTrue(AskScreenRoute.files.definition.description.contains("Made by Ask"))
        SiriOpening.shared.consumed()
    }
    func testEveryNewCardRendersTargetBeforeAfterAndOpen() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone(), model = try model(f, phone: phone)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/aska1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for route in AskScreenRoute.allCases {
            let action = try propose(route, f, target: route == .share || route == .deleteRecap ? "1" : "")
            for (name, size, sizeClass) in [("folded", CGSize(width:466,height:678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width:951,height:669), .regular)] {
                try await LiveAccessibility.host(NavigationStack { AskActionCard(action: action, model: model).padding() }, size: size, sizeClass: sizeClass) { view in
                    let labels = LiveAccessibility.elements(in: view).map(\.label).joined(separator: "\n")
                    for expected in [route.title, "Before:", "After:", "Open", "Cancel"] { XCTAssertTrue(labels.contains(expected), labels) }
                    let image = UIGraphicsImageRenderer(size:size).image { _ in view.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true) }
                    try XCTUnwrap(image.pngData()).write(to:folder.appendingPathComponent(route.rawValue + "-" + name + ".png"))
                }
            }
        }
        XCTAssertTrue(phone.requests.isEmpty)
    }
    func testEveryRouteRendersItsExistingDestinationWithoutActing() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone(), model = try model(f, phone: phone)
        let preferences = try AccountSettings(database: f.database)
        preferences.set(true, forKey: "processing.onDeviceOnly")
        let settings = ProviderSettings(defaults:preferences,keys:AskToolFixture.Keys())
        let imports = ImportsModel(sample:true)
        var deletions = 0
        let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/aska1-shots")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let jobs = try f.read { try Row.fetchAll($0,sql:"SELECT * FROM job ORDER BY id") }
        let conversations = try f.read { try Row.fetchAll($0,sql:"SELECT * FROM conversation ORDER BY id") }
        for route in AskScreenRoute.allCases {
            let action = try propose(route,f,target:route == .share || route == .deleteRecap ? "1" : "")
            let destination = AskScreenDestination(action:action,model:model,settings:settings,account:nil,imports:imports,deleteRecap:{ _, _ in deletions += 1 })
            try await LiveAccessibility.host(destination,size:CGSize(width:466,height:678),sizeClass:.compact) { view in
                let labels = LiveAccessibility.elements(in:view).map(\.label).joined(separator:"\n")
                let expected: String
                switch route {
                case .account,.backup: expected = "Sign In"
                case .passkeys,.devices,.recovery,.deleteAccount: expected = "Sign in to manage your account"
                case .keys: expected = "AI"
                case .share,.deleteRecap: expected = "Deck planning"
                case .export,.diagnostics: expected = "Transcripts"
                case .improve: expected = "Improve Recaps" // SO-F title case (R175)
                default: expected = route.title
                }
                XCTAssertTrue(labels.contains(expected),"\(route): \(labels)")
                if route == .deleteRecap { XCTAssertTrue(labels.contains("More"), labels) }
                let size = CGSize(width:466,height:678)
                let image = UIGraphicsImageRenderer(size:size).image { _ in view.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true) }
                try XCTUnwrap(image.pngData()).write(to:folder.appendingPathComponent("destination-" + route.rawValue + ".png"))
                try labels.write(to:folder.appendingPathComponent("destination-" + route.rawValue + ".txt"),atomically:true,encoding:.utf8)
            }
        }
        XCTAssertEqual(deletions, 0)
        XCTAssertEqual(try f.read { try Row.fetchAll($0,sql:"SELECT * FROM job ORDER BY id") },jobs)
        XCTAssertEqual(try f.read { try Row.fetchAll($0,sql:"SELECT * FROM conversation ORDER BY id") },conversations)
        XCTAssertTrue(phone.requests.isEmpty); XCTAssertTrue(phone.events.isEmpty); XCTAssertTrue(phone.reminders.isEmpty)
    }
    /// home1-audit: Ask's delete sheet reuses Home's list for one recap. Unfolded, its sidebar must show that
    /// recap's day only, not an empty Today claiming nothing was recorded.
    func testDeleteRecapSheetHasNoInventedEmptyToday() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone(), model = try model(f, phone: phone)
        let action = try propose(.deleteRecap, f, target: "1")
        let destination = AskScreenDestination(action: action, model: model, settings: nil, account: nil, imports: nil, deleteRecap: { _, _ in })
        try await LiveAccessibility.host(destination, size: CGSize(width: 951, height: 669), sizeClass: .regular) { view in
            try await Task.sleep(for: .milliseconds(300))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Deck planning") }, labels.joined(separator: "\n"))
            XCTAssertFalse(labels.contains("Nothing recorded yet today"), labels.joined(separator: "\n"))
            XCTAssertFalse(labels.contains { $0 == "Today" || $0.hasPrefix("Today ·") }, labels.joined(separator: "\n"))
        }
    }
    func testFileRouteRejectsChangedOrRemovedFile() throws {
        for remove in [false,true] {
            let f = try AskToolFixture()
            let uid = try f.made.add(.document,spec:MadeFixture.simpleDocument)
            let action = try propose(.share,f,target:"file:" + uid)
            try f.write { try $0.execute(sql:remove ? "DELETE FROM made_item WHERE uid=?" : "UPDATE made_item SET title='Changed' WHERE uid=?",arguments:[uid]) }
            XCTAssertNil(try AskScreenRouteStore(database:f.database).open(uid:action.uid))
            XCTAssertEqual(try AskActionStore(database:f.database).action(uid:action.uid)?.state,"failed")
        }
    }
    func testLegacyHandoffScreensRenderWithoutPermissionOrSave() async throws {
        let f = try AskToolFixture(), phone = AskActionsTests.Phone()
        for (kind, title) in [("reminder", "Reminders"), ("event", "Calendar")] {
            let uid = try AskActionStore(database:f.database).propose(kind:kind,title:"Fixture",start:"2030-01-01T10:00",end:"2030-01-01T11:00",target:"",exchangeID:f.exchange.id,exchangeUID:f.exchange.uid,timeZone:.current)
            let action = try XCTUnwrap(AskActionStore(database:f.database).action(uid:uid))
            let labels = try await LiveAccessibility.host(NavigationStack { AskPhoneHandoffScreen(action:action,phone:phone) },size:CGSize(width:466,height:678)) { LiveAccessibility.elements(in:$0).map(\.label).joined(separator:"\n") }
            XCTAssertTrue(labels.contains(title),labels)
            XCTAssertTrue(phone.requests.isEmpty); XCTAssertTrue(phone.reminders.isEmpty); XCTAssertTrue(phone.events.isEmpty)
        }
    }
}

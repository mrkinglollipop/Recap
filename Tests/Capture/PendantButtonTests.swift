import XCTest
import GRDB
import SwiftUI
import UIKit
@testable import Recap

final class PendantButtonTests: XCTestCase {
    @MainActor func testButtonSettingsNativeRenders() async throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/btn1-ui")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, type) in [("default", DynamicTypeSize.large), ("accessibility", .accessibility5)] {
            let size = CGSize(width: 466, height: 678)
            let root = NavigationStack { List { PendantButtonSettingsSection(settings: settings) }.navigationTitle("Settings") }
                .environment(\.dynamicTypeSize, type).environment(\.locale, Locale(identifier: "en_US"))
            let host = UIHostingController(rootView: root)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.windows.first { $0.isKeyWindow }
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size); window.rootViewController = host
            window.makeKeyAndVisible(); host.view.frame = window.bounds; host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                drawn = host.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        }
    }

    func testProductionPersistenceSavesBoundaryAcrossReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root)
        let disk = try DiskCapturePersistence(storage: storage)
        try disk.newConversation(at: 12_345)
        let path = storage.database.queue.path
        let reopened = try RecapDatabase(path: path)
        XCTAssertEqual(try reopened.queue.read {
            try Int64.fetchAll($0, sql: "SELECT at_time FROM conversation_separation")
        }, [12_345])
    }

    func testNewConversationButtonPreservesUnrelatedAutomaticTemplateEligibility() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root)
        let database = storage.database
        let clock = ManualScheduler()
        let tap = Int64(clock.now)
        let unrelated = tap - 3_600_000
        let left = tap - 10_000
        let right = tap + 10_000
        try database.queue.write { db in
            for start in [unrelated, left, right] {
                let end = start + 1_000
                try db.execute(sql: "INSERT INTO segment(start_time,uid) VALUES(?,?)", arguments: [Double(start) / 1000, UUID().uuidString])
                let segment = db.lastInsertedRowID
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'Transcript','fixture')",
                               arguments: [segment, Double(start) / 1000, Double(end) / 1000])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)",
                               arguments: [segment, start, end])
            }
        }
        let settings = try AccountSettings(database: database)
        let builder = ConversationBuilder(store: ProcessingStore(database: database), coverage: { _ in nil },
                                          now: { right + 1_000 }, settings: { .current(defaults: settings) },
                                          markAutomaticTemplateEligible: true)
        try builder.drain()
        let unrelatedID = try XCTUnwrap(database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE start_time=? AND automatic_template_eligible=1", arguments: [unrelated])
        })
        XCTAssertEqual(try database.queue.read { db in
            try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time")
        }, [unrelated, left])

        XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
        let transport = ScriptedTransport()
        let session = CaptureSession(transport: transport, persistence: try DiskCapturePersistence(storage: storage),
                                     scheduler: clock, preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                     settings: settings, appState: { "background" })
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.button], primary: false))
        button(1, transport: transport); clock.advance(300)

        try database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation"), [tap])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time"), [unrelated, left, right])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT automatic_template_eligible FROM conversation WHERE id=?", arguments: [unrelatedID]), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [left]), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [right]), 0)
        }
        withExtendedLifetime(session) {}
    }

    func testSettingsDefaultsPersistenceFallbackAndAccountIsolation() throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        XCTAssertEqual(PendantButtonAction.preferred(event: 1, settings: settings), .bookmark)
        XCTAssertEqual(PendantButtonAction.preferred(event: 2, settings: settings), .pauseResume)
        for event: Int32 in [1, 2] {
            let key = event == 1 ? PendantButtonAction.tapKey : PendantButtonAction.doubleKey
            for action in PendantButtonAction.allCases {
                XCTAssertTrue(AccountSettings.isAccountKey(key))
                XCTAssertTrue(settings.set(action.rawValue, forKey: key))
                let reopened = try AccountSettings(database: database)
                XCTAssertEqual(PendantButtonAction.preferred(event: event, settings: reopened), action)
            }
        }
        let other = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        XCTAssertEqual(PendantButtonAction.preferred(event: 1, settings: other), .bookmark)
        settings.set("unknown", forKey: PendantButtonAction.doubleKey)
        XCTAssertEqual(PendantButtonAction.preferred(event: 2, settings: settings), .pauseResume)
    }

    func testEveryEventAndActionThroughBackgroundSession() throws {
        for event: Int32 in [1, 2] {
            for action in PendantButtonAction.allCases {
                let database = try RecapDatabase(path: ":memory:")
                let settings = try AccountSettings(database: database)
                settings.set(action.rawValue, forKey: event == 1 ? PendantButtonAction.tapKey : PendantButtonAction.doubleKey)
                let pauses = try CapturePauseStore(database: database)
                let clock = ManualScheduler(), transport = ScriptedTransport(), persistence = MemoryPersistence()
                let defaults = UserDefaults(suiteName: UUID().uuidString)!
                let session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
                    preferences: defaults, settings: settings, appState: { "background" }, pauses: pauses)
                let device = UUID()
                session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
                transport.emit(.characteristics([OmiGATT.button, OmiGATT.features, OmiGATT.haptic], primary: false))
                var features = Data(); features.appendInteger(UInt32(1 << 5))
                transport.emit(.value(OmiGATT.features, features))
                let pressedAt = clock.now
                button(event, transport: transport); clock.advance(300)
                XCTAssertEqual(persistence.bookmarks, action == .bookmark ? [pressedAt] : [])
                XCTAssertEqual(persistence.boundaries, action == .newConversation ? [pressedAt] : [])
                XCTAssertEqual(pauses.status(at: clock.now).isPaused, action == .pauseResume)
                let expectedHaptics = event == 1 ? [Data([1])] : [Data([1]), Data([1])]
                XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), expectedHaptics)
                XCTAssertTrue(persistence.events.contains { $0.kind == "pendant_button" && $0.detail.contains(action.rawValue) })
                if action == .pauseResume {
                    button(event, transport: transport); clock.advance(300)
                    XCTAssertEqual(pauses.status(at: clock.now), .recording)
                    XCTAssertEqual(pauses.intervals.count, 1)
                    XCTAssertNotNil(pauses.intervals.first?.resumedAt)
                }
                withExtendedLifetime(session) {}
            }
        }
    }
    private func button(_ event: Int32, transport: ScriptedTransport) {
        var data = Data(); data.appendInteger(event); data.appendInteger(Int32(0))
        transport.emit(.value(OmiGATT.button, data))
    }
    func testTapThenDoubleSuppressesTapAndUnmappedEventsDoNothing() {
        let clock = ManualScheduler()
        // Use the same deterministic scheduler as the dispatcher.
        let subject = PendantButtonDispatcher(scheduler: clock)
        var fired: [PendantButtonAction] = []
        let perform: (PendantButtonAction, UInt64) -> Void = { action, _ in fired.append(action) }
        subject.receive(1, action: .bookmark, perform: perform)
        clock.advance(200)
        subject.receive(2, action: .pauseResume, perform: perform)
        clock.advance(1000)
        XCTAssertEqual(fired, [.pauseResume])
        for event: Int32 in [0, 3, 4, 5, 99] { subject.receive(event, action: .bookmark, perform: perform) }
        clock.advance(1000)
        XCTAssertEqual(fired, [.pauseResume])
        subject.receive(1, action: .bookmark, perform: perform); subject.cancel(); clock.advance(300)
        XCTAssertEqual(fired, [.pauseResume])
    }
    func testMissingFeatureOrCharacteristicSkipsHapticAndDisconnectCancelsTap() throws {
        for features: UInt32 in [0, 1 << 5] {
            let clock = ManualScheduler(), transport = ScriptedTransport(), persistence = MemoryPersistence()
            let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
            let session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
                preferences: UserDefaults(suiteName: UUID().uuidString)!, settings: settings)
            let device = UUID()
            session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
            transport.emit(.characteristics(features == 0 ? [OmiGATT.features, OmiGATT.haptic] : [OmiGATT.features], primary: false))
            var data = Data(); data.appendInteger(features); transport.emit(.value(OmiGATT.features, data))
            button(1, transport: transport); clock.advance(300)
            XCTAssertEqual(persistence.bookmarks.count, 1)
            XCTAssertTrue(transport.writes.filter { $0.0 == OmiGATT.haptic }.isEmpty)
            button(1, transport: transport); transport.emit(.disconnected("range")); clock.advance(300)
            XCTAssertEqual(persistence.bookmarks.count, 1)
            withExtendedLifetime(session) {}
        }
    }
    func testRuleTransitionFeedbackUsesExplicitReplayStateInsteadOfTimestamp() throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        settings.set(true, forKey: "pendant.haptic.pauseResume")
        let pauses = try CapturePauseStore(database: database)
        let clock = ManualScheduler(), transport = ScriptedTransport(), persistence = MemoryPersistence()
        let session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
            preferences: UserDefaults(suiteName: UUID().uuidString)!, settings: settings, pauses: pauses)
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.features, OmiGATT.haptic], primary: false))
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.value(OmiGATT.features, features))

        XCTAssertNotNil(session.rulesPause(at: clock.now - 1_000, feedback: false))
        XCTAssertTrue(session.rulesEnd(at: clock.now - 500, feedback: false))
        XCTAssertTrue(transport.writes.filter { $0.0 == OmiGATT.haptic }.isEmpty)

        // A live transition can carry an earlier persisted timestamp; feedback must not depend on a second clock read.
        XCTAssertNotNil(session.rulesPause(at: clock.now - 2, feedback: true))
        XCTAssertTrue(session.rulesEnd(at: clock.now - 1, feedback: true))
        clock.advance(300)
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([2]), Data([1]), Data([1])])
    }
}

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

    @MainActor func testNewConversationButtonPreservesUnrelatedAutomaticTemplateEligibility() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root)
        let database = storage.database
        let clock = ManualScheduler()
        let tap = Int64(clock.now)
        let unrelated = tap - 3_600_000
        let left = tap - 10_000
        let right = tap + 10_000
        try await database.queue.write { db in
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
        let unrelatedIDValue = try await database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE start_time=? AND automatic_template_eligible=1", arguments: [unrelated])
        }
        let unrelatedID = try XCTUnwrap(unrelatedIDValue)
        let initialConversations = try await database.queue.read { db in
            try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time")
        }
        XCTAssertEqual(initialConversations, [unrelated, left])

        XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
        let committed = expectation(description: "new conversation committed")
        let transport = ScriptedTransport()
        let session = CaptureSession(transport: transport,
                                     persistence: try DiskCapturePersistence(storage: storage, boundaryCommitObserver: { _, _ in committed.fulfill() }),
                                     scheduler: clock, preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                     settings: settings, appState: { "background" })
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.button], primary: false))
        button(1, transport: transport); clock.advance(300)
        await fulfillment(of: [committed], timeout: 5)
        try await waitForReceiptsEmpty(storage)

        try await database.queue.read { db in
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

    // MARK: - Pendant New Conversation receipts and neighbourhood rebuilds

    @MainActor func testNewConversationAndBookmarkReturnWhileWriterHeldAndAckInOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root)
        let database = storage.database
        let clock = ManualScheduler()
        let tap = Int64(clock.now)
        let left = tap - 10_000, right = tap + 10_000
        try seedChunkedLines(database, starts: [left, right], now: right + 1_000)
        let settings = try AccountSettings(database: database)
        XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
        XCTAssertTrue(settings.set(PendantButtonAction.bookmark.rawValue, forKey: PendantButtonAction.doubleKey))
        let lock = NSLock()
        var commits = 0
        let committed = expectation(description: "boundary committed")
        let transport = ScriptedTransport()
        let disk = try DiskCapturePersistence(storage: storage, boundaryCommitObserver: { _, _ in
            lock.lock(); commits += 1; lock.unlock()
            committed.fulfill()
        })
        let session = CaptureSession(transport: transport, persistence: disk, scheduler: clock,
                                     preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                     settings: settings, appState: { "background" })
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.button, OmiGATT.features, OmiGATT.haptic], primary: false))
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.value(OmiGATT.features, features))

        let locked = expectation(description: "writer held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        database.queue.asyncWriteWithoutTransaction { _ in
            locked.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + .seconds(5)), .success, "held writer timed out")
        }
        await fulfillment(of: [locked], timeout: 5)
        let pressedAt = clock.now
        button(1, transport: transport); clock.advance(300)
        button(2, transport: transport)
        XCTAssertEqual(try receiptNames(storage).count, 1)
        XCTAssertFalse(transport.writes.contains { $0.0 == OmiGATT.haptic })
        let whileHeld = try await database.queue.read { db -> (Int, Int) in
            let separations = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_separation") ?? 0
            let marks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM bookmark WHERE label='Pendant tap'") ?? 0
            return (separations, marks)
        }
        XCTAssertEqual(whileHeld.0, 0)
        XCTAssertEqual(whileHeld.1, 0)

        release.signal()
        await fulfillment(of: [committed], timeout: 5)
        try await waitForHapticWrites(transport, count: 3, clock: clock)
        lock.lock(); let commitCount = commits; lock.unlock()
        XCTAssertEqual(commitCount, 1)
        try await waitForReceiptsEmpty(storage)
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([1]), Data([1]), Data([1])])
        try await database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation"), [Int64(pressedAt)])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM bookmark WHERE label='Pendant tap'"), 1)
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time"), [left, right])
        }
        withExtendedLifetime(session) {}
    }

    @MainActor func testDurableReceiptReplaysAfterInterruptionAndCommittedReceiptDoesNotDuplicate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root)
        let database = storage.database
        let clock = ManualScheduler()
        let tap = Int64(clock.now)
        let left = tap - 10_000, right = tap + 10_000
        try seedChunkedLines(database, starts: [left, right], now: right + 1_000)
        let settings = try AccountSettings(database: database)
        XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
        let settled = expectation(description: "interrupted press settled")
        let disk = try DiskCapturePersistence(storage: storage, onButtonActionSettled: fulfillOnce(settled))
        let transport = ScriptedTransport()
        let session = CaptureSession(transport: transport, persistence: disk, scheduler: clock,
                                     preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                     settings: settings, appState: { "background" })
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.button], primary: false))
        let locked = expectation(description: "writer held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        database.queue.asyncWriteWithoutTransaction { _ in
            locked.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + .seconds(5)), .success, "held writer timed out")
        }
        await fulfillment(of: [locked], timeout: 5)
        button(1, transport: transport); clock.advance(300)
        XCTAssertEqual(try receiptNames(storage).count, 1)
        let before = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_separation") ?? 0
        }
        XCTAssertEqual(before, 0)

        disk.cancelPendingButtonActions()
        release.signal()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(try receiptNames(storage).count, 1)
        let afterInterrupt = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_separation") ?? 0
        }
        XCTAssertEqual(afterInterrupt, 0)

        let recovered = expectation(description: "receipt replayed")
        let next = try DiskCapturePersistence(storage: storage, onButtonActionSettled: fulfillOnce(recovered))
        next.recoverNewConversations { XCTFail("Recovery failed: \($0)") }
        await fulfillment(of: [recovered], timeout: 5)
        try await waitForReceiptsEmpty(storage)
        let uidValue = try await database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT uid FROM conversation_separation")
        }
        let uid = try XCTUnwrap(uidValue)
        try await database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation"), [tap])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time"), [left, right])
        }

        let receipt = storage.liveDirectory.appendingPathComponent("pending-boundaries", isDirectory: true).appendingPathComponent(uid)
        try ArchiveFiles.write(Data(String(tap).utf8), to: receipt)
        let idempotent = expectation(description: "committed receipt cleaned")
        let last = try DiskCapturePersistence(storage: storage, onButtonActionSettled: fulfillOnce(idempotent))
        last.recoverNewConversations { XCTFail("Idempotent recovery failed: \($0)") }
        await fulfillment(of: [idempotent], timeout: 5)
        try await waitForReceiptsEmpty(storage)
        try await database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation"), [tap])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time"), [left, right])
        }
        withExtendedLifetime(session) {}
        withExtendedLifetime(next) {}
        withExtendedLifetime(last) {}
    }

    @MainActor func testTwoQuickNewConversationPressesProduceOrderedBoundaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root)
        let database = storage.database
        let clock = ManualScheduler()
        let tap = Int64(clock.now)
        let left = tap - 10_000, right = tap + 10_000
        try seedChunkedLines(database, starts: [left, right], now: right + 1_000)
        let settings = try AccountSettings(database: database)
        XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.doubleKey))
        let committed = expectation(description: "both boundaries committed")
        committed.expectedFulfillmentCount = 2
        let disk = try DiskCapturePersistence(storage: storage, boundaryCommitObserver: { _, _ in committed.fulfill() })
        let transport = ScriptedTransport()
        let session = CaptureSession(transport: transport, persistence: disk, scheduler: clock,
                                     preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                     settings: settings, appState: { "background" })
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.button, OmiGATT.features, OmiGATT.haptic], primary: false))
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.value(OmiGATT.features, features))
        let first = clock.now
        button(2, transport: transport)
        clock.advance(50)
        let second = clock.now
        button(2, transport: transport)
        await fulfillment(of: [committed], timeout: 10)
        try await waitForHapticWrites(transport, count: 4, clock: clock)
        try await waitForReceiptsEmpty(storage)
        try await database.queue.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation ORDER BY at_time"), [Int64(first), Int64(second)])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time"), [left, right])
        }
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([1]), Data([1]), Data([1]), Data([1])])
        withExtendedLifetime(session) {}
    }

    @MainActor func testLateTranscriptArrivalOrdersProduceConsistentBoundaryAndEligibility() async throws {
        for tapFirst in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let storage = try RecapStorage(root: root)
            let database = storage.database
            let clock = ManualScheduler()
            let tap = Int64(clock.now)
            let left = tap - 10_000, right = tap + 10_000
            try seedChunkedLines(database, starts: [left], now: left + 1_000)
            let settings = try AccountSettings(database: database)
            XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
            let committed = expectation(description: "boundary committed \(tapFirst)")
            let disk = try DiskCapturePersistence(storage: storage, boundaryCommitObserver: { _, _ in committed.fulfill() })
            let transport = ScriptedTransport()
            let session = CaptureSession(transport: transport, persistence: disk, scheduler: clock,
                                         preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                         settings: settings, appState: { "background" })
            let device = UUID()
            session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
            transport.emit(.characteristics([OmiGATT.button], primary: false))

            func addLaterChunk() throws {
                try database.queue.write { conn in
                    try conn.execute(sql: "INSERT INTO segment(start_time,uid) VALUES(?,?)", arguments: [Double(right) / 1000, UUID().uuidString])
                    let segment = conn.lastInsertedRowID
                    try conn.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'Later line','fixture')",
                                     arguments: [segment, Double(right) / 1000, Double(right + 1_000) / 1000])
                    try conn.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)",
                                     arguments: [segment, right, right + 1_000])
                }
                let current = try AccountSettings(database: database)
                let builder = ConversationBuilder(store: ProcessingStore(database: database), coverage: { _ in nil },
                                                  now: { right + 2_000 }, settings: { .current(defaults: current) },
                                                  markAutomaticTemplateEligible: true)
                try builder.drain()
            }

            if tapFirst {
                button(1, transport: transport); clock.advance(300)
                await fulfillment(of: [committed], timeout: 10)
                try addLaterChunk()
            } else {
                try addLaterChunk()
                button(1, transport: transport); clock.advance(300)
                await fulfillment(of: [committed], timeout: 10)
            }
            try await waitForReceiptsEmpty(storage)
            try await database.queue.read { conn in
                XCTAssertEqual(try Int64.fetchAll(conn, sql: "SELECT at_time FROM conversation_separation"), [tap])
                XCTAssertEqual(try Int64.fetchAll(conn, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time"), [left, right])
                XCTAssertEqual(try Int.fetchOne(conn, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [left]), 1)
                let rightEligible = try Int.fetchOne(conn, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [right])
                XCTAssertEqual(rightEligible, tapFirst ? 1 : 0)
            }
            withExtendedLifetime(session) {}
        }
    }

    @MainActor func testNeighborhoodBoundaryMatchesRebuildAllWithAndWithoutNearbyCalendar() async throws {
        for nearCalendar in [false, true] {
            let rootA = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let rootB = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                try? FileManager.default.removeItem(at: rootA)
                try? FileManager.default.removeItem(at: rootB)
            }
            let clock = ManualScheduler()
            let tap = Int64(clock.now)
            let storageA = try RecapStorage(root: rootA)
            let storageB = try RecapStorage(root: rootB)
            for storage in [storageA, storageB] {
                try seedNeighborhoodLibrary(storage.database, tap: tap, nearCalendar: nearCalendar)
            }
            try DiskCapturePersistence(storage: storageA).newConversation(at: UInt64(tap))

            let settings = try AccountSettings(database: storageB.database)
            XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
            let committed = expectation(description: "neighborhood boundary \(nearCalendar)")
            let lock = NSLock()
            var scopes: [Bool] = []
            let prepared = try DiskCapturePersistence(storage: storageB, boundaryCommitObserver: { full, _ in
                lock.lock(); scopes.append(full); lock.unlock()
                committed.fulfill()
            })
            let transport = ScriptedTransport()
            let session = CaptureSession(transport: transport, persistence: prepared, scheduler: clock,
                                         preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                         settings: settings, appState: { "background" })
            let device = UUID()
            session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
            transport.emit(.characteristics([OmiGATT.button], primary: false))
            button(1, transport: transport); clock.advance(300)
            await fulfillment(of: [committed], timeout: 10)
            try await waitForReceiptsEmpty(storageB)

            XCTAssertEqual(try snapshotLibrary(storageB.database), try snapshotLibrary(storageA.database))
            lock.lock(); let seen = scopes; lock.unlock()
            XCTAssertEqual(seen, [nearCalendar], "nearby calendar should use the full fallback")
            withExtendedLifetime(session) {}
        }
    }

    @MainActor func testLargeLibraryBoundaryOccupationNormalAndFallbackBenchmark() async throws {
        let environment = ProcessInfo.processInfo.environment
        let count = max(1, Int(environment["RECAP_PENDANT_BENCH_CONVERSATIONS"] ?? "") ?? 150)
        let linesPerConversation = max(4, Int(environment["RECAP_PENDANT_BENCH_LINES"] ?? "") ?? 4)
        let onlyFallback = environment["RECAP_PENDANT_BENCH_CASE"] == "fallback"
        let cases: [(label: String, nearCalendar: Bool)] = onlyFallback
            ? [("fallback", true)] : [("normal", false), ("fallback", true)]
        let layout = largeLibraryLayout(count: count, linesPerConversation: linesPerConversation)
        let lastStart = layout.lastStart
        let tap = lastStart + 15_000
        let previousRecorder = HeatActivity.recorder
        HeatActivity.recorder = { _, _ in }
        defer { HeatActivity.recorder = previousRecorder; _ = HeatActivity.takeCosts() }

        for (label, nearCalendar) in cases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let storage = try RecapStorage(root: root)
            let database = storage.database
            try seedLargeLibrary(database, count: count, linesPerConversation: linesPerConversation)
            if nearCalendar {
                try await database.queue.write { db in
                    try ConversationHints.storeCalendar(db, [
                        ConversationHints.CalendarRecord(id: "evt-large", occurrence: tap - 60_000, title: "Large Sync",
                                                         start: tap - 60_000, end: tap + 60_000, others: 1, attendees: ["Dana"])
                    ], from: tap - 120_000, to: tap + 120_000)
                }
            }
            let settings = try AccountSettings(database: database)
            XCTAssertTrue(settings.set(PendantButtonAction.newConversation.rawValue, forKey: PendantButtonAction.tapKey))
            XCTAssertTrue(settings.set(PendantButtonAction.pauseResume.rawValue, forKey: PendantButtonAction.doubleKey))
            let pauses = try CapturePauseStore(database: database)
            let lock = NSLock()
            var observations: [(full: Bool, ns: UInt64)] = []
            let committed = expectation(description: "benchmark \(label)")
            let disk = try DiskCapturePersistence(storage: storage, boundaryCommitObserver: { full, nanoseconds in
                lock.lock(); observations.append((full, nanoseconds)); lock.unlock()
                committed.fulfill()
            })
            let clock = ManualScheduler()
            clock.now = UInt64(tap)
            let transport = ScriptedTransport()
            let session = CaptureSession(transport: transport, persistence: disk, scheduler: clock,
                                         preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                         settings: settings, appState: { "background" }, pauses: pauses)
            let device = UUID()
            session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
            transport.emit(.characteristics([OmiGATT.button, OmiGATT.features, OmiGATT.haptic], primary: false))
            var features = Data(); features.appendInteger(UInt32(1 << 5))
            transport.emit(.value(OmiGATT.features, features))
            let seqBefore = try await database.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0 }
            let untouchedBefore = try await database.queue.read { conn in
                try String.fetchAll(conn, sql: """
                    SELECT quote(id)||'|'||quote(start_time)||'|'||quote(end_time)||'|'||quote(transcript_rev)||'|'||quote(update_hint)
                    FROM conversation WHERE start_time<? ORDER BY start_time,id
                    """, arguments: [lastStart])
            }
            _ = HeatActivity.takeCosts()
            let pressStart = DispatchTime.now().uptimeNanoseconds
            button(1, transport: transport)
            clock.advance(300)
            let pressReturnMs = Double(DispatchTime.now().uptimeNanoseconds - pressStart) / 1_000_000
            var pauseMs: Double?
            if !nearCalendar {
                let pauseStart = DispatchTime.now().uptimeNanoseconds
                button(2, transport: transport)
                pauseMs = Double(DispatchTime.now().uptimeNanoseconds - pauseStart) / 1_000_000
                XCTAssertTrue(pauses.status(at: clock.now).isPaused)
            }
            await fulfillment(of: [committed], timeout: 10)
            if !nearCalendar { try await waitForHapticWrites(transport, count: 3, clock: clock) }
            try await waitForReceiptsEmpty(storage)
            let seqAfter = try await database.queue.read { try Int64.fetchOne($0, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0 }
            let untouchedAfter = try await database.queue.read { conn in
                try String.fetchAll(conn, sql: """
                    SELECT quote(id)||'|'||quote(start_time)||'|'||quote(end_time)||'|'||quote(transcript_rev)||'|'||quote(update_hint)
                    FROM conversation WHERE start_time<? ORDER BY start_time,id
                    """, arguments: [lastStart])
            }
            lock.lock(); let recorded = observations; lock.unlock()
            XCTAssertEqual(recorded.count, 1)
            let observation = try XCTUnwrap(recorded.first)
            XCTAssertEqual(observation.full, nearCalendar)
            let costs = HeatActivity.takeCosts()
            XCTAssertEqual(costs[nearCalendar ? "conversation_regroup.all" : "conversation_regroup.stretch"]?.count, 1)
            XCTAssertNil(costs[nearCalendar ? "conversation_regroup.stretch" : "conversation_regroup.all"])
            XCTAssertEqual(untouchedBefore, untouchedAfter)
            XCTAssertLessThan(seqAfter - seqBefore, 30)
            let occupationMs = Double(observation.ns) / 1_000_000
            print("4T benchmark \(label) conversations=\(count) lines=\(count * linesPerConversation) full=\(observation.full) occupationMs=\(occupationMs) pressReturnMs=\(pressReturnMs) pauseMs=\(pauseMs ?? -1) seqDelta=\(seqAfter - seqBefore)")
            try await database.queue.read { conn in
                XCTAssertEqual(try Int64.fetchAll(conn, sql: "SELECT at_time FROM conversation_separation"), [tap])
                XCTAssertEqual(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM conversation WHERE state!='merged'"), count + 1)
            }
            if !nearCalendar {
                XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([1]), Data([1]), Data([1])])
            }
            withExtendedLifetime(session) {}
        }
    }

    private func seedNeighborhoodLibrary(_ database: RecapDatabase, tap: Int64, nearCalendar: Bool) throws {
        let old = tap - 10_000_000
        let left = tap - 10_000, right = tap + 10_000
        try seedChunkedLines(database, starts: [old, left, right], now: right + 1_000)
        try database.queue.write { db in
            if nearCalendar {
                try ConversationHints.storeCalendar(db, [
                    ConversationHints.CalendarRecord(id: "evt-neighborhood", occurrence: tap - 60_000, title: "Planning",
                                                     start: tap - 60_000, end: tap + 60_000, others: 1, attendees: ["Dana"])
                ], from: tap - 120_000, to: tap + 120_000)
            }
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,'call-neighborhood','active')",
                           arguments: [Double(tap - 5_000) / 1000, ConversationHints.callStart])
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,'call-neighborhood','active')",
                           arguments: [Double(tap + 5_000) / 1000, ConversationHints.callEnd])
            guard let splitID = try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE start_time=? AND state!='merged'", arguments: [left]),
                  let leftSegment = try Int64.fetchOne(db, sql: "SELECT segment_id FROM transcript_chunk WHERE CAST(round(start_time*1000) AS INTEGER)=?", arguments: [left]),
                  let rightSegment = try Int64.fetchOne(db, sql: "SELECT segment_id FROM transcript_chunk WHERE CAST(round(start_time*1000) AS INTEGER)=?", arguments: [right]) else { return }
            try db.execute(sql: "UPDATE conversation SET bookmark_override=1, owner_signal='matters', state='closed', recap_speech_ms=0 WHERE id=?", arguments: [splitID])
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,finished_at) VALUES('extract',?,0,'xai','fixture',1,1,'low','cloud',0)", arguments: [String(splitID)])
            let runID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?)",
                           arguments: [String(splitID), #"{"title":"Prior recap","gist":"Old"}"#, runID])
            try db.execute(sql: "INSERT INTO collection(uid,name,created_at) VALUES('col-neighborhood','Work',0)")
            let collectionID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(?,?,0)", arguments: [collectionID, splitID])
            try db.execute(sql: "INSERT INTO conversation_color(conversation_id,color,added_at) VALUES(?,'blue',0)", arguments: [splitID])
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('item-l',?,?,'promise','Left task','high')", arguments: [splitID, runID])
            let leftItem = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,'Left quote')", arguments: [leftItem, leftSegment, left, left + 1_000])
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('item-r',?,?,'promise','Right task','high')", arguments: [splitID, runID])
            let rightItem = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,'Right quote')", arguments: [rightItem, rightSegment, right, right + 1_000])
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at) VALUES('ambient','manual',?,?,1,0,'owner',0)", arguments: [old, old + 1_000])
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,duration_ms,state,created_at) VALUES('import-neighborhood','text','paste',?,'owner',5000,'ready',0)", arguments: [tap - 500_000])
        }
        try MicSleepStore.save(MicSleepSpan(id: "sleep-neighborhood", start: UInt64(tap - 5_000), end: UInt64(tap - 1_000),
                                            observedUntil: UInt64(tap - 1_000)), database: database)
    }

    private func snapshotLibrary(_ database: RecapDatabase) throws -> [String] {
        try database.queue.read { db in
            let queries: [(String, String)] = [
                ("conversation", """
                    SELECT quote(c.start_time)||'|'||quote(c.end_time)||'|'||quote(c.day)||'|'||quote(c.state)||'|'||quote(m.start_time)||'|'||quote(c.transcript_rev)||'|'||quote(c.automatic_template_eligible)||'|'||quote(c.bookmark_override)||'|'||quote(c.owner_signal)||'|'||quote(c.calendar_event_id)||'|'||quote(c.ambient)||'|'||quote(c.hidden_reason)||'|'||quote(c.import_id)||'|'||quote(c.update_hint)||'|'||quote(c.recap_speech_ms) AS line FROM conversation c LEFT JOIN conversation m ON m.id=c.merged_into ORDER BY c.start_time,c.end_time,c.state,c.id
                    """),
                ("separation", "SELECT quote(at_time) AS line FROM conversation_separation ORDER BY at_time,uid"),
                ("summary", """
                    SELECT quote(c.start_time)||'|'||quote(s.scope)||'|'||quote(s.body)||'|'||quote(s.input_rev)||'|'||quote(s.coverage_start)||'|'||quote(s.coverage_end)||'|'||quote(s.title_owner_edited)||'|'||quote(s.gist_owner_edited)||'|'||quote(s.sections_owner_edited) AS line FROM summary s LEFT JOIN conversation c ON CAST(c.id AS TEXT)=s.scope_key ORDER BY c.start_time,s.scope,s.scope_key
                    """),
                ("job", """
                    SELECT quote(c.start_time)||'|'||quote(j.kind)||'|'||quote(j.reason)||'|'||quote(j.input_rev)||'|'||quote(j.desired)||'|'||quote(j.state)||'|'||quote(j.part)||'|'||quote(j.parts) AS line FROM job j LEFT JOIN conversation c ON CAST(c.id AS TEXT)=j.target ORDER BY c.start_time,j.kind,j.reason,j.input_rev,j.part
                    """),
                ("item", """
                    SELECT quote(i.uid)||'|'||quote(c.start_time)||'|'||quote(i.text)||'|'||quote(i.owner_state) AS line FROM item i JOIN conversation c ON c.id=i.conversation_id ORDER BY i.uid
                    """),
                ("collection", """
                    SELECT quote(cl.uid)||'|'||quote(c.start_time) AS line FROM collection_item ci JOIN collection cl ON cl.id=ci.collection_id JOIN conversation c ON c.id=ci.conversation_id ORDER BY cl.uid,c.start_time
                    """),
                ("color", """
                    SELECT quote(cc.color)||'|'||quote(c.start_time) AS line FROM conversation_color cc JOIN conversation c ON c.id=cc.conversation_id ORDER BY cc.color,c.start_time
                    """),
                ("rollup", "SELECT quote(scope_key)||'|'||quote(rev) AS line FROM rollup_input ORDER BY scope_key"),
                ("adjustment", """
                    SELECT quote(kind)||'|'||quote(origin)||'|'||quote(start_time)||'|'||quote(end_time)||'|'||quote(at_time)||'|'||quote(value)||'|'||quote(previous_value)||'|'||quote(reason)||'|'||quote(undone_at) AS line FROM conversation_adjustment ORDER BY kind,origin,start_time,end_time,at_time,value,created_at,id
                    """),
            ]
            var result: [String] = []
            for (name, sql) in queries {
                for line in try String.fetchAll(db, sql: sql) { result.append("\(name):\(line)") }
            }
            return result
        }
    }

    private func largeLibraryLayout(count: Int, linesPerConversation: Int) -> (base: Int64, spacing: Int64, lastStart: Int64) {
        let base: Int64 = 1_790_000_000_000
        let spacing = max(1_200_000, Int64(linesPerConversation) * 10_000 + 300_000)
        return (base, spacing, base + Int64(max(0, count - 1)) * spacing)
    }

    private struct LargeLibrarySetupTimeout: Error, LocalizedError {
        let completed: Int
        let count: Int
        let lines: Int
        var errorDescription: String? {
            "Large library fixture setup timed out after 600 seconds at \(completed)/\(count) conversations (\(lines) lines each)"
        }
    }

    private func seedLargeLibrary(_ database: RecapDatabase, count: Int, linesPerConversation: Int) throws {
        let setupStart = DispatchTime.now().uptimeNanoseconds
        let deadline = setupStart &+ UInt64(600) * 1_000_000_000
        let layout = largeLibraryLayout(count: count, linesPerConversation: linesPerConversation)
        let settings = try AccountSettings(database: database)
        let builder = ConversationBuilder(store: ProcessingStore(database: database), coverage: { _ in nil },
                                          now: { layout.lastStart + 60_000 }, settings: { .current(defaults: settings) })
        let batchSize = 20
        var completed = 0
        while completed < count {
            let batchEnd = min(count, completed + batchSize)
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                throw LargeLibrarySetupTimeout(completed: completed, count: count, lines: linesPerConversation)
            }
            try database.queue.write { conn in
                for index in completed..<batchEnd {
                    let start = layout.base + Int64(index) * layout.spacing
                    try conn.execute(sql: "INSERT INTO segment(start_time,uid) VALUES(?,?)", arguments: [Double(start) / 1000, UUID().uuidString])
                    let segment = conn.lastInsertedRowID
                    for part in 0..<linesPerConversation {
                        let chunkStart = start + Int64(part) * 10_000
                        let chunkEnd = chunkStart + 2_000
                        try conn.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'Line','fixture')",
                                         arguments: [segment, Double(chunkStart) / 1000, Double(chunkEnd) / 1000])
                        try conn.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)",
                                         arguments: [segment, chunkStart, chunkEnd])
                    }
                }
            }
            try builder.drain()
            completed = batchEnd
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                throw LargeLibrarySetupTimeout(completed: completed, count: count, lines: linesPerConversation)
            }
        }
    }

    func testHapticPatternsStayOrderedAndDisconnectDropsPendingPulses() throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        let clock = ManualScheduler(), transport = ScriptedTransport(), persistence = MemoryPersistence()
        let session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
                                     preferences: UserDefaults(suiteName: UUID().uuidString)!, settings: settings)
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.features, OmiGATT.haptic], primary: false))
        var features = Data(); features.appendInteger(UInt32(1 << 5))
        transport.emit(.value(OmiGATT.features, features))

        session.previewHaptic([1, 1])
        session.previewHaptic([2])
        clock.advance(400)
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([1]), Data([1]), Data([2])])

        transport.writes.removeAll()
        session.previewHaptic([1, 1])
        transport.emit(.disconnected("range"))
        clock.advance(400)
        XCTAssertEqual(transport.writes.filter { $0.0 == OmiGATT.haptic }.map(\.1), [Data([1])])
        withExtendedLifetime(session) {}
    }

    @MainActor private func waitForHapticWrites(_ transport: ScriptedTransport, count: Int, clock: ManualScheduler) async throws {
        for _ in 0..<60 {
            if transport.writes.filter({ $0.0 == OmiGATT.haptic }).count >= count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
            clock.advance(250)
        }
        XCTFail("Haptic patterns incomplete: expected \(count), got \(transport.writes.filter { $0.0 == OmiGATT.haptic }.count)")
    }

    private func fulfillOnce(_ expectation: XCTestExpectation) -> () -> Void {
        let lock = NSLock()
        var fulfilled = false
        return {
            lock.lock(); defer { lock.unlock() }
            guard !fulfilled else { return }
            fulfilled = true
            expectation.fulfill()
        }
    }

    private func receiptNames(_ storage: RecapStorage) throws -> [String] {
        let directory = storage.liveDirectory.appendingPathComponent("pending-boundaries", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { UUID(uuidString: $0) != nil }.sorted()
    }

    private func waitForReceiptsEmpty(_ storage: RecapStorage) async throws {
        for _ in 0..<100 {
            if try receiptNames(storage).isEmpty { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Receipts remained: \(try receiptNames(storage))")
    }

    private func seedChunkedLines(_ database: RecapDatabase, starts: [Int64], now: Int64) throws {
        try database.queue.write { db in
            for start in starts {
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
                                          now: { now }, settings: { .current(defaults: settings) },
                                          markAutomaticTemplateEligible: true)
        try builder.drain()
    }
}

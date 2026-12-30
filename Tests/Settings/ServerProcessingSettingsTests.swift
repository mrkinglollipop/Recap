import XCTest
import Combine
import Foundation
import SwiftUI
@testable import Recap

@MainActor final class ServerProcessingSettingsTests: XCTestCase {
    private final class BlockingGate: @unchecked Sendable {
        private let lock = NSLock()
        private let releaseSemaphore = DispatchSemaphore(value: 0)
        private var entered = false
        private var exited = false
        private var released = false
        private var enterWaiters: [CheckedContinuation<Void, Never>] = []
        private var exitWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndBlock(timeout: DispatchTimeInterval = .seconds(5)) {
            let toResume: [CheckedContinuation<Void, Never>]
            lock.lock()
            entered = true
            toResume = enterWaiters
            enterWaiters.removeAll()
            let alreadyReleased = released
            lock.unlock()
            for continuation in toResume { continuation.resume() }
            if !alreadyReleased {
                _ = releaseSemaphore.wait(timeout: .now() + timeout)
            }
            let exitResume: [CheckedContinuation<Void, Never>]
            lock.lock()
            exited = true
            exitResume = exitWaiters
            exitWaiters.removeAll()
            lock.unlock()
            for continuation in exitResume { continuation.resume() }
        }

        func waitUntilEntered() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if entered {
                    lock.unlock()
                    continuation.resume()
                } else {
                    enterWaiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func waitUntilExited() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if exited {
                    lock.unlock()
                    continuation.resume()
                } else {
                    exitWaiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func release() {
            lock.lock()
            let shouldSignal = !released
            released = true
            lock.unlock()
            if shouldSignal { releaseSemaphore.signal() }
        }
    }

    private func makeSettings() throws -> AccountSettings {
        try AccountSettings(database: RecapDatabase(path: ":memory:"))
    }

    private func presence(_ state: ServerProcessingPresence.State, mode: ServerProcessingMode = .serverOnly,
                          choice: ServerProcessingMode? = nil, available: Bool? = true,
                          waiting: Int = 0, held: Int = 0) -> ServerProcessingPresence {
        ServerProcessingPresence(choice: choice, mode: mode, available: available, state: state, waiting: waiting, held: held)
    }

    func testInitRefreshAndWatchDoNotBlockMainThreadWithBlockingReader() async throws {
        let settings = try makeSettings()
        let readGate = BlockingGate()
        let firstRecapGate = BlockingGate()
        defer { readGate.release(); firstRecapGate.release() }
        let readOnMain = Flag()
        let firstRecapOnMain = Flag()
        let readCalls = Box(0)
        let target = presence(.server, mode: .serverOnly, waiting: 2)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                if Thread.isMainThread { readOnMain.value = true }
                let call = readCalls.value + 1
                readCalls.value = call
                if call == 1 { readGate.enterAndBlock() }
                return (true, target)
            },
            readFirstRecapsEnabled: {
                if Thread.isMainThread { firstRecapOnMain.value = true }
                firstRecapGate.enterAndBlock()
                return true
            },
            usage: { nil },
            kick: {},
            notifications: NotificationCenter()
        )

        // Init returns immediately without waiting for the blocked reader and defaults safely to iPhone.
        XCTAssertFalse(model.hasServer)
        XCTAssertEqual(model.presence, ServerProcessingSettings.defaultPresence)
        XCTAssertFalse(model.firstRecapsEnabled)

        await readGate.waitUntilEntered()
        XCTAssertFalse(readOnMain.value, "Server presence read must run off the main thread")

        // Polling watch() runs off the main thread and supersedes the init refresh cleanly.
        let watchTask = Task { await model.watch(every: 60) }
        defer { watchTask.cancel() }
        readGate.release()
        await firstRecapGate.waitUntilEntered()
        XCTAssertFalse(firstRecapOnMain.value, "First-recap policy read must run off the main thread")
        firstRecapGate.release()

        await model.refreshNow()
        XCTAssertTrue(model.hasServer)
        XCTAssertEqual(model.presence, target)
        XCTAssertTrue(model.firstRecapsEnabled)
        watchTask.cancel()
        await watchTask.value
    }

    func testSignOutDiscardsInFlightRefreshAndClearsAudioSize() async throws {
        let settings = try makeSettings()
        let sessions = PassthroughSubject<String?, Never>()
        let readGate = BlockingGate()
        let usageGate = BlockingGate()
        defer { readGate.release(); usageGate.release() }
        let shouldBlock = Flag()
        let signedInPresence = presence(.server, mode: .serverOnly, waiting: 1)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                if shouldBlock.value { readGate.enterAndBlock() }
                return (true, signedInPresence)
            },
            readFirstRecapsEnabled: { true },
            usage: {
                await Task.detached {
                    usageGate.enterAndBlock()
                    return Int64(9_999)
                }.value
            },
            kick: {},
            sessionChanges: sessions.eraseToAnyPublisher(),
            notifications: NotificationCenter()
        )

        await model.refreshNow()
        XCTAssertTrue(model.hasServer)
        XCTAssertEqual(model.presence, signedInPresence)
        XCTAssertTrue(model.firstRecapsEnabled)

        shouldBlock.value = true
        let staleRefresh = Task { await model.refreshNow() }
        let staleUsage = Task { await model.loadAudioSize() }
        await readGate.waitUntilEntered()
        await usageGate.waitUntilEntered()

        sessions.send(nil)
        XCTAssertFalse(model.hasServer)
        XCTAssertEqual(model.presence, ServerProcessingSettings.defaultPresence)
        XCTAssertFalse(model.firstRecapsEnabled)
        XCTAssertNil(model.audioBytes)

        readGate.release()
        usageGate.release()
        await staleRefresh.value
        await staleUsage.value

        XCTAssertFalse(model.hasServer, "Stale refresh from before sign-out must be discarded")
        XCTAssertEqual(model.presence, ServerProcessingSettings.defaultPresence)
        XCTAssertFalse(model.firstRecapsEnabled)
        XCTAssertNil(model.audioBytes, "Stale audio size from before sign-out must be discarded")
    }

    func testAccountSwitchDiscardsPreviousAccountReadAndLoadsNewAccount() async throws {
        let settings = try makeSettings()
        let sessions = PassthroughSubject<String?, Never>()
        let firstAccountGate = BlockingGate()
        let secondAccountGate = BlockingGate()
        defer { firstAccountGate.release(); secondAccountGate.release() }
        let calls = Box(0)
        let accountAPresence = presence(.waiting, mode: .serverOnly, waiting: 4)
        let accountBPresence = presence(.server, mode: .serverFallback, waiting: 0)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                let n = calls.value + 1
                calls.value = n
                if n == 1 {
                    firstAccountGate.enterAndBlock()
                    return (true, accountAPresence)
                }
                secondAccountGate.enterAndBlock()
                return (true, accountBPresence)
            },
            readFirstRecapsEnabled: { false },
            usage: { nil },
            kick: {},
            sessionChanges: sessions.eraseToAnyPublisher(),
            notifications: NotificationCenter()
        )

        await firstAccountGate.waitUntilEntered()
        sessions.send("account-b")
        XCTAssertFalse(model.hasServer)
        XCTAssertEqual(model.presence, ServerProcessingSettings.defaultPresence)

        await secondAccountGate.waitUntilEntered()
        firstAccountGate.release()
        await firstAccountGate.waitUntilExited()
        secondAccountGate.release()
        await secondAccountGate.waitUntilExited()
        await model.waitForRefreshForTesting()

        XCTAssertTrue(model.hasServer)
        XCTAssertEqual(model.presence, accountBPresence)
    }

    func testChooseAndOnDeviceOnlyGuardAgainstStaleInFlightRefresh() async throws {
        let settings = try makeSettings()
        let center = NotificationCenter()
        let staleChooseGate = BlockingGate()
        let stalePrivacyGate = BlockingGate()
        defer { staleChooseGate.release(); stalePrivacyGate.release() }
        let phase = Box(0)
        let serverOnly = presence(.server, mode: .serverOnly, choice: .serverOnly)
        let iphoneChoice = presence(.iphone, mode: .iphone, choice: .iphone)
        let privacyOverride = presence(.iphone, mode: .iphone, choice: .serverOnly)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                let step = phase.value
                if step == 0 {
                    phase.value = 1
                    staleChooseGate.enterAndBlock()
                    return (true, serverOnly)
                }
                if step == 1 {
                    return (true, iphoneChoice)
                }
                if step == 2 {
                    phase.value = 3
                    stalePrivacyGate.enterAndBlock()
                    return (true, serverOnly)
                }
                return (true, privacyOverride)
            },
            readFirstRecapsEnabled: { false },
            usage: { nil },
            kick: {},
            notifications: center
        )

        await staleChooseGate.waitUntilEntered()
        model.choose(.iphone)
        XCTAssertEqual(model.presence.choice, .iphone)
        XCTAssertEqual(model.presence.mode, .iphone)
        staleChooseGate.release()
        await staleChooseGate.waitUntilExited()
        await model.waitForRefreshForTesting()
        XCTAssertEqual(model.presence, iphoneChoice, "Pre-choose read must not overwrite the new mode")

        phase.value = 2
        let stalePrivacyRefresh = Task { await model.refreshNow() }
        await stalePrivacyGate.waitUntilEntered()
        center.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "onDeviceOnly"])
        stalePrivacyGate.release()
        await stalePrivacyRefresh.value
        await model.waitForRefreshForTesting()
        XCTAssertEqual(model.presence, privacyOverride, "Pre-onDeviceOnly read must not overwrite local-only state")
    }

    func testCancelledWatchNeverAppliesStaleReadResult() async throws {
        let settings = try makeSettings()
        let readGate = BlockingGate()
        defer { readGate.release() }
        let firstRecapsCalled = Flag()
        let blockWatch = Flag()
        let serverOnly = presence(.server, mode: .serverOnly)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                if blockWatch.value { readGate.enterAndBlock() }
                return (blockWatch.value, blockWatch.value ? serverOnly : ServerProcessingSettings.defaultPresence)
            },
            readFirstRecapsEnabled: {
                firstRecapsCalled.value = true
                return true
            },
            usage: { nil },
            kick: {},
            notifications: NotificationCenter()
        )
        await model.waitForRefreshForTesting()

        blockWatch.value = true
        let watchTask = Task { await model.watch(every: 60) }
        await readGate.waitUntilEntered()
        watchTask.cancel()
        readGate.release()
        await watchTask.value

        XCTAssertFalse(firstRecapsCalled.value, "Cancelled refresh must stop before secondary reads")
        XCTAssertFalse(model.hasServer)
        XCTAssertEqual(model.presence, ServerProcessingSettings.defaultPresence)
        XCTAssertFalse(model.firstRecapsEnabled)
    }

    /// Release finding #1171-2: on a signed-in cold open where initial presence is delayed, TranscriptionSettingsScreen
    /// must continue polling after the first presence lands so later outages or held recordings appear while open.
    func testTranscriptionScreenContinuesPollingAfterDelayedColdPresenceLoad() async throws {
        let settings = try makeSettings()
        let initGate = BlockingGate()
        let screenFirstGate = BlockingGate()
        defer { initGate.release(); screenFirstGate.release() }
        let calls = Box(0)
        let phase = Box(0)
        let initialPresence = presence(.server, mode: .serverOnly, waiting: 0, held: 0)
        let updatedPresence = presence(.waiting, mode: .serverOnly, waiting: 3, held: 1)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                let n = calls.value + 1
                calls.value = n
                if n == 1 { initGate.enterAndBlock() }
                if n == 2 { screenFirstGate.enterAndBlock() }
                return phase.value == 0 ? (true, initialPresence) : (true, updatedPresence)
            },
            readFirstRecapsEnabled: { false },
            usage: { nil },
            kick: {},
            notifications: NotificationCenter()
        )
        await initGate.waitUntilEntered()
        XCTAssertFalse(model.hasServer, "Cold model starts with hasServer=false while initial presence read is held")

        let transcriber = TranscriberSettings(defaults: settings, keys: FakeProviderKeys())
        let provider = ProviderSettings(defaults: settings, keys: FakeProviderKeys())
        let view = NavigationStack {
            TranscriptionSettingsScreen(transcriber: transcriber, provider: provider, server: model,
                                        prepare: false, serverWatchInterval: 0.05)
        }
        try await LiveAccessibility.host(view, size: CGSize(width: 466, height: 678)) { _ in
            // Screen's .task runs while hasServer is still false and enters the first screen refresh.
            await screenFirstGate.waitUntilEntered()
            XCTAssertFalse(model.hasServer)
            initGate.release()
            screenFirstGate.release()

            var loadedInitial = false
            for _ in 0..<100 {
                if model.hasServer && model.presence == initialPresence { loadedInitial = true; break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(loadedInitial, "Initial delayed presence must load while screen is open")

            phase.value = 1
            var polledUpdate = false
            for _ in 0..<100 {
                if model.presence == updatedPresence { polledUpdate = true; break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(polledUpdate, "TranscriptionSettingsScreen must keep polling after cold delayed presence load")
            XCTAssertEqual(model.presence, updatedPresence)
        }
    }

    /// Release finding #1171-2: when signed out (hasServer stays false), TranscriptionSettingsScreen must stop
    /// polling after its initial check instead of running a background timer loop.
    func testTranscriptionScreenStaysQuietWhenSignedOut() async throws {
        let settings = try makeSettings()
        let readCalls = Box(0)
        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                readCalls.value += 1
                return (false, ServerProcessingSettings.defaultPresence)
            },
            readFirstRecapsEnabled: { false },
            usage: { nil },
            kick: {},
            notifications: NotificationCenter()
        )
        await model.waitForRefreshForTesting()

        let transcriber = TranscriberSettings(defaults: settings, keys: FakeProviderKeys())
        let provider = ProviderSettings(defaults: settings, keys: FakeProviderKeys())
        let view = NavigationStack {
            TranscriptionSettingsScreen(transcriber: transcriber, provider: provider, server: model,
                                        prepare: false, serverWatchInterval: 0.05)
        }
        try await LiveAccessibility.host(view, size: CGSize(width: 466, height: 678)) { _ in
            try await Task.sleep(for: .milliseconds(150))
            await model.waitForRefreshForTesting()
            let callsAfterInitialCheck = readCalls.value
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(model.hasServer)
            XCTAssertEqual(readCalls.value, callsAfterInitialCheck,
                           "Signed-out TranscriptionSettingsScreen must stay quiet and not keep polling")
        }
    }

    /// Bugbot review on #1172: if a concurrent `refresh()` supersedes `watchWhenSignedIn`'s first cold `refreshNow()`
    /// while `hasServer` is still false, `watchWhenSignedIn` must wait for the replacement refresh and keep polling.
    func testWatchWhenSignedInDoesNotExitWhenConcurrentRefreshSupersedesColdRead() async throws {
        let settings = try makeSettings()
        let initGate = BlockingGate()
        let watchFirstGate = BlockingGate()
        let concurrentRefreshGate = BlockingGate()
        defer { initGate.release(); watchFirstGate.release(); concurrentRefreshGate.release() }
        let calls = Box(0)
        let phase = Box(0)
        let initialPresence = presence(.server, mode: .serverOnly, waiting: 0, held: 0)
        let updatedPresence = presence(.waiting, mode: .serverOnly, waiting: 2, held: 1)

        let model = ServerProcessingSettings(
            settings: settings,
            read: {
                let n = calls.value + 1
                calls.value = n
                if n == 1 { initGate.enterAndBlock() }
                if n == 2 { watchFirstGate.enterAndBlock() }
                if n == 3 { concurrentRefreshGate.enterAndBlock() }
                return phase.value == 0 ? (true, initialPresence) : (true, updatedPresence)
            },
            readFirstRecapsEnabled: { false },
            usage: { nil },
            kick: {},
            notifications: NotificationCenter()
        )
        await initGate.waitUntilEntered()

        let watchTask = Task { await model.watchWhenSignedIn(every: 0.05) }
        defer { watchTask.cancel() }
        await watchFirstGate.waitUntilEntered()
        XCTAssertFalse(model.hasServer)

        // Supersede watchWhenSignedIn's first refreshNow() with a concurrent refresh() while hasServer is still false.
        model.refresh()
        await concurrentRefreshGate.waitUntilEntered()
        initGate.release()
        watchFirstGate.release()
        concurrentRefreshGate.release()

        var loadedInitial = false
        for _ in 0..<100 {
            if model.hasServer && model.presence == initialPresence { loadedInitial = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(loadedInitial, "Replacement refresh must populate initial presence")

        phase.value = 1
        var polledUpdate = false
        for _ in 0..<100 {
            if model.presence == updatedPresence { polledUpdate = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(polledUpdate, "watchWhenSignedIn must keep polling after its cold refresh was superseded")
        watchTask.cancel()
        await watchTask.value
    }
}
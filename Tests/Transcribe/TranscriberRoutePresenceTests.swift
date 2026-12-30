import XCTest
import Foundation
@testable import Recap

@MainActor final class TranscriberRoutePresenceTests: XCTestCase {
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

    override func setUp() {
        super.setUp()
        TranscriberRuntime.resetServerPresenceForTesting()
    }

    override func tearDown() {
        TranscriberRuntime.resetServerPresenceForTesting()
        super.tearDown()
    }

    private func makeSettings(choice: TranscriberChoice) throws -> TranscriberSettings {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        defaults.set(choice.rawValue, forKey: "transcriber.choice")
        return TranscriberSettings(defaults: defaults, keys: FakeProviderKeys())
    }

    private func makeProvider(onDeviceOnly: Bool = false) throws -> ProviderSettings {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        defaults.set(onDeviceOnly, forKey: "processing.onDeviceOnly")
        return ProviderSettings(defaults: defaults, keys: FakeProviderKeys())
    }

    private nonisolated static let serverWaiting = ServerProcessingPresence(
        choice: .serverOnly, mode: .serverOnly, available: true, state: .waiting, waiting: 2
    )

    func testRouteAndRefreshDoNotBlockMainThreadAndUpdateServerWaitWordingOffMain() async throws {
        let gate = BlockingGate()
        defer { gate.release() }
        let readOnMain = Flag()
        let readCalls = Box(0)

        TranscriberRuntime.configureServerPresenceForTesting(
            reader: {
                if Thread.isMainThread { readOnMain.value = true }
                readCalls.value += 1
                gate.enterAndBlock()
                return Self.serverWaiting
            },
            notificationCenter: NotificationCenter()
        )

        let settings = try makeSettings(choice: .cloud)
        let provider = try makeProvider(onDeviceOnly: false)

        // Synchronous route() reads only cached state (never blocks main thread, never defaults to server-waits).
        let syncRoute = TranscriberRuntime.route(settings: settings, provider: provider)
        XCTAssertEqual(readCalls.value, 0, "Synchronous route() must not invoke liveRead on the main thread")
        XCTAssertFalse(TranscriberRuntime.cachedServerWaits)
        XCTAssertNotEqual(syncRoute.line, TranscriberRoute.offlineServerWaitLine)

        // refreshRoute() returns immediately and runs the server presence read off the main thread.
        let immediate = TranscriberRuntime.refreshRoute(settings: settings)
        XCTAssertEqual(settings.activeRoute, immediate)
        await gate.waitUntilEntered()
        XCTAssertFalse(readOnMain.value, "Server presence read must run off the main thread")
        gate.release()
        await TranscriberRuntime.waitForServerPresenceRefreshForTesting()

        XCTAssertTrue(TranscriberRuntime.cachedServerWaits)
        var offline = TranscriberRoute.resolve(
            choice: .cloud, onDeviceOnly: false, hasNetwork: false, hasKey: true,
            parakeetCached: false, appleFallback: true, model: settings.model, modelName: "Grok Speech to Text"
        )
        offline.presentCloudBlocker(fallback: true, serverWaits: TranscriberRuntime.cachedServerWaits)
        XCTAssertEqual(offline.line, TranscriberRoute.offlineServerWaitLine)
    }

    func testNonCloudAndOnDeviceOnlyRoutesDoNotReadServerPresenceOrDefaultToCloud() async throws {
        let readCalls = Box(0)
        TranscriberRuntime.configureServerPresenceForTesting(
            reader: {
                readCalls.value += 1
                return Self.serverWaiting
            },
            notificationCenter: NotificationCenter()
        )

        let appleSettings = try makeSettings(choice: .apple)
        let appleRoute = TranscriberRuntime.refreshRoute(settings: appleSettings)
        await TranscriberRuntime.waitForServerPresenceRefreshForTesting()
        XCTAssertEqual(appleRoute.engine, .apple)
        XCTAssertEqual(appleRoute.line, "Using this iPhone · Apple")
        XCTAssertEqual(readCalls.value, 0)

        let parakeetSettings = try makeSettings(choice: .parakeet)
        let parakeetRoute = TranscriberRuntime.refreshRoute(settings: parakeetSettings)
        await TranscriberRuntime.waitForServerPresenceRefreshForTesting()
        XCTAssertNotEqual(parakeetRoute.engine, .cloud(model: parakeetSettings.model))
        XCTAssertEqual(readCalls.value, 0)

        let cloudSettings = try makeSettings(choice: .cloud)
        let onDeviceProvider = try makeProvider(onDeviceOnly: true)
        let localOnlyRoute = TranscriberRuntime.route(settings: cloudSettings, provider: onDeviceProvider)
        XCTAssertEqual(localOnlyRoute.line, "On-device only is on")
        XCTAssertNotEqual(localOnlyRoute.engine, .cloud(model: cloudSettings.model))
        XCTAssertEqual(readCalls.value, 0)
    }

    func testSignOutAndAccountSwitchDiscardStaleInFlightServerPresence() async throws {
        // 1. Sign-out while presence read is blocked discards stale server-wait presence.
        do {
            let gate = BlockingGate()
            defer { gate.release() }
            TranscriberRuntime.configureServerPresenceForTesting(
                reader: {
                    gate.enterAndBlock()
                    return Self.serverWaiting
                },
                notificationCenter: NotificationCenter()
            )
            let settings = try makeSettings(choice: .cloud)
            _ = TranscriberRuntime.refreshRoute(settings: settings)
            await gate.waitUntilEntered()

            TranscriberRuntime.handleServerPresenceAccountChange(signedIn: false, settings: settings)
            XCTAssertFalse(TranscriberRuntime.cachedServerWaits)

            gate.release()
            await gate.waitUntilExited()
            await TranscriberRuntime.waitForServerPresenceRefreshForTesting()
            XCTAssertFalse(TranscriberRuntime.cachedServerWaits, "Signed-out state must not be overwritten by pre-sign-out presence")
        }

        // 2. Account switch while Account A's read is blocked discards Account A and keeps Account B's presence.
        TranscriberRuntime.resetServerPresenceForTesting()
        do {
            let firstGate = BlockingGate()
            let secondGate = BlockingGate()
            defer { firstGate.release(); secondGate.release() }
            let calls = Box(0)
            let accountB = ServerProcessingPresence(choice: .iphone, mode: .iphone, available: true, state: .iphone, waiting: 0)
            TranscriberRuntime.configureServerPresenceForTesting(
                reader: {
                    let n = calls.value + 1
                    calls.value = n
                    if n == 1 {
                        firstGate.enterAndBlock()
                        return Self.serverWaiting
                    }
                    secondGate.enterAndBlock()
                    return accountB
                },
                notificationCenter: NotificationCenter()
            )
            let settings = try makeSettings(choice: .cloud)
            _ = TranscriberRuntime.refreshRoute(settings: settings)
            await firstGate.waitUntilEntered()

            TranscriberRuntime.handleServerPresenceAccountChange(signedIn: true, settings: settings)
            await secondGate.waitUntilEntered()

            firstGate.release()
            await firstGate.waitUntilExited()
            secondGate.release()
            await secondGate.waitUntilExited()
            await TranscriberRuntime.waitForServerPresenceRefreshForTesting()

            XCTAssertFalse(TranscriberRuntime.cachedServerWaits, "Account B's iPhone presence must win over Account A's stale read")
        }
    }

    func testOnDeviceOnlyAndChoiceChangeDiscardStaleInFlightServerPresence() async throws {
        // 1. On-Device Only notification while presence read is blocked discards stale server-wait presence.
        do {
            let gate = BlockingGate()
            defer { gate.release() }
            let center = NotificationCenter()
            TranscriberRuntime.configureServerPresenceForTesting(
                reader: {
                    gate.enterAndBlock()
                    return Self.serverWaiting
                },
                notificationCenter: center
            )
            let settings = try makeSettings(choice: .cloud)
            _ = TranscriberRuntime.refreshRoute(settings: settings)
            await gate.waitUntilEntered()

            center.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "onDeviceOnly"])
            gate.release()
            await gate.waitUntilExited()
            await TranscriberRuntime.waitForServerPresenceRefreshForTesting()
            XCTAssertFalse(TranscriberRuntime.cachedServerWaits, "Pre-onDeviceOnly presence read must be discarded")
        }

        // 2. Switching settings to Apple while presence read is blocked discards stale presence and keeps Apple route.
        TranscriberRuntime.resetServerPresenceForTesting()
        do {
            let gate = BlockingGate()
            defer { gate.release() }
            TranscriberRuntime.configureServerPresenceForTesting(
                reader: {
                    gate.enterAndBlock()
                    return Self.serverWaiting
                },
                notificationCenter: NotificationCenter()
            )
            let settings = try makeSettings(choice: .cloud)
            _ = TranscriberRuntime.refreshRoute(settings: settings)
            await gate.waitUntilEntered()

            settings.choice = .apple
            let apple = TranscriberRuntime.refreshRoute(settings: settings)
            gate.release()
            await gate.waitUntilExited()
            await TranscriberRuntime.waitForServerPresenceRefreshForTesting()

            XCTAssertEqual(apple.engine, .apple)
            XCTAssertEqual(settings.activeRoute?.engine, .apple)
            XCTAssertFalse(TranscriberRuntime.cachedServerWaits)
        }
    }

    func testCancelledServerPresenceRefreshNeverCachesStalePresence() async throws {
        let gate = BlockingGate()
        defer { gate.release() }
        TranscriberRuntime.configureServerPresenceForTesting(
            reader: {
                gate.enterAndBlock()
                return Self.serverWaiting
            },
            notificationCenter: NotificationCenter()
        )
        let settings = try makeSettings(choice: .cloud)
        let task = Task { await TranscriberRuntime.refreshServerPresenceNow(settings: settings) }
        await gate.waitUntilEntered()

        task.cancel()
        gate.release()
        await gate.waitUntilExited()
        await task.value

        XCTAssertFalse(TranscriberRuntime.cachedServerWaits, "Cancelled presence read must not cache stale server-wait state")
        XCTAssertNil(settings.activeRoute)
    }
}
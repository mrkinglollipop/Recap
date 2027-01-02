import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class HomeStatusTests: XCTestCase {
    func testIdleHomeUpdatesBannersWithinOneMinuteWithoutSecondCadence() {
        XCTAssertEqual(HomeStatusRefreshPolicy.interval(transcriptionBusy: false), 60)
        XCTAssertEqual(HomeStatusRefreshPolicy.interval(transcriptionBusy: true), 5)
        XCTAssertGreaterThanOrEqual(HomeStatusRefreshPolicy.interval(transcriptionBusy: false), 60)
    }

    func testPendantClockSchedulesOnlyVisibleStateTransitions() {
        let now = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(PendantRefreshDates.home(lastPacket: 99_000, connected: true, pause: nil, now: now),
                       [now, Date(timeIntervalSince1970: 102)])
        XCTAssertEqual(PendantRefreshDates.home(lastPacket: 90_000, connected: true, pause: nil, now: now), [now])
        XCTAssertEqual(PendantRefreshDates.home(lastPacket: 99_000, connected: false, pause: nil, now: now), [now])
        XCTAssertEqual(PendantRefreshDates.sheet(pause: .pausedUntilResumed, now: now), [now])
        XCTAssertEqual(PendantRefreshDates.sheet(pause: .pausedUntil(105_000), now: now),
                       [now, Date(timeIntervalSince1970: 105)])
    }

    func testPendantSheetSchedulesEndOfJustNowWindow() {
        let now = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(PendantRefreshDates.sheet(lastPacket: 99_500, pause: nil, now: now),
                       [now, Date(timeIntervalSince1970: 101.5)])
    }

    func testPendantAndRuleIdleCadenceIsOneMinuteNotOneSecond() {
        XCTAssertEqual(PendantRefreshDates.idleCadence, 60)
        XCTAssertNotEqual(PendantRefreshDates.idleCadence, 1)
    }

    func testTranscriptionWordingAndSavedProgressStates() {
        XCTAssertEqual(HomeStatusWording.transcription(status: "Transcribing on this iPhone…", busy: true, seconds: 2400), "Transcribing 40 min of new audio")
        XCTAssertEqual(HomeStatusWording.transcription(status: "", busy: true, seconds: 0.02), "Transcribing 1 min of new audio")
        XCTAssertNil(HomeStatusWording.transcription(status: "Caught up", busy: false, seconds: 0))
        XCTAssertNil(HomeStatusWording.transcription(status: "", busy: true, seconds: 0))
        XCTAssertEqual(HomeStatusWording.transcription(status: "Paused. Open the app to resume.", busy: false, seconds: 60), "Paused. Open Recap to resume")
        XCTAssertEqual(HomeStatusWording.transcription(status: "Paused · Pendant charging", busy: false, seconds: 60), "Paused while charging")
        XCTAssertEqual(HomeStatusWording.transcription(status: "", busy: true, seconds: nil), "Transcribing new audio…")
        XCTAssertEqual(HomeStatusWording.transcription(status: "Speech recognition unavailable", busy: false, seconds: nil), "Speech recognition unavailable")
    }

    func testProcessingPausesFollowSelectedModelAndClearOrOnDeviceOnly() throws {
        let suite = "hm1-\(UUID().uuidString)", defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pauses = ProcessingPauseStore(defaults: defaults)
        let model = ConversationBuilder.JobSettings.current(defaults: defaults).model
        XCTAssertNil(HomeStatusWording.processing(defaults: defaults))
        pauses.pauseProvider(.anthropic, .authentication)
        XCTAssertEqual(HomeStatusWording.processing(defaults: defaults), "Recaps paused. Check your key in Settings")
        pauses.pauseProvider(.anthropic, .credits)
        XCTAssertEqual(HomeStatusWording.processing(defaults: defaults), "Recaps paused. Add Claude credits")
        pauses.clearProvider(.anthropic)
        pauses.pauseModel(.anthropic, model: model, .modelUnavailable)
        XCTAssertEqual(HomeStatusWording.processing(defaults: defaults), "Recaps paused. Choose another model in Settings")
        defaults.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic")
        XCTAssertNil(HomeStatusWording.processing(defaults: defaults))
        defaults.set(model, forKey: "processing.model.anthropic")
        pauses.clearModel(.anthropic, model: model)
        XCTAssertNil(HomeStatusWording.processing(defaults: defaults))
        pauses.pauseModel(.anthropic, model: model, .dataCollectionDenied)
        XCTAssertNotNil(HomeStatusWording.processing(defaults: defaults))
        defaults.set(true, forKey: "processing.onDeviceOnly")
        XCTAssertNil(HomeStatusWording.processing(defaults: defaults))
    }

    func testHostedMemberIsNotAskedForKeyAndPreJoinConversationsSayWhy() throws {
        let items = FakeArchiveSecItems()
        let keys = KeyStore(secItems: items)
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let info: [String: Any] = [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Fixture disclosure.",
            "RecapSignInWithApple": true
        ]
        let origin = try XCTUnwrap(URL(string: "https://cloud.example.com"))
        let store = HostedCloudMembershipStore(items: items)
        try store.save(HostedCloudMembership(origin: origin,
            session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: true),
            joinedAt: 1_000, active: true))
        let pauses = ProcessingPauseStore(defaults: defaults)
        pauses.pauseProviderForMissingKey(.anthropic)
        XCTAssertEqual(HomeStatusWording.processing(defaults: defaults), "Recaps wait for your Claude key. Add it in Settings")
        XCTAssertNil(HomeStatusWording.processing(defaults: defaults, hostedActive: true))

        XCTAssertEqual(HostedHomeStatus.active(defaults: defaults, items: items, info: info)?.joinedAt, 1_000)
        let waiting = RecapWait.current(database: try RecapDatabase(path: ":memory:"), root: URL(fileURLWithPath: "/tmp"),
                                        defaults: defaults, keys: keys, items: items,
                                        apple: .unavailable(.deviceNotEligible), info: info)
        XCTAssertEqual(waiting.reason(startMilliseconds: 500, endMilliseconds: 900, now: 10_000),
                       HostedConversationEligibility.beforeJoinNotice)
        XCTAssertEqual(HostedHomeStatus.beforeJoin, HostedConversationEligibility.beforeJoinNotice)
        XCTAssertNil(waiting.reason(startMilliseconds: 2_000, endMilliseconds: 2_500, now: 10_000),
                     "Conversations after joining are written by Recap Cloud, not by a personal key.")
        XCTAssertFalse(try HomeEmptyStart.showsRecapHelp(apple: .unavailable(.deviceNotEligible), keys: keys,
                                                         items: items, defaults: defaults, info: info))
        XCTAssertFalse(HomeEmptyStart.showsRecapHelp(apple: .unavailable(.deviceNotEligible), keysAbsent: true,
                                                     signedIn: false, hostedActive: true))

        // Leaving or turning On-Device Only on returns pre-join work to the personal route, which still asks for its key.
        try store.leave()
        XCTAssertNotNil(HomeStatusWording.processing(defaults: defaults))
        XCTAssertNil(HostedHomeStatus.active(defaults: defaults, items: items, info: info))
        let personal = RecapWait.current(database: try RecapDatabase(path: ":memory:"), root: URL(fileURLWithPath: "/tmp"),
                                         defaults: defaults, keys: keys, items: items,
                                         apple: .unavailable(.deviceNotEligible), info: info)
        XCTAssertEqual(personal.reason(startMilliseconds: 500, endMilliseconds: 900, now: 10_000),
                       HomeStatusWording.missingKey(.anthropic))

        try store.save(HostedCloudMembership(origin: origin,
            session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub", created: true),
            joinedAt: 1_000, active: true))
        defaults.set(true, forKey: ServerProcessingMode.onDeviceOnlyKey)
        XCTAssertNil(HostedHomeStatus.active(defaults: defaults, items: items, info: info))
    }


    func testEndedHostedMembershipReturnsRecapsToThePhoneInsteadOfWaitingForever() throws {
        let items = FakeArchiveSecItems()
        let keys = KeyStore(secItems: items)
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let info: [String: Any] = [
            "RecapHostedURL": "https://cloud.example.com",
            "RecapHostedProcessingDisclosure": "Fixture disclosure.",
            "RecapSignInWithApple": true
        ]
        let origin = try XCTUnwrap(URL(string: "https://cloud.example.com"))
        let store = HostedCloudMembershipStore(items: items)
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture-sub",
                                     created: true, issuingOrigin: origin)
        try AccountSessionStore(items: items).save(session)
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        try store.save(HostedCloudMembership(origin: origin, session: session, joinedAt: 1_000, active: true,
                                             endsAt: now - 1))
        XCTAssertNil(HostedHomeStatus.active(defaults: defaults, items: items, info: info))
        let wait = RecapWait.current(database: try RecapDatabase(path: ":memory:"), root: URL(fileURLWithPath: "/tmp"),
                                     defaults: defaults, keys: keys, items: items,
                                     apple: .unavailable(.deviceNotEligible), info: info)
        XCTAssertEqual(wait.reason(startMilliseconds: 2_000, endMilliseconds: 2_500, now: 10_000),
                       HomeStatusWording.missingKey(.anthropic),
                       "After the end the card explains what the phone needs instead of saying Writing recap forever.")
        XCTAssertNil(wait.hostedJoinedAt)

        // A server that offers transcription only does not keep cards waiting for a hosted recap.
        try store.save(HostedCloudMembership(origin: origin, session: session, joinedAt: 1_000, active: true,
                                             endsAt: now + 86_400_000, offeredFeatures: ["audio"]))
        XCTAssertNil(HostedHomeStatus.active(defaults: defaults, items: items, info: info))

        // Before the end, with recap offered, the active hosted behaviour is unchanged.
        try store.save(HostedCloudMembership(origin: origin, session: session, joinedAt: 1_000, active: true,
                                             endsAt: now + 86_400_000, offeredFeatures: ["audio", "recap"]))
        XCTAssertEqual(HostedHomeStatus.active(defaults: defaults, items: items, info: info)?.joinedAt, 1_000)
    }

    func testImproveWithPauseDoesNotSayFirstRecapsAreWaiting() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        AIPreferences.setModel("claude-opus-5-5", defaults: defaults)
        AIPreferences.setFirstRecapModel("gpt-6.2-sol", defaults: defaults)
        let pauses = ProcessingPauseStore(defaults: defaults)
        pauses.pauseProviderForMissingKey(.anthropic)
        XCTAssertNil(HomeStatusWording.processing(defaults: defaults))

        pauses.pauseProviderForMissingKey(.openai)
        let notice = HomeStatusWording.processing(defaults: defaults)
        XCTAssertTrue(notice?.contains("wait for your OpenAI key") == true)
    }

    func testNotPairedDiffersFromOfflineAndCannotAdvertiseOldBatteryOrPause() {
        let state = PendantPresentation.live(connected: false, secondsSinceLastAudio: nil, battery: 80, paused: true, paired: false)
        XCTAssertEqual(state.text, "Not paired")
        XCTAssertEqual(state.accessibilityLabel, "Pendant, not paired")
        XCTAssertNil(state.battery)
        XCTAssertFalse(state.recording)
        XCTAssertEqual(PendantPresentation.live(connected: false, secondsSinceLastAudio: nil, battery: nil, paired: true).text, "Offline")
    }

    func testBacklogCountsPendingFramesSubtractsProgressAndRefreshesChangedFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hm1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RecapDatabase(path: root.appendingPathComponent("fixture.sqlite").path)
        let repository = try TranscriptRepository(database: database, root: root, rewriteAfterCommit: false)
        let capture = try CaptureStore(directory: root, rotationSeconds: 3600)
        for i in 0..<100 {
            try capture.append(CapturedFrame(arrivalUnixMilliseconds: 1_000_000 + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: Data([1])))
        }
        try capture.close()
        let url = try XCTUnwrap(capture.segmentURLs().first)
        try repository.register(url: url)
        let backlog = HomeAudioBacklog()
        let initial = try await backlog.seconds(repository: repository)
        XCTAssertEqual(initial, 2, accuracy: 0.001)
        try await database.queue.write { db in try db.execute(sql: "UPDATE transcription_progress SET frame_count=25") }
        let progressed = try await backlog.seconds(repository: repository)
        XCTAssertEqual(progressed, 1.5, accuracy: 0.001)
        // A changed file invalidates its cached count, even with the same URL.
        let data = try Data(contentsOf: url)
        let record = data.subdata(in: 19..<45)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd(); try handle.write(contentsOf: record); try handle.close()
        let appended = try await backlog.seconds(repository: repository)
        XCTAssertEqual(appended, 1.52, accuracy: 0.001)
        try await database.queue.write { db in try db.execute(sql: "UPDATE transcription_progress SET sealed=1") }
        let sealed = try await backlog.seconds(repository: repository)
        XCTAssertEqual(sealed, 0)
    }

    @MainActor func testDayKeysAndSampleNeverShowTodaysBodyUnderPastDate() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let today = "2026-11-12"
        let source = DayPageSource.sample(DayPageContent(title: "Today", meta: "", paragraph: "Only today's words", sections: []), day: today)
        let instant = Date(timeIntervalSince1970: 1_794_528_000) // 2026-11-13 00:00 UTC
        XCTAssertEqual(source.key(for: instant, timeZone: zone), "2026-11-12")
        XCTAssertEqual(source.sampleContent(for: today)?.paragraph, "Only today's words")
        XCTAssertNil(source.sampleContent(for: "2026-11-11")?.paragraph)
    }

    @MainActor func testStatusAndPastDayButtonRenderAndOpenInBothLayoutsAtBothTypeSizes() async throws {
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: .now)!
        let start = Int64(yesterday.timeIntervalSince1970 * 1000)
        let conversation = RecapConversation(id: "hm1-yesterday", startMilliseconds: start, endMilliseconds: start + 120_000,
                                              lines: [TranscriptChunk(id: 1, segmentID: 1, start: yesterday.timeIntervalSince1970, end: yesterday.timeIntervalSince1970 + 120, text: "Deck plans. Cedar arrives Saturday.", audioPath: "")], aiTitle: "Deck plans", aiGist: "Cedar arrives Saturday.")
        let source = DayPageSource.sample(DayPageContent(title: "Today", meta: "", paragraph: "Only today's words", sections: []), day: DayLine.dayKey(for: .now, timeZone: .current))
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (type, dynamic) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let home = RecapsList(conversations: [conversation], updatedAt: .now, playback: nil, sample: true,
                                      status: "Transcribing 40 min of new audio", needsPairing: false, dayPage: source)
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, dynamic)
                    .preferredColorScheme(.dark)
                try await LiveAccessibility.host(home, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertEqual(nodes.filter { $0.label == "Transcribing 40 min of new audio" }.count, 1)
                    // Home refinement (#343): the "Yesterday" day header is itself the button that opens the day.
                    let found = try await LiveAccessibility.reveal(in: view) { $0.label == "Yesterday" && $0.isHeader && $0.isButton }
                    let heading = try XCTUnwrap(found, LiveAccessibility.elements(in: view).map(\.description).joined(separator: "\n"))
                    XCTAssertGreaterThanOrEqual(heading.object.accessibilityFrame.height, 43.99)
                    try save(view, size: size, name: "home-\(pose)-\(type)")
                    XCTAssertTrue(heading.object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(500))
                    let opened = LiveAccessibility.elements(in: view)
                    // DNAV2: the heading is now a date-picker button that speaks its absolute date.
                    let expectedDate = DayNavigation(conversations: [conversation]).spokenDate(source.key(for: yesterday))
                    XCTAssertTrue(opened.contains { $0.label == expectedDate && $0.isHeader && $0.isButton }, "The selected day's full date must be the date-picker heading")
                    // #343: the floating "Not written yet" became the line saying when the summary is written.
                    XCTAssertTrue(opened.contains { $0.label == DayPageElement.pendingText })
                    XCTAssertFalse(opened.contains { $0.label == "Only today's words" })
                    try save(view, size: size, name: "past-day-\(pose)-\(type)")
                }
            }
        }
    }

    @MainActor func testOneStatusWinsOverPairingAndProcessingPauseWithExistingCards() async throws {
        let values = RecapSampleDay.conversations()
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (type, dynamic) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let home = RecapsList(conversations: values, updatedAt: .now, playback: nil, sample: true,
                                      status: "Paused. Open Recap to resume", processingPause: "Recaps paused. Check your key in Settings", needsPairing: true)
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, dynamic).preferredColorScheme(.dark)
                try await LiveAccessibility.host(home, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    // HOM3: one warning row (pairing wins over the processing pause); transcription has its own row in Today.
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.label == "Pair your pendant to start recording" && $0.isButton })
                    XCTAssertFalse(nodes.contains { $0.label == "Recaps paused. Check your key in Settings" })
                    XCTAssertFalse(nodes.contains { $0.label == "Pair pendant" && $0.isButton })
                    let found = try await LiveAccessibility.reveal(in: view) { $0.label == "Paused. Open Recap to resume" && $0.isButton }
                    let status = try XCTUnwrap(found, nodes.map(\.description).joined(separator: "\n"))
                    XCTAssertGreaterThanOrEqual(status.object.accessibilityFrame.height, 43.99)
                    try save(view, size: size, name: "one-status-\(pose)-\(type)")
                }
            }
        }
    }

    @MainActor func testUnpairedPendantOffersPairInsteadOfDisabledPause() async throws {
        let model = PendantStatusModel(state: "Ready to pair", connected: false, battery: nil, lastPacket: nil,
                                       storageStatus: "Waiting for pendant", warning: nil, pause: nil,
                                       pauseLength: .untilResume, pauseOutcome: nil, now: 0, paired: false)
        var calls = 0
        let content = NavigationStack { PendantStatus(model: model, pair: { calls += 1 }).navigationTitle("Pendant") }
        try await LiveAccessibility.host(content, size: CGSize(width: 466, height: 678)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label.hasPrefix("Pair Your Pendant") })
            let pair = try XCTUnwrap(nodes.first { $0.label == "Pair Pendant" && $0.isButton })
            XCTAssertGreaterThanOrEqual(pair.object.accessibilityFrame.height, 43.99)
            XCTAssertTrue(pair.object.accessibilityActivate())
            XCTAssertEqual(calls, 1)
            XCTAssertFalse(nodes.contains { $0.label == "Pause unavailable" })
            try save(view, size: CGSize(width: 466, height: 678), name: "pendant-not-paired")
        }
    }

    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
    }

    @MainActor private func save(_ view: UIView, size: CGSize, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("HM1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("\(name).png"))
        let nodes = LiveAccessibility.elements(in: view)
        try nodes.map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent("\(name)-tree.txt"), atomically: true, encoding: .utf8)
    }

    // MARK: - Sol 3A: off-main processing pause read, cancellation, stale ordering, CPU scope

    private actor HeldProcessingGate {
        private var nextID = 0
        private var entered: Set<Int> = []
        private var entryWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
        private var waiters: [Int: CheckedContinuation<String?, Never>] = [:]

        func read() async -> String? {
            let id = nextID
            nextID += 1
            return await withCheckedContinuation { continuation in
                waiters[id] = continuation
                entered.insert(id)
                if let entry = entryWaiters.removeValue(forKey: id) {
                    entry.resume()
                }
            }
        }

        func waitForEntry(_ id: Int) async {
            if entered.contains(id) { return }
            await withCheckedContinuation { continuation in
                entryWaiters[id] = continuation
            }
        }

        func release(_ id: Int, returning value: String?) {
            if let waiter = waiters.removeValue(forKey: id) {
                waiter.resume(returning: value)
            }
        }

        func callCount() -> Int {
            return nextID
        }
    }

    private actor BoolBox {
        private var value = false
        func set(_ newValue: Bool) { value = newValue }
        func get() -> Bool { return value }
    }

    @MainActor func testRefreshReadsProcessingOffMainAndPreservesWording() async throws {
        let suite = "hm-offmain-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pauses = ProcessingPauseStore(defaults: defaults)
        pauses.pauseProvider(.anthropic, .credits)
        let expected = HomeStatusWording.processing(defaults: defaults)
        XCTAssertEqual(expected, "Recaps paused. Add Claude credits")

        let offMain = BoolBox()
        let model = HomeStatusModel {
            let result: (pause: String?, isOffMain: Bool)? = try? await PriorityWork.run(.utility) {
                return (HomeStatusWording.processing(defaults: defaults), !Thread.isMainThread)
            }
            if let result {
                await offMain.set(result.isOffMain)
                return result.pause
            }
            return nil
        }
        await model.refresh()
        let ranOffMain = await offMain.get()
        XCTAssertTrue(ranOffMain, "processing pause read must run off the main thread")
        XCTAssertEqual(model.processingPause, expected)

        // Verify the production helper returns identical output for paused, cleared, and on-device-only states.
        let pausedFromHelper = await HomeStatusModel.readProcessingPause(defaults: defaults)
        XCTAssertEqual(pausedFromHelper, expected)
        pauses.clearProvider(.anthropic)
        let clearedFromHelper = await HomeStatusModel.readProcessingPause(defaults: defaults)
        XCTAssertNil(clearedFromHelper)
        pauses.pauseProvider(.anthropic, .authentication)
        defaults.set(true, forKey: "processing.onDeviceOnly")
        let onDeviceFromHelper = await HomeStatusModel.readProcessingPause(defaults: defaults)
        XCTAssertNil(onDeviceFromHelper)
    }

    @MainActor func testOverlappingRefreshesKeepNewestProcessingResult() async {
        let gate = HeldProcessingGate()
        let model = HomeStatusModel {
            return await gate.read()
        }

        let first = Task { @MainActor in await model.refresh() }
        await gate.waitForEntry(0)

        let second = Task { @MainActor in await model.refresh() }
        await gate.waitForEntry(1)

        // Newer refresh finishes first.
        await gate.release(1, returning: "Recaps paused. Add Claude credits")
        await second.value
        XCTAssertEqual(model.processingPause, "Recaps paused. Add Claude credits")

        // Stale older refresh finishes second and must not overwrite the newer value.
        await gate.release(0, returning: "Recaps paused. Check your key in Settings")
        await first.value
        XCTAssertEqual(model.processingPause, "Recaps paused. Add Claude credits")

        // A newer nil result still clears the banner.
        let third = Task { @MainActor in await model.refresh() }
        await gate.waitForEntry(2)
        await gate.release(2, returning: nil)
        await third.value
        XCTAssertNil(model.processingPause)
    }

    @MainActor func testCancelledRefreshDoesNotPublishStaleProcessingPause() async {
        let gate = HeldProcessingGate()
        let model = HomeStatusModel {
            return await gate.read()
        }

        let task = Task { @MainActor in await model.refresh() }
        await gate.waitForEntry(0)
        task.cancel()
        await gate.release(0, returning: "Recaps paused. Check your key in Settings")
        await task.value
        XCTAssertNil(model.processingPause)

        // An already-cancelled task skips starting a new off-main read.
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await model.refresh()
        }
        await cancelled.value
        let calls = await gate.callCount()
        XCTAssertEqual(calls, 1)
    }

    @MainActor func testHomeStatusCPUMeasurementEndsBeforeSuspension() async {
        let previousRecorder = HeatActivity.recorder
        HeatActivity.recorder = { _, _ in }
        _ = HeatActivity.takeCosts()
        defer {
            HeatActivity.recorder = previousRecorder
            _ = HeatActivity.takeCosts()
        }

        let gate = HeldProcessingGate()
        let model = HomeStatusModel {
            return await gate.read()
        }

        let task = Task { @MainActor in await model.refresh() }
        await gate.waitForEntry(0)
        XCTAssertTrue(HeatActivity.hasPendingCount("home_status"),
                      "home_status thread CPU measurement must end before awaiting the off-main read")
        await gate.release(0, returning: nil)
        await task.value
    }
}

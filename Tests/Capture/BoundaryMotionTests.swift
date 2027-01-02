import XCTest
import CoreMotion
import UIKit
@testable import Recap

final class FakeBoundaryMotionManager: BoundaryMotionManager {
    var available = true
    private var storedAuthorization: CMAuthorizationStatus = .authorized
    var authorizationReads = 0
    var authorization: CMAuthorizationStatus {
        get { authorizationReads += 1; return storedAuthorization }
        set { storedAuthorization = newValue }
    }
    var starts = 0
    var stops = 0
    var live: ((BoundaryMotionEvent?) -> Void)?
    var queries: [(Date, Date, ([BoundaryMotionEvent]?, Error?) -> Void)] = []
    func start(_ handler: @escaping (BoundaryMotionEvent?) -> Void) { starts += 1; live = handler }
    func stop() { stops += 1 }
    func history(from: Date, through: Date, reply: @escaping ([BoundaryMotionEvent]?, Error?) -> Void) { queries.append((from, through, reply)) }
}

@MainActor final class BoundaryMotionTests: XCTestCase {
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    func event(_ seconds: Double, _ flags: BoundaryMotionEvent.Flags = .automotive) -> BoundaryMotionEvent {
        .init(start: base.addingTimeInterval(seconds), flags: flags, confidence: .high)
    }
    func testDefaultAndForegroundNeverPromptEvenWhenPreviouslyAsked() throws {
        let manager = FakeBoundaryMotionManager(); manager.authorization = .notDetermined
        let store = BoundaryMotionEvidence()
        let source = BoundaryMotionSource(manager: manager, evidence: store)
        source.resume(); source.resume()
        XCTAssertFalse(source.enabled); XCTAssertEqual(manager.starts, 0); XCTAssertTrue(manager.queries.isEmpty)
        try store.update { $0.enabledAt = base; $0.asked = true }
        let restored = BoundaryMotionSource(manager: manager, evidence: store)
        restored.resume(); XCTAssertTrue(manager.queries.isEmpty)
    }
    /// A fresh install with the setting off must not touch Core Motion at launch, because creating the
    /// activity manager, reading its authorization or stopping updates can raise the motion prompt.
    func testDisabledSourceNeverTouchesMotionManagerAtLaunch() {
        let manager = FakeBoundaryMotionManager()
        let source = BoundaryMotionSource(manager: manager, evidence: BoundaryMotionEvidence())
        source.resume(); source.resume()
        XCTAssertFalse(source.enabled)
        XCTAssertEqual(manager.authorizationReads, 0)
        XCTAssertEqual(manager.stops, 0)
        XCTAssertEqual(manager.starts, 0)
        XCTAssertTrue(manager.queries.isEmpty)
        XCTAssertEqual(source.status, .notDetermined)
        source.stopForAccountDeletion()
        XCTAssertEqual(manager.authorizationReads, 0)
        XCTAssertEqual(manager.stops, 0)
        XCTAssertEqual(manager.starts, 0)
        XCTAssertTrue(manager.queries.isEmpty)
    }
    /// People who already turned the setting on keep it running after an update: launch resumes
    /// authorization refresh, live updates and the catch-up history query.
    func testEnabledOptInStillResumesAndStreamsAfterUpdate() throws {
        let store = BoundaryMotionEvidence()
        try store.update { $0.enabledAt = base; $0.asked = true }
        let manager = FakeBoundaryMotionManager()
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { self.base.addingTimeInterval(120) })
        XCTAssertTrue(source.enabled)
        source.resume()
        XCTAssertGreaterThanOrEqual(manager.authorizationReads, 1)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.queries.count, 1)
        XCTAssertEqual(manager.queries[0].0, base)
        XCTAssertEqual(manager.queries[0].1, base.addingTimeInterval(120))
        source.setEnabled(false)
        XCTAssertEqual(manager.stops, 1)
    }
    func testExplicitEnableAsksOnlyOnceAndDenialDoesNotRetry() {
        let manager = FakeBoundaryMotionManager(); manager.authorization = .notDetermined
        let source = BoundaryMotionSource(manager: manager, evidence: BoundaryMotionEvidence(), now: { self.base })
        source.setEnabled(true); source.setEnabled(true); source.resume()
        XCTAssertEqual(manager.queries.count, 1); XCTAssertEqual(manager.starts, 0)
        manager.authorization = .denied; manager.queries[0].2(nil, nil)
        source.setEnabled(false); source.setEnabled(true); source.resume()
        XCTAssertEqual(manager.queries.count, 1); XCTAssertEqual(manager.starts, 0); XCTAssertNotNil(source.notice)
    }
    func testApprovedPermissionStartsUpdatesWithoutAnotherPrompt() {
        let manager = FakeBoundaryMotionManager(); manager.authorization = .notDetermined
        let source = BoundaryMotionSource(manager: manager, evidence: BoundaryMotionEvidence(), now: { self.base })
        source.setEnabled(true)
        manager.authorization = .authorized; manager.queries[0].2([], nil)
        XCTAssertEqual(manager.starts, 1); XCTAssertEqual(manager.queries.count, 1)
    }
    func testUnsupportedDeniedAndRestrictedNeverReadMotion() {
        for status in [CMAuthorizationStatus.denied, .restricted, .authorized] {
            let manager = FakeBoundaryMotionManager(); manager.authorization = status; manager.available = status != .authorized
            let source = BoundaryMotionSource(manager: manager, evidence: BoundaryMotionEvidence())
            source.setEnabled(true); source.resume()
            XCTAssertEqual(manager.starts, 0); XCTAssertTrue(manager.queries.isEmpty); XCTAssertNotNil(source.notice)
        }
    }
    func testResumeHistoryUsesRecordingTimestampsAndOverlapDeduplicates() throws {
        var time = base
        let manager = FakeBoundaryMotionManager(), store = BoundaryMotionEvidence()
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { time })
        source.setEnabled(true)
        time = base.addingTimeInterval(3600); source.resume()
        XCTAssertEqual(manager.queries.count, 1)
        XCTAssertEqual(manager.queries[0].0, base); XCTAssertEqual(manager.queries[0].1, time)
        manager.live?(event(900))
        manager.queries[0].2([event(1200), event(900), event(-10), event(4000)], nil)
        XCTAssertEqual(store.events(from: base, through: time), [event(900), event(1200)])
        XCTAssertEqual(store.state.historyThrough, time)
        time = base.addingTimeInterval(4000); source.resume()
        XCTAssertEqual(manager.queries[1].0, base.addingTimeInterval(3300))
        XCTAssertEqual(manager.starts, 1)
    }
    func testLongSuspensionHistoryIsBoundedAndErrorsLeaveUnknownGap() {
        var time = base
        let manager = FakeBoundaryMotionManager(), store = BoundaryMotionEvidence()
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { time })
        source.setEnabled(true); time = base.addingTimeInterval(86400); source.resume()
        XCTAssertEqual(manager.queries[0].0, time.addingTimeInterval(-21600))
        manager.queries[0].2(nil, NSError(domain: CMErrorDomain, code: 0))
        XCTAssertNil(store.state.historyThrough); XCTAssertTrue(store.state.events.isEmpty)
        source.resume(); XCTAssertEqual(manager.queries.count, 2)
    }
    func testMixedFlagsAndLowConfidenceStayIntact() throws {
        let store = BoundaryMotionEvidence()
        let mixed = BoundaryMotionEvent(start: base, flags: [.stationary, .automotive, .unknown], confidence: .low)
        try store.ingest([mixed], from: base, through: base.addingTimeInterval(1))
        XCTAssertEqual(store.state.events, [mixed])
        XCTAssertTrue(store.state.events[0].flags.contains(.stationary))
        XCTAssertTrue(store.state.events[0].flags.contains(.automotive))
    }
    func testPhoneLeftBehindAndMissingActivityNeverInventOwnerDepartureOrCoverage() throws {
        let manager = FakeBoundaryMotionManager(), store = BoundaryMotionEvidence()
        var time = base
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { time })
        source.setEnabled(true); time = base.addingTimeInterval(300)
        manager.live?(event(0, .stationary)); manager.live?(nil)
        XCTAssertEqual(store.state.events, [event(0, .stationary)])
        XCTAssertTrue(store.events(from: base.addingTimeInterval(1), through: time).isEmpty)
        XCTAssertNil(store.state.historyThrough)
    }
    func testDisableAndReenableRejectOldLiveAndHistoryReplies() {
        var time = base
        let manager = FakeBoundaryMotionManager(), store = BoundaryMotionEvidence()
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { time })
        source.setEnabled(true); time = base.addingTimeInterval(300); source.resume()
        let oldLive = manager.live, oldQuery = manager.queries[0].2
        source.setEnabled(false); source.setEnabled(true)
        oldLive?(event(150)); oldQuery([event(150)], nil)
        XCTAssertTrue(store.state.events.isEmpty); XCTAssertNil(store.state.historyThrough)
        manager.live?(event(150)); XCTAssertTrue(store.state.events.isEmpty)
        time = base.addingTimeInterval(400); manager.live?(event(350))
        XCTAssertEqual(store.state.events, [event(350)])
    }
    func testPermissionRevokedBeforeReplyDropsEvents() {
        var time = base
        let manager = FakeBoundaryMotionManager(), store = BoundaryMotionEvidence()
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { time })
        source.setEnabled(true); time = base.addingTimeInterval(500); source.resume()
        manager.authorization = .denied; manager.live?(event(100)); manager.queries[0].2([event(100)], nil)
        XCTAssertTrue(store.state.events.isEmpty); XCTAssertNil(store.state.historyThrough)
    }
    func testPersistedEvidenceAndOptInSurviveRelaunchWithoutPreOptInHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("motion.json")
        let store = BoundaryMotionEvidence(url: url)
        let manager = FakeBoundaryMotionManager()
        BoundaryMotionSource(manager: manager, evidence: store, now: { self.base }).setEnabled(true)
        try store.ingest([event(60)], from: base, through: base.addingTimeInterval(100))
        let restored = BoundaryMotionEvidence(url: url)
        let source = BoundaryMotionSource(manager: manager, evidence: restored, now: { self.base.addingTimeInterval(3600) })
        source.resume()
        XCTAssertTrue(source.enabled); XCTAssertEqual(restored.state.events, [event(60)])
        XCTAssertEqual(manager.queries.last?.0, base)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }
    /// b1-audit: "delete just deletes" (R155). After the eraser removes the storage root, a live
    /// activity update, a late history reply or the next foreground must not re-create motion.json
    /// or leave the switch on.
    func testAccountDeletionStopsSensingAndNeverRecreatesEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("context/motion.json")
        var time = base
        let manager = FakeBoundaryMotionManager()
        let source = BoundaryMotionSource(manager: manager, evidence: BoundaryMotionEvidence(url: url), now: { time })
        source.setEnabled(true); time = base.addingTimeInterval(300); source.resume()
        XCTAssertEqual(manager.starts, 1)
        let live = manager.live, history = manager.queries[0].2
        source.stopForAccountDeletion()
        try FileManager.default.removeItem(at: root) // AccountLocalEraser removes the whole root.
        live?(event(200)); history([event(100)], nil); source.resume()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Deleted account data must stay deleted")
        XCTAssertFalse(source.enabled)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.queries.count, 1)
    }
    private func liveRig(_ root: URL) -> (FakeBoundaryMotionManager, BoundaryMotionEvidence, BoundaryMotionSource, ManualScheduler, URL, BoundaryMotionSnapshot) {
        let url = root.appendingPathComponent("context/motion.json"), snapshot = BoundaryMotionSnapshot()
        let manager = FakeBoundaryMotionManager(), scheduler = ManualScheduler()
        let store = BoundaryMotionEvidence(url: url, publish: snapshot)
        var enabling = true
        let source = BoundaryMotionSource(manager: manager, evidence: store, now: { [base] in enabling ? base : base.addingTimeInterval(300) }, scheduler: scheduler)
        source.setEnabled(true); enabling = false
        return (manager, store, source, scheduler, url, snapshot)
    }
    func testLiveEventsUpdateSnapshotButWriteFileOnlyOnFlush() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (manager, store, source, scheduler, url, snapshot) = liveRig(root)
        // Callbacks and observers hold the source weakly; keep it alive for the whole test.
        defer { withExtendedLifetime(source) {} }
        let enabledWrite = try Data(contentsOf: url)
        manager.live?(event(100)); manager.live?(event(200, .walking))
        let ms = BoundaryMotionSnapshot.milliseconds
        XCTAssertEqual(snapshot.events(from: ms(base), through: ms(base.addingTimeInterval(300))), [event(100), event(200, .walking)])
        XCTAssertEqual(try Data(contentsOf: url), enabledWrite)
        XCTAssertTrue(store.dirty); XCTAssertEqual(scheduler.tasks.count, 1)
        scheduler.advance(600_000)
        XCTAssertFalse(store.dirty); XCTAssertTrue(scheduler.tasks.isEmpty)
        let saved = try JSONDecoder().decode(BoundaryMotionEvidence.State.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.events, [event(100), event(200, .walking)])
        manager.live?(event(250)); XCTAssertEqual(scheduler.tasks.count, 1)
    }
    func testBackgroundFlushesAndDuplicateLiveEventIsNoOp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (manager, store, source, scheduler, url, _) = liveRig(root)
        defer { withExtendedLifetime(source) {} }
        manager.live?(event(100)); manager.live?(event(100))
        XCTAssertEqual(store.state.events, [event(100)]); XCTAssertEqual(scheduler.tasks.count, 1)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(try JSONDecoder().decode(BoundaryMotionEvidence.State.self, from: Data(contentsOf: url)).events, [event(100)])
        manager.live?(event(100))
        XCTAssertFalse(store.dirty); XCTAssertFalse(store.ingestLive(event(100), from: base, through: base.addingTimeInterval(300)))
    }
    func testAccountDeletionCancelsPendingFlush() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (manager, _, source, scheduler, _, _) = liveRig(root)
        manager.live?(event(100))
        XCTAssertEqual(scheduler.tasks.count, 1)
        source.stopForAccountDeletion()
        try FileManager.default.removeItem(at: root)
        scheduler.advance(600_000)
        NotificationCenter.default.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "A pending flush must not recreate motion.json")
    }
    func testPermutedDuplicateArrivalProducesSameEvidence() throws {
        let a = BoundaryMotionEvidence(), b = BoundaryMotionEvidence()
        let events = [event(40), event(20, .walking), event(40), event(30, [.stationary, .automotive])]
        for e in events { try a.ingest([e], from: base, through: base.addingTimeInterval(100)) }
        for e in events.reversed() { try b.ingest([e], from: base, through: base.addingTimeInterval(100)) }
        XCTAssertEqual(a.state.events, b.state.events); XCTAssertEqual(a.state.events.count, 3)
    }
    /// Live readings that repeat or precede the newest stored start are placed by binary
    /// search, and history batches are merged in one pass, instead of re-sorting the whole week each time.
    /// The result must match the old sort-everything rule: sorted, no repeats, 7-day window, newest 10,000.
    func testOutOfOrderLiveAndHistoryMatchSortingEverything() throws {
        let flags: [BoundaryMotionEvent.Flags] = [.stationary, .walking, .automotive, [.stationary, .unknown]]
        let confidences: [BoundaryMotionEvent.Confidence] = [.low, .medium, .high]
        func random(_ range: ClosedRange<Double>) -> BoundaryMotionEvent {
            .init(start: base.addingTimeInterval(Double(Int.random(in: Int(range.lowerBound)...Int(range.upperBound)))),
                  flags: flags.randomElement()!, confidence: confidences.randomElement()!)
        }
        func reference(_ events: [BoundaryMotionEvent], through end: Date) -> [BoundaryMotionEvent] {
            let kept = Array(Set(events)).filter { $0.start >= end.addingTimeInterval(-7 * 86400) }.sorted(by: BoundaryMotionEvidence.precedes)
            return Array(kept.suffix(10_000))
        }
        let end = base.addingTimeInterval(8 * 86400)
        let store = BoundaryMotionEvidence()
        // A full week already stored, plus history from before the window that must fall out.
        let stored = (0..<12_000).map { _ in random(0...(8 * 86400)) }
        try store.ingest(stored, from: base, through: end)
        XCTAssertEqual(store.state.events, reference(stored, through: end))
        var all = stored
        for _ in 0..<3_000 {
            let live = random((7 * 86400)...(8 * 86400))
            store.ingestLive(live, from: base, through: end)
            all.append(live)
        }
        let batch = (0..<500).map { _ in random((7 * 86400)...(8 * 86400)) } + Array(all.suffix(200))
        try store.ingest(batch, from: base, through: end)
        all += batch
        XCTAssertEqual(store.state.events, reference(all, through: end))
        XCTAssertEqual(store.state.events.count, 10_000)
        // A repeat of a stored event, older than the newest, changes nothing.
        let repeated = store.state.events[store.state.events.count / 2]
        XCTAssertFalse(store.ingestLive(repeated, from: base, through: end))
    }
    /// A live reading changes the snapshot in place instead of copying and filtering every
    /// stored event. After in-order, out-of-order, repeated and window-trimming readings, the snapshot must
    /// read exactly as one rebuilt from the whole state, with nothing from before the opt-in.
    func testLiveReadingsUpdateSnapshotInPlaceAndMatchAFullRebuild() throws {
        let end = base.addingTimeInterval(8 * 86400), since = base.addingTimeInterval(7 * 86400 + 3600)
        let snapshot = BoundaryMotionSnapshot(), store = BoundaryMotionEvidence(publish: snapshot)
        func at(_ seconds: Int) -> BoundaryMotionEvent { .init(start: base.addingTimeInterval(Double(seconds)), flags: .walking, confidence: .high) }
        let ms = BoundaryMotionSnapshot.milliseconds, lo = ms(base), hi = ms(end)
        func rebuilt() -> [BoundaryMotionEvent] {
            let fresh = BoundaryMotionSnapshot(); fresh.set(store.state); return fresh.events(from: lo, through: hi)
        }
        try store.update { $0.enabledAt = since }
        try store.ingest((0..<9_990).map { at(86400 + $0 * 60) }, from: base, through: end)
        XCTAssertEqual(snapshot.events(from: lo, through: hi), rebuilt())
        XCTAssertTrue(snapshot.events(from: lo, through: hi).allSatisfy { $0.start >= since })
        for step in 0..<400 {
            let reading = step % 3 == 0 ? store.state.events[store.state.events.count / 2] // a repeat
                : step % 3 == 1 ? at(8 * 86400 - 3000 + step * 7) // newest yet, pushing past the cap
                : at(7 * 86400 + 3600 + (step * 37) % 5000) // out of order
            store.ingestLive(reading, from: base, through: end)
            XCTAssertEqual(snapshot.events(from: lo, through: hi), rebuilt(), "step \(step)")
        }
        XCTAssertEqual(store.state.events.count, 10_000)
        // A full replace still clears it: turning motion off publishes nothing.
        try store.update { $0.enabledAt = nil }
        store.ingestLive(at(8 * 86400 - 10), from: base, through: end)
        XCTAssertEqual(snapshot.events(from: lo, through: hi), [])
    }
    func testUnorderedFileIsRepairedOnLoadSoLiveReadingsStayOrdered() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("context/motion.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var damaged = BoundaryMotionEvidence.State(); damaged.events = [event(300), event(100), event(100)]
        try JSONEncoder().encode(damaged).write(to: url)
        let store = BoundaryMotionEvidence(url: url)
        XCTAssertEqual(store.state.events, [event(100), event(300)])
        XCTAssertFalse(store.ingestLive(event(100), from: base, through: base.addingTimeInterval(400)))
        XCTAssertTrue(store.ingestLive(event(200), from: base, through: base.addingTimeInterval(400)))
        XCTAssertEqual(store.state.events, [event(100), event(200), event(300)])
    }
    func testBackgroundFlushWritesOffTheCallerAndReportsOnMain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("context/motion.json")
        let store = BoundaryMotionEvidence(url: url, writer: DispatchQueue(label: "test.motion-writer"))
        XCTAssertTrue(store.ingestLive(event(100), from: base, through: base.addingTimeInterval(300)))
        let written = expectation(description: "background flush finished")
        store.flushInBackground { error in
            XCTAssertNil(error); XCTAssertTrue(Thread.isMainThread); written.fulfill()
        }
        XCTAssertFalse(store.dirty)
        wait(for: [written], timeout: 5)
        XCTAssertEqual(try JSONDecoder().decode(BoundaryMotionEvidence.State.self, from: Data(contentsOf: url)).events, [event(100)])
    }
    func testForgetDropsAQueuedBackgroundWrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = DispatchQueue(label: "test.motion-writer"), held = DispatchSemaphore(value: 0)
        let store = BoundaryMotionEvidence(url: root.appendingPathComponent("context/motion.json"), writer: writer)
        writer.async { held.wait() }
        XCTAssertTrue(store.ingestLive(event(100), from: base, through: base.addingTimeInterval(300)))
        store.flushInBackground { _ in XCTFail("A write queued before forget() must not run") }
        // Release the writer only once forget() has bumped the epoch; forget() then waits on the writer.
        DispatchQueue.global().async {
            while store.epoch == 0 { usleep(1_000) }
            held.signal()
        }
        store.forget()
        writer.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "forget() must keep motion.json from being recreated")
    }
    func testFlushWaitsForAQueuedBackgroundWrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("context/motion.json")
        let writer = DispatchQueue(label: "test.motion-writer"), held = DispatchSemaphore(value: 0)
        let store = BoundaryMotionEvidence(url: url, writer: writer)
        writer.async { held.wait() }
        XCTAssertTrue(store.ingestLive(event(100), from: base, through: base.addingTimeInterval(300)))
        store.flushInBackground { _ in }
        XCTAssertFalse(store.dirty)
        DispatchQueue.global().async { held.signal() }
        // The background/quit path: nothing is dirty, but the queued write must land before flush() returns.
        try store.flush()
        let saved = try JSONDecoder().decode(BoundaryMotionEvidence.State.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.events.map(\.start), [event(100).start])
    }
    func testExactUsageDescriptionIsInBuiltBundle() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") as? String,
                       "Recap uses motion activity to help tell when a conversation has ended, such as when you leave and start driving.")
    }
}

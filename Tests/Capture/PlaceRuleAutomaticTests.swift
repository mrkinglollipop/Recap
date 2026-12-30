import XCTest
import SwiftUI
import CoreLocation
import GRDB
@testable import Recap

@MainActor final class FakePlaceLookup: RulePlaceLookup {
    var found = [RulePlaceResult(name: "Library", latitude: 40.75, longitude: -73.98), RulePlaceResult(name: "Library Annex", latitude: 40.76, longitude: -73.99)]
    var current = CLLocationCoordinate2D(latitude: 40.7, longitude: -74)
    var resolvedName: String? = "123 Main Street"
    var error: Error?
    var queries: [String] = []
    var nameReply: CheckedContinuation<String?, Never>?
    var suspendName = false
    func search(_ query: String, near: CLLocationCoordinate2D?) async throws -> [RulePlaceResult] { queries.append(query); if let error { throw error }; return found }
    func currentLocation() async throws -> CLLocationCoordinate2D { if let error { throw error }; return current }
    func name(at coordinate: CLLocationCoordinate2D) async -> String? {
        if suspendName { return await withCheckedContinuation { nameReply = $0 } }
        return resolvedName
    }
}

@MainActor final class FakeConditionMonitor: RuleConditionMonitor {
    var places: [String: PlaceRule] = [:]
    var events: [String: RulePlaceEvent] = [:]
    var added: [String] = []
    var removed: [String] = []
    var listening = false
    let stream: AsyncThrowingStream<RulePlaceEvent, Error>
    let continuation: AsyncThrowingStream<RulePlaceEvent, Error>.Continuation
    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func identifiers() async -> [String] { Array(places.keys) }
    func matches(_ place: PlaceRule, id: String) async -> Bool {
        guard let known = places[id] else { return false }
        return known.latitude == place.latitude && known.longitude == place.longitude && known.radius == place.radius
    }
    func lastEvent(_ id: String) async -> RulePlaceEvent? { events[id] }
    func add(_ place: PlaceRule, id: String) async { added.append(id); places[id] = place }
    func remove(_ id: String) async { removed.append(id); places[id] = nil; events[id] = nil }
    func listen(_ receive: @escaping (RulePlaceEvent) -> Void) async throws {
        listening = true
        for try await event in stream { receive(event) }
    }
    func send(_ id: UUID, _ inside: Bool?) { continuation.yield(RulePlaceEvent(identifier: id.uuidString, inside: inside, date: Date())) }
}

@MainActor final class PlaceRuleAutomaticTests: XCTestCase {
    private func selection(_ lookup: FakePlaceLookup) -> PlaceRuleSelection {
        PlaceRuleSelection(place: PlaceRule(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: lookup)
    }
    func testSearchReturnsChoicesSetsFirstPinDefaultsNameAndEnablesSave() async {
        let fake = FakePlaceLookup(), model = selection(FakePlaceLookup())
        XCTAssertFalse(model.canSave)
        let subject = selection(fake); subject.query = " Library \n"
        await subject.search()
        XCTAssertEqual(fake.queries, ["Library"])
        XCTAssertEqual(subject.results.count, 2)
        XCTAssertEqual(subject.place.name, "Library")
        XCTAssertEqual(subject.center?.latitude, 40.75)
        XCTAssertTrue(subject.canSave)
        subject.select(fake.found[1])
        XCTAssertEqual(subject.place.name, "Library Annex")
        XCTAssertEqual(subject.center?.longitude, -73.99)
        XCTAssertTrue(subject.results.isEmpty)
    }
    func testCurrentLocationMovesPinReverseGeocodesAndEnablesSave() async {
        let fake = FakePlaceLookup(), subject = selection(FakePlaceLookup())
        let model = selection(fake)
        await model.useCurrent()
        XCTAssertTrue(model.canSave); XCTAssertFalse(subject.canSave)
        XCTAssertEqual(model.center?.latitude, 40.7)
        XCTAssertEqual(model.place.name, "123 Main Street")
        XCTAssertFalse(model.locating)
    }
    func testGeocodingFailureStillDefaultsNameAndAllowsSaveForCurrentAndMapTap() async {
        let fake = FakePlaceLookup(); fake.resolvedName = nil
        let model = selection(fake)
        await model.useCurrent()
        XCTAssertEqual(model.place.name, "Current location"); XCTAssertTrue(model.canSave)
        await model.pick(CLLocationCoordinate2D(latitude: 1, longitude: 2))
        XCTAssertEqual(model.place.name, "Selected place"); XCTAssertTrue(model.canSave)
        model.place.name = "  "
        XCTAssertTrue(model.canSave, "A name is optional")
    }
    func testPinAndSaveAreReadyBeforeReverseGeocodingCompletesAndLateReplyCannotMoveNewPin() async {
        let fake = FakePlaceLookup(); fake.suspendName = true
        let model = selection(fake)
        let current = Task { await model.useCurrent() }
        for _ in 0..<100 where fake.nameReply == nil { await Task.yield() }
        XCTAssertNotNil(fake.nameReply)
        XCTAssertTrue(model.canSave); XCTAssertEqual(model.place.name, "Current location")
        model.select(fake.found[1])
        fake.nameReply?.resume(returning: "Old street")
        await current.value
        XCTAssertEqual(model.place.name, "Library Annex"); XCTAssertEqual(model.center?.latitude, 40.76)
    }
    func testCustomNameSurvivesChangingPin() async {
        let fake = FakePlaceLookup(), model = selection(FakePlaceLookup())
        model.place.name = "Home"
        await model.useCurrent(); model.select(fake.found[0])
        XCTAssertEqual(model.place.name, "Home")
    }
    func testSearchNoMatchAndCurrentDeniedGiveRecoveryWithoutEnablingEmptyPin() async {
        let fake = FakePlaceLookup(); fake.found = []
        let model = selection(fake); model.query = "Nowhere"
        await model.search()
        XCTAssertTrue(model.message?.contains("No places found") == true); XCTAssertFalse(model.canSave)
        fake.error = CLError(.denied)
        await model.useCurrent()
        XCTAssertTrue(model.message?.contains("Settings") == true); XCTAssertFalse(model.canSave); XCTAssertFalse(model.locating)
        await model.search()
        XCTAssertTrue(model.message?.contains("Search unavailable") == true)
    }
    func testInvalidCoordinatesCannotEnableSave() async {
        let model = selection(FakePlaceLookup())
        await model.pick(CLLocationCoordinate2D(latitude: 100, longitude: -74))
        XCTAssertFalse(model.canSave)
    }
    func testAuthorizationNotDeterminedWhenInUseAlwaysAndNoRepeatUpgrade() {
        var flow = PlaceAuthorizationFlow()
        XCTAssertEqual(flow.next(.init(status: .notDetermined, precise: true)), .whenInUse)
        XCTAssertNil(flow.next(.init(status: .notDetermined, precise: true)))
        XCTAssertEqual(flow.next(.init(status: .authorizedWhenInUse, precise: true)), .always)
        XCTAssertNil(flow.next(.init(status: .authorizedWhenInUse, precise: true)))
        XCTAssertNil(flow.next(.init(status: .authorizedAlways, precise: true)))
        XCTAssertNil(PlaceAuthorizationState(status: .authorizedAlways, precise: true).message)
    }
    func testDeniedAndRestrictedNeverRequestUpgradeAndExplainSettings() {
        for status in [CLAuthorizationStatus.denied, .restricted] {
            var flow = PlaceAuthorizationFlow()
            let state = PlaceAuthorizationState(status: status, precise: false)
            XCTAssertNil(flow.next(state)); XCTAssertFalse(state.canLocate)
            XCTAssertTrue(state.message?.contains("Settings") == true)
        }
    }
    func testApproximateRequestsTemporaryAccuracyThenAlwaysAndKeepsPlainExplanationIfDeclined() {
        var flow = PlaceAuthorizationFlow()
        let approximate = PlaceAuthorizationState(status: .authorizedWhenInUse, precise: false)
        XCTAssertEqual(flow.next(approximate), .fullAccuracy)
        XCTAssertEqual(flow.next(approximate), .always)
        XCTAssertNil(flow.next(approximate))
        XCTAssertTrue(approximate.message?.contains("Always") == true)
        XCTAssertTrue(approximate.message?.contains("Precise Location") == true)
        var always = PlaceAuthorizationFlow()
        XCTAssertEqual(always.next(.init(status: .authorizedAlways, precise: false)), .fullAccuracy)
        XCTAssertTrue(PlaceAuthorizationState(status: .authorizedAlways, precise: false).message?.contains("Precise") == true)
    }
    func testAppDelegateStartsMonitorAndControllerOnLocationRelaunchWhilePendantIsIdle() async throws {
        let defaults = UserDefaults(suiteName: "SCH2.\(UUID())")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = try RecapDatabase(path: folder.appendingPathComponent("recap.sqlite").path)
        let pauses = try CapturePauseStore(database: database)
        let clock = ManualScheduler(); clock.now = 1_800_000_000_000
        let session = CaptureSession(transport: ScriptedTransport(), persistence: MemoryPersistence(), scheduler: clock, preferences: defaults, appState: { "background" }, pauses: pauses)
        let store = RecordingRuleStore(defaults: defaults)
        let rule = RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Home", latitude: 40.7, longitude: -74, radius: 200)))
        store.save(rule)
        let fake = FakeConditionMonitor()
        var creations = 0
        let monitor = LocationRulePlaces(authorization: { .init(status: .authorizedAlways, precise: true) }, manageSession: false, factory: { creations += 1; return fake })
        let controller = RecordingRuleController(store: store, target: session, calendarSource: nil, places: monitor, scheduler: clock, defaults: defaults)
        session.rules = controller
        let original = CaptureBootstrap.starter
        defer { CaptureBootstrap.starter = original; fake.continuation.finish() }
        CaptureBootstrap.starter = { controller.start() }
        let delegate = RecapAppDelegate()
        delegate.startLaunchServices = {}
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: [.location: true]))
        await monitor.waitUntilWatching()
        for _ in 0..<100 where !fake.listening { await Task.yield() }
        XCTAssertEqual(creations, 1); XCTAssertTrue(fake.listening)
        XCTAssertEqual(fake.added, [rule.id.uuidString])
        XCTAssertNil(session.device, "No pendant selection, session start, view, or radio wake")
        fake.send(rule.id, true)
        for _ in 0..<100 where session.pauseStatus(at: clock.now)?.isPaused != true { await Task.yield() }
        XCTAssertTrue(session.pauseStatus(at: clock.now)?.isPaused == true)
        XCTAssertEqual(controller.reason(at: clock.now), .at("Home"))
        clock.now += 1000; fake.send(rule.id, false)
        for _ in 0..<100 where session.pauseStatus(at: clock.now)?.isPaused == true { await Task.yield() }
        XCTAssertFalse(session.pauseStatus(at: clock.now)?.isPaused == true)
    }
    func testRelaunchKeepsPersistedConditionAndLastStateRemovesStaleAndIgnoresUnknown() async {
        let fake = FakeConditionMonitor(), id = UUID(), stale = UUID()
        let place = PlaceRule(name: "Home", latitude: 40, longitude: -74, radius: 200)
        fake.places = [id.uuidString: place, stale.uuidString: place]
        fake.events[id.uuidString] = RulePlaceEvent(identifier: id.uuidString, inside: true, date: Date())
        var received: [Bool] = [], creations = 0
        let monitor = LocationRulePlaces(authorization: { .init(status: .authorizedAlways, precise: true) }, manageSession: false, factory: { creations += 1; return fake })
        monitor.onEvent = { _, inside, _ in received.append(inside) }
        monitor.watch([id: place]); await monitor.waitUntilWatching()
        monitor.watch([id: place]); await monitor.waitUntilWatching()
        XCTAssertEqual(creations, 1); XCTAssertTrue(fake.added.isEmpty)
        XCTAssertEqual(fake.removed, [stale.uuidString]); XCTAssertEqual(received.last, true)
        let before = received.count; fake.send(id, nil); fake.send(stale, true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(received.count, before)
        monitor.watch([:]); await monitor.waitUntilWatching()
        XCTAssertTrue(fake.places.isEmpty); fake.continuation.finish()
    }
    func testLaunchDoesNotRequestAuthorizationOrOpenMonitorWhenNotDetermined() async {
        var creations = 0
        let monitor = LocationRulePlaces(authorization: { .init(status: .notDetermined, precise: false) }, manageSession: false, factory: { creations += 1; return FakeConditionMonitor() })
        monitor.watch([UUID(): PlaceRule(name: "Home", latitude: 40, longitude: -74, radius: 200)])
        await monitor.waitUntilWatching()
        XCTAssertEqual(creations, 0)
    }
    func testSingleAppDelegatePreservesArchiveBackgroundSessionCompletion() {
        var completed = 0
        RecapAppDelegate().application(UIApplication.shared, handleEventsForBackgroundURLSession: "SCH2.unrelated", completionHandler: { completed += 1 })
        XCTAssertEqual(completed, 1)
    }
    func testTemporaryAccuracyPurposeAndBackgroundModeAreInTheAppBundle() throws {
        let purposes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSLocationTemporaryUsageDescriptionDictionary") as? [String: String])
        XCTAssertFalse(try XCTUnwrap(purposes[PlaceRuleAuthorization.accuracyPurpose]).isEmpty)
        XCTAssertTrue((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true)
    }
}

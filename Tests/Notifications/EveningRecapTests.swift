import XCTest
import UserNotifications
import GRDB
@testable import Recap

private final class FakeEveningCenter: EveningNotificationCenter {
    var status: UNAuthorizationStatus = .notDetermined
    var requests = 0
    var grant = true
    var failAdd = false
    var added: [UNNotificationRequest] = []
    var pending: [String: UNNotificationRequest] = [:]
    var onAdd: (() async -> Void)?
    func authorization() async -> UNAuthorizationStatus { status }
    func requestAuthorization() async throws -> Bool {
        requests += 1; status = grant ? .authorized : .denied; return grant
    }
    func add(_ request: UNNotificationRequest) async throws {
        if failAdd { throw NSError(domain: "test", code: 1) }
        added.append(request); pending[request.identifier] = request
        await onAdd?()
    }
    func pendingRequests() async -> [UNNotificationRequest] { Array(pending.values) }
    func removePending(_ identifiers: [String]) { for id in identifiers { pending.removeValue(forKey: id) } }
}

@MainActor
final class EveningRecapTests: XCTestCase {
    private var defaults: AccountSettings!
    private var permissions: UserDefaults!
    private var suite: String!
    private var database: RecapDatabase!
    private var center: FakeEveningCenter!
    private var opened: [String] = []
    private let day = "2026-11-12"
    private var stamp: Int64 = 0
    private var zone = TimeZone(secondsFromGMT: 0)!
    private var due: Int64 { RollupScopes.scopes(day: day, timeZone: zone)!.dayDue }
    private var todayRequest: UNNotificationRequest? { center.pending["evening-recap-" + day] }
    override func setUpWithError() throws {
        suite = "EveningRecapTests-" + UUID().uuidString
        defaults = AccountSettings(suiteName: suite)!
        permissions = UserDefaults(suiteName: suite)!
        database = try RecapDatabase(path: ":memory:")
        center = FakeEveningCenter()
        stamp = due - 3_600_000
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO rollup_input(scope_key,rev) VALUES(?,1)", arguments: [day])
        }
    }
    override func tearDownWithError() throws { permissions.removePersistentDomain(forName: suite) }
    private func make() -> EveningRecap {
        EveningRecap(defaults: defaults, permissions: permissions, center: center, database: { self.database },
                     now: { self.stamp }, timeZone: { self.zone }, openDay: { self.opened.append($0) })
    }
    private func notified() throws -> Int64? {
        try database.queue.read { try Int64.fetchOne($0, sql: "SELECT notified_at FROM rollup_input WHERE scope_key=?", arguments: [day]) }
    }
    private func markReady() throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('day',?,1,'openrouter','fixture',1,1,'cloud',?)", arguments: [day, stamp])
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day',?,'{}',1,?)", arguments: [day, db.lastInsertedRowID])
        }
    }
    func testDefaultIsOffAndLaunchRefreshNeverPrompts() async throws {
        let model = make()
        await model.refresh(); await model.post(day: day)
        XCTAssertFalse(model.isOn); XCTAssertEqual(center.requests, 0)
        XCTAssertTrue(center.added.isEmpty); XCTAssertNil(try notified())
    }
    func testFirstAskSchedulesAndPreferenceSurvivesRelaunch() async {
        let model = make()
        await model.setEnabled(true)
        XCTAssertTrue(model.isOn); XCTAssertEqual(center.requests, 1)
        XCTAssertEqual(center.pending.count, EveningRecap.scheduledDays)
        let relaunched = make(); await relaunched.refresh()
        XCTAssertTrue(relaunched.isOn)
        XCTAssertEqual(center.added.count, EveningRecap.scheduledDays, "relaunch does not duplicate pending requests")
        await relaunched.setEnabled(false); XCTAssertFalse(relaunched.isOn)
        await relaunched.setEnabled(true); XCTAssertTrue(relaunched.isOn)
        XCTAssertEqual(center.requests, 1)
    }
    func testDenialNeverReasksAndRevocationCancelsPendingRequests() async throws {
        center.grant = false
        let model = make()
        await model.setEnabled(true); await model.setEnabled(true)
        XCTAssertFalse(model.isOn); XCTAssertEqual(center.requests, 1)
        XCTAssertTrue(center.added.isEmpty); XCTAssertNil(try notified())
        center.status = .authorized; await model.refresh()
        XCTAssertTrue(model.isOn); XCTAssertNotNil(todayRequest)
        center.status = .denied; await model.refresh()
        XCTAssertTrue(center.pending.isEmpty)
    }
    func testNinePMScheduledBeforeSuspensionWithExactDayAndFloatingLocalTime() async throws {
        let model = make(); await model.setEnabled(true)
        let request = try XCTUnwrap(todayRequest)
        XCTAssertEqual(request.identifier, "evening-recap-" + day)
        XCTAssertEqual(request.content.categoryIdentifier, EveningRecap.category)
        XCTAssertEqual(request.content.userInfo["day"] as? String, day)
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.dateComponents.year, 2026)
        XCTAssertEqual(trigger.dateComponents.month, 11)
        XCTAssertEqual(trigger.dateComponents.day, 12)
        XCTAssertEqual(trigger.dateComponents.hour, 21)
        XCTAssertEqual(trigger.dateComponents.minute, 0)
        XCTAssertNil(trigger.dateComponents.timeZone, "9 PM follows the local zone without an app wake")
        XCTAssertEqual(try notified(), due, "accepted scheduled delivery is durably reserved")
        // No application call at 21:00 is needed: the OS already owns this dated request.
        stamp = due + 60_000
        XCTAssertNotNil(center.pending.removeValue(forKey: request.identifier))
        let count = center.added.count
        await model.post(day: day); await make().post(day: day)
        XCTAssertEqual(center.added.count, count, "no application work at 21:00 and no catch-up alert")
        XCTAssertNil(todayRequest, "a delivered day is never recreated")
    }
    func testReadyBeforeNineReplacesPendingAndLateReadyNeverAddsAnotherAlert() async throws {
        let model = make(); await model.setEnabled(true)
        XCTAssertTrue(try XCTUnwrap(todayRequest).content.body.contains("No conversations"))
        let count = center.pending.count
        try markReady(); await model.refresh()
        XCTAssertEqual(todayRequest?.content.body, "Your day is ready to review.")
        XCTAssertEqual(center.pending.count, count)
        center.pending.removeValue(forKey: "evening-recap-" + day)
        stamp = due + 60_000
        await model.post(day: day); await model.post(day: day)
        XCTAssertNil(todayRequest)
        XCTAssertEqual(try notified(), due)
    }
    func testDatabaseObservationUpdatesScheduledContentWithoutDueHook() async throws {
        let model = make(); await model.setEnabled(true)
        let updated = expectation(description: "ready content replaced by database observation")
        center.onAdd = {
            if self.todayRequest?.content.body == "Your day is ready to review." { updated.fulfill() }
        }
        let observer = Task { await model.observe() }
        try markReady()
        await fulfillment(of: [updated], timeout: 8)
        observer.cancel(); await observer.value
        center.onAdd = nil
        XCTAssertEqual(todayRequest?.content.body, "Your day is ready to review.")
        XCTAssertEqual(center.pending.count, EveningRecap.scheduledDays)
    }
    func testUnreadyDaySchedulesPuttingTogetherMessage() async throws {
        // A minimal real conversation makes this distinct from the empty-day notice.
        let fixture = try QueueFixture()
        database = fixture.database
        let start = due - 7 * 3_600_000
        try fixture.conversation([("Pending conversation", start, start + 60_000)])
        let model = make(); await model.setEnabled(true)
        XCTAssertTrue(try XCTUnwrap(todayRequest).content.body.contains("still being put together"))
        XCTAssertEqual(center.pending.count, EveningRecap.scheduledDays)
    }
    /// REVIEW-HOME: a day of hidden audio only has no day recap to put together; it is the empty-day notice.
    func testHiddenOnlyDayIsTheEmptyDayNotice() async throws {
        let fixture = try QueueFixture()
        database = fixture.database
        let start = due - 7 * 3_600_000
        try fixture.conversation([("Television in the next room", start, start + 60_000)])
        try await database.queue.write { try $0.execute(sql: "UPDATE conversation SET ambient=1, hidden_reason='media'") }
        let model = make(); await model.setEnabled(true)
        XCTAssertTrue(try XCTUnwrap(todayRequest).content.body.contains("No conversations recorded"))
    }
    func testTurnedOffCancelsOnlyRecapRequestsAndReenableRestoresFutureReservation() async throws {
        let model = make(); await model.setEnabled(true)
        center.pending["other"] = UNNotificationRequest(identifier: "other", content: UNMutableNotificationContent(), trigger: nil)
        await model.setEnabled(false)
        XCTAssertEqual(Set(center.pending.keys), ["other"])
        XCTAssertNil(try notified())
        await model.setEnabled(true)
        XCTAssertNotNil(todayRequest); XCTAssertEqual(try notified(), due)
    }
    func testFailedSchedulingDoesNotMarkAndCanBeRetried() async throws {
        center.failAdd = true
        let model = make(); await model.setEnabled(true)
        XCTAssertNil(try notified())
        center.failAdd = false; await model.refresh()
        XCTAssertEqual(try notified(), due)
    }
    func testSwitchOffDuringContentReplacementCancelsAcceptedRequest() async throws {
        let model = make(); await model.setEnabled(true)
        try markReady()
        let started = expectation(description: "replacement started")
        let resume = expectation(description: "switch off started")
        center.onAdd = {
            self.center.onAdd = nil
            started.fulfill()
            await self.fulfillment(of: [resume], timeout: 3)
        }
        let refresh = Task { await model.refresh() }
        await fulfillment(of: [started], timeout: 3)
        let disable = Task { await model.setEnabled(false) }
        for _ in 0..<100 where model.isOn { await Task.yield() }
        XCTAssertFalse(model.isOn)
        resume.fulfill()
        await refresh.value; await disable.value
        XCTAssertTrue(center.pending.isEmpty); XCTAssertNil(try notified())
    }
    func testTimeZoneChangeKeepsOneFloatingRequestAndDoesNotRedeliverPastDay() async throws {
        zone = TimeZone(identifier: "America/New_York")!
        stamp = due - 3_600_000
        let model = make(); await model.setEnabled(true)
        zone = TimeZone(identifier: "America/Los_Angeles")!
        await model.refresh()
        XCTAssertEqual(center.pending.values.filter { $0.identifier == "evening-recap-" + day }.count, 1)
        XCTAssertNil((todayRequest?.trigger as? UNCalendarNotificationTrigger)?.dateComponents.timeZone)
        // Already delivered at 21:00 in New York, then traveling west before Los Angeles 21:00: do not alert twice.
        center.pending.removeValue(forKey: "evening-recap-" + day)
        stamp = due - 3 * 3_600_000 + 30 * 60_000
        await model.refresh()
        XCTAssertNil(todayRequest)
    }
    func testRestoredDatabaseOnNewPhoneReschedulesReservedFutureDays() async throws {
        let model = make(); await model.setEnabled(true)
        XCTAssertEqual(try notified(), due)
        // Account restore (or reinstall) brings the database, with its future reservations,
        // to a phone whose notification center has none of the requests.
        center = FakeEveningCenter(); center.status = .authorized
        let restored = make(); await restored.refresh()
        XCTAssertNotNil(todayRequest, "a reserved but never-delivered 9 PM must still arrive")
        XCTAssertEqual(center.pending.count, EveningRecap.scheduledDays)
        XCTAssertEqual(try notified(), due)
    }
    func testCancellationAfterWestwardTimeZoneChangeReleasesStillPendingDay() async throws {
        zone = TimeZone(identifier: "America/New_York")!
        stamp = due - 3_600_000
        let model = make(); await model.setEnabled(true)
        let originalDue = due
        zone = TimeZone(identifier: "America/Los_Angeles")!
        stamp = originalDue + 60_000 // original due has passed, but floating LA 21:00 has not
        await model.setEnabled(false)
        XCTAssertNil(try notified())
        await model.setEnabled(true)
        XCTAssertNotNil(todayRequest)
        XCTAssertEqual(try notified(), due)
    }
    func testDayWithoutConversationsAndMidnightReplenish() async throws {
        let model = make(); await model.setEnabled(true)
        XCTAssertTrue(try XCTUnwrap(todayRequest).content.body.contains("No conversations recorded"))
        stamp = due + 4 * 3_600_000
        await model.refresh()
        XCTAssertNotNil(center.pending["evening-recap-2026-11-13"])
        XCTAssertNotNil(center.pending["evening-recap-2026-12-12"])
    }
    func testDefaultTapUsesSiriDayRouterAndRetainsColdRequest() {
        SiriOpening.shared.consumed()
        defer { SiriOpening.shared.consumed() }
        let model = EveningRecap(defaults: defaults, permissions: permissions, center: center, database: { self.database })
        XCTAssertTrue(model.handleTap(category: EveningRecap.category, day: day, action: UNNotificationDefaultActionIdentifier))
        guard case .day(let target)? = SiriOpening.shared.destination else { return XCTFail("Expected a retained day destination") }
        XCTAssertEqual(target, day)
    }
    func testTapRoutesOnlyDefaultActionToExactDayIncludingColdStart() {
        let model = make()
        XCTAssertTrue(model.handleTap(category: EveningRecap.category, day: day, action: UNNotificationDefaultActionIdentifier))
        XCTAssertEqual(opened, [day])
        XCTAssertFalse(model.handleTap(category: "other", day: day, action: UNNotificationDefaultActionIdentifier))
        XCTAssertFalse(model.handleTap(category: EveningRecap.category, day: day, action: UNNotificationDismissActionIdentifier))
        XCTAssertFalse(model.handleTap(category: EveningRecap.category, day: "2026-02-30", action: UNNotificationDefaultActionIdentifier))
        XCTAssertEqual(opened, [day])
    }
    /// OBS1: catches the observation reading days reconcile() never schedules.
    func testObservedDaysAreTodayThroughTheScheduledWindow() {
        let range = EveningRecap.observedDayRange(now: due - 3_600_000, timeZone: zone)
        XCTAssertEqual(range.from, day)
        XCTAssertEqual(range.to, "2026-12-11", "30 days: today plus 29")
        XCTAssertEqual(EveningRecap.scheduledDays, 30)
    }
}

import Foundation
import EventKit
import CoreLocation
import Combine

/// SCH: calendar events for calendar rules, read with EventKit full access. Access is asked only when the
/// first calendar rule is saved; until then (or when denied) calendar rules never match.
final class EventKitRuleCalendar: RuleCalendarSource {
    private let store = EKEventStore()
    private let grant = EventStoreGrant()
    private var observer: NSObjectProtocol?
    var onChange: (() -> Void)? {
        didSet {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
                self?.store.refreshSourcesIfNecessary(); self?.onChange?()
            }
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    func requestAccess() async -> Bool {
        if authorized { return true }
        let granted: Bool
        do {
            granted = try await store.requestFullAccessToEvents()
        } catch {
            EventStoreGrant.log.error("Calendar access request for rules failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        if granted {
            // The store was made before the grant; reset it so the first read sees the calendar.
            _ = grant.check { store.reset() }
            await MainActor.run { onChange?() }
        }
        return granted
    }
    /// Cancelled events and ones the owner declined come through marked, and never match a rule
    /// (`RecordingRuleEngine`), the same as conversation matching (`ConversationHints.keep`).
    func events(from: Date, to: Date) -> [RuleCalendarEvent] {
        guard grant.check(reset: { store.reset() }) else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).map {
            RuleCalendarEvent(id: $0.calendarItemIdentifier, calendarID: $0.calendar?.calendarIdentifier ?? "", title: $0.title ?? "",
                              start: $0.startDate, end: $0.endDate, allDay: $0.isAllDay,
                              cancelled: $0.recapCancelled, declined: $0.recapDeclined,
                              attendees: $0.recapInviteeNames, location: $0.location ?? "", video: $0.recapVideo,
                              others: $0.recapInvitees.count)
        }
    }
    func calendars() -> [RuleCalendarInfo] {
        guard grant.check(reset: { store.reset() }) else { return [] }
        return store.calendars(for: .event).map { RuleCalendarInfo(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

/// Narrow adapter lets tests drive the real watch/relaunch/event loop without Core Location hardware.
struct RulePlaceEvent {
    let identifier: String
    let inside: Bool?
    let date: Date
}
@MainActor protocol RuleConditionMonitor: AnyObject {
    func identifiers() async -> [String]
    func matches(_ place: PlaceRule, id: String) async -> Bool
    func lastEvent(_ id: String) async -> RulePlaceEvent?
    func add(_ place: PlaceRule, id: String) async
    func remove(_ id: String) async
    func listen(_ receive: @escaping (RulePlaceEvent) -> Void) async throws
}

@MainActor private final class AppleRuleConditionMonitor: RuleConditionMonitor {
    let monitor: CLMonitor
    init() async { monitor = await CLMonitor(LocationRulePlaces.monitorName) }
    func identifiers() async -> [String] { await monitor.identifiers }
    func matches(_ place: PlaceRule, id: String) async -> Bool {
        guard let condition = await monitor.record(for: id)?.condition as? CLMonitor.CircularGeographicCondition else { return false }
        return condition.center.latitude == place.latitude && condition.center.longitude == place.longitude && condition.radius == place.radius
    }
    func lastEvent(_ id: String) async -> RulePlaceEvent? {
        guard let event = await monitor.record(for: id)?.lastEvent else { return nil }
        return Self.event(event)
    }
    func add(_ place: PlaceRule, id: String) async {
        let condition = CLMonitor.CircularGeographicCondition(center: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude), radius: place.radius)
        // An unknown position is not evidence that the owner is outside the place.
        await monitor.add(condition, identifier: id)
    }
    func remove(_ id: String) async { await monitor.remove(id) }
    func listen(_ receive: @escaping (RulePlaceEvent) -> Void) async throws {
        for try await event in await monitor.events {
            HeatTelemetry.wake(.location, .enter)
            receive(Self.event(event))
            HeatTelemetry.wake(.location, .leave)
        }
    }
    private static func event(_ event: CLMonitor.Event) -> RulePlaceEvent {
        let inside: Bool? = event.state == .satisfied ? true : (event.state == .unsatisfied ? false : nil)
        return RulePlaceEvent(identifier: event.identifier, inside: inside, date: event.date)
    }
}

/// Process-lifetime monitor, started by the controller at app-delegate launch, including region relaunches.
/// Authorization prompts belong to Save; launch only restores already-authorized services.
final class LocationRulePlaces: RulePlaceMonitor {
    static let monitorName = "RecapRecordingRules"
    var onEvent: ((UUID, Bool, Date) -> Void)?
    var onUnobservable: ((UUID) -> Void)?
    var onContext: ((UUID, PlaceRule, Bool, Date) -> Void)?
    private var session: CLServiceSession?
    private var sessionAlways: Bool?
    private var monitor: RuleConditionMonitor?
    private var watched: [UUID: PlaceRule] = [:]
    private var listening: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var authorizationChange: AnyCancellable?
    private let authorization: () -> PlaceAuthorizationState
    private let factory: @MainActor () async -> RuleConditionMonitor
    private let manageSession: Bool
    private(set) var monitoringError: String?

    init(authorization: @escaping () -> PlaceAuthorizationState = { PlaceRuleAuthorization.shared.state },
         manageSession: Bool = true,
         factory: @escaping @MainActor () async -> RuleConditionMonitor = { await AppleRuleConditionMonitor() }) {
        self.authorization = authorization; self.manageSession = manageSession; self.factory = factory
        if manageSession {
            authorizationChange = PlaceRuleAuthorization.shared.$state.dropFirst().sink { [weak self] _ in
                // @Published emits before the state is assigned.
                DispatchQueue.main.async { guard let self else { return }; self.watch(self.watched) }
            }
        }
    }
    deinit { pending?.cancel(); listening?.cancel(); session?.invalidate() }

    func watch(_ places: [UUID: PlaceRule]) {
        watched = places
        let state = authorization()
        if places.isEmpty || !state.canLocate {
            session?.invalidate(); session = nil; sessionAlways = nil
            // Hunt 2, routines-rules-3: with access taken away nothing more is reported, so the last "inside" must not
            // keep a place's pause open (and discarding pendant audio) after leaving.
            if state.status == .denied || state.status == .restricted { places.keys.forEach { onUnobservable?($0) } }
        } else if manageSession && (session == nil || sessionAlways != (state.status == .authorizedAlways)) {
            session?.invalidate()
            sessionAlways = state.status == .authorizedAlways
            session = CLServiceSession(authorization: state.status == .authorizedAlways ? .always : .whenInUse)
        }
        let prior = pending
        pending = Task { @MainActor [weak self] in
            await prior?.value
            guard let self, !Task.isCancelled else { return }
            // Apple says not to start services at launch with undetermined authorization.
            guard self.authorization().canLocate || places.isEmpty else { return }
            guard !places.isEmpty || self.monitor != nil else { return }
            let monitor = await self.obtain()
            // Use the latest desired set if edits arrived while opening the monitor.
            let desired = self.watched
            for id in await monitor.identifiers() where UUID(uuidString: id).map({ desired[$0] == nil }) ?? true { await monitor.remove(id) }
            for (id, place) in desired {
                // Preserve persisted records at relaunch: removing/readding them erases queued state.
                if !(await monitor.matches(place, id: id.uuidString)) { await monitor.add(place, id: id.uuidString) }
                if let event = await monitor.lastEvent(id.uuidString) { self.deliver(event) }
            }
        }
    }
    @MainActor private func obtain() async -> RuleConditionMonitor {
        if let monitor { return monitor }
        let monitor = await factory()
        self.monitor = monitor
        listening = Task { @MainActor [weak self] in
            do { try await monitor.listen { [weak self] event in self?.deliver(event) } }
            catch { self?.monitoringError = "Place monitoring unavailable: \(error.localizedDescription)" }
        }
        return monitor
    }
    private func deliver(_ event: RulePlaceEvent) {
        guard let id = UUID(uuidString: event.identifier), watched[id] != nil, let inside = event.inside else { return }
        if let place = watched[id] { onContext?(id, place, inside, event.date) }
        onEvent?(id, inside, event.date)
    }
    /// Tests await registration rather than guessing a sleep duration.
    func waitUntilWatching() async { await pending?.value }
}

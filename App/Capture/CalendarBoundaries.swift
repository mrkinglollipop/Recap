import Foundation
import EventKit
import CallKit
import GRDB
import UIKit
import os

/// CALB1: the device-calendar side of conversation boundaries. Beside `EventKitRuleCalendar`, with
/// the same full access; it only reads. The builder never sees EventKit: `CalendarSync` copies the
/// kept events into `calendar_event` first.
protocol CalendarAccess: AnyObject {
    var state: CalendarAccessState { get }
    func request() async -> Bool
}
enum CalendarAccessState: Equatable { case notDetermined, granted, denied }

protocol CalendarEventReading: CalendarAccess {
    func records(from: Date, to: Date) -> [ConversationHints.CalendarRecord]
}

/// BLZ2: an `EKEventStore` made before the owner granted calendar access can keep returning no
/// events until it is reset. Each reader makes its store at launch, and the grant may come from
/// another instance (Settings asks through its own source) or from iOS Settings while the app runs,
/// so the reader resets its own store on its first read after access turns granted.
final class EventStoreGrant: @unchecked Sendable {
    private let granted: () -> Bool
    private let lock = NSLock()
    /// The store was made, or last reset, while access was granted.
    private var ready: Bool
    init(granted: @escaping () -> Bool = { EKEventStore.authorizationStatus(for: .event) == .fullAccess }) {
        self.granted = granted
        ready = granted()
    }
    /// True when full access is granted. Calls `reset` first when the store predates the grant.
    func check(reset: () -> Void) -> Bool {
        let now = granted()
        let stale: Bool = lock.withLock {
            defer { ready = now }
            return now && !ready
        }
        if stale { reset() }
        return now
    }
    static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Calendar")
}

extension EKEvent {
    /// Cancelled by the organizer. Exchange and Google keep cancelled events on the calendar.
    var recapCancelled: Bool { status == .canceled }
    /// The owner's own response is "Declined".
    var recapDeclined: Bool { attendees?.first { $0.isCurrentUser }?.participantStatus == .declined }
    /// Everyone invited but the owner, as names and emails, for calendar routines' With.
    var recapInvitees: [EKParticipant] { (attendees ?? []).filter { !$0.isCurrentUser } }
    var recapInviteeNames: [String] {
        recapInvitees.flatMap { person -> [String] in
            var names: [String] = []
            if let name = person.name, !name.isEmpty { names.append(name) }
            if person.url.scheme == "mailto" {
                let email = person.url.absoluteString.dropFirst("mailto:".count)
                if !email.isEmpty { names.append(String(email).removingPercentEncoding ?? String(email)) }
            }
            return names
        }
    }
    /// A video call link in the location, the event's link or its notes.
    var recapVideo: Bool {
        CalendarRule.hasVideoLink([location ?? "", url?.absoluteString ?? "", notes ?? ""].joined(separator: " "))
    }
}

final class CalendarEventsSource: CalendarEventReading {
    let store = EKEventStore()
    fileprivate let grant = EventStoreGrant()
    var state: CalendarAccessState {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }
    func request() async -> Bool {
        if state == .granted { return true }
        do {
            let granted = try await store.requestFullAccessToEvents()
            if granted { _ = grant.check { store.reset() } }
            return granted
        } catch {
            EventStoreGrant.log.error("Calendar access request failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
    /// EventKit may have only a `mailto:` URL for external invitees. Keep that address so the
    /// invite can still contribute to person mapping, while preferring a useful display name.
    /// CTXI1: with "Use my contacts" on, an address that belongs to exactly one contact gives that
    /// contact's name instead, spelled the owner's way (the directory is empty otherwise).
    static func attendee(name: String?, url: URL?, contacts: ContactDirectory = .shared) -> String? {
        if let contact = contacts.name(forAttendee: url) { return contact }
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        guard let url, url.scheme?.lowercased() == "mailto" else { return nil }
        let value = String(url.absoluteString.dropFirst("mailto:".count)).removingPercentEncoding?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.flatMap { $0.isEmpty ? nil : $0 }
    }
    /// Every occurrence overlapping [from, to], as the builder's filter reads it.
    func records(from: Date, to: Date) -> [ConversationHints.CalendarRecord] {
        guard grant.check(reset: { store.reset() }) else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
        return store.events(matching: predicate).map { event in
            let people = event.attendees ?? []
            let others = people.filter { !$0.isCurrentUser && $0.participantType != .room && $0.participantType != .resource }
            return ConversationHints.CalendarRecord(
                id: event.calendarItemIdentifier, occurrence: ms(event.occurrenceDate ?? event.startDate),
                title: event.title ?? "", start: ms(event.startDate), end: ms(event.endDate),
                allDay: event.isAllDay, cancelled: event.recapCancelled, declined: event.recapDeclined,
                others: others.count,
                attendees: others.compactMap { Self.attendee(name: $0.name, url: $0.url) },
                notes: event.notes, location: event.location)
        }
    }
}

/// CALU1: Today's Coming up reads upcoming events live through its own store (never copied into the database).
enum UpcomingCalendar {
    static let source = CalendarEventsSource()
}

extension CalendarEventsSource {
    /// Occurrences overlapping [from, to] for Coming up: not cancelled, not declined by the owner, and not from a
    /// subscribed calendar (holiday and sports feeds the owner never wrote in).
    func upcoming(from: Date, to: Date) -> [DayComingUp.Event] {
        guard grant.check(reset: { store.reset() }) else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).compactMap { event in
            guard !event.recapCancelled, !event.recapDeclined, event.calendar?.type != .subscription,
                  let start = event.startDate, let end = event.endDate else { return nil }
            let invitees = event.recapInvitees.map { BeforeYouSee.Invitee(name: $0.name, address: $0.url.absoluteString) }
            return DayComingUp.Event(title: event.title ?? "", start: start, end: end, allDay: event.isAllDay, invitees: invitees)
        }
    }
}

/// Copies the calendar into the database before each drain: the last 48 h, or back to the oldest
/// audio still waiting to be grouped (minus 15 min) when that is older (late audio, §2 (e)). At most
/// every 5 min unless the calendar changed (`EKEventStoreChanged`) or older audio arrived. Off, or
/// without access, it removes the copy so matching stops for delayed audio too; recaps
/// already closed keep their boundaries.
final class CalendarSync: @unchecked Sendable {
    static let shared = CalendarSync()
    /// The owner's choice (`AccountSettings`); matching also needs this phone's calendar permission.
    static let enabledKey = CalendarPreferences.enabledKey
    static let recent: Int64 = 48 * 3_600_000
    static let oldest: Int64 = 30 * 86_400_000
    private let source: CalendarEventReading
    private let preference: () -> Bool
    private let lock = NSLock()
    private var refreshedEnabled: Bool?
    private var refreshedAt: Int64?
    private var refreshedFrom: Int64 = .max
    private var changed = true
    private var observer: NSObjectProtocol?
    init(source: CalendarEventReading = CalendarEventsSource(),
         preference: @escaping () -> Bool = { AccountSettings.standard.bool(forKey: CalendarSync.enabledKey) }) {
        self.source = source; self.preference = preference
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.changed = true; self.lock.unlock()
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    var enabled: Bool { preference() && source.state == .granted }
    func invalidate() { lock.lock(); changed = true; lock.unlock() }

    func refresh(database: RecapDatabase, builder: ConversationBuilder?,
                 now: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) throws {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("calendar_refresh", cost) }
        let pending = try database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT MIN(c.start_time) FROM transcript_change c JOIN segment s ON s.id=c.segment_id WHERE s.import_id IS NULL")
        }
        let useCalendar = enabled
        lock.lock()
        // CALE1: turning Use Calendar (or the permission) back on reads the last 30 days again, so
        // recaps from that time get their meeting links back (off clears them). The first refresh
        // after launch does it too, since the app may have been closed when it came back on; it
        // writes only what differs, so an unchanged calendar costs one read per launch.
        let reopened = useCalendar && refreshedEnabled != true
        lock.unlock()
        let lo = reopened ? now - Self.oldest : max(now - Self.oldest, min(now - Self.recent, (pending ?? now) - ConversationHints.readMargin))
        let hi = now + ConversationHints.readMargin
        lock.lock()
        let due = changed || refreshedEnabled != useCalendar || (refreshedAt.map { now - $0 >= 300_000 } ?? true) || lo < refreshedFrom
        // The change signal is taken now, so a calendar change during the work below is kept for the
        // next drain. The throttle is committed only once the copy is written (BLZ2 #1): a failed
        // write keeps the refresh due instead of skipping the next 5 minutes.
        if due { changed = false }
        lock.unlock()
        guard due else { return }
        do {
            let records = useCalendar ? source.records(from: Date(timeIntervalSince1970: Double(lo) / 1000), to: Date(timeIntervalSince1970: Double(hi) / 1000)) : []
            // Off also applies to old audio still waiting to be grouped. The builder preserves
            // closed-history boundaries independently of the cache.
            let from = useCalendar ? lo : Int64.min / 4
            let to = useCalendar ? hi : Int64.max / 4
            // CRS1: the recompute below may read pendant audio; `DrainAudio.write` decodes it outside the
            // transaction (WD1), so the writer is never held for a decode and the main thread never waits on one.
            try DrainAudio.write(database) { db in
                // CALU2: the day's all-day entries, recap context only; off clears them with the rest.
                try ConversationHints.storeAllDay(db, records, from: from, to: to)
                guard try ConversationHints.storeCalendar(db, records, from: from, to: to) else { return }
                // CALE1: a moved, renamed or deleted event, or one added late, re-checks the links of
                // recaps already closed in the window (links only, never boundaries or recap text).
                if useCalendar { try ConversationHints.relink(db, from: from, to: to) }
                guard let open = try Row.fetchOne(db, sql: """
                    SELECT MIN(start_time) AS lo, MAX(end_time) AS hi FROM conversation WHERE import_id IS NULL
                      AND (state='open' OR (state='closed' AND end_time>=? AND start_time<=? AND (\(ConversationBuilder.publishedTailHintSQL))))
                    """, arguments: [from, to]),
                      let start: Int64 = open["lo"], let end: Int64 = open["hi"] else { return }
                try builder?.recompute(db, from: start, to: end)
            }
        } catch {
            lock.lock(); changed = true; lock.unlock()
            throw error
        }
        lock.lock(); refreshedAt = now; refreshedFrom = lo; refreshedEnabled = useCalendar; lock.unlock()
    }
}

/// CALB1: phone calls as boundaries. CallKit's observer reports the phone's calls while the app runs
/// (it does in the background while capturing). Each connected call's start and end is recorded as a
/// `connection_event` holding only CallKit's random call id: never the number or the contact.
final class PhoneCallObserver: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private var tracker = PhoneCallTracker()
    private let database: RecapDatabase
    init(database: RecapDatabase) {
        self.database = database
        super.init()
        observer.setDelegate(self, queue: .main)
        // CALL2: a call already connected at launch began before now; recording its start at
        // launch time would cut it mid-call. Only its end is a boundary.
        for call in observer.calls {
            if let kind = tracker.adopt(id: call.uuid, connected: call.hasConnected, ended: call.hasEnded) { record(kind, call) }
        }
    }
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard let kind = tracker.update(id: call.uuid, connected: call.hasConnected, ended: call.hasEnded) else { return }
        record(kind, call)
    }
    private func record(_ kind: String, _ call: CXCall) {
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "active"
        case .inactive: state = "inactive"
        case .background: state = "background"
        @unknown default: state = "unknown"
        }
        let now = UInt64((Date().timeIntervalSince1970 * 1000).rounded())
        database.enqueueCaptureEvent(CaptureEvent(unixMilliseconds: now, kind: kind, detail: call.uuid.uuidString, appState: state))
    }
}

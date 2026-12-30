import XCTest
@testable import Recap

/// Data loss: a pendant Recap never hears from fills its ring and overwrites its oldest audio, and a swiped-away app
/// is never woken for Bluetooth. A reminder scheduled ahead (12 hours after the last contact) still reaches the owner.
final class PendantSyncReminderTests: XCTestCase {
    private final class FakeCenter: PendantSyncReminderCenter {
        var scheduled: [Date] = []
        var cancelled = 0
        func schedule(at date: Date, identifier: String, title: String, body: String) {
            XCTAssertEqual(identifier, PendantSyncReminder.identifier); scheduled.append(date)
        }
        func cancel(identifier: String) { cancelled += 1 }
    }
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testContactSchedulesTwelveHoursLaterAndMovesAtMostEveryFifteenMinutes() {
        let center = FakeCenter(), reminder = PendantSyncReminder(center: center)
        reminder.heard(at: t0)
        XCTAssertEqual(center.scheduled, [t0.addingTimeInterval(12 * 3_600)])
        reminder.heard(at: t0.addingTimeInterval(60))
        reminder.heard(at: t0.addingTimeInterval(14 * 60))
        XCTAssertEqual(center.scheduled.count, 1, "contact every few seconds does not rewrite the request")
        reminder.heard(at: t0.addingTimeInterval(15 * 60))
        XCTAssertEqual(center.scheduled.last, t0.addingTimeInterval(15 * 60 + 12 * 3_600))
    }
    func testForgetCancelsAndTheNextContactSchedulesAgain() {
        let center = FakeCenter(), reminder = PendantSyncReminder(center: center)
        reminder.heard(at: t0); reminder.cancel()
        XCTAssertEqual(center.cancelled, 1)
        reminder.heard(at: t0.addingTimeInterval(60))
        XCTAssertEqual(center.scheduled.count, 2)
    }
    func testCaptureSessionMovesTheReminderOnContactAndCancelsOnForget() {
        let center = FakeCenter(), clock = ManualScheduler(), transport = ScriptedTransport()
        let defaults = UserDefaults(suiteName: "PendantSyncReminderTests.\(UUID().uuidString)")!
        let session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: clock,
                                     preferences: defaults, appState: { "background" })
        session.syncReminder = PendantSyncReminder(center: center)
        session.start(); transport.emit(.power(true))
        XCTAssertTrue(center.scheduled.isEmpty, "no pendant, no reminder")
        session.select(UUID()); transport.emit(.connected(session.device!))
        XCTAssertEqual(center.scheduled.last, Date(timeIntervalSince1970: Double(clock.now) / 1000).addingTimeInterval(12 * 3_600))
        session.forget()
        XCTAssertEqual(center.cancelled, 1)
    }
}

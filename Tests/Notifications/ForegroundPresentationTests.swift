import XCTest
import UserNotifications
@testable import Recap

final class ForegroundPresentationTests: XCTestCase {
    func testOwnerAlertsShowABannerAndListEntryWheneverTheyMakeASound() {
        for category in [EveningRecap.category, "openrouter-balance", LocalRuleNotifier.category] {
            let options = EveningRecap.presentation(category: category)
            XCTAssertTrue(options.contains(.sound))
            XCTAssertTrue(options.contains(.banner), "sound is never presented alone")
            XCTAssertTrue(options.contains(.list))
        }
    }

    func testEverythingElseIsPresentedSilentlyInTheForeground() {
        XCTAssertTrue(EveningRecap.presentation(category: "").isEmpty)
        XCTAssertTrue(EveningRecap.presentation(category: "model-download").isEmpty)
    }

    func testScheduledRuleRequestsSkipPastAndImminentTimesAndDuplicates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rule = RecordingRule(trigger: .init(thing: .charging, moment: .starts), actions: [.start], notify: true)
        let firings = [-3600.0, -1, 3, 60, 60, 86_400].map { RuleMomentFiring(rule: rule, time: now.addingTimeInterval($0)) }
        let requests = LocalRuleNotifier.requests(for: firings, calendar: Calendar(identifier: .gregorian), now: now)
        XCTAssertEqual(requests.count, 2, "only the two future moments, once each")
        XCTAssertTrue(requests.allSatisfy { ($0.trigger as? UNCalendarNotificationTrigger)?.repeats == false })
    }

    func testScheduleDiagnosticsContainCountsAndNoNotificationText() {
        let detail = NotificationDiagnostics.scheduleDetail(added: 2, removed: 1, skippedPast: 3,
                                                             skippedDuplicate: 4, soonest: 12.6)
        XCTAssertEqual(detail, "added=2 removed=1 skipped_past=3 skipped_duplicate=4 soonest_s=13")
        XCTAssertFalse(detail.contains("title"))
        XCTAssertFalse(detail.contains("body"))
    }

    func testScheduleRebuildPreservesAnInstalledAlertUntilItsTimeButNeverDuplicatesIt() {
        let firingTime = Date(timeIntervalSince1970: 1_800_000_060)
        let rule = RecordingRule(trigger: .init(thing: .charging, moment: .starts), actions: [.start], notify: true)
        let firing = RuleMomentFiring(rule: rule, time: firingTime)
        let calendar = Calendar(identifier: .gregorian)
        let original = LocalRuleNotifier.schedulePlan(for: [firing], calendar: calendar,
                                                      now: firingTime.addingTimeInterval(-60), previouslyScheduled: [])
        XCTAssertEqual(original.requests.count, 1)

        let installed = Set(original.scheduledIDs)
        let imminent = LocalRuleNotifier.schedulePlan(for: [firing, firing], calendar: calendar,
                                                      now: firingTime.addingTimeInterval(-3), previouslyScheduled: installed)
        XCTAssertTrue(imminent.requests.isEmpty, "the rebuild must not add an imminent duplicate")
        XCTAssertEqual(imminent.preservedIDs, installed, "the installed request must survive the rebuild")

        let passed = LocalRuleNotifier.schedulePlan(for: [firing], calendar: calendar,
                                                    now: firingTime.addingTimeInterval(1), previouslyScheduled: installed)
        XCTAssertTrue(passed.requests.isEmpty)
        XCTAssertTrue(passed.preservedIDs.isEmpty, "an alert whose time passed must be removed")
    }
}

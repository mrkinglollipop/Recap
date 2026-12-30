import XCTest
@testable import Recap

/// Asking for Contacts once after setup: allowed turns "Use my contacts" on, and an earlier choice or a denial is kept.
@MainActor final class ContactsFirstAskTests: XCTestCase {
    private final class FakeAccess: ContactsAccess {
        var state: CalendarAccessState
        let grants: Bool
        var requests = 0
        init(_ state: CalendarAccessState, grants: Bool = true) { self.state = state; self.grants = grants }
        func request() async -> Bool { requests += 1; state = grants ? .granted : .denied; return grants }
    }

    private func settings() throws -> AccountSettings { try AccountSettings(database: RecapDatabase(path: ":memory:")) }

    func testAllowingTurnsContactsOnAndNeverAsksAgain() async throws {
        let settings = try settings(), access = FakeAccess(.notDetermined)
        var changes = 0
        await ContactsFirstAsk.runIfNeeded(settings: settings, access: access) { changes += 1 }
        XCTAssertTrue(settings.bool(forKey: ContactsPreferences.enabledKey))
        XCTAssertEqual(changes, 1, "contacts are read right away")
        access.state = .notDetermined
        await ContactsFirstAsk.runIfNeeded(settings: settings, access: access) { changes += 1 }
        XCTAssertEqual(access.requests, 1)
    }

    func testDecliningLeavesContactsOff() async throws {
        let settings = try settings(), access = FakeAccess(.notDetermined, grants: false)
        await ContactsFirstAsk.runIfNeeded(settings: settings, access: access) {}
        XCTAssertFalse(settings.bool(forKey: ContactsPreferences.enabledKey))
        XCTAssertEqual(access.requests, 1)
    }

    func testAnEarlierChoiceInSettingsIsKept() async throws {
        let settings = try settings(), access = FakeAccess(.granted)
        settings.set(false, forKey: ContactsPreferences.enabledKey)
        await ContactsFirstAsk.runIfNeeded(settings: settings, access: access) {}
        XCTAssertFalse(settings.bool(forKey: ContactsPreferences.enabledKey))
        XCTAssertEqual(access.requests, 0)
    }

    func testDeniedInIOSSettingsIsNotAskedAgain() async throws {
        let settings = try settings(), access = FakeAccess(.denied)
        await ContactsFirstAsk.runIfNeeded(settings: settings, access: access) {}
        XCTAssertEqual(access.requests, 0)
        XCTAssertNil(settings.object(forKey: ContactsPreferences.enabledKey))
    }
}

import Security
import XCTest
@testable import Recap

final class OwnModelSelectionTests: XCTestCase {
    func testKeychainFailureLeavesExistingSelectionAndSecretUntouched() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let items = FakeArchiveSecItems()
        let selection = OwnModelSelection(defaults: defaults, items: items)
        let previous = try selection.activate(endpoint: OwnModelEndpoint("https://first.example.com"),
                                              model: OwnModelDescription(id: "fixture"), key: "fixture-token")
        items.statuses["add"] = [errSecInteractionNotAllowed]
        XCTAssertThrowsError(try selection.activate(endpoint: OwnModelEndpoint("https://second.example.com"),
                                                    model: OwnModelDescription(id: "fixture"), key: "different-fixture"))
        XCTAssertEqual(selection.id, previous)
        XCTAssertEqual(try selection.profile()?.endpoint.base.host(), "first.example.com")
        XCTAssertEqual(try selection.profile()?.key, "fixture-token")
    }

    func testAnUnavailableCredentialDoesNotTurnSelectionOff() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let items = FakeArchiveSecItems()
        let selection = OwnModelSelection(defaults: defaults, items: items)
        let selected = try selection.activate(endpoint: OwnModelEndpoint("desk.local:1234"),
                                              model: OwnModelDescription(id: "fixture"), key: nil)
        items.statuses["copyMatching"] = [errSecInteractionNotAllowed]
        XCTAssertThrowsError(try selection.profile())
        XCTAssertEqual(selection.id, selected)
    }

    func testExplicitActivationAndRemovalHaveNoAddressOrKeyInAccountSettings() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let items = FakeArchiveSecItems()
        let selection = OwnModelSelection(defaults: defaults, items: items)
        XCTAssertNil(selection.id)
        let selected = try selection.activate(endpoint: OwnModelEndpoint("desk.local:1234"),
                                              model: OwnModelDescription(id: "fixture"), key: " fixture-token ")
        let profile = try XCTUnwrap(selection.profile())
        XCTAssertEqual(profile.key, "fixture-token")
        XCTAssertEqual(defaults.string(forKey: OwnModelSelection.settingKey), selected.uuidString)
        XCTAssertFalse(String(reflecting: profile).contains("desk.local"))
        XCTAssertFalse(String(reflecting: profile).contains("fixture-token"))
        try selection.deactivate()
        XCTAssertNil(selection.id)
        XCTAssertNil(try selection.profile())
    }
}
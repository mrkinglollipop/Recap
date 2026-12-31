import Foundation
import Security
import XCTest
@testable import Recap

final class CloudAskDictationTests: XCTestCase {
    private final class PersonalKeys: ProviderKeyStoring {
        var saved: [ProcessingProvider: String] = [:]
        func save(_ key: String, for provider: ProcessingProvider) throws { saved[provider] = key }
        func read(for provider: ProcessingProvider) throws -> String? { saved[provider] }
        func contains(_ provider: ProcessingProvider) throws -> Bool { saved[provider] != nil }
        func delete(for provider: ProcessingProvider) throws { saved[provider] = nil }
    }

    private var hostedInfo: [String: Any] {
        ["RecapHostedURL": "https://cloud.example.com",
         "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
         "RecapSignInWithApple": true]
    }

    @MainActor private func fixture(active: Bool) throws -> (CloudAskDictation, AccountSettings, PersonalKeys) {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = PersonalKeys(); keys.saved[.xai] = "xai-personal"
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: hostedInfo))
        let items = FakeArchiveSecItems(), store = HostedCloudMembershipStore(items: items)
        if active {
            try store.save(HostedCloudMembership(origin: configuration.origin,
                session: AccountSession(token: "hosted-token", accountID: "fixture-account", appleUser: "", created: true),
                joinedAt: 1, active: true))
        }
        let policy = HostedCloudDictationPolicy(configuration: configuration, membership: store)
        let dictation = CloudAskDictation(defaults: defaults, keys: keys, hosted: policy,
                                          groqKeys: DictationKeyStore(items: items))
        return (dictation, defaults, keys)
    }

    @MainActor func testOrdinaryDictationKeepsDefaultProvider() throws {
        let (dictation, _, _) = try fixture(active: false)
        let plan = try dictation.currentPlan()
        XCTAssertEqual(plan.service, .xai)
        XCTAssertEqual(plan.key, "xai-personal")
    }

    @MainActor func testActiveHostedMembershipRequiresExplicitPersonalChoiceAndKey() throws {
        let (dictation, defaults, keys) = try fixture(active: true)
        XCTAssertThrowsError(try dictation.currentPlan()) {
            XCTAssertEqual($0 as? DictationError, .hostedChoiceRequired)
        }
        DictationChoice(defaults: defaults).service = .xai
        XCTAssertEqual(try dictation.currentPlan().key, "xai-personal")
        keys.saved[.xai] = nil
        XCTAssertThrowsError(try dictation.currentPlan()) {
            XCTAssertEqual($0 as? DictationError, .noKey("xAI (Grok)"))
        }
        keys.saved[.xai] = "xai-personal"
        defaults.set(true, forKey: "processing.onDeviceOnly")
        XCTAssertThrowsError(try dictation.currentPlan()) {
            XCTAssertEqual($0 as? DictationError, .onDeviceOnly)
        }
    }

    @MainActor func testSendRecheckFollowsLaterPrivacyAndChoiceChanges() throws {
        let (dictation, defaults, keys) = try fixture(active: true)
        DictationChoice(defaults: defaults).service = .xai
        XCTAssertNoThrow(try dictation.currentPlan())
        defaults.set("bogus", forKey: "dictation.service")
        XCTAssertThrowsError(try dictation.currentPlan(), "A cleared explicit choice blocks the send.")
        DictationChoice(defaults: defaults).service = .xai
        keys.saved[.xai] = nil
        XCTAssertThrowsError(try dictation.currentPlan(), "A removed personal key blocks the send.")
    }
}

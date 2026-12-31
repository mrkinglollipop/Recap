import Security
import XCTest
@testable import Recap

final class CloudDictationTests: XCTestCase {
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
    private func body(_ request: URLRequest) -> String { String(decoding: request.httpBody ?? Data(), as: UTF8.self) }
    func testXAIFormPutsFileLastAndUsesBearerKey() {
        let request = CloudDictationClient.request(service: .xai, model: "grok-voice-transcribe-2.0", key: "k", audio: Data("AUDIO".utf8), boundary: "B")
        XCTAssertEqual(request.url?.absoluteString, "https://api.x.ai/v1/stt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        let text = body(request)
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\ngrok-voice-transcribe-2.0"))
        XCTAssertLessThan(text.range(of: "name=\"language\"")!.lowerBound, text.range(of: "name=\"file\"")!.lowerBound)
        XCTAssertTrue(text.hasSuffix("--B--\r\n"))
    }
    func testOpenAIShapedServicesUseTheirOwnHost() {
        let groq = CloudDictationClient.request(service: .groq, model: "whisper-large-v3-turbo", key: "k", audio: Data(), boundary: "B")
        XCTAssertEqual(groq.url?.host, "api.groq.com")
        XCTAssertTrue(body(groq).contains("name=\"response_format\"\r\n\r\njson"))
        XCTAssertEqual(CloudDictationClient.request(service: .openai, model: "gpt-4o-transcribe", key: "k", audio: Data()).url?.host, "api.openai.com")
    }
    func testOpenRouterSendsBase64JSON() throws {
        let request = CloudDictationClient.request(service: .openrouter, model: "x-ai/grok-stt-2.0", key: "k", audio: Data("hi".utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let json = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any]
        XCTAssertEqual((json?["input_audio"] as? [String: Any])?["data"] as? String, Data("hi".utf8).base64EncodedString())
    }
    func testTextIsReadFromReply() {
        XCTAssertEqual(CloudDictationClient.text(in: Data(#"{"text":"hello there"}"#.utf8)), "hello there")
        XCTAssertNil(CloudDictationClient.text(in: Data("oops".utf8)))
    }
    func testChoiceFallsBackToDefaults() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let choice = DictationChoice(defaults: defaults)
        XCTAssertEqual(choice.service, .xai)
        choice.service = .groq
        XCTAssertEqual(choice.service, .groq)
        defaults.set("bogus", forKey: "dictation.model.groq")
        XCTAssertEqual(choice.model(for: .groq), "whisper-large-v3-turbo")
    }
    /// Review #715 L1: an OpenAI key added through the account list lives under its account, not the base store.
    func testOpenAIDictationReadsTheAccountKeyInUse() {
        final class Keys: ProviderKeyStoring {
            func save(_ key: String, for provider: ProcessingProvider) throws {}
            func read(for provider: ProcessingProvider) throws -> String? { provider == .openai ? "legacy" : nil }
            func contains(_ provider: ProcessingProvider) throws -> Bool { false }
            func delete(for provider: ProcessingProvider) throws {}
            func readOpenAI(account: String) throws -> String? { account == "1" ? "account-one" : nil }
        }
        let name = "dict.l1." + UUID().uuidString, defaults = AccountSettings(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(DictationChoice(defaults: defaults).key(for: .openai, keys: Keys()), "account-one")
    }

    func testSavedDictationServiceIsTheExplicitSelectionSignal() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let choice = DictationChoice(defaults: defaults)
        XCTAssertNil(choice.explicitService)
        XCTAssertEqual(choice.service, .xai)
        choice.service = .xai
        XCTAssertEqual(choice.explicitService, .xai)
        defaults.set("bogus", forKey: "dictation.service")
        XCTAssertNil(choice.explicitService)
        XCTAssertEqual(choice.service, .xai)
    }

    func testHostedRestrictionRequiresExplicitProviderAndStillOwnedKey() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = PersonalKeys(); keys.saved[.xai] = "xai-personal"
        let fallback = try DictationChoice(defaults: defaults).plan(keys: keys, hostedRestriction: false)
        XCTAssertEqual(fallback.service, .xai)
        XCTAssertEqual(fallback.key, "xai-personal")
        XCTAssertThrowsError(try DictationChoice(defaults: defaults).plan(keys: keys, hostedRestriction: true)) {
            XCTAssertEqual($0 as? DictationError, .hostedChoiceRequired)
        }
        DictationChoice(defaults: defaults).service = .xai
        let explicit = try DictationChoice(defaults: defaults).plan(keys: keys, hostedRestriction: true)
        XCTAssertEqual(explicit.service, .xai)
        XCTAssertEqual(explicit.model, DictationService.xai.defaultModel)
        XCTAssertEqual(explicit.key, "xai-personal")
        keys.saved[.xai] = nil
        XCTAssertThrowsError(try DictationChoice(defaults: defaults).plan(keys: keys, hostedRestriction: true)) {
            XCTAssertEqual($0 as? DictationError, .noKey("xAI (Grok)"))
        }
    }

    func testHostedRestrictionAcceptsExplicitGroqWithItsOwnKey() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let items = FakeArchiveSecItems(), groqKeys = DictationKeyStore(items: items)
        try groqKeys.save("groq-personal")
        XCTAssertNil(DictationChoice(defaults: defaults).explicitService)
        DictationChoice(defaults: defaults).service = .groq
        let plan = try DictationChoice(defaults: defaults).plan(keys: PersonalKeys(), groqKeys: groqKeys,
                                                               hostedRestriction: true)
        XCTAssertEqual(plan.service, .groq)
        XCTAssertEqual(plan.key, "groq-personal")
        groqKeys.delete()
        XCTAssertThrowsError(try DictationChoice(defaults: defaults).plan(keys: PersonalKeys(), groqKeys: groqKeys,
                                                                       hostedRestriction: true)) {
            XCTAssertEqual($0 as? DictationError, .noKey("Groq"))
        }
    }

    func testHostedPolicyRequiresConfiguredActiveMembershipOnItsOwnHost() throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: hostedInfo))
        let items = FakeArchiveSecItems(), store = HostedCloudMembershipStore(items: items)
        let policy = HostedCloudDictationPolicy(configuration: configuration, membership: store)
        XCTAssertFalse(policy.restrictsDictation, "An ordinary phone with no membership keeps the existing dictation path.")
        let session = AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "", created: true)
        try store.save(HostedCloudMembership(origin: configuration.origin, session: session, joinedAt: 1, active: false))
        XCTAssertFalse(policy.restrictsDictation, "Leaving Recap Cloud lifts the restriction.")
        try store.save(HostedCloudMembership(origin: configuration.origin, session: session, joinedAt: 1, active: true))
        XCTAssertTrue(policy.restrictsDictation)
        var moved = hostedInfo; moved["RecapHostedURL"] = "https://other.example.com"
        let other = try XCTUnwrap(HostedCloudConfiguration(info: moved))
        XCTAssertFalse(HostedCloudDictationPolicy(configuration: other, membership: store).restrictsDictation)
        XCTAssertFalse(HostedCloudDictationPolicy(configuration: nil, membership: store).restrictsDictation)
        items.statuses["copyMatching"] = [errSecInteractionNotAllowed]
        XCTAssertTrue(policy.restrictsDictation, "A locked Keychain must not silently lift an active restriction.")
    }
}

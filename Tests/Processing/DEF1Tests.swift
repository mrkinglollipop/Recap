import XCTest
import GRDB
@testable import Recap

final class DEF1Tests: XCTestCase {
    /// MRGM1 (DEF1 + SO-B R175): Claude is the only provider, so a saved Claude key means Claude Opus
    /// unless the owner picked another model. Nothing persists `processing.provider`, and an old saved
    /// OpenRouter pick can't strand recaps or questions away from Claude.
    @MainActor func testDefaultTracksKeysWithoutPersistingAChoiceAndSettingsAgree() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = ClaudeFixtureKeys(); keys.values = [:]
        let http = ClaudeStatusHTTP([(ClaudeProviderTests.response(model: ClaudeAPI.models[2]), 200), (ClaudeProviderTests.response(model: ClaudeAPI.models[2]), 200)])
        let settings = ProviderSettings(defaults: defaults, keys: keys)
        let claude = ClaudeSettings(defaults: defaults, keys: keys, http: http, database: { throw CancellationError() })
        let ask = AskModelSettings(defaults: defaults, keys: keys)
        XCTAssertEqual(settings.provider, .anthropic); XCTAssertFalse(settings.keySaved)
        XCTAssertEqual(ask.provider, .anthropic)
        for _ in 0..<2 {
            let problem = await claude.addAccount(name: "Personal", key: "sk-ant-fixture-personal")
            XCTAssertNil(problem)
            XCTAssertEqual(settings.provider, .anthropic); XCTAssertTrue(settings.keySaved)
            XCTAssertEqual(settings.model, "claude-opus-5-5")
            XCTAssertEqual(ask.provider, .anthropic)
            XCTAssertEqual(ask.model, "claude-opus-5-5")
            let job = ConversationBuilder.JobSettings.current(defaults: defaults)
            XCTAssertEqual(job.provider, "anthropic"); XCTAssertEqual(job.model, "claude-opus-5-5")
            XCTAssertNil(defaults.string(forKey: "processing.provider"))
            claude.delete(try XCTUnwrap(claude.accounts.first?.id))
            XCTAssertFalse(settings.keySaved)
            XCTAssertNil(defaults.string(forKey: "processing.provider"))
        }
        // An old explicit OpenRouter pick (restored settings) no longer overrides Claude.
        defaults.set("openrouter", forKey: "processing.provider")
        _ = try ClaudeAccounts(defaults: defaults, keys: keys).add(name: "Restored", key: "sk-ant-fixture-restored", status: .working)
        let restored = ProviderSettings(defaults: defaults, keys: keys)
        XCTAssertEqual(restored.provider, .anthropic); XCTAssertTrue(restored.keySaved)
        XCTAssertEqual(AskModelSettings(defaults: defaults, keys: keys).provider, .anthropic)
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: defaults).provider, "anthropic")
        // The owner's own model choice still wins over the Opus default.
        claude.chooseImprove(model: "claude-sonnet-5-5")
        XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: defaults).model, "claude-sonnet-5-5")
        XCTAssertEqual(restored.model, "claude-sonnet-5-5")
    }

    @MainActor func testClaudeModelAndEffortPreferencesAgreeForEveryModel() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:")), keys = ClaudeFixtureKeys()
        for id in ClaudeAPI.models + ["claude-fable-5-1"] {
            defaults.set(id, forKey: "processing.model.anthropic")
            defaults.set(id, forKey: "ask.model.anthropic")
            defaults.set("max", forKey: "processing.effort.anthropic")
            defaults.set("low", forKey: "ask.effort.anthropic")
            let expected = ClaudeAPI.models.contains(id) ? id : "claude-opus-5-5"
            let job = ConversationBuilder.JobSettings.current(defaults: defaults)
            XCTAssertEqual(job.model, expected); XCTAssertEqual(job.effort, "max")
            XCTAssertEqual(job.forKind("day").effort, "max")
            XCTAssertEqual(ProviderSettings(defaults: defaults, keys: keys).model, expected)
            XCTAssertEqual(AskModelSettings(defaults: defaults, keys: keys).model, expected)
            let claude = ClaudeSettings(defaults: defaults, keys: keys, database: { throw CancellationError() })
            XCTAssertEqual(claude.model, expected); XCTAssertEqual(claude.askModelChoice ?? claude.model, expected)
            XCTAssertEqual(claude.askEffort, .low)
        }
    }

    func testAskServiceUsesEffectiveProviderModelAndEffortOnTheWire() async throws {
        for id in [nil, "claude-sonnet-5-5", "claude-fable-5-2", "claude-fable-5-1"] as [String?] {
            let fixture = try AskToolFixture(), defaults = try AccountSettings(database: fixture.database)
            defaults.set(id, forKey: "ask.model.anthropic")
            defaults.set("max", forKey: "ask.effort.anthropic")
            let http = AskFakeHTTP([ClaudeProviderTests.response(content: [["type": "text", "text": "Done"]])])
            let service = AskService(database: fixture.database, asks: fixture.asks, http: http, keys: ClaudeFixtureKeys(), defaults: defaults)
            guard case .answered = await service.run(fixture.exchange, question: "Tell me", scope: .everything) else { return XCTFail("Expected Claude answer") }
            let requests = await http.all()
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.url?.host, "api.anthropic.com")
            let body = try JSONDecoder().decode(ProviderJSON.self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(body["model"]?.string, id.map(ClaudeAPI.models.contains) == true ? id : "claude-opus-5-5")
            XCTAssertEqual(body["output_config"]?["effort"]?.string, "max")
        }
    }
}

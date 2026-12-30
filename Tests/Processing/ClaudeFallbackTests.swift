import XCTest
@testable import Recap

private final class FallbackFixtureKeys: ProviderKeyStoring {
    var accounts = ["1": "fixture-one", "2": "fixture-two", "3": "fixture-three"]
    func save(_ key: String, for provider: ProcessingProvider) throws {}
    func read(for provider: ProcessingProvider) throws -> String? { provider == .openrouter ? "fixture-router" : nil }
    func contains(_ provider: ProcessingProvider) throws -> Bool { provider == .openrouter }
    func delete(for provider: ProcessingProvider) throws {}
    func readClaude(account: String) throws -> String? { accounts[account] }
    func containsClaude(account: String) throws -> Bool { accounts[account] != nil }
}

final class ClaudeFallbackTests: XCTestCase {
    private func fixture() throws -> (ClaudeAccounts, FallbackFixtureKeys, Data) {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        defaults.set(["1", "2", "3"], forKey: ClaudeAccounts.listKey)
        defaults.set(true, forKey: ClaudeAccounts.fallbackKey)
        let keys = FallbackFixtureKeys()
        let request = StructuredRequest(model: ClaudeAPI.models[0], system: "Keep every instruction.", input: "Keep every input.",
            schemaName: "fixture", schema: .object(["type": .string("object"), "properties": .object([:])]))
        return (ClaudeAccounts(defaults: defaults, keys: keys), keys, try ClaudeProviderAdapter().body(for: request))
    }

    func testPermissionFailureTriesEverySavedKeyBeforePaidBackup() async throws {
        for succeeds in [true, false] {
            let (accounts, _, body) = try fixture()
            var requests: [URLRequest] = []
            let (_, response) = try await accounts.send(body: body) { wire in
                requests.append(wire)
                let success = wire.url?.host == "openrouter.ai" || (succeeds && requests.count == 3)
                return (Data((success ? "{}" : #"{"error":{"type":"permission_error"}}"#).utf8),
                    HTTPURLResponse(url: wire.url!, statusCode: success ? 200 : 403, httpVersion: nil, headerFields: nil)!)
            }
            XCTAssertEqual(requests.prefix(3).map { $0.value(forHTTPHeaderField: "x-api-key") },
                           ["fixture-one", "fixture-two", "fixture-three"])
            XCTAssertEqual(requests.count, succeeds ? 3 : 4)
            XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Provider"), succeeds ? "anthropic" : "openrouter")
            XCTAssertTrue(requests.prefix(3).allSatisfy { $0.httpBody == body })
        }
    }

    func testSwitchingOffDoesNotSpendOnBackupWhileSavedKeysRemainUntried() async throws {
        let (accounts, _, body) = try fixture()
        accounts.setSwitchAutomatically(false)
        var calls = 0
        let (_, response) = try await accounts.send(body: body) { wire in
            calls += 1
            return (Data(#"{"error":{"type":"authentication_error"}}"#.utf8),
                HTTPURLResponse(url: wire.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(response.value(forHTTPHeaderField: "X-Recap-Provider"), "anthropic")
    }

    func testUnconvertiblePromptsRethrowOriginalErrorWithoutPaidRequest() async throws {
        for status in [401, 402, 403] {
            for variant in 0..<8 {
                let (accounts, keys, body) = try fixture()
                keys.accounts = ["1": "fixture-one"]
                var original = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                switch variant {
                case 0: original["messages"] = [["role": "user", "content": [["type": "text", "text": "Never discard this."]]]]
                case 1: original["messages"] = [["role": "user", "content": "First"], ["role": "assistant", "content": "Second"]]
                case 2: original["messages"] = []
                case 3: original["system"] = [["type": "image", "source": ["data": "fixture"]]]
                case 4: original["messages"] = [["role": "assistant", "content": "Do not change my role."]]
                case 5: original["system"] = [["type": "text", "text": "Keep me"], ["type": "text"]]
                case 6: original["output_config"] = nil
                default: original["tools"] = [["name": "fixture_tool", "input_schema": ["type": "object"]]]
                }
                var calls = 0
                do {
                    _ = try await accounts.send(body: JSONSerialization.data(withJSONObject: original)) { wire in
                        calls += 1
                        return (Data("{}".utf8), HTTPURLResponse(url: wire.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                    }
                    XCTFail("Expected original error for status \(status), variant \(variant)")
                } catch {
                    XCTAssertEqual(error as? ProviderError, status == 402 ? .credits : .authentication)
                }
                XCTAssertEqual(calls, 1, "No paid request for status \(status), variant \(variant)")
            }
        }
    }

    func testSupportedFallbackPreservesPromptAndFinalWireTokenLimit() throws {
        let (accounts, _, body) = try fixture()
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let wire = try accounts.fallbackRequest(body: body, key: "fixture-router")
        let forwarded = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
        let messages = try XCTUnwrap(forwarded["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "system", "content": "Keep every instruction."], ["role": "user", "content": "Keep every input."]])
        XCTAssertEqual(forwarded["max_tokens"] as? Int, original["max_tokens"] as? Int)
        XCTAssertEqual(forwarded["max_tokens"] as? Int, 16000)
    }
}

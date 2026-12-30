import XCTest
@testable import Recap

final class CloudDictationTests: XCTestCase {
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
}

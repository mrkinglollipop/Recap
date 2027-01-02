import XCTest
@testable import Recap

final class OwnModelEndpointTests: XCTestCase {
    func testAddressesNormalizeToTheExactModelEndpoint() throws {
        let cases = [
            "192.168.1.20:1234": "http://192.168.1.20:1234/v1/models",
            " http://desk.local:11434/v1/ ": "http://desk.local:11434/v1/models",
            "http://100.70.80.90:11434": "http://100.70.80.90:11434/v1/models",
            "desk.example.ts.net": "https://desk.example.ts.net/v1/models",
            "https://chat.example.com/proxy/v1/": "https://chat.example.com/proxy/v1/models",
            "http://[fd7a:115c:a1e0::8]:11434": "http://[fd7a:115c:a1e0::8]:11434/v1/models",
        ]
        for (input, expected) in cases {
            XCTAssertEqual(try OwnModelEndpoint(input).url(for: .models).absoluteString, expected)
        }
    }

    func testPlainHTTPToAPublicHostIsRefused() {
        for input in ["http://chat.example.com", "http://8.8.8.8", "http://100.128.0.1", "http://[2001:4860::1]",
                      "http://desk.example.ts.net"] {
            XCTAssertThrowsError(try OwnModelEndpoint(input)) {
                XCTAssertEqual($0 as? OwnModelError, .publicHTTP)
            }
        }
    }

    func testContextErrorExplainsHowToRaiseOllamaAndLMStudioWindows() throws {
        let message = try XCTUnwrap(OwnModelError.contextLimit.errorDescription)
        XCTAssertTrue(message.contains("16K"))
        XCTAssertTrue(message.contains("Ollama"))
        XCTAssertTrue(message.contains("LM Studio"))
        let step = RecapWriter.ownModelStep(OwnModelRecapRetry.context)
        XCTAssertTrue(step.contains("16K"))
        XCTAssertTrue(step.contains("Ollama"))
        XCTAssertTrue(step.contains("LM Studio"))
    }

    func testThinkingOnlyFailureHasADistinctCodeAndActionableNextStep() throws {
        XCTAssertEqual(OwnModelRecapRetry.thinking, "own_model_thinking")
        let message = try XCTUnwrap(OwnModelError.thinkingOnly.errorDescription)
        XCTAssertTrue(message.contains("thinking"))
        XCTAssertTrue(message.contains("non-thinking"))
        let step = RecapWriter.ownModelStep(OwnModelRecapRetry.thinking)
        XCTAssertNotEqual(step, RecapWriter.ownModelStep(nil))
        XCTAssertTrue(step.contains("thinking"))
        XCTAssertTrue(step.contains("non-thinking"))
    }

    func testAmbiguousAddressesCannotPointRequestsElsewhere() {
        for input in ["http://user@desk.local", "http://desk.local\\@public.example",
                      "http://desk%2elocal", "http://0x7f000001", "http://127.1",
                      "https://chat.example.com/?token=value", "https://chat.example.com/#model",
                      "https://chat.example.com/a/../v1", "https://chat.example.com/a%2fv1",
                      "https://chat.example.com:99999", "ftp://desk.local"] {
            XCTAssertThrowsError(try OwnModelEndpoint(input), input)
        }
    }
}
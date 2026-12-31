import XCTest
@testable import Recap

final class OwnModelRecapWireTests: XCTestCase {
    func testWirePreservesTheContractAndIncludesEveryInputLine() throws {
        let payload = OwnModelRecapWire(system: "Fixture system", input: "[c1] First\n[c2] Last", schema: #"{"type":"object"}"#)
        let wire = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(OwnModelRecapWire.self, from: wire)
        XCTAssertEqual(decoded, payload)
        XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("Authorization"))
    }

    func testInvalidRecapCannotBePassedToTheQueueAsCompleted() async throws {
        let profile = try OwnModelProfile(id: UUID(), endpoint: OwnModelEndpoint("https://models.example.com"),
                                         model: OwnModelDescription(id: "fixture", context: 32768), key: nil)
        let client = OwnModelClient { _, _, _ in
            (200, Data(#"{"choices":[{"message":{"content":"{}"},"finish_reason":"stop"}]}"#.utf8))
        }
        let payload = OwnModelRecapWire(system: "Fixture", input: "Fixture transcript", schema: ExtractionContract.schema)
        do {
            _ = try await payload.result(.extract, client: client, profile: profile, cap: 512)
            XCTFail("A JSON object without recap fields must not be treated as a valid completion")
        } catch let error as OwnModelError {
            XCTAssertEqual(error, .invalidReply)
        }
    }

    func testWaitingHasNoExhaustionAndDoesNotRetryEveryPass() {
        XCTAssertEqual(OwnModelRecapRetry.waitMilliseconds(previousWait: false), 60_000)
        XCTAssertGreaterThan(OwnModelRecapRetry.waitMilliseconds(previousWait: true), 60_000)
    }
}
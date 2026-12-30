import XCTest
@testable import Recap

final class PasskeyTransportTests: XCTestCase {
    func testPasskeyOptionsDoNotContactTheAppOnlyPlaceholder() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, #"{"challenge":"Y2hhbGxlbmdl","rpId":"recap.example.com","allowCredentials":[]}"#)]
        let appOnly = RecapAccountTransport(baseURL: try XCTUnwrap(URL(string: "https://recap.example.com")), http: http)

        do {
            _ = try await appOnly.passkeySignInOptions()
            XCTFail("An app-only build has no server for sign-in options")
        } catch AccountCallError.unavailable {}
        XCTAssertTrue(http.requests.isEmpty)
    }

    @MainActor func testExactSV4RoutesBodiesHeadersAndReplies() async throws {
        let http = FakeAccountHTTP()
        let key = #"{"id":"11111111-1111-4111-8111-111111111111","name":"iPhone","addedAt":123,"lastUsedAt":null}"#
        let options = #"{"challenge":"Y2hhbGxlbmdl","rpId":"\#(PasskeyAuthorization.relyingParty)","allowCredentials":[]}"#
        let registration = #"{"challenge":"Y2hhbGxlbmdl","rp":{"id":"\#(PasskeyAuthorization.relyingParty)","name":"Recap"},"user":{"id":"aGFuZGxl","name":"Recap","displayName":"Recap"},"excludeCredentials":[]}"#
        http.responses = [(200, options), (200, #"{"token":"new-token","accountId":"account","created":false}"#),
                          (200, "{\"passkeys\":[" + key + "]}"), (200, registration), (201, key), (200, key), (204, ""), (200, options), (204, "")]
        let remote = RecapAccountTransport(baseURL: URL(string: "https://fixture.invalid")!, http: http)
        let credential = FakePasskeyAuthorization.credential
        _ = try await remote.passkeySignInOptions()
        let session = try await remote.signInWithPasskey(credential, deviceLabel: "iPhone")
        XCTAssertEqual(session.token, "new-token"); XCTAssertFalse(session.created)
        let keys = try await remote.passkeys(token: "saved"); XCTAssertEqual(keys.first?.addedAt, 123); XCTAssertNil(keys.first?.lastUsedAt)
        let create = try await remote.passkeyRegistrationOptions(token: "saved"); XCTAssertEqual(create.user.name, "Recap")
        _ = try await remote.addPasskey(credential, name: "iPhone", token: "saved")
        _ = try await remote.renamePasskey(id: FakePasskeyServer.id, name: "Work", token: "saved")
        try await remote.removePasskey(id: FakePasskeyServer.id, token: "saved")
        _ = try await remote.passkeyProofOptions(token: "saved")
        try await remote.proveWithPasskey(credential, token: "saved")
        XCTAssertEqual(http.requests.map { $0.url!.path }, ["/v1/passkeys/sign-in/options", "/v1/passkeys/sign-in", "/v1/me/passkeys", "/v1/me/passkeys/options", "/v1/me/passkeys", "/v1/me/passkeys/" + FakePasskeyServer.id, "/v1/me/passkeys/" + FakePasskeyServer.id, "/v1/me/proof/options", "/v1/me/proof"])
        XCTAssertEqual(http.requests.map(\.httpMethod), ["POST", "POST", "GET", "POST", "POST", "PATCH", "DELETE", "POST", "POST"])
        for index in 0...1 { XCTAssertNil(http.requests[index].value(forHTTPHeaderField: "Authorization")) }
        for index in 2...8 { XCTAssertEqual(http.requests[index].value(forHTTPHeaderField: "Authorization"), "Bearer saved") }
        func body(_ index: Int) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: http.requests[index].httpBody!) as? [String: Any]) }
        XCTAssertEqual(Set(try body(1).keys), ["credential", "deviceLabel"])
        XCTAssertEqual(Set(try body(4).keys), ["credential", "name"])
        XCTAssertEqual(Set(try body(8).keys), ["credential"])
        XCTAssertEqual(try body(5)["name"] as? String, "Work")
        let sent = try XCTUnwrap(try body(4)["credential"] as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["id", "rawId", "type", "response"])
        XCTAssertEqual(sent["rawId"] as? String, "Y3JlZA")
    }
    func testErrorShapesAndNoPasskey401IsNeverSignedOut() async throws {
        let http = FakeAccountHTTP()
        let remote = RecapAccountTransport(baseURL: URL(string: "https://fixture.invalid")!, http: http)
        for (status, code, expected) in [(401,"no-passkey",PasskeyError.noPasskey), (400,"passkey-refused",.refused),
                                        (403,"wrong-passkey",.wrongPasskey), (409,"last-method",.lastMethod),
                                        (409,"too-many",.tooMany), (429,"slowed",.slowed)] {
            http.responses = [(status, "{\"error\":\"" + code + "\"}")]
            do { _ = try await remote.passkeys(token: "saved"); XCTFail("must refuse") }
            catch { XCTAssertEqual(error as? PasskeyError, expected) }
        }
        for (status, code, expected) in [(401,"signed-out",AccountCallError.signedOut), (403,"proof-needed",.proofNeeded), (404,"not-found",.notFound)] {
            http.responses = [(status, "{\"error\":\"" + code + "\"}")]
            do { _ = try await remote.passkeys(token: "saved"); XCTFail("must refuse") }
            catch { XCTAssertEqual(error as? AccountCallError, expected) }
        }
        let count = http.requests.count
        do { try await remote.removePasskey(id: "../other", token: "saved"); XCTFail("must refuse") } catch {}
        XCTAssertEqual(http.requests.count, count)
    }
}

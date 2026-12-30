import XCTest
import UIKit
@testable import Recap

/// "Use Your Own Server": what a typed address becomes, where the choice is kept, and when it is refused.
final class RecapServerChoiceTests: XCTestCase {
    func testTypedAddressesBecomeHttpsHosts() {
        XCTAssertEqual(RecapServerChoice.normalized("recap.example.org"), "recap.example.org")
        XCTAssertEqual(RecapServerChoice.normalized("  HTTPS://Recap.Example.org/ "), "recap.example.org")
        XCTAssertEqual(RecapServerChoice.normalized("recap.example.org:8443"), "recap.example.org:8443")
        XCTAssertEqual(RecapServerChoice.normalized("https://recap.example.org:8443/"), "recap.example.org:8443")
        XCTAssertEqual(RecapServerChoice.normalized("recap.example.org:443"), "recap.example.org")
        XCTAssertEqual(RecapServerChoice.normalized("my-recap.home-lab.dev"), "my-recap.home-lab.dev")
    }

    func testAnythingButAPlainHttpsServerIsRefused() {
        for typed in ["", "recap", "http://recap.example.org", "ftp://recap.example.org", "https://user:pw@recap.example.org",
                      "user@recap.example.org", "recap.example.org/v1", "recap.example.org?x=1", "recap.example.org#a",
                      "recap.example.org:0", "recap.example.org:70000", "recap .example.org", ".example.org", "recap.example.org.",
                      "recap..example.org", "-recap.example.org", "recap-.example.org", "127.0.0.1", "127.1", "0177.0.0.1",
                      "r\u{0435}cap.example.org", "recap.exa_mple.org", String(repeating: "a", count: 64) + ".org"] {
            XCTAssertNil(RecapServerChoice.normalized(typed), typed)
        }
    }

    func testChoiceIsKeptOnThisDeviceOnlyAndCanBeCleared() throws {
        let items = FakeArchiveSecItems()
        let store = RecapServerChoiceStore(items: items)
        XCTAssertNil(try store.read())
        try store.save("recap.example.org")
        XCTAssertEqual(try store.read(), "recap.example.org")
        try store.save("other.example.org")
        XCTAssertEqual(try store.read(), "other.example.org")
        try store.save(nil)
        XCTAssertNil(try store.read())
    }

    func testHealthMustAnswerAsRecap() async {
        let http = FakeAccountHTTP()
        http.responses = [(200, #"{"ok":true}"#), (200, "<html>hi</html>"), (503, #"{"error":"disk-low"}"#), (200, #"{"ok":false}"#)]
        let check = RecapServerCheck(http: http)
        let first = await check.answers(host: "recap.example.org:8443")
        XCTAssertTrue(first)
        XCTAssertEqual(http.requests.first?.url?.absoluteString, "https://recap.example.org:8443/v1/health")
        XCTAssertEqual(http.requests.first?.httpMethod, "GET")
        XCTAssertNil(http.requests.first?.value(forHTTPHeaderField: "Authorization"))
        for _ in 0..<3 {
            let answered = await check.answers(host: "recap.example.org")
            XCTAssertFalse(answered)
        }
    }

    @MainActor func testChoosingRefusesBadAddressesSilentServersAndSignedInAccounts() async throws {
        let f = try AccountTests.Fixture()
        let none = FakeAccountHTTP()
        let bad = await f.model.chooseServer("http://recap.example.org", check: RecapServerCheck(http: none))
        XCTAssertEqual(bad, .notAnAddress)
        XCTAssertTrue(none.requests.isEmpty)

        let silent = FakeAccountHTTP(); silent.responses = [(404, "")]
        let unanswered = await f.model.chooseServer("recap.example.org", check: RecapServerCheck(http: silent))
        XCTAssertEqual(unanswered, .noAnswer)
        XCTAssertNil(f.model.serverHost)

        let signedIn = try AccountTests.Fixture(session: AccountSession(token: "fixture-saved", accountID: "fixture-account",
                                                                       appleUser: "fixture-sub", created: false))
        let untouched = FakeAccountHTTP()
        let refused = await signedIn.model.chooseServer("recap.example.org", check: RecapServerCheck(http: untouched))
        XCTAssertEqual(refused, .signedIn)
        XCTAssertTrue(untouched.requests.isEmpty)
        XCTAssertNil(signedIn.model.serverHost)
        XCTAssertNil(RecapServerChoice.host)
    }

    func testPasskeysStayOnTheBuildsDomain() {
        XCTAssertEqual(PasskeyAuthorization.relyingParty, AccountConfiguration.bundledServerURL.host())
    }
}

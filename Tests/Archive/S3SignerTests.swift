import XCTest
#if !R2_PROBE_TEST
@testable import Recap
#endif

final class S3SignerTests: XCTestCase {
    private let credentials = S3Signer.Credentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
    private var date: Date { ISO8601DateFormatter().date(from: "2015-08-30T12:36:00Z")! }
    private var endpoint: URL { URL(string: "https://example.amazonaws.com")! }
    private var signer: S3Signer { S3Signer(credentials: credentials, region: "us-east-1", service: "service") }
    private func signature(_ request: URLRequest) -> String { request.value(forHTTPHeaderField: "Authorization")!.components(separatedBy: "Signature=")[1] }

    // Published AWS known answers, not values computed by the implementation.
    // awslabs/aws-c-auth bdb7cef99d8bd1ad3c189b1400140a7787e47105,
    // tests/aws-signing-test-suite/v4. Exact source files under tools/r2-probe/Fixtures.
    func testAWSVanillaVector() throws {
        let request = try signer.sign(method: "GET", endpoint: endpoint, path: "/", date: date, includeContentSHA256: false)
        XCTAssertEqual(signature(request), "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-amz-date"), "20150830T123600Z")
    }
    func testAWSHeaderTrimVector() throws {
        let request = try signer.sign(method: "GET", endpoint: endpoint, path: "/", headers: ["My-Header1": " value1 ", "My-Header2": " \"a   b   c\"  "], date: date, includeContentSHA256: false)
        XCTAssertEqual(signature(request), "acc3ed3afb60bb290fc8d2dd0098b9911fcaa05412b367055dee359757a9c736")
        XCTAssertEqual(request.value(forHTTPHeaderField: "my-header2"), "\"a b c\"")
    }
    func testAWSQueryOrderVector() throws {
        let request = try signer.sign(method: "GET", endpoint: endpoint, path: "/", query: [("Param2", "value2"), ("Param1", "value1")], date: date, includeContentSHA256: false)
        XCTAssertEqual(signature(request), "b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500")
    }
    func testAWSNonemptyBodyVector() throws {
        let body = Data("Param1=value1".utf8)
        let request = try signer.sign(method: "POST", endpoint: endpoint, path: "/", headers: ["Content-Type": "application/x-www-form-urlencoded", "Content-Length": "13"], body: body, date: date)
        XCTAssertEqual(signature(request), "d3875051da38690788ef43de4db0d8f280229d82040bfac253562e56c3f20e0b")
        XCTAssertEqual(request.httpBody, body)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-amz-content-sha256"), "9095672bbd1f56dfc5b65f3e153adc8731a4a654192329106275f4c7b24d0b6e")
    }
    func testS3PathPreservesSlashesDotsPercentAndUTF8() throws {
        let request = try signer.sign(method: "PUT", endpoint: endpoint, path: "/bucket/a//./../%é 😀+?", date: date)
        XCTAssertEqual(request.url?.absoluteString, "https://example.amazonaws.com/bucket/a//./../%25%C3%A9%20%F0%9F%98%80%2B%3F")
        let normalized = try signer.sign(method: "PUT", endpoint: endpoint, path: "/bucket/%é 😀+?", date: date)
        XCTAssertNotEqual(signature(request), signature(normalized))
    }
    func testRepeatedQuerySortsAfterEncodingAndKeepsEmptyValues() throws {
        let request = try signer.sign(method: "GET", endpoint: endpoint, path: "/", query: [("z", ""), ("a", "z"), ("a", "+"), ("a", " "), ("é", "/"), ("a", "+")], date: date)
        XCTAssertEqual(request.url?.query, "%C3%A9=%2F&a=%20&a=%2B&a=%2B&a=z&z=")
        let reordered = try signer.sign(method: "GET", endpoint: endpoint, path: "/", query: [("a", "+"), ("é", "/"), ("a", "z"), ("z", ""), ("a", " "), ("a", "+")], date: date)
        XCTAssertEqual(signature(request), signature(reordered))
    }
    func testCanonicalHeaderWhitespaceAndSignedPayload() throws {
        let request = try signer.sign(method: "PUT", endpoint: endpoint, path: "/a", headers: ["Content-MD5": "  abc\t \tdef  ", "If-None-Match": "*"], body: Data("abc".utf8), date: date)
        XCTAssertEqual(request.value(forHTTPHeaderField: "content-md5"), "abc def")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-amz-content-sha256"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")!.contains("SignedHeaders=content-md5;host;if-none-match;x-amz-content-sha256;x-amz-date"))
        let different = try signer.sign(method: "PUT", endpoint: endpoint, path: "/a", headers: ["Content-MD5": "abc def", "If-None-Match": "*"], body: Data("abd".utf8), date: date)
        XCTAssertNotEqual(signature(request), signature(different))
    }
    func testDateIsInjectedAndDefaultPortHasMatchingAuthority() throws {
        let regular = try signer.sign(method: "GET", endpoint: endpoint, path: "/", date: date)
        let port = try signer.sign(method: "GET", endpoint: URL(string: "https://example.amazonaws.com:443")!, path: "/", date: date)
        XCTAssertEqual(port.url, regular.url)
        XCTAssertEqual(signature(port), signature(regular))
        XCTAssertEqual(port.value(forHTTPHeaderField: "host"), "example.amazonaws.com")
        let next = try signer.sign(method: "GET", endpoint: endpoint, path: "/", date: date.addingTimeInterval(1))
        XCTAssertEqual(next.value(forHTTPHeaderField: "x-amz-date"), "20150830T123601Z")
        XCTAssertNotEqual(signature(next), signature(regular))
    }
    func testRejectsAmbiguousInputsAndHeaderInjection() throws {
        for url in ["http://example.com", "https://u:p@example.com", "https://example.com/prefix", "https://example.com?q=x", "https://example.com#x", "https://example.com:444"] {
            XCTAssertThrowsError(try signer.sign(method: "GET", endpoint: URL(string: url)!, path: "/", date: date))
        }
        for headers in [["Bad Name": "x"], ["X-Value": "x\r\nAuthorization: no"], ["Host": "evil"], ["authorization": "x"], ["x-amz-date": "x"], ["X-Test": "a", "x-test": "b"], ["Content-Length": "20"]] {
            XCTAssertThrowsError(try signer.sign(method: "PUT", endpoint: endpoint, path: "/", headers: headers, date: date))
        }
        XCTAssertThrowsError(try signer.sign(method: "GET\nPUT", endpoint: endpoint, path: "/", date: date))
        XCTAssertThrowsError(try signer.sign(method: "GET", endpoint: endpoint, path: "/", date: date, payloadSHA256: "UNSIGNED-PAYLOAD"))
        XCTAssertThrowsError(try S3Signer(credentials: .init(accessKeyID: "BAD\nKEY", secretAccessKey: "fake")).sign(method: "GET", endpoint: endpoint, path: "/"))
        XCTAssertEqual(String(reflecting: credentials), "S3 credentials (redacted)")
    }

    func testCredentialAndSignerReflectionNeverExposeSecrets() {
        let sentinel = "REFLECTION-SENTINEL-PRIVATE-KEY"
        let credentials = S3Signer.Credentials(accessKeyID: "REFLECTION-ID", secretAccessKey: sentinel)
        let signer = S3Signer(credentials: credentials)
        func containsSecret(_ value: Any, depth: Int = 0) -> Bool {
            if let text = value as? String { return text.contains(sentinel) }
            guard depth < 16 else { return false }
            return Mirror(reflecting: value).children.contains { containsSecret($0.value, depth: depth + 1) }
        }
        XCTAssertFalse(containsSecret(credentials), "Credential reflection must redact private values")
        XCTAssertFalse(containsSecret(signer), "Signer reflection must redact private values")
        var credentialDump = "", signerDump = ""
        dump(credentials, to: &credentialDump)
        dump(signer, to: &signerDump)
        XCTAssertFalse(credentialDump.contains(sentinel), "Credential dump must redact private values")
        XCTAssertFalse(signerDump.contains(sentinel), "Signer dump must redact private values")
    }

    #if R2_PROBE_TEST
    static let allTests = [
        ("testCredentialAndSignerReflectionNeverExposeSecrets", testCredentialAndSignerReflectionNeverExposeSecrets),
        ("testAWSVanillaVector", testAWSVanillaVector),
        ("testAWSHeaderTrimVector", testAWSHeaderTrimVector),
        ("testAWSQueryOrderVector", testAWSQueryOrderVector),
        ("testAWSNonemptyBodyVector", testAWSNonemptyBodyVector),
        ("testS3PathPreservesSlashesDotsPercentAndUTF8", testS3PathPreservesSlashesDotsPercentAndUTF8),
        ("testRepeatedQuerySortsAfterEncodingAndKeepsEmptyValues", testRepeatedQuerySortsAfterEncodingAndKeepsEmptyValues),
        ("testCanonicalHeaderWhitespaceAndSignedPayload", testCanonicalHeaderWhitespaceAndSignedPayload),
        ("testDateIsInjectedAndDefaultPortHasMatchingAuthority", testDateIsInjectedAndDefaultPortHasMatchingAuthority),
        ("testRejectsAmbiguousInputsAndHeaderInjection", testRejectsAmbiguousInputsAndHeaderInjection)
    ]
    #endif
}

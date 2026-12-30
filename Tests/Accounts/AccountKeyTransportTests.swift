import XCTest
@testable import Recap

final class AccountKeyWireHTTP: AccountHTTPTransport {
    var requests: [URLRequest] = []
    var replies: [(Int,Data,[String:String])] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let next = replies.removeFirst()
        return (next.1, HTTPURLResponse(url:request.url!,statusCode:next.0,httpVersion:nil,headerFields:next.2)!)
    }
}
final class AccountKeyTransportTests: XCTestCase {
    let id = String(repeating:"b",count:32)
    func testRegistryAndRegistrationMatchPythonWireExactly() async throws {
        let http = AccountKeyWireHTTP(), base = URL(string:"https://example.invalid")!
        let transport = RecapAccountTransport(baseURL:base,http:http)
        http.replies = [(200,Data("{\"keys\":[{\"keyId\":\"\(id)\",\"ordinal\":1,\"registeredAt\":123,\"anchored\":true,\"superseded\":false}],\"current\":\"\(id)\",\"links\":[],\"objects\":[{\"keyId\":\"\(id)\",\"count\":1}]}".utf8),[:]),
            (200,Data("{\"result\":\"adopted\",\"keyId\":\"\(id)\",\"ordinal\":1}".utf8),[:]),
            (200,Data("{\"result\":\"adopted\",\"keyId\":\"\(id)\",\"ordinal\":1}".utf8),[:])]
        let registry = try await transport.registry(token:"fixture-token"); XCTAssertEqual(registry.current,id); XCTAssertEqual(registry.objects[0].count,1)
        _ = try await transport.register(.init(keyId:id,supersedes:nil,held:nil,ordinal:nil),token:"fixture-token")
        _ = try await transport.register(.init(keyId:id,supersedes:nil,held:true,ordinal:1),token:"fixture-token")
        XCTAssertEqual(http.requests.map(\.httpMethod),["GET","POST","POST"])
        for request in http.requests { XCTAssertEqual(request.url?.path,"/v1/me/keys"); XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fixture-token") }
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(http.requests[1].httpBody)) as? [String:Any])
        XCTAssertEqual(Set(first.keys),["keyId"]); XCTAssertEqual(first["keyId"] as? String,id)
        let held = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(http.requests[2].httpBody)) as? [String:Any])
        XCTAssertEqual(Set(held.keys),["keyId","held","ordinal"]); XCTAssertEqual(held["held"] as? Bool,true); XCTAssertEqual(held["ordinal"] as? Int,1)
    }
    func testMetaPut412RequiresExactDigestAndLengthHEAD() async throws {
        let http = AccountKeyWireHTTP(), transport = RecapAccountTransport(baseURL:URL(string:"https://example.invalid")!,http:http)
        let bytes = Data("fixture-profile".utf8)
        http.replies = [(412,Data(),[:]),(200,Data(),["X-Recap-SHA256":RecapAccountTransport.metaDigest(bytes),"Content-Length":String(bytes.count)])]
        try await MetaWriter(transport:transport).write(bytes,objectKey:"meta/profile.rcp",keyID:id,token:"fixture-token")
        let put = http.requests[0]
        XCTAssertEqual(put.httpMethod,"PUT"); XCTAssertEqual(put.url?.path,"/v1/objects/meta/profile.rcp")
        XCTAssertEqual(put.httpBody,bytes); XCTAssertEqual(put.value(forHTTPHeaderField:"If-None-Match"),"*")
        XCTAssertEqual(put.value(forHTTPHeaderField:"X-Recap-Key-Id"),id)
        XCTAssertEqual(put.value(forHTTPHeaderField:"X-Recap-SHA256"),RecapAccountTransport.metaDigest(bytes))
        XCTAssertEqual(put.value(forHTTPHeaderField:"Content-Length"),String(bytes.count)); XCTAssertEqual(http.requests[1].httpMethod,"HEAD")
        http.replies = [(412,Data(),[:]),(200,Data(),["X-Recap-SHA256":String(repeating:"0",count:64),"Content-Length":String(bytes.count)])]
        do { try await MetaWriter(transport:transport).write(bytes,objectKey:"meta/profile.rcp",keyID:id,token:"fixture-token"); XCTFail("Mismatch must stop") }
        catch { XCTAssertEqual(error as? AccountKeyServerError,.metaMismatch) }
    }
    func test404ConflictSupersededAndUnknownRemainDistinct() async throws {
        let http = AccountKeyWireHTTP(), transport = RecapAccountTransport(baseURL:URL(string:"https://example.invalid")!,http:http)
        http.replies = [(404,Data(),[:])]
        let missing = try await transport.getMeta("meta/profile.rcp",token:"fixture-token"); XCTAssertNil(missing)
        for reason in ["conflict","key-superseded","unknown-key","not-writer"] {
            http.replies = [(409,Data("{\"error\":\"\(reason)\"}".utf8),[:])]
            do { _ = try await transport.register(.init(keyId:id,supersedes:nil,held:nil,ordinal:nil),token:"fixture-token"); XCTFail("Must refuse") }
            catch { XCTAssertEqual(error as? AccountKeyServerError,.refused(reason)) }
        }
    }
}

import XCTest
import CryptoKit
import ZIPFoundation
import iOSMcuManagerLibrary
@testable import Recap

final class FirmwareCatalogTests: XCTestCase {
    static var fixtureFolder: URL { RepoFile.url("Tests/Fixtures/Firmware") }
    private func json(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> FirmwareCatalog.ReleaseJSON {
        let data = try Data(contentsOf: Self.fixtureFolder.appendingPathComponent("release-3.0.21.json"))
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]); change(&value)
        return try JSONDecoder().decode(FirmwareCatalog.ReleaseJSON.self, from: JSONSerialization.data(withJSONObject: value))
    }
    private func release() throws -> FirmwareRelease { try XCTUnwrap(FirmwareCatalog.publicRelease(json(), installed: FirmwareVersion("3.0.19")!)) }
    func testPublicFixtureMatchesDigestAndBothSignedImages() throws {
        let release = try release()
        XCTAssertEqual(release.version.description, "3.0.21")
        let zip = Self.fixtureFolder.appendingPathComponent("3.0.21.zip")
        try FirmwareCatalog.validate(Data(contentsOf: zip), release: release)
        let package = try McuMgrPackage(from: zip)
        XCTAssertEqual(package.images.count, 2)
        XCTAssertEqual(Set(package.images.map(\.image)), [0, 1])
    }
    func testAlreadyCurrentDoesNotOfferReinstall() throws {
        XCTAssertNil(FirmwareCatalog.publicRelease(try json(), installed: FirmwareVersion("3.0.21")!))
        XCTAssertNil(FirmwareCatalog.publicRelease(try json(), installed: FirmwareVersion("3.0.24")!))
    }
    func testPublicFilterRejectsBlockedRolloutAudiencesAndLegacyDFU() throws {
        for line in ["blocked:true", "blocked:garbage", "rollout_percent:0", "rollout_percent:50", "rollout_percent:nope", "allow_uid_sha256:abc", "channels:[]", "allow_emails:[]", "deny_uids:[]"] {
            let value = try json { $0["body"] = ($0["body"] as! String).replacingOccurrences(of: "KEY_VALUE_END", with: line + "\nKEY_VALUE_END") }
            XCTAssertNil(FirmwareCatalog.publicRelease(value, installed: FirmwareVersion("3.0.19")!), line)
        }
        for key in ["draft", "prerelease"] {
            XCTAssertNil(FirmwareCatalog.publicRelease(try json { $0[key] = true }, installed: FirmwareVersion("3.0.19")!))
        }
        for pair in [("is_legacy_secure_dfu:False", "is_legacy_secure_dfu:True"), ("minimum_firmware_required:3.0.6", "minimum_firmware_required:3.0.20"), ("release_firmware_version:3.0.21", "release_firmware_version:3.0.24")] {
            XCTAssertNil(FirmwareCatalog.publicRelease(try json { $0["body"] = ($0["body"] as! String).replacingOccurrences(of: pair.0, with: pair.1) }, installed: FirmwareVersion("3.0.19")!))
        }
    }
    func testMissingOrBadDigestAndDuplicateMetadataRejected() throws {
        for digest: Any in [NSNull(), "sha256:no", "md5:" + String(repeating: "a", count: 64)] {
            let value = try json { j in var assets = j["assets"] as! [[String: Any]]; assets[0]["digest"] = digest; j["assets"] = assets }
            XCTAssertNil(FirmwareCatalog.publicRelease(value, installed: FirmwareVersion("3.0.19")!))
        }
        XCTAssertNil(FirmwareCatalog.metadata("KEY_VALUE_START\nblocked:false\nblocked:true\nKEY_VALUE_END"))
    }
    func testNumericVersionsRejectAmbiguityAndSortNumerically() {
        XCTAssertLessThan(FirmwareVersion("3.0.9")!, FirmwareVersion("3.0.21")!)
        for v in ["3.0", "3.0.21-beta", "3.0.-1", "3..21", "３.0.21", "3.0.21.0"] { XCTAssertNil(FirmwareVersion(v)) }
    }
    func testTamperingAndWrongHeaderVersionRejected() throws {
        var bytes = try Data(contentsOf: Self.fixtureFolder.appendingPathComponent("3.0.21.zip"))
        bytes[40] ^= 1
        XCTAssertThrowsError(try FirmwareCatalog.validate(bytes, release: release()))
        // A valid signed-header zero is accepted for the historical public release only.
        let good = try Data(contentsOf: Self.fixtureFolder.appendingPathComponent("3.0.21.zip"))
        let original = try release()
        XCTAssertThrowsError(try FirmwareCatalog.validate(good, release: FirmwareRelease(version: FirmwareVersion("3.0.24")!, url: original.url, sha256: original.sha256, notes: "")))
    }
    func testTagsLookupFindsNewestPublicAndCacheIsReverified() async throws {
        let http = FakeFirmwareHTTP()
        let r = try release()
        http.tags = Data("[{\"ref\":\"refs/tags/Omi_CV1_v3.0.24\"},{\"ref\":\"refs/tags/Omi_CV1_v3.0.21\"}]".utf8)
        let good = try Data(contentsOf: Self.fixtureFolder.appendingPathComponent("release-3.0.21.json"))
        var blocked = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        blocked["tag_name"] = "Omi_CV1_v3.0.24"; blocked["body"] = "KEY_VALUE_START\nrelease_firmware_version:3.0.24\nblocked:true\nKEY_VALUE_END"
        http.releases["Omi_CV1_v3.0.24"] = try JSONSerialization.data(withJSONObject: blocked)
        http.releases["Omi_CV1_v3.0.21"] = good
        http.zip = try Data(contentsOf: Self.fixtureFolder.appendingPathComponent("3.0.21.zip"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = FirmwareCatalog(http: http, cache: folder)
        let latest = try await source.latest(installed: FirmwareVersion("3.0.19")!)
        XCTAssertEqual(latest, r)
        let path = try await source.download(r) { _ in }
        _ = try await source.download(r) { _ in }; XCTAssertEqual(http.downloads, 1)
        try Data("corrupt".utf8).write(to: path)
        _ = try await source.download(r) { _ in }; XCTAssertEqual(http.downloads, 2)
        let current = try await source.latest(installed: FirmwareVersion("3.0.21")!)
        XCTAssertNil(current)
    }
    func testNetworkErrorIsNotUpToDate() async {
        let http = FakeFirmwareHTTP(); http.failure = true
        do { _ = try await FirmwareCatalog(http: http).latest(installed: FirmwareVersion("3.0.21")!); XCTFail("Must report error") }
        catch { XCTAssertEqual(error as? FirmwareProblem, .source) }
    }
}

final class FakeFirmwareHTTP: FirmwareHTTP {
    var tags = Data("[]".utf8), releases: [String: Data] = [:], zip = Data(), downloads = 0, failure = false
    func data(from url: URL) async throws -> Data {
        if failure { throw URLError(.notConnectedToInternet) }
        if url.path.contains("matching-refs") { return tags }
        return releases[url.lastPathComponent] ?? Data()
    }
    func download(from url: URL, progress: @escaping (Double) -> Void) async throws -> Data {
        downloads += 1; if failure { throw URLError(.notConnectedToInternet) }; progress(0.5); progress(1); return zip
    }
}

import Foundation
import GRDB
@testable import Recap
import XCTest

final class HostedCloudTests: XCTestCase {
    private let info: [String: Any] = [
        "RecapHostedURL": "https://cloud.example.com",
        "RecapHostedProcessingDisclosure": "Synthetic disclosure for this test.",
        "RecapSignInWithApple": true
    ]

    func testHostedWireUsesPublishedInputSizingAndOmitsClientReasoningEffort() throws {
        let schema = try JSONDecoder().decode(ProviderJSON.self, from: Data(RollupContract.weekSchema.utf8))
        let request = StructuredRequest(model: "fixture-model", system: "Fixture system prompt.", input: "Fixture user transcript.",
                                        schemaName: "fixture_schema", schema: schema, kind: .summary)
        let body = try HostedChatWire.body(for: request, maxOutputTokens: 16_384)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["messages", "max_tokens", "response_format"])
        XCTAssertNil(object["reasoning_effort"], "The relay adds reasoning_effort and rejects it from the client.")
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["system", "user"])
        let contentBytes = messages.reduce(0) { $0 + ((($1["content"] as? String)?.utf8.count) ?? 0) }
        let formatBytes = try HostedChatWire.encodedByteCount(XCTUnwrap(object["response_format"]))
        let expected = 256 + 16 * messages.count + (contentBytes + formatBytes + 2) / 3
        XCTAssertEqual(try HostedChatWire.inputTokenEstimate(system: request.system, input: request.input,
                                                             schemaName: request.schemaName, schema: schema), expected)
        XCTAssertEqual(try HostedChatWire.framingTokens(system: request.system, schemaName: request.schemaName, schema: schema),
                       256 + 16 * messages.count + (request.system.utf8.count + formatBytes + 2) / 3)
    }

    func testOrdinaryBuildHasNoHostedConfiguration() {
        XCTAssertNil(HostedCloudConfiguration(info: [:]))
        var bad = info
        bad["RecapHostedURL"] = "https://user@cloud.example.com/path"
        XCTAssertNil(HostedCloudConfiguration(info: bad))
    }

    func testNoApprovedDisclosureKeepsEnrollmentOff() {
        var missing = info
        missing["RecapHostedProcessingDisclosure"] = "   "
        XCTAssertNil(HostedCloudConfiguration(info: missing))
    }

    func testInvitationCodePreservesCaseAndRejectsWhitespaceWithinTheCode() {
        XCTAssertEqual(HostedCloudConfiguration.invitationCode("  TeSt-123\n"), "TeSt-123")
        XCTAssertNil(HostedCloudConfiguration.invitationCode("first second"))
        XCTAssertNil(HostedCloudConfiguration.invitationCode("   "))
    }

    func testAChosenServerSavedSessionOrUnrestoredProfilePreventsJoining() {
        XCTAssertTrue(HostedCloudEligibility.mayJoin(server: .build, hasSession: false, hasProfile: false))
        XCTAssertFalse(HostedCloudEligibility.mayJoin(server: .chosen("my.example.com"), hasSession: false, hasProfile: false))
        XCTAssertFalse(HostedCloudEligibility.mayJoin(server: .build, hasSession: true, hasProfile: false))
        XCTAssertFalse(HostedCloudEligibility.mayJoin(server: .build, hasSession: false, hasProfile: true))
        XCTAssertFalse(HostedCloudEligibility.mayJoin(server: .unreadable, hasSession: false, hasProfile: false))
    }

    func testMembershipDoesNotAuthorizeOlderPrivateOrOnDeviceOnlyWork() throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let member = membership(configuration)
        XCTAssertEqual(member.authorizedSession(configuration: configuration, startedAt: 1001,
                                                isPrivate: false, onDeviceOnly: false)?.accountID, "fixture-account")
        XCTAssertNil(member.authorizedSession(configuration: configuration, startedAt: 1000, isPrivate: false, onDeviceOnly: false))
        XCTAssertNil(member.authorizedSession(configuration: configuration, startedAt: 1001, isPrivate: true, onDeviceOnly: false))
        XCTAssertNil(member.authorizedSession(configuration: configuration, startedAt: 1001, isPrivate: false, onDeviceOnly: true))
        XCTAssertNil(member.authorizedSession(configuration: nil, startedAt: 1001, isPrivate: false, onDeviceOnly: false))
        var moved = info
        moved["RecapHostedURL"] = "https://different.example.com"
        let differentHost = try XCTUnwrap(HostedCloudConfiguration(info: moved))
        XCTAssertNil(member.authorizedSession(configuration: differentHost, startedAt: 1001, isPrivate: false, onDeviceOnly: false))
    }

    func testLeavingSurvivesRestartAndDoesNotRemoveUnrelatedCredentials() throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let items = FakeArchiveSecItems()
        let hosted = HostedCloudMembershipStore(items: items)
        let unrelated = AccountSessionStore(items: items)
        let serverSession = AccountSession(token: "fixture-personal-token", accountID: "fixture-personal", appleUser: "", created: true)
        try unrelated.save(serverSession)
        try hosted.save(membership(configuration))
        try hosted.leave()

        let reopened = try XCTUnwrap(HostedCloudMembershipStore(items: items).read())
        XCTAssertFalse(reopened.active)
        XCTAssertEqual(reopened.session.accountID, "fixture-account", "Keep the separate account available for explicit deletion.")
        XCTAssertNil(reopened.authorizedSession(configuration: configuration, startedAt: 1001,
                                                isPrivate: false, onDeviceOnly: false))
        XCTAssertEqual(try unrelated.read(), serverSession)
    }

    func testJoiningAndLeavingKeepThePhoneOnlyLibraryAndKeys() throws {
        let configuration = try XCTUnwrap(HostedCloudConfiguration(info: info))
        let items = FakeArchiveSecItems()
        let keys = KeyStore(secItems: items)
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        try database.queue.write { database in
            try database.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,1,2,'1970-01-01','closed')")
        }
        try keys.save("fixture-personal-key", for: .openrouter)
        settings.set(true, forKey: "processing.onDeviceOnly")
        let store = HostedCloudMembershipStore(items: items)
        try store.save(membership(configuration))
        try store.leave()
        XCTAssertEqual(try keys.read(for: .openrouter), "fixture-personal-key")
        XCTAssertTrue(settings.bool(forKey: "processing.onDeviceOnly"))
        let ids = try database.queue.read { try Int.fetchAll($0, sql: "SELECT id FROM conversation") }
        XCTAssertEqual(ids, [41])
    }

    private func membership(_ configuration: HostedCloudConfiguration) -> HostedCloudMembership {
        HostedCloudMembership(origin: configuration.origin,
                              session: AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "", created: true),
                              joinedAt: 1000, active: true)
    }
}

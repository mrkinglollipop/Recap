import Foundation
import Dispatch
@testable import Recap
import XCTest

final class HostedCloudUsageTests: XCTestCase {
    func testHostedAudioWaitExplainsTheRecordingLimitWithoutInventingAReset() throws {
        let notice = try XCTUnwrap(HostedCloudUsageNotice.make(from: .init(reason: "hosted-audio-too-long", resetAt: nil)))
        XCTAssertTrue(notice.title.contains("too long"))
        XCTAssertEqual(notice.detail, "Recording continues. Audio stays on this iPhone.")
        let quota = try XCTUnwrap(HostedCloudUsageNotice.make(from: .init(reason: "hosted-pause:quota-exceeded", resetAt: 1_800_000_000_000)))
        XCTAssertTrue(quota.detail.hasPrefix("Resets "))
        XCTAssertTrue(quota.detail.hasSuffix(notice.detail))
    }

    func testAudioRemainingShowsHoursAndMinutesWithoutRoundingAwaySmallUse() throws {
        XCTAssertEqual(HostedCloudUsageWords.units(60 * 3_600_000 - 3_000, for: .audio), "59 h 59 min")
        XCTAssertEqual(HostedCloudUsageWords.units(59 * 3_600_000 + 59 * 60_000, for: .audio), "59 h 59 min")
        XCTAssertEqual(HostedCloudUsageWords.units(60 * 3_600_000, for: .audio), "60 h")
        XCTAssertEqual(HostedCloudUsageWords.units(60 * 3_600_000 - 3_000, for: .audio, abbreviated: false), "59 hours 59 minutes")
        XCTAssertEqual(HostedCloudUsageWords.units(3_600_000, for: .audio, abbreviated: false), "1 hour")
        XCTAssertEqual(HostedCloudUsageWords.units(29 * 3_600_000, for: .audio, abbreviated: false), "29 hours")
        XCTAssertEqual(HostedCloudUsageWords.units(90_000, for: .audio), "1 min")
        XCTAssertEqual(HostedCloudUsageWords.units(30_000, for: .audio), "<1 min")
        XCTAssertEqual(HostedCloudUsageWords.units(0, for: .audio), "0 h")
        let usage = try JSONDecoder().decode(HostedCloudUsage.self, from: Data("""
            {"features":["audio","recap","ask","summary"],"stop_reason":null,"request_limits":{},
            "audio":{"used":180000003,"reserved":0,"limit":216000000,"reset_at_ms":null},
            "recap":{"used":0,"reserved":0,"limit":300,"reset_at_ms":null},
            "ask":{"used":0,"reserved":0,"limit":300,"reset_at_ms":null},
            "summary":{"used":0,"reserved":0,"limit":400,"reset_at_ms":null}}
            """.utf8))
        XCTAssertEqual(HostedCloudUsageNotice.make(from: usage)?.title, "9 hours 59 minutes of Cloud transcription left")
    }

    func testReservationsCountAndOneLimitDoesNotPauseTheOthers() throws {
        let usage = try fixture()
        XCTAssertEqual(usage.status(for: .audio), .near)
        XCTAssertEqual(usage.status(for: .recap), .paused(resetAt: 1_800_000_000_000))
        XCTAssertEqual(usage.status(for: .ask), .available)
        XCTAssertEqual(usage.status(for: .summary), .paused(resetAt: 1_799_971_200_000))
        XCTAssertEqual(usage.allowance(for: .audio)?.remaining, 21_600_000)
        XCTAssertEqual(usage.requestLimit(for: .ask)?.maxOutputTokens, 16000)
    }

    func testUsageDoesNotInventAFeatureOrAReset() throws {
        let usage = try fixture(features: #"["audio","some_future_feature"]"#)
        XCTAssertEqual(usage.status(for: .ask), .unavailable)
        XCTAssertNil(usage.requestLimit(for: .ask))
        XCTAssertNil(usage.monthlyResetAt)
        XCTAssertEqual(usage.status(for: .audio), .near)
    }

    func testOperatorStopStillExplainsItselfWhenNoFeaturesAreAdvertised() throws {
        let usage = try fixture(features: "[]", stop: #""hosted-disabled""#)
        for feature in HostedCloudFeature.allCases {
            XCTAssertEqual(usage.status(for: feature), .servicePaused)
            XCTAssertNil(usage.requestLimit(for: feature))
        }
        XCTAssertEqual(HostedCloudUsageNotice.make(from: usage)?.title, "Recap Cloud paused")
    }

    func testOperatorPauseAndUnknownFutureStopsFailClosedWithoutChangingUsage() throws {
        for stop in [#""spending-paused""#, #""a-new-stop""#] {
            let usage = try fixture(stop: stop)
            XCTAssertEqual(usage.status(for: .ask), .servicePaused)
            XCTAssertEqual(usage.allowance(for: .ask)?.remaining, 300)
            XCTAssertEqual(usage.status(for: .summary), .servicePaused)
        }
    }

    func testOverLimitAndExtremeValuesDoNotUnderflow() throws {
        let data = Data(#"{"used":9223372036854775807,"reserved":9223372036854775807,"limit":300,"reset_at_ms":null}"#.utf8)
        let allowance = try JSONDecoder().decode(HostedCloudUsage.Allowance.self, from: data)
        XCTAssertEqual(allowance.remaining, 0)
        XCTAssertEqual(allowance.fractionUsed, 1)
    }

    func testNegativeCountsAreNotPresentedAsMoreAllowance() {
        let data = Data(#"{"used":-1,"reserved":0,"limit":300,"reset_at_ms":null}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HostedCloudUsage.Allowance.self, from: data))
    }

    func testUsageReadsOnlyThePinnedEnrolledAccount() async throws {
        let configuration = try hostedConfiguration()
        let http = FakeAccountHTTP()
        http.responses = [(200, fixtureJSON())]
        let usage = try await HostedCloudUsageClient(http: http).read(configuration: configuration,
                                                                      membership: membership(configuration), onDeviceOnly: false)
        XCTAssertEqual(usage.status(for: .recap), .paused(resetAt: 1_800_000_000_000))
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://cloud.example.com/v1/hosted/usage")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
    }

    func testDisabledOnDeviceOnlyAndMismatchedHostDoNotSendUsage() async throws {
        let http = FakeAccountHTTP()
        let config = try hostedConfiguration()
        let client = HostedCloudUsageClient(http: http)
        let member = membership(config)
        let other = try hostedConfiguration(address: "https://different.example.com")
        for (candidate, enrollment, local) in [(nil, member, false), (config, nil, false),
                                               (config, member, true), (other, member, false)] {
            do {
                _ = try await client.read(configuration: candidate, membership: enrollment, onDeviceOnly: local)
                XCTFail("Usage should not have been sent")
            } catch HostedCloudUsageClient.Failure.unavailable {}
        }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testMembershipEndDateDecodesAndTheEndedNoticeUsesPlainWording() throws {
        let before = try JSONDecoder().decode(HostedCloudUsage.self, from: Data(fixtureJSON(ends: "1800000000000").utf8))
        XCTAssertEqual(before.membershipEndsAt, 1_800_000_000_000)
        XCTAssertFalse(before.membershipEnded)
        XCTAssertNil(HostedCloudUsageNotice.make(from: before))

        let ended = try fixture(stop: #""membership-ended""#, ends: "1799000000000")
        XCTAssertTrue(ended.membershipEnded)
        XCTAssertEqual(ended.membershipEndsAt, 1_799_000_000_000)
        for feature in HostedCloudFeature.allCases {
            XCTAssertEqual(ended.status(for: feature), .ended)
        }
        let notice = try XCTUnwrap(HostedCloudUsageNotice.make(from: ended))
        XCTAssertEqual(notice.title, "Your free month of Recap Cloud has ended")
        XCTAssertEqual(notice.detail,
                       "Your conversations are on this iPhone. Recordings stay on the test server until you delete them.")
        XCTAssertEqual(HostedCloudUsageNotice.make(from: .init(reason: "hosted-pause:membership-ended", resetAt: nil)),
                       .membershipEnded)
    }

    func testMembershipEndsExactlyAtItsInstantAndOfferedFeaturesGateNewWork() throws {
        let configuration = try hostedConfiguration()
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "", created: true)
        let timed = HostedCloudMembership(origin: configuration.origin, session: session, joinedAt: 1_000, active: true,
                                          endsAt: 5_000)
        XCTAssertFalse(timed.ended(at: 4_999))
        XCTAssertTrue(timed.ended(at: 5_000))
        XCTAssertTrue(timed.ended(at: 5_001))
        XCTAssertTrue(timed.offers(.recap, at: 4_999), "An older server that sends no offers keeps its previous routing.")
        XCTAssertFalse(timed.offers(.recap, at: 5_000))

        let known = HostedCloudMembership(origin: configuration.origin, session: session, joinedAt: 1_000, active: true,
                                          offeredFeatures: ["audio", "recap"])
        XCTAssertTrue(known.offers(.recap, at: 2_000))
        XCTAssertTrue(known.offers(.audio, at: 2_000))
        XCTAssertFalse(known.offers(.ask, at: 2_000))
        XCTAssertFalse(known.offers(.summary, at: 2_000))
        var left = known
        left.active = false
        XCTAssertFalse(left.offers(.recap, at: 2_000))
    }

    func testUsageRefreshRecordsTheEndInstantAndOffersOnTheMembership() throws {
        let configuration = try hostedConfiguration()
        let items = FakeArchiveSecItems()
        let store = HostedCloudMembershipStore(items: items)
        try store.save(membership(configuration))
        let scheduled = try fixture(ends: "1800000000000")
        let recorded = try XCTUnwrap(store.record(scheduled, origin: configuration.origin,
                                                  accountID: "fixture-account", now: 1_000))
        XCTAssertEqual(recorded.endsAt, 1_800_000_000_000)
        XCTAssertEqual(try store.read()?.endsAt, 1_800_000_000_000)
        XCTAssertEqual(recorded.offeredFeatures, Set(["audio", "recap", "ask", "summary"]))
        XCTAssertFalse(try XCTUnwrap(try store.read()).ended(at: 1_799_999_999_999))

        // The server's ended reply wins over a local clock that still reads before the stored end instant.
        let ended = try fixture(stop: #""membership-ended""#, ends: "1800000000000")
        let marked = try XCTUnwrap(store.record(ended, origin: configuration.origin,
                                                accountID: "fixture-account", now: 2_000))
        XCTAssertEqual(marked.endsAt, 2_000)
        XCTAssertTrue(try XCTUnwrap(try store.read()).ended(at: 2_000))

        // A server with no configured end clears a formerly announced end.
        let open = try fixture(features: #"["audio"]"#, ends: nil)
        let cleared = try XCTUnwrap(store.record(open, origin: configuration.origin,
                                                 accountID: "fixture-account", now: 3_000))
        XCTAssertNil(cleared.endsAt)
        XCTAssertEqual(cleared.offeredFeatures, Set(["audio"]))
        XCTAssertFalse(cleared.ended(at: 3_000))
    }

    func testPublicCapabilitiesReaderReturnsOnlyAdvertisedFeaturesWithoutAuthorization() async throws {
        let http = FakeAccountHTTP()
        http.responses = [(200, #"{"features":["audio"],"stop_reason":null}"#)]
        let origin = try XCTUnwrap(URL(string: "https://cloud.example.com"))
        let offers = await HostedCloudOffersClient(http: http).read(origin: origin)
        XCTAssertEqual(offers, Set(["audio"]))
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://cloud.example.com/v1/hosted/capabilities")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        http.responses = [(200, #"{"features":["audio","recap","ask","summary"],"stop_reason":"hosted-disabled"}"#)]
        let stopped = await HostedCloudOffersClient(http: http).read(origin: origin)
        XCTAssertNil(stopped, "A temporary stop is not proof the server stopped offering features")
        http.responses = [(503, "{}")]
        let unavailable = await HostedCloudOffersClient(http: http).read(origin: origin)
        XCTAssertNil(unavailable)
    }

    func testInvitationLimitsOnlyPromiseFeaturesTheServerOffers() {
        let all = HostedInvitationLimits.rows(for: ["audio", "recap", "ask", "summary"])
        XCTAssertEqual(all.map(\.title), ["Transcription", "Recaps", "Ask questions"])
        let transcriptionOnly = HostedInvitationLimits.rows(for: ["audio"])
        XCTAssertEqual(transcriptionOnly.map(\.title), ["Transcription"])
        XCTAssertEqual(transcriptionOnly.map(\.value), ["60 hours"])
        XCTAssertTrue(HostedInvitationLimits.rows(for: []).isEmpty)
        XCTAssertNil(HostedInvitationLimits.rows(for: ["recap", "ask"]).first { $0.title == "Transcription" })
    }

    func testTemporaryStopKeepsTheLastKnownOffersAndStillStoresTheEnd() throws {
        let configuration = try hostedConfiguration()
        let items = FakeArchiveSecItems()
        let store = HostedCloudMembershipStore(items: items)
        try store.save(membership(configuration))
        let known = try fixture(ends: "1800000000000")
        let first = try XCTUnwrap(store.record(known, origin: configuration.origin,
                                               accountID: "fixture-account", now: 1_000))
        XCTAssertEqual(first.offeredFeatures, Set(["audio", "recap", "ask", "summary"]))
        for stop in [#""hosted-disabled""#, #""spending-paused""#, #""membership-ended""#] {
            let stopped = try fixture(features: "[]", stop: stop, ends: "1900000000000")
            let kept = try XCTUnwrap(store.record(stopped, origin: configuration.origin,
                                                  accountID: "fixture-account", now: 2_000))
            XCTAssertEqual(kept.offeredFeatures, Set(["audio", "recap", "ask", "summary"]),
                           "A temporary stop or the end must not erase the last known offers: \(stop)")
            XCTAssertEqual(kept.endsAt, 1_900_000_000_000, "The end date is stored in every case")
        }
        // A first reply that is only a stop leaves offers unknown rather than falsely empty.
        let fresh = HostedCloudMembershipStore(items: FakeArchiveSecItems())
        try fresh.save(membership(configuration))
        let stoppedFirst = try fixture(features: "[]", stop: #""hosted-disabled""#, ends: "1900000000000")
        let unknown = try XCTUnwrap(fresh.record(stoppedFirst, origin: configuration.origin,
                                                 accountID: "fixture-account", now: 3_000))
        XCTAssertNil(unknown.offeredFeatures)
        XCTAssertEqual(unknown.endsAt, 1_900_000_000_000)
        // A reply without a stop is authoritative and may clear offers or the end.
        let open = try fixture(features: #"["audio"]"#, stop: "null", ends: nil)
        let cleared = try XCTUnwrap(store.record(open, origin: configuration.origin,
                                                 accountID: "fixture-account", now: 4_000))
        XCTAssertEqual(cleared.offeredFeatures, Set(["audio"]))
        XCTAssertNil(cleared.endsAt)
    }

    func testCachedFactUpdateDoesNotBringBackActiveAfterLeave() throws {
        let configuration = try hostedConfiguration()
        let items = BlockingItems()
        let store = HostedCloudMembershipStore(items: items)
        try store.save(membership(configuration))
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        items.onUpdate = {
            entered.signal()
            release.wait()
        }
        let usage = try fixture(ends: "1800000000000")
        let recordDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = store.record(usage, origin: configuration.origin, accountID: "fixture-account", now: 1_000)
            recordDone.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let leaveDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? store.leave()
            leaveDone.signal()
        }
        XCTAssertEqual(leaveDone.wait(timeout: .now() + 0.2), .timedOut,
                       "Leave must wait behind the in-progress cached update instead of being overwritten by it")
        release.signal()
        XCTAssertEqual(recordDone.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(leaveDone.wait(timeout: .now() + 2), .success)
        let final = try XCTUnwrap(try store.read())
        XCTAssertFalse(final.active, "A late cached update must not bring back active after Leave")
        XCTAssertEqual(final.endsAt, 1_800_000_000_000)
    }

    func testMarkEndedChecksTheAccountAndOriginAndKeepsOtherFields() throws {
        let configuration = try hostedConfiguration()
        let other = try hostedConfiguration(address: "https://different.example.com")
        let store = HostedCloudMembershipStore(items: FakeArchiveSecItems())
        try store.save(membership(configuration))
        XCTAssertNil(store.markEnded(origin: other.origin, accountID: "fixture-account", at: 5_000))
        XCTAssertNil(store.markEnded(origin: configuration.origin, accountID: "other-account", at: 5_000))
        XCTAssertNil(try store.read()?.endsAt)
        let ended = try XCTUnwrap(store.markEnded(origin: configuration.origin,
                                                  accountID: "fixture-account", at: 5_000))
        XCTAssertEqual(ended.endsAt, 5_000)
        XCTAssertTrue(ended.active)
        XCTAssertNil(ended.offeredFeatures)
        XCTAssertEqual(ended.joinedAt, 1_000)
    }

    func testEndedHomeNoticeIsShownOnlyForSevenDaysAfterTheEnd() {
        let end: Int64 = 1_800_000_000_000
        let day: Int64 = 86_400_000
        XCTAssertTrue(HostedCloudUsageNotice.showsEndedOnHome(endsAt: end, now: end))
        XCTAssertTrue(HostedCloudUsageNotice.showsEndedOnHome(endsAt: end, now: end + 7 * day - 1))
        XCTAssertFalse(HostedCloudUsageNotice.showsEndedOnHome(endsAt: end, now: end + 7 * day))
        XCTAssertFalse(HostedCloudUsageNotice.showsEndedOnHome(endsAt: end, now: end + 30 * day))
        XCTAssertTrue(HostedCloudUsageNotice.showsEndedOnHome(endsAt: nil, now: end + 30 * day))
    }

    @MainActor func testSignedOutUsageShowsSignInAgain() async {
        let model = HostedCloudUsageModel { throw HostedCloudUsageClient.Failure.signedOut }
        await model.refresh()
        XCTAssertEqual(model.state, .signedOut)
    }

    private func hostedConfiguration(address: String = "https://cloud.example.com") throws -> HostedCloudConfiguration {
        try XCTUnwrap(HostedCloudConfiguration(info: ["RecapHostedURL": address, "RecapHostedProcessingDisclosure": "Fixture",
                                                      "RecapSignInWithApple": true]))
    }

    private func membership(_ configuration: HostedCloudConfiguration) -> HostedCloudMembership {
        HostedCloudMembership(origin: configuration.origin,
                              session: AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "", created: true),
                              joinedAt: 1000, active: true)
    }

    private func fixture(features: String = #"["audio","recap","ask","summary"]"#, stop: String = "null", ends: String? = nil) throws -> HostedCloudUsage {
        try JSONDecoder().decode(HostedCloudUsage.self, from: Data(fixtureJSON(features: features, stop: stop, ends: ends).utf8))
    }

    private func fixtureJSON(features: String = #"["audio","recap","ask","summary"]"#, stop: String = "null", ends: String? = nil) -> String {
        let membership = ends.map { ",\"membership_ends_at_ms\":\($0)" } ?? ""
        return """
        {"features":\(features),"stop_reason":\(stop)\(membership),
        "request_limits":{"ask":{"max_body_bytes":16777216,"max_part_bytes":131072,"max_input_tokens":32768,"max_output_tokens":16000,"max_parts":1}},
        "audio":{"used":172800000,"reserved":21600000,"limit":216000000,"reset_at_ms":null},
        "recap":{"used":299,"reserved":1,"limit":300,"reset_at_ms":1800000000000},
        "ask":{"used":0,"reserved":0,"limit":300,"reset_at_ms":1800000000000},
        "summary":{"used":400,"reserved":0,"limit":400,"reset_at_ms":1799971200000}}
        """
    }
}

/// Thread-safe single-item keychain double whose update can be held open to interleave another writer.
private final class BlockingItems: ArchiveSecItemAccess {
    private let lock = NSLock()
    private var data: Data?
    var onUpdate: (() -> Void)?

    func add(_ attributes: [String: Any]) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard data == nil else { return errSecDuplicateItem }
        data = attributes[kSecValueData as String] as? Data
        return errSecSuccess
    }

    func copyMatching(_ query: [String: Any], result: inout CFTypeRef?) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard let data else { result = nil; return errSecItemNotFound }
        result = data as CFTypeRef
        return errSecSuccess
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.lock()
        let hook = onUpdate
        onUpdate = nil
        lock.unlock()
        hook?()
        lock.lock(); defer { lock.unlock() }
        guard data != nil else { return errSecItemNotFound }
        data = attributes[kSecValueData as String] as? Data
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard data != nil else { return errSecItemNotFound }
        data = nil
        return errSecSuccess
    }
}

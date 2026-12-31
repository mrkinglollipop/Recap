import GRDB
import XCTest
@testable import Recap

final class ServerFirstRecapHandoffTests: XCTestCase {
    private let account = "recap-account"

    func testServerPollNeedsOutstandingWorkEvenWithTheSwitchOff() throws {
        let (fixture, job, part) = try fixture()
        let stamp = fixture.now
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: stamp))
        try fixture.write { db in
            XCTAssertFalse(try ServerFirstRecapPolicy.dispatchEnabled(db))
            try db.execute(sql: "INSERT INTO server_first_recap_cancellation VALUES('fixture',?,?)", arguments: [account, stamp + 5_000])
        }
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp), stamp + 5_000)
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: stamp + 5_000))

        _ = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp + 5_000), stamp + 65_000)
        let expired = stamp + ServerFirstRecapHandoff.maximumAge
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: expired))
    }

    func testLiveHandoffPollBacksOffAndOnlyWaitingStatesCanWake() throws {
        let (fixture, job, part) = try fixture()
        _ = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        let stamp = fixture.now, minute: Int64 = 60_000
        let expired = stamp + ServerFirstRecapHandoff.maximumAge
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp), stamp + minute)
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp + 5 * minute), stamp + 10 * minute)
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp + 60 * minute), stamp + 90 * minute)
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: expired - 1), expired)
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: expired))

        for (state, desired, expected) in [
            ("sending", 1, stamp + minute), ("received", 1, stamp + minute),
            ("sending", 0, nil), ("superseded", 0, nil), ("queued", 1, nil), ("done", 1, nil), ("failed", 1, nil)
        ] as [(String, Int, Int64?)] {
            try fixture.write { try $0.execute(sql: "UPDATE job SET state=?, desired=? WHERE id=?", arguments: [state, desired, job.id]) }
            XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp), expected, state)
        }
    }

    func testBatchHandoffPollBacksOffAndStopsWhenExpiredOrSettled() throws {
        let fixture = try QueueFixture()
        let stamp = fixture.now, minute: Int64 = 60_000
        let expired = stamp + ServerFirstRecapHandoff.maximumAge
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO batch_submission(id,name,state,created_at) VALUES(1,'test','creating',?);
                INSERT INTO server_first_recap_batch(submission_id,id,account_id,expires_at,body)
                  VALUES(1,'handoff',?,?,X'')
                """, arguments: [stamp, account, expired])
        }
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp), stamp + minute)
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp + 5 * minute), stamp + 10 * minute)
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: stamp + 60 * minute), stamp + 90 * minute)
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: expired))
        XCTAssertNil(try fixture.database.queue.read { try BatchDeadlines.next($0, now: expired) }, "The legacy batch deadline must not keep an expired create alive")
        try fixture.write { try $0.execute(sql: "UPDATE batch_submission SET state='open'; UPDATE server_first_recap_batch SET saved=1") }
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: stamp), "An applied batch ID needs no handoff poll")
        XCTAssertNotNil(try fixture.database.queue.read { try BatchDeadlines.next($0, now: stamp) }, "The provider batch still needs result polling")
        try fixture.write { try $0.execute(sql: "UPDATE batch_submission SET state='collected'") }
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: stamp), "A saved receipt left for ACK is settled")
    }

    func testRetainedLiveAndBatchFailuresDoNotScheduleAnyWake() throws {
        let (fixture, job, part) = try fixture()
        let stamp = fixture.now
        let entry = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        try fixture.queue.failServerRecap(entry, reason: .writerUnconfirmed, keepHandoff: true)
        try fixture.write { db in
            try db.execute(sql: """
                DELETE FROM rollup_input;
                INSERT INTO batch_submission(id,name,state,error,created_at,reconciled_at) VALUES(1,'test','collected','server_unconfirmed',?,?);
                INSERT INTO server_first_recap_batch(submission_id,id,account_id,expires_at,body)
                  VALUES(1,'retained',?,?,X'')
                """, arguments: [stamp, stamp, account, stamp + ServerFirstRecapHandoff.maximumAge])
        }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_batch"), 1)
        XCTAssertNil(try fixture.queue.nextAttempt(after: stamp))
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: stamp))
        let scheduler = RollupScheduler(queue: fixture.queue, settings: { fixture.settings })
        XCTAssertNil(try scheduler.nextWake(after: stamp))
    }

    func testFirstRecapDiagnosticPathsUseTheReceiptBeforePhoneReasons() throws {
        let fixture = try QueueFixture()
        fixture.settings = .init(provider: "anthropic", model: ProcessingProvider.anthropic.defaultModel, effort: "low")
        let id = try fixture.conversation([("We have a plan", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { db in
            func path(handoff: Bool = false, dispatch: Bool = false, backup: Bool = false) throws -> ServerFirstRecapPolicy.DiagnosticPath? {
                try ServerFirstRecapPolicy.diagnosticPath(db, job: job, hasHandoff: handoff,
                                                          settings: .init(dispatchEnabled: dispatch, openRouterBackup: backup))
            }
            XCTAssertEqual(try path(), .phoneMode)
            XCTAssertEqual(try path(handoff: true), .server)
            XCTAssertEqual(try path(dispatch: true), .phoneOther)
            XCTAssertEqual(try path(dispatch: true, backup: true), .phoneOpenRouterBackup)
            try ServerFirstRecapPolicy.recordPhoneOwnership(db, generation: job.generation)
            XCTAssertEqual(try path(dispatch: true, backup: true), .phoneFallback)
        }
    }

    func testFirstRecapDiagnosticKeychainProbeRunsBeforeTheWrite() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("We have a plan", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let prepared = try fixture.prepare(job)
        XCTAssertEqual(try fixture.respond(prepared, extraction(items: [])), .received)
        try fixture.write { db in
            try AccountSettings.set(db, value: ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey)
            try AccountSettings.set(db, value: true, forKey: ClaudeAccounts.fallbackKey)
        }
        fixture.testPilot.value = .on
        var reads = 0
        let database = fixture.database
        fixture.queue.readFirstRecapDiagnosticBackupKey = {
            reads += 1
            do {
                try database.queue.unsafeReentrantWrite { db in XCTAssertFalse(db.isInsideTransaction) }
            } catch { XCTFail("\(error)") }
            return true
        }
        let previous = HeatActivity.recorder
        HeatActivity.recorder = { _, _ in }
        defer { HeatActivity.recorder = previous }
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(reads, 1)
    }

    func testPhoneOnlyFailedRecapKeepsItsRowAndPageAndCanBeWrittenAgain() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("I will send the lease", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { db in
            XCTAssertFalse(try ServerFirstRecapPolicy.dispatchEnabled(db))
            try db.execute(sql: "UPDATE job SET state='failed', attempts=5, error='incomplete' WHERE id=?", arguments: [job.id])
        }
        let repository = try TranscriptRepository(database: fixture.database, root: fixture.uploads, rewriteAfterCommit: false)
        let cards = try repository.recapConversations()
        let card = try XCTUnwrap(cards.first { $0.conversationID == id })
        let detail = try fixture.store.recapDetail(for: card)
        XCTAssertEqual(card.homeGist, RecapConversation.recapFailedNote)
        XCTAssertNotNil(detail.failure)
        XCTAssertFalse(detail.serverRecapFailed)
        XCTAssertFalse(detail.waitingOnRecapServer)
        XCTAssertTrue(try fixture.queue.due().isEmpty)

        try fixture.write { db in
            try ExtractionJobs.queue(db, target: job.target, rev: job.inputRev, reason: "improve", settings: fixture.settings, now: fixture.now)
        }
        XCTAssertNil(try fixture.store.recapDetail(for: card).failure)
        XCTAssertEqual(try fixture.queue.due().first?.state, "queued")
    }

    func testTransportSubmitsTheExactLiveBodyAndAppliesOnTheNextWake() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)

        try await transport.run()
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "sending")
        let repository = try TranscriptRepository(database: fixture.database, root: fixture.uploads, rewriteAfterCommit: false)
        let waitingCards = try repository.recapConversations()
        let waitingCard = try XCTUnwrap(waitingCards.first { $0.conversationID == id })
        XCTAssertTrue(waitingCard.waitingOnRecapServer)
        XCTAssertEqual(waitingCard.homeGist, RecapConversation.waitingForServerNote)
        XCTAssertTrue(try fixture.store.recapDetail(for: waitingCard).waitingOnRecapServer)
        let envelope = try XCTUnwrap(api.uploaded.first)
        let length = Int(try envelope.integer(at: 0, as: UInt32.self, bigEndian: true))
        XCTAssertEqual(envelope.suffix(from: 4 + length), try fixture.queue.job(id: job.id)?.requestBody)
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Saved through the queue")])))
        try await transport.run()
        try await transport.run()
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
        let savedCards = try repository.recapConversations()
        let savedCard = try XCTUnwrap(savedCards.first { $0.conversationID == id })
        XCTAssertFalse(savedCard.waitingOnRecapServer)
        XCTAssertNotNil(try fixture.store.recapDetail(for: savedCard).gist)
    }

    func testPaidReplyStillAppliesAndAcknowledgesAfterPhoneExpiry() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.conversation([("The provider already finished", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Saved after a long absence")])))
        fixture.now += ServerFirstRecapHandoff.maximumAge + 1

        try await transport.run()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 1)
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    func testDeletionJoinsAPushThatIsReconcilingOutsideTheTransportPass() async throws {
        let pilot = ServerFirstRecapPilot(clock: { Date() })
        let fixture = try QueueFixture(onDisk: true, pilot: pilot)
        let api = FakeDeliveryAPI()
        let hold = P7Gate(), entered = Flag(), cancelled = Flag(), returned = Flag(), left = Flag()
        defer { hold.open() }
        api.duringPilot = {
            await withTaskCancellationHandler {
                entered.value = true
                await hold.wait()
            } onCancel: { cancelled.value = true }
            left.value = true
        }
        let (transport, http, _) = try runtime(fixture, api: api, on: false, pilot: pilot)
        let push = Task { await transport.reconcileServerFirstRecaps() }
        await p7WaitUntil("push reached the server") { entered.value }
        let stop = Task {
            await transport.stopForAccountDeletion()
            returned.value = true
            XCTAssertTrue(left.value)
        }
        await p7WaitUntil("push cancelled or shutdown returned early") { cancelled.value || returned.value }
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(returned.value)
        hold.open()
        await stop.value
        await push.value
        try fixture.database.queue.close()
        await transport.reconcileServerFirstRecaps()
        XCTAssertEqual(api.pilotChecks, 1)
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertTrue(api.uploaded.isEmpty)
    }

    func testPilotOnHandsOffAndPilotOffStillDrainsAnAlreadyReadyReply() async throws {
        let clock = Box(Date())
        let pilot = ServerFirstRecapPilot(clock: { clock.value })
        let fixture = try QueueFixture(pilot: pilot)
        _ = try fixture.conversation([("The provider already finished", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: false, pilot: pilot)
        try await transport.run()
        XCTAssertEqual(pilot.admission, .on)
        XCTAssertEqual(api.uploaded.count, 1)
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Saved while dispatch was off")])))
        api.pilotEnabled = false
        clock.value = clock.value.addingTimeInterval(31)

        try await transport.run()
        XCTAssertEqual(pilot.admission, .off)
        XCTAssertEqual(api.pilotChecks, 2)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 1)
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertTrue(api.cancellations.isEmpty)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    func testPilotOffOrUnreachableWithoutAGrantUsesOnlyThePhone() async throws {
        for unreachable in [false, true] {
            let pilot = ServerFirstRecapPilot()
            let fixture = try QueueFixture(pilot: pilot)
            _ = try fixture.conversation([("This stays on the phone", t0, t0 + 5_000)])
            let api = FakeDeliveryAPI()
            api.pilotEnabled = false
            if unreachable { api.pilotError = ServerProcessingError.unreachable }
            let (transport, phone, _) = try runtime(fixture, api: api, on: false, pilot: pilot)
            // An old preference restored from a backup cannot grant admission.
            try fixture.write { try AccountSettings.set($0, value: true, forKey: "processing.serverFirstRecaps") }
            try await transport.run()
            XCTAssertEqual(api.pilotChecks, 1)
            XCTAssertEqual(pilot.admission, unreachable ? .unknown : .off)
            XCTAssertEqual(phone.uploads.count, 1)
            XCTAssertTrue(api.submitted.isEmpty)
        }
    }

    func testPilotOutageKeepsARecentGrantThenHoldsTheOpenHandoff() async throws {
        let clock = Box(Date())
        let pilot = ServerFirstRecapPilot(clock: { clock.value })
        let fixture = try QueueFixture(pilot: pilot)
        _ = try fixture.conversation([("This handoff must survive an outage", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: false, pilot: pilot)
        try await transport.run()
        XCTAssertEqual(api.uploaded.count, 1)
        api.pilotError = ServerProcessingError.unreachable
        clock.value = clock.value.addingTimeInterval(31)
        try await transport.run()
        XCTAssertEqual(pilot.admission, .on)
        clock.value = clock.value.addingTimeInterval(90)
        try await transport.run()
        XCTAssertEqual(pilot.admission, .unknown)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM server_first_recap_handoff"), 1)
        XCTAssertTrue(api.cancellations.isEmpty)
        XCTAssertTrue(phone.uploads.isEmpty)
        // The status check can fail independently of a lookup for an already-paid reply.
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [])))
        try await transport.run()
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertTrue(phone.uploads.isEmpty)
    }

    func testPilotDoesNotChangeTheIPhoneOnlyRoute() async throws {
        let pilot = ServerFirstRecapPilot()
        let fixture = try QueueFixture(pilot: pilot)
        _ = try fixture.conversation([("Keep this on the iPhone", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: false, pilot: pilot)
        try fixture.write { try AccountSettings.set($0, value: ServerProcessingMode.iphone.rawValue, forKey: ServerProcessingMode.settingKey) }
        try await transport.run()
        XCTAssertEqual(api.pilotChecks, 0)
        XCTAssertTrue(api.submitted.isEmpty)
        XCTAssertEqual(phone.uploads.count, 1)
    }

    func testTurningPilotOffOnlyReturnsProvenUnsentWorkToThePhone() async throws {
        for unpaid in [true, false] {
            let clock = Box(Date())
            let pilot = ServerFirstRecapPilot(clock: { clock.value })
            let fixture = try QueueFixture(pilot: pilot)
            _ = try fixture.conversation([("A sealed handoff", t0, t0 + 5_000)])
            let api = FakeDeliveryAPI()
            let (transport, phone, _) = try runtime(fixture, api: api, on: false, pilot: pilot)
            try await transport.run()
            XCTAssertEqual(api.uploaded.count, 1)
            api.pilotEnabled = false
            api.cancelledBeforeSend = unpaid
            clock.value = clock.value.addingTimeInterval(31)
            try await transport.run()
            XCTAssertEqual(api.cancellations, api.submitted)
            XCTAssertEqual(api.submitted.count, 1)
            XCTAssertEqual(phone.uploads.count, unpaid ? 1 : 0)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM summary WHERE scope='conversation'"), unpaid ? 1 : 0)
        }
    }

    func testPilotBacksOffAfterADefiniteOffOrAnUnreachableServer() async {
        let clock = Box(Date())
        let pilot = ServerFirstRecapPilot(clock: { clock.value })
        let session = AccountSession(token: "owner", accountID: account, appleUser: "fixture", created: false)
        var asks = 0
        // Outside the pilot: one ask, then none for 15 minutes.
        await pilot.refresh(for: session) { asks += 1; return false }
        let answeredAt = clock.value
        for minutes in [1.0, 5, 14.9] {
            clock.value = answeredAt.addingTimeInterval(minutes * 60)
            await pilot.refresh(for: session) { asks += 1; return false }
        }
        XCTAssertEqual(asks, 1)
        clock.value = answeredAt.addingTimeInterval(15 * 60)
        await pilot.refresh(for: session) { asks += 1; throw ServerProcessingError.unreachable }
        XCTAssertEqual(asks, 2)
        XCTAssertEqual(pilot.admission, .off, "an error never turns a definite answer into a grant")
        // Unreachable: asked again after two minutes, not every pass.
        clock.value = clock.value.addingTimeInterval(60)
        await pilot.refresh(for: session) { asks += 1; return true }
        XCTAssertEqual(asks, 2)
        clock.value = clock.value.addingTimeInterval(61)
        await pilot.refresh(for: session) { asks += 1; return true }
        XCTAssertEqual(asks, 3)
        XCTAssertEqual(pilot.admission, .on)
        // A grant is renewed every 30 seconds so it never lapses while the server answers.
        clock.value = clock.value.addingTimeInterval(31)
        await pilot.refresh(for: session) { asks += 1; return true }
        XCTAssertEqual(asks, 4)
    }

    func testPilotGrantDoesNotCarryToAnotherWriterSession() async {
        let pilot = ServerFirstRecapPilot()
        let owner = AccountSession(token: "owner", accountID: account, appleUser: "fixture", created: false)
        let successor = AccountSession(token: "successor", accountID: account, appleUser: "fixture", created: false)
        await pilot.refresh(for: owner) { true }
        XCTAssertEqual(pilot.admission, .on)
        XCTAssertFalse(pilot.permits(successor))
        await pilot.refresh(for: successor) { false }
        XCTAssertEqual(pilot.admission, .off)
        let revision = pilot.sessionRevision
        pilot.reset()
        await pilot.refresh(for: owner, sessionRevision: revision) {
            XCTFail("A wake that read the old writer token must not ask for a new grant")
            return true
        }
        XCTAssertEqual(pilot.admission, .unknown)
    }

    func testLeavingServerOnlyChecksForAReadyReplyBeforeCancellation() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.conversation([("The paid result can still be collected", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Saved in the new mode")])))
        try fixture.write { try AccountSettings.set($0, value: ServerProcessingMode.serverFallback.rawValue,
                                                   forKey: ServerProcessingMode.settingKey) }

        try await transport.run()
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertTrue(api.cancellations.isEmpty)
        XCTAssertTrue(phone.uploads.isEmpty)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 1)
    }

    func testChangingWriterStopsAnUnsentPendingWaitImmediately() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("An old writer's queued request", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        api.state = "cancelled"
        api.cancelledBeforeSend = true
        api.writerChangedBeforeSend = true

        try await transport.run()
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "failed")
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.error, ServerFirstRecapHandoff.Failure.writerChanged.rawValue)
        XCTAssertTrue(phone.uploads.isEmpty)
        XCTAssertEqual(api.acknowledgements, 0)
    }

    func testOldWriterShowsTheUncertainChargeInsteadOfWaiting() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A job raced with a change of writer", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        api.lookupError = ServerProcessingError.answer(status: 409, code: "not-writer")

        try await transport.run()
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.error, ServerFirstRecapHandoff.Failure.writerUnconfirmed.rawValue)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 1)
        XCTAssertTrue(phone.uploads.isEmpty)
    }

    func testAReceiptLostInServerRestoreDoesNotResubmitOrFallBack() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A purchase before the server restored its database", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: true)
        try fixture.write { try AccountSettings.set($0, value: true, forKey: ServerFirstRecapPolicy.fallbackKey) }
        try await transport.run()
        XCTAssertEqual(api.sealed, 1)
        api.restoreBeforeSubmission()
        try await transport.run()
        XCTAssertEqual(api.submitted.count, 1)
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertTrue(phone.uploads.isEmpty)
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.error, ServerFirstRecapHandoff.Failure.unconfirmed.rawValue)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 1)
    }

    /// A lost call made by the phone is not a server purchase. The queue retries it on its counted backoff, here
    /// through the server, rather than marking the recap as failed.
    func testAPhoneSendCutOffIsRetriedByItselfInsteadOfFailing() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A request the phone sent itself and lost", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        _ = try fixture.prepare(job) // The previous process sent it and lost its response.
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        XCTAssertEqual(api.submitted.count, 1)
        XCTAssertTrue(http.uploads.isEmpty)
        let retried = try XCTUnwrap(fixture.queue.job(id: job.id))
        XCTAssertNotEqual(retried.error, ServerFirstRecapHandoff.Failure.unconfirmed.rawValue)
        XCTAssertEqual(retried.attempts, 1, "the cut call still counts toward the ordinary limit")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND server_purchase=0 AND outcome='unknown'", [job.id]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND server_purchase=1", [job.id]), 1)
    }

    /// A server reply that reaches the phone but runs out of output room is a settled purchase with a known cost.
    /// The phone acknowledges it without fencing and automatically retries through the server once with double the cap (R67).
    func testACutShortServerReplyRetriesOnceWithTheCapDoubledInsteadOfFailing() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A long evening that ran past the output limit", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        XCTAssertEqual(api.submitted.count, 1)
        let firstCap = try XCTUnwrap(fixture.queue.job(id: job.id)?.outputCap)
        api.onAcknowledge = { [unowned api] in
            api.state = "queued"; api.reply = nil; api.sealed = nil; api.uploaded = []
        }
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai("{\"tr", status: "incomplete"))
        try await transport.run()
        try await transport.run()

        XCTAssertEqual(api.acknowledgements, 1, "the cut-short copy is settled, not left waiting on the server")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND outcome='incomplete' AND cost_microusd>0", [job.id]), 1)
        let retried = try XCTUnwrap(fixture.queue.job(id: job.id))
        XCTAssertNotEqual(retried.state, "failed")
        XCTAssertNotEqual(retried.error, ServerFirstRecapHandoff.Failure.unconfirmed.rawValue)
        XCTAssertEqual(retried.outputCap, firstCap * 2)

        try await transport.run()
        XCTAssertEqual(api.submitted.count, 2, "the retry goes to the server again as a new job")
        let envelope = try XCTUnwrap(api.uploaded.first)
        let length = Int(try envelope.integer(at: 0, as: UInt32.self, bigEndian: true))
        XCTAssertEqual(envelope.suffix(from: 4 + length), try fixture.queue.job(id: job.id)?.requestBody)
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Written on the second try")])))
        try await transport.run()
        try await transport.run()
        XCTAssertEqual(api.acknowledgements, 2)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)
        XCTAssertTrue(http.uploads.isEmpty, "the phone never sent it itself")
    }

    /// The one-time repair gives a recap that failed this way before the fix the same single retry, and lifts its fence.
    func testRepairRequeuesACutShortServerReplyWithTheCapDoubled() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A recap whose server reply was cut short", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let part = try fixture.prepare(job)
        let cap = try XCTUnwrap(fixture.queue.job(id: job.id)?.outputCap)
        let entry = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        let unconfirmed = ServerFirstRecapHandoff.Failure.unconfirmed.rawValue
        try fixture.write { db in
            try db.execute(sql: """
                UPDATE job_attempt SET ended_at=?, outcome='incomplete', cost_microusd=271352, cost_source='price_table', server_purchase=1
                WHERE id=?
                """, arguments: [fixture.now, part.attemptID])
            try db.execute(sql: "UPDATE job SET state='failed', attempts=1, error=? WHERE id=?", arguments: [unconfirmed, job.id])
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
        }
        // Before the repair the old handoff is already settled: its reply reached the phone.
        XCTAssertEqual(try fixture.database.queue.read { try entry.disposition($0, accountID: self.account) }, .acknowledge)

        try fixture.write { try ServerFirstRecapPolicy.repairIncompleteServerReplies($0, now: fixture.now) }
        let repaired = try XCTUnwrap(fixture.queue.job(id: job.id))
        XCTAssertEqual(repaired.state, "queued")
        XCTAssertEqual(repaired.error, "incomplete")
        XCTAssertEqual(repaired.outputCap, cap * 2)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 0)
        // Nothing is prepared while the old handoff stands; once it is acknowledged the retry goes ahead.
        XCTAssertNil(try fixture.queue.prepare(jobID: job.id, gate: { true }))
        try fixture.write { try entry.remove($0) }
        XCTAssertNotNil(try fixture.queue.prepare(jobID: job.id, gate: { true }))
    }

    /// The repair never touches a recap whose last attempt may have been bought without a reply.
    func testRepairLeavesAnUnknownServerPurchaseFenced() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A send whose reply never came back", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let unconfirmed = ServerFirstRecapHandoff.Failure.unconfirmed.rawValue
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,server_purchase) VALUES(?,?,?,'unknown',1)",
                           arguments: [job.id, fixture.now, fixture.now])
            try db.execute(sql: "UPDATE job SET state='failed', error=? WHERE id=?", arguments: [unconfirmed, job.id])
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
        }
        try fixture.write { try ServerFirstRecapPolicy.repairIncompleteServerReplies($0, now: fixture.now) }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE id=? AND state='failed' AND error=?", [job.id, unconfirmed]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", ["processing.firstRecapPaymentUnresolved.\(id)"]), 1)
    }

    /// Only an attempt that may be a server purchase fences. The phone's own call never does; attempts from before
    /// the marker (NULL) still fence until the server proves otherwise.
    func testOnlyAPossibleServerPurchaseFencesTheConversation() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("Three cut-off tries", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        _ = try runtime(fixture, api: FakeDeliveryAPI(), on: true)
        func fenced(_ route: Int?) throws -> Bool {
            try fixture.write { db in
                try db.execute(sql: "DELETE FROM job_attempt WHERE job_id=?", arguments: [job.id])
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,server_purchase) VALUES(?,?,?,'unknown',?)",
                               arguments: [job.id, fixture.now, fixture.now, route])
            }
            return try fixture.database.queue.read { try ServerFirstRecapPolicy.priorUnresolvedPurchase($0, job: job) }
        }
        XCTAssertFalse(try fenced(0))
        XCTAssertTrue(try fenced(1))
        XCTAssertTrue(try fenced(nil))
    }

    /// Each pass checks every fenced conversation. If the server confirms it never bought the recap, the fence lifts
    /// and the recap retries automatically. A purchase, an older server or no answer keeps the fence.
    func testThePassLiftsAFenceOnlyOnTheServersProof() async throws {
        let fixture = try QueueFixture()
        let api = FakeDeliveryAPI()
        let (_, _, recaps) = try runtime(fixture, api: api, on: true)
        var cases: [(id: Int64, job: ProcessingQueue.Job)] = []
        for (index, text) in ["never bought", "bought by the server", "no answer"].enumerated() {
            let id = try fixture.conversation([(text, t0 + Int64(index) * 3_600_000, t0 + Int64(index) * 3_600_000 + 5_000)])
            let job = try XCTUnwrap(fixture.desired(id).first)
            try fixture.write { db in
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_source) VALUES(?,?,?,'unknown','unknown')",
                               arguments: [job.id, fixture.now - 8_000, fixture.now - 1_000])
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
                try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?",
                               arguments: [ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, job.id])
            }
            cases.append((id, job))
        }
        api.purchased = [cases[0].id: false, cases[1].id: true]
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.map(\.conversation), cases.map(\.id))
        let fence = "processing.firstRecapPaymentUnresolved."
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(cases[0].id)]), 0)
        XCTAssertEqual(try fixture.queue.job(id: cases[0].job.id)?.state, "queued")
        for kept in cases.dropFirst() {
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(kept.id)]), 1)
            XCTAssertEqual(try fixture.queue.job(id: kept.job.id)?.state, "failed")
        }

        // Release review of #985: a "may have bought" answer is not asked again on the next pass.
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.count, 3)

        // Six hours on, both are asked again; with no answer, each waits only 15 minutes.
        fixture.now += ServerFirstRecapPolicy.proofAfterPurchase
        api.purchaseError = ServerProcessingError.unreachable
        api.purchased[cases[2].id] = false
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.count, 5)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(cases[2].id)]), 1)
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.count, 5)

        fixture.now += ServerFirstRecapPolicy.proofAfterError
        api.purchaseError = nil
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.count, 7)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(cases[2].id)]), 0)
        XCTAssertEqual(try fixture.queue.job(id: cases[2].job.id)?.state, "queued")
        // Marks go with their fences: only the conversation the server says it bought keeps one.
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key GLOB 'processing.firstRecapProofDue.*'", []), 1)
    }

    func testFenceProofSuppressesOnlyUnreachableAndPreservesDeferralAndSemantics() async throws {
        let fixture = try QueueFixture()
        let api = FakeDeliveryAPI()
        let (_, _, baseRecaps) = try runtime(fixture, api: api, on: true)
        var recaps = baseRecaps
        var reported: [(String, Error)] = []
        recaps.recordProofError = { operation, error in reported.append((operation, error)) }

        let unreachableID = try fixture.conversation([("offline proof", t0, t0 + 5_000)])
        let negativeID = try fixture.conversation([("negative proof", t0 + 3_600_000, t0 + 3_605_000)])
        let positiveID = try fixture.conversation([("positive proof", t0 + 7_200_000, t0 + 7_205_000)])
        let unreachableJob = try XCTUnwrap(fixture.desired(unreachableID).first)
        let negativeJob = try XCTUnwrap(fixture.desired(negativeID).first)
        let positiveJob = try XCTUnwrap(fixture.desired(positiveID).first)
        try fixture.write { db in
            for (id, job) in [(unreachableID, unreachableJob), (negativeID, negativeJob), (positiveID, positiveJob)] {
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_source) VALUES(?,?,?,'unknown','unknown')",
                               arguments: [job.id, fixture.now - 8_000, fixture.now - 1_000])
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
                try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?",
                               arguments: [ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, job.id])
            }
        }

        let asked = fixture.now
        let fence = "processing.firstRecapPaymentUnresolved."
        let proofDue = "processing.firstRecapProofDue."
        api.purchaseErrors[unreachableID] = ServerProcessingError.unreachable
        api.purchased = [negativeID: false, positiveID: true]

        await recaps.liftUnsentFences(client: api)

        XCTAssertTrue(reported.isEmpty, "Expected .unreachable, negative proof and positive proof must not report errors")
        XCTAssertEqual(api.purchaseQuestions.map(\.conversation), [unreachableID, negativeID, positiveID])
        XCTAssertEqual(ServerFirstRecapPolicy.proofAfterError, 15 * 60_000)

        // Negative proof lifts fence, clears proof-due mark, marks attempt phone-owned and requeues the job.
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(negativeID)]), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [proofDue + String(negativeID)]), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND server_purchase=0", [negativeJob.id]), 1)
        XCTAssertEqual(try fixture.queue.job(id: negativeJob.id)?.state, "queued")

        // Unreachable keeps the fence and defers for exactly 15 minutes.
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(unreachableID)]), 1)
        XCTAssertEqual(try fixture.queue.job(id: unreachableJob.id)?.state, "failed")
        let unreachableDue = try await fixture.database.queue.read {
            try String.fetchOne($0, sql: "SELECT value FROM setting WHERE key=?", arguments: [proofDue + String(unreachableID)])
        }
        XCTAssertEqual(unreachableDue, String(asked + ServerFirstRecapPolicy.proofAfterError))

        // Positive proof keeps the fence and defers for 6 hours.
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(positiveID)]), 1)
        XCTAssertEqual(try fixture.queue.job(id: positiveJob.id)?.state, "failed")
        let positiveDue = try await fixture.database.queue.read {
            try String.fetchOne($0, sql: "SELECT value FROM setting WHERE key=?", arguments: [proofDue + String(positiveID)])
        }
        XCTAssertEqual(positiveDue, String(asked + ServerFirstRecapPolicy.proofAfterPurchase))

        // One millisecond before 15 minutes, the unreachable conversation is not asked again.
        fixture.now = asked + ServerFirstRecapPolicy.proofAfterError - 1
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.count, 3)

        // At exactly 15 minutes, it is asked again and lifts once the server proves it never bought.
        fixture.now = asked + ServerFirstRecapPolicy.proofAfterError
        api.purchaseErrors.removeAll()
        api.purchased[unreachableID] = false
        await recaps.liftUnsentFences(client: api)
        XCTAssertEqual(api.purchaseQuestions.count, 4)
        XCTAssertEqual(api.purchaseQuestions.last?.conversation, unreachableID)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(unreachableID)]), 0)
        XCTAssertEqual(try fixture.queue.job(id: unreachableJob.id)?.state, "queued")
        XCTAssertTrue(reported.isEmpty)
    }

    func testFenceProofReportsMalformedUnexpectedHTTPAndDatabaseErrorsSanitized() async throws {
        let fixture = try QueueFixture()
        let api = FakeDeliveryAPI()
        let (_, _, baseRecaps) = try runtime(fixture, api: api, on: true)
        var recaps = baseRecaps
        var reported: [(operation: String, error: Error)] = []
        recaps.recordProofError = { operation, error in reported.append((operation, error)) }

        let malformedID = try fixture.conversation([("malformed proof", t0, t0 + 5_000)])
        let httpID = try fixture.conversation([("unexpected http proof", t0 + 3_600_000, t0 + 3_605_000)])
        let dbID = try fixture.conversation([("database proof", t0 + 7_200_000, t0 + 7_205_000)])
        let malformedJob = try XCTUnwrap(fixture.desired(malformedID).first)
        let httpJob = try XCTUnwrap(fixture.desired(httpID).first)
        let dbJob = try XCTUnwrap(fixture.desired(dbID).first)
        try fixture.write { db in
            for (id, job) in [(malformedID, malformedJob), (httpID, httpJob), (dbID, dbJob)] {
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_source) VALUES(?,?,?,'unknown','unknown')",
                               arguments: [job.id, fixture.now - 8_000, fixture.now - 1_000])
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
                try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?",
                               arguments: [ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, job.id])
            }
            try db.execute(sql: """
                CREATE TRIGGER fail_proof_attempt_update BEFORE UPDATE OF server_purchase ON job_attempt
                WHEN NEW.job_id=\(dbJob.id)
                BEGIN
                    SELECT RAISE(ABORT, 'private db detail');
                END
                """)
        }

        let asked = fixture.now
        let fence = "processing.firstRecapPaymentUnresolved."
        let proofDue = "processing.firstRecapProofDue."
        api.purchaseErrors[malformedID] = ServerProcessingError.malformed
        api.purchaseErrors[httpID] = ServerProcessingError.answer(status: 403, code: "private-server-detail")
        api.purchased[dbID] = false

        await recaps.liftUnsentFences(client: api)

        XCTAssertEqual(reported.map(\.operation), ["server_recap_fence_proof", "server_recap_fence_proof", "server_recap_fence_proof"])
        XCTAssertEqual(reported[0].error as? ServerProcessingError, .malformed)
        XCTAssertEqual(reported[1].error as? ServerProcessingError, .answer(status: 403, code: "private-server-detail"))
        XCTAssertTrue(reported[2].error is DatabaseError)

        for (id, job) in [(malformedID, malformedJob), (httpID, httpJob), (dbID, dbJob)] {
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(id)]), 1)
            XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "failed")
            let due = try await fixture.database.queue.read {
                try String.fetchOne($0, sql: "SELECT value FROM setting WHERE key=?", arguments: [proofDue + String(id)])
            }
            XCTAssertEqual(due, String(asked + ServerFirstRecapPolicy.proofAfterError))
        }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND server_purchase IS NULL", [dbJob.id]), 1)

        // Verify the real diagnostic sink emits safe, sanitized codes for all three error classes and ignores cancellation.
        let previousCapture = BackgroundRetryDiagnostics.capture
        let previousEnqueue = BackgroundRetryDiagnostics.enqueue
        var captured: [(String, String)] = []
        BackgroundRetryDiagnostics.enqueue = nil
        BackgroundRetryDiagnostics.capture = { operation, code in captured.append((operation, code)) }
        defer {
            BackgroundRetryDiagnostics.capture = previousCapture
            BackgroundRetryDiagnostics.enqueue = previousEnqueue
        }

        let token = UUID().uuidString
        let malformedOp = "test_fence_malformed_\(token)"
        let httpOp = "test_fence_http_\(token)"
        let dbOp = "test_fence_db_\(token)"
        let cancelOp = "test_fence_cancel_\(token)"
        ServerFirstRecapRuntime.recordFenceProofError(malformedOp, ServerProcessingError.malformed)
        ServerFirstRecapRuntime.recordFenceProofError(httpOp, ServerProcessingError.answer(status: 403, code: "private-server-detail"))
        ServerFirstRecapRuntime.recordFenceProofError(dbOp, reported[2].error)
        ServerFirstRecapRuntime.recordFenceProofError(cancelOp, CancellationError())

        XCTAssertEqual(captured.count, 3)
        XCTAssertEqual(captured[0].0, malformedOp)
        XCTAssertEqual(captured[0].1, "decode_shape")
        XCTAssertEqual(captured[1].0, httpOp)
        XCTAssertEqual(captured[1].1, "unavailable")
        XCTAssertFalse(captured[1].1.contains("private-server-detail"))
        XCTAssertEqual(captured[2].0, dbOp)
        XCTAssertTrue(captured[2].1.hasPrefix("sqlite_"), captured[2].1)
        XCTAssertFalse(captured[2].1.contains("private"))
    }

    func testFenceProofCancellationStopsWithoutReportingOrDeferring() async throws {
        let fixture = try QueueFixture()
        let api = FakeDeliveryAPI()
        let (_, _, baseRecaps) = try runtime(fixture, api: api, on: true)
        var recaps = baseRecaps
        var reported: [(String, Error)] = []
        recaps.recordProofError = { operation, error in reported.append((operation, error)) }

        let firstID = try fixture.conversation([("first cancelled proof", t0, t0 + 5_000)])
        let secondID = try fixture.conversation([("second cancelled proof", t0 + 3_600_000, t0 + 3_605_000)])
        let firstJob = try XCTUnwrap(fixture.desired(firstID).first)
        let secondJob = try XCTUnwrap(fixture.desired(secondID).first)
        try fixture.write { db in
            for (id, job) in [(firstID, firstJob), (secondID, secondJob)] {
                try db.execute(sql: "INSERT INTO job_attempt(job_id,started_at,ended_at,outcome,cost_source) VALUES(?,?,?,'unknown','unknown')",
                               arguments: [job.id, fixture.now - 8_000, fixture.now - 1_000])
                try ServerFirstRecapPolicy.retainPurchaseFence(db, target: String(id))
                try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?",
                               arguments: [ServerFirstRecapHandoff.Failure.unconfirmed.rawValue, job.id])
            }
        }

        api.purchaseError = CancellationError()
        await recaps.liftUnsentFences(client: api)

        XCTAssertEqual(api.purchaseQuestions.map(\.conversation), [firstID])
        XCTAssertTrue(reported.isEmpty)
        let fence = "processing.firstRecapPaymentUnresolved."
        let proofDue = "processing.firstRecapProofDue."
        for (id, job) in [(firstID, firstJob), (secondID, secondJob)] {
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [fence + String(id)]), 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key=?", [proofDue + String(id)]), 0)
            XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "failed")
        }
    }

    func testAnEnvelopeThatCannotFitUsesThePhoneWithoutAServerAttempt() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A body too large to hand off", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let prepared = try fixture.prepare(job)
        _ = try fixture.queue.receive(prepared, .cancelledBeforeSend, pauses: fixture.pauses)
        let body = Data(repeating: 97, count: 16 * 1024 * 1024)
        try fixture.write { try $0.execute(sql: "UPDATE job SET request_body=? WHERE id=?", arguments: [body, job.id]) }
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        XCTAssertTrue(api.submitted.isEmpty)
        XCTAssertEqual(http.uploads.count, 1)
    }

    func testCommittedRevisionChangeWakesCancellationWithoutWaitingForAFullPass() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("Before the edit", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, _, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        let entries = try await fixture.database.queue.read { try ServerFirstRecapHandoff.all($0) }
        let entry = try XCTUnwrap(entries.first)
        let cancelled = expectation(description: "the edit wakes cancellation")
        let observation = ValueObservation.tracking { try ServerFirstRecapHandoff.invalidated($0) }
            .removeDuplicates().start(in: fixture.database.queue, onError: { XCTFail("\($0)") }, onChange: { ids in
                guard ids.contains(entry.id) else { return }
                Task {
                    await transport.reconcileServerFirstRecaps()
                    cancelled.fulfill()
                }
            })
        defer { observation.cancel() }

        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id])
        }

        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(api.cancellations, [entry.id])
        XCTAssertEqual(api.acknowledgements, 0)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM server_first_recap_handoff"), 0)
    }

    func testCombineCancelsTheOpenHandoffsForBothConversations() async throws {
        let fixture = try QueueFixture()
        let first = try fixture.conversation([("Before the break", t0, t0 + 5_000)])
        let second = try fixture.conversation([("After the break", t0 + 700_000, t0 + 705_000)])
        let api = FakeDeliveryAPI()
        let (transport, _, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        let entries = try await fixture.database.queue.read { try ServerFirstRecapHandoff.all($0) }
        XCTAssertEqual(entries.count, 2)

        try ConversationOperations(store: fixture.store, settings: { fixture.settings }, now: { fixture.now }).combine(first, second)
        await transport.reconcileServerFirstRecaps()

        XCTAssertEqual(Set(api.cancellations), Set(entries.map(\.id)))
        XCTAssertEqual(api.acknowledgements, 0)
    }

    func testSeparateCancelsTheOpenHandoff() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("First part", t0, t0 + 10_000),
                                           ("Second part", t0 + 70_000, t0 + 80_000)])
        let api = FakeDeliveryAPI()
        let (transport, _, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        let entries = try await fixture.database.queue.read { try ServerFirstRecapHandoff.all($0) }
        let entry = try XCTUnwrap(entries.first)

        try ConversationOperations(store: fixture.store, settings: { fixture.settings }, now: { fixture.now }).separate(id, at: 2)
        await transport.reconcileServerFirstRecaps()

        XCTAssertEqual(api.cancellations, [entry.id])
        XCTAssertEqual(api.acknowledgements, 0)
    }

    func testForgetCancelsTheOpenHandoff() async throws {
        let fixture = try ForgetFixture()
        defer { XCTAssertNoThrow(try ForgetFixture.tearDownAll()) }
        let id = try fixture.conversation([("Words that will be forgotten", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let part = try fixture.prepare(job)
        let entry = try await fixture.database.queue.write { db in
            try ServerFirstRecapHandoff.reserve(db, accountID: self.account, job: job, prepared: [part], requestBodies: [part.body])
        }
        let handoff = try XCTUnwrap(entry)
        let api = FakeDeliveryAPI()
        let delivery = ServerFirstRecapDelivery(queue: fixture.queue, pauses: fixture.pauses)

        try await fixture.forget(t0, t0 + 5_000)
        let state = try await delivery.collect(handoff, accountID: account, api: api)

        XCTAssertEqual(state, .cancelled(beforeSend: true))
        XCTAssertEqual(api.cancellations, [handoff.id])
        XCTAssertEqual(api.acknowledgements, 0)
    }

    func testRestoreCarriesCancellationIDsIntoTheNewDatabaseWithoutOldAttempts() async throws {
        let (previous, job, part) = try fixture()
        let entry = try XCTUnwrap(reserve(previous, job, part, body: part.body))
        // Restore reads the old database directly, before the app can migrate it.
        try previous.write { try $0.execute(sql: "ALTER TABLE job_attempt DROP COLUMN server_refused") }
        let restored = try QueueFixture()
        let stamp = restored.now
        try await previous.database.queue.read { source in
            try restored.write { destination in
                try ServerFirstRecapCancellation.copy(from: source, to: destination, account: self.account, now: stamp)
                try ServerFirstRecapCancellation.copy(from: source, to: destination, account: self.account, now: stamp)
            }
        }
        let api = FakeDeliveryAPI()
        let (transport, _, _) = try runtime(restored, api: api, on: false)

        await transport.reconcileServerFirstRecaps()
        await transport.reconcileServerFirstRecaps()

        XCTAssertEqual(api.cancellations, [entry.id])
        XCTAssertEqual(api.acknowledgements, 0)
        XCTAssertEqual(try restored.count("SELECT COUNT(*) FROM job_attempt"), 0)
        XCTAssertEqual(try restored.count("SELECT COUNT(*) FROM server_first_recap_handoff"), 0)
        XCTAssertEqual(try restored.count("SELECT COUNT(*) FROM server_first_recap_cancellation"), 0)
    }

    func testServerOnlyStillUsesTheExistingPhonePathWithTheSwitchOff() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: false)
        try await transport.run()
        XCTAssertTrue(api.uploaded.isEmpty)
        XCTAssertEqual(http.uploads.count, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
    }

    func testNormalWakeCancelsBeforeSendingOnThePhoneAfterModeChange() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        XCTAssertTrue(http.uploads.isEmpty)
        try fixture.write { try AccountSettings.set($0, value: ServerProcessingMode.iphone.rawValue, forKey: ServerProcessingMode.settingKey) }
        try await transport.run()
        XCTAssertEqual(api.cancellations.count, 1)
        XCTAssertEqual(http.uploads.count, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
    }

    @MainActor func testOnlyOptedInAndConfirmedUnsentWorkCanFallBackThroughThePhoneQueue() async throws {
        for (optedIn, confirmedUnsent) in [(false, true), (true, false), (true, true)] {
            let fixture = try QueueFixture()
            let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
            let job = try XCTUnwrap(fixture.desired(id).first)
            let api = FakeDeliveryAPI()
            let (transport, http, _) = try runtime(fixture, api: api, on: true)
            let defaults = try AccountSettings(database: fixture.database)
            let presence = ServerProcessingPresence(choice: .serverOnly, mode: .serverOnly, available: true, state: .server, waiting: 0)
            let settings = ServerProcessingSettings(settings: defaults, read: { (true, presence) }, usage: { nil }, kick: {})
            XCTAssertFalse(settings.writeOnPhoneIfServerCant)
            if optedIn { settings.setWriteOnPhoneIfServerCant(true) }
            let reopened = ServerProcessingSettings(settings: defaults, read: { (true, presence) }, usage: { nil }, kick: {})
            XCTAssertEqual(reopened.writeOnPhoneIfServerCant, optedIn)
            try await transport.run()
            XCTAssertTrue(http.uploads.isEmpty)
            api.state = "cancelled"
            api.cancelledBeforeSend = confirmedUnsent
            try await transport.run()
            let usesPhone = optedIn && confirmedUnsent
            XCTAssertEqual(http.uploads.count, usesPhone ? 1 : 0)
            XCTAssertEqual(api.uploaded.count, 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), usesPhone ? 1 : 0)
            let phoneOwned = try await fixture.database.queue.read {
                try ServerFirstRecapPolicy.chosePhone($0, generation: job.generation)
            }
            XCTAssertFalse(phoneOwned, "The generation no longer needs a phone ownership marker")
        }
    }

    func testClaudeWithCrossProviderBackupStaysOnThePhone() async throws {
        let fixture = try QueueFixture()
        let provider = ProcessingProvider.anthropic
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let keys = ClaudeFixtureKeys()
        try fixture.write { try AccountSettings.set($0, value: true, forKey: ClaudeAccounts.fallbackKey) }
        let (transport, http, runtime) = try runtime(fixture, api: api, on: true, keyStore: keys)
        http.probe = { _ in (Data(), 401) }

        XCTAssertFalse(try runtime.owns(job))
        try await transport.run()

        XCTAssertTrue(api.uploaded.isEmpty)
        XCTAssertEqual(http.probes.first?.url, ProcessingWire.endpoint(provider))
        XCTAssertEqual(http.probes.first?.value(forHTTPHeaderField: "x-api-key"), keys.values["1"])
    }

    func testNamedAccountOrderAndSinglePaidApplyForClaudeAndChatGPT() async throws {
        for provider in [ProcessingProvider.anthropic, .openai] {
            let fixture = try QueueFixture()
            fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
            let settings = try AccountSettings(database: fixture.database)
            let keys = OpenAIFixtureKeys()
            let accounts = ClaudeAccounts(defaults: settings, keys: keys, vendor: provider)
            _ = try accounts.add(name: "First account", key: "first-fixture", status: .working, id: "a-first")
            _ = try accounts.add(name: "Second account", key: "second-fixture", status: .working, id: "b-second")
            XCTAssertTrue(accounts.setOrder(["b-second", "a-first"]))
            let id = try fixture.conversation([("We decided to build it", t0, t0 + 5_000)])
            let job = try XCTUnwrap(fixture.desired(id).first)
            let api = FakeDeliveryAPI()
            let (transport, phone, _) = try runtime(fixture, api: api, on: true, keyStore: keys)

            try await transport.run()

            let frame = try XCTUnwrap(api.uploaded.first)
            let length = Int(try frame.integer(at: 0, as: UInt32.self, bigEndian: true))
            let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.subdata(in: 4..<(4 + length))) as? [String: Any])
            XCTAssertEqual(metadata["endpoint"] as? String, ProcessingWire.endpoint(provider).absoluteString)
            XCTAssertEqual(metadata["account"] as? String, "b-second")
            let alternate = try XCTUnwrap((metadata["alternates"] as? [[String: Any]])?.first)
            XCTAssertEqual(alternate["account"] as? String, "a-first")
            XCTAssertEqual(frame.suffix(from: 4 + length), try fixture.queue.job(id: job.id)?.requestBody)

            let result = extraction(items: [XItem(text: "Saved once after switching accounts")])
            let reply: Data
            if provider == .anthropic {
                reply = try JSONSerialization.data(withJSONObject: [
                    "id": "msg_fixture", "model": provider.defaultModel, "stop_reason": "end_turn",
                    "content": [["type": "text", "text": result]], "usage": ["input_tokens": 100, "output_tokens": 50]
                ])
            } else {
                reply = xai(result)
            }
            api.state = "ready"
            api.reply = .init(status: 200, headers: [
                "X-Recap-Provider": provider.rawValue, "X-Recap-Account": "a-first",
                "X-Recap-Previous-Accounts": #"[["b-second","credits"]]"#
            ], body: reply)
            try await transport.run()
            try await transport.run()

            XCTAssertTrue(phone.probes.isEmpty && phone.uploads.isEmpty)
            XCTAssertEqual(api.acknowledgements, 1)
            XCTAssertEqual(api.uploaded.count, 1)
            XCTAssertEqual(accounts.status("b-second"), .outOfCredit)
            XCTAssertEqual(accounts.status("a-first"), .working)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=? AND account_id=? AND outcome='ok'",
                                             [job.id, "a-first"]), 1)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
        }
    }

    func testOnlyUsableNamedAccountKeysEnterTheEnvelope() async throws {
        let fixture = try QueueFixture()
        let provider = ProcessingProvider.anthropic
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let defaults = try AccountSettings(database: fixture.database)
        let keys = OpenAIFixtureKeys()
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: provider)
        _ = try accounts.add(name: "Primary", key: "primary-fixture", status: .working, id: "primary")
        _ = try accounts.add(name: "No credit", key: "credit-fixture", status: .outOfCredit, id: "credit")
        _ = try accounts.add(name: "Rejected", key: "rejected-fixture", status: .keyRejected, id: "rejected")
        _ = try accounts.add(name: "Signed out", key: "signed-out-fixture", status: .working, id: "signed-out")
        try keys.deleteClaude(account: "signed-out")
        _ = try accounts.add(name: "Second", key: "second-fixture", status: .working, id: "second")
        _ = try fixture.conversation([("Build the recap", t0, t0 + 5_000)])
        let server = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: server, on: true, keyStore: keys)

        try await transport.run()

        let envelope = try XCTUnwrap(server.uploaded.first)
        let size = Int(try envelope.integer(at: 0, as: UInt32.self, bigEndian: true))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: envelope.subdata(in: 4..<(4 + size))) as? [String: Any])
        XCTAssertEqual(metadata["account"] as? String, "primary")
        let alternates = try XCTUnwrap(metadata["alternates"] as? [[String: Any]])
        XCTAssertEqual(alternates.compactMap { $0["account"] as? String }, ["second"])
        let encoded = String(decoding: envelope.prefix(4 + size), as: UTF8.self)
        for excluded in ["credit-fixture", "rejected-fixture", "signed-out-fixture"] {
            XCTAssertFalse(encoded.contains(excluded))
        }
        XCTAssertTrue(phone.probes.isEmpty && phone.uploads.isEmpty)
    }

    func testAllNamedAccountsRefusedSettlesAfterTheLocalPauseCommits() async throws {
        let fixture = try QueueFixture()
        let provider = ProcessingProvider.anthropic
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let keys = ClaudeFixtureKeys()
        let id = try fixture.conversation([("Write one recap", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, phone, _) = try runtime(fixture, api: api, on: true, keyStore: keys)
        try await transport.run()

        api.state = "ready"
        api.providerRefused = true
        api.reply = .init(status: 401, headers: [
            "X-Recap-Provider": provider.rawValue, "X-Recap-Account": "2",
            "X-Recap-Previous-Accounts": #"[["1","rejected"]]"#
        ], body: Data(#"{"error":{"type":"authentication_error"}}"#.utf8))
        api.onAcknowledge = {
            XCTAssertEqual(fixture.pauses.providers[provider], .authentication)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=? AND server_refused=1 AND ended_at IS NOT NULL", [job.id]), 1)
        }
        try await transport.run()
        try await transport.run()

        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertTrue(phone.probes.isEmpty && phone.uploads.isEmpty)
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "queued")
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM server_first_recap_handoff"), 0)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM run WHERE job_id=?", [job.id]), 0)
    }

    func testServerHandoffCancelsAfterAnAlternateAccountKeyChanges() async throws {
        let fixture = try QueueFixture()
        let provider = ProcessingProvider.anthropic
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let keys = ClaudeFixtureKeys()
        _ = try fixture.conversation([("Write one recap", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, _, _) = try runtime(fixture, api: api, on: true, keyStore: keys)
        try await transport.run()
        let pending = try await fixture.database.queue.read { try ServerFirstRecapHandoff.all($0) }
        let handoff = try XCTUnwrap(pending.first)
        XCTAssertEqual(handoff.alternateCredentials?.first?.account, "2")

        try keys.saveClaude("changed-fixture", account: "2")
        await transport.reconcileServerFirstRecaps()

        XCTAssertEqual(api.cancellations, [handoff.id])
        XCTAssertEqual(api.acknowledgements, 0)
    }

    func testBatchThatDoesNotRunLiveStaysWithThePhoneBatchWorker() async throws {
        let fixture = try BatchFixture()
        let id = try fixture.batchConversation()
        let job = try XCTUnwrap(fixture.q.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, runtime) = try runtime(fixture.q, api: api, on: true)
        fixture.wire()

        XCTAssertFalse(try runtime.owns(job))
        try await transport.run()
        XCTAssertTrue(http.uploads.isEmpty)
        let worker = await fixture.worker()
        _ = try await worker.pass()

        XCTAssertTrue(api.uploaded.isEmpty)
        XCTAssertEqual(try fixture.jobState(id), "batched")
    }

    func testSignedOutFirstRecapStaysOnThePhone() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, runtime) = try runtime(fixture, api: api, on: true, signedIn: false)

        XCTAssertFalse(try runtime.owns(job))
        try await transport.run()

        XCTAssertTrue(api.uploaded.isEmpty)
        XCTAssertEqual(http.uploads.count, 1)
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "done")
    }

    func testMissingKeyUsesTheNormalPhoneAuthenticationPause() async throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, runtime) = try runtime(fixture, api: api, on: true, withKey: false)

        XCTAssertFalse(try runtime.owns(job))
        try await transport.run()

        XCTAssertTrue(api.uploaded.isEmpty)
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertEqual(fixture.pauses.providers[.xai], .authentication)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM job_attempt WHERE job_id=?", [job.id]), 0)
    }

    func testReplacingGenerationRemovesItsPhoneOwnership() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        try fixture.write { try ServerFirstRecapPolicy.recordPhoneOwnership($0, generation: job.generation) }

        try fixture.changeSettings(model: "different-model")

        let replacement = try XCTUnwrap(fixture.desired(id).first)
        XCTAssertNotEqual(replacement.generation, job.generation)
        XCTAssertFalse(try fixture.database.queue.read { try ServerFirstRecapPolicy.chosePhone($0, generation: job.generation) })
    }

    /// The server gets a text-only copy; the stored request keeps its photos for a phone send.
    func testServerEnvelopeIsTheTextOnlyCopyAndThePhoneKeepsItsPhotos() async throws {
        let previous = PhotoContext.shared.library
        defer { PhotoContext.shared.register(previous) }
        PhotoContext.shared.register(nil)
        let fixture = try QueueFixture()
        fixture.settings.effort = "medium"
        let id = try fixture.conversation([("we decided to build it", t0, t0 + 60_000)])
        try fixture.extract(id, extraction(items: [XItem(text: "Prior recap")]))
        let (transport, http, runtime) = try runtime(fixture, api: FakeDeliveryAPI(), on: false)
        let visible = "VISIBLE/L0/001", hidden = "HIDDEN/L0/001", missing = "MISSING/L0/001"
        let jpeg = Data([0xff, 0xd8, 1, 2, 0xff, 0xd9])
        let hiddenJPEG = Data([0xff, 0xd8, 3, 4, 0xff, 0xd9])
        let photos = [PhotoCandidate(id: visible, created: t0 + 10_000),
                      PhotoCandidate(id: hidden, created: t0 + 20_000),
                      PhotoCandidate(id: missing, created: t0 + 30_000)]
        let library = FixturePhotoLibrary(photos, images: [visible: jpeg, hidden: hiddenJPEG])
        PhotoContext.shared.register(library)
        try fixture.write {
            try AccountSettings.set($0, value: true, forKey: PhotoPreferences.showKey)
            try AccountSettings.set($0, value: true, forKey: PhotoPreferences.claudeKey)
        }
        // A completed generation with the same revision, model and effort is not queued again.
        fixture.settings.effort = "low"
        try fixture.reextract(id, model: fixture.settings.model)
        let job = try XCTUnwrap(fixture.desired(id).first)
        let prepared = try fixture.prepare(job)
        XCTAssertEqual(PhotoAttachments.identifiers(in: prepared.body), [visible, hidden, missing])
        try fixture.write { XCTAssertTrue(try ConversationPhotos.hide($0, conversation: id, photo: hidden)) }

        // The owner hides photos on an existing recap. The server encoder reads no photo and sends text only,
        // and leaves the stored body alone; the normal phone transport then sends it with its photos.
        let request = try ProcessingWire.request(provider: prepared.provider, key: TestProviderSecrets.value)
        let wires = try await runtime.makeWires([prepared], request: request, provider: prepared.provider)
        let envelope = try XCTUnwrap(wires.first?.envelope)
        let length = Int(try envelope.integer(at: 0, as: UInt32.self, bigEndian: true))
        let server = envelope.suffix(from: 4 + length)
        XCTAssertEqual(Data(server), ProcessingQueue.serverBody(prepared.body))
        XCTAssertTrue(PhotoAttachments.identifiers(in: Data(server)).isEmpty)
        XCTAssertTrue(library.requested.isEmpty, "no photo is read for the server")
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.requestBody, prepared.body, "the stored body keeps its photos")
        _ = try fixture.queue.receive(prepared, .cancelledBeforeSend, pauses: fixture.pauses)
        http.probe = { _ in (xai(extraction(items: [XItem(text: "Recap with photo")])), 200) }

        try await transport.run()

        let phone = try XCTUnwrap(http.probes.first?.httpBody)
        XCTAssertNotEqual(Data(server), phone)
        let encoded = String(decoding: phone, as: UTF8.self)
        XCTAssertTrue(encoded.contains(jpeg.base64EncodedString()))
        XCTAssertFalse(encoded.contains(hiddenJPEG.base64EncodedString()))
        XCTAssertTrue(PhotoAttachments.identifiers(in: phone).isEmpty)
        XCTAssertEqual(library.requested, [visible, missing])
    }

    func testAKillWhilePreparingTheHandoffIsProvenUnsentAndGoesToTheServer() async throws {
        // #942 item 5: the app died after opening the server attempts but before the handoff existed.
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("Killed while the photos were being expanded", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        let staged = try XCTUnwrap(fixture.queue.prepareServerFirstRecap(job, gate: { _ in true }))
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "sending")
        try await transport.run()
        let attempt = try XCTUnwrap(staged.1.first?.attemptID)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE id=\(attempt) AND cost_microusd=0"), 1)
        XCTAssertEqual(api.submitted.count, 1)
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertNotEqual(try fixture.queue.job(id: job.id)?.error, ServerFirstRecapHandoff.Failure.unconfirmed.rawValue)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM setting WHERE key LIKE 'frs_staging.%'"), 0)
    }

    /// The handoff carries no photos, so an unreadable photo cannot hold up the paid recap. The recap records
    /// that the writer saw no photos, and the phone matches the conversation's photos when it opens.
    func testServerRecapOfAPhotoConversationSendsNoPhotoAndAppliesWithoutPhotoAccess() async throws {
        let previous = PhotoContext.shared.library
        defer { PhotoContext.shared.register(previous) }
        let photo = "FIXTURE/L0/001"
        let jpeg = Data([0xff, 0xd8, 1, 2, 0xff, 0xd9])
        let library = FixturePhotoLibrary([.init(id: photo, created: t0 + 10_000)], images: [photo: jpeg])
        PhotoContext.shared.register(library)
        let fixture = try QueueFixture()
        try fixture.write {
            try AccountSettings.set($0, value: true, forKey: PhotoPreferences.showKey)
            try AccountSettings.set($0, value: true, forKey: PhotoPreferences.claudeKey)
        }
        _ = try fixture.conversation([("The photo was available when I spoke", t0, t0 + 60_000)])
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        try await transport.run()
        let wire = String(decoding: try XCTUnwrap(api.uploaded.first), as: UTF8.self)
        XCTAssertFalse(wire.contains(jpeg.base64EncodedString()))
        XCTAssertFalse(wire.contains(PhotoAttachments.prefix))
        XCTAssertTrue(library.requested.isEmpty, "no photo is read for the server")
        api.state = "ready"
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Written from the transcript")])))
        PhotoContext.shared.register(nil) // Access was withdrawn outside the app's settings,
        try fixture.write { // and photo use switched off in Recap's own (Codex #946 round 8).
            try AccountSettings.set($0, value: false, forKey: PhotoPreferences.showKey)
            try AccountSettings.set($0, value: false, forKey: PhotoPreferences.claudeKey)
        }
        try await transport.run()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary WHERE scope='conversation' AND photo_ids IS NULL"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    /// Codex #946 (2): the app dies after journaling the seal but before the complete POST lands; an hour later the
    /// server has dropped the unsealed parts. The next wake uploads them again and seals instead of a 409 until expiry.
    func testAnInterruptedSealAfterTheServerDroppedItsPartsUploadsThemAgainAndSeals() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.conversation([("Sealed while the app was closing", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, http, _) = try runtime(fixture, api: api, on: true)
        api.loseNextCompleteBeforeSeal = true
        try await transport.run()
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertNil(api.sealed)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff WHERE seal_started=1"), 1)
        api.expireDraftParts()
        fixture.now += 60 * 60_000 + 1
        try await transport.run()
        XCTAssertEqual(api.sealed, 1)
        XCTAssertEqual(api.uploaded.count, 2)
        XCTAssertEqual(api.uploaded[0], api.uploaded[1], "the same bytes go up again")
        XCTAssertEqual(api.submitted.count, 1)
        XCTAssertTrue(api.cancellations.isEmpty)
        XCTAssertTrue(http.uploads.isEmpty)
    }

    /// Codex #946 round 7: a request the server refuses as not text never goes back to the server. With phone writing
    /// on, the phone writes it once (its stored body, photos and all); with it off, the recap fails for the owner.
    @MainActor func testATextOnlyRefusalGoesToThePhoneOnceOrFails() async throws {
        for phoneWriting in [true, false] {
            let fixture = try QueueFixture()
            let id = try fixture.conversation([("Refused at the door", t0, t0 + 5_000)])
            let job = try XCTUnwrap(fixture.desired(id).first)
            let api = FakeDeliveryAPI()
            api.putError = ServerProcessingError.answer(status: 422, code: "text-only")
            let (transport, http, _) = try runtime(fixture, api: api, on: true)
            let defaults = try AccountSettings(database: fixture.database)
            let presence = ServerProcessingPresence(choice: .serverOnly, mode: .serverOnly, available: true, state: .server, waiting: 0)
            let settings = ServerProcessingSettings(settings: defaults, read: { (true, presence) }, usage: { nil }, kick: {})
            settings.setWriteOnPhoneIfServerCant(phoneWriting)
            for _ in 0..<3 { try await transport.run() }
            XCTAssertEqual(api.submitted.count, 1, "never offered to the server again")
            XCTAssertEqual(api.cancellations.count, 1)
            XCTAssertTrue(api.uploaded.isEmpty)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)
            XCTAssertEqual(http.uploads.count, phoneWriting ? 1 : 0)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), phoneWriting ? 1 : 0)
            if !phoneWriting {
                XCTAssertEqual(try fixture.queue.job(id: job.id)?.error, ServerFirstRecapHandoff.Failure.notText.rawValue)
            }
        }
    }

    @MainActor
    func testCommittedServerRecapRunsBothFilingActionsOnceAcrossRepeatedWakes() async throws {
        try await exerciseLiveRecap(provider: .xai, failover: false)
    }

    @MainActor func testALateFirstRecapStillRunsBothExistingRoutinesOnce() async throws {
        try await exerciseLiveRecap(provider: .xai, failover: false, delayed: true)
    }

    @MainActor func testOpenRouterFirstRecapCompletesAcrossRelaunch() async throws {
        try await exerciseLiveRecap(provider: .openrouter, failover: false)
    }
    @MainActor func testClaudeFirstRecapCompletesAcrossRelaunch() async throws {
        try await exerciseLiveRecap(provider: .anthropic, failover: false)
    }
    @MainActor func testOpenAIFirstRecapCompletesAcrossRelaunch() async throws {
        try await exerciseLiveRecap(provider: .openai, failover: false)
    }
    @MainActor func testGoogleFirstRecapCompletesAcrossRelaunch() async throws {
        try await exerciseLiveRecap(provider: .google, failover: false)
    }
    @MainActor func testClaudeFirstRecapUsesTheSecondAccountAfterARefusal() async throws {
        try await exerciseLiveRecap(provider: .anthropic, failover: true)
    }
    @MainActor func testOpenAIFirstRecapUsesTheSecondAccountAfterARefusal() async throws {
        try await exerciseLiveRecap(provider: .openai, failover: true)
    }
    @MainActor func testGoogleFirstRecapUsesTheSecondAccountAfterARefusal() async throws {
        try await exerciseLiveRecap(provider: .google, failover: true)
    }

    @MainActor private func exerciseLiveRecap(provider: ProcessingProvider, failover: Bool, delayed: Bool = false) async throws {
        let fixture = try QueueFixture(onDisk: true)
        fixture.now = t0 + 500_000
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let defaults = try AccountSettings(database: fixture.database)
        let keys = OpenAIFixtureKeys()
        if provider.hasAccounts {
            let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: provider)
            _ = try accounts.add(name: "First", key: "first-fixture", status: .working, id: "first")
            if failover { _ = try accounts.add(name: "Second", key: "second-fixture", status: .working, id: "second") }
        } else {
            try keys.save("first-fixture", for: provider)
        }
        let actions = try FirstRecapRoutineFixture(fixture)
        let id = try fixture.conversation([("I will send the lease", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let api = FakeDeliveryAPI()
        let (original, originalPhone, initial) = try runtime(fixture, api: api, on: true, keyStore: keys)
        try await original.run()
        let uploadedBody = try XCTUnwrap(fixture.queue.job(id: job.id)?.requestBody)
        XCTAssertTrue(originalPhone.uploads.isEmpty)
        XCTAssertEqual(api.sealed, 1)

        // Stop the first runtime and close its SQLite pool before the simulated restart.
        // The fake server can finish from the exact wire bytes while the phone is offline.
        await original.stopForAccountDeletion()
        try fixture.database.queue.close()
        try fixture.reopen()
        let reply = try providerReply(provider)
        var calledAccounts: [String?] = []
        func fakeProvider(_ forwarded: URLRequest, _ account: String?) throws -> ServerProcessingWire.FirstRecapReply {
            calledAccounts.append(account)
            XCTAssertEqual(forwarded.url, ProcessingWire.endpoint(provider))
            XCTAssertEqual(forwarded.httpBody, uploadedBody)
            let expected = account == "second" ? "second-fixture" : "first-fixture"
            let header = provider == .anthropic ? "x-api-key" : "Authorization"
            XCTAssertEqual(forwarded.value(forHTTPHeaderField: header), provider == .anthropic ? expected : "Bearer " + expected)
            return .init(status: failover && account == "first" ? 402 : 200, headers: [:], body: reply)
        }
        try api.forwardUploadedPart(fakeProvider)
        let (reopened, restartedPhone, _) = try runtime(fixture, api: api, on: true, keyStore: keys, secrets: initial.secrets)
        if failover {
            XCTAssertEqual(calledAccounts, ["first"])
            XCTAssertEqual(api.paidRequests, 0)
            try await reopened.run()
            XCTAssertEqual(api.approvals.count, 1)
            try api.forwardUploadedPart(fakeProvider)
        }
        let expectedAccounts: [String?] = failover ? ["first", "second"] : [provider.hasAccounts ? "first" : nil]
        XCTAssertEqual(calledAccounts, expectedAccounts)
        XCTAssertEqual(api.paidRequests, 1)

        api.onAcknowledge = { XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1) }
        if delayed { fixture.now += RoutineFiling.window + 1 }
        api.loseNextReply = true
        try await reopened.run()
        XCTAssertEqual(api.acknowledgements, 0)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM summary WHERE scope='conversation'"), 0)
        for _ in 0..<2 {
            try await reopened.run()
            try await actions.fire(fixture)
        }
        XCTAssertTrue(restartedPhone.uploads.isEmpty)
        XCTAssertEqual(api.uploaded.count, 1)
        XCTAssertEqual(Set(api.submitted).count, 1)
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
        XCTAssertEqual(try fixture.count("""
            SELECT COUNT(*) FROM run r JOIN summary s ON s.run_id=r.id
            WHERE r.job_id=? AND r.provider=? AND r.applied=1 AND r.via_batch=0 AND s.scope='conversation' AND s.scope_key=?
            """, [job.id, provider.rawValue, String(id)]), 1)
        actions.assertOnce()
    }

    func testTurningOffAutomaticSwitchingWithholdsAnAlternatePurchase() async throws {
        let fixture = try QueueFixture()
        let keyStore = OpenAIFixtureKeys()
        let provider = ProcessingProvider.openai
        fixture.settings = .init(provider: provider.rawValue, model: provider.defaultModel, effort: "low")
        let defaults = try AccountSettings(database: fixture.database)
        let accounts = ClaudeAccounts(defaults: defaults, keys: keyStore, vendor: provider)
        _ = try accounts.add(name: "First", key: "first-fixture", status: .working, id: "first")
        _ = try accounts.add(name: "Second", key: "second-fixture", status: .working, id: "second")
        _ = try fixture.conversation([("Write this recap", t0, t0 + 5_000)])
        let api = FakeDeliveryAPI()
        let (transport, _, _) = try runtime(fixture, api: api, on: true, keyStore: keyStore)
        try await transport.run()
        try api.forwardUploadedPart { _, account in
            XCTAssertEqual(account, "first")
            return .init(status: 402, headers: [:], body: Data())
        }
        XCTAssertNotNil(api.accountApproval)
        accounts.setSwitchAutomatically(false)
        await transport.reconcileServerFirstRecaps()
        XCTAssertTrue(api.approvals.isEmpty)
        XCTAssertEqual(api.cancellations.count, 1)
        XCTAssertEqual(api.paidRequests, 0)
    }

    private func providerReply(_ provider: ProcessingProvider) throws -> Data {
        let content = extraction(items: [XItem(kind: "promise", text: "Send the lease")])
        switch provider {
        case .anthropic: return ClaudeProviderTests.response(content: [["type": "text", "text": content]])
        case .xai, .openai: return xai(content)
        case .ownModel:
            XCTFail("Personal models never create a server recap handoff")
            throw OwnModelError.invalidReply
        case .openrouter, .google:
            return try JSONSerialization.data(withJSONObject: [
                "id": "fixture", "choices": [["finish_reason": "stop", "message": ["content": content]]],
                "usage": ["prompt_tokens": 100, "completion_tokens": 50]
            ])
        }
    }

    @MainActor func testCommittedProviderReplyCannotPublishAfterAKeyChangeOrEdit() async throws {
        for changeKey in [true, false] {
            let fixture = try QueueFixture()
            fixture.now = t0 + 500_000
            let actions = try FirstRecapRoutineFixture(fixture)
            let id = try fixture.conversation([("I will send the lease", t0, t0 + 5_000)])
            let keys = OpenAIFixtureKeys()
            try keys.save("first-fixture", for: .xai)
            let api = FakeDeliveryAPI()
            let (transport, phone, _) = try runtime(fixture, api: api, on: true, keyStore: keys)
            try await transport.run()
            let body = try providerReply(.xai)
            // The provider was paid while the phone still owned the old inputs. The phone
            // changes them before it has collected the matching reply.
            try api.forwardUploadedPart { _, _ in .init(status: 200, headers: [:], body: body) }
            api.cancelledBeforeSend = false
            if changeKey {
                try keys.save("rotated-fixture", for: .xai)
            } else {
                try fixture.write { db in
                    try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [id])
                }
            }
            await transport.reconcileServerFirstRecaps()
            try await actions.fire(fixture)
            XCTAssertEqual(api.paidRequests, 1)
            XCTAssertEqual(api.uploaded.count, 1)
            XCTAssertTrue(phone.uploads.isEmpty)
            XCTAssertEqual(api.cancellations.count, 1)
            XCTAssertEqual(api.acknowledgements, 0)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM summary WHERE scope='conversation'"), 0)
            actions.assertSends(0)
        }
    }

    private func runtime(_ fixture: QueueFixture, api: FakeDeliveryAPI, on: Bool, signedIn: Bool = true,
                         withKey: Bool = true, keyStore: ProviderKeyStoring? = nil, pilot: ServerFirstRecapPilot? = nil,
                         secrets: ServerFirstRecapSecretStore = .init(items: FakeArchiveSecItems())) throws -> (ProcessingTransport, FakeProcessingHTTP, ServerFirstRecapRuntime) {
        try fixture.write { db in
            try AccountSettings.set(db, value: ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey)
        }
        if on { fixture.testPilot.value = .on }
        let settings = try AccountSettings(database: fixture.database)
        let keys = keyStore ?? FakeProviderKeys()
        if withKey, keyStore == nil {
            let provider = try XCTUnwrap(ProcessingProvider(rawValue: fixture.settings.provider))
            try keys.save(TestProviderSecrets.value, for: provider)
        }
        let session = signedIn ? AccountSession(token: "fixture", accountID: account, appleUser: "fixture-user", created: false) : nil
        fixture.queue = ProcessingQueue(store: fixture.store, uploads: fixture.uploads, now: { [unowned fixture] in fixture.now },
                                        authorizeServerRecap: { db, entry in
            try ServerFirstRecapPolicy.allowsReceipt(entry, keys: keys, secrets: secrets, session: { session })
        })
        let delivery = ServerFirstRecapDelivery(queue: fixture.queue, pauses: fixture.pauses, secrets: secrets, defaults: settings)
        let recapRuntime = ServerFirstRecapRuntime(queue: fixture.queue, pauses: fixture.pauses, keys: keys, delivery: delivery,
                                                   secrets: secrets, defaults: settings, session: { session }, api: { _ in api }, pilot: pilot)
        let http = FakeProcessingHTTP { _, _ in
            (xai(extraction(items: [XItem(text: "Saved on the existing path")])), 200, [:])
        }
        let transport = ProcessingTransport(queue: fixture.queue, http: http, keys: keys, pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { [unowned fixture] in fixture.now },
                                            defaults: settings, serverRecaps: recapRuntime)
        return (transport, http, recapRuntime)
    }

    func testTwoLateAudioDrainsSettleTheOldPurchaseAndWriteOnlyTheFinalRevision() async throws {
        for sendsStayOn in [true, false] {
            let fixture = try QueueFixture()
            let id = try fixture.conversation([
                ("The first dinner fragment", t0, t0 + 10_000),
                ("The second dinner fragment", t0 + 100_000, t0 + 110_000)
            ])
            let old = try XCTUnwrap(fixture.desired(id).first)
            let api = FakeDeliveryAPI()
            api.keepsOpenStatesOnCancel = true
            let (transport, phone, _) = try runtime(fixture, api: api, on: true)
            try await transport.run()
            XCTAssertEqual(try fixture.queue.job(id: old.id)?.state, "sending")
            try api.forwardUploadedPart { _, _ in
                .init(status: 200, headers: [:], body: xai(extraction(items: [])))
            }
            XCTAssertEqual(api.paidRequests, 1)
            api.state = "sending" // Hide the completed reply until both late chunks have arrived.

            let late: [(String, Int64, Int64)] = [
                ("Late words within dinner", t0 + 50_000, t0 + 55_000),
                ("Late words after dinner", t0 + 200_000, t0 + 205_000)
            ]
            var latest = old
            for (text, start, end) in late {
                try fixture.chunk(text, start, end)
                try fixture.builder.drain()
                let replacement = try XCTUnwrap(fixture.desired(id).first)
                XCTAssertEqual(replacement.inputRev, latest.inputRev + 1)
                latest = replacement
                try await transport.run()
                XCTAssertEqual(try fixture.queue.job(id: latest.id)?.state, "queued")
                XCTAssertEqual(api.submitted.count, 1)
                XCTAssertEqual(api.paidRequests, 1)
                XCTAssertTrue(phone.uploads.isEmpty)
                if !sendsStayOn { fixture.testPilot.value = .off }
            }

            api.state = "ready"
            await transport.reconcileServerFirstRecaps()
            XCTAssertEqual(api.acknowledgements, 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [old.id]), 0)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)

            // The existing fake models one outstanding reply. Clear its buffers but keep its counts.
            api.state = "queued"
            api.reply = nil
            api.sealed = nil
            api.uploaded.removeAll()
            fixture.now += ProcessingQueue.openPurchaseWait
            try await transport.run()
            let finalBody: Data
            if sendsStayOn {
                let (_, requests) = try api.uploadedProviderRequests()
                finalBody = try XCTUnwrap(requests.first?.request.httpBody)
                try api.forwardUploadedPart { _, _ in
                    .init(status: 200, headers: [:], body: xai(extraction(items: [])))
                }
                try await transport.run()
            } else {
                finalBody = try XCTUnwrap(phone.uploads.first?.body)
            }
            try await transport.run()
            for (text, _, _) in late { XCTAssertTrue(input(of: finalBody).contains(text), "Missing late transcript chunk") }
            XCTAssertEqual(api.submitted.count, sendsStayOn ? 2 : 1)
            XCTAssertEqual(api.paidRequests, sendsStayOn ? 2 : 1)
            XCTAssertEqual(phone.uploads.count, sendsStayOn ? 0 : 1)
            XCTAssertEqual(api.acknowledgements, sendsStayOn ? 2 : 1)
            XCTAssertEqual(try fixture.count("""
                SELECT count(*) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.kind='extract' AND j.target=?
                """, [String(id)]), 2, "Only the original and final revisions should reach a provider")
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE kind='extract' AND target=? AND applied=1", [String(id)]), 1)
            XCTAssertEqual(try fixture.count("""
                SELECT count(*) FROM summary s JOIN run r ON r.id=s.run_id
                  WHERE s.scope='conversation' AND s.scope_key=? AND r.job_id=? AND r.input_rev=? AND r.applied=1
                """, [String(id), latest.id, latest.inputRev]), 1)
        }
    }

    private func fixture() throws -> (QueueFixture, ProcessingQueue.Job, ProcessingQueue.Prepared) {
        let fixture = try QueueFixture(onDisk: true)
        let id = try fixture.conversation([("hello there", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        return (fixture, job, try fixture.prepare(job))
    }

    private func reserve(_ fixture: QueueFixture, _ job: ProcessingQueue.Job,
                         _ part: ProcessingQueue.Prepared, body: Data) throws -> ServerFirstRecapHandoff? {
        try fixture.database.queue.write { db in
            try ServerFirstRecapHandoff.reserve(db, accountID: account, job: job, prepared: [part], requestBodies: [body])
        }
    }

    private func result(_ entry: ServerFirstRecapHandoff, hash: String? = nil) -> ServerProcessingWire.FirstRecapJob {
        .init(jobId: entry.id.uuidString.lowercased(), libraryId: entry.reference.libraryID,
              conversationId: entry.reference.conversationID, inputSha256: hash ?? entry.reference.inputSHA256,
              state: "ready", resolution: nil)
    }

    func testReservationSurvivesRestartAndCannotBeUsedForDifferentBytes() throws {
        let (fixture, job, part) = try fixture()
        let entry = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        try fixture.reopen()
        XCTAssertEqual(try reserve(fixture, job, part, body: part.body), entry)
        XCTAssertNil(try reserve(fixture, job, part, body: part.body + Data([32])))
    }

    func testWrongHashAndEditedInputsRejectTheReply() throws {
        let (fixture, job, part) = try fixture()
        let entry = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        try fixture.database.queue.read { db in
            XCTAssertTrue(try entry.accepts(db, result(entry), accountID: account))
            XCTAssertFalse(try entry.accepts(db, result(entry, hash: "other"), accountID: account))
        }
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?",
                           arguments: [entry.reference.conversationID])
        }
        try fixture.database.queue.read { db in
            XCTAssertFalse(try entry.accepts(db, result(entry), accountID: account))
            XCTAssertEqual(try entry.disposition(db, accountID: account), .cancel)
        }
    }

    func testNormalQueueWakeAppliesReceivedServerReplyOnce() async throws {
        let (fixture, job, part) = try fixture()
        let keys = FakeProviderKeys()
        try keys.save("fixture-key", for: .xai)
        let (delivery, entry, _) = try await authorizedDelivery(fixture, job, part, keys: keys)
        let http = FakeProcessingHTTP { _, _ in XCTFail("the server already owns this job"); return (Data(), 500, [:]) }
        let transport = ProcessingTransport(queue: fixture.queue, http: http, keys: keys, pauses: fixture.pauses,
                                            isOnDeviceOnly: { false }, now: { fixture.now })
        try await transport.run() // Ordinary launch recovery leaves the open server attempt intact.
        let reply = xai(extraction(items: [XItem(text: "Stored once")]))
        XCTAssertEqual(try fixture.queue.receive(part, .response(status: 200, data: reply, headers: [:]), pauses: fixture.pauses), .received)
        let disposition = try await fixture.database.queue.read { try entry.disposition($0, accountID: self.account) }
        XCTAssertEqual(disposition, .waiting)
        try await transport.run() // The normal apply pass, after recovery has already run.
        let api = FakeDeliveryAPI()
        let saved = try await delivery.collect(entry, accountID: account, api: api)
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(api.acknowledgements, 1)
        try fixture.reopen()
        XCTAssertEqual(try fixture.queue.applyReady(), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
    }

    func testRestoreMakesPendingReplyIneligibleEvenWithTheSameJobRows() throws {
        let (fixture, job, part) = try fixture()
        let entry = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        try fixture.write { try ServerFirstRecapReference.resetForRestore($0) }
        XCTAssertEqual(try fixture.database.queue.read { try entry.disposition($0, accountID: account) }, .cancel)
    }

    func testDeliveryResumesAfterCompletionAndAcknowledgesOnlyAfterLocalSave() async throws {
        let (fixture, job, part) = try fixture()
        let keys = FakeProviderKeys()
        try keys.save("fixture-key", for: .xai)
        let (delivery, entry, wire) = try await authorizedDelivery(fixture, job, part, keys: keys)
        let api = FakeDeliveryAPI()
        api.reply = .init(status: 200, headers: [:], body: xai(extraction(items: [XItem(text: "Stored once")])))
        api.onAcknowledge = {
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE job_id=? AND applied=1", [job.id]), 1)
        }

        let first = try await delivery.upload(entry, accountID: account, envelopes: [wire.envelope], api: api)
        let resumed = try await delivery.upload(entry, accountID: account, envelopes: [wire.envelope], api: api)
        XCTAssertEqual(first, .waiting)
        XCTAssertEqual(resumed, .waiting)
        XCTAssertEqual(api.uploaded, [wire.envelope])
        XCTAssertEqual(api.acknowledgements, 0)

        api.state = "ready"
        let saved = try await delivery.collect(entry, accountID: account, api: api)
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(api.acknowledgements, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)
        XCTAssertEqual(try fixture.queue.applyReady(), 0)
    }

    func testReplacingOrRemovingTheKeyCancelsQueuedWork() async throws {
        for replacement in ["new-key", nil] as [String?] {
            let (fixture, job, part) = try fixture()
            let keys = FakeProviderKeys()
            try keys.save("fixture-key", for: .xai)
            let (delivery, entry, wire) = try await authorizedDelivery(fixture, job, part, keys: keys)
            let api = FakeDeliveryAPI()
            _ = try await delivery.upload(entry, accountID: account, envelopes: [wire.envelope], api: api)
            if let replacement { try keys.save(replacement, for: .xai) }
            else { try keys.delete(for: .xai) }
            let state = try await delivery.collect(entry, accountID: account, api: api)
            XCTAssertEqual(state, .cancelled(beforeSend: true))
            XCTAssertEqual(api.cancellations, [entry.id])
            XCTAssertEqual(api.acknowledgements, 0)
        }
    }

    func testLeavingServerOnlyCancelsQueuedWork() async throws {
        let (fixture, job, part) = try fixture()
        let keys = FakeProviderKeys()
        try keys.save("fixture-key", for: .xai)
        let (delivery, entry, wire) = try await authorizedDelivery(fixture, job, part, keys: keys)
        let api = FakeDeliveryAPI()
        _ = try await delivery.upload(entry, accountID: account, envelopes: [wire.envelope], api: api)
        try fixture.write { try AccountSettings.set($0, value: ServerProcessingMode.serverFallback.rawValue, forKey: ServerProcessingMode.settingKey) }
        let state = try await delivery.collect(entry, accountID: account, api: api)
        XCTAssertEqual(state, .cancelled(beforeSend: true))
        XCTAssertEqual(api.cancellations, [entry.id])
        XCTAssertEqual(api.acknowledgements, 0)
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "queued")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE id=? AND ended_at IS NOT NULL AND cost_microusd=0",
                                         [part.attemptID]), 1)
    }

    func testUnconfirmedServerSendCannotBeBoughtAgainWithoutConfirmation() async throws {
        let (fixture, job, part) = try fixture()
        let keys = FakeProviderKeys()
        try keys.save("fixture-key", for: .xai)
        let (delivery, entry, wire) = try await authorizedDelivery(fixture, job, part, keys: keys)
        let api = FakeDeliveryAPI()
        _ = try await delivery.upload(entry, accountID: account, envelopes: [wire.envelope], api: api)
        api.state = "cancelled"
        api.cancelledBeforeSend = false
        let state = try await delivery.collect(entry, accountID: account, api: api)
        XCTAssertEqual(state, .failed(.unconfirmed))
        try fixture.reopen()
        try fixture.queue.recover()
        try assertFailed(fixture, job, part, reason: .unconfirmed)
        let repository = try TranscriptRepository(database: fixture.database, root: fixture.uploads, rewriteAfterCommit: false)
        let cards = try repository.recapConversations()
        let card = try XCTUnwrap(cards.first { $0.conversationID == Int64(job.target) })
        XCTAssertTrue(card.recapFailed)
        XCTAssertFalse(card.waitingOnRecapServer)
        let detail = try fixture.store.recapDetail(for: card)
        XCTAssertTrue(detail.serverRecapFailed)
        XCTAssertTrue(detail.serverRecapPurchaseHeld)
        XCTAssertNotNil(detail.failure)
        try fixture.write { db in
            try ExtractionJobs.queue(db, target: job.target, rev: job.inputRev, reason: "new", settings: fixture.settings, now: fixture.now)
        }
        XCTAssertEqual(try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings, now: fixture.now), 0)
        XCTAssertTrue(try fixture.queue.due().isEmpty)
        try fixture.write { db in
            try ExtractionJobs.queue(db, target: job.target, rev: job.inputRev, reason: "improve", settings: fixture.settings, now: fixture.now)
        }
        let forced = try XCTUnwrap(fixture.queue.due().first)
        XCTAssertNil(try fixture.queue.prepare(jobID: forced.id, gate: { true }))
    }

    func testOwnerMayConfirmOneRetryAfterAWarningAboutThePossibleCharge() throws {
        let fixture = try QueueFixture()
        let id = try fixture.conversation([("A recap whose first send might have been bought", t0, t0 + 5_000)])
        let job = try XCTUnwrap(fixture.desired(id).first)
        let error = ServerFirstRecapHandoff.Failure.unconfirmed.rawValue
        try fixture.write { db in
            try ServerFirstRecapPolicy.retainPurchaseFence(db, target: job.target)
            try db.execute(sql: "UPDATE job SET state='failed',error=? WHERE id=?", arguments: [error, job.id])
        }
        XCTAssertTrue(RecapWriter.ambiguousRetryNotice.localizedCaseInsensitiveContains("charged"))
        XCTAssertTrue(RecapWriter.reason(error)?.localizedCaseInsensitiveContains("charged") == true)
        let context = ImproveContext(settings: fixture.settings, threshold: SpendThreshold.noLimit, timeZone: .current, batchUsable: false)
        try fixture.write { db in
            let shown = try Improve.plan(db, scope: .conversation(id), context: context, now: fixture.now, force: true)
            try Improve.queue(db, plan: shown, confirmations: [], context: context, now: fixture.now,
                              force: true, confirmedAmbiguousRetry: true)
        }
        let queued = try XCTUnwrap(fixture.queue.due().first)
        XCTAssertNotEqual(queued.id, job.id)
        let attempt = try XCTUnwrap(fixture.queue.prepare(jobID: queued.id, gate: { true }))
        _ = try fixture.queue.receive(attempt, .lost, pauses: fixture.pauses)
        try fixture.queue.recover()
        XCTAssertEqual(try fixture.queue.job(id: queued.id)?.state, "failed")
        XCTAssertNil(try fixture.queue.prepare(jobID: queued.id, gate: { true }))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [queued.id]), 1)
    }

    func testOfflineHandoffKeepsItsReceiptIDAfterTheUploadDeadline() throws {
        let (fixture, job, part) = try fixture()
        _ = try XCTUnwrap(reserve(fixture, job, part, body: part.body))
        let deadline = fixture.now + 3 * 86_400_000
        fixture.now = deadline - 1
        try fixture.reopen()
        try fixture.queue.recover()
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "sending")
        XCTAssertEqual(try fixture.queue.nextServerRecapPoll(after: fixture.now), deadline)
        fixture.now = deadline
        try fixture.queue.applyReady()
        XCTAssertNil(try fixture.queue.nextServerRecapPoll(after: fixture.now))
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "sending")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 1)
    }

    func testCredentialAuthenticationRequiresTheOriginalInstallationSecret() throws {
        let keys = FakeProviderKeys()
        try keys.save("fixture-key", for: .xai)
        let items = FakeArchiveSecItems()
        let original = ServerFirstRecapSecretStore(items: items)
        let request = try ProcessingWire.request(provider: .xai, key: "fixture-key")
        let credential = try ServerFirstRecapHandoff.Credential(request: request, provider: .xai, account: nil, secret: original.loadOrCreate())
        let saved = try JSONDecoder().decode(ServerFirstRecapHandoff.Credential.self, from: JSONEncoder().encode(credential))
        let reloaded = try XCTUnwrap(ServerFirstRecapSecretStore(items: items).read())
        XCTAssertTrue(try saved.matches(keys, secret: reloaded))
        let otherDevice = ServerFirstRecapSecretStore(items: FakeArchiveSecItems())
        XCTAssertNil(try otherDevice.read())
        XCTAssertFalse(try saved.matches(keys, secret: otherDevice.loadOrCreate()))
        try keys.save("different-key", for: .xai)
        XCTAssertFalse(try saved.matches(keys, secret: reloaded))
    }

    func testMigrationRemovesLegacyHashesAndKeepsTheOriginalDeadline() throws {
        let database = try DatabaseQueue()
        let id = UUID().uuidString
        let legacy = """
            {"id":"\(id)","accountID":"fixture","generation":"g",
             "reference":{"library_id":"fixture","conversation_id":1,"input_sha256":"fixture"},
             "parts":[{"jobID":1,"attemptID":2,"requestDigest":"body","envelopeDigest":"legacy-envelope"}],
             "credentials":[{"provider":"xai","fingerprint":"legacy-key"}]}
            """
        try database.write { db in
            try ServerFirstRecapHandoff.migrate(db)
            try db.execute(sql: "CREATE TABLE job_attempt(id INTEGER,job_id INTEGER,started_at INTEGER); INSERT INTO job_attempt VALUES(2,1,100)")
            try db.execute(sql: "INSERT INTO server_first_recap_handoff VALUES(?,?,?)", arguments: [id, "g", Data(legacy.utf8)])
            try ServerFirstRecapHandoff.migrateExpiryAndAuthentication(db)
            let body = try XCTUnwrap(Data.fetchOne(db, sql: "SELECT body FROM server_first_recap_handoff"))
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("legacy-"))
            let deadline = try Int64.fetchOne(db, sql: "SELECT expires_at FROM server_first_recap_handoff")
            XCTAssertEqual(deadline, 100 + 3 * 86_400_000)
        }
    }

    private func assertFailed(_ fixture: QueueFixture, _ job: ProcessingQueue.Job, _ part: ProcessingQueue.Prepared,
                              reason: ServerFirstRecapHandoff.Failure) throws {
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.state, "failed")
        XCTAssertEqual(try fixture.queue.job(id: job.id)?.error, reason.rawValue)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM server_first_recap_handoff"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE id=? AND outcome='unknown' AND cost_microusd IS NULL",
                                         [part.attemptID]), 1)
        let failure = try fixture.database.queue.read { db -> String? in
            var detail = ProcessingStore.RecapDetail()
            try ProcessingStore.writer(db, conversation: XCTUnwrap(Int64(job.target)), into: &detail)
            return detail.failure
        }
        XCTAssertNotNil(failure)
    }

    func testFallbackDefaultsOffAndRequiresProofThatTheServerNeverSent() throws {
        let (fixture, _, _) = try fixture()
        try fixture.write { db in
            try AccountSettings.set(db, value: ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey)
            XCTAssertFalse(try ServerFirstRecapPolicy.allowsPhoneFallback(db, state: .cancelled(beforeSend: true)))
            try AccountSettings.set(db, value: true, forKey: ServerFirstRecapPolicy.fallbackKey)
            XCTAssertTrue(try ServerFirstRecapPolicy.allowsPhoneFallback(db, state: .cancelled(beforeSend: true)))
            XCTAssertFalse(try ServerFirstRecapPolicy.allowsPhoneFallback(db, state: .waiting))
            XCTAssertFalse(try ServerFirstRecapPolicy.allowsPhoneFallback(db, state: .failed(.unconfirmed)))
            try AccountSettings.set(db, value: ServerProcessingMode.iphone.rawValue, forKey: ServerProcessingMode.settingKey)
            XCTAssertFalse(try ServerFirstRecapPolicy.allowsPhoneFallback(db, state: .cancelled(beforeSend: true)))
        }
    }

    private func authorizedDelivery(_ fixture: QueueFixture, _ job: ProcessingQueue.Job, _ part: ProcessingQueue.Prepared,
                                    keys: FakeProviderKeys) async throws -> (ServerFirstRecapDelivery, ServerFirstRecapHandoff, ServerFirstRecapDelivery.Wire) {
        try fixture.write { try AccountSettings.set($0, value: ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey) }
        var request = try ProcessingWire.request(provider: .xai, key: "fixture-key")
        request.httpBody = part.body
        let secrets = ServerFirstRecapSecretStore(items: FakeArchiveSecItems())
        let wire = try ServerFirstRecapDelivery.Wire(request: request, provider: .xai, account: nil, secrets: secrets)
        let session = AccountSession(token: "fixture", accountID: account, appleUser: "fixture-user", created: false)
        fixture.queue = ProcessingQueue(store: fixture.store, uploads: fixture.uploads, now: { [unowned fixture] in fixture.now },
                                        authorizeServerRecap: { db, entry in
            try ServerFirstRecapPolicy.allowsServer(db, entry: entry, keys: keys, secrets: secrets, session: { session })
        })
        let delivery = ServerFirstRecapDelivery(queue: fixture.queue, pauses: fixture.pauses, secrets: secrets)
        let entry = try await delivery.reserve(accountID: account, job: job, prepared: [part], wires: [wire])
        return (delivery, try XCTUnwrap(entry), wire)
    }
}

@MainActor struct FirstRecapRoutineFixture {
    private let agentStore = RoutineAgentSendTests.Store()
    private let phone = RoutineRemindersTests.Phone()
    private let agentHTTP = RoutineAgentSendTests.Transport()

    init(_ fixture: QueueFixture) throws {
        let agent = try agentStore.save(name: "Fixture", kind: .claude,
                                        url: "https://api.anthropic.com/v1/claude_code/routines/trig_01/fire", key: "fixture-key")
        let rule = RecordingRule(trigger: RuleTrigger(thing: .recapWritten(ConversationMatch()), moment: .ends),
                                 actions: [.sendCommitments("all"), .sendToAgent(AgentSend(connection: agent.id, content: .recap, instructions: ""))])
        let since = t0 - 1_000
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO rule(id,position,enabled,body,created_at,updated_at) VALUES(?,0,1,?,?,?)",
                           arguments: [rule.id.uuidString.lowercased(), try JSONEncoder().encode(rule), since, since])
            try RoutineReminders.syncSince(db, rules: [rule], now: since)
            try RoutineAgentSend.syncSince(db, rules: [rule], now: since)
        }
    }

    func fire(_ fixture: QueueFixture) async throws {
        let stamp = fixture.now
        let (reminders, agents) = try await fixture.database.queue.write { db in
            _ = try RoutineFiling.run(db, now: stamp)
            return (try RoutineReminders.pendingJobs(db), try RoutineAgentSend.pendingJobs(db, now: stamp))
        }
        for job in reminders { await RoutineReminders.run(job, database: fixture.database, phone: phone, listID: "list-1", access: true) }
        for job in agents {
            _ = await RoutineAgentSend.run(job, database: fixture.database, store: agentStore, transport: agentHTTP,
                                           now: { Date(timeIntervalSince1970: Double(stamp) / 1000) })
        }
    }

    func assertSends(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(phone.saved.count, count, file: file, line: line)
        XCTAssertEqual(agentHTTP.requests.count, count, file: file, line: line)
    }

    func assertOnce(file: StaticString = #filePath, line: UInt = #line) {
        assertSends(1, file: file, line: line)
        XCTAssertEqual(phone.saved.map(\.0), ["Send the lease"], file: file, line: line)
    }
}

final class FakeDeliveryAPI: ServerFirstRecapAPI {
    /// The server's proof of whether it bought the conversation's first recap.
    var purchased: [Int64: Bool] = [:]
    var purchaseError: Error?
    var purchaseErrors: [Int64: Error] = [:]
    private(set) var purchaseQuestions: [(conversation: Int64, library: String?)] = []
    func firstRecapPurchased(conversation: Int64, library: String?) async throws -> Bool {
        purchaseQuestions.append((conversation, library))
        if let error = purchaseErrors[conversation] ?? purchaseError { throw error }
        return purchased[conversation] ?? true
    }

    var duringPilot: (() async -> Void)?
    var pilotEnabled = true
    var pilotError: Error?
    private(set) var pilotChecks = 0
    func firstRecapPilotEnabled() async throws -> Bool {
        pilotChecks += 1
        await duringPilot?()
        if let pilotError { throw pilotError }
        return pilotEnabled
    }

    var uploaded: [Data] = []
    var sealed: Int?
    var state = "queued"
    var reply: ServerProcessingWire.FirstRecapReply?
    var acknowledgements = 0
    var cancellations: [UUID] = []
    var cancelledBeforeSend = true
    var writerChangedBeforeSend = false
    var lookupError: Error?
    var providerRefused: Bool?
    var onAcknowledge: () throws -> Void = {}
    var submitted: [UUID] = []
    private var jobs: [UUID: ServerFirstRecapReference] = [:]
    var loseNextReply = false
    private(set) var paidRequests = 0
    private var failures: [[String]] = []
    private(set) var approvals: [ServerProcessingWire.FirstRecapJob.Approval] = []
    var accountApproval: ServerProcessingWire.FirstRecapJob.Approval? {
        guard state == "queued", failures.count > approvals.count else { return nil }
        return .init(part: 1, attempt: failures.count)
    }

    /// Each worker call uses one authorized attempt and stops after a refusal.
    func forwardUploadedPart(_ send: (URLRequest, String?) throws -> ServerProcessingWire.FirstRecapReply) throws {
        guard reply == nil else { return }
        let (provider, requests) = try uploadedProviderRequests()
        guard state == "queued", accountApproval == nil, requests.indices.contains(failures.count) else { return }
        let (request, id) = requests[failures.count]
        let received = try send(request, id)
        if received.status == 402, let id, failures.count + 1 < requests.count {
            failures.append([id, "credits"])
            return
        }
        if (200..<300).contains(received.status) { paidRequests += 1 }
        var headers = received.headers
        headers["X-Recap-Provider"] = provider
        headers["X-Recap-Account"] = id
        if !failures.isEmpty {
            headers["X-Recap-Previous-Accounts"] = String(decoding: try JSONEncoder().encode(failures), as: UTF8.self)
        }
        reply = .init(status: received.status, headers: headers, body: received.body)
        state = "ready"
    }

    func uploadedProviderRequests() throws -> (provider: String, requests: [(request: URLRequest, account: String?)]) {
        XCTAssertEqual(sealed, 1)
        let envelope = try XCTUnwrap(uploaded.first)
        let length = Int(try envelope.integer(at: 0, as: UInt32.self, bigEndian: true))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: envelope.subdata(in: 4..<(4 + length))) as? [String: Any])
        let endpoint = try XCTUnwrap((metadata["endpoint"] as? String).flatMap { URL(string: $0) })
        let accounts = [metadata] + (metadata["alternates"] as? [[String: Any]] ?? [])
        let requests = try accounts.map { account -> (URLRequest, String?) in
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.allHTTPHeaderFields = try XCTUnwrap(account["headers"] as? [String: String])
            request.httpBody = envelope.suffix(from: 4 + length)
            return (request, account["account"] as? String)
        }
        return (try XCTUnwrap(metadata["provider"] as? String), requests)
    }

    func submitFirstRecap(_ id: UUID, reference: ServerFirstRecapReference) async throws -> ServerProcessingWire.FirstRecapJob {
        submitted.append(id)
        jobs[id] = reference
        return status(id, reference)
    }
    func lookupFirstRecap(_ id: UUID) async throws -> ServerProcessingWire.FirstRecapJob? {
        if let lookupError { throw lookupError }
        return jobs[id].map { status(id, $0) }
    }
    func restoreBeforeSubmission() { jobs.removeAll(); sealed = nil }
    private func status(_ id: UUID, _ reference: ServerFirstRecapReference) -> ServerProcessingWire.FirstRecapJob {
        let unconfirmed = state == "cancelled" && !cancelledBeforeSend
        return .init(jobId: id.uuidString.lowercased(), libraryId: reference.libraryID, conversationId: reference.conversationID,
                     inputSha256: reference.inputSHA256, state: state, resolution: unconfirmed ? "send_unconfirmed" : nil,
                     requestParts: sealed, cancelledBeforeSend: state == "cancelled" ? cancelledBeforeSend : nil,
                     providerRefused: providerRefused, accountApproval: accountApproval,
                     writerChangedBeforeSend: writerChangedBeforeSend ? true : nil)
    }
    /// Parts the server holds for an unsealed upload; it drops them an hour after upload (`expireDraftParts`).
    private(set) var storedParts: Set<Int> = []
    var putError: Error?
    var loseNextCompleteBeforeSeal = false
    func expireDraftParts() { storedParts.removeAll() }
    func putFirstRecapRequest(_ id: UUID, part: Int, envelope: Data) async throws {
        if let putError { throw putError }
        // The server refuses any picture, whatever build sent it.
        if ServerFirstRecapBatch.carriesImages(envelope) || !PhotoAttachments.identifiers(in: envelope).isEmpty {
            throw ServerProcessingError.answer(status: 422, code: "text-only")
        }
        uploaded.append(envelope)
        storedParts.insert(part)
    }
    func completeFirstRecapUpload(_ id: UUID, parts: Int) async throws {
        if loseNextCompleteBeforeSeal {
            loseNextCompleteBeforeSeal = false
            throw URLError(.networkConnectionLost)
        }
        guard sealed == parts || storedParts == Set(1...parts) else { throw ServerProcessingError.answer(status: 409, code: "conflict") }
        sealed = parts
    }
    func approveFirstRecapAccount(_ id: UUID, approval: ServerProcessingWire.FirstRecapJob.Approval) async throws {
        XCTAssertEqual(approval, accountApproval)
        approvals.append(approval)
    }
    func firstRecapReply(_ id: UUID, part: Int) async throws -> ServerProcessingWire.FirstRecapReply? {
        if loseNextReply {
            loseNextReply = false
            throw URLError(.networkConnectionLost)
        }
        return reply
    }
    func acknowledgeFirstRecap(_ id: UUID) async throws { try onAcknowledge(); acknowledgements += 1 }
    /// The real server keeps a job that may be paid (sending, uncertain, ready) on DELETE.
    var keepsOpenStatesOnCancel = false
    func cancelFirstRecap(_ id: UUID) async throws -> ServerProcessingWire.FirstRecapJob {
        cancellations.append(id)
        if let reference = jobs[id] {
            if keepsOpenStatesOnCancel, ["sending", "uncertain", "ready"].contains(state) { return status(id, reference) }
            state = "cancelled"
            return status(id, reference)
        }
        return .init(jobId: id.uuidString.lowercased(), libraryId: nil, conversationId: nil,
                     inputSha256: nil, state: "cancelled", resolution: cancelledBeforeSend ? nil : "send_unconfirmed",
                     cancelledBeforeSend: cancelledBeforeSend)
    }
}

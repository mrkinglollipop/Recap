import XCTest
import GRDB
@testable import Recap

/// Redo, Improve With and wand rewrites can be cancelled. A cancelled rewrite leaves the recap unchanged
/// even when the reply is already on its way.
final class RewriteCancelTests: XCTestCase {
    private func summary(_ f: QueueFixture, _ cid: Int64) throws -> String? {
        try f.rows("SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(cid)]).first?["body"]
    }
    private func rewriting(_ f: QueueFixture, _ cid: Int64) throws -> Bool {
        try f.database.queue.read { db in try Bool.fetchOne(db, sql: "SELECT " + ProcessingStore.rewritingSQL("?", in: db), arguments: [cid]) } ?? false
    }
    private func cancel(_ f: QueueFixture, _ cid: Int64) throws -> Bool {
        try f.database.queue.write { db in try Improve.cancelRewrite(db, conversation: cid, now: f.now) }
    }

    func testCancelBeforeSendingKeepsTheRecapAndSendsNothing() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.extract(cid, extraction(title: "Kitchen plans", gist: "First gist", items: []))
        let before = try summary(f, cid)
        try f.reextract(cid, model: "replacement-1")
        XCTAssertTrue(try rewriting(f, cid))
        XCTAssertTrue(try cancel(f, cid))
        XCTAssertFalse(try rewriting(f, cid), "the page stops showing Improving…")
        XCTAssertTrue(try f.desired(cid).isEmpty, "nothing of the rewrite is left to send")
        XCTAssertEqual(try summary(f, cid), before)
    }

    func testCancelWhileTheReplyIsInFlightNeverAppliesIt() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.extract(cid, extraction(title: "Kitchen plans", gist: "First gist", items: []))
        let before = try summary(f, cid)
        let versions = try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [cid])
        try f.reextract(cid, model: "replacement-1")
        let job = try XCTUnwrap(try f.desired(cid).first { $0.state == "queued" })
        let prepared = try f.prepare(job)
        XCTAssertTrue(try cancel(f, cid))
        _ = try f.respond(prepared, extraction(title: "Rewritten", gist: "Rewritten gist", items: []))
        try f.queue.applyReady()
        XCTAssertEqual(try summary(f, cid), before, "the reply that arrived after Cancel is dropped")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [cid]), versions,
                       "no Versions entry for a rewrite that never applied")
        XCTAssertFalse(try rewriting(f, cid))
    }

    func testAfterCancelTheNextRewriteStillWorks() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.extract(cid, extraction(title: "Kitchen plans", gist: "First gist", items: []))
        try f.reextract(cid, model: "replacement-1")
        XCTAssertTrue(try cancel(f, cid))
        try f.reextract(cid, model: "replacement-2")
        try f.extract(cid, extraction(title: "Kitchen plans", gist: "Sonnet gist", items: []))
        XCTAssertTrue(try XCTUnwrap(try summary(f, cid)).contains("Sonnet gist"))
    }

    func testAFirstRecapIsNotARewriteAndIsNotCancelled() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("We planned the kitchen", t0, t0 + 4_000)])
        XCTAssertFalse(try cancel(f, cid))
        XCTAssertFalse(try f.desired(cid).isEmpty, "the first recap still gets written")
    }

    func testFinishedDeviceRecapDoesNotShowACloudRewriteInOnDeviceOnly() async throws {
        let f = try QueueFixture()
        let cid = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        let onDevice = Flag(); onDevice.value = true
        let applied = await f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(f.now)).pass()

        XCTAssertEqual(applied, 1)
        XCTAssertNotNil(try summary(f, cid))
        XCTAssertEqual(try f.desired(cid).map(\.state), ["queued"], "the original cloud job did not run")
        XCTAssertFalse(try rewriting(f, cid), "the finished recap is not waiting for a cloud rewrite")
        XCTAssertFalse(try cancel(f, cid), "there is no rewrite to cancel")

        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        try f.reextract(cid, model: "replacement-1")
        XCTAssertTrue(try rewriting(f, cid), "a genuine rewrite requested with cloud enabled still shows")
    }

    func testInFlightDeviceRewriteStillShowsAndCanBeCancelled() async throws {
        let f = try QueueFixture()
        let cid = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        let onDevice = Flag(); onDevice.value = true
        let clock = Box(f.now)
        let first = await f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(first, 1)
        let before = try summary(f, cid)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='later audio' WHERE id=?", arguments: [cid])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: cid, settings: f.settings, now: f.now)
        }
        let entering = P7Gate(), finishing = P7Gate()
        let extractor = P7FakeExtractor { input in
            entering.open()
            await finishing.wait()
            return P7FakeExtractor.standard(input)
        }
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let pass = Task { await runner.pass() }
        await entering.wait()
        let shown = try? rewriting(f, cid)
        let cancelled = try? cancel(f, cid)
        finishing.open()
        let applied = await pass.value

        XCTAssertEqual(shown, true)
        XCTAssertEqual(cancelled, true)
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(try summary(f, cid), before)
    }

    func testCompletedDeviceUpdateStopsRewritingAndDoesNotSendWhenCloudResumes() async throws {
        let f = try QueueFixture()
        let cid = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: Box(f.now))
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{}' WHERE id=?", arguments: [cid])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: cid, settings: f.settings, now: f.now)
        }
        let job = try XCTUnwrap(f.desired(cid).first)
        XCTAssertEqual(job.reason, "owner_update")
        XCTAssertTrue(try rewriting(f, cid))
        extractor.run = { _ in LocalExtractionOutput(title: "Updated kitchen plans", gist: "Agreed on oak.", items: []) }

        let updated = await runner.pass()

        XCTAssertEqual(updated, 1)
        let written = try XCTUnwrap(f.store.summary(scope: "conversation", key: String(cid)))
        XCTAssertEqual(written.inputRev, job.inputRev)
        XCTAssertTrue(written.body.contains("Updated kitchen plans"))
        XCTAssertEqual(try f.jobs(cid).first { $0.id == job.id }?.state, "done")
        XCTAssertFalse(try rewriting(f, cid))

        onDevice.value = false
        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        let settings = f.settings
        let http = FakeProcessingHTTP { _, _ in (xai(extraction(title: "Unwanted cloud rewrite", items: [])), 200, [:]) }
        await f.transport(http, onDevice: onDevice, settings: { settings }).onDeviceOnlyChanged()
        XCTAssertTrue(http.uploads.isEmpty)
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(cid)), written)
        let improve = try await f.database.queue.read { try Improve.reason($0, conversation: cid, settings: settings) }
        XCTAssertEqual(improve, .olderModel, "an explicit cloud Improve is still available at the same revision")

        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{}' WHERE id=?", arguments: [cid])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: cid, settings: f.settings, now: f.now)
        }
        XCTAssertEqual(try f.desired(cid).first?.inputRev, job.inputRev + 1, "a completed update does not block the next request")
    }

    func testThrownOrEmptyDeviceUpdateShowsFailureAndRetryWorksInTheSameSession() async throws {
        for throwsError in [false, true] {
            let f = try QueueFixture()
            let id = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
            let onDevice = Flag(); onDevice.value = true
            try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
            let extractor = P7FakeExtractor()
            let clock = Box(f.now)
            let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
            let first = await runner.pass()
            XCTAssertEqual(first, 1)
            let before = try summary(f, id)
            try f.write { try $0.execute(sql: "UPDATE conversation SET update_hint='{}' WHERE id=?", arguments: [id]) }
            func update() throws {
                try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now) }
            }
            try update()
            let requested = try XCTUnwrap(f.desired(id).first)
            extractor.run = { _ in
                if throwsError { throw LocalModelError.failed("fixture") }
                return nil
            }
            let updated = await runner.pass()
            XCTAssertEqual(updated, 0)
            XCTAssertFalse(try rewriting(f, id))
            XCTAssertFalse(try cancel(f, id))
            XCTAssertEqual(try summary(f, id), before)
            let failed = try await f.database.queue.read {
                try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 4_000)
            }
            XCTAssertNotNil(failed.gist)
            XCTAssertNotNil(failed.failure)
            XCTAssertTrue(failed.deviceUpdateFailed)

            var changedSettings = f.settings
            changedSettings.effort = "high"
            _ = try f.queue.replaceGenerations(settings: changedSettings)
            XCTAssertFalse(try rewriting(f, id), "a model settings change is not a tap on Retry")

            // Retry is explicit work even after the automatic 48-hour window has elapsed.
            f.now += LocalExtractorRunner.recencyWindow + 60_000
            clock.value = f.now
            try update()
            try update()
            XCTAssertEqual(try f.desired(id).map(\.inputRev), [requested.inputRev + 1])
            XCTAssertTrue(try rewriting(f, id))
            extractor.run = { _ in LocalExtractionOutput(title: "Revised plans", gist: "Agreed on oak.", items: []) }
            let retried = await runner.pass()
            XCTAssertEqual(retried, 1)
            XCTAssertFalse(try rewriting(f, id))
            let saved = try await f.database.queue.read {
                try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 4_000)
            }
            XCTAssertEqual(saved.gist, "Agreed on oak.")
            XCTAssertNil(saved.failure)
        }
    }

    func testCancellingTheDevicePassDoesNotTurnUpdateIntoFailure() async throws {
        let f = try QueueFixture()
        let id = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        let onDevice = Flag(); onDevice.value = true
        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: Box(f.now))
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{}' WHERE id=?", arguments: [id])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: id, settings: f.settings, now: f.now)
        }
        extractor.run = { _ in throw CancellationError() }
        let applied = await runner.pass()
        XCTAssertEqual(applied, 0)
        XCTAssertTrue(try rewriting(f, id))
        XCTAssertTrue(try cancel(f, id))
    }

    func testDeviceUpdateDoesNotConsumeAnExplicitImproveThatReusesItsJob() async throws {
        let f = try QueueFixture()
        let id = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        let onDevice = Flag(); onDevice.value = true
        let runner = f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(f.now))
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{}' WHERE id=?", arguments: [id])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: id, settings: f.settings, now: f.now)
        }
        let update = try XCTUnwrap(f.desired(id).first)
        try f.write { db in
            try db.execute(sql: "UPDATE job SET state='failed',error='offline' WHERE id=?", arguments: [update.id])
            let context = ImproveContext(settings: f.settings, threshold: SpendThreshold.noLimit, timeZone: TimeZone(secondsFromGMT: 0)!, batchUsable: false)
            let plan = try Improve.plan(db, scope: .conversation(id), context: context, now: f.now)
            try Improve.queue(db, plan: plan, confirmations: [], context: context, now: f.now)
            try AccountSettings.set(db, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey)
        }
        XCTAssertEqual(try f.desired(id).first?.id, update.id, "the explicit Improve revives the same generation")
        let applied = await runner.pass()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(try f.desired(id).first?.state, "queued")
        XCTAssertTrue(try rewriting(f, id))

        onDevice.value = false
        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        let prepared = try f.prepare(XCTUnwrap(f.desired(id).first))
        XCTAssertEqual(try f.respond(prepared, extraction(title: "Cloud Improve", items: [])), .received)
        try f.queue.applyReady()
        XCTAssertTrue(try XCTUnwrap(summary(f, id)).contains("Cloud Improve"))
    }

    func testSameRevisionExplicitRewriteStaysCancellableWhenCloudIsPaused() async throws {
        let f = try QueueFixture()
        let cid = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        let onDevice = Flag(); onDevice.value = true
        let applied = await f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(f.now)).pass()
        XCTAssertEqual(applied, 1)
        let before = try summary(f, cid)
        try f.reextract(cid, model: "replacement-1")
        let job = try XCTUnwrap(try f.desired(cid).first)
        XCTAssertEqual(job.reason, "improve")
        XCTAssertEqual(job.inputRev, try f.store.summary(scope: "conversation", key: String(cid))?.inputRev)
        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }

        XCTAssertTrue(try rewriting(f, cid))
        XCTAssertTrue(try cancel(f, cid))
        XCTAssertFalse(try rewriting(f, cid))

        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        onDevice.value = false
        let http = FakeProcessingHTTP { _, _ in (Data(), 500, [:]) }
        let settings = f.settings
        await f.transport(http, onDevice: onDevice, settings: { settings }).onDeviceOnlyChanged()
        XCTAssertTrue(http.uploads.isEmpty, "resuming cloud sends nothing for the cancelled rewrite")
        XCTAssertTrue(try f.desired(cid).isEmpty)
        XCTAssertFalse(try f.queue.due().contains { $0.id == job.id }, "enabling cloud does not revive a cancelled rewrite")
        XCTAssertEqual(try summary(f, cid), before)
    }

    func testImproveRevivingAFirstWriteStaysCancellableWhenCloudIsPaused() async throws {
        let f = try QueueFixture()
        let cid = try f.p7Conversation([("We planned the kitchen", t0, t0 + 4_000)])
        let first = try XCTUnwrap(try f.desired(cid).first)
        try f.write { try $0.execute(sql: "UPDATE job SET state='failed',error='offline' WHERE id=?", arguments: [first.id]) }
        let onDevice = Flag(); onDevice.value = true
        let applied = await f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(f.now)).pass()
        XCTAssertEqual(applied, 1)
        let before = try summary(f, cid)

        let queued = try await f.database.queue.write { db in
            let context = ImproveContext(settings: f.settings, threshold: SpendThreshold.noLimit, timeZone: TimeZone(secondsFromGMT: 0)!, batchUsable: false)
            let plan = try Improve.plan(db, scope: .everything, context: context, now: f.now)
            return try Improve.queue(db, plan: plan, confirmations: .count, context: context, now: f.now)
        }
        XCTAssertEqual(queued.conversations, [cid])
        let revived = try XCTUnwrap(try f.desired(cid).first)
        XCTAssertEqual(revived.id, first.id, "Improve revives the original generation")
        XCTAssertEqual(revived.reason, "new", "the reason column alone cannot identify this request")

        try f.write { try AccountSettings.set($0, value: true, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        XCTAssertTrue(try rewriting(f, cid))
        XCTAssertTrue(try cancel(f, cid))
        try f.write { try AccountSettings.set($0, value: false, forKey: ServerProcessingMode.onDeviceOnlyKey) }
        XCTAssertTrue(try f.desired(cid).isEmpty)
        XCTAssertEqual(try summary(f, cid), before)
    }
}

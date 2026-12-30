import Combine
import XCTest
import GRDB
@testable import Recap

/// Slice P7: when the fallback runs and its apply (flow 7, decisions 2 to 9, R127). The
/// extractor is a fake; the database, queue, store, runner and repository are production code.
final class P7RunnerTests: XCTestCase {
    /// A closed conversation whose `new` job was created 200 s after its last line, and a clock
    /// 11 minutes after that.
    private func setup(_ lines: [(String, Int64, Int64)] = [("hello there", t0, t0 + 5_000)], onDisk: Bool = false) throws -> (QueueFixture, Int64, Box<Int64>) {
        let fixture = try QueueFixture(onDisk: onDisk)
        let id = try fixture.p7Conversation(lines)
        return (fixture, id, Box(fixture.now + 11 * 60_000))
    }
    private func setError(_ fixture: QueueFixture, _ conversation: Int64, _ code: String?, state: String = "queued") throws {
        try fixture.write { try $0.execute(sql: "UPDATE job SET error=?, state=? WHERE target=?", arguments: [code, state, String(conversation)]) }
    }
    private func deviceRuns(_ fixture: QueueFixture) throws -> Int { try fixture.count("SELECT count(*) FROM run WHERE origin='device'") }
    /// The owner asks for a new recap at a new revision (accepting an update hint), the only kind
    /// of change that lets the fallback replace a recap it already wrote (Audit 2 #7).
    private func ownerAsksAgain(_ fixture: QueueFixture, _ conversation: Int64) throws {
        try fixture.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='later audio' WHERE id=?", arguments: [conversation])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: conversation, settings: fixture.settings, now: fixture.now)
        }
    }

    /// What the recap page says about the writer. Synchronous, so the blocking read is the one used.
    private func writerDetail(_ fixture: QueueFixture, _ conversation: Int64) throws -> ProcessingStore.RecapDetail {
        var detail = ProcessingStore.RecapDetail()
        try fixture.database.queue.read { try ProcessingStore.writer($0, conversation: conversation, into: &detail) }
        return detail
    }

    // MARK: - Eligibility

    /// Catches: the fallback running while the app is in the background (OFL 5).
    func testInTheBackgroundNothingRuns() async throws {
        let (fixture, _, clock) = try setup()
        let extractor = P7FakeExtractor(), onDevice = Flag(); onDevice.value = true
        let applied = await fixture.p7Runner([extractor], onDevice: onDevice, active: Box(false), clock: clock).pass()
        XCTAssertEqual(applied, 0); XCTAssertTrue(extractor.inputs.isEmpty); XCTAssertEqual(try deviceRuns(fixture), 0)
    }

    /// Catches (decision 9): "On-device only" waiting 10 minutes, or needing a cloud error.
    /// The cloud job is left exactly as it was.
    func testWithTheSwitchOnItRunsAtOnce() async throws {
        let (fixture, conversation, clock) = try setup()
        clock.value = fixture.now
        let before = try fixture.rows("SELECT * FROM job").map(\.description)
        let onDevice = Flag(); onDevice.value = true
        let applied = await fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Device fact"])
        XCTAssertEqual(try fixture.rows("SELECT * FROM job").map(\.description), before, "no job row is touched")
    }

    func testOnDeviceFirstRecapUsesTheImportedTranscript() async throws {
        let fixture = try QueueFixture()
        fixture.now = t0
        let imported = try importText(in: fixture)
        let id: Int64 = try XCTUnwrap(fixture.scalar("SELECT id FROM conversation WHERE import_id=?", [imported.id]))
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(t0))

        let applied = await runner.pass()

        XCTAssertEqual(applied, 1)
        XCTAssertNotNil(try fixture.store.summary(scope: "conversation", key: String(id)))
        XCTAssertEqual(try fixture.count("""
            SELECT count(*) FROM item_source x JOIN segment s ON s.id=x.segment_id
            WHERE s.import_id=\(imported.id) AND x.quote='Nora: We will bring the picnic blanket.'
            """), 1)
    }

    func testAnImportedPromiseUsesTheSpeakerChosenInImport() async throws {
        let fixture = try QueueFixture()
        fixture.now = t0
        let source = "Nora: I'll reserve the shelter.\nKai: I'll bring the chairs."
        let parsed = try TranscriptParser.parse(pastedText: source)
        let owner = try XCTUnwrap(SpeakerLabels.preselectedOwner(among: parsed.speakers, displayName: "KAI"))
        let imported = try importText(in: fixture, source: source, ownerSpeaker: owner)
        let id: Int64 = try XCTUnwrap(fixture.scalar("SELECT id FROM conversation WHERE import_id=?", [imported.id]))
        let session = P7FakeSession(windowReply: { _ in
            LocalWindowReply(title: "Plans for Saturday", gist: "Nora and Kai made plans.", items: [
                .init(evidence: "I'll reserve the shelter.", kind: "promise", text: "Nora will reserve the shelter.",
                      direction: "i_owe", dueDate: "", chunks: ["c1", "c2"], confidence: "high"),
                .init(evidence: "I'll bring the chairs.", kind: "promise", text: "Bring the chairs.",
                      direction: "i_owe", dueDate: "", chunks: ["c1", "c2"], confidence: "high"),
            ])
        })
        let onDevice = Flag(); onDevice.value = true
        let extractor = LocalModelExtractor(model: P7HeavyEngine(heavy: false, session: session))

        let applied = await fixture.p7Runner([extractor], onDevice: onDevice, clock: Box(t0)).pass()

        XCTAssertEqual(applied, 1)
        let items = try fixture.items(id)
        XCTAssertEqual(items.first { $0.text == "Nora will reserve the shelter." }?.kind, "fact")
        XCTAssertEqual(items.first { $0.text == "Nora will reserve the shelter." }?.direction, "none")
        XCTAssertEqual(items.first { $0.text == "Bring the chairs." }?.direction, "i_owe")
    }

    @MainActor private func chooseImportOwner(in fixture: QueueFixture, source: String, expected: String?, chooseNone: Bool) async throws -> Int64 {
        let repository = try TranscriptRepository(database: fixture.database, root: fixture.uploads,
                                                   isFileOpen: { _ in false }, rewriteAfterCommit: false)
        let model = ImportsModel(placement: OutsideAudioPlacement(repository: repository))
        model.ready = true
        try fixture.write { try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,key_id) VALUES(1,'test-profile','Kai','blue',0,1)") }

        let checked = expectation(description: "transcript ready to check")
        let check = model.$screen.first { $0 == .check }.sink { _ in checked.fulfill() }
        model.paste(source)
        await fulfillment(of: [checked], timeout: 5)
        check.cancel()
        XCTAssertEqual(model.ownerSpeaker, expected)
        if chooseNone { model.ownerSpeaker = nil }
        model.chooseTime(Date(timeIntervalSince1970: Double(t0) / 1000))

        let added = expectation(description: "transcript added")
        let add = model.$screen.first { $0 == .added }.sink { _ in added.fulfill() }
        model.add()
        await fulfillment(of: [added], timeout: 5)
        add.cancel()

        let imported = try XCTUnwrap(model.selected)
        try fixture.builder.drain()
        return try XCTUnwrap(fixture.scalar("SELECT id FROM conversation WHERE import_id=?", [imported.id]))
    }

    @MainActor func testImportedMeMeansOnlyTheSelectedSpeakerInCloudAndDeviceRecaps() async throws {
        let onDevice = Flag(); onDevice.value = true
        let somebodyElsesExport = "Me: I'll reserve the shelter.\nKai: I'll bring the chairs."
        let ownExport = "Me: I'll reserve the shelter.\nNora: I'll bring the chairs."
        let cases: [(source: String, preselected: String, chooseNone: Bool, owner: String?)] = [
            (somebodyElsesExport, "Kai", true, nil),
            (somebodyElsesExport, "Kai", false, "Kai"),
            (ownExport, "Me", false, "Me"),
        ]
        for (source, preselected, chooseNone, owner) in cases {
            let ownsShelter = owner == "Me", ownsChairs = owner == "Kai"
            let fixture = try QueueFixture()
            fixture.now = t0
            let id = try await chooseImportOwner(in: fixture, source: source, expected: preselected, chooseNone: chooseNone)
            let cloudRequest = try fixture.prepare(XCTUnwrap(fixture.jobs(id).first))
            let cloudInput = input(of: cloudRequest.body)
            XCTAssertEqual(cloudInput.contains("\"Me\" is the owner."), ownsShelter || ownsChairs)
            XCTAssertEqual(cloudInput.contains("Me: I'll reserve the shelter."), ownsShelter)
            XCTAssertEqual(cloudInput.contains("Me: I'll bring the chairs."), ownsChairs)

            let session = P7FakeSession(windowReply: { _ in
                LocalWindowReply(title: "Plans for Saturday", gist: "They made plans.", items: [
                    .init(evidence: "I'll reserve the shelter.", kind: "promise", text: "Reserve the shelter.",
                          direction: "i_owe", dueDate: "", chunks: ["c1", "c2"], confidence: "high"),
                    .init(evidence: "I'll bring the chairs.", kind: "promise", text: "Bring the chairs.",
                          direction: "i_owe", dueDate: "", chunks: ["c1", "c2"], confidence: "high"),
                ])
            })
            let extractor = LocalModelExtractor(model: P7HeavyEngine(heavy: false, session: session))
            let applied = await fixture.p7Runner([extractor], onDevice: onDevice, clock: Box(t0)).pass()

            XCTAssertEqual(applied, 1)
            XCTAssertNotNil(try fixture.store.summary(scope: "conversation", key: String(id)))
            let items = try fixture.items(id)
            XCTAssertEqual(items.first { $0.text == "Reserve the shelter." }?.direction, ownsShelter ? "i_owe" : "none")
            XCTAssertEqual(items.first { $0.text == "Bring the chairs." }?.direction, ownsChairs ? "i_owe" : "none")
        }
    }

    func testSparselyLabelledImportStillDoesNotTreatUnchosenMeAsTheOwner() throws {
        let fixture = try QueueFixture()
        fixture.now = t0
        let source = "Me: I'll reserve the shelter.\n\nThe park closes at six.\n\nThere is a map by the gate."
        let imported = try importText(in: fixture, source: source)
        let id: Int64 = try XCTUnwrap(fixture.scalar("SELECT id FROM conversation WHERE import_id=?", [imported.id]))
        let transcript = try fixture.database.queue.read { db in
            try XCTUnwrap(ConversationTranscript.read(db, conversationID: id, store: fixture.store))
        }
        let input = try LocalExtractionInput.build(startTime: t0 - 60_000, endTime: t0, timeZone: fixture.store.timeZone,
                                                   lines: transcript.lines, isTextImport: true)

        XCTAssertEqual(transcript.source?.ownerIsMe, false)
        let labelled = try XCTUnwrap(input.lines.first { $0.source.quote.contains("reserve the shelter") })
        XCTAssertFalse(labelled.couldBeOwner)
        XCTAssertTrue(try XCTUnwrap(input.lines.first { $0.source.quote.contains("park closes") }).couldBeOwner)
    }

    func testOverlappingPendantDoesNotSupplyAnImportedRecapOrBlockItsOwn() async throws {
        let fixture = try QueueFixture()
        fixture.now = t0 + 200_000
        // The pendant line begins exactly at the estimated import's recorded-at time.
        let pendant = try fixture.conversation([("The community garden opens on Tuesday.", t0, t0 + 5_000)])
        let imported = try importText(in: fixture)
        let id: Int64 = try XCTUnwrap(fixture.scalar("SELECT id FROM conversation WHERE import_id=?", [imported.id]))
        // Estimated text starts before that time. A change anywhere in the import must hold only its own recap.
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at)
                SELECT id,'replaced',?,?,1,? FROM segment WHERE import_id=?
                """, arguments: [t0 - 5_000, t0 - 1, fixture.now, imported.id])
        }
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(fixture.now))

        let waiting = await runner.pass()
        XCTAssertEqual(waiting, 1)
        XCTAssertNotNil(try fixture.store.summary(scope: "conversation", key: String(pendant)))
        XCTAssertNil(try fixture.store.summary(scope: "conversation", key: String(id)))
        try fixture.builder.drain()

        let applied = await runner.pass()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(try fixture.count("""
            SELECT count(*) FROM item i JOIN item_source x ON x.item_id=i.id JOIN segment s ON s.id=x.segment_id
            WHERE i.conversation_id=\(id) AND s.import_id=\(imported.id)
            """), 1)
    }

    private func importText(in fixture: QueueFixture, source: String = "Nora: We will bring the picnic blanket.",
                            ownerSpeaker: String? = nil) throws -> OutsideImport {
        let parsed = try TranscriptParser.parse(pastedText: source)
        let repository = try TranscriptRepository(database: fixture.database, root: fixture.uploads,
                                                   isFileOpen: { _ in false }, rewriteAfterCommit: false)
        let imported = try ImportStore(repository: repository, now: { Date(timeIntervalSince1970: Double(fixture.now) / 1000) })
            .commitText(parsed, ownerSpeaker: ownerSpeaker, confirmedTime: Date(timeIntervalSince1970: Double(t0) / 1000), door: "paste",
                        contentHash: "picnic", bytes: source.utf8.count)
        try fixture.builder.drain()
        return imported
    }

    /// Cloud-selected extraction remains a cloud job even after a prolonged failure.
    func testQueuedOrFailedCloudExtractionNeverRunsLocalModel() async throws {
        for (code, state) in [("offline", "queued"), ("transport", "queued"), ("lost;routing=1", "failed"), ("authentication", "queued")] {
            let (fixture, conversation, clock) = try setup()
            try setError(fixture, conversation, code, state: state)
            let runner = fixture.p7Runner([P7FakeExtractor()], clock: clock)
            clock.value = fixture.now + 9 * 60_000
            var applied = await runner.pass()
            XCTAssertEqual(applied, 0, "\(code) at 9 minutes")
            clock.value = fixture.now + 11 * 60_000
            applied = await runner.pass()
            XCTAssertEqual(applied, 0, "\(code) at 11 minutes")
        }
        XCTAssertEqual(LocalExtractorRunner.fallbackDelay, 600_000)
    }

    /// A missing cloud key does not silently opt the owner into local extraction.
    func testPausedKeyDoesNotRunLocalExtraction() async throws {
        let (fixture, conversation, clock) = try setup()
        let runner = fixture.p7Runner([P7FakeExtractor()], clock: clock)
        var applied = await runner.pass()
        XCTAssertEqual(applied, 0, "no error and no pause: the cloud may still send")
        fixture.pauses.pauseProvider(.xai, .authentication)
        applied = await runner.pass()
        XCTAssertEqual(applied, 0)
        XCTAssertNil(try fixture.jobs(conversation).first?.error)
    }

    /// Catches (decision 5, R127): a provider outage (`retry`), a bad result or a paused model
    /// running the fallback, or a job the cloud is working on.
    func testOtherCodesAndASendingJobDoNotRun() async throws {
        for code in ["malformed;malformed=1", "credits", "retry", "cancelled", "interrupted", "model_unavailable", "rejected_400"] {
            let (fixture, conversation, clock) = try setup()
            try setError(fixture, conversation, code)
            let applied = await fixture.p7Runner([P7FakeExtractor()], clock: clock).pass()
            XCTAssertEqual(applied, 0, code)
        }
        let (fixture, conversation, clock) = try setup()
        try setError(fixture, conversation, "offline", state: "sending")
        var applied = await fixture.p7Runner([P7FakeExtractor()], clock: clock).pass()
        XCTAssertEqual(applied, 0, "sending")
        try setError(fixture, conversation, nil)
        fixture.pauses.pauseModel(.xai, model: "grok-4.7", .modelUnavailable)
        applied = await fixture.p7Runner([P7FakeExtractor()], clock: clock).pass()
        XCTAssertEqual(applied, 0, "a paused model is not a key problem")
    }

    /// Catches: an open or merged conversation, a cloud run or a current device run getting a
    /// device pass; or a device run behind its revision not getting one (and its old untouched
    /// device items surviving it).
    func testOnlyClosedConversationsWithNoRunOrAStaleDeviceRunRun() async throws {
        let onDevice = Flag(); onDevice.value = true
        // Open: its last line is only 60 s before the builder's clock.
        let open = try QueueFixture()
        open.now = t0 + 65_000
        _ = try open.conversation([("still talking", t0, t0 + 5_000)])
        var applied = await open.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(t0 + 70_000)).pass()
        XCTAssertEqual(applied, 0, "open")

        let (merged, mergedID, mergedClock) = try setup()
        try merged.write { try $0.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [mergedID]) }
        applied = await merged.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: mergedClock).pass()
        XCTAssertEqual(applied, 0, "merged")

        let (cloud, cloudID, cloudClock) = try setup()
        try cloud.extract(cloudID, extraction(items: [XItem(text: "Cloud fact")]))
        applied = await cloud.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: cloudClock).pass()
        XCTAssertEqual(applied, 0, "cloud run")

        let (fixture, conversation, clock) = try setup()
        let extractor = P7FakeExtractor()
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        applied = await runner.pass(); XCTAssertEqual(applied, 1)
        let first = try XCTUnwrap(fixture.items(conversation).first)
        applied = await runner.pass(); XCTAssertEqual(applied, 0, "current device run")
        XCTAssertEqual(extractor.inputs.count, 1)
        try ownerAsksAgain(fixture, conversation)
        applied = await runner.pass(); XCTAssertEqual(applied, 1, "device run behind its revision")
        let items = try fixture.items(conversation)
        XCTAssertEqual(items.count, 1); XCTAssertNotEqual(items[0].uid, first.uid, "the old untouched device item was replaced")
        XCTAssertEqual(try fixture.scalar("SELECT r.input_rev FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]) as Int64?, 1)
        XCTAssertEqual(try deviceRuns(fixture), 2, "the older device run stays as history")
    }

    /// Catches (Audit 2 #7): the fallback rewriting a recap it already wrote because the revision
    /// moved on its own (Unlink Calendar, a Claude transcript fix), and an owner-asked rewrite
    /// through it dropping the recap the owner had read instead of keeping it in Versions.
    func testDeviceRecapIsRewrittenOnlyWhenTheOwnerAsksAndKeepsAVersion() async throws {
        let (fixture, conversation, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        var applied = await runner.pass(); XCTAssertEqual(applied, 1)
        let first = try XCTUnwrap(fixture.store.summary(scope: "conversation", key: String(conversation)))

        try fixture.write { try $0.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation]) }
        applied = await runner.pass(); XCTAssertEqual(applied, 0, "a bare revision bump never rewrites a written recap")
        XCTAssertEqual(extractor.inputs.count, 1, "no model call either")
        XCTAssertEqual(try fixture.store.summary(scope: "conversation", key: String(conversation))?.runID, first.runID)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM recap_version"), 0)

        try ownerAsksAgain(fixture, conversation)
        extractor.run = { _ in LocalExtractionOutput(title: "Second title", gist: "Second gist", items: []) }
        applied = await runner.pass(); XCTAssertEqual(applied, 1, "the owner's request is honoured")
        XCTAssertEqual(try fixture.store.summary(scope: "conversation", key: String(conversation))?.body, #"{"gist":"Second gist","title":"Second title"}"#)
        let versions = try RecapVersionStore(database: fixture.database).versions(conversationID: conversation)
        XCTAssertEqual(versions.map(\.source), ["Redo"])
        XCTAssertEqual(versions.first?.body, first.body, "the recap it replaced is kept")
    }

    func testRolledBackDeviceUpdateDoesNotConsumeTheRequestOrItsCoverage() async throws {
        let (f, id, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let runner = f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock)
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        let before = try f.store.summary(scope: "conversation", key: String(id))
        let baseline: Int64? = try f.scalar("SELECT recap_speech_ms FROM conversation WHERE id=?", [id])
        try ownerAsksAgain(f, id)
        let request = try XCTUnwrap(f.desired(id).first)
        await runner.setBeforeCommitHook { throw CancellationError() }

        let updated = await runner.pass()

        XCTAssertEqual(updated, 0)
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id)), before)
        XCTAssertEqual(try f.scalar("SELECT recap_speech_ms FROM conversation WHERE id=?", [id]), baseline)
        XCTAssertEqual(try f.scalar("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?, "later audio")
        XCTAssertEqual(try f.desired(id).first?.id, request.id)
        let cancelled = try await f.database.queue.write { db in try Improve.cancelRewrite(db, conversation: id, now: f.now) }
        XCTAssertTrue(cancelled)
    }

    func testDeviceUpdateLeavesRequestPendingIfTheCardSpanChangesDuringExtraction() async throws {
        let (f, id, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        let before = try f.store.summary(scope: "conversation", key: String(id))
        try ownerAsksAgain(f, id)
        let request = try XCTUnwrap(f.desired(id).first)
        extractor.run = { input in
            // A fold of a published card can move its edge without bumping its revision.
            try f.write { try $0.execute(sql: "UPDATE conversation SET end_time=end_time+1 WHERE id=?", arguments: [id]) }
            return P7FakeExtractor.standard(input)
        }

        let updated = await runner.pass()

        XCTAssertEqual(updated, 0)
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id)), before)
        XCTAssertEqual(try f.desired(id).first?.id, request.id)
    }

    func testARefusedTailWindowFailsTheDeviceUpdateWithoutReplacingTheRecap() async throws {
        let lines = (0..<10).map { index in
            let start = t0 + Int64(index) * 5_000
            return ("Planning the kitchen \(index)", start, start + 4_000)
        }
        let (f, id, clock) = try setup(lines)
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        let before = try f.store.summary(scope: "conversation", key: String(id))
        let baseline: Int64? = try f.scalar("SELECT recap_speech_ms FROM conversation WHERE id=?", [id])
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET coverage_start=?,coverage_end=? WHERE scope='conversation' AND scope_key=?",
                           arguments: [t0, t0 + 4_000, String(id)])
        }
        try ownerAsksAgain(f, id)
        let request = try XCTUnwrap(f.desired(id).first)
        let session = P7FakeSession(windowReply: { prompt in
            if prompt.contains("[c10 ") { throw LocalModelError.refused }
            return LocalWindowReply(title: "Partial recap", gist: "Earlier plans", items: [])
        })
        extractor.run = { try await LocalWindowing().run($0, session: session) }

        let updated = await runner.pass()

        XCTAssertTrue(session.windowPrompts.contains { $0.contains("[c10 ") })
        XCTAssertEqual(updated, 0)
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(id)), before)
        XCTAssertEqual(try f.scalar("SELECT recap_speech_ms FROM conversation WHERE id=?", [id]), baseline)
        XCTAssertEqual(try f.scalar("SELECT coverage_start FROM summary WHERE scope_key=?", [String(id)]) as Int64?, t0)
        XCTAssertEqual(try f.scalar("SELECT coverage_end FROM summary WHERE scope_key=?", [String(id)]) as Int64?, t0 + 4_000)
        XCTAssertEqual(try f.desired(id).first?.state, "failed")
        XCTAssertEqual(try f.desired(id).first?.id, request.id)
        XCTAssertEqual(try f.scalar("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?, "later audio")
        let attempts = extractor.inputs.count
        _ = await runner.pass()
        _ = await f.p7Runner([extractor], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(extractor.inputs.count, attempts, "a failed Update waits for Retry, even after reopening")
    }

    func testDeviceUpdateFailureDoesNotStopACloudRewriteWhenCloudBecomesAllowed() async throws {
        let (f, id, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        try ownerAsksAgain(f, id)
        extractor.run = { _ in onDevice.value = false; return nil }

        let applied = await runner.pass()

        XCTAssertEqual(applied, 0)
        XCTAssertEqual(try f.desired(id).first?.state, "queued")
        XCTAssertEqual(try f.desired(id).first?.reason, "owner_update")
    }

    func testDeviceFailureWaitsForAnInFlightCloudUpdateToSettle() async throws {
        let (f, id, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        try ownerAsksAgain(f, id)
        let prepared = try f.prepare(XCTUnwrap(f.desired(id).first))
        extractor.run = { _ in nil }

        _ = await runner.pass()
        XCTAssertEqual(try f.desired(id).first?.state, "sending", "do not discard a cloud call already underway")

        _ = try f.queue.receive(prepared, .cancelledByPrivacySwitch, pauses: f.pauses)
        _ = await runner.pass()
        XCTAssertEqual(try f.desired(id).first?.state, "failed", "once the cloud call stops, the device failure must clear the spinner")
    }

    func testPrivacySwitchSettlesCancelledCloudUpdateBeforeStartingDeviceUpdate() async throws {
        let (f, id, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = f.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let first = await runner.pass()
        XCTAssertEqual(first, 1)
        try ownerAsksAgain(f, id)
        extractor.run = { _ in nil }

        let sending = expectation(description: "cloud Update started")
        let cancelled = expectation(description: "cloud Update cancelled")
        let release = P7Gate()
        let http = FakeProcessingHTTP { _, _ in
            try await withTaskCancellationHandler {
                sending.fulfill()
                await release.wait()
                throw CancellationError()
            } onCancel: { cancelled.fulfill() }
        }
        onDevice.value = false
        let transport = f.transport(http, onDevice: onDevice)
        let cloudPass = Task { try await transport.run() }
        await fulfillment(of: [sending], timeout: 5)
        onDevice.value = true
        let switched = Task {
            await transport.onDeviceOnlyChanged()
            return await runner.pass()
        }
        await fulfillment(of: [cancelled], timeout: 5)
        release.open()
        _ = await switched.value
        try await cloudPass.value

        XCTAssertEqual(try f.desired(id).first?.state, "failed", "one local pass sees the requeued Update and ends it")
    }

    /// Catches: a second start running a second pass alongside the first.
    func testOnePassAtATime() async throws {
        let (fixture, _, clock) = try setup()
        let gate = P7Gate()
        let extractor = P7FakeExtractor(run: { input in await gate.wait(); return P7FakeExtractor.standard(input) })
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let first = Task { await runner.pass() }
        await p7WaitUntil("extracting") { extractor.inputs.count == 1 }
        let running = await runner.isRunning; XCTAssertTrue(running)
        let second = await runner.pass()
        XCTAssertEqual(second, 0)
        gate.open()
        let applied = await first.value
        XCTAssertEqual(applied, 1); XCTAssertEqual(extractor.inputs.count, 1)
    }

    /// Catches (R127, overriding decision 13): a pass walking conversations older than 48 hours,
    /// more than 10 in one pass, or not newest first.
    func testAPassWalksTheLast48HoursNewestFirstAtMostTenAtATime() async throws {
        XCTAssertEqual(LocalExtractorRunner.recencyWindow, 172_800_000)
        XCTAssertEqual(LocalExtractorRunner.maxPerPass, 10)
        let fixture = try QueueFixture()
        let old = try fixture.p7Conversation([("old talk", t0 - 49 * 3_600_000, t0 - 49 * 3_600_000 + 5_000)])
        var ids: [Int64] = []
        for k in 0..<12 {
            let start = t0 + Int64(k) * 300_000
            ids.append(try fixture.p7Conversation([("talk \(k)", start, start + 5_000)]))
        }
        let clock = Box(t0 + 11 * 300_000 + 5_000 + 60_000)
        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor()
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        var applied = await runner.pass()
        XCTAssertEqual(applied, 10)
        XCTAssertEqual(extractor.inputs.map { $0.lines[0].source.quote }, (2..<12).reversed().map { "talk \($0)" })
        applied = await runner.pass()
        XCTAssertEqual(applied, 2)
        XCTAssertEqual(extractor.inputs.suffix(2).map { $0.lines[0].source.quote }, ["talk 1", "talk 0"])
        XCTAssertNil(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [old]) as Int64?, "older than 48 hours")
        XCTAssertEqual(try deviceRuns(fixture), 12)
    }

    /// Where Recap set On-Device Only itself nothing else writes, so age does not limit the phone, newest first and ten
    /// a pass. A switch set by hand (an existing or a restored library) keeps R127.
    func testOlderConversationsAreWrittenOnlyWhereRecapSetTheSwitch() async throws {
        for setByRecap in [false, true] {
            let fixture = try QueueFixture()
            let defaults = try AccountSettings(database: fixture.database)
            XCTAssertTrue(defaults.set(NSNumber(value: setByRecap ? 2 : 1), forKey: ServerProcessingMode.onDeviceOnlyKey))
            for k in 0..<25 {
                let start = t0 + Int64(k) * 300_000
                try fixture.p7Conversation([("talk \(k)", start, start + 5_000)])
            }
            let onDevice = Flag(); onDevice.value = true
            let extractor = P7FakeExtractor()
            let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: Box(t0 + 72 * 3_600_000))
            var passes: [Int] = []
            for _ in 0..<4 { passes.append(await runner.pass()) }
            XCTAssertEqual(passes, setByRecap ? [10, 10, 5, 0] : [0, 0, 0, 0])
            XCTAssertEqual(extractor.inputs.map { $0.lines[0].source.quote },
                           setByRecap ? (0..<25).reversed().map { "talk \($0)" } : [])
        }
    }

    /// What Apple's model cannot write says so and is not tried again at the next launch; a busy or slow model is. With
    /// the switch off again, the cloud gets the given-up one.
    func testWhatAppleModelCannotWriteFailsItsJobAndComesBackForTheCloud() async throws {
        let onDevice = Flag(); onDevice.value = true
        for (reply, givenUp) in [("nothing", true), ("refused", true), ("unsupported_language", true),
                                 ("rate_limited", false), ("timeout", false)] {
            let (fixture, conversation, clock) = try setup()
            let extractor = P7FakeExtractor(run: { _ in
                if reply == "nothing" { return nil }
                if reply == "refused" { throw LocalModelError.refused }
                throw LocalModelError.failed(reply)
            })
            _ = await fixture.p7Runner([extractor], onDevice: onDevice, clock: clock).pass()
            // A new runner is a new launch.
            _ = await fixture.p7Runner([extractor], onDevice: onDevice, clock: clock).pass()
            XCTAssertEqual(extractor.inputs.count, givenUp ? 1 : 2, reply)
            XCTAssertEqual(try fixture.desired(conversation).first?.state, givenUp ? "failed" : "queued", reply)

            let detail = try writerDetail(fixture, conversation)
            XCTAssertEqual(detail.failure, givenUp ? "This iPhone couldn’t write this recap." : nil, reply)
            XCTAssertEqual(detail.failureNextStep,
                           givenUp ? "Turn off On-Device Only in Settings so an API key can write it." : nil, reply)

            guard givenUp else { continue }
            let queued = try LocalExtractorRunner.redoSweep(database: fixture.database, settings: fixture.settings,
                                                            now: clock.value)
            XCTAssertEqual(queued, 1, reply)
            XCTAssertEqual(try fixture.desired(conversation).first?.state, "queued", reply)
        }
    }

    // MARK: - Engines

    /// Catches: an unavailable engine stopping the list, or (with none available) a run, a skip
    /// or a change to the cloud job.
    func testUnavailableEnginesAreSkippedAndNoneAvailableChangesNothing() async throws {
        let onDevice = Flag(); onDevice.value = true
        let (fixture, _, clock) = try setup()
        let off = P7FakeExtractor(modelName: "off"), on = P7FakeExtractor(modelName: "on")
        off.available.value = false
        var applied = await fixture.p7Runner([off, on], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(applied, 1); XCTAssertTrue(off.inputs.isEmpty)
        XCTAssertEqual(try fixture.scalar("SELECT model FROM run WHERE origin='device'") as String?, "on")

        let (second, _, secondClock) = try setup()
        let before = try second.rows("SELECT * FROM job").map(\.description)
        let only = P7FakeExtractor(); only.available.value = false
        let runner = second.p7Runner([only], onDevice: onDevice, clock: secondClock)
        applied = await runner.pass()
        XCTAssertEqual(applied, 0); XCTAssertEqual(try deviceRuns(second), 0)
        XCTAssertEqual(try second.rows("SELECT * FROM job").map(\.description), before, "the cloud job stays as it is")
        only.available.value = true
        applied = await runner.pass()
        XCTAssertEqual(applied, 1, "not skipped while the engine was unavailable")
    }

    /// Catches (decision 6): a conversation retried in the same process after a pass that
    /// produced nothing or threw, at the same revision; or a cancellation counted as a reason
    /// to skip.
    func testInMemorySkipAfterNothingOrAThrowButNotAfterACancel() async throws {
        let onDevice = Flag(); onDevice.value = true
        for failure in ["nothing", "throws"] {
            let (fixture, conversation, clock) = try setup()
            let extractor = P7FakeExtractor(run: { _ in if failure == "throws" { throw LocalModelError.failed("timeout") }; return nil })
            let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
            _ = await runner.pass(); _ = await runner.pass()
            XCTAssertEqual(extractor.inputs.count, 1, failure)
            XCTAssertEqual(try deviceRuns(fixture), 0, "\(failure): no run written (decision 7)")
            try fixture.write { try $0.execute(sql: "UPDATE conversation SET transcript_rev=1 WHERE id=?", arguments: [conversation]) }
            _ = await runner.pass()
            XCTAssertEqual(extractor.inputs.count, 2, "\(failure): a new revision is a new try")
        }
        let (fixture, _, clock) = try setup()
        let extractor = P7FakeExtractor(run: { _ in try await Task.sleep(nanoseconds: 30_000_000_000); return nil })
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let pass = Task { await runner.pass() }
        await p7WaitUntil("extracting") { extractor.inputs.count == 1 }
        await runner.cancelPass()
        let cancelled = await pass.value
        XCTAssertEqual(cancelled, 0)
        extractor.run = P7FakeExtractor.standard
        let applied = await runner.pass()
        XCTAssertEqual(applied, 1, "a cancellation is not a skip")
    }

    // MARK: - Apply

    /// Catches: device output applied over input that changed while the model ran: the
    /// revision moved, an outbox row is pending, a forget happened, or the lines changed.
    /// Nothing is written in any case, and a forgotten marker word is found nowhere.
    func testDeviceApplyRefusesStaleInput() async throws {
        let onDevice = Flag(); onDevice.value = true
        for change in ["revision", "outbox", "forget", "lines"] {
            let (fixture, conversation, clock) = try setup([("plain start", t0, t0 + 4_000), ("the MARKERWORD here", t0 + 5_000, t0 + 9_000)])
            let scopesBefore = try fixture.rows("SELECT scope_key,rev,due_at FROM rollup_input ORDER BY scope_key").map { row -> String in
                return "\(row["scope_key"] as String)=\(row["rev"] as Int64):\(String(describing: row["due_at"] as Int64?))"
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("p7-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let repository = try TranscriptRepository(database: fixture.database, root: root, isFileOpen: { _ in false }, rewriteAfterCommit: false)
            let gate = P7Gate()
            let extractor = P7FakeExtractor(run: { input in
                await gate.wait()
                return LocalExtractionOutput(title: "MARKERWORD title", gist: "gist", items: [
                    .init(evidence: "MARKERWORD", kind: "fact", text: "MARKERWORD item", direction: "none", dueDate: "", confidence: "high", sources: [input.lines[1].source])])
            })
            let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
            let pass = Task { await runner.pass() }
            await p7WaitUntil("extracting") { extractor.inputs.count == 1 }
            try fixture.write { db in
                switch change {
                case "revision": try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation])
                case "outbox": try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,1,0)", arguments: [t0 + 1_000, t0 + 2_000])
                case "forget": try repository.forget(segmentID: 1, start: t0 + 5_000, end: t0 + 9_000, in: db)
                default: try db.execute(sql: "UPDATE transcript_chunk SET text='changed words' WHERE text='plain start'")
                }
            }
            gate.open()
            let applied = await pass.value
            XCTAssertEqual(applied, 0, change)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0, change)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM item"), 0, change)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary"), 0, change)
            let scopesAfter = try fixture.rows("SELECT scope_key,rev,due_at FROM rollup_input ORDER BY scope_key").map { row -> String in
                return "\(row["scope_key"] as String)=\(row["rev"] as Int64):\(String(describing: row["due_at"] as Int64?))"
            }
            XCTAssertEqual(scopesAfter, scopesBefore, "\(change): no scope bumped")
            XCTAssertNil(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]) as Int64?, change)
            if change == "forget" {
                XCTAssertEqual(try fixture.count("SELECT count(*) FROM summary WHERE body LIKE '%MARKERWORD%'"), 0)
                XCTAssertEqual(try fixture.count("SELECT count(*) FROM item WHERE text LIKE '%MARKERWORD%' OR evidence LIKE '%MARKERWORD%'"), 0)
                XCTAssertEqual(try fixture.count("SELECT count(*) FROM item_source WHERE quote LIKE '%MARKERWORD%'"), 0)
            }
        }
    }

    /// Catches: cancellation inside the device apply transaction leaving part of it; or a kill during
    /// extraction leaving anything, or keeping the next process from running it again.
    func testKillInsideApplyRollsBackAndAKillDuringExtractionLeavesNothing() async throws {
        let onDevice = Flag(); onDevice.value = true
        let (fixture, conversation, clock) = try setup()
        let scopesBefore = try fixture.rows("SELECT scope_key,rev,due_at FROM rollup_input ORDER BY scope_key").map { row -> String in
            return "\(row["scope_key"] as String)=\(row["rev"] as Int64):\(String(describing: row["due_at"] as Int64?))"
        }
        let postCommitCalled = Flag()
        let killed = fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock,
                                      applyHook: { _ in postCommitCalled.value = true })
        await killed.setBeforeCommitHook { throw CancellationError() }
        var applied = await killed.pass()
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item"), 0)
        XCTAssertNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        let scopesAfter = try fixture.rows("SELECT scope_key,rev,due_at FROM rollup_input ORDER BY scope_key").map { row -> String in
            return "\(row["scope_key"] as String)=\(row["rev"] as Int64):\(String(describing: row["due_at"] as Int64?))"
        }
        XCTAssertEqual(scopesAfter, scopesBefore)
        XCTAssertFalse(postCommitCalled.value, "a rolled-back apply has no post-commit hook")
        applied = await fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(applied, 1, "the next process applies it")

        let (disk, diskConversation, diskClock) = try setup(onDisk: true)
        let slow = P7FakeExtractor(run: { _ in try await Task.sleep(nanoseconds: 30_000_000_000); return nil })
        let dying = disk.p7Runner([slow], onDevice: onDevice, clock: diskClock)
        let pass = Task { await dying.pass() }
        await p7WaitUntil("extracting") { slow.inputs.count == 1 }
        pass.cancel()
        applied = await pass.value
        XCTAssertEqual(applied, 0)
        try disk.reopen()  // relaunch: nothing in memory survives
        XCTAssertEqual(try disk.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(try disk.count("SELECT count(*) FROM item"), 0)
        applied = await disk.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: diskClock).pass()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(try disk.items(diskConversation).map(\.text), ["Device fact"])
    }

    func testThrowingPostCommitHookDoesNotFailApplyAndRetries() async throws {
        let (fixture, conversation, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let calls = Box(0)
        let runner = fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock, applyHook: { _ in
            calls.value += 1
            if calls.value == 1 { throw SimulatedKill() }
        })
        let applied = await runner.pass()
        XCTAssertEqual(applied, 1, "the recap was committed even though follow-up failed")
        XCTAssertNotNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertEqual(calls.value, 1)
        let reapplied = await runner.pass()
        XCTAssertEqual(reapplied, 0, "a later pass retries follow-up without reapplying")
        XCTAssertEqual(calls.value, 2)
    }

    /// Catches: device rows that are not provisional or carry what the fallback may not write:
    /// a run with a job, an effort or another origin; items with `dup_of`, a person or a thread;
    /// a summary with the flags. Also: a device apply deleting untouched cloud items moved in by
    /// recomputation (decision 2), or inserting a device item over a frozen, dropped or kept
    /// cloud item of its kind, or one matching a dropped item's normalized text.
    func testDeviceRowsAreProvisionalAndKeepEveryOtherItem() async throws {
        let lines: [(String, Int64, Int64)] = (0..<5).map { ("line \($0)", t0 + Int64($0) * 5_000, t0 + Int64($0) * 5_000 + 4_000) }
        let (fixture, conversation, clock) = try setup(lines)
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
                VALUES(NULL,'extract','999',0,'xai','grok-4.7',1,1,'low','cloud',0,1,0)
                """)
            let cloud = db.lastInsertedRowID
            for (uid, kind, text, state, start) in [("moved-cloud", "fact", "Moved cloud fact", "none", t0), ("frozen", "decision", "Frozen decision", "confirmed", t0 + 5_000),
                                                    ("dropped", "promise", "Call the plumber", "dropped", t0 + 10_000)] {
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES(?,?,?,?,?,'high',?)",
                               arguments: [uid, conversation, cloud, kind, text, state])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')",
                               arguments: [db.lastInsertedRowID, start, start + 4_000])
            }
        }
        let extractor = P7FakeExtractor(run: { input in
            func item(_ kind: String, _ text: String, _ index: Int) -> LocalExtractionOutput.Item {
                .init(evidence: "quoted", kind: kind, text: text, direction: "owed_to_me", dueDate: "2026-11-14", confidence: "low", sources: [input.lines[index].source])
            }
            return LocalExtractionOutput(title: "Device title", gist: "Device gist", items: [
                item("fact", "Over the moved cloud fact", 0), item("decision", "Over the frozen decision", 1),
                item("promise", "call the PLUMBER!", 4), item("promise", "Ring someone", 2),
                item("fact", "New thing", 3), item("decision", "Another kind over the moved fact", 0)])
        })
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let applied = await runner.pass()
        XCTAssertEqual(applied, 1)

        let run = try XCTUnwrap(fixture.rows("SELECT * FROM run WHERE origin='device'").first)
        XCTAssertNil(run["job_id"] as Int64?)
        XCTAssertEqual(run["kind"] as String, "extract"); XCTAssertEqual(run["target"] as String, String(conversation))
        XCTAssertEqual(run["input_rev"] as Int64, 0); XCTAssertEqual(run["provider"] as String, "apple_fm")
        XCTAssertEqual(run["model"] as String, "fake-system"); XCTAssertEqual(run["prompt_version"] as Int, LocalExtractionContract.promptVersion)
        XCTAssertEqual(run["schema_version"] as Int, LocalExtractionContract.schemaVersion); XCTAssertEqual(run["effort"] as String, "")
        XCTAssertEqual(run["via_batch"] as Int, 0); XCTAssertEqual(run["applied"] as Int, 1); XCTAssertEqual(run["finished_at"] as Int64, clock.value)
        let runID: Int64 = run["id"]

        let items = try fixture.items(conversation)
        XCTAssertEqual(Set(items.map(\.text)), ["Moved cloud fact", "Frozen decision", "Call the plumber", "New thing", "Another kind over the moved fact"])
        let device = items.filter { $0.runID == runID }
        XCTAssertEqual(device.map(\.text), ["New thing", "Another kind over the moved fact"])
        for item in device {
            XCTAssertNil(item.dupOf); XCTAssertNil(item.personID); XCTAssertNil(item.threadID)
            XCTAssertEqual(item.ownerState, "none"); XCTAssertEqual(item.dueDate, "2026-11-14"); XCTAssertEqual(item.direction, "owed_to_me")
        }
        XCTAssertEqual(device[0].sources.map { [$0.segmentID, $0.startTime, $0.endTime] }, [[1, t0 + 15_000, t0 + 19_000]])
        XCTAssertEqual(device[0].sources.first?.quote, "line 3")

        let summary = try XCTUnwrap(fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertEqual(summary.body, #"{"gist":"Device gist","title":"Device title"}"#)
        XCTAssertEqual(summary.runID, runID); XCTAssertEqual(summary.inputRev, 0)
        XCTAssertEqual(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [conversation]) as Int64?, runID)
        XCTAssertEqual(try fixture.scalar("SELECT ambient FROM conversation WHERE id=?", [conversation]) as Int?, 0)
        XCTAssertEqual(try fixture.rows("SELECT scope_key,rev FROM rollup_input ORDER BY scope_key").map { "\($0["scope_key"] as String)=\($0["rev"] as Int)" },
                       ["2026-11-11=1", "2026-W46=1"], "the day's scopes are bumped")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person") + fixture.count("SELECT count(*) FROM conversation_thread"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action"), 0)

        // A second device apply replaces only the untouched device items.
        try ownerAsksAgain(fixture, conversation)
        _ = await runner.pass()
        let again = try fixture.items(conversation)
        XCTAssertEqual(Set(again.map(\.uid)).intersection(device.map(\.uid)), [], "old untouched device items are gone")
        XCTAssertEqual(Set(again.map(\.uid)).isSuperset(of: ["moved-cloud", "frozen", "dropped"]), true)
        XCTAssertEqual(again.count, 5)
    }

    /// Catches (decision 7): a pass with only a title and gist not applying.
    func testAPassWithOnlyATitleAndGistApplies() async throws {
        let (fixture, conversation, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let applied = await fixture.p7Runner([P7FakeExtractor(run: { _ in LocalExtractionOutput(title: "Just a title", gist: "and a gist", items: []) })],
                                             onDevice: onDevice, clock: clock).pass()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(try fixture.store.summary(scope: "conversation", key: String(conversation))?.body, #"{"gist":"and a gist","title":"Just a title"}"#)
        XCTAssertEqual(try fixture.items(conversation), [])
    }

    // MARK: - Fix 2: conversations with no transcript lines

    /// Catches (fix 2): a closed conversation with no transcript lines (its segments imported,
    /// as IM3 makes them) being a candidate or written to; and lines that vanish into an import
    /// during extraction still being applied. Nothing is written in either case.
    func testConversationWithNoTranscriptLinesIsSkippedAndWritesNothing() async throws {
        let onDevice = Flag(); onDevice.value = true
        func importAll(_ fixture: QueueFixture) throws {
            try fixture.write { db in
                try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(9,'imp-9','text','paste',0,'owner','ready',0)")
                try db.execute(sql: "UPDATE segment SET import_id=9")
            }
        }
        let (fixture, conversation, clock) = try setup()
        try importAll(fixture)
        XCTAssertEqual(try fixture.store.transcriptLines(startTime: t0, endTime: t0 + 5_001), [], "no lines")
        let before = try fixture.rows("SELECT * FROM job").map(\.description)
        let extractor = P7FakeExtractor()
        let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
        let candidates = try await runner.eligible()
        XCTAssertEqual(candidates, [], "not a candidate")
        let applied = await runner.pass()
        XCTAssertEqual(applied, 0); XCTAssertTrue(extractor.inputs.isEmpty)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item"), 0)
        XCTAssertNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertEqual(try fixture.rows("SELECT * FROM job").map(\.description), before)

        let (late, lateConversation, lateClock) = try setup()
        let gate = P7Gate()
        let held = P7FakeExtractor(run: { input in await gate.wait(); return P7FakeExtractor.standard(input) })
        let lateRunner = late.p7Runner([held], onDevice: onDevice, clock: lateClock)
        let pass = Task { await lateRunner.pass() }
        await p7WaitUntil("extracting") { held.inputs.count == 1 }
        try importAll(late)
        gate.open()
        let lateApplied = await pass.value
        XCTAssertEqual(lateApplied, 0, "refused at commit")
        XCTAssertEqual(try late.count("SELECT count(*) FROM run"), 0)
        XCTAssertNil(try late.store.summary(scope: "conversation", key: String(lateConversation)))
    }

    // MARK: - Fix 1: cancellation at the last moment, eligibility at each turn

    /// Catches (fix 1, Codex 2): a cancel that arrives while the final foreground check is
    /// suspended still reaching the apply. Nothing is written, and the conversation is not
    /// skipped: the next pass applies it.
    func testCancelDuringTheFinalForegroundCheckAppliesNothing() async throws {
        let (fixture, conversation, clock) = try setup()
        let calls = Box(0), reached = Flag(), gate = P7Gate()
        // Calls: the pass's start, the candidate's turn, then the check after extraction.
        let runner = LocalExtractorRunner(store: fixture.store, extractors: [P7FakeExtractor()], pauses: fixture.pauses,
                                          isActive: { calls.value += 1; if calls.value == 3 { reached.value = true; await gate.wait() }; return true },
                                          isOnDeviceOnly: { true }, now: { clock.value }, makeUID: { UUID().uuidString })
        let pass = Task { await runner.pass() }
        await p7WaitUntil("the final foreground check") { reached.value }
        await runner.cancelPass()
        gate.open()
        let applied = await pass.value
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(try deviceRuns(fixture), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item"), 0)
        XCTAssertNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        let again = await runner.pass()
        XCTAssertEqual(again, 1, "a cancel is not a reason to skip")
    }

    /// TPL3: the device-final hook runs only after its write commits. This reads through a
    /// separate database access, exactly as automatic template generation does; an in-transaction
    /// hook would observe no summary (or deadlock on a serial database queue).
    func testApplyHookRunsAfterFinalRecapCommits() async throws {
        let (fixture, conversation, clock) = try setup()
        let onDevice = Flag(); onDevice.value = true
        let sawCommittedSummary = Flag()
        let runner = fixture.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: clock, applyHook: { id in
            sawCommittedSummary.value = try fixture.database.queue.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM summary WHERE scope='conversation' AND scope_key=?)", arguments: [String(id)]) == true
            }
        })
        let applied = await runner.pass()
        XCTAssertEqual(applied, 1)
        XCTAssertNotNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertTrue(sawCommittedSummary.value)
    }

    /// LCL1: cloud job state does not affect an explicitly On-device Only conversation. The
    /// setting itself is still read for every candidate and again before commit, so turning it
    /// off while extraction is held refuses that result and skips the next candidate.
    func testEligibilityIsReadAgainForEachCandidateAndAtCommit() async throws {
        for variant in ["retry", "sending", "switchOff"] {
            let fixture = try QueueFixture()
            let older = try fixture.p7Conversation([("older talk", t0, t0 + 5_000)])
            let newer = try fixture.p7Conversation([("newer talk", t0 + 300_000, t0 + 305_000)])
            let clock = Box(fixture.now + 11 * 60_000)
            let onDevice = Flag(); onDevice.value = true
            let code = variant == "switchOff" ? "malformed;malformed=1" : "offline"
            try fixture.write { try $0.execute(sql: "UPDATE job SET state='failed', error=?", arguments: [code]) }
            let gate = P7Gate(), calls = Box(0)
            let extractor = P7FakeExtractor(run: { input in
                calls.value += 1
                if calls.value == 1 { await gate.wait() }
                return P7FakeExtractor.standard(input)
            })
            let runner = fixture.p7Runner([extractor], onDevice: onDevice, clock: clock)
            let pass = Task { await runner.pass() }
            await p7WaitUntil("the newer conversation extracting") { extractor.inputs.count == 1 }
            switch variant {
            case "retry":
                try fixture.write { try $0.execute(sql: "UPDATE job SET state='queued', error='retry;status=503' WHERE target=?", arguments: [String(older)]) }
            case "sending":
                try fixture.write { try $0.execute(sql: "UPDATE job SET state='sending' WHERE target=?", arguments: [String(older)]) }
            default:
                onDevice.value = false
            }
            gate.open()
            let applied = await pass.value
            if variant == "switchOff" {
                XCTAssertEqual(extractor.inputs.count, 1, "the older candidate is not extracted after the setting changes")
                XCTAssertNil(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [older]) as Int64?, variant)
                XCTAssertEqual(applied, 0, "the held result is refused at commit under switch-off rules")
                XCTAssertNil(try fixture.scalar("SELECT run_id FROM conversation WHERE id=?", [newer]) as Int64?, variant)
                XCTAssertEqual(try deviceRuns(fixture), 0, variant)
            } else {
                XCTAssertEqual(extractor.inputs.count, 2, "\(variant): cloud state does not opt an On-device Only conversation out")
                XCTAssertEqual(applied, 2, "\(variant): both On-device Only conversations still qualify")
                XCTAssertEqual(try deviceRuns(fixture), 2, variant)
            }
        }
    }
}

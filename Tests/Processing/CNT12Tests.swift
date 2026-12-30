import XCTest
import GRDB
@testable import Recap

/// CNT1-2: real builder, replacement swap and processing prepare; no paid network calls.
final class CNT12Tests: ForgetTestCase {
    let cloud = LDB1Tests.cloud
    override func setUp() { super.setUp(); UpgradeAim.current = .engine(cloud); TranscriptionRetry.resetWake() }
    override func tearDown() { UpgradeAim.current = .unknown; TranscriptionRetry.resetWake(); super.tearDown() }

    func fixture(failed: [Int64] = [2], published: Bool = true) throws -> (ForgetFixture, Int64) {
        let f = try ForgetFixture()
        for n in 1...3 {
            let lo = t0 + Int64(n - 1) * 60_000
            try f.chunk("Draft words for segment \(n)", lo, lo + 60_000, segment: Int64(n))
            try f.write { db in
                try db.execute(sql: "UPDATE segment SET start_time=?,end_time=?,audio_path=? WHERE id=?", arguments: [Double(lo)/1000,Double(lo+60_000)/1000,"audio/fixture-\(n)",n])
                try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed,consumed_through_ms) VALUES(?,3000,0,1,?)", arguments: [n,lo+60_000])
            }
            let apple = try f.repository.beginReplacement(segment: Int64(n), provenance: .apple, now: f.now)
            try f.write { db in
                try db.execute(sql: "UPDATE transcript_run SET state='current',finished_at=? WHERE id=?", arguments: [f.now,apple.buildingRunID])
                try db.execute(sql: "UPDATE transcript_chunk SET run_id=?,engine_id=? WHERE segment_id=?", arguments: [apple.buildingRunID,apple.engineID,n])
            }
            let snap = try f.repository.beginReplacement(segment: Int64(n), provenance: cloud, now: f.now)
            try f.write { db in
                if !failed.contains(Int64(n)) { try db.execute(sql: "UPDATE transcript_run SET state='superseded' WHERE id=?",arguments: [apple.buildingRunID]) }
                try db.execute(sql: "UPDATE transcript_run SET state=?,finished_at=?,error=? WHERE id=?", arguments: [failed.contains(Int64(n)) ? "failed" : "current",f.now,"engine_error: SQLite 1/1: fixture failure",snap.buildingRunID])
                if failed.contains(Int64(n)) {
                    try TranscriptionRetry.write(db, segment: Int64(n), engine: cloud.checkpointKey, state: .init(attempts: 2,lastAt: f.now,failures: 2))
                }
            }
        }
        let builder = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings }, tuning: .init(settle: .init(aim: { .engine(self.cloud) })))
        try builder.drain()
        let id = try f.conversationID(at: t0)
        if published { try f.extract(id, extraction(title: "Meeting", gist: "The draft recap", items: [])) }
        return (f,id)
    }
    func card(_ f: ForgetFixture) throws -> RecapConversation { try XCTUnwrap(f.repository.recapConversations().first) }
    // Inspect the read snapshot by name so these same regressions run on the pre-slice model.
    func spans(_ card: RecapConversation) -> [RecapDraftSpan] {
        Mirror(reflecting:card).children.first { $0.label == "draftSpans" }?.value as? [RecapDraftSpan] ?? []
    }
    func draftCount(_ card: RecapConversation) -> Int { spans(card).count }
    func recover(_ f: ForgetFixture, _ segment: Int64, same: Bool = false) throws {
        let snap = try f.repository.beginReplacement(segment: segment, provenance: cloud, now: f.now)
        let pieces = snap.chunks.map { TimedTranscript(startUnixMilliseconds: UInt64(($0.start*1000).rounded()), endUnixMilliseconds: UInt64(($0.end*1000).rounded()), text: same ? $0.text : "Recovered words for segment \(segment)", engine: cloud.model, isFinal: true) }
        try f.repository.swapReplacement(snap, accepted: pieces, rejected: [], frameCount: 3000, consumedFileSize: 0, consumedThrough: snap.end!, now: f.now)
        try f.builder.drain()
    }
    func replacement(_ f: ForgetFixture, _ id: Int64) throws -> ProcessingQueue.Job { try XCTUnwrap(f.desired(id).first { $0.reason == "transcript_replaced" }) }

    func test1MiddleFailureClosesAndAppliesDraftWithNamedSpan() throws {
        let (f,id) = try fixture()
        XCTAssertEqual(try f.value("SELECT state FROM conversation WHERE id=?", [id]) as String?, "closed")
        let value = try card(f)
        XCTAssertEqual(value.aiGist,"The draft recap")
        XCTAssertEqual(draftCount(value),1)
        XCTAssertEqual(spans(value).first?.startMilliseconds,t0+60_000)
        XCTAssertEqual(spans(value).first?.endMilliseconds,t0+120_000)
        XCTAssertTrue(spans(value).first?.failureDetails.first?.contains("SQLite 1/1") == true)
        XCTAssertTrue(value.accessibilityLabel.contains("Draft recap"))
    }
    func test2PublishedRecapRecoverySetsHintWithoutAutomaticReplacement() throws {
        let (f,id) = try fixture()
        XCTAssertEqual(draftCount(try card(f)),1)
        try recover(f,2)
        XCTAssertTrue(try f.desired(id).isEmpty, "v2 step 6: recovery never rewrites a published recap automatically")
        XCTAssertEqual(try f.value("SELECT json_extract(update_hint,'$.transcript_improved') FROM conversation WHERE id=?", [id]) as Int?, 1,
            "v2 step 7: recovery offers Better transcript · Update recap")
        XCTAssertEqual(draftCount(try card(f)),0)
    }
    func test3TwoRecoveriesOnePassGateAndOneSend() throws {
        let (f,id) = try fixture(failed: [1,2], published: false)
        try recover(f,1)
        let first = try replacement(f,id)
        f.now += 3_600_000 // segment 2's retry is due, before it enters building
        XCTAssertNil(try f.queue.prepare(jobID: first.id, gate: { true }))
        let building = try f.repository.beginReplacement(segment: 2, provenance: cloud, now: f.now)
        XCTAssertNil(try f.queue.prepare(jobID: first.id, gate: { true }))
        try f.repository.cancelReplacement(building)
        try recover(f,2)
        f.now += TranscriptionUpgradeQueue.recoveryHoldDuration
        _ = try f.prepare(replacement(f,id))
        XCTAssertEqual(try f.count("SELECT count(*) FROM job_attempt a JOIN job j ON j.id=a.job_id WHERE j.reason='transcript_replaced'"),1)
    }
    func test4IdenticalWordsBuyNothing() throws {
        let (f,id) = try fixture()
        XCTAssertEqual(draftCount(try card(f)),1, "Begin with a read-time draft label before recovery or changing the aim")
        try recover(f,2,same: true)
        XCTAssertTrue(try f.desired(id).isEmpty)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE reason='transcript_replaced'"),0)
        XCTAssertEqual(draftCount(try card(f)),0)
    }
    func test5RefusalStoppedSaysCouldntFinish() throws {
        let (f,_) = try fixture()
        try f.write { try TranscriptionRetry.write($0,segment: 2,engine: cloud.checkpointKey,state: .init(attempts: 3,lastAt: f.now,failures: 3,refusals: 3)) }
        let value = try card(f)
        XCTAssertEqual(draftCount(value),1)
        XCTAssertTrue(value.accessibilityLabel.contains("couldn't finish"))
        for wrong in ["No speech found","100%","Transcribed by Cloud"] { XCTAssertFalse(value.accessibilityLabel.contains(wrong)) }
    }
    func test6OwnerTitleAndDraftLineCorrectionSurviveRecovery() throws {
        // The owner's title lives on a written recap, so the recap must exist first (with
        // `published: false` there is no summary row and the owner edit below changed nothing).
        let (f,id) = try fixture()
        XCTAssertEqual(draftCount(try card(f)),1, "Begin with a read-time draft label before recovery or changing the aim")
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.title','Owner title'),title_owner_edited=1 WHERE scope='conversation' AND scope_key=?",arguments: [String(id)])
            try db.execute(sql: "UPDATE transcript_chunk SET text='Owner corrected draft',owner_edited=1 WHERE segment_id=2")
        }
        try recover(f,2)
        // AIQ1 v2 step 6: recovery updates the transcript and offers Update; it buys no extraction.
        XCTAssertTrue(try f.desired(id).isEmpty)
        XCTAssertEqual(try card(f).title,"Owner title")
        XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?, "Better transcript")
        // The owner's Update rewrites the recap once, and the owner's title still wins.
        try f.write { try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now) }
        try f.extract(id,extraction(title: "Generated title",gist: "Recovered recap",items: []))
        XCTAssertEqual(try card(f).title,"Owner title")
        XCTAssertEqual(try card(f).aiGist,"Recovered recap")
        XCTAssertTrue(try card(f).lines.contains { $0.text == "Owner corrected draft" })
    }
    func test7UpgradesOffHasNoLabelAndNoGateWithoutActivity() throws {
        let (f,id) = try fixture(published: false)
        XCTAssertEqual(draftCount(try card(f)),1, "Begin with a read-time draft label before recovery or changing the aim")
        UpgradeAim.current = .none
        XCTAssertEqual(draftCount(try card(f)),0)
        XCTAssertFalse(try card(f).accessibilityLabel.contains("Draft recap"))
        try recover(f,2)
        XCTAssertNotNil(try f.queue.prepare(jobID: replacement(f,id).id,gate: { true }))
    }

    func test11HomeBatchesDraftReadsAndKeepsConversationSpansSeparate() throws {
        let (f,_) = try fixture(failed: [1,2], published: false)
        let grouped = try f.database.queue.read { db in
            try TranscriptionUpgradeQueue.unfinished(db, conversations: [
                (id: 10, start: t0, end: t0 + 60_000),
                (id: 20, start: t0 + 60_000, end: t0 + 180_000)
            ], aim: .engine(cloud))
        }
        XCTAssertEqual(grouped[10]?.map(\.segmentID), [1])
        XCTAssertEqual(grouped[20]?.map(\.segmentID), [2])
        XCTAssertEqual(draftCount(try card(f)), 2, "Home consumes the same batched result")
    }

    func test12RetryTargetsOnlyStoppedDraftSegments() throws {
        let f = try mixedRetryFixture()
        let value = try card(f)
        XCTAssertEqual(Set(value.stoppedDraftSpans.map(\.segmentID)), [1])
        XCTAssertEqual(Set(value.lines.map(\.segmentID)), [1,2,3], "The retry subset must not fall back to every line")
    }

    func testUnwrittenMixedRetryStaysInTheDayAndDoesNotCountTowardProcessing() throws {
        let f = try mixedRetryFixture()
        _ = try f.repository.beginReplacement(segment: 2, provenance: cloud, now: f.now)
        let stopped = try card(f)
        XCTAssertFalse(stopped.hasFinalRecap)
        XCTAssertFalse(stopped.recapFailed, "This is a transcription failure, not a recap writer failure")
        XCTAssertEqual(stopped.stoppedDraftSpans.map(\.segmentID), [1])
        XCTAssertEqual(stopped.retryingDraftSpans.map(\.segmentID), [2])
        let newer = processingCard("newer", at: stopped.endMilliseconds + 60_000)
        let older = processingCard("older", at: stopped.startMilliseconds - 60_000)
        let rows = [newer, stopped, older]

        let folded = ProcessingConversations.split(rows)
        XCTAssertEqual(folded.shown.map(\.id), [stopped.id])
        XCTAssertEqual(folded.folded.map(\.id), [newer.id, older.id])
        XCTAssertTrue(ProcessingConversations.split([stopped], queued: true).folded.isEmpty)

        let open = ProcessingConversations.split(rows, keep: [older.id])
        XCTAssertTrue(open.folded.isEmpty)
        XCTAssertEqual(open.shown.map(\.id), rows.map(\.id), "Only one item remains eligible; the open row keeps its time order")
        let queued = ProcessingConversations.split(rows, queued: true, keep: [older.id])
        XCTAssertEqual(queued.shown.map(\.id), [stopped.id, older.id])
        XCTAssertEqual(queued.folded.map(\.id), [newer.id], "Queued audio still counts as one")
    }

    func testStoredWaitingAndAutomaticRetriesRemainProcessing() throws {
        let (f, _) = try fixture(failed: [1, 2], published: false)
        try f.write { db in
            // Segment 1 is waiting without a retry budget, while segment 2 is in automatic backoff.
            try TranscriptionRetry.reset(db, segment: 1)
        }
        let waiting = try card(f)
        XCTAssertEqual(waiting.retryingDraftSpans.map(\.segmentID), [1, 2])
        XCTAssertTrue(waiting.stoppedDraftSpans.isEmpty)
        XCTAssertEqual(ProcessingConversations.split([waiting], queued: true).folded.map(\.id), [waiting.id])
    }

    func testExistingRetryMakesTheUnwrittenCardEligibleAgain() async throws {
        let f = try mixedRetryFixture()
        let queue = TranscriptionUpgradeQueue(repository: f.repository) { nil }
        let stopped = try card(f)
        try await queue.enqueueOldConversations(segmentIDs: Set(stopped.stoppedDraftSpans.map(\.segmentID)))
        let retrying = try card(f)
        XCTAssertTrue(retrying.stoppedDraftSpans.isEmpty)
        XCTAssertEqual(retrying.retryingDraftSpans.map(\.segmentID), [1, 2])
        XCTAssertEqual(ProcessingConversations.split([retrying], queued: true).folded.map(\.id), [retrying.id])
    }

    private func mixedRetryFixture() throws -> ForgetFixture {
        let (f, _) = try fixture(failed: [1, 2], published: false)
        try f.write { db in
            try TranscriptionRetry.write(db, segment: 1, engine: cloud.checkpointKey,
                state: .init(attempts: 3, lastAt: f.now, failures: 3, refusals: 3))
        }
        return f
    }

    private func processingCard(_ id: String, at start: Int64) -> RecapConversation {
        RecapConversation(id: id, startMilliseconds: start, endMilliseconds: start + 30_000, lines: [])
    }

}

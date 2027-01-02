import XCTest
import GRDB
@testable import Recap

final class ClaudeConnectorDeleteTests: ForgetTestCase {
    private let start: Int64 = 1_000_000
    private let end: Int64 = 1_030_000

    private func seed(_ fixture: ForgetFixture) throws -> Int64 {
        let id = try fixture.conversation([("Nora brought the garden forms.", start, end)])
        let run = try XCTUnwrap(fixture.insertRun(target: String(id)).run)
        try fixture.write { db in
            try db.execute(sql: "UPDATE segment SET start_time=1000,end_time=1030 WHERE id=1")
            try db.execute(sql: """
                INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence)
                VALUES('fixture-detail',?,?,'fact','Garden forms','high')
                """, arguments: [id, run])
            try db.execute(sql: """
                INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
                VALUES(?,1,?,?,'Nora brought the garden forms.')
                """, arguments: [db.lastInsertedRowID, start, end])
        }
        return id
    }

    private func recording(_ fixture: ForgetFixture, at time: Int64) throws -> URL {
        let capture = try CaptureStore(directory: fixture.root)
        try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(time), packetID: 0,
                                        source: .live, opus: Data([0x78, 0x02, 0x03])))
        try capture.close()
        return try XCTUnwrap(capture.segmentURLs().first)
    }

    private func attach(_ audio: URL, to fixture: ForgetFixture) throws {
        let path = String(audio.path.dropFirst(fixture.root.path.count + 1))
        let size = try Data(contentsOf: audio).count
        let digest = try AudioKeeping.sha256(of: audio)
        try fixture.write { db in
            try db.execute(sql: "UPDATE segment SET audio_path=? WHERE id=1", arguments: [path])
            try db.execute(sql: """
                INSERT INTO server_processing(segment_id,state,sha256,updated_at) VALUES(1,'applied',?,0)
                ON CONFLICT(segment_id) DO UPDATE SET state='applied',sha256=excluded.sha256
                """, arguments: [digest])
            try db.execute(sql: """
                INSERT INTO transcription_progress(segment_id,consumed_file_size,sealed) VALUES(1,?,1)
                ON CONFLICT(segment_id) DO UPDATE SET consumed_file_size=excluded.consumed_file_size,sealed=1
                """, arguments: [size])
        }
    }

    private func otherRecording(_ fixture: ForgetFixture) throws -> Data {
        let folder = fixture.tmp.appendingPathComponent("second-capture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try CaptureStore(directory: folder)
        try store.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start + 40), packetID: 2,
                                       source: .live, opus: Data([0x78, 0x03, 0x05])))
        try store.close()
        let file = try XCTUnwrap(store.segmentURLs().first)
        XCTAssertNotNil(try CaptureFileReader(url: file).next())
        return try Data(contentsOf: file)
    }

    @MainActor func testUndoBeforeAudioRewriteKeepsExistingRangeForgetButDoesNotQueueWholeRecording() async throws {
        for sendState in ["new", "done"] {
            let fixture = try ForgetFixture()
            let id = try seed(fixture)
            let audio = try recording(fixture, at: start)
            try attach(audio, to: fixture)
            let original = try Data(contentsOf: audio)
            try fixture.write { db in
                try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=1",
                               arguments: [end + 40])
            }

            let applier = ClaudeFeedApplier(repository: fixture.repository)
            let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
            try await applier.apply(item, account: "fixture")
            let activity = try XCTUnwrap(ClaudeFeedStore(database: fixture.database).activity(account: "fixture").first)
            XCTAssertNil(activity.undoReason)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM conversation WHERE id=?", [id]), 0)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM server_forget_outbox"), 1)
            try fixture.write { db in
                try db.execute(sql: "UPDATE server_forget_outbox SET sent_state=?", arguments: [sendState])
            }

            try await applier.undo(activity, account: "fixture")
            XCTAssertEqual(try Data(contentsOf: audio), original)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM conversation WHERE id=?", [id]), 1)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM forgotten_range"), 0)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM server_forget_outbox WHERE start_ms=? AND end_ms=? AND sent_state=?",
                                             [start, end, sendState]), 1)
            XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM server_forget_outbox WHERE forget_id LIKE 'fr-recording-%'"), 0)
        }
    }

    @MainActor func testAskAnswerIsHiddenUntilUndoOrPermanentlyRemovedWithTheAudio() async throws {
        for undo in [true, false] {
            let fixture = try ForgetFixture()
            let id = try seed(fixture)
            let audio = try recording(fixture, at: start)
            try attach(audio, to: fixture)
            let marker = "A derived fixture answer"
            let rendered = fixture.root.appendingPathComponent("made/fixture-file")
            try FileManager.default.createDirectory(at: rendered, withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: rendered.appendingPathComponent("fixture.txt"))
            try fixture.write { db in
                try db.execute(sql: """
                    INSERT INTO person(id,name) VALUES(101,'Fixture person');
                    INSERT INTO thread(id,title) VALUES(101,'Fixture topic');
                    INSERT INTO conversation_person(conversation_id,person_id,run_id) SELECT ?,101,id FROM run WHERE target=? LIMIT 1;
                    INSERT INTO conversation_thread(conversation_id,thread_id,run_id) SELECT ?,101,id FROM run WHERE target=? LIMIT 1;
                    INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Ask question',1,1);
                    INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,answer,state,asked_at)
                        VALUES(1,'fixture-answer',1,'everything','What happened?',?,'answered',1),
                              (2,'entity-answer',1,'everything','Who was there?','Fixture entity answer','answered',2);
                    INSERT INTO ask_exchange_input(exchange_id,kind,person_id) VALUES(2,'context',101);
                    INSERT INTO ask_exchange_input(exchange_id,kind,topic_id) VALUES(2,'context',101);
                    INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote)
                        VALUES(1,'a1',1,?,?,?);
                    INSERT INTO made_item(uid,kind,title,spec,spec_version,exchange_id,created_at)
                        VALUES('fixture-file','document','A derived file','{}',1,2,1);
                    """, arguments: [id, String(id), id, String(id), marker, start, end, marker])
            }
            let applier = ClaudeFeedApplier(repository: fixture.repository)
            try await applier.apply(.init(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id))),
                                    account: "fixture")
            let ask = AskStore(database: fixture.database)
            let hidden = try XCTUnwrap(ask.exchanges(threadID: 1).first)
            XCTAssertTrue(hidden.sources.isEmpty)
            XCTAssertTrue(try ask.madeItems().isEmpty)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_input WHERE exchange_id=2"), 0)
            XCTAssertEqual(try ask.exchanges(threadID: 1).last?.answer, AskStore.removedAnswer)
            XCTAssertFalse(hidden.answer.contains(marker))
            let prompt = try AskPrompt(database: fixture.database).request(question: "Follow up", scope: .everything, threadID: 1)
            XCTAssertFalse(prompt.input.contains(marker))
            XCTAssertFalse(prompt.input.contains("Fixture entity answer"))
            XCTAssertTrue(prompt.input.contains("Who was there?"))
            if undo {
                let activity = try XCTUnwrap(ClaudeFeedStore(database: fixture.database).activity(account: "fixture").first)
                try await applier.undo(activity, account: "fixture")
                let restored = try XCTUnwrap(ask.exchanges(threadID: 1).first)
                XCTAssertEqual(restored.answer, marker)
                XCTAssertEqual(restored.sources.map(\.quote), [marker])
                XCTAssertEqual(try ask.exchanges(threadID: 1).last?.answer, "Fixture entity answer")
                XCTAssertEqual(try ask.madeItems().map(\.uid), ["fixture-file"])
                XCTAssertTrue(FileManager.default.fileExists(atPath: rendered.path))
            } else {
                try fixture.repository.rewriter.removeForgottenFrames(segmentID: 1)
                let persisted: String? = try fixture.value("SELECT answer FROM ask_exchange WHERE id=1")
                XCTAssertFalse(try XCTUnwrap(persisted).contains(marker))
                let entityAnswer: String? = try fixture.value("SELECT answer FROM ask_exchange WHERE id=2")
                XCTAssertEqual(entityAnswer, AskStore.removedAnswer)
                XCTAssertEqual(try fixture.count("SELECT count(*) FROM ask_exchange_source"), 0)
                XCTAssertEqual(try fixture.count("SELECT count(*) FROM made_item"), 0)
                XCTAssertFalse(FileManager.default.fileExists(atPath: rendered.path))
            }
        }
    }

    @MainActor func testSealMismatchRefusesBeforePlanningOrCommitAndRejectsReplay() async throws {
        for beforeCommit in [false, true] {
            let f = try ForgetFixture(rewriteAfterCommit: true)
            let id = try seed(f)
            let audio = try recording(f, at: start)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: audio.path)
            try attach(audio, to: f)
            let other = try otherRecording(f)
            let original = try Data(contentsOf: audio)
            XCTAssertEqual(other.count, original.count)
            XCTAssertNotEqual(other, original)
            let replace = {
                try other.write(to: audio, options: .atomic)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: audio.path)
            }
            if beforeCommit { f.beforeCommit = { try replace() } } else { try replace() }
            let engine = f.forgetter()
            let applier = ClaudeFeedApplier(repository: f.repository, deletePendant: { id, prepare in
                try await ClaudeConnectorDelete.perform(id: id, repository: f.repository, engine: engine, prepare: prepare)
            })
            let wire = FakeClaudeFeed()
            let client = ClaudeFeedClient(transport: wire, applier: applier)
            await client.bind(AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false))
            wire.items = [ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))]
            wire.ackError = true
            let failed = await client.refresh()
            XCTAssertFalse(failed)
            wire.ackError = false
            let replayed = await client.refresh()
            XCTAssertTrue(replayed)
            XCTAssertEqual(wire.acks.map(\.1), ["rejected", "rejected"])
            try f.repository.rewriter.drain()
            XCTAssertEqual(try Data(contentsOf: audio), other)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 1)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item_source"), 1)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 0)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM owner_action"), 0)
            XCTAssertEqual(f.stops.isEmpty, !beforeCommit)
        }
    }

    @MainActor func testFileWithoutAcceptedDigestKeepsItsTranscriptAndAudio() async throws {
        for state in ["applied", "phone", "waiting"] {
            let f = try ForgetFixture()
            let id = try seed(f)
            let audio = try recording(f, at: start)
            try attach(audio, to: f)
            let bytes = try Data(contentsOf: audio)
            try f.write { db in
                try db.execute(sql: "UPDATE server_processing SET state=?,sha256=CASE WHEN ?='applied' THEN NULL ELSE sha256 END",
                               arguments: [state, state])
            }
            let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
            do {
                try await ClaudeFeedApplier(repository: f.repository).apply(item, account: "fixture")
                XCTFail("Missing proof of an accepted recording must cause a refusal")
            } catch is ClaudeFeedRejection {}
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 1)
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 0)
            XCTAssertEqual(try Data(contentsOf: audio), bytes)
        }
    }

    @MainActor func testDeferredReplacementAndRecoveryRecheckTheOriginalAndPreparedRecording() async throws {
        enum Interruption: Error { case quit }
        for stage in [CaptureFileRewriter.Stage.filtered, .cursorCommitted, .renamed] {
            let f = try ForgetFixture()
            let id = try seed(f)
            let audio = try recording(f, at: start)
            try attach(audio, to: f)
            let original = try Data(contentsOf: audio)
            let other = try otherRecording(f)
            let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
            try await ClaudeFeedApplier(repository: f.repository).apply(item, account: "fixture")
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range WHERE local_audio='pending'"), 1)
            let rewriter = CaptureFileRewriter(database: f.database, root: f.root, checkpoint: { current in
                guard current == stage else { return }
                if current == .renamed { throw Interruption.quit }
                try other.write(to: audio, options: .atomic)
            })
            XCTAssertThrowsError(try rewriter.removeForgottenFrames(segmentID: 1))
            let restarted = CaptureFileRewriter(database: f.database, root: f.root)
            if stage != .renamed {
                XCTAssertEqual(try Data(contentsOf: audio), other)
                XCTAssertThrowsError(try restarted.removeForgottenFrames(segmentID: 1))
                XCTAssertEqual(try Data(contentsOf: audio), other)
                try original.write(to: audio, options: .atomic)
            }
            try restarted.removeForgottenFrames(segmentID: 1)
            XCTAssertEqual(try CaptureFileReader(url: audio).next()?.opus, CaptureSilence.packet)
            XCTAssertEqual(try f.count("""
                SELECT COUNT(*) FROM forgotten_range WHERE local_audio='removed'
                AND connector_source_sha256 IS NULL AND connector_rewrite_sha256 IS NULL
                """), 1)
        }
    }

    @MainActor func testInterruptedSwapLeavesChangedPreparedBytesAndAliasedOriginalAlone() async throws {
        enum Interruption: Error { case quit }
        let f = try ForgetFixture()
        let id = try seed(f)
        let audio = try recording(f, at: start)
        try attach(audio, to: f)
        let original = try Data(contentsOf: audio)
        let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
        try await ClaudeFeedApplier(repository: f.repository).apply(item, account: "fixture")
        let interrupted = CaptureFileRewriter(database: f.database, root: f.root, checkpoint: {
            if $0 == .cursorCommitted { throw Interruption.quit }
        })
        XCTAssertThrowsError(try interrupted.removeForgottenFrames(segmentID: 1))
        let temporary = audio.appendingPathExtension("rewrite")
        let replacement = try Data(contentsOf: temporary)
        var changed = replacement
        changed[changed.count - 1] ^= 1
        try changed.write(to: temporary, options: .atomic)
        let restarted = CaptureFileRewriter(database: f.database, root: f.root)
        XCTAssertThrowsError(try restarted.removeForgottenFrames(segmentID: 1))
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try Data(contentsOf: temporary), changed)
        try replacement.write(to: temporary, options: .atomic)
        let alias = audio.appendingPathExtension("another")
        try FileManager.default.moveItem(at: audio, to: alias)
        try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: alias)
        XCTAssertThrowsError(try restarted.removeForgottenFrames(segmentID: 1))
        XCTAssertEqual(try Data(contentsOf: alias), original)
        XCTAssertEqual(try Data(contentsOf: temporary), replacement)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range WHERE local_audio='swapping'"), 1)
        try FileManager.default.removeItem(at: audio)
        try FileManager.default.moveItem(at: alias, to: audio)
        try restarted.removeForgottenFrames(segmentID: 1)
        XCTAssertEqual(try Data(contentsOf: audio), replacement)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range WHERE local_audio='removed'"), 1)
    }

    @MainActor func testRejectionRetiresLegacyApplyingUndoAcrossRelaunchAndLostAcknowledgment() async throws {
        let f = try ForgetFixture()
        let id = try seed(f)
        let audio = try lateArrival(f)
        let bytes = try Data(contentsOf: audio)
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO claude_feed_application(account_id,change_id,kind,title,state,undo_json,undo_reason)
                VALUES('fixture',1,'delete_conversation','Delete','applying','{"obsolete":true}','prior attempt')
                """)
        }
        try f.relaunch()
        let wire = FakeClaudeFeed()
        let client = ClaudeFeedClient(transport: wire, applier: ClaudeFeedApplier(repository: f.repository))
        await client.bind(AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false))
        wire.items = [ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))]
        wire.ackError = true
        let first = await client.refresh()
        XCTAssertFalse(first)
        wire.ackError = false
        let second = await client.refresh()
        XCTAssertTrue(second)
        XCTAssertEqual(wire.acks.map(\.1), ["rejected", "rejected"])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM claude_feed_application WHERE state='rejected' AND undo_json IS NULL AND undo_reason IS NULL"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk"), 2)
        XCTAssertEqual(try Data(contentsOf: audio), bytes)
    }

    private func lateArrival(_ fixture: ForgetFixture) throws -> URL {
        let url = try recording(fixture, at: start + 1_000)
        let path = String(url.path.dropFirst(fixture.root.path.count + 1))
        try fixture.chunk("Ivy called about a different meeting.", start + 1_000, end - 1_000, segment: 2)
        try fixture.write {
            try $0.execute(sql: "UPDATE segment SET start_time=1001,end_time=1029,audio_path=? WHERE id=2",
                           arguments: [path])
        }
        return url
    }

    @MainActor func testAmbiguousDeleteRefusesAndReplaysRejectedReceipt() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let audio = try lateArrival(fixture)
        let original = try Data(contentsOf: audio)
        let jobs = try fixture.rows("SELECT * FROM job ORDER BY id")
        let wire = FakeClaudeFeed()
        let applier = ClaudeFeedApplier(repository: fixture.repository)
        let client = ClaudeFeedClient(transport: wire, applier: applier)
        await client.bind(AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false))
        wire.items = [ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(by: "Claude", conversation_id: String(id)))]
        wire.ackError = true
        let failedAck = await client.refresh()
        XCTAssertFalse(failedAck)
        wire.ackError = false
        let retried = await client.refresh()
        XCTAssertTrue(retried)
        XCTAssertEqual(wire.acks.map(\.1), ["rejected", "rejected"])
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 2)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE id=?", [id]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item_source"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action"), 0)
        XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id"), jobs)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM claude_feed_application WHERE state='rejected' AND undo_json IS NULL"), 1)
    }

    @MainActor func testArrivalBetweenPlanningAndCommitRollsBackAndSkipsCleanup() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let jobs = try fixture.rows("SELECT * FROM job ORDER BY id")
        let engine = fixture.forgetter()
        var audio: URL?
        var canceled = false
        fixture.cancelTransfers = { canceled = true }
        fixture.beforeCommit = { audio = try self.lateArrival(fixture) }
        let applier = ClaudeFeedApplier(repository: fixture.repository, deletePendant: { id, prepare in
            try await ClaudeConnectorDelete.perform(id: id, repository: fixture.repository, engine: engine, prepare: prepare)
        })
        let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(by: "Claude", conversation_id: String(id)))
        do {
            try await applier.apply(item, account: "fixture")
            XCTFail("Late arrival must cause a refusal")
        } catch is ClaudeFeedRejection {}
        XCTAssertFalse(canceled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: engine.markerURL.path))
        XCTAssertFalse(try Data(contentsOf: XCTUnwrap(audio)).isEmpty)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 2)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE id=?", [id]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item_source"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM claude_feed_application"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action"), 0)
        XCTAssertEqual(try fixture.rows("SELECT * FROM job ORDER BY id"), jobs)
    }

    @MainActor func testOwnedDeleteAppliesOnceAcrossLostAcknowledgment() async throws {
        let fixture = try ForgetFixture(rewriteAfterCommit: true)
        let id = try seed(fixture)
        let audio = try recording(fixture, at: start)
        try attach(audio, to: fixture)
        let wire = FakeClaudeFeed()
        let engine = fixture.forgetter()
        let applier = ClaudeFeedApplier(repository: fixture.repository, deletePendant: { id, prepare in
            try await ClaudeConnectorDelete.perform(id: id, repository: fixture.repository, engine: engine, prepare: prepare)
        })
        let client = ClaudeFeedClient(transport: wire, applier: applier)
        await client.bind(AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false))
        wire.items = [ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(by: "Claude", conversation_id: String(id)))]
        wire.ackError = true
        let failedAck = await client.refresh()
        XCTAssertFalse(failedAck)
        wire.ackError = false
        let retried = await client.refresh()
        XCTAssertTrue(retried)
        XCTAssertEqual(wire.acks.map(\.1), ["applied", "applied"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE id=?", [id]), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item_source"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action WHERE uid='claude:fixture:1'"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM claude_feed_application WHERE state='applied'"), 1)
        fixture.repository.rewriter.waitForIdle()
        try fixture.repository.rewriter.drain()
        let reader = try CaptureFileReader(url: audio)
        XCTAssertEqual(try reader.next()?.opus, CaptureSilence.packet)
    }

    @MainActor func testOwnedDeleteRewritesWithLegacyForgetRangesAfterLostAcknowledgment() async throws {
        enum Interruption: Error { case quit }
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let capture = try CaptureStore(directory: fixture.root)
        let packet = Data([0x78, 0x02, 0x03])
        let adjacent = Data([0x78, 0x04, 0x05])
        try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start - 40), packetID: 0,
                                        source: .live, opus: packet))
        try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start - 20), packetID: 1,
                                        source: .live, opus: adjacent))
        try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start), packetID: 2,
                                        source: .live, opus: packet))
        try capture.close()
        let audio = try XCTUnwrap(capture.segmentURLs().first)
        try attach(audio, to: fixture)
        let original = try Data(contentsOf: audio)
        let originalSHA256 = try AudioKeeping.sha256(of: audio)
        try fixture.write { db in
            try db.execute(sql: "UPDATE segment SET start_time=999 WHERE id=1")
            // The first legacy range has no frame; the second must still redact its frame.
            try db.execute(sql: """
                INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio)
                VALUES(1,?,?,?,?,'removed'),(1,?,?,?,?,'removed')
                """, arguments: [start - 100, start - 80, start - 100, start - 80,
                                 start - 40, start - 20, start - 40, start - 20])
        }

        let wire = FakeClaudeFeed()
        let engine = fixture.forgetter()
        let applier = ClaudeFeedApplier(repository: fixture.repository, deletePendant: { id, prepare in
            try await ClaudeConnectorDelete.perform(id: id, repository: fixture.repository, engine: engine, prepare: prepare)
        })
        let client = ClaudeFeedClient(transport: wire, applier: applier)
        await client.bind(AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false))
        wire.items = [ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))]
        wire.ackError = true
        let failedAck = await client.refresh()
        XCTAssertFalse(failedAck)
        wire.ackError = false
        let retried = await client.refresh()
        XCTAssertTrue(retried)
        XCTAssertEqual(wire.acks.map(\.1), ["applied", "applied"])
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM owner_action WHERE uid='claude:fixture:1'"), 1)
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM forgotten_range WHERE local_audio='pending'"), 1)
        let journaledSource: String? = try fixture.value("SELECT connector_source_sha256 FROM forgotten_range WHERE local_audio='pending'")
        XCTAssertEqual(journaledSource, originalSHA256)

        let interrupted = CaptureFileRewriter(database: fixture.database, root: fixture.root, checkpoint: {
            if $0 == .cursorCommitted { throw Interruption.quit }
        })
        XCTAssertThrowsError(try interrupted.removeForgottenFrames(segmentID: 1)) { error in
            XCTAssertTrue(error is Interruption, "Expected interruption after journaling the swap: \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try AudioKeeping.sha256(of: audio), originalSHA256)
        let temporary = audio.appendingPathExtension("rewrite")
        let replacement = try Data(contentsOf: temporary)
        let replacementSHA256 = try AudioKeeping.sha256(of: temporary)
        let journaledReplacement: String? = try fixture.value("SELECT connector_rewrite_sha256 FROM forgotten_range WHERE local_audio='swapping'")
        XCTAssertEqual(journaledReplacement, replacementSHA256)
        XCTAssertNotEqual(replacementSHA256, originalSHA256)

        try fixture.repository.rewriter.recover()
        XCTAssertEqual(try Data(contentsOf: audio), replacement)
        XCTAssertEqual(try AudioKeeping.sha256(of: audio), replacementSHA256)
        let reader = try CaptureFileReader(url: audio)
        XCTAssertEqual(try reader.next()?.opus, CaptureSilence.packet)
        XCTAssertEqual(try reader.next()?.opus, adjacent)
        XCTAssertEqual(try reader.next()?.opus, CaptureSilence.packet)
        XCTAssertNil(try reader.next())
        XCTAssertEqual(try fixture.count("""
            SELECT COUNT(*) FROM forgotten_range WHERE local_audio='removed'
            AND connector_source_sha256 IS NULL AND connector_rewrite_sha256 IS NULL
            """), 3)
    }

    @MainActor func testRewriteRequiresAFrameForEachPendingConnectorProof() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let audio = try recording(fixture, at: start)
        try attach(audio, to: fixture)
        let original = try Data(contentsOf: audio)
        let sourceSHA256 = try AudioKeeping.sha256(of: audio)
        let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
        try await ClaudeFeedApplier(repository: fixture.repository).apply(item, account: "fixture")
        XCTAssertEqual(try fixture.count("SELECT COUNT(*) FROM forgotten_range WHERE local_audio='pending'"), 1)
        try fixture.write { db in
            try db.execute(sql: """
                INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio,connector_source_sha256)
                VALUES(1,?,?,?,?,'pending',?)
                """, arguments: [end - 40, end - 20, end - 40, end - 20, sourceSHA256])
        }

        do {
            try fixture.repository.rewriter.removeForgottenFrames(segmentID: 1)
            XCTFail("A frame selected by one pending proof cannot satisfy another pending proof")
        } catch CaptureStoreError.invalidRecord {}
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.appendingPathExtension("rewrite").path))
        XCTAssertEqual(try fixture.count("""
            SELECT COUNT(*) FROM forgotten_range WHERE local_audio='pending'
            AND connector_source_sha256=? AND connector_rewrite_sha256 IS NULL
            """, [sourceSHA256]), 2)
    }

    @MainActor func testUnreadableFramesRejectOnceAndAllowTheNextChange() async throws {
        // Early header failure, truncated record, and corrupt record after a readable prefix.
        for damage in [Data(repeating: 0, count: 19), Data([1]), Data(repeating: 0, count: 25)] {
            let fixture = try ForgetFixture()
            let id = try seed(fixture)
            let audio = try recording(fixture, at: start)
            let damaged = damage.count == 19 ? damage : try Data(contentsOf: audio) + damage
            try damaged.write(to: audio)
            try attach(audio, to: fixture)
            let originalSource = "SELECT * FROM item_source WHERE item_id=(SELECT id FROM item WHERE uid='fixture-detail')"
            let saved = try fixture.rows(originalSource)
            XCTAssertEqual(saved.count, 1)
            let wire = FakeClaudeFeed()
            wire.consume = false
            let client = ClaudeFeedClient(transport: wire, applier: ClaudeFeedApplier(repository: fixture.repository))
            await client.bind(AccountSession(token: "fixture", accountID: "fixture", appleUser: "fixture", created: false))
            wire.items = [
                ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id))),
                ClaudeFeedItem(id: 2, kind: "add_note", payload: .init(text: "Count packets", conversation_id: String(id)))
            ]
            let first = await client.refresh()
            let second = await client.refresh()
            XCTAssertTrue(first)
            XCTAssertTrue(second)
            XCTAssertEqual(wire.acks.map(\.1), ["rejected", "applied", "rejected", "applied"])
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM claude_feed_application WHERE change_id=1 AND state='rejected' AND undo_json IS NULL"), 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM item WHERE uid='mcp-note:claude:fixture:2'"), 1)
            // The next note adds its own source. The original source must survive byte for byte.
            XCTAssertEqual(try fixture.rows(originalSource), saved)
            XCTAssertEqual(try fixture.count("""
                SELECT count(*) FROM item_source s JOIN item i ON i.id=s.item_id
                WHERE s.segment_id=1 AND i.uid='mcp-note:claude:fixture:2'
                """), 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM item_source"), 2)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action WHERE uid='claude:fixture:1'"), 0)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
            XCTAssertEqual(try Data(contentsOf: audio), damaged)
        }
    }

    @MainActor func testCompleteFileOutsideTheChosenIntervalIsNotEvidence() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let audio = try recording(fixture, at: end + 1_000)
        try attach(audio, to: fixture)
        let original = try Data(contentsOf: audio)
        let applier = ClaudeFeedApplier(repository: fixture.repository)
        let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
        do {
            try await applier.apply(item, account: "fixture")
            XCTFail("A valid file with no frames in the selected interval cannot be used for deletion")
        } catch is ClaudeFeedRejection {}
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action"), 0)
    }

    @MainActor func testAFileSharedByDisjointSegmentsCannotBeEditedThroughOneCard() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let audio = try recording(fixture, at: start)
        try attach(audio, to: fixture)
        let original = try Data(contentsOf: audio)
        // Two different paths can point at the same file even though segment.audio_path is unique.
        let alias = audio.deletingLastPathComponent().appendingPathComponent("copy.opuslog")
        try FileManager.default.linkItem(at: audio, to: alias)
        let path = String(alias.path.dropFirst(fixture.root.path.count + 1))
        try fixture.write {
            try $0.execute(sql: """
                INSERT INTO segment(id,start_time,end_time,uid,audio_path) VALUES(2,2000,2030,'fixture-other',?)
                """, arguments: [path])
        }
        let applier = ClaudeFeedApplier(repository: fixture.repository)
        let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
        do {
            try await applier.apply(item, account: "fixture")
            XCTFail("Two segments share the file even though their timestamps do not overlap")
        } catch is ClaudeFeedRejection {}
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try Data(contentsOf: alias), original)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM owner_action"), 0)
    }

    @MainActor func testMissingExpectedAudioCannotBecomeTranscriptOnly() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        let audio = try recording(fixture, at: start)
        try attach(audio, to: fixture)
        try FileManager.default.removeItem(at: audio)
        let applier = ClaudeFeedApplier(repository: fixture.repository)
        for clearPath in [false, true] {
            if clearPath { try fixture.write { try $0.execute(sql: "UPDATE segment SET audio_path=NULL WHERE id=1") } }
            let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(conversation_id: String(id)))
            do {
                try await applier.apply(item, account: "fixture")
                XCTFail("A missing recording is not a transcript-only conversation")
            } catch is ClaudeFeedRejection {}
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 1)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
        }
    }

    @MainActor func testWidenedHullRefusesBeforeDeletingTranscript() async throws {
        let fixture = try ForgetFixture()
        let id = try seed(fixture)
        fixture.repository.widenForTests = { .init(start: $0.start - 20, end: $0.end,
                                                  chosenStart: $0.chosenStart, chosenEnd: $0.chosenEnd) }
        let applier = ClaudeFeedApplier(repository: fixture.repository)
        let item = ClaudeFeedItem(id: 1, kind: "delete_conversation", payload: .init(by: "Claude", conversation_id: String(id)))
        do {
            try await applier.apply(item, account: "fixture")
            XCTFail("A widened hull must cause a refusal")
        } catch is ClaudeFeedRejection {}
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item_source"), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM forgotten_range"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM claude_feed_application"), 0)
    }

    func testOrdinaryForgetStillAppliesToExplicitlyChosenOverlaps() async throws {
        let fixture = try ForgetFixture()
        _ = try seed(fixture)
        _ = try lateArrival(fixture)
        let outcome = try await fixture.forget(start, end)
        XCTAssertEqual(Set(outcome.ranges.map(\.segmentID)), Set([1, 2]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM transcript_chunk"), 0)
    }
}
